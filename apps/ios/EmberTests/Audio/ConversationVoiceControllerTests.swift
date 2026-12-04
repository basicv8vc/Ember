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
        var playError: Error?
        private(set) var playedPayloads: [Data] = []
        private(set) var stopCount = 0

        func play(data: Data) throws {
            if let playError { throw playError }
            playedPayloads.append(data)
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
}
