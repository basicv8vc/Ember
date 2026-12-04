import AVFoundation
import Foundation
import Observation

enum ConversationVoiceRecordingState: Equatable, Sendable {
    case idle
    case recording
    case transcribing
}

enum ConversationVoicePlaybackState: Equatable, Sendable {
    case idle
    case loading(messageID: String)
    case playing(messageID: String)

    var activeMessageID: String? {
        switch self {
        case .idle:
            return nil
        case .loading(let id), .playing(let id):
            return id
        }
    }
}

@MainActor
protocol ConversationAudioRecording: AnyObject {
    func requestPermission() async -> Bool
    func startRecording() throws
    func currentNormalizedPower() -> CGFloat
    func stopRecording() throws -> Data
    func cancelRecording()
}

@MainActor
protocol ConversationAudioPlaying: AnyObject {
    var onFinished: (@MainActor () -> Void)? { get set }
    func play(data: Data) throws
    func stop()
}

@MainActor
final class AVConversationAudioRecorder: NSObject, ConversationAudioRecording {
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?

    func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func startRecording() throws {
        cancelRecording()

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ember-voice-\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        let newRecorder = try AVAudioRecorder(url: url, settings: settings)
        newRecorder.isMeteringEnabled = true
        guard newRecorder.prepareToRecord(), newRecorder.record() else {
            try? FileManager.default.removeItem(at: url)
            throw EmberAudioError.recorderFailed
        }

        recorder = newRecorder
        recordingURL = url
    }

    func currentNormalizedPower() -> CGFloat {
        guard let activeRecorder = recorder, activeRecorder.isRecording else { return 0.12 }
        activeRecorder.updateMeters()
        let db = activeRecorder.averagePower(forChannel: 0) // -160...0 dB
        let clamped = max(-55.0, min(0.0, db))
        let normalized = (clamped + 55.0) / 55.0
        return CGFloat(max(0.12, min(1.0, normalized)))
    }

    func stopRecording() throws -> Data {
        guard let activeRecorder = recorder, let url = recordingURL else {
            throw EmberAudioError.emptyAudio
        }
        activeRecorder.stop()
        recorder = nil
        recordingURL = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        defer { try? FileManager.default.removeItem(at: url) }

        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }
        return data
    }

    func cancelRecording() {
        let wasRecording = recorder != nil
        recorder?.stop()
        recorder = nil
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
        if wasRecording {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

@MainActor
final class AVConversationAudioPlayer: NSObject, ConversationAudioPlaying, AVAudioPlayerDelegate {
    var onFinished: (@MainActor () -> Void)?
    private var player: AVAudioPlayer?
    private var tempFileURL: URL?

    func play(data: Data) throws {
        stop()

        guard !data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            let nsError = error as NSError
            throw EmberAudioError.playbackFailedWithReason("音频会话异常 \(nsError.code)")
        }

        let format = Self.inferAudioFormat(from: data)
        let audioPlayer: AVAudioPlayer
        if let inMemoryPlayer = try? AVAudioPlayer(data: data, fileTypeHint: format.fileTypeHint) {
            audioPlayer = inMemoryPlayer
        } else {
            do {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ember-tts-\(UUID().uuidString).\(format.fileExtension)")
                try data.write(to: url, options: .atomic)
                tempFileURL = url
                audioPlayer = try AVAudioPlayer(contentsOf: url, fileTypeHint: format.fileTypeHint)
            } catch {
                cleanupTempFile()
                let nsError = error as NSError
                throw EmberAudioError.playbackFailedWithReason("解码失败 \(nsError.code)")
            }
        }

        audioPlayer.delegate = self
        guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
            cleanupTempFile()
            throw EmberAudioError.playbackFailed
        }
        player = audioPlayer
    }

    func stop() {
        player?.stop()
        player = nil
        cleanupTempFile()
    }

    private func cleanupTempFile() {
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
            tempFileURL = nil
        }
    }

    static func inferAudioFormat(from data: Data) -> (fileTypeHint: String, fileExtension: String) {
        if data.count >= 4,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46 { // "RIFF"
            return (AVFileType.wav.rawValue, "wav")
        }
        return (AVFileType.mp3.rawValue, "mp3")
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.cleanupTempFile()
            self.onFinished?()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.cleanupTempFile()
            self.onFinished?()
        }
    }
}

@MainActor @Observable
final class ConversationVoiceController {
    private static let autoSpeakDefaultsKey = "ember.voice.autoSpeakVoiceReplies"
    private static let autoReadModeDefaultsKey = "ember.voice.autoReadMode"

    private let service: any LiveAudioServiceProtocol
    private let recorder: any ConversationAudioRecording
    private let player: any ConversationAudioPlaying
    private let userDefaults: UserDefaults

    private var transcribeTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var meteringTask: Task<Void, Never>?
    private var recordingStartedAt: Date?
    private var lastAutoSpokenMessageID: String?

    private(set) var recordingState: ConversationVoiceRecordingState = .idle
    private(set) var recordingDuration: TimeInterval = 0
    private(set) var recordingAudioLevels: [CGFloat] = Array(repeating: 0.0, count: 44)
    private(set) var playbackState: ConversationVoicePlaybackState = .idle
    private(set) var voiceError: String?
    private(set) var pendingAutoSpeakNextReply = false

    var autoReadMode: EmberVoiceAutoReadMode {
        get {
            if let raw = userDefaults.string(forKey: Self.autoReadModeDefaultsKey),
               let parsed = EmberVoiceAutoReadMode(rawValue: raw) {
                return parsed
            }
            if userDefaults.object(forKey: Self.autoSpeakDefaultsKey) != nil {
                return userDefaults.bool(forKey: Self.autoSpeakDefaultsKey) ? .voiceInputOnly : .off
            }
            return .voiceInputOnly
        }
        set {
            userDefaults.set(newValue.rawValue, forKey: Self.autoReadModeDefaultsKey)
            userDefaults.set(newValue != .off, forKey: Self.autoSpeakDefaultsKey)
            if userDefaults === UserDefaults.standard {
                FishAudioSettingsStore.shared.setAutoReadMode(newValue)
            }
            if newValue == .off {
                pendingAutoSpeakNextReply = false
            }
        }
    }

    var autoSpeakVoiceReplies: Bool {
        get { autoReadMode != .off }
        set { autoReadMode = newValue ? .voiceInputOnly : .off }
    }

    init(
        service: any LiveAudioServiceProtocol,
        recorder: (any ConversationAudioRecording)? = nil,
        player: (any ConversationAudioPlaying)? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.service = service
        self.recorder = recorder ?? AVConversationAudioRecorder()
        let resolvedPlayer = player ?? AVConversationAudioPlayer()
        self.player = resolvedPlayer
        self.userDefaults = userDefaults
        resolvedPlayer.onFinished = { [weak self] in
            self?.playbackState = .idle
        }
    }

    func dismissVoiceError() {
        voiceError = nil
    }

    func toggleRecording(onTranscriptReady: @escaping @MainActor (String) -> Void) {
        switch recordingState {
        case .idle:
            startRecordingFlow()
        case .recording:
            stopAndTranscribeFlow(armAutoSpeak: true, onTranscriptReady: onTranscriptReady)
        case .transcribing:
            return
        }
    }

    func cancelRecording() {
        stopMetering()
        transcribeTask?.cancel()
        transcribeTask = nil
        recorder.cancelRecording()
        recordingState = .idle
    }

    #if DEBUG
    func seedMockRecordingPreview() {
        stopMetering()
        recordingState = .recording
        recordingDuration = 8
        recordingAudioLevels = Array(repeating: CGFloat(0.0), count: 31) + [
            0.35, 0.72, 0.94, 0.80, 0.98, 0.86, 0.76, 0.58, 0.28, 0.46, 0.34, 0.22, 0.0,
        ]
    }
    #endif

    func togglePlayback(messageID: String, text: String) {
        if playbackState.activeMessageID == messageID {
            stopPlayback()
            return
        }
        startPlayback(messageID: messageID, text: text)
    }

    func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        player.stop()
        playbackState = .idle
    }

    func maybeAutoSpeakLatestReply(messageID: String, text: String) {
        let shouldSpeak: Bool
        switch autoReadMode {
        case .always:
            shouldSpeak = true
            pendingAutoSpeakNextReply = false
        case .voiceInputOnly:
            shouldSpeak = pendingAutoSpeakNextReply
            pendingAutoSpeakNextReply = false
        case .off:
            shouldSpeak = false
            pendingAutoSpeakNextReply = false
        }
        guard shouldSpeak,
              messageID != lastAutoSpokenMessageID,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        lastAutoSpokenMessageID = messageID
        startPlayback(messageID: messageID, text: text)
    }

    func stopAll() {
        pendingAutoSpeakNextReply = false
        cancelRecording()
        stopPlayback()
        voiceError = nil
    }

    private func startRecordingFlow() {
        voiceError = nil
        stopPlayback()

        transcribeTask?.cancel()
        transcribeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.recorder.requestPermission()
            guard !Task.isCancelled else { return }
            guard granted else {
                self.voiceError = EmberAudioError.microphonePermissionDenied.localizedDescription
                self.recordingState = .idle
                return
            }

            do {
                try self.recorder.startRecording()
                self.recordingState = .recording
                self.startMetering()
            } catch {
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.recorderFailed.localizedDescription
                self.recordingState = .idle
            }
        }
    }

    private func startMetering() {
        stopMetering()
        recordingStartedAt = Date()
        recordingDuration = 0
        recordingAudioLevels = Array(repeating: 0.0, count: 44)
        meteringTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.recordingState == .recording {
                if let started = self.recordingStartedAt {
                    self.recordingDuration = max(0, Date().timeIntervalSince(started))
                }
                let rawLevel = self.recorder.currentNormalizedPower()
                let level: CGFloat = rawLevel <= 0.14 ? 0.0 : rawLevel
                var next = self.recordingAudioLevels
                if next.count >= 44 {
                    next.removeFirst()
                }
                next.append(level)
                self.recordingAudioLevels = next
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func stopMetering() {
        meteringTask?.cancel()
        meteringTask = nil
        recordingStartedAt = nil
        recordingDuration = 0
    }

    private func stopAndTranscribeFlow(
        armAutoSpeak: Bool,
        onTranscriptReady: @escaping @MainActor (String) -> Void
    ) {
        voiceError = nil
        stopMetering()
        let audioData: Data
        do {
            audioData = try recorder.stopRecording()
        } catch {
            recordingState = .idle
            voiceError = (error as? EmberAudioError)?.localizedDescription
                ?? EmberAudioError.emptyAudio.localizedDescription
            return
        }

        recordingState = .transcribing
        transcribeTask?.cancel()
        transcribeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recordingState = .idle }
            do {
                let result = try await self.service.transcribe(
                    audioData: audioData,
                    contentType: "audio/mp4",
                    filename: "voice.m4a",
                    language: nil
                )
                guard !Task.isCancelled else { return }
                let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.voiceError = EmberAudioError.emptyAudio.localizedDescription
                    return
                }
                if armAutoSpeak && self.autoSpeakVoiceReplies {
                    self.pendingAutoSpeakNextReply = true
                }
                onTranscriptReady(trimmed)
            } catch is CancellationError {
                return
            } catch {
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.upstreamFailed.localizedDescription
            }
        }
    }

    private func startPlayback(messageID: String, text: String) {
        voiceError = nil
        stopPlayback()

        let sanitizedText = Self.sanitizedSpeechText(from: text)
        guard !sanitizedText.isEmpty else { return }

        playbackState = .loading(messageID: messageID)
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let audioData: Data
            do {
                audioData = try await self.service.synthesize(
                    text: sanitizedText,
                    format: "mp3",
                    referenceID: nil
                )
            } catch is CancellationError {
                self.playbackState = .idle
                return
            } catch {
                self.playbackState = .idle
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.upstreamFailed.localizedDescription
                return
            }

            guard !Task.isCancelled else { return }
            do {
                try self.player.play(data: audioData)
                self.playbackState = .playing(messageID: messageID)
            } catch is CancellationError {
                self.playbackState = .idle
            } catch {
                self.playbackState = .idle
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.playbackFailed.localizedDescription
            }
        }
    }

    static func sanitizedSpeechText(from raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[SIMULATED] ") {
            cleaned = String(cleaned.dropFirst("[SIMULATED] ".count))
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
