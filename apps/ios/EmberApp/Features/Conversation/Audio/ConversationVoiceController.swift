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
        guard newRecorder.prepareToRecord(), newRecorder.record() else {
            try? FileManager.default.removeItem(at: url)
            throw EmberAudioError.recorderFailed
        }

        recorder = newRecorder
        recordingURL = url
    }

    func stopRecording() throws -> Data {
        guard let activeRecorder = recorder, let url = recordingURL else {
            throw EmberAudioError.emptyAudio
        }
        activeRecorder.stop()
        recorder = nil
        recordingURL = nil
        defer { try? FileManager.default.removeItem(at: url) }

        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }
        return data
    }

    func cancelRecording() {
        recorder?.stop()
        recorder = nil
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
    }
}

@MainActor
final class AVConversationAudioPlayer: NSObject, ConversationAudioPlaying, AVAudioPlayerDelegate {
    var onFinished: (@MainActor () -> Void)?
    private var player: AVAudioPlayer?

    func play(data: Data) throws {
        stop()

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true)

        let audioPlayer = try AVAudioPlayer(data: data)
        audioPlayer.delegate = self
        guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
            throw EmberAudioError.playbackFailed
        }
        player = audioPlayer
    }

    func stop() {
        player?.stop()
        player = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.onFinished?()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.onFinished?()
        }
    }
}

@MainActor @Observable
final class ConversationVoiceController {
    private static let autoSpeakDefaultsKey = "ember.voice.autoSpeakVoiceReplies"

    private let service: any LiveAudioServiceProtocol
    private let recorder: any ConversationAudioRecording
    private let player: any ConversationAudioPlaying
    private let userDefaults: UserDefaults

    private var transcribeTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var lastAutoSpokenMessageID: String?

    private(set) var recordingState: ConversationVoiceRecordingState = .idle
    private(set) var playbackState: ConversationVoicePlaybackState = .idle
    private(set) var voiceError: String?
    private(set) var pendingAutoSpeakNextReply = false

    var autoSpeakVoiceReplies: Bool {
        get {
            if userDefaults.object(forKey: Self.autoSpeakDefaultsKey) == nil {
                return true
            }
            return userDefaults.bool(forKey: Self.autoSpeakDefaultsKey)
        }
        set {
            userDefaults.set(newValue, forKey: Self.autoSpeakDefaultsKey)
            if userDefaults === UserDefaults.standard {
                FishAudioSettingsStore.shared.setAutoSpeakVoiceReplies(newValue)
            }
            if !newValue {
                pendingAutoSpeakNextReply = false
            }
        }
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
            stopAndTranscribeFlow(onTranscriptReady: onTranscriptReady)
        case .transcribing:
            return
        }
    }

    func cancelRecording() {
        transcribeTask?.cancel()
        transcribeTask = nil
        recorder.cancelRecording()
        recordingState = .idle
    }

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
        guard pendingAutoSpeakNextReply else { return }
        pendingAutoSpeakNextReply = false
        guard autoSpeakVoiceReplies,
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
            } catch {
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.recorderFailed.localizedDescription
                self.recordingState = .idle
            }
        }
    }

    private func stopAndTranscribeFlow(onTranscriptReady: @escaping @MainActor (String) -> Void) {
        voiceError = nil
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
                if self.autoSpeakVoiceReplies {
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
            do {
                let audioData = try await self.service.synthesize(
                    text: sanitizedText,
                    format: "mp3",
                    referenceID: nil
                )
                guard !Task.isCancelled else { return }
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
