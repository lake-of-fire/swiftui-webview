import Foundation
import WebKit
import XCTest
@testable import SwiftUIWebView

private final class SharedFrameFixtureProbe: NSObject, WKScriptMessageHandler {
    var onMessage: ((WKScriptMessage) -> Void)?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        onMessage?(message)
    }
}

/// Process-wide cached immutable `WKFrameInfo` handles backed by a single warm
/// `WKWebView` so pure frame-identity/routing/retirement suites avoid launching
/// dozens of cold WebContent XPC processes on iOS Simulator.
@MainActor
enum WebViewSharedFrameFixture {
    struct Frames {
        let view: WKWebView
        let main: WKFrameInfo
        let first: WKFrameInfo
        let firstRefreshed: WKFrameInfo
        let second: WKFrameInfo
        let third: WKFrameInfo
    }

    private static var cached: Frames?

    static func frames(in testCase: XCTestCase) async throws -> Frames {
        if let cached {
            return cached
        }
        let ready = testCase.expectation(description: "shared real frame handles")
        ready.expectedFulfillmentCount = 5
        var received: [String: WKFrameInfo] = [:]
        let probe = SharedFrameFixtureProbe()
        probe.onMessage = { message in
            guard let key = message.body as? String, received[key] == nil else { return }
            received[key] = message.frameInfo
            ready.fulfill()
        }
        let configuration = WKWebViewConfiguration()
        configuration.processPool = webViewProcessPool
        configuration.userContentController.add(probe, name: "sharedFrameProbe")
        defer {
            configuration.userContentController.removeScriptMessageHandler(forName: "sharedFrameProbe")
        }
        let view = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        view.loadHTMLString(
            """
            <script>window.webkit.messageHandlers.sharedFrameProbe.postMessage('main')</script>
            <iframe srcdoc="<script>
                window.webkit.messageHandlers.sharedFrameProbe.postMessage('first');
                window.webkit.messageHandlers.sharedFrameProbe.postMessage('first-refresh');
            </script>"></iframe>
            <iframe srcdoc="<script>window.webkit.messageHandlers.sharedFrameProbe.postMessage('second')</script>"></iframe>
            <iframe srcdoc="<script>window.webkit.messageHandlers.sharedFrameProbe.postMessage('third')</script>"></iframe>
            """,
            baseURL: URL(string: "https://example.invalid/shared-frame-fixture")
        )
        await testCase.fulfillment(of: [ready], timeout: 10)
        let resolved = Frames(
            view: view,
            main: try XCTUnwrap(received["main"]),
            first: try XCTUnwrap(received["first"]),
            firstRefreshed: try XCTUnwrap(received["first-refresh"]),
            second: try XCTUnwrap(received["second"]),
            third: try XCTUnwrap(received["third"])
        )
        cached = resolved
        return resolved
    }
}

/// Reusable per-suite pool of warm `EnhancedWKWebView` instances sharing
/// `webViewProcessPool` so WebKit test suites avoid repeatedly spawning cold
/// WebContent XPC processes while preserving per-suite isolation.
@MainActor
final class WebViewTestPool {
    private let frame: CGRect
    private var idle: [EnhancedWKWebView] = []

    init(frame: CGRect = CGRect(x: 0, y: 0, width: 320, height: 480)) {
        self.frame = frame
    }

    static func reset(_ view: EnhancedWKWebView) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.resetPooledContentNavigation()
    }

    /// Borrow a reset `EnhancedWKWebView` for concurrent multi-view tests; return via `release(_:)`.
    func acquire() -> EnhancedWKWebView {
        if let view = idle.popLast() {
            Self.reset(view)
            return view
        }
        let configuration = WKWebViewConfiguration()
        configuration.processPool = webViewProcessPool
        return EnhancedWKWebView(frame: frame, configuration: configuration)
    }

    func release(_ view: EnhancedWKWebView) {
        Self.reset(view)
        if !idle.contains(where: { $0 === view }) {
            idle.append(view)
        }
    }

    /// Reuse a single warm `EnhancedWKWebView` across serial tests in a suite.
    func reusableSingle() -> EnhancedWKWebView {
        if let view = idle.first {
            Self.reset(view)
            return view
        }
        let view = acquire()
        idle.append(view)
        return view
    }
}
