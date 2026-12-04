import AudioToolbox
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
    var onPlaybackStarted: (@MainActor () -> Void)? { get set }
    func play(data: Data) throws
    func beginStream(fileTypeHint: AudioFileTypeID) throws
    func appendStreamChunk(_ data: Data) throws
    func finishStream() throws
    func stop()
}

typealias AVConversationAudioPlayer = AVStreamingAudioPlayer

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
    private var liveSession: (any LiveAudioTTSSessionProtocol)?
    private var activeLiveStreamID: String?
    private var liveSessionReady: Bool = false
    private var liveSessionFailed: Bool = false
    private var liveDeltaBuffer = LiveDeltaSpeechBuffer()
    private var liveQueuedPhrases: [String] = []
    private var liveHasFlushedFirstPhrase: Bool = false
    private var liveShouldFinishAfterReady: Bool = false
    private var liveFinalCacheKey: String?
    private var activePlaybackMessageID: String?
    private var playbackGeneration: Int = 0
    private var audioCache: [String: Data] = [:]
    private var audioCacheOrder: [String] = []
    private var audioCacheBytes: Int = 0
    private static let maxAudioCacheEntries = 12
    private static let maxAudioCacheBytes = 4 * 1024 * 1024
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
        let resolvedPlayer = player ?? AVStreamingAudioPlayer()
        self.player = resolvedPlayer
        self.userDefaults = userDefaults
        resolvedPlayer.onPlaybackStarted = { [weak self] in
            guard let self, let activeID = self.activePlaybackMessageID else { return }
            self.playbackState = .playing(messageID: activeID)
        }
        resolvedPlayer.onFinished = { [weak self] in
            guard let self else { return }
            self.activePlaybackMessageID = nil
            self.playbackState = .idle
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
        playbackGeneration &+= 1
        activePlaybackMessageID = nil
        activeLiveStreamID = nil
        liveSessionReady = false
        liveSessionFailed = false
        liveShouldFinishAfterReady = false
        liveHasFlushedFirstPhrase = false
        liveFinalCacheKey = nil
        liveQueuedPhrases.removeAll()
        liveDeltaBuffer.reset()
        liveSession?.close()
        liveSession = nil
        playbackTask?.cancel()
        playbackTask = nil
        player.stop()
        playbackState = .idle
    }

    static let streamingReplyBubbleID = "conversation-streaming-reply"

    /// Starts a live WebSocket TTS session in parallel with LLM text generation when auto-read is armed.
    func beginLiveReplySpeech(streamID: String) {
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
        guard shouldSpeak else { return }

        voiceError = nil
        stopPlayback()

        let generation = playbackGeneration
        activeLiveStreamID = streamID
        activePlaybackMessageID = Self.streamingReplyBubbleID
        playbackState = .loading(messageID: Self.streamingReplyBubbleID)

        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let openedSession: (any LiveAudioTTSSessionProtocol)?
            do {
                openedSession = try await self.service.openLiveTTSSession(
                    format: "mp3",
                    referenceID: nil
                )
            } catch is CancellationError {
                self.finishPlaybackIfCurrent(generation)
                return
            } catch {
                if self.playbackGeneration == generation {
                    self.liveSessionFailed = true
                    self.playbackState = .idle
                }
                return
            }

            guard !Task.isCancelled, self.playbackGeneration == generation else {
                openedSession?.close()
                return
            }
            guard let session = openedSession else {
                self.liveSessionFailed = true
                self.playbackState = .idle
                return
            }

            self.liveSession = session
            self.liveSessionReady = true
            await self.drainQueuedLivePhrases(generation: generation)

            var accumulated = Data()
            var streamOpened = false
            do {
                for try await chunk in session.audioChunks {
                    guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                    guard !chunk.isEmpty else { continue }
                    accumulated.append(chunk)

                    if !streamOpened {
                        let fileTypeHint = Self.inferStreamFileTypeID(from: chunk)
                        try self.player.beginStream(fileTypeHint: fileTypeHint)
                        streamOpened = true
                    }
                    try self.player.appendStreamChunk(chunk)
                }
            } catch is CancellationError {
                self.finishPlaybackIfCurrent(generation)
                return
            } catch {
                self.player.stop()
                self.liveSession?.close()
                self.liveSession = nil
                self.liveSessionFailed = true
                self.finishPlaybackIfCurrent(generation)
                return
            }

            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            if let cacheKey = self.liveFinalCacheKey, !cacheKey.isEmpty, !accumulated.isEmpty {
                self.cacheAudio(accumulated, for: cacheKey)
            }

            if streamOpened {
                do {
                    try self.player.finishStream()
                    if self.playbackGeneration == generation,
                       let activeID = self.activePlaybackMessageID,
                       self.playbackState == .loading(messageID: activeID) {
                        self.playbackState = .playing(messageID: activeID)
                    }
                } catch {
                    self.finishPlaybackIfCurrent(generation)
                }
            } else {
                self.finishPlaybackIfCurrent(generation)
            }
        }
    }

    /// Feeds an incoming LLM text delta into the active live WebSocket TTS session.
    func appendLiveReplyDelta(_ delta: String, streamID: String) {
        guard activeLiveStreamID == streamID, !liveSessionFailed, !delta.isEmpty else { return }
        let phrases = liveDeltaBuffer.append(delta)
        guard !phrases.isEmpty else { return }
        liveQueuedPhrases.append(contentsOf: phrases)

        if liveSessionReady {
            let generation = playbackGeneration
            Task { @MainActor [weak self] in
                await self?.drainQueuedLivePhrases(generation: generation)
            }
        }
    }

    /// Completes the live TTS session when the LLM turn commits, seamlessly transferring
    /// playback ownership to `committedMessageID` (or falling back to HTTP streaming if WS failed).
    func finishLiveReplySpeech(streamID: String, committedMessageID: String, finalText: String) {
        guard activeLiveStreamID == streamID else { return }
        lastAutoSpokenMessageID = committedMessageID

        let sanitizedFinal = Self.sanitizedSpeechText(from: finalText)
        liveFinalCacheKey = sanitizedFinal

        if liveSessionFailed {
            activeLiveStreamID = nil
            if !sanitizedFinal.isEmpty {
                startPlayback(messageID: committedMessageID, text: finalText)
            }
            return
        }

        // Re-bind the active speaking pill from the streaming bubble ID to the committed message ID.
        activePlaybackMessageID = committedMessageID
        switch playbackState {
        case .loading:
            playbackState = .loading(messageID: committedMessageID)
        case .playing:
            playbackState = .playing(messageID: committedMessageID)
        case .idle:
            break
        }

        if let remainder = liveDeltaBuffer.finish(), !remainder.isEmpty {
            liveQueuedPhrases.append(remainder)
        }
        liveShouldFinishAfterReady = true

        if liveSessionReady {
            let generation = playbackGeneration
            Task { @MainActor [weak self] in
                await self?.drainQueuedLivePhrases(generation: generation)
            }
        }
    }

    /// Cancels an active live TTS session if the SSE turn was interrupted or handed off.
    func cancelLiveReplySpeech(streamID: String) {
        guard activeLiveStreamID == streamID else { return }
        stopPlayback()
    }

    private func drainQueuedLivePhrases(generation: Int) async {
        guard playbackGeneration == generation, let session = liveSession else { return }

        while !liveQueuedPhrases.isEmpty {
            guard playbackGeneration == generation else { return }
            let phrase = liveQueuedPhrases.removeFirst()
            do {
                try await session.sendText(phrase)
                if !liveHasFlushedFirstPhrase {
                    liveHasFlushedFirstPhrase = true
                    try await session.flush()
                }
            } catch {
                liveSessionFailed = true
                return
            }
        }

        if liveShouldFinishAfterReady, playbackGeneration == generation {
            liveShouldFinishAfterReady = false
            do {
                try await session.finish()
            } catch {
                liveSessionFailed = true
            }
        }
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

        let generation = playbackGeneration
        activePlaybackMessageID = messageID

        // Instant replay from in-memory cache (0ms latency, 0 network calls).
        if let cachedAudio = audioCache[sanitizedText] {
            do {
                try player.play(data: cachedAudio)
                if playbackGeneration == generation {
                    playbackState = .playing(messageID: messageID)
                }
            } catch {
                finishPlaybackIfCurrent(generation)
                voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.playbackFailed.localizedDescription
            }
            return
        }

        playbackState = .loading(messageID: messageID)
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let stream: AsyncThrowingStream<Data, Error>
            do {
                stream = try await self.service.synthesizeStream(
                    text: sanitizedText,
                    format: "mp3",
                    referenceID: nil
                )
            } catch is CancellationError {
                self.finishPlaybackIfCurrent(generation)
                return
            } catch {
                self.finishPlaybackIfCurrent(generation)
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.upstreamFailed.localizedDescription
                return
            }

            var accumulated = Data()
            var streamOpened = false
            var streamingFailedBeforeStart = false

            do {
                for try await chunk in stream {
                    guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                    guard !chunk.isEmpty else { continue }
                    accumulated.append(chunk)

                    if streamingFailedBeforeStart {
                        continue
                    }

                    if !streamOpened {
                        let fileTypeHint: AudioFileTypeID = Self.inferStreamFileTypeID(from: chunk)
                        do {
                            try self.player.beginStream(fileTypeHint: fileTypeHint)
                            streamOpened = true
                        } catch {
                            streamingFailedBeforeStart = true
                            continue
                        }
                    }

                    do {
                        try self.player.appendStreamChunk(chunk)
                    } catch {
                        if self.playbackState == .playing(messageID: messageID) {
                            throw error
                        }
                        self.player.stop()
                        streamOpened = false
                        streamingFailedBeforeStart = true
                    }
                }
            } catch is CancellationError {
                self.finishPlaybackIfCurrent(generation)
                return
            } catch {
                self.player.stop()
                self.finishPlaybackIfCurrent(generation)
                self.voiceError = (error as? EmberAudioError)?.localizedDescription
                    ?? EmberAudioError.upstreamFailed.localizedDescription
                return
            }

            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            guard !accumulated.isEmpty else {
                self.player.stop()
                self.finishPlaybackIfCurrent(generation)
                self.voiceError = EmberAudioError.emptyAudio.localizedDescription
                return
            }

            self.cacheAudio(accumulated, for: sanitizedText)

            if streamOpened {
                do {
                    try self.player.finishStream()
                    if self.playbackGeneration == generation,
                       self.playbackState == .loading(messageID: messageID) {
                        self.playbackState = .playing(messageID: messageID)
                    }
                } catch {
                    // Fallback to buffered playback if streaming never started playing.
                    if self.playbackState != .playing(messageID: messageID) {
                        self.playBufferedFallback(accumulated, messageID: messageID, generation: generation)
                    } else {
                        self.finishPlaybackIfCurrent(generation)
                        self.voiceError = (error as? EmberAudioError)?.localizedDescription
                            ?? EmberAudioError.playbackFailed.localizedDescription
                    }
                }
            } else {
                self.playBufferedFallback(accumulated, messageID: messageID, generation: generation)
            }
        }
    }

    private func playBufferedFallback(_ data: Data, messageID: String, generation: Int) {
        guard playbackGeneration == generation else { return }
        do {
            try player.play(data: data)
            if playbackGeneration == generation {
                playbackState = .playing(messageID: messageID)
            }
        } catch {
            finishPlaybackIfCurrent(generation)
            voiceError = (error as? EmberAudioError)?.localizedDescription
                ?? EmberAudioError.playbackFailed.localizedDescription
        }
    }

    private func finishPlaybackIfCurrent(_ generation: Int) {
        guard playbackGeneration == generation else { return }
        activePlaybackMessageID = nil
        playbackState = .idle
    }

    static func inferStreamFileTypeID(from chunk: Data) -> AudioFileTypeID {
        if chunk.count >= 4,
           chunk[0] == 0x52, chunk[1] == 0x49, chunk[2] == 0x46, chunk[3] == 0x46 { // "RIFF"
            return kAudioFileWAVEType
        }
        return kAudioFileMP3Type
    }

    private func cacheAudio(_ data: Data, for chunkText: String) {
        guard !data.isEmpty, data.count <= Self.maxAudioCacheBytes else { return }
        if let existing = audioCache[chunkText] {
            audioCacheBytes -= existing.count
            audioCacheOrder.removeAll { $0 == chunkText }
        }
        audioCache[chunkText] = data
        audioCacheOrder.append(chunkText)
        audioCacheBytes += data.count
        while audioCacheOrder.count > Self.maxAudioCacheEntries || audioCacheBytes > Self.maxAudioCacheBytes {
            let evictedKey = audioCacheOrder.removeFirst()
            if let evicted = audioCache.removeValue(forKey: evictedKey) {
                audioCacheBytes -= evicted.count
            }
        }
    }

    static func sanitizedSpeechText(from raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[SIMULATED] ") {
            cleaned = String(cleaned.dropFirst("[SIMULATED] ".count))
        }
        // Remove fenced code blocks (```...```) so TTS doesn't read raw code syntax.
        cleaned = cleaned.replacingOccurrences(
            of: #"```[\s\S]*?```"#,
            with: "\n",
            options: .regularExpression
        )
        // Convert Markdown links [label](url) to just label.
        cleaned = cleaned.replacingOccurrences(
            of: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#,
            with: "$1",
            options: .regularExpression
        )
        // Strip bare URLs so TTS doesn't spell out https://...
        cleaned = cleaned.replacingOccurrences(
            of: #"https?://\S+"#,
            with: "",
            options: .regularExpression
        )
        // Strip leading Markdown headings, blockquotes, and unordered bullet markers per line.
        cleaned = cleaned.replacingOccurrences(
            of: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s+|[-*•]\s+)"#,
            with: "",
            options: .regularExpression
        )
        // Strip inline emphasis/code delimiters (** __ ~~ `).
        cleaned = cleaned.replacingOccurrences(
            of: #"(\*\*|__|~~|`)"#,
            with: "",
            options: .regularExpression
        )
        // Collapse excessive whitespace while preserving paragraph breaks.
        cleaned = cleaned.replacingOccurrences(
            of: #"[ \t]{2,}"#,
            with: " ",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"\n{3,}"#,
            with: "\n\n",
            options: .regularExpression
        )
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits sanitized speech text into a fast first chunk (~65 chars) for low Time-To-First-Audio
    /// followed by smooth ~180-char chunks along natural sentence/clause boundaries.
    static func speechChunks(
        from text: String,
        firstChunkLimit: Int = 65,
        followupChunkLimit: Int = 180
    ) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > firstChunkLimit else { return [trimmed] }

        let sentences = splitIntoSentenceUnits(trimmed)
        var chunks: [String] = []
        var current = ""

        func currentLimit() -> Int {
            chunks.isEmpty ? firstChunkLimit : followupChunkLimit
        }

        for sentence in sentences {
            let pieces = splitOversizedUnit(sentence, limit: currentLimit())
            for piece in pieces {
                let limit = currentLimit()
                if current.isEmpty {
                    current = piece
                } else {
                    let separator = needsSpaceSeparator(between: current, and: piece) ? " " : ""
                    if current.count + separator.count + piece.count <= limit {
                        current += separator + piece
                    } else {
                        chunks.append(current)
                        current = piece
                    }
                }
            }
        }

        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func splitIntoSentenceUnits(_ text: String) -> [String] {
        var units: [String] = []
        var buffer = ""
        let chars = Array(text)

        for index in chars.indices {
            let ch = chars[index]
            if ch == "\n" {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    units.append(trimmed)
                }
                buffer = ""
                continue
            }

            buffer.append(ch)
            let isStrongTerminator = ch == "。" || ch == "！" || ch == "？" || ch == "!" || ch == "?" || ch == "；" || ch == ";"
            let isEnglishPeriodEnd: Bool = {
                guard ch == "." else { return false }
                let nextIndex = index + 1
                guard nextIndex < chars.count else { return true }
                let next = chars[nextIndex]
                return next == " " || next == "\n" || next == "\t"
            }()

            if isStrongTerminator || isEnglishPeriodEnd {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    units.append(trimmed)
                }
                buffer = ""
            }
        }

        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            units.append(remainder)
        }
        return units
    }

    private static func splitOversizedUnit(_ unit: String, limit: Int) -> [String] {
        guard unit.count > limit else { return [unit] }
        let clauseDelimiters: Set<Character> = ["，", "、", ",", "：", ":"]
        var results: [String] = []
        var remaining = unit

        while remaining.count > limit {
            let prefix = remaining.prefix(limit)
            var splitIndex: String.Index?
            for idx in prefix.indices.reversed() {
                let ch = prefix[idx]
                if clauseDelimiters.contains(ch) {
                    splitIndex = remaining.index(after: idx)
                    break
                }
            }
            if splitIndex == nil {
                for idx in prefix.indices.reversed() {
                    if prefix[idx] == " " {
                        splitIndex = remaining.index(after: idx)
                        break
                    }
                }
            }
            let cut = splitIndex ?? remaining.index(remaining.startIndex, offsetBy: limit)
            let head = String(remaining[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty {
                results.append(head)
            }
            remaining = String(remaining[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !remaining.isEmpty {
            results.append(remaining)
        }
        return results
    }

    private static func needsSpaceSeparator(between lhs: String, and rhs: String) -> Bool {
        guard let last = lhs.last, let first = rhs.first else { return false }
        return last.isASCII && first.isASCII && !last.isWhitespace && !first.isWhitespace
    }
}

/// Incrementally buffers and sanitizes streaming LLM text deltas into clean spoken phrases
/// for real-time WebSocket TTS without speaking raw Markdown or code blocks.
struct LiveDeltaSpeechBuffer {
    private var pending = ""
    private var inFencedCodeBlock = false
    private var backtickRunCount = 0

    mutating func reset() {
        pending = ""
        inFencedCodeBlock = false
        backtickRunCount = 0
    }

    mutating func append(_ delta: String) -> [String] {
        for ch in delta {
            if ch == "`" {
                backtickRunCount += 1
                if backtickRunCount == 3 {
                    inFencedCodeBlock.toggle()
                    backtickRunCount = 0
                }
                continue
            } else {
                backtickRunCount = 0
            }

            if inFencedCodeBlock {
                continue
            }
            if ch == "*" || ch == "_" || ch == "~" {
                continue
            }
            pending.append(ch)
        }

        var emitted: [String] = []
        let flushPunctuation: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "\n", "，", ","]
        if let last = pending.last, flushPunctuation.contains(last) || pending.count >= 28 {
            let cleaned = cleanFragment(pending)
            if !cleaned.isEmpty {
                emitted.append(cleaned)
            }
            pending = ""
        }
        return emitted
    }

    mutating func finish() -> String? {
        let cleaned = cleanFragment(pending)
        pending = ""
        return cleaned.isEmpty ? nil : cleaned
    }

    private func cleanFragment(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(
            of: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#,
            with: "$1",
            options: .regularExpression
        )
        s = s.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(
            of: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s+|[-*•]\s+)"#,
            with: "",
            options: .regularExpression
        )
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
