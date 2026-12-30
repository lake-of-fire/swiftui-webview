import Foundation
import SwiftUI
import WebKit
import XCTest
@testable import SwiftUIWebView

@MainActor
private final class ImageMessageRecorder: NSObject, WKScriptMessageHandler {
    var bodies: [[String: Any]] = []
    var onMessage: (([String: Any]) -> Void)?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if let dict = message.body as? [String: Any] {
            bodies.append(dict)
            onMessage?(dict)
        }
    }
}

@MainActor
private final class NavigationFinishDelegate: NSObject, WKNavigationDelegate {
    private let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish()
    }
}

@MainActor
final class Wave10SwiftUIWebViewRegressionTests: XCTestCase {
    private static let pool = WebViewTestPool(frame: CGRect(x: 0, y: 0, width: 390, height: 844))

    // W2: Metadata image/icon handlers allow only http/https from the main frame.
    func testW2MetadataImageHandlersRejectSubframesAndUnsafeSchemes() async throws {
        XCTAssertTrue(WebViewCoordinator.isAllowedMetadataImageURL(URL(string: "https://example.invalid/a.png")!))
        XCTAssertTrue(WebViewCoordinator.isAllowedMetadataImageURL(URL(string: "http://example.invalid/a.png")!))
        XCTAssertTrue(WebViewCoordinator.isAllowedMetadataImageURL(URL(string: "HTTPS://EXAMPLE.INVALID/a.png")!))
        for disallowed in ["javascript:alert(1)", "file:///etc/passwd", "data:image/png;base64,AA==", "blob:https://example.invalid/1", "about:blank"] {
            XCTAssertFalse(
                WebViewCoordinator.isAllowedMetadataImageURL(URL(string: disallowed)!),
                "Expected disallowed scheme: \(disallowed)"
            )
        }

        let articleURL = URL(string: "https://example.invalid/article")!
        var currentState = WebViewState.empty
        currentState.pageURL = articleURL
        let loaded = expectation(description: "w2 page loaded")
        let model = WebView(
            navigator: WebViewNavigator(),
            state: Binding(get: { currentState }, set: { currentState = $0 }),
            scriptCaller: WebViewScriptCaller(),
            onNavigationFinished: { _ in loaded.fulfill() }
        )
        let coordinator = model.makeCoordinatorForTesting(messageHandlers: .init([]))
        let view = Self.pool.acquire()
        coordinator.setWebView(view)
        coordinator.reconcileMessageHandlers(
            on: view,
            requiredHandlers: ["swiftUIWebViewImageUpdated", "swiftUIWebViewPageIconUpdated"],
            environmentHandlerNames: []
        )
        view.navigationDelegate = coordinator
        defer {
            view.stopLoading()
            coordinator.tearDownBindingsForDetachedWebView(view)
            view.configuration.userContentController.removeScriptMessageHandler(forName: "swiftUIWebViewImageUpdated")
            view.configuration.userContentController.removeScriptMessageHandler(forName: "swiftUIWebViewPageIconUpdated")
            Self.pool.release(view)
        }

        let html = """
        <html><body>
        <iframe srcdoc="<script>
          window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({imageURL:'https://evil.example/sub.png', url:'https://example.invalid/article'});
          window.webkit.messageHandlers.swiftUIWebViewPageIconUpdated.postMessage({pageIconURL:'https://evil.example/sub.ico', url:'https://example.invalid/article'});
        </script>"></iframe>
        </body></html>
        """
        view.loadHTMLString(html, baseURL: articleURL)
        await fulfillment(of: [loaded], timeout: 10)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertNil(currentState.pageImageURL)
        XCTAssertNil(currentState.pageIconURL)

        _ = try await view.evaluateJavaScript("""
            window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({imageURL:'javascript:alert(1)', url:'https://example.invalid/article'});
            window.webkit.messageHandlers.swiftUIWebViewPageIconUpdated.postMessage({pageIconURL:'file:///etc/passwd', url:'https://example.invalid/article'});
            0;
            """)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertNil(currentState.pageImageURL)
        XCTAssertNil(currentState.pageIconURL)

        _ = try await view.evaluateJavaScript("""
            window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({imageURL:'https://example.invalid/hero.png', url:'https://example.invalid/article'});
            window.webkit.messageHandlers.swiftUIWebViewPageIconUpdated.postMessage({pageIconURL:'https://example.invalid/icon.png', url:'https://example.invalid/article'});
            0;
            """)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(currentState.pageImageURL?.absoluteString, "https://example.invalid/hero.png")
        XCTAssertEqual(currentState.pageIconURL?.absoluteString, "https://example.invalid/icon.png")
    }

    // W3: blockedHosts uses exact/subdomain matching, never substring matching.
    func testW3BlockedHostsMatchesExactAndSubdomainsOnly() {
        let blocked: Set<String> = ["ad.com", "tracker.net."]
        for shouldBlock in ["ad.com", "AD.COM", "sub.ad.com", "a.b.ad.com", "ad.com.", "tracker.net", "cdn.tracker.net"] {
            XCTAssertTrue(WebViewCoordinator.isHostBlocked(shouldBlock, blockedHosts: blocked), "Expected blocked: \(shouldBlock)")
        }
        for shouldAllow in ["read.com", "upload.com", "bad.com", "ad.com.evil.org", "mytracker.net", ""] {
            XCTAssertFalse(WebViewCoordinator.isHostBlocked(shouldAllow, blockedHosts: blocked), "Expected allowed: \(shouldAllow)")
        }
    }

    // W4: ImageChangeUserScript stays scoped (no window.lastURL leak), observes src mutations, and resolves relative URLs.
    func testW4ImageChangeUserScriptScopedAndResolvesSrcMutations() async throws {
        let config = WKWebViewConfiguration()
        let recorder = ImageMessageRecorder()
        let received = expectation(description: "resolved cover image posted")
        recorder.onMessage = { body in
            if (body["imageURL"] as? String) == "https://example.invalid/book/images/cover.png" {
                received.fulfill()
            }
        }
        let ucc = config.userContentController
        ucc.addUserScript(WKUserScript(source: "window.lastURL = 'sentinel';", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let script = ImageChangeUserScript().userScript
        ucc.addUserScript(WKUserScript(source: script.source, injectionTime: script.injectionTime, forMainFrameOnly: script.isForMainFrameOnly))
        ucc.add(recorder, name: "swiftUIWebViewImageUpdated")
        defer { ucc.removeScriptMessageHandler(forName: "swiftUIWebViewImageUpdated") }

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        let loaded = expectation(description: "w4 page finished loading")
        let navDelegate = NavigationFinishDelegate {
            loaded.fulfill()
        }
        wv.navigationDelegate = navDelegate
        defer { wv.navigationDelegate = nil }

        let baseURL = URL(string: "https://example.invalid/book/page.html")!
        wv.loadHTMLString("<html><body><div id='reader-header'><img src='initial.png'></div></body></html>", baseURL: baseURL)
        await fulfillment(of: [loaded], timeout: 10)

        let sentinel = try await wv.evaluateJavaScript("window.lastURL") as? String
        XCTAssertEqual(sentinel, "sentinel")

        _ = try await wv.evaluateJavaScript("""
            document.querySelector('#reader-header img').setAttribute('src', 'images/cover.png');
            window.lastURL;
            """)
        await fulfillment(of: [received], timeout: 10)
        let afterSentinel = try await wv.evaluateJavaScript("window.lastURL") as? String
        XCTAssertEqual(afterSentinel, "sentinel")
    }

    // W6: macOS download filename sanitization rejects traversal/special segments.
    func testW6SanitizedDownloadFilenameRejectsTraversalAndSpecialNames() {
        for bad in ["..", ".", "/", "///..///", "   ", "bad\0name.txt", ""] {
            XCTAssertEqual(WebViewCoordinator.sanitizedDownloadFilename(bad), "download", "Expected fallback for: \(bad.debugDescription)")
        }
        XCTAssertEqual(WebViewCoordinator.sanitizedDownloadFilename("a/b/report.pdf"), "report.pdf")
        XCTAssertEqual(WebViewCoordinator.sanitizedDownloadFilename("a/../../secret.txt"), "secret.txt")
    }

    // W7: textSelectionValue handles strings, NSNull clear signal, and rejects invalid payloads.
    func testW7TextSelectionValueHandlesNullClear() {
        XCTAssertEqual(WebViewCoordinator.textSelectionValue(from: ["text": "hello"]), .some("hello"))
        XCTAssertEqual(WebViewCoordinator.textSelectionValue(from: ["text": NSNull()]), .some(nil))
        XCTAssertNil(WebViewCoordinator.textSelectionValue(from: ["text": 42]))
        XCTAssertNil(WebViewCoordinator.textSelectionValue(from: ["other": "x"]))
    }
}
