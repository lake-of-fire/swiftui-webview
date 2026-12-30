import Foundation
import SwiftUI
import WebKit
import XCTest
@testable import SwiftUIWebView

private final class Wave13PolicyActionCapture: NSObject, WKNavigationDelegate {
    var allowsMainDocument = false
    var receive: ((WKNavigationAction) -> Void)?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isMain = navigationAction.targetFrame?.isMainFrame == true
        if allowsMainDocument && isMain {
            decisionHandler(.allow)
            return
        }
        let callback = receive
        receive = nil
        decisionHandler(.cancel)
        callback?(navigationAction)
    }
}

@MainActor
final class Wave13SwiftUIWebViewRegressionTests: XCTestCase {
    private static let pool = WebViewTestPool(frame: CGRect(x: 0, y: 0, width: 390, height: 844))

    private func makeCaptureSource() -> (WKWebView, Wave13PolicyActionCapture) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let source = WKWebView(frame: .zero, configuration: configuration)
        let capture = Wave13PolicyActionCapture()
        source.navigationDelegate = capture
        return (source, capture)
    }

    private func captureMainFrameAction(
        url: URL,
        using source: WKWebView,
        capture: Wave13PolicyActionCapture
    ) async throws -> WKNavigationAction {
        source.stopLoading()
        let captured = expectation(description: "Capture real main-frame navigation action for \(url.absoluteString)")
        var action: WKNavigationAction?
        capture.allowsMainDocument = false
        capture.receive = {
            action = $0
            captured.fulfill()
        }
        XCTAssertNotNil(source.load(URLRequest(url: url)))
        await fulfillment(of: [captured], timeout: 10)
        let resolved = try XCTUnwrap(action)
        XCTAssertEqual(resolved.targetFrame?.isMainFrame, true)
        XCTAssertEqual(resolved.request.url, url)
        return resolved
    }

    private func captureSubframeAction(
        url: URL,
        using source: WKWebView,
        capture: Wave13PolicyActionCapture
    ) async throws -> WKNavigationAction {
        source.stopLoading()
        let captured = expectation(description: "Capture real subframe navigation action for \(url.absoluteString)")
        var action: WKNavigationAction?
        capture.allowsMainDocument = true
        capture.receive = {
            action = $0
            captured.fulfill()
        }
        XCTAssertNotNil(source.loadHTMLString(
            "<html><body><iframe src='\(url.absoluteString)'></iframe></body></html>",
            baseURL: URL(string: "https://fixture.invalid")
        ))
        await fulfillment(of: [captured], timeout: 10)
        let resolved = try XCTUnwrap(action)
        XCTAssertEqual(resolved.targetFrame?.isMainFrame, false)
        XCTAssertEqual(resolved.request.url, url)
        return resolved
    }

    func testWV1DetachedNavigatorBackForwardListDoesNotCrash() {
        let navigator = WebViewNavigator()
        let list = navigator.backForwardList
        XCTAssertNil(list.backItem)
        XCTAssertNil(list.currentItem)
        XCTAssertNil(list.forwardItem)
        XCTAssertTrue(list.backList.isEmpty)
        XCTAssertTrue(list.forwardList.isEmpty)
    }

    func testWV2UpdateCoordinatorBindingsRefreshesWebViewStateBlockedHostsAndHTMLInState() async throws {
        let (source, capture) = makeCaptureSource()
        defer {
            source.stopLoading()
            source.navigationDelegate = nil
        }
        let updatedAction = try await captureMainFrameAction(
            url: try XCTUnwrap(URL(string: "https://updated.example/")),
            using: source,
            capture: capture
        )
        let initialAction = try await captureMainFrameAction(
            url: try XCTUnwrap(URL(string: "https://initial.example/")),
            using: source,
            capture: capture
        )

        var firstState = WebViewState.empty
        var secondState = WebViewState.empty
        let navigator = WebViewNavigator()

        let initial = WebView(
            navigator: navigator,
            state: Binding(get: { firstState }, set: { firstState = $0 }),
            blockedHosts: ["initial.example"],
            htmlInState: false
        )
        let coordinator = initial.makeCoordinatorForTesting(messageHandlers: .init([]))
        let view = Self.pool.acquire()
        coordinator.setWebView(view)
        defer {
            view.stopLoading()
            coordinator.tearDownBindingsForDetachedWebView(view)
            Self.pool.release(view)
        }

        let updated = WebView(
            navigator: navigator,
            state: Binding(get: { secondState }, set: { secondState = $0 }),
            blockedHosts: ["updated.example"],
            htmlInState: true
        )
        updated.updateCoordinatorBindings(on: coordinator, messageHandlers: .init([]))

        XCTAssertTrue(coordinator.webView.htmlInState)

        let blockedUpdated = await coordinator.webView(
            view,
            decidePolicyFor: updatedAction,
            preferences: WKWebpagePreferences()
        )
        XCTAssertEqual(blockedUpdated.0, .cancel)

        let allowedInitial = await coordinator.webView(
            view,
            decidePolicyFor: initialAction,
            preferences: WKWebpagePreferences()
        )
        XCTAssertEqual(allowedInitial.0, .allow)

        // State updates must target secondState, not the stale firstState binding.
        firstState.isLoading = false
        secondState.isLoading = false
        coordinator.setLoading(true, isProvisionallyNavigating: true)
        XCTAssertFalse(firstState.isLoading)
        XCTAssertTrue(secondState.isLoading)
    }

    func testWV3BlockedSubframeNavigationDoesNotClearMainDocumentLoadingState() async throws {
        let (source, capture) = makeCaptureSource()
        defer {
            source.stopLoading()
            source.navigationDelegate = nil
        }
        let subframeAction = try await captureSubframeAction(
            url: try XCTUnwrap(URL(string: "https://tracker.example/ad")),
            using: source,
            capture: capture
        )

        var state = WebViewState.empty
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: Binding(get: { state }, set: { state = $0 }),
            blockedHosts: ["tracker.example"]
        )
        let coordinator = model.makeCoordinatorForTesting(messageHandlers: .init([]))
        let view = Self.pool.acquire()
        coordinator.setWebView(view)
        defer {
            view.stopLoading()
            coordinator.tearDownBindingsForDetachedWebView(view)
            Self.pool.release(view)
        }

        // Drain initial estimatedProgress KVO observation before setting expected loading state.
        await Task.yield()
        state.isLoading = true
        state.isProvisionallyNavigating = true
        state.loadingProgress = 0.4

        let (policy, _) = await coordinator.webView(
            view,
            decidePolicyFor: subframeAction,
            preferences: WKWebpagePreferences()
        )
        XCTAssertEqual(policy, .cancel)
        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.isProvisionallyNavigating)
        XCTAssertEqual(state.loadingProgress, 0.4)
    }

    func testWV4SnapshotKeysDoNotTrapOnNonFiniteOrOverflowingSizes() {
        let nanKey = WebViewSnapshotCacheKey(htmlHash: 1, htmlLength: 10, width: .nan)
        let infKey = WebViewSnapshotCacheKey(htmlHash: 1, htmlLength: 10, width: .infinity)
        let negInfKey = WebViewSnapshotCacheKey(htmlHash: 1, htmlLength: 10, width: -.infinity)
        let hugeKey = WebViewSnapshotCacheKey(htmlHash: 1, htmlLength: 10, width: .greatestFiniteMagnitude)
        let negHugeKey = WebViewSnapshotCacheKey(htmlHash: 1, htmlLength: 10, width: -.greatestFiniteMagnitude)
        XCTAssertEqual(nanKey.widthBucket, 0)
        XCTAssertEqual(infKey.widthBucket, 0)
        XCTAssertEqual(negInfKey.widthBucket, 0)
        XCTAssertEqual(hugeKey.widthBucket, Int.max)
        XCTAssertEqual(negHugeKey.widthBucket, Int.min)

        let hugeContext = EBookSlideSnapshotContext(
            packageURL: "ebook://book",
            sectionIndex: 0,
            totalPages: 5,
            presentationSignature: "sig",
            viewportSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 1e20)
        )
        XCTAssertEqual(hugeContext.viewportSizeDeciPoints.width, Int.max)
        XCTAssertEqual(hugeContext.viewportSizeDeciPoints.height, Int.max)
    }

    func testWV5WebViewUserScriptMatchesAllowedDomainsCaseInsensitively() {
        let lowercaseScript = WebViewUserScript(
            source: "window.__site = 1;",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            allowedDomains: ["example.com"]
        )
        let mixedCaseScript = WebViewUserScript(
            source: "window.__site = 1;",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            allowedDomains: ["Example.COM"]
        )
        let mixedCaseURL = URL(string: "https://WWW.Example.com/article")!
        let lowerURL = URL(string: "https://www.example.com/article")!

        XCTAssertTrue(lowercaseScript.applies(to: mixedCaseURL))
        XCTAssertTrue(mixedCaseScript.applies(to: lowerURL))
        XCTAssertEqual(lowercaseScript, mixedCaseScript)
        XCTAssertEqual(
            lowercaseScript.configurationSignatureComponent,
            mixedCaseScript.configurationSignatureComponent
        )
    }
}
