import Combine
import Foundation
import WebKit
import XCTest
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import SwiftUIWebView

@MainActor
final class WebViewNavigationIntentTests: XCTestCase {
    private let url = URL(string: "https://example.com/saved")!

    func testQueuedRequestIdentityPreservesDataOnlyProjectionAndRetiresOnDetach() throws {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        navigator.load(URLRequest(url: url))
        let issued = try XCTUnwrap(navigator.issuedNavigationIdentity)
        XCTAssertNil(navigator.issuedDataNavigationIdentity)
        navigator.beginNavigationIntent() // native policy acknowledgment
        XCTAssertTrue(navigator.isCurrent(issued))
        let view = WKWebView(frame: .zero)
        navigator.webView = view
        XCTAssertTrue(navigator.isCurrent(issued))
        navigator.webView = nil
        XCTAssertFalse(navigator.isCurrent(issued))
        navigator.load(URLRequest(url: url))
        let queued = try XCTUnwrap(navigator.issuedNavigationIdentity)
        navigator.reload() // no native view can accept this reload
        XCTAssertFalse(navigator.isCurrent(queued))
        XCTAssertNil(navigator.issuedNavigationIdentity)
    }

    func testIssuedRequestReloadAndOwnedBlankStageKeepExactNativeProvenance() async throws {
        let probe = IssuedNavigationProbe()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(probe, forURLScheme: "fixture")
        configuration.setURLSchemeHandler(probe, forURLScheme: "internal")
        let view = IssuedRequestProbeWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let model = WebView(navigator: navigator, state: .constant(.empty))
        let coordinator = model.makeCoordinatorForTesting()
#if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: view.frame)
        window.frame = view.frame
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(view)
        window.isHidden = false
        host.view.layoutIfNeeded()
#elseif os(macOS)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: view.frame)
        host.addSubview(view)
        window.contentView = host
#endif
        coordinator.setWebView(view)
        probe.policy = { source, action, preferences in
            await coordinator.webView(source, decidePolicyFor: action, preferences: preferences)
        }
        probe.started = { source, navigation in coordinator.webView(source, didStartProvisionalNavigation: navigation) }
        probe.committed = { source, navigation in coordinator.webView(source, didCommit: navigation) }
        probe.finishedNavigation = { source, navigation in coordinator.webView(source, didFinish: navigation) }
        view.navigationDelegate = probe
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            coordinator.tearDownBindingsForDetachedWebView(view)
            probe.policy = nil
            probe.started = nil
            probe.committed = nil
            probe.finishedNavigation = nil
#if os(iOS)
            window.isHidden = true
            window.rootViewController = nil
#elseif os(macOS)
            window.close()
#endif
        }
        let firstFinished = expectation(description: "request finished")
        probe.finished = { _ in firstFinished.fulfill() }
        let firstURL = URL(string: "fixture://local/article")!
        view.refusedRequestURL = firstURL
        let intent = navigator.beginNavigationIntent()
        guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: firstURL), for: intent) else {
            return XCTFail("The first native refusal must leave the request accepted for retry")
        }
        let first = try XCTUnwrap(navigator.issuedNavigationIdentity)
        XCTAssertEqual(receipt.issuedNavigationIdentity, first)
        XCTAssertEqual(view.refusedRequests, 1)
        await fulfillment(of: [firstFinished], timeout: 10)
        XCTAssertTrue(navigator.isCurrent(first), "Native policy/start/commit must keep the exact request")
        XCTAssertNil(navigator.issuedDataNavigationIdentity)
        let oldNavigation = try XCTUnwrap(probe.lastNavigation)
        let oldPolicy = try XCTUnwrap(probe.lastAction)

        let reloadFinished = expectation(description: "reload finished")
        probe.finished = { _ in reloadFinished.fulfill() }
        navigator.reload()
        let reload = try XCTUnwrap(navigator.issuedNavigationIdentity)
        XCTAssertFalse(navigator.isCurrent(first))
        await fulfillment(of: [reloadFinished], timeout: 10)
        XCTAssertTrue(navigator.isCurrent(reload))
        coordinator.webView(view, didFailProvisionalNavigation: oldNavigation, withError: URLError(.cancelled))
        _ = await coordinator.webView(view, decidePolicyFor: oldPolicy, preferences: WKWebpagePreferences())
        XCTAssertTrue(navigator.isCurrent(reload), "An older failed navigation or policy cannot retire the successor")

        XCTAssertFalse(view.canGoForward)
        var displacedReload: WKNavigation?
        view.afterReloadStarts = { navigation in
            displacedReload = navigation
            navigator.goForward()
        }
        navigator.reloadWithoutContentRules()
        XCTAssertEqual(view.navigationCallbackDisposition(try XCTUnwrap(displacedReload)), .stale)
        XCTAssertFalse(navigator.peekContentRulesBypass(for: view))

        let successorURL = URL(string: "fixture://local/reentrant-reload-successor")!
        let successorFinished = expectation(description: "request issued during native reload finished")
        probe.finished = { source in
            guard source.url == successorURL else { return }
            probe.finished = nil
            successorFinished.fulfill()
        }
        var successorIdentity: WebViewNavigator.IssuedNavigationIdentity?
        var supersededReload: WKNavigation?
        view.afterReloadStarts = { navigation in
            supersededReload = navigation
            navigator.load(URLRequest(url: successorURL))
            successorIdentity = navigator.issuedNavigationIdentity
        }
        navigator.reloadWithoutContentRules()
        let successor = try XCTUnwrap(successorIdentity)
        XCTAssertTrue(navigator.isCurrent(successor))
        XCTAssertEqual(view.navigationCallbackDisposition(try XCTUnwrap(supersededReload)), .stale)
        XCTAssertFalse(navigator.peekContentRulesBypass(for: view))
        await fulfillment(of: [successorFinished], timeout: 10)
        XCTAssertTrue(navigator.isCurrent(successor), "Reload completion cannot replace its reentrant successor")

        let stagedFinished = expectation(description: "owned blank stage and final reader request finished")
        let target = URL(string: "internal://local/load/reader?reader-url=https%3A%2F%2Fexample.com%2Farticle")!
        probe.finished = { source in
            if source.url == target {
                probe.finished = nil
                stagedFinished.fulfill()
            }
        }
        navigator.load(URLRequest(url: target))
        let staged = try XCTUnwrap(navigator.issuedNavigationIdentity)
        await fulfillment(of: [stagedFinished], timeout: 15)
        XCTAssertTrue(probe.committedURLs.contains("about:blank"))
        XCTAssertTrue(navigator.isCurrent(staged), "Owned blank staging and final native request share one producer")
        XCTAssertFalse(navigator.isCurrent(successor))
        let blankNavigation = try XCTUnwrap(probe.committedNavigations["about:blank"])
        coordinator.webView(view, didStartProvisionalNavigation: blankNavigation)
        coordinator.webView(view, didCommit: blankNavigation)
        coordinator.webView(view, didFinish: blankNavigation)
        coordinator.webView(view, didFailProvisionalNavigation: blankNavigation, withError: URLError(.cancelled))
        coordinator.webView(view, didFail: blankNavigation, withError: URLError(.cancelled))
        XCTAssertTrue(navigator.isCurrent(staged), "Late callbacks from owned staging cannot retire the final request")

        let foreignFinished = expectation(description: "unowned same-URL replacement finished")
        probe.finished = { _ in foreignFinished.fulfill() }
        XCTAssertNotNil(view.loadHTMLString("<html><body>Unowned replacement</body></html>", baseURL: target))
        await fulfillment(of: [foreignFinished], timeout: 10)
        XCTAssertFalse(navigator.isCurrent(staged), "Equal URLs cannot grant an unowned native navigation refresh permission")

        let failedFinished = expectation(description: "current request accepted before failure callback")
        probe.finished = { _ in failedFinished.fulfill() }
        navigator.load(URLRequest(url: target))
        let failed = try XCTUnwrap(navigator.issuedNavigationIdentity)
        await fulfillment(of: [failedFinished], timeout: 10)
        coordinator.webView(view, didFail: try XCTUnwrap(probe.lastNavigation), withError: URLError(.networkConnectionLost))
        XCTAssertFalse(navigator.isCurrent(failed))
        XCTAssertEqual(navigator.latestRequestReceipt?.issuedNavigationIdentity, failed)
        navigator.load(URLRequest(url: target))
        XCTAssertNotEqual(navigator.latestRequestReceipt?.issuedNavigationIdentity, failed)
    }

    func testSameURLRequestStillSupersedesEarlierIntentAndReceipt() {
        let navigator = WebViewNavigator()
        let reserved = navigator.beginNavigationIntent()
        guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: url), for: reserved) else {
            return XCTFail("Current reservation must dispatch")
        }
        XCTAssertTrue(navigator.isCurrent(receipt))
        XCTAssertTrue(navigator.isCurrent(receipt.issuedNavigationIdentity))
        XCTAssertFalse(navigator.isCurrent(reserved))
        navigator.load(URLRequest(url: url))
        XCTAssertFalse(navigator.isCurrent(receipt))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastRequestURL, url.absoluteString)
    }

    func testProgressPublicationCannotReplaceAReentrantSuccessorReceipt() throws {
        let navigator = WebViewNavigator()
        var observedReceipt: WebViewNavigator.NavigationDispatchReceipt?
        var ids: [UUID] = []
        let subscription = navigator.$issuedNavigationProgressID.compactMap { $0 }.sink { id in
            ids.append(id)
            guard ids.count == 1 else { return }
            observedReceipt = navigator.latestRequestReceipt
            navigator.load(URLRequest(url: self.url))
        }
        defer { subscription.cancel() }
        let intent = navigator.beginNavigationIntent()
        guard case .issued(let first) = navigator.dispatch(URLRequest(url: url), for: intent) else {
            return XCTFail("Expected the original dispatch to be accepted")
        }
        XCTAssertEqual(observedReceipt, first)
        let successor = try XCTUnwrap(navigator.latestRequestReceipt)
        XCTAssertNotEqual(first, successor)
        XCTAssertFalse(navigator.isCurrent(first.issuedNavigationIdentity))
        XCTAssertTrue(navigator.isCurrent(successor))
        XCTAssertTrue(navigator.isCurrent(successor.issuedNavigationIdentity))
        XCTAssertEqual(ids.count, 2)
        XCTAssertNotEqual(ids.first, ids.last)
        XCTAssertEqual(navigator.issuedNavigationProgressID, ids.last)
        XCTAssertEqual(navigator.issuedNavigationProgressURL, url)
        XCTAssertFalse(navigator.issuedNavigationProgressHasStarted)
    }

    func testRequestReceiptSurvivesPolicyHandoffButNotAnotherAcceptedSameURLRequest() throws {
        let navigator = WebViewNavigator()
        let reserved = navigator.beginNavigationIntent()
        guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: url), for: reserved) else {
            return XCTFail("The initial restore must queue before attachment")
        }
        XCTAssertEqual(navigator.latestRequestReceipt, receipt)
        XCTAssertEqual(navigator.issuedNavigationIdentity, receipt.issuedNavigationIdentity)
        navigator.beginNavigationIntent()
        XCTAssertFalse(navigator.isCurrent(receipt))
        XCTAssertTrue(navigator.isCurrent(receipt.issuedNavigationIdentity))
        XCTAssertEqual(navigator.latestRequestReceipt, receipt)
        XCTAssertEqual(navigator.dispatch(URLRequest(url: url), for: reserved), .refused)
        XCTAssertEqual(navigator.latestRequestReceipt, receipt)

        navigator.load(URLRequest(url: url))
        let replacement = try XCTUnwrap(navigator.latestRequestReceipt)
        XCTAssertNotEqual(replacement, receipt)
        XCTAssertFalse(navigator.isCurrent(receipt.issuedNavigationIdentity))
        XCTAssertTrue(navigator.isCurrent(replacement.issuedNavigationIdentity))
        navigator.reloadLast()
        XCTAssertNotEqual(navigator.latestRequestReceipt, replacement)
    }

    func testHTMLAndDataRetireTheAcceptedRequestEvenAtTheSameBaseURL() {
        let navigator = WebViewNavigator()
        navigator.load(URLRequest(url: url))
        XCTAssertNotNil(navigator.latestRequestReceipt)
        navigator.loadHTML("<p>Saved</p>", baseURL: url)
        XCTAssertNil(navigator.latestRequestReceipt)
        navigator.load(URLRequest(url: url))
        XCTAssertNotNil(navigator.latestRequestReceipt)
        navigator.load(Data("Saved".utf8), mimeType: "text/plain", characterEncodingName: "utf-8", baseURL: url)
        XCTAssertNil(navigator.latestRequestReceipt)
    }

    func testHistoryNavigationCanCaptureItsExactReaderModeProgressSource() async throws {
        let probe = IssuedNavigationProbe()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(probe, forURLScheme: "fixture")
        let view = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        var observeHistoryCommit: ((WebViewState) -> Void)?
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            onNavigationCommitted: { observeHistoryCommit?($0) }
        )
        let coordinator = model.makeCoordinatorForTesting()
#if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: view.frame)
        window.frame = view.frame
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(view)
        window.isHidden = false
        host.view.layoutIfNeeded()
#elseif os(macOS)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: view.frame)
        host.addSubview(view)
        window.contentView = host
#endif
        coordinator.setWebView(view)
        probe.policy = { source, action, preferences in
            await coordinator.webView(source, decidePolicyFor: action, preferences: preferences)
        }
        probe.started = { source, navigation in
            coordinator.webView(source, didStartProvisionalNavigation: navigation)
        }
        probe.committed = { source, navigation in
            coordinator.webView(source, didCommit: navigation)
        }
        probe.finishedNavigation = { source, navigation in
            coordinator.webView(source, didFinish: navigation)
        }
        view.navigationDelegate = probe
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            coordinator.tearDownBindingsForDetachedWebView(view)
            probe.policy = nil
            probe.started = nil
            probe.committed = nil
            probe.finishedNavigation = nil
#if os(iOS)
            window.isHidden = true
            window.rootViewController = nil
#elseif os(macOS)
            window.close()
#endif
        }

        let firstURL = URL(string: "fixture://local/reader-article")!
        let secondURL = URL(string: "fixture://local/other-article")!
        let firstFinished = expectation(description: "first history item finished")
        probe.finished = { source in
            if source.url == firstURL { firstFinished.fulfill() }
        }
        navigator.load(URLRequest(url: firstURL))
        await fulfillment(of: [firstFinished], timeout: 10)

        let secondFinished = expectation(description: "second history item finished")
        probe.finished = { source in
            if source.url == secondURL { secondFinished.fulfill() }
        }
        navigator.load(URLRequest(url: secondURL))
        await fulfillment(of: [secondFinished], timeout: 10)
        XCTAssertTrue(view.canGoBack)

        var backProgressID: UUID?
        var backProgressSourceID: UUID?
        let backFinished = expectation(description: "history back navigation finished")
        observeHistoryCommit = { state in
            guard state.pageURL == firstURL else { return }
            XCTAssertNil(navigator.issuedNavigationIdentity)
            let progressID = state.committedNavigationProgressID
            backProgressID = progressID
            XCTAssertEqual(navigator.issuedNavigationProgressURL, firstURL)
            XCTAssertTrue(navigator.issuedNavigationProgressHasStarted)
            backProgressSourceID = navigator.captureReaderModeProgressSource(
                progressID: progressID,
                forCommittedURL: firstURL
            )
        }
        probe.finished = { source in
            if source.url == firstURL { backFinished.fulfill() }
        }
        navigator.goBack()
        await fulfillment(of: [backFinished], timeout: 10)
        let expectedBackProgressID = try XCTUnwrap(backProgressID)
        XCTAssertEqual(backProgressSourceID, expectedBackProgressID)

        var forwardProgressID: UUID?
        var forwardProgressSourceID: UUID?
        let forwardFinished = expectation(description: "history forward navigation finished")
        observeHistoryCommit = { state in
            guard state.pageURL == secondURL else { return }
            XCTAssertNil(navigator.issuedNavigationIdentity)
            let progressID = state.committedNavigationProgressID
            forwardProgressID = progressID
            XCTAssertEqual(navigator.issuedNavigationProgressURL, secondURL)
            XCTAssertTrue(navigator.issuedNavigationProgressHasStarted)
            forwardProgressSourceID = navigator.captureReaderModeProgressSource(
                progressID: progressID,
                forCommittedURL: secondURL
            )
        }
        probe.finished = { source in
            if source.url == secondURL { forwardFinished.fulfill() }
        }
        navigator.goForward()
        await fulfillment(of: [forwardFinished], timeout: 10)
        let expectedForwardProgressID = try XCTUnwrap(forwardProgressID)
        let expectedForwardReceipt = try XCTUnwrap(forwardProgressSourceID)
        XCTAssertEqual(expectedForwardReceipt, expectedForwardProgressID)

        var replacementProgressID: UUID?
        var replacementProgressSourceID: UUID?
        let sameURLFinished = expectation(description: "new same-URL navigation finished")
        observeHistoryCommit = { state in
            guard state.pageURL == secondURL else { return }
            XCTAssertNotNil(navigator.issuedNavigationIdentity)
            guard let progressID = state.committedNavigationProgressID else {
                return XCTFail("The same-URL navigation must publish its committed progress identity")
            }
            replacementProgressID = progressID
            XCTAssertNotEqual(progressID, expectedForwardReceipt)
            XCTAssertNil(navigator.captureReaderModeProgressSource(
                progressID: expectedForwardReceipt,
                forCommittedURL: secondURL
            ), "The old forward receipt must not capture a newer same-URL navigation")
            replacementProgressSourceID = navigator.captureReaderModeProgressSource(
                progressID: progressID,
                forCommittedURL: secondURL
            )
        }
        probe.finished = { source in
            if source.url == secondURL { sameURLFinished.fulfill() }
        }
        navigator.load(URLRequest(url: secondURL))
        await fulfillment(of: [sameURLFinished], timeout: 10)
        let expectedReplacementProgressID = try XCTUnwrap(replacementProgressID)
        XCTAssertEqual(replacementProgressSourceID, expectedReplacementProgressID)
        XCTAssertEqual(navigator.issuedNavigationProgressSourceID, expectedReplacementProgressID)

        // A real Reader Mode render transfers only restore ownership. It does
        // not make the original native request current for playback or reload.
        probe.finished = nil
        observeHistoryCommit = nil
        let linked = try XCTUnwrap(navigator.latestRequestReceipt)
        XCTAssertTrue(linked.issuedNavigationIdentity.matchesProgressID(expectedReplacementProgressID))
        let prepared = try XCTUnwrap(navigator.loadPreparedData(
            Data("<p>Reader</p>".utf8), mimeType: "text/html", characterEncodingName: "utf-8",
            baseURL: secondURL, progressSourceID: expectedReplacementProgressID
        ))
        XCTAssertEqual(navigator.latestRequestReceipt, linked)
        XCTAssertFalse(navigator.isCurrent(linked))
        XCTAssertTrue(navigator.isCurrent(prepared))
        XCTAssertNil(navigator.loadPreparedData(
            Data(), mimeType: "text/html", characterEncodingName: "utf-8",
            baseURL: secondURL, progressSourceID: expectedReplacementProgressID
        ))
        XCTAssertEqual(navigator.latestRequestReceipt, linked)
        XCTAssertTrue(navigator.isCurrent(prepared))
    }

    func testRefusedAndReplayedReservationsCannotChangeActualRequest() {
        let navigator = WebViewNavigator()
        let old = navigator.beginNavigationIntent()
        let current = navigator.beginNavigationIntent()
        XCTAssertEqual(navigator.dispatch(URLRequest(url: url), for: old), .refused)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastRequestURL, "nil")
        guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: url), for: current) else {
            return XCTFail("Latest reservation must dispatch")
        }
        XCTAssertEqual(navigator.dispatch(URLRequest(url: URL(string: "https://example.com/replay")!), for: current), .refused)
        XCTAssertTrue(navigator.isCurrent(receipt))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastRequestURL, url.absoluteString)
    }

    func testIntentFromAnotherNavigatorCannotDispatch() {
        let source = WebViewNavigator(), other = WebViewNavigator()
        let intent = source.beginNavigationIntent()
        XCTAssertFalse(other.isCurrent(intent))
        XCTAssertEqual(other.dispatch(URLRequest(url: url), for: intent), .refused)
        XCTAssertEqual(other.debugLoadSnapshot.lastRequestURL, "nil")
        XCTAssertTrue(source.isCurrent(intent))
    }

    func testDataAndHTMLProducersInvalidateSameBaseURLReservations() {
        let navigator = WebViewNavigator()
        let beforeData = navigator.beginNavigationIntent()
        navigator.load(Data("body".utf8), mimeType: "text/plain", characterEncodingName: "utf-8", baseURL: url)
        XCTAssertFalse(navigator.isCurrent(beforeData))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)
        let beforeHTML = navigator.navigationIntent
        navigator.loadHTML("<p>saved</p>", baseURL: url)
        XCTAssertFalse(navigator.isCurrent(beforeHTML))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastHTMLBaseURL, url.absoluteString)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
    }

    func testExplicitReloadAndHistoryCommandsRetirePendingIntentEvenWithoutAttachment() {
        let navigator = WebViewNavigator()
        let commands: [() -> Void] = [
            { navigator.reload() }, { navigator.reloadLast() },
            { navigator.reloadWithoutContentRules() },
            { navigator.goBack() }, { navigator.goForward() }
        ]
        for command in commands {
            let before = navigator.beginNavigationIntent()
            command()
            XCTAssertFalse(navigator.isCurrent(before))
        }
    }

    func testInitialAttachmentPreservesQueuedRequestButDetachRetiresReceipt() {
        let navigator = WebViewNavigator()
        let intent = navigator.beginNavigationIntent()
        guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: url), for: intent) else {
            return XCTFail("Pre-attachment request must queue")
        }
        let webView = WKWebView(frame: .zero)
        navigator.webView = webView
        XCTAssertTrue(navigator.isCurrent(receipt))
        XCTAssertEqual(navigator.latestRequestReceipt, receipt)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastRequestURL, url.absoluteString)
        navigator.webView = nil
        XCTAssertFalse(navigator.isCurrent(receipt))
        XCTAssertNil(navigator.latestRequestReceipt)
    }

    func testReplacingAttachedWebViewRetiresOriginalRequestAuthority() {
        let navigator = WebViewNavigator()
        let original = WKWebView(frame: .zero)
        navigator.webView = original
        let intent = navigator.beginNavigationIntent()
        let replacement = WKWebView(frame: .zero)
        navigator.webView = replacement
        XCTAssertFalse(navigator.isCurrent(intent))
        let nextIntent = navigator.beginNavigationIntent()
        navigator.webView = replacement
        XCTAssertTrue(navigator.isCurrent(nextIntent))
    }
}

@MainActor
private final class IssuedRequestProbeWebView: EnhancedWKWebView {
    var refusedRequestURL: URL?
    var afterReloadStarts: ((WKNavigation?) -> Void)?
    private(set) var refusedRequests = 0

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let refusedRequestURL, request.url == refusedRequestURL {
            self.refusedRequestURL = nil
            refusedRequests += 1
            return nil
        }
        return super.load(request)
    }

    override func reload() -> WKNavigation? {
        let navigation = super.reload()
        let action = afterReloadStarts
        afterReloadStarts = nil
        action?(navigation)
        return navigation
    }
}

@MainActor
private final class IssuedNavigationProbe: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    var policy: ((WKWebView, WKNavigationAction, WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences))?
    var started: ((WKWebView, WKNavigation) -> Void)?
    var committed: ((WKWebView, WKNavigation) -> Void)?
    var finishedNavigation: ((WKWebView, WKNavigation) -> Void)?
    var finished: ((WKWebView) -> Void)?
    var lastAction: WKNavigationAction?
    var lastNavigation: WKNavigation?
    var committedURLs: [String] = []
    var committedNavigations: [String: WKNavigation] = [:]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        lastAction = action
        return await policy?(webView, action, preferences) ?? (.allow, preferences)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let navigation else { return }
        lastNavigation = navigation
        started?(webView, navigation)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let navigation else { return }
        committedURLs.append(webView.url?.absoluteString ?? "nil")
        committedNavigations[webView.url?.absoluteString ?? "nil"] = navigation
        committed?(webView, navigation)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let navigation { finishedNavigation?(webView, navigation) }
        finished?(webView)
    }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let bytes = Data("<html><body>Owned navigation fixture.</body></html>".utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: bytes.count, textEncodingName: "utf-8"))
        task.didReceive(bytes)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
