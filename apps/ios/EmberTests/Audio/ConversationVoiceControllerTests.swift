import AudioToolbox
import Foundation
import XCTest
@testable import Ember

@MainActor
final class ConversationVoiceControllerTests: XCTestCase {
    private final class StubAudioRecorder: ConversationAudioRecording {
        var permissionGranted = true
        var recordedData = Data([0x01, 0x02, 0x03, 0x04])
        var startError: Error?
        var stopError: Error?
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var cancelCount = 0

        func requestPermission() async -> Bool {
            permissionGranted
        }

        func startRecording() throws {
            startCount += 1
            if let startError { throw startError }
        }

        func currentNormalizedPower() -> CGFloat {
            0.5
        }

        func stopRecording() throws -> Data {
            stopCount += 1
            if let stopError { throw stopError }
            return recordedData
        }

        func cancelRecording() {
            cancelCount += 1
        }
    }

    private final class StubAudioPlayer: ConversationAudioPlaying {
        var onFinished: (@MainActor () -> Void)?
        var onPlaybackStarted: (@MainActor () -> Void)?
        var playError: Error?
        private(set) var playedPayloads: [Data] = []
        private(set) var streamedChunks: [Data] = []
        private(set) var streamBeginCount = 0
        private(set) var streamFinishCount = 0
        private(set) var stopCount = 0

        func play(data: Data) throws {
            if let playError { throw playError }
            playedPayloads.append(data)
            onPlaybackStarted?()
        }

        func beginStream(fileTypeHint: AudioFileTypeID) throws {
            if let playError { throw playError }
            streamBeginCount += 1
        }

        func appendStreamChunk(_ data: Data) throws {
            if let playError { throw playError }
            streamedChunks.append(data)
            if streamedChunks.count == 1 {
                onPlaybackStarted?()
            }
        }

        func finishStream() throws {
            if let playError { throw playError }
            streamFinishCount += 1
            playedPayloads.append(streamedChunks.reduce(Data(), +))
        }

        func stop() {
            stopCount += 1
        }
    }

    private actor StubAudioService: LiveAudioServiceProtocol {
        var transcript = "你好 Ember"
        var synthesizedData = MockAudioService.minimalSilentWav()
        var transcribeError: Error?
        var synthesizeError: Error?
        private(set) var synthesizedTexts: [String] = []

        func transcribe(
            audioData: Data,
            contentType: String,
            filename: String,
            language: String?
        ) async throws -> AudioTranscriptionResult {
            if let transcribeError { throw transcribeError }
            return AudioTranscriptionResult(
                text: transcript,
                language: language,
                durationSeconds: 1.5,
                simulated: false
            )
        }

        func setSynthesizeError(_ error: Error?) {
            synthesizeError = error
        }

        func synthesize(text: String, format: String, referenceID: String?) async throws -> Data {
            synthesizedTexts.append(text)
            if let synthesizeError { throw synthesizeError }
            return synthesizedData
        }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ConversationVoiceControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    func testVoiceRecordingTranscribesDeliversTextAndArmsAutoSpeak() async throws {
        let recorder = StubAudioRecorder()
        let player = StubAudioPlayer()
        let service = StubAudioService()
        let defaults = makeIsolatedDefaults()
        let controller = ConversationVoiceController(
            service: service,
            recorder: recorder,
            player: player,
            userDefaults: defaults
        )

        var deliveredTranscript: String?
        controller.toggleRecording { deliveredTranscript = $0 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.recordingState, .recording)
        XCTAssertEqual(recorder.startCount, 1)

        controller.toggleRecording { deliveredTranscript = $0 }
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(controller.recordingState, .idle)
        XCTAssertEqual(deliveredTranscript, "你好 Ember")
        XCTAssertTrue(controller.pendingAutoSpeakNextReply)
        XCTAssertNil(controller.voiceError)

        // When Ember replies, auto-speak triggers once for that reply.
        controller.maybeAutoSpeakLatestReply(messageID: "msg-1", text: "[SIMULATED] 你好，有什么可以帮你？")
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(controller.pendingAutoSpeakNextReply)
        XCTAssertEqual(controller.playbackState, .playing(messageID: "msg-1"))
        XCTAssertEqual(player.playedPayloads.count, 1)
        let texts = await service.synthesizedTexts
        XCTAssertEqual(texts, ["你好，有什么可以帮你？"])

        // Finishing playback returns state to idle.
        player.onFinished?()
        XCTAssertEqual(controller.playbackState, .idle)
    }

    func testAutoSpeakDisabledSkipsAutomaticPlaybackButAllowsManualToggle() async throws {
        let recorder = StubAudioRecorder()
        let player = StubAudioPlayer()
        let service = StubAudioService()
        let defaults = makeIsolatedDefaults()
        let controller = ConversationVoiceController(
            service: service,
            recorder: recorder,
            player: player,
            userDefaults: defaults
        )
        controller.autoSpeakVoiceReplies = false

        controller.toggleRecording { _ in }
        try await Task.sleep(for: .milliseconds(30))
        controller.toggleRecording { _ in }
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(controller.pendingAutoSpeakNextReply)
        controller.maybeAutoSpeakLatestReply(messageID: "msg-2", text: "Reply text")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.playbackState, .idle)
        XCTAssertTrue(player.playedPayloads.isEmpty)

        // Manual toggle still works and second tap stops playback.
        controller.togglePlayback(messageID: "msg-2", text: "Reply text")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.playbackState, .playing(messageID: "msg-2"))

        controller.togglePlayback(messageID: "msg-2", text: "Reply text")
        XCTAssertEqual(controller.playbackState, .idle)
        XCTAssertGreaterThanOrEqual(player.stopCount, 1)
    }

    func testDeniedMicrophonePermissionReportsUserFriendlyError() async throws {
        let recorder = StubAudioRecorder()
        recorder.permissionGranted = false
        let controller = ConversationVoiceController(
            service: StubAudioService(),
            recorder: recorder,
            player: StubAudioPlayer(),
            userDefaults: makeIsolatedDefaults()
        )

        controller.toggleRecording { _ in
            XCTFail("Should not deliver transcript when mic permission denied")
        }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.recordingState, .idle)
        XCTAssertEqual(controller.voiceError, EmberAudioError.microphonePermissionDenied.localizedDescription)
    }

    func testMultipartBodyContainsAudioFieldAndOptionalLanguage() {
        let body = LiveAudioClient.buildMultipartBody(
            boundary: "TestBoundary",
            audioData: Data([0xAA, 0xBB]),
            contentType: "audio/mp4",
            filename: "voice.m4a",
            language: "zh"
        )
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"audio\"; filename=\"voice.m4a\""))
        XCTAssertTrue(text.contains("Content-Type: audio/mp4"))
        XCTAssertTrue(text.contains("name=\"language\""))
        XCTAssertTrue(text.contains("\r\nzh\r\n"))
        XCTAssertTrue(text.contains("--TestBoundary--"))
    }

    func testInferAudioFormatDetectsWavAndDefaultsToMp3() {
        let wav = MockAudioService.minimalSilentWav()
        let wavFormat = AVConversationAudioPlayer.inferAudioFormat(from: wav)
        XCTAssertEqual(wavFormat.fileExtension, "wav")

        let mp3 = Data([0xFF, 0xFB, 0x90, 0x00])
        let mp3Format = AVConversationAudioPlayer.inferAudioFormat(from: mp3)
        XCTAssertEqual(mp3Format.fileExtension, "mp3")
    }

    func testSynthesizeNetworkFailureDoesNotReportPlaybackFailed() async throws {
        let service = StubAudioService()
        await service.setSynthesizeError(URLError(.timedOut))
        let controller = ConversationVoiceController(
            service: service,
            recorder: StubAudioRecorder(),
            player: StubAudioPlayer(),
            userDefaults: makeIsolatedDefaults()
        )

        controller.togglePlayback(messageID: "msg-timeout", text: "Hello")
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(controller.playbackState, .idle)
        XCTAssertEqual(controller.voiceError, EmberAudioError.upstreamFailed.localizedDescription)
    }

    func testSanitizeTranscriptStripsFishAudioSpeakerTags() {
        XCTAssertEqual(
            LiveAudioClient.sanitizeTranscript("<|speaker:0|>你好，我是 Ember。"),
            "你好，我是 Ember。"
        )
        XCTAssertEqual(
            LiveAudioClient.sanitizeTranscript("  <|speaker:1|>Hello <|pause|> world  "),
            "Hello  world"
        )
    }

    func testSanitizedSpeechTextCleansMarkdownAndUrls() {
        let raw = """
        ### 总结
        - 请查看 **Fish Audio** 文档：[官方文档](https://fish.audio/docs)
        - 版本 `0.1.0` 已上线，详情见 https://example.com/release

        ```swift
        print("hidden code")
        ```
        """
        let cleaned = ConversationVoiceController.sanitizedSpeechText(from: raw)
        XCTAssertTrue(cleaned.contains("总结"))
        XCTAssertTrue(cleaned.contains("Fish Audio"))
        XCTAssertTrue(cleaned.contains("官方文档"))
        XCTAssertTrue(cleaned.contains("0.1.0"))
        XCTAssertFalse(cleaned.contains("**"))
        XCTAssertFalse(cleaned.contains("```"))
        XCTAssertFalse(cleaned.contains("hidden code"))
        XCTAssertFalse(cleaned.contains("https://"))
    }

    func testSpeechChunksProduceFastFirstChunkAndLargerFollowups() {
        let longText = "第一句简短开场。第二句继续说明一些背景情况，方便我们验证分段逻辑是否自然。第三句则是一段稍微长一点的内容，用来测试后续分片能够合并到一百八十字左右，避免频繁切分导致停顿过多。第四句总结全文，确保所有句子都被完整保留下来。"
        let chunks = ConversationVoiceController.speechChunks(from: longText)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertLessThanOrEqual(chunks[0].count, 65)
        XCTAssertTrue(chunks[0].hasPrefix("第一句简短开场。"))
        XCTAssertEqual(chunks.joined(), longText)
    }

    func testSingleRequestStreamingPlaysProgressivelyAndCachesReplay() async throws {
        let service = StubAudioService()
        let player = StubAudioPlayer()
        let controller = ConversationVoiceController(
            service: service,
            recorder: StubAudioRecorder(),
            player: player,
            userDefaults: makeIsolatedDefaults()
        )

        let text = "第一句先马上出声，让用户几乎立刻听到回复。第二句和第三句都在同一次流式请求里连续返回，彻底保证音色一致和语调连贯。"
        controller.togglePlayback(messageID: "msg-stream", text: text)
        try await Task.sleep(for: .milliseconds(60))

        // Entire reply uses a single TTS request (no voice drift) and streams progressively.
        XCTAssertEqual(controller.playbackState, .playing(messageID: "msg-stream"))
        XCTAssertEqual(player.streamBeginCount, 1)
        XCTAssertEqual(player.streamFinishCount, 1)
        let firstCallCount = await service.synthesizedTexts.count
        XCTAssertEqual(firstCallCount, 1)

        // Finishing stream playback returns to idle synchronously.
        player.onFinished?()
        XCTAssertEqual(controller.playbackState, .idle)

        // Replaying the same message plays immediately from in-memory cache (0 new API calls).
        controller.togglePlayback(messageID: "msg-stream", text: text)
        XCTAssertEqual(controller.playbackState, .playing(messageID: "msg-stream"))
        let replayCallCount = await service.synthesizedTexts.count
        XCTAssertEqual(replayCallCount, 1)
        controller.stopPlayback()
    }

    private final class StubLiveTTSSession: LiveAudioTTSSessionProtocol, @unchecked Sendable {
        let audioChunks: AsyncThrowingStream<Data, Error>
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private(set) var sentTexts: [String] = []
        private(set) var flushCount = 0
        private(set) var finishCount = 0
        private(set) var closeCount = 0

        init() {
            var cont: AsyncThrowingStream<Data, Error>.Continuation?
            self.audioChunks = AsyncThrowingStream { cont = $0 }
            self.continuation = cont!
        }

        func sendText(_ text: String) async throws {
            sentTexts.append(text)
            continuation.yield(MockAudioService.minimalSilentWav())
        }

        func flush() async throws {
            flushCount += 1
        }

        func finish() async throws {
            finishCount += 1
            continuation.finish()
        }

        func close() {
            closeCount += 1
            continuation.finish()
        }
    }

    private actor StubLiveAudioService: LiveAudioServiceProtocol {
        let liveSession: StubLiveTTSSession
        init(liveSession: StubLiveTTSSession) { self.liveSession = liveSession }

        func transcribe(audioData: Data, contentType: String, filename: String, language: String?) async throws -> AudioTranscriptionResult {
            AudioTranscriptionResult(text: "ok", language: nil, durationSeconds: 1, simulated: false)
        }

        func synthesize(text: String, format: String, referenceID: String?) async throws -> Data {
            MockAudioService.minimalSilentWav()
        }

        func openLiveTTSSession(format: String, referenceID: String?) async throws -> (any LiveAudioTTSSessionProtocol)? {
            liveSession
        }
    }

    func testLiveReplyDeltasStreamIntoWebSocketTTSAndTransferToCommittedMessageID() async throws {
        let liveSession = StubLiveTTSSession()
        let service = StubLiveAudioService(liveSession: liveSession)
        let player = StubAudioPlayer()
        let controller = ConversationVoiceController(
            service: service,
            recorder: StubAudioRecorder(),
            player: player,
            userDefaults: makeIsolatedDefaults()
        )
        controller.autoReadMode = .always

        controller.beginLiveReplySpeech(streamID: "turn-1")
        controller.appendLiveReplyDelta("你好，**Ember**。", streamID: "turn-1")
        controller.appendLiveReplyDelta("```swift\nlet x = 1\n```接下来继续说。", streamID: "turn-1")
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.playbackState, .playing(messageID: ConversationVoiceController.streamingReplyBubbleID))
        XCTAssertEqual(liveSession.sentTexts, ["你好，Ember。", "接下来继续说。"])
        XCTAssertEqual(liveSession.flushCount, 1)

        controller.finishLiveReplySpeech(
            streamID: "turn-1",
            committedMessageID: "msg-committed-1",
            finalText: "你好，**Ember**。接下来继续说。"
        )
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.playbackState, .playing(messageID: "msg-committed-1"))
        XCTAssertEqual(liveSession.finishCount, 1)

        player.onFinished?()
        XCTAssertEqual(controller.playbackState, .idle)
    }
}
