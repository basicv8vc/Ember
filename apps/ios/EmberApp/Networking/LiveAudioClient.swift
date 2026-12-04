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

protocol LiveAudioTTSSessionProtocol: AnyObject, Sendable {
    var audioChunks: AsyncThrowingStream<Data, Error> { get }
    func sendText(_ text: String) async throws
    func flush() async throws
    func finish() async throws
    func close()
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

    func synthesizeStream(
        text: String,
        format: String,
        referenceID: String?
    ) async throws -> AsyncThrowingStream<Data, Error>

    func openLiveTTSSession(
        format: String,
        referenceID: String?
    ) async throws -> (any LiveAudioTTSSessionProtocol)?
}

extension LiveAudioServiceProtocol {
    func synthesizeStream(
        text: String,
        format: String,
        referenceID: String?
    ) async throws -> AsyncThrowingStream<Data, Error> {
        let fullData = try await synthesize(text: text, format: format, referenceID: referenceID)
        return AsyncThrowingStream { continuation in
            continuation.yield(fullData)
            continuation.finish()
        }
    }

    func openLiveTTSSession(
        format: String,
        referenceID: String?
    ) async throws -> (any LiveAudioTTSSessionProtocol)? {
        nil
    }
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
    static let byokAPIKeyHeader = "X-Fish-Audio-Key"
    private static let audioRequestTimeout: TimeInterval = 60

    private let auth: LiveAuthSessionCoordinator

    init(auth: LiveAuthSessionCoordinator) {
        self.auth = auth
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

        var additionalHeaders: [String: String] = [:]
        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            additionalHeaders[Self.byokAPIKeyHeader] = userAPIKey
        }

        let request = EmberAuthenticatedRequest(
            method: "POST",
            pathComponents: ["v2", "audio", "transcribe"],
            body: multipartBody,
            contentType: "multipart/form-data; boundary=\(boundary)",
            accept: "application/json",
            idempotency: .idempotentRead,
            additionalHeaders: additionalHeaders,
            timeoutOverride: Self.audioRequestTimeout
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
            text: Self.sanitizeTranscript(decoded.text),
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

        var additionalHeaders: [String: String] = [:]
        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            additionalHeaders[Self.byokAPIKeyHeader] = userAPIKey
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
            idempotency: .idempotentRead,
            additionalHeaders: additionalHeaders,
            timeoutOverride: Self.audioRequestTimeout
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

    func synthesizeStream(
        text: String,
        format: String = "mp3",
        referenceID: String? = nil
    ) async throws -> AsyncThrowingStream<Data, Error> {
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

        var additionalHeaders: [String: String] = [:]
        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            additionalHeaders[Self.byokAPIKeyHeader] = userAPIKey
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
            idempotency: .idempotentRead,
            additionalHeaders: additionalHeaders,
            timeoutOverride: Self.audioRequestTimeout
        )

        let streamResponse: EmberAPIStreamResponse
        do {
            streamResponse = try await auth.authorizedStreamRequest(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EmberAudioError {
            throw error
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch {
            throw EmberAudioError.upstreamFailed
        }
        try Self.validateStatus(streamResponse.statusCode)

        let asyncBytes = streamResponse.bytes
        return AsyncThrowingStream { continuation in
            let readerTask = Task {
                var buffer = Data()
                buffer.reserveCapacity(4096)
                do {
                    for try await byte in asyncBytes {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        buffer.append(byte)
                        if buffer.count >= 4096 {
                            continuation.yield(buffer)
                            buffer = Data()
                            buffer.reserveCapacity(4096)
                        }
                    }
                    if !buffer.isEmpty {
                        continuation.yield(buffer)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let urlError as URLError {
                    continuation.finish(throwing: Self.mapURLError(urlError))
                } catch {
                    continuation.finish(throwing: EmberAudioError.networkFailed)
                }
            }
            continuation.onTermination = { _ in
                readerTask.cancel()
            }
        }
    }

    func openLiveTTSSession(
        format: String = "mp3",
        referenceID: String? = nil
    ) async throws -> (any LiveAudioTTSSessionProtocol)? {
        var additionalHeaders: [String: String] = [:]
        if let userAPIKey = FishAudioSettingsStore.currentAPIKeySnapshot() {
            additionalHeaders[Self.byokAPIKeyHeader] = userAPIKey
        }

        let request = EmberAuthenticatedRequest(
            method: "GET",
            pathComponents: ["v2", "audio", "tts", "live"],
            idempotency: .idempotentRead,
            additionalHeaders: additionalHeaders,
            timeoutOverride: Self.audioRequestTimeout
        )

        let wsRequest: URLRequest
        do {
            wsRequest = try await auth.authorizedWebSocketRequest(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw EmberAudioError.upstreamFailed
        }

        let resolvedReferenceID = referenceID ?? FishAudioSettingsStore.currentReferenceIDSnapshot()
        let session = WebSocketLiveAudioTTSSession(
            request: wsRequest,
            format: format,
            referenceID: resolvedReferenceID
        )
        try await session.start()
        return session
    }

    static func sanitizeTranscript(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<\|[^|<>]+\|>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
        case 504:
            throw EmberAudioError.timeout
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

final class WebSocketLiveAudioTTSSession: LiveAudioTTSSessionProtocol, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let format: String
    private let referenceID: String?
    let audioChunks: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var receiveTask: Task<Void, Never>?

    init(request: URLRequest, format: String, referenceID: String?, session: URLSession = .shared) {
        let wsTask = session.webSocketTask(with: request)
        self.task = wsTask
        self.format = format
        self.referenceID = referenceID

        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        self.audioChunks = AsyncThrowingStream { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation!
    }

    func start() async throws {
        task.resume()
        var payload: [String: Any] = [
            "event": "start",
            "format": format,
        ]
        if let referenceID, !referenceID.isEmpty {
            payload["reference_id"] = referenceID
        }
        try await sendJSON(payload)

        let wsTask = self.task
        let cont = self.continuation
        let loop = Task {
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    switch message {
                    case .data(let data):
                        if !data.isEmpty {
                            cont.yield(data)
                        }
                    case .string(let text):
                        if text.contains("\"finish\"") {
                            cont.finish()
                            return
                        }
                    @unknown default:
                        break
                    }
                } catch is CancellationError {
                    cont.finish()
                    return
                } catch {
                    // Normal socket close after finish ends the stream gracefully.
                    if wsTask.closeCode == .normalClosure {
                        cont.finish()
                    } else {
                        cont.finish(throwing: EmberAudioError.networkFailed)
                    }
                    return
                }
            }
            cont.finish()
        }
        self.receiveTask = loop
        cont.onTermination = { _ in
            loop.cancel()
            wsTask.cancel(with: .normalClosure, reason: nil)
        }
    }

    func sendText(_ text: String) async throws {
        guard !text.isEmpty else { return }
        try await sendJSON(["event": "text", "text": text])
    }

    func flush() async throws {
        try await sendJSON(["event": "flush"])
    }

    func finish() async throws {
        try await sendJSON(["event": "stop"])
    }

    func close() {
        receiveTask?.cancel()
        receiveTask = nil
        continuation.finish()
        task.cancel(with: .normalClosure, reason: nil)
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await task.send(.string(text))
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
