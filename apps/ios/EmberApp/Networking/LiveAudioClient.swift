import Foundation

struct AudioTranscriptionResult: Equatable, Sendable {
    let text: String
    let language: String?
    let durationSeconds: Double?
    let simulated: Bool
}

enum EmberAudioError: Error, Equatable, LocalizedError, Sendable {
    case unavailable
    case invalidInput(String)
    case rateLimited
    case timeout
    case networkFailed
    case upstreamFailed
    case emptyAudio
    case microphonePermissionDenied
    case recorderFailed
    case playbackFailed
    case playbackFailedWithReason(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "语音服务暂未配置，请检查后端 Fish Audio 配置。"
        case .invalidInput(let detail):
            return detail
        case .rateLimited:
            return "语音服务请求过于频繁，请稍后重试。"
        case .timeout:
            return "语音服务响应超时，请稍后重试。"
        case .networkFailed:
            return "语音服务网络连接失败，请检查网络后重试。"
        case .upstreamFailed:
            return "语音服务暂时不可用，请稍后重试。"
        case .emptyAudio:
            return "未检测到有效语音内容。"
        case .microphonePermissionDenied:
            return "需要麦克风权限才能使用语音输入，请在系统设置中开启。"
        case .recorderFailed:
            return "无法启动麦克风录音，请重试。"
        case .playbackFailed:
            return "音频播放失败，请重试。"
        case .playbackFailedWithReason(let reason):
            return "音频播放失败（\(reason)）"
        }
    }
}

protocol LiveAudioServiceProtocol: Sendable {
    func transcribe(
        audioData: Data,
        contentType: String,
        filename: String,
        language: String?
    ) async throws -> AudioTranscriptionResult

    func synthesize(
        text: String,
        format: String,
        referenceID: String?
    ) async throws -> Data
}

private struct AudioTranscribeResponseDTO: Decodable {
    let text: String
    let language: String?
    let durationSeconds: Double?
    let simulated: Bool?

    enum CodingKeys: String, CodingKey {
        case text
        case language
        case durationSeconds = "duration_seconds"
        case simulated
    }
}

private struct AudioSynthesizeRequestDTO: Encodable {
    let text: String
    let format: String
    let referenceID: String?

    enum CodingKeys: String, CodingKey {
        case text
        case format
        case referenceID = "reference_id"
    }
}

struct LiveAudioClient: LiveAudioServiceProtocol {
    private static let directBaseURL = URL(string: "https://api.fish.audio")!
    private static let defaultTTSModel = "s3-pro-free"
    private static let defaultASRModel = "transcribe-1-pro"

    private let auth: LiveAuthSessionCoordinator
    private let session: URLSession

    init(auth: LiveAuthSessionCoordinator, session: URLSession = .shared) {
        self.auth = auth
        self.session = session
    }

    func transcribe(
        audioData: Data,
        contentType: String = "audio/mp4",
        filename: String = "voice.m4a",
        language: String? = nil
    ) async throws -> AudioTranscriptionResult {
        guard !audioData.isEmpty else {
            throw EmberAudioError.emptyAudio
        }

        let boundary = "EmberAudio-\(UUID().uuidString)"
        let multipartBody = Self.buildMultipartBody(
            boundary: boundary,
            audioData: audioData,
            contentType: contentType,
            filename: filename,
            language: language
        )

        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            return try await transcribeDirectly(
                apiKey: userAPIKey,
                boundary: boundary,
                multipartBody: multipartBody,
                language: language
            )
        }

        let request = EmberAuthenticatedRequest(
            method: "POST",
            pathComponents: ["v2", "audio", "transcribe"],
            body: multipartBody,
            contentType: "multipart/form-data; boundary=\(boundary)",
            accept: "application/json",
            idempotency: .idempotentRead
        )

        let response: EmberAPIResponse
        do {
            response = try await auth.authorizedRequest(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EmberAudioError {
            throw error
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch {
            throw EmberAudioError.upstreamFailed
        }
        try Self.validateStatus(response.statusCode)

        guard let decoded = try? JSONDecoder().decode(AudioTranscribeResponseDTO.self, from: response.data) else {
            throw EmberAudioError.upstreamFailed
        }

        return AudioTranscriptionResult(
            text: decoded.text.trimmingCharacters(in: .whitespacesAndNewlines),
            language: decoded.language,
            durationSeconds: decoded.durationSeconds,
            simulated: decoded.simulated ?? false
        )
    }

    func synthesize(
        text: String,
        format: String = "mp3",
        referenceID: String? = nil
    ) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EmberAudioError.invalidInput("播报内容不能为空。")
        }

        let resolvedReferenceID = referenceID ?? FishAudioSettingsStore.currentReferenceIDSnapshot()
        let body = try JSONEncoder().encode(
            AudioSynthesizeRequestDTO(
                text: trimmed,
                format: format,
                referenceID: resolvedReferenceID
            )
        )

        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            return try await synthesizeDirectly(apiKey: userAPIKey, jsonBody: body)
        }

        let accept: String
        switch format {
        case "wav": accept = "audio/wav"
        case "opus": accept = "audio/ogg"
        default: accept = "audio/mpeg"
        }

        let request = EmberAuthenticatedRequest(
            method: "POST",
            pathComponents: ["v2", "audio", "synthesize"],
            body: body,
            contentType: "application/json",
            accept: accept,
            idempotency: .idempotentRead
        )

        let response: EmberAPIResponse
        do {
            response = try await auth.authorizedRequest(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EmberAudioError {
            throw error
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch {
            throw EmberAudioError.upstreamFailed
        }
        try Self.validateStatus(response.statusCode)

        guard !response.data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }
        return response.data
    }

    private func transcribeDirectly(
        apiKey: String,
        boundary: String,
        multipartBody: Data,
        language: String?
    ) async throws -> AudioTranscriptionResult {
        var request = URLRequest(url: Self.directBaseURL.appending(path: "v1/asr"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.defaultASRModel, forHTTPHeaderField: "model")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = multipartBody

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch {
            throw EmberAudioError.networkFailed
        }
        guard let http = response as? HTTPURLResponse else {
            throw EmberAudioError.upstreamFailed
        }
        try Self.validateStatus(http.statusCode)

        guard let decoded = try? JSONDecoder().decode(AudioTranscribeResponseDTO.self, from: data) else {
            throw EmberAudioError.upstreamFailed
        }
        return AudioTranscriptionResult(
            text: decoded.text.trimmingCharacters(in: .whitespacesAndNewlines),
            language: decoded.language ?? language,
            durationSeconds: decoded.durationSeconds,
            simulated: false
        )
    }

    private func synthesizeDirectly(apiKey: String, jsonBody: Data) async throws -> Data {
        var request = URLRequest(url: Self.directBaseURL.appending(path: "v1/tts"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.defaultTTSModel, forHTTPHeaderField: "model")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonBody

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch {
            throw EmberAudioError.networkFailed
        }
        guard let http = response as? HTTPURLResponse else {
            throw EmberAudioError.upstreamFailed
        }
        try Self.validateStatus(http.statusCode)
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("application/json") || contentType.hasPrefix("text/") {
            throw EmberAudioError.upstreamFailed
        }
        guard !data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }
        return data
    }

    private static func mapURLError(_ error: URLError) -> Error {
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return EmberAudioError.timeout
        default:
            return EmberAudioError.networkFailed
        }
    }

    private static func validateStatus(_ statusCode: Int) throws {
        switch statusCode {
        case 200..<300:
            return
        case 400, 413, 422:
            throw EmberAudioError.invalidInput("音频内容无效或超过大小限制。")
        case 429:
            throw EmberAudioError.rateLimited
        case 503:
            throw EmberAudioError.unavailable
        default:
            throw EmberAudioError.upstreamFailed
        }
    }

    static func buildMultipartBody(
        boundary: String,
        audioData: Data,
        contentType: String,
        filename: String,
        language: String?
    ) -> Data {
        var data = Data()
        let lineBreak = "\r\n"

        data.append(Data("--\(boundary)\(lineBreak)".utf8))
        data.append(Data("Content-Disposition: form-data; name=\"audio\"; filename=\"\(filename)\"\(lineBreak)".utf8))
        data.append(Data("Content-Type: \(contentType)\(lineBreak)\(lineBreak)".utf8))
        data.append(audioData)
        data.append(Data(lineBreak.utf8))

        if let language = language?.trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty {
            data.append(Data("--\(boundary)\(lineBreak)".utf8))
            data.append(Data("Content-Disposition: form-data; name=\"language\"\(lineBreak)\(lineBreak)".utf8))
            data.append(Data(language.utf8))
            data.append(Data(lineBreak.utf8))
        }

        data.append(Data("--\(boundary)--\(lineBreak)".utf8))
        return data
    }
}

struct MockAudioService: LiveAudioServiceProtocol {
    func transcribe(
        audioData: Data,
        contentType: String,
        filename: String,
        language: String?
    ) async throws -> AudioTranscriptionResult {
        guard !audioData.isEmpty else { throw EmberAudioError.emptyAudio }
        return AudioTranscriptionResult(
            text: "Simulated voice message (\(audioData.count) bytes)",
            language: language,
            durationSeconds: 1.0,
            simulated: true
        )
    }

    func synthesize(text: String, format: String, referenceID: String?) async throws -> Data {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EmberAudioError.invalidInput("Empty text")
        }
        return Self.minimalSilentWav()
    }

    static func minimalSilentWav(durationMs: Int = 120, sampleRate: UInt32 = 16_000) -> Data {
        let numSamples = max(1, (Int(sampleRate) * durationMs) / 1000)
        let dataBytes = UInt32(numSamples * 2)
        var data = Data(capacity: 44 + Int(dataBytes))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        appendLE(UInt32(36) + dataBytes)
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(Data("data".utf8))
        appendLE(dataBytes)
        data.append(Data(count: Int(dataBytes)))
        return data
    }
}
