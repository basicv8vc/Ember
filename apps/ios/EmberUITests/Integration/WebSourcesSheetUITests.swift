import XCTest

@MainActor
final class WebSourcesSheetUITests: XCTestCase {
    func testSingleMultiplePartialSourcesSheetSafariRoundTripAndScrollPreservation() {
        let app = XCUIApplication()
        launch(
            app,
            arguments: [
                "--ember-mock-chat-tasks",
                "--ember-mock-chat-tasks-reset",
                "--ember-mock-web-sources",
            ],
            locale: "en"
        )

        let timeline = app.scrollViews["conversation-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 12))

        // 1. Bottom message shows a single-source compact pill ("1 source").
        let singleTrigger = app.buttons
            .matching(identifier: "conversation-web-sources-card")
            .matching(NSPredicate(format: "label == %@", "1 source"))
            .firstMatch
        XCTAssertTrue(singleTrigger.waitForExistence(timeout: 10))
        XCTAssertTrue(singleTrigger.isHittable)
        XCTAssertGreaterThanOrEqual(singleTrigger.frame.height, 44)

        singleTrigger.tap()

        let sheet = app.otherElements["conversation-web-sources-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "Tapping single-source pill must open the sources sheet.")
        XCTAssertTrue(sheet.staticTexts["Sources (1)"].waitForExistence(timeout: 3))

        let singleRow = sheet.buttons["conversation-web-source-row-1"]
        XCTAssertTrue(singleRow.waitForExistence(timeout: 3))
        XCTAssertTrue(singleRow.label.contains("SFSafariViewController"))
        XCTAssertTrue(singleRow.label.contains("developer.apple.com"))
        XCTAssertTrue(singleRow.label.contains("Read"))

        sheet.buttons["conversation-web-sources-close"].tap()
        let sheetDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: sheet
        )
        wait(for: [sheetDismissed], timeout: 5)

        // 2. Scroll upward in the long conversation until Jump to Latest and the 5-source Partial trigger appear.
        let jumpButton = app.buttons["conversation-jump-to-latest"]
        let partialTrigger = app.buttons
            .matching(identifier: "conversation-web-sources-card")
            .matching(NSPredicate(format: "label == %@", "5 sources, Partial"))
            .firstMatch

        let composer = app.textFields["conversation-composer-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        for _ in 0..<8 {
            if jumpButton.exists &&
                partialTrigger.exists &&
                partialTrigger.isHittable &&
                partialTrigger.frame.minY > 190 &&
                partialTrigger.frame.maxY < composer.frame.minY - 12 {
                break
            }
            timeline.swipeDown()
        }
        XCTAssertTrue(jumpButton.waitForExistence(timeout: 5), "Jump to Latest must appear when scrolled up.")
        XCTAssertTrue(partialTrigger.waitForExistence(timeout: 5), "Earlier 5-source Partial pill must be reachable.")
        XCTAssertTrue(partialTrigger.isHittable)
        let preOpenTriggerY = partialTrigger.frame.minY

        // 3. Open the 5-source Partial sheet and verify all 5 rows + VoiceOver accessibility labels.
        partialTrigger.tap()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Sources (5)"].waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.staticTexts["Partial"].waitForExistence(timeout: 3))

        let row1 = sheet.buttons["conversation-web-source-row-1"]
        let row2 = sheet.buttons["conversation-web-source-row-2"]
        let row5 = sheet.buttons["conversation-web-source-row-5"]
        XCTAssertTrue(row1.waitForExistence(timeout: 3))
        XCTAssertTrue(row2.exists)
        XCTAssertTrue(row5.exists)
        XCTAssertTrue(row1.label.contains("Read"))
        XCTAssertTrue(row1.label.contains("developers.cloudflare.com"))
        XCTAssertTrue(row2.label.contains("Search result"))
        XCTAssertTrue(row2.label.contains("docs.swift.org"))
        capture(app, name: "web-sources-sheet-en-light")

        // 4. Tap row 1 to open in-app Safari, then close Safari and verify we return to the Sources Sheet.
        row1.tap()
        let safariClose = safariDismissButton(in: app)
        XCTAssertTrue(safariClose.waitForExistence(timeout: 10), "Tapping a source row must present SFSafariViewController.")
        capture(app, name: "web-sources-safari-en-light")

        // Tap the center of the circular close button (XCUITest's default hit-point avoids the overlapping URL frame into the outer corner).
        safariClose.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), "Dismissing Safari must return to the open Sources Sheet.")
        XCTAssertTrue(row1.waitForExistence(timeout: 5))

        // 5. Close Sources Sheet and verify timeline scroll position is preserved (not reset to bottom).
        sheet.buttons["conversation-web-sources-close"].tap()
        let sheetClosedAfterSafari = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: sheet
        )
        wait(for: [sheetClosedAfterSafari], timeout: 5)

        XCTAssertTrue(jumpButton.waitForExistence(timeout: 3), "Closing Sources Sheet must preserve scrolled-up position.")
        XCTAssertTrue(partialTrigger.waitForExistence(timeout: 3))
        XCTAssertTrue(partialTrigger.isHittable)
        XCTAssertLessThanOrEqual(
            abs(partialTrigger.frame.minY - preOpenTriggerY),
            40,
            "Scroll offset must remain anchored after closing the Sources Sheet."
        )

        // 6. Jump to Latest still returns to bottom cleanly.
        jumpButton.tap()
        let jumpGone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: jumpButton
        )
        wait(for: [jumpGone], timeout: 5)
        XCTAssertTrue(singleTrigger.waitForExistence(timeout: 5))
    }

    func testStreamingReplyCommitsNewWebSourcesTriggerAtBottom() {
        let app = XCUIApplication()
        launch(
            app,
            arguments: [
                "--ember-mock-chat-tasks",
                "--ember-mock-chat-tasks-reset",
                "--ember-mock-web-sources",
            ],
            locale: "en"
        )

        let composer = app.textFields["conversation-composer-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 12))
        composer.tap()
        composer.typeText("Stream a new sourced answer")
        app.buttons["conversation-send"].tap()

        let streamedReply = app.scrollViews["conversation-timeline"].staticTexts
            .matching(identifier: "conversation-message-ember")
            .matching(NSPredicate(format: "label CONTAINS %@", "Streaming verified summary"))
            .firstMatch
        XCTAssertTrue(streamedReply.waitForExistence(timeout: 12))

        let streamedTrigger = app.buttons
            .matching(identifier: "conversation-web-sources-card")
            .matching(NSPredicate(format: "label == %@", "2 sources"))
            .firstMatch
        XCTAssertTrue(streamedTrigger.waitForExistence(timeout: 10))
        XCTAssertTrue(streamedTrigger.isHittable)

        streamedTrigger.tap()
        let sheet = app.otherElements["conversation-web-sources-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Sources (2)"].waitForExistence(timeout: 3))
    }

    func testChineseDarkModeLargeDynamicTypeSourcesTriggerAndSheet() {
        let app = XCUIApplication()
        launch(
            app,
            arguments: [
                "--ember-mock-chat-tasks",
                "--ember-mock-chat-tasks-reset",
                "--ember-mock-web-sources",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityLarge",
                "-UIUserInterfaceStyle", "dark",
            ],
            locale: "zh-Hans"
        )

        let timeline = app.scrollViews["conversation-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 12))

        let singleTrigger = app.buttons
            .matching(identifier: "conversation-web-sources-card")
            .matching(NSPredicate(format: "label == %@", "1 个来源"))
            .firstMatch
        XCTAssertTrue(singleTrigger.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(singleTrigger.frame.height, 44)
        capture(app, name: "web-sources-pill-zh-dark-AX")

        let composer = app.textFields["conversation-composer-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let partialTrigger = app.buttons
            .matching(identifier: "conversation-web-sources-card")
            .matching(NSPredicate(format: "label == %@", "5 个来源, 部分结果"))
            .firstMatch
        for _ in 0..<8 {
            timeline.swipeDown()
            if partialTrigger.exists &&
                partialTrigger.isHittable &&
                partialTrigger.frame.maxY < composer.frame.minY - 12 {
                break
            }
        }
        XCTAssertTrue(partialTrigger.waitForExistence(timeout: 6))
        partialTrigger.tap()

        let sheet = app.otherElements["conversation-web-sources-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["网页来源 (5)"].waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.staticTexts["部分结果"].waitForExistence(timeout: 3))

        let row1 = sheet.buttons["conversation-web-source-row-1"]
        let row2 = sheet.buttons["conversation-web-source-row-2"]
        XCTAssertTrue(row1.waitForExistence(timeout: 3))
        XCTAssertTrue(row2.exists)
        XCTAssertGreaterThanOrEqual(row1.frame.height, 44)
        XCTAssertTrue(row1.label.contains("已阅读"))
        XCTAssertTrue(row2.label.contains("搜索结果"))
        XCTAssertTrue(sheet.staticTexts["已阅读"].exists)
        XCTAssertTrue(sheet.staticTexts["搜索结果"].exists)
        capture(app, name: "web-sources-sheet-zh-dark-AX")
    }

    func testOrdinaryChatMarkdownLinkOpensAndDismissesInAppSafari() {
        let app = XCUIApplication()
        launch(
            app,
            arguments: [
                "--ember-mock-chat-tasks",
                "--ember-mock-chat-tasks-reset",
                "--ember-mock-web-sources",
            ],
            locale: "en"
        )

        let timeline = app.scrollViews["conversation-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 12))

        let markdownLink = timeline.links["Swift Docs"].firstMatch
        XCTAssertTrue(markdownLink.waitForExistence(timeout: 10))
        XCTAssertTrue(markdownLink.isHittable)
        markdownLink.tap()

        let safariBar = app.otherElements["TopBrowserBar"]
        XCTAssertTrue(safariBar.waitForExistence(timeout: 10), "Tapping ordinary chat Markdown link must open SFSafariViewController.")
        let safariClose = safariDismissButton(in: app)
        XCTAssertTrue(safariClose.waitForExistence(timeout: 5))

        safariClose.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        let safariDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: safariBar
        )
        wait(for: [safariDismissed], timeout: 8)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["conversation-composer-input"].waitForExistence(timeout: 5))
    }

    private func safariDismissButton(in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "label IN %@", ["Close", "Done", "关闭", "完成"])
        return app.otherElements["TopBrowserBar"].buttons.matching(predicate).firstMatch
    }

    private func launch(_ app: XCUIApplication, arguments: [String], locale: String) {
        if locale == "zh-Hans" {
            app.launchArguments = arguments + [
                "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            ]
        } else {
            app.launchArguments = arguments + [
                "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            ]
        }
        app.launch()
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
