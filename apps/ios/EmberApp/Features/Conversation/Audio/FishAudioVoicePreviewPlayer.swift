import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class FishAudioVoicePreviewPlayer: NSObject, AVAudioPlayerDelegate {
    private static let previewGreeting = "你好，我是 Ember，很高兴见到你。"

    private(set) var activeVoiceKey: String?
    private(set) var isLoading = false
    private(set) var isPlaying = false
    private(set) var errorMessage: String?

    private var audioPlayer: AVAudioPlayer?
    private var fetchTask: Task<Void, Never>?
    private var audioCache: [String: Data] = [:]

    func isActive(for voiceKey: String) -> Bool {
        activeVoiceKey == voiceKey && (isLoading || isPlaying)
    }

    func togglePreview(
        voiceKey: String,
        referenceID: String?,
        sampleAudioURL: String?,
        apiKey: String
    ) {
        if isActive(for: voiceKey) {
            stop()
            return
        }

        stop()
        activeVoiceKey = voiceKey
        isLoading = true
        errorMessage = nil

        let trimmedRef = referenceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRef = (trimmedRef?.isEmpty == false) ? trimmedRef : nil
        let trimmedSample = sampleAudioURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSample = (trimmedSample?.isEmpty == false) ? trimmedSample : nil
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = resolvedSample ?? resolvedRef ?? "__default__"

        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audioData: Data
                if let cached = self.audioCache[cacheKey] {
                    audioData = cached
                } else {
                    audioData = try await Self.loadPreviewAudio(
                        referenceID: resolvedRef,
                        sampleAudioURL: resolvedSample,
                        apiKey: trimmedKey
                    )
                    guard !Task.isCancelled else { return }
                    self.audioCache[cacheKey] = audioData
                }

                guard !Task.isCancelled, self.activeVoiceKey == voiceKey else { return }
                try self.play(data: audioData)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.activeVoiceKey == voiceKey else { return }
                self.isLoading = false
                self.isPlaying = false
                self.activeVoiceKey = nil
                self.errorMessage = (error as? LocalizedError)?.errorDescription ?? "试听失败，请稍后重试"
            }
        }
    }

    func stop() {
        fetchTask?.cancel()
        fetchTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        isLoading = false
        isPlaying = false
        activeVoiceKey = nil
    }

    private func play(data: Data) throws {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)

        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        guard player.play() else {
            throw PreviewError.playbackFailed
        }
        audioPlayer = player
        isLoading = false
        isPlaying = true
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.isPlaying = false
            self.isLoading = false
            self.activeVoiceKey = nil
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.isPlaying = false
            self.isLoading = false
            self.activeVoiceKey = nil
            self.errorMessage = PreviewError.playbackFailed.errorDescription
        }
    }

    private enum PreviewError: LocalizedError {
        case missingAPIKey
        case requestFailed
        case playbackFailed

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "请先填写 Fish Audio API Key 后试听"
            case .requestFailed:
                return "无法加载试听音频"
            case .playbackFailed:
                return "试听播放失败"
            }
        }
    }

    private nonisolated static func loadPreviewAudio(
        referenceID: String?,
        sampleAudioURL: String?,
        apiKey: String
    ) async throws -> Data {
        if let sampleAudioURL, let url = URL(string: sampleAudioURL) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               !data.isEmpty {
                return data
            }
        }

        guard !apiKey.isEmpty else {
            throw PreviewError.missingAPIKey
        }

        guard let url = URL(string: "https://api.fish.audio/v1/tts") else {
            throw PreviewError.requestFailed
        }

        struct TTSPreviewPayload: Encodable {
            let text: String
            let format: String
            let referenceID: String?

            enum CodingKeys: String, CodingKey {
                case text
                case format
                case referenceID = "reference_id"
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("s1", forHTTPHeaderField: "model")
        request.httpBody = try JSONEncoder().encode(
            TTSPreviewPayload(
                text: previewGreeting,
                format: "mp3",
                referenceID: referenceID
            )
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty else {
            throw PreviewError.requestFailed
        }
        return data
    }
}
