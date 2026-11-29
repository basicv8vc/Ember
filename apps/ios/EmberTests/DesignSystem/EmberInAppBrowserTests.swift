import Foundation
import SafariServices
import SwiftUI
import UIKit
import XCTest
@testable import Ember

final class EmberInAppBrowserTests: XCTestCase {
    func testPolicyAcceptsHTTPAndHTTPSWithHost() {
        let httpsURL = URL(string: "https://example.com/path?q=1")!
        let httpURL = URL(string: "http://docs.example.org")!

        XCTAssertEqual(EmberInAppBrowserPolicy.webURL(from: httpsURL), httpsURL)
        XCTAssertEqual(EmberInAppBrowserPolicy.webURL(from: httpURL), httpURL)
    }

    func testPolicyRejectsNonWebSchemesAndEmptyHosts() {
        let rejected = [
            "mailto:hello@example.com",
            "tel:+15551234567",
            "javascript:alert(1)",
            "file:///tmp/test.html",
            "https://",
        ]

        for raw in rejected {
            let url = URL(string: raw)!
            XCTAssertNil(EmberInAppBrowserPolicy.webURL(from: url), "Expected \(raw) to be rejected")
        }
    }

    func testPolicyRejectsEmbeddedCredentialsWhileAllowingLocalAndPublicWebURLsForChat() {
        let allowedChatURLs = [
            "https://example.com/path?q=1",
            "http://localhost:8787/test",
            "https://sub.localhost/test",
            "http://ember.local/info",
            "http://nas/dashboard",
            "http://127.0.0.1:8080/admin",
            "http://192.168.1.1/router",
            "https://93.184.216.34/article",
        ]

        for raw in allowedChatURLs {
            let url = URL(string: raw)!
            XCTAssertEqual(EmberInAppBrowserPolicy.webURL(from: url), url, "Expected \(raw) to be allowed in chat")
            XCTAssertEqual(EmberInAppBrowserPolicy.disposition(for: url), .openInAppBrowser(url))
        }

        let credentialed = [
            "https://user:pass@example.com/path",
            "https://token@example.com/path",
        ]
        for raw in credentialed {
            let url = URL(string: raw)!
            XCTAssertNil(EmberInAppBrowserPolicy.webURL(from: url), "Expected \(raw) to be rejected")
            XCTAssertEqual(EmberInAppBrowserPolicy.disposition(for: url), .discard)
        }
    }

    func testPublicWebURLRejectsEmbeddedCredentialsAndPrivateOrLocalHosts() {
        let rejected = [
            "https://user:pass@example.com/path",
            "https://token@example.com/path",
            "http://localhost:8787/test",
            "https://sub.localhost/test",
            "http://ember.local/info",
            "https://metadata.internal/latest",
            "http://redis/keys",
            "http://127.0.0.1:8080/admin",
            "http://10.0.0.1/internal",
            "http://172.16.4.2/internal",
            "http://192.168.1.1/router",
            "http://169.254.169.254/latest/meta-data",
            "http://0.0.0.0:3000/",
            "http://[::1]:8080/",
            "http://[fe80::1]/",
            "http://[fd12:3456:789a::1]/",
        ]

        for raw in rejected {
            let url = URL(string: raw)!
            XCTAssertNil(EmberInAppBrowserPolicy.publicWebURL(from: url), "Expected \(raw) to be rejected")
        }

        let publicIPURL = URL(string: "https://93.184.216.34/article")!
        XCTAssertEqual(EmberInAppBrowserPolicy.publicWebURL(from: publicIPURL), publicIPURL)
    }

    func testOpenURLDispositionDiscardsCredentialedAndScriptLinksWhileOpeningLocalAndPublicWeb() {
        XCTAssertEqual(
            EmberInAppBrowserPolicy.disposition(for: URL(string: "https://example.com/docs")!),
            .openInAppBrowser(URL(string: "https://example.com/docs")!)
        )
        XCTAssertEqual(
            EmberInAppBrowserPolicy.disposition(for: URL(string: "http://localhost:3000/app")!),
            .openInAppBrowser(URL(string: "http://localhost:3000/app")!)
        )
        XCTAssertEqual(
            EmberInAppBrowserPolicy.disposition(for: URL(string: "http://192.168.1.1/router")!),
            .openInAppBrowser(URL(string: "http://192.168.1.1/router")!)
        )
        XCTAssertEqual(
            EmberInAppBrowserPolicy.disposition(for: URL(string: "mailto:hello@example.com")!),
            .systemAction
        )
        XCTAssertEqual(
            EmberInAppBrowserPolicy.disposition(for: URL(string: "tel:+15551234567")!),
            .systemAction
        )

        let discarded = [
            "https://user:pass@example.com/secret",
            "javascript:alert(1)",
            "file:///tmp/test.html",
        ]
        for raw in discarded {
            let url = URL(string: raw)!
            XCTAssertEqual(
                EmberInAppBrowserPolicy.disposition(for: url),
                .discard,
                "Expected \(raw) to be discarded rather than handed to systemAction"
            )
        }
    }

    func testLinkDetectorFastPathReturnsNilWhenNoURLPresent() {
        XCTAssertNil(EmberLinkDetector.linkifiedPlainText(for: "帮我总结一下今天的待办事项"))
        XCTAssertNil(EmberLinkDetector.linkifiedPlainText(for: "Hello Ember, how are you?"))
    }

    func testLinkDetectorLinkifiesBareURLsAndUpgradesWWW() {
        let linked = EmberLinkDetector.linkifiedPlainText(for: "Check https://openai.com and www.apple.com please")
        XCTAssertNotNil(linked)
        let urls = linked!.runs.compactMap(\.link)
        XCTAssertEqual(urls, [
            URL(string: "https://openai.com")!,
            URL(string: "https://www.apple.com")!,
        ])
    }

    func testEnhanceLinksPreservesMarkdownLinksAndAddsBareURLs() {
        let raw = "Read [Ember Docs](https://ember.example.com) or visit https://example.org directly."
        let parsed = ConversationCardFormatting.attributedMarkdown(for: raw, useCache: false)
        XCTAssertNotNil(parsed)

        let linkedRuns = parsed!.runs.filter { $0.link != nil }
        XCTAssertEqual(linkedRuns.map(\.link), [
            URL(string: "https://ember.example.com")!,
            URL(string: "https://example.org")!,
        ])
        XCTAssertTrue(linkedRuns.allSatisfy { $0.underlineStyle == .single })
    }

    func testExtractWebLinksDeduplicatesAndStripsWWWHostPrefix() {
        let markdown = """
        Summary based on [Superlinear Returns](https://paulgraham.com/superlinear.html),
        https://paulgraham.com/superlinear.html, and www.apple.com/iphone.
        """
        let links = EmberLinkDetector.extractWebLinks(from: markdown)

        XCTAssertEqual(links.map(\.url), [
            URL(string: "https://paulgraham.com/superlinear.html")!,
            URL(string: "https://www.apple.com/iphone")!,
        ])
        XCTAssertEqual(links.map(\.displayHost), [
            "paulgraham.com",
            "apple.com",
        ])
    }

    func testExtractWebLinksHonorsLimitAndReturnsEmptyForPlainText() {
        XCTAssertTrue(EmberLinkDetector.extractWebLinks(from: "没有链接的普通回复").isEmpty)

        let many = (1...8).map { "https://site\($0).example.com" }.joined(separator: " ")
        let limited = EmberLinkDetector.extractWebLinks(from: many, limit: 4)
        XCTAssertEqual(limited.count, 4)
        XCTAssertEqual(limited.first?.displayHost, "site1.example.com")
        XCTAssertEqual(limited.last?.displayHost, "site4.example.com")
    }

    @MainActor
    func testScenePriorityPrefersForegroundActiveOverInactiveAndBackground() {
        XCTAssertLessThan(
            EmberInAppBrowserPresenter.scenePriority(for: .foregroundActive),
            EmberInAppBrowserPresenter.scenePriority(for: .foregroundInactive)
        )
        XCTAssertLessThan(
            EmberInAppBrowserPresenter.scenePriority(for: .foregroundInactive),
            EmberInAppBrowserPresenter.scenePriority(for: .background)
        )
        XCTAssertLessThan(
            EmberInAppBrowserPresenter.scenePriority(for: .background),
            EmberInAppBrowserPresenter.scenePriority(for: .unattached)
        )
    }

    @MainActor
    func testPresenterReturnsUnavailableWhenRootIsDetachedOrMissing() {
        let detached = UIViewController()
        let url = URL(string: "https://example.com/docs")!

        XCTAssertEqual(
            EmberInAppBrowserPresenter.presentSafari(url: url, from: detached),
            .unavailable
        )
        XCTAssertEqual(
            EmberInAppBrowserPresenter.resolveTopPresenter(from: nil as UIViewController?),
            nil
        )
    }

    @MainActor
    func testPresenterGuardAvoidsDuplicatePresentationOverSafariController() {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first
        else {
            return
        }
        let window = UIWindow(windowScene: windowScene)
        let safariRoot = SFSafariViewController(url: URL(string: "https://example.com")!)
        window.rootViewController = safariRoot
        window.makeKeyAndVisible()
        _ = safariRoot.view

        XCTAssertEqual(
            EmberInAppBrowserPresenter.presentSafari(
                url: URL(string: "https://example.com/next")!,
                from: safariRoot
            ),
            .alreadyPresenting
        )

        window.isHidden = true
    }
}
