import XCTest

final class ConversationVoiceComposerUITests: XCTestCase {
    @MainActor
    func testComposerSwitchesFromVoiceButtonToSendButtonWhenTyping() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ember-mock-chat-tasks"]
        app.launch()

        let composer = app.textFields["conversation-composer-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Composer input should appear")

        let voiceButton = app.buttons["conversation-voice-input"]
        XCTAssertTrue(voiceButton.waitForExistence(timeout: 5), "Voice mic button should appear when idle")
        XCTAssertFalse(app.buttons["conversation-send"].exists, "Send button should be hidden before typing")

        composer.tap()
        composer.typeText("帮我总结一下今天的会议纪要")

        let sendButton = app.buttons["conversation-send"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5), "Send button should appear when typing")
        XCTAssertTrue(sendButton.isEnabled, "Send button should be enabled with draft text")
        XCTAssertTrue(voiceButton.exists, "Voice mic button should remain visible in expanded two-row composer")

        let screenshot = XCUIScreen.main.screenshot()
        if let outputPath = ProcessInfo.processInfo.environment["EMBER_CAPTURE_TYPING_SCREENSHOT"] {
            try screenshot.pngRepresentation.write(to: URL(fileURLWithPath: outputPath))
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "composer-typing-state"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
