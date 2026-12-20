import XCTest
import WebKit
import struct SwiftUI.Binding
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import SwiftUIWebView

private actor JavaScriptEvaluationRecorder {
    private var scripts = [String]()

    func record(_ script: String) {
        scripts.append(script)
    }

    func recordedScripts() -> [String] {
        scripts
    }
}

private actor JavaScriptEvaluationGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor ComposedHandlerCancellationGate {
    private var didEnter = false
    private var didRelease = false
    private var entryWaiters = [CheckedContinuation<Void, Never>]()
    private var releaseWaiters = [CheckedContinuation<Void, Never>]()

    func enterAndWaitForRelease() async {
        if !didEnter {
            didEnter = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        if didRelease { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if didEnter { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        guard !didRelease else { return }
        didRelease = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@MainActor
private final class DocumentCallbackCancellationCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}

#if os(iOS)
@MainActor
private final class WebViewNavigationDelegateSentinel: NSObject, WKNavigationDelegate {}
#endif

@MainActor
private final class JavaScriptContinuationState {
    var shouldContinue: Bool
    var evaluationCount = 0
    var stopEvaluationCount = 0

    init(shouldContinue: Bool) {
        self.shouldContinue = shouldContinue
    }
}


@MainActor
private final class DocumentGenerationBox {
    var value: UInt64 = 0
}

private final class FrameProbeMessageHandler: NSObject, WKScriptMessageHandler {
    var onMessage: ((WKScriptMessage) -> Void)?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        onMessage?(message)
    }
}

@MainActor
private final class RecordingLoadWebView: EnhancedWKWebView {
    struct RecordedHTMLLoad {
        let html: String
        let baseURL: URL?
    }

    struct RecordedDataLoad {
        let data: Data
        let mimeType: String
        let characterEncodingName: String
        let baseURL: URL
    }

    var simulatedURL: URL?
    private(set) var loadedRequests = [URLRequest]()
    private(set) var loadedHTML = [RecordedHTMLLoad]()
    private(set) var loadedData = [RecordedDataLoad]()

    override var url: URL? {
        simulatedURL ?? super.url
    }

    override func load(_ request: URLRequest) -> WKNavigation? {
        loadedRequests.append(request)
        simulatedURL = request.url
        return nil
    }

    override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        loadedHTML.append(RecordedHTMLLoad(html: string, baseURL: baseURL))
        simulatedURL = baseURL
        return nil
    }

    override func load(
        _ data: Data,
        mimeType: String,
        characterEncodingName: String,
        baseURL: URL
    ) -> WKNavigation? {
        loadedData.append(RecordedDataLoad(
            data: data,
            mimeType: mimeType,
            characterEncodingName: characterEncodingName,
            baseURL: baseURL
        ))
        simulatedURL = baseURL
        return nil
    }
}

@MainActor
private func drainMainDispatchQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async {
            continuation.resume()
        }
    }
}

@MainActor
private final class NavigationPublicationProbeWebView: EnhancedWKWebView {
    var summaryRequests = 0

    override func evaluateJavaScript(
        _ javaScriptString: String,
        completionHandler: (@MainActor @Sendable (Any?, Error?) -> Void)? = nil
    ) {
        if javaScriptString == webViewReaderDocumentSummaryScript { summaryRequests += 1 }
        super.evaluateJavaScript(javaScriptString, completionHandler: completionHandler)
    }
}

@MainActor
final class WebViewScriptCallerTests: XCTestCase {
    func testMainFrameResponseStaysWithTheStartedNavigationAcrossSameURLPolicies() throws {
        var documents = WebViewMainFrameDocuments()
        let url = try XCTUnwrap(URL(string: "https://example.org/book.pdf"))
        let first = NSObject(), second = NSObject()
        var request = URLRequest(url: url)
        request.setValue("first", forHTTPHeaderField: "X-Document")
        documents.allow(request, type: .linkActivated)
        documents.start(first)
        documents.respond(URLResponse(url: url, mimeType: "application/pdf",
                                      expectedContentLength: 10, textEncodingName: nil))
        documents.beginPolicy()
        request.setValue("second", forHTTPHeaderField: "X-Document")
        documents.allow(request, type: .reload)
        guard case let .committed(old, _, original, _, mime, _) = documents.commit(first, url: url, item: nil)
        else { return XCTFail("Missing first commit") }
        XCTAssertEqual(original?.value(forHTTPHeaderField: "X-Document"), "first")
        XCTAssertEqual(mime, "application/pdf")
        documents.start(second)
        documents.failProvisional(first)
        documents.respond(try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                       headerFields: ["Content-Type": "text/html"])))
        guard case let .committed(id, _, next, type, html, status) = documents.commit(second, url: url, item: nil)
        else { return XCTFail("Missing second commit") }
        XCTAssertNotEqual(id, old)
        XCTAssertEqual(next?.value(forHTTPHeaderField: "X-Document"), "second")
        XCTAssertEqual(type, .reload)
        XCTAssertEqual(html, "text/html")
        XCTAssertEqual(status, 200)
        XCTAssertNil(documents.failCommitted(first))
        guard case let .retired(retired)? = documents.reset() else { return XCTFail("Missing retirement") }
        XCTAssertEqual(retired, id)
        XCTAssertNil(documents.reset())
    }

    func testMainFrameRejectsCancelledFormAndUnownedResponseEvidence() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/book.pdf"))
        let response = URLResponse(url: url, mimeType: "application/pdf", expectedContentLength: 10, textEncodingName: nil)
        for scenario in ["cancelled", "form", "unowned", "failed", "detached", "no-response", "ambiguous"] {
            var documents = WebViewMainFrameDocuments()
            let navigation = NSObject()
            documents.allow(URLRequest(url: url), type: scenario == "form" ? .formSubmitted : .other)
            if scenario == "cancelled" { documents.beginPolicy() }
            if scenario == "ambiguous" {
                documents.beginPolicy()
                documents.allow(URLRequest(url: url), type: .reload)
            }
            documents.start(navigation)
            if scenario != "no-response" { documents.respond(response) }
            if scenario == "failed" { documents.failProvisional(navigation) }
            if scenario == "detached" { _ = documents.reset() }
            let owner = scenario == "unowned" ? NSObject() : navigation
            guard case let .committed(_, _, original, _, mime, _) = documents.commit(owner, url: url, item: nil)
            else { return XCTFail("Missing commit") }
            XCTAssertNil(original, scenario)
            XCTAssertNil(mime, scenario)
        }
    }

    func testMainFrameRejectsLateResponsesOverlappingStartsAndRedirectLoops() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/download"))
        let pdf = URLResponse(url: url, mimeType: "application/pdf", expectedContentLength: 10, textEncodingName: nil)
        let first = NSObject(), second = NSObject()
        for scenario in ["legacy-overlap", "late-response", "wrong-start", "redirect-loop", "missing-handle"] {
            var documents = WebViewMainFrameDocuments()
            let legacy = scenario == "legacy-overlap"
            if legacy || scenario == "late-response" {
                documents.allow(URLRequest(url: url), type: .other, navigation: legacy ? nil : first)
                documents.start(first)
            }
            documents.beginPolicy()
            documents.allow(URLRequest(url: url), type: .reload,
                            navigation: legacy ? nil : (scenario == "wrong-start" ? first : second))
            documents.start(second)
            if scenario == "redirect-loop" { documents.redirect(second) }
            documents.respond(pdf, navigation: legacy || scenario == "missing-handle" ? nil
                              : (scenario == "late-response" ? first : second))
            guard case let .committed(_, _, request, _, mime, _) = documents.commit(second, url: url, item: nil)
            else { return XCTFail("Missing commit") }
            XCTAssertNil(request, scenario)
            XCTAssertNil(mime, scenario)
        }
    }

    func testMainFrameBoundResponseSurvivesStaleRedirectAndLegacyFragmentDoesNotConsumeReload() throws {
        let base = try XCTUnwrap(URL(string: "https://example.org/download"))
        let url = try XCTUnwrap(URL(string: "https://example.org/download#page=2"))
        let pdf = URLResponse(url: url, mimeType: "application/pdf", expectedContentLength: 10, textEncodingName: nil)
        let first = NSObject(), second = NSObject()
        for legacy in [false, true] {
            var documents = WebViewMainFrameDocuments()
            documents.allow(URLRequest(url: url), type: .linkActivated,
                            navigation: legacy ? nil : first, currentURL: base)
            if !legacy { documents.start(first) }
            documents.beginPolicy()
            documents.allow(URLRequest(url: url), type: .reload, navigation: legacy ? nil : second)
            documents.start(second)
            documents.respond(pdf, navigation: legacy ? nil : second)
            documents.redirect(first)
            documents.respond(URLResponse(url: url, mimeType: "text/html", expectedContentLength: 10,
                                          textEncodingName: nil), navigation: first)
            guard case let .committed(_, _, request, type, mime, _) = documents.commit(second, url: url, item: nil)
            else { return XCTFail("Missing commit") }
            XCTAssertEqual(request?.url, url)
            XCTAssertEqual(type, .reload)
            XCTAssertEqual(mime, "application/pdf")
        }
    }

    func testMainFrameOptOutRetiresOnceWithBoundStore() {
        let model = WebView(navigator: WebViewNavigator(), state: .constant(.empty), scriptCaller: WebViewScriptCaller())
        let coordinator = model.makeCoordinatorForTesting()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = EnhancedWKWebView(frame: .zero, configuration: configuration)
        coordinator.scheduleWebViewBinding(webView, paginationReason: "test.opt-out")
        var committed: UUID?
        var retired = [UUID]()
        coordinator.onMainFrameDocument = { event, store in
            XCTAssertTrue(store === configuration.websiteDataStore)
            switch event {
            case let .committed(id, _, _, _, _, _): committed = id
            case let .retired(id): retired.append(id)
            }
        }
        coordinator.webView(webView, didCommit: nil)
        coordinator.onMainFrameDocument = nil
        coordinator.tearDownBindingsForDetachedWebView(webView)
        XCTAssertNotNil(committed)
        XCTAssertEqual(retired, [committed].compactMap { $0 })
    }

    func testHTTPClientContextCapturesBoundHTTPOnlyCookiesAndUserAgent() async throws {
        let caller = WebViewScriptCaller()
        let model = WebView(navigator: WebViewNavigator(), state: .constant(.empty), scriptCaller: caller)
        let coordinator = model.makeCoordinatorForTesting()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = EnhancedWKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = "ManabiHTTPContextTest/1"
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "example.com", .path: "/private", .name: "session",
            .value: "native-only", .secure: "TRUE", .init("HttpOnly"): "TRUE"
        ]))
        XCTAssertTrue(cookie.isHTTPOnly)
        await withCheckedContinuation { continuation in
            configuration.websiteDataStore.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }
        coordinator.scheduleWebViewBinding(webView, paginationReason: "test.http-context")
        coordinator.webView(webView, didCommit: nil)
        coordinator.installScriptCallerBinding(
            for: webView,
            asyncCaller: { [weak webView] script, arguments, frame, world in
                guard let webView else { throw CancellationError() }
                let value = try await webView.callAsyncJavaScriptUsingCompletionHandler(
                    script, arguments: arguments ?? [:], in: frame, contentWorld: world ?? .page
                )
                return WebViewScriptCaller.JavaScriptEvaluationResult(value)
            },
            unsafeCaller: nil, snapshotCapture: nil
        )
        defer { coordinator.tearDownBindingsForDetachedWebView(webView) }
        let token = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let context = try await caller.captureHTTPClientContext(requiring: token)
        XCTAssertEqual(context.userAgent, "ManabiHTTPContextTest/1")
        let captured = try XCTUnwrap(context.cookies.first { $0.name == "session" })
        XCTAssertEqual(captured.value, "native-only")
        XCTAssertEqual(captured.path, "/private")
        XCTAssertTrue(captured.isSecure)
        XCTAssertTrue(captured.isHTTPOnly)
        let fence = try XCTUnwrap(caller.makeJavaScriptBindingCommitFence(requiring: token))
        XCTAssertTrue(fence())
        coordinator.webView(webView, didCommit: nil)
        XCTAssertFalse(fence())
    }

    private enum HTTPContextRetirement {
        case replacement, sameURLCommit, cancellation
    }

    private func assertHTTPContextRejectsRetirementDuringUserAgent(
        _ retirement: HTTPContextRetirement
    ) async throws {
        let caller = WebViewScriptCaller()
        let model = WebView(navigator: WebViewNavigator(), state: .constant(.empty), scriptCaller: caller)
        let coordinator = model.makeCoordinatorForTesting()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = RecordingLoadWebView(frame: .zero, configuration: configuration)
        webView.simulatedURL = URL(string: "https://example.com/same")
        let replacement = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.scheduleWebViewBinding(webView, paginationReason: "test.http-retirement")
        coordinator.webView(webView, didCommit: nil)
        let gate = JavaScriptEvaluationGate()
        let entered = expectation(description: "bound User-Agent evaluation entered")
        coordinator.installScriptCallerBinding(
            for: webView,
            asyncCaller: { script, _, _, _ in
                XCTAssertEqual(script, "return navigator.userAgent;")
                entered.fulfill()
                await gate.wait()
                return WebViewScriptCaller.JavaScriptEvaluationResult("retired-agent")
            },
            unsafeCaller: nil, snapshotCapture: nil
        )
        let token = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let task = Task { @MainActor in
            do {
                _ = try await caller.captureHTTPClientContext(requiring: token)
                XCTFail("Retired HTTP context must not escape")
            } catch is CancellationError {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [entered], timeout: 10)
        switch retirement {
        case .replacement:
            coordinator.scheduleWebViewBinding(replacement, paginationReason: "test.http-replacement")
            coordinator.webView(replacement, didCommit: nil)
            coordinator.installScriptCallerBinding(
                for: replacement,
                asyncCaller: { _, _, _, _ in
                    XCTFail("Retired request must not evaluate on replacement")
                    return WebViewScriptCaller.JavaScriptEvaluationResult("replacement")
                },
                unsafeCaller: nil, snapshotCapture: nil
            )
        case .sameURLCommit:
            let originalURL = webView.url
            coordinator.webView(webView, didCommit: nil)
            XCTAssertEqual(webView.url, originalURL)
            XCTAssertNotEqual(caller.currentJavaScriptBindingToken, token)
        case .cancellation:
            task.cancel()
        }
        // Opening the gate also admits a late evaluator if the bounded arrival
        // failed, so no continuation can be installed after its release chance.
        await gate.open()
        await task.value
        coordinator.tearDownBindingsForDetachedWebView(webView)
        coordinator.tearDownBindingsForDetachedWebView(replacement)
    }

    func testHTTPClientContextRejectsActualBindingReplacement() async throws {
        try await assertHTTPContextRejectsRetirementDuringUserAgent(.replacement)
    }

    func testHTTPClientContextRejectsSameURLDocumentCommit() async throws {
        try await assertHTTPContextRejectsRetirementDuringUserAgent(.sameURLCommit)
    }

    func testHTTPClientContextRejectsCancellationDuringUserAgent() async throws {
        try await assertHTTPContextRejectsRetirementDuringUserAgent(.cancellation)
    }

    private func assertHTTPContextRejectsRetirementDuringCookieRead(
        _ retirement: HTTPContextRetirement
    ) async throws {
        let caller = WebViewScriptCaller()
        let generation = DocumentGenerationBox()
        let gate = JavaScriptEvaluationGate()
        let entered = expectation(description: "bound native cookie read entered")
        caller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { _, _, _, _ in
                XCTFail("Retired cookie result must not authorize a User-Agent evaluation")
                return WebViewScriptCaller.JavaScriptEvaluationResult("unexpected")
            },
            unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil },
            documentGenerationProvider: { generation.value },
            httpCookieCapture: {
                entered.fulfill()
                await gate.wait()
                return []
            }
        )
        let token = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let task = Task { @MainActor in
            do {
                _ = try await caller.captureHTTPClientContext(requiring: token)
                XCTFail("Retired cookie read must not escape")
            } catch is CancellationError {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        switch retirement {
        case .replacement:
            caller.installBinding(
                ownedBy: UUID(),
                asyncCaller: { _, _, _, _ in
                    XCTFail("Retired cookie read must not evaluate on replacement")
                    return WebViewScriptCaller.JavaScriptEvaluationResult("replacement")
                },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
            )
        case .sameURLCommit:
            generation.value &+= 1
        case .cancellation:
            task.cancel()
        }
        await gate.open()
        await task.value
    }

    func testHTTPClientContextRejectsReplacementDuringCookieRead() async throws {
        try await assertHTTPContextRejectsRetirementDuringCookieRead(.replacement)
    }

    func testHTTPClientContextRejectsDocumentRetirementDuringCookieRead() async throws {
        try await assertHTTPContextRejectsRetirementDuringCookieRead(.sameURLCommit)
    }

    func testHTTPClientContextRejectsCancellationDuringCookieRead() async throws {
        try await assertHTTPContextRejectsRetirementDuringCookieRead(.cancellation)
    }

    private enum NavigationPublicationEvent: CaseIterable, Equatable {
        case provisionalStart, commit, finish, provisionalFailure, committedFailure, termination

        var expectedCallbacks: [String] {
            switch self {
            case .provisionalStart: return []
            case .commit: return ["commit-invalidation", "commit"]
            case .finish: return ["finish"]
            case .provisionalFailure, .committedFailure: return ["failure-disposition", "failure"]
            case .termination: return ["termination-invalidation"]
            }
        }
    }

    func testNavigationPublicationRetirementSuppressesOriginalCallbacks() {
        for event in NavigationPublicationEvent.allCases {
            for replacement in ["view", "document", "caller"] {
                exerciseNavigationPublication(event, replacement: replacement)
            }
            exerciseNavigationPublication(event, replacement: "caller", installedBinding: false)
            exerciseNavigationPublication(event, replacement: "caller-aba", installedBinding: false)
        }
    }

    func testLiveNavigationPublicationRetainsCallbacksForConstantAndMutableBindings() {
        for event in NavigationPublicationEvent.allCases {
            exerciseNavigationPublication(event, replacement: nil)
            exerciseNavigationPublication(event, replacement: nil, constantBinding: true)
            exerciseNavigationPublication(event, replacement: nil, installedBinding: false)
        }
    }

    private func exerciseNavigationPublication(_ event: NavigationPublicationEvent,
                                               replacement: String?, constantBinding: Bool = false,
                                               installedBinding: Bool = true) {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let caller = WebViewScriptCaller(), nextCaller = WebViewScriptCaller()
        var state = WebViewState.empty
        var callbacks = [String]()
        var retire: (() -> Void)?
        var armed = false
        var retirements = 0
        let binding = Binding(get: { state }, set: { value in
            state = value
            if armed {
                armed = false
                retire?()
            }
        })
        let model = WebView(navigator: navigator,
            state: constantBinding ? .constant(.empty) : binding, scriptCaller: caller,
            onNavigationCommitted: { _ in callbacks.append("commit") },
            onNavigationFinished: { _ in callbacks.append("finish") },
            onNavigationFailed: { _ in callbacks.append("failure") },
            onNavigationFailedWithDisposition: { _, _ in callbacks.append("failure-disposition") },
            onDocumentContextInvalidated: { _, reason in
                if reason == .navigationCommitted { callbacks.append("commit-invalidation") }
                if reason == .webContentProcessTerminated { callbacks.append("termination-invalidation") }
            })
        let coordinator = model.makeCoordinatorForTesting()
        let source = EnhancedWKWebView(frame: .zero, configuration: .init())
        let successor = EnhancedWKWebView(frame: .zero, configuration: .init())
        coordinator.setWebView(source)
        if installedBinding {
            coordinator.installScriptCallerBinding(for: source,
                asyncCaller: { _, _, _, _ in .init(nil) }, unsafeCaller: nil, snapshotCapture: nil)
        }
        coordinator.webView(source, didCommit: nil)
        if event == .provisionalFailure {
            coordinator.webView(source, didStartProvisionalNavigation: nil)
        }
        callbacks.removeAll()
        retire = {
            retirements += 1
            switch replacement {
            case "view":
                coordinator.setWebView(successor)
                coordinator.installScriptCallerBinding(for: successor,
                    asyncCaller: { _, _, _, _ in .init(nil) }, unsafeCaller: nil, snapshotCapture: nil)
            case "document": coordinator.webView(source, didCommit: nil)
            case "caller", "caller-aba":
                coordinator.updateScriptCaller(nextCaller)
                if replacement == "caller-aba" { coordinator.updateScriptCaller(caller) }
                if installedBinding {
                    coordinator.installScriptCallerBinding(for: source,
                        asyncCaller: { _, _, _, _ in .init(nil) }, unsafeCaller: nil, snapshotCapture: nil)
                }
            default: break
            }
            // A nested successor commit is valid. Only callbacks occurring
            // after this replacement returns belong to the obsolete receipt.
            callbacks.removeAll()
            state.pageTitle = "successor-state"
            state.isProvisionallyNavigating = false
        }
        defer {
            retire = nil
            coordinator.tearDownBindingsForDetachedWebView(source)
            coordinator.tearDownBindingsForDetachedWebView(successor)
            source.stopLoading()
            successor.stopLoading()
        }
        armed = replacement != nil
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        switch event {
        case .provisionalStart: coordinator.webView(source, didStartProvisionalNavigation: nil)
        case .commit: coordinator.webView(source, didCommit: nil)
        case .finish: coordinator.webView(source, didFinish: nil)
        case .provisionalFailure: coordinator.webView(source, didFailProvisionalNavigation: nil, withError: error)
        case .committedFailure: coordinator.webView(source, didFail: nil, withError: error)
        case .termination: coordinator.webViewWebContentProcessDidTerminate(source)
        }
        XCTAssertEqual(callbacks, replacement == nil ? event.expectedCallbacks : [], "\(event)/\(replacement ?? "live")")
        XCTAssertEqual(retirements, replacement == nil ? 0 : 1)
        if replacement != nil {
            XCTAssertEqual(state.pageTitle, "successor-state")
            XCTAssertFalse(state.isProvisionallyNavigating)
        }
    }

    func testCommitInvalidationReentryCannotPublishOriginalCommitToReplacement() {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let source = EnhancedWKWebView(frame: .zero, configuration: .init())
        let successor = EnhancedWKWebView(frame: .zero, configuration: .init())
        var replace: (() -> Void)?
        var committed = 0
        let model = WebView(navigator: navigator, state: .constant(.empty),
            onNavigationCommitted: { _ in committed += 1 },
            onDocumentContextInvalidated: { _, reason in
                if reason == .navigationCommitted { replace?() }
            })
        let coordinator = model.makeCoordinatorForTesting()
        coordinator.setWebView(source)
        replace = { coordinator.setWebView(successor) }
        defer { replace = nil; coordinator.tearDownBindingsForDetachedWebView(successor) }
        coordinator.webView(source, didCommit: nil)
        XCTAssertEqual(committed, 0)
        XCTAssertTrue(navigator.webView === successor)
    }

    func testFailureDispositionReentryCannotPublishLegacyFailureToReplacement() {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let source = EnhancedWKWebView(frame: .zero, configuration: .init())
        let successor = EnhancedWKWebView(frame: .zero, configuration: .init())
        var replace: (() -> Void)?
        var failed = 0
        let model = WebView(navigator: navigator, state: .constant(.empty),
            onNavigationFailed: { _ in failed += 1 },
            onNavigationFailedWithDisposition: { _, _ in replace?() })
        let coordinator = model.makeCoordinatorForTesting()
        coordinator.setWebView(source)
        replace = { coordinator.setWebView(successor) }
        defer { replace = nil; coordinator.tearDownBindingsForDetachedWebView(successor) }
        coordinator.webView(source, didFail: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
        XCTAssertEqual(failed, 0)
        XCTAssertTrue(navigator.webView === successor)
    }

    func testStateEqualityCannotAuthorizeURLPublicationAfterDocumentReentry() {
        for replacement in ["document", "caller", "caller-aba", "same-caller"] {
            exerciseEqualStatePublicationReentry(replacement: replacement)
        }
    }

    private func exerciseEqualStatePublicationReentry(replacement: String) {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let source = EnhancedWKWebView(frame: .zero, configuration: .init())
        let caller = WebViewScriptCaller(), nextCaller = WebViewScriptCaller()
        var state = WebViewState.empty
        var replace: (() -> Void)?
        var urlPublications = 0
        let model = WebView(navigator: navigator,
            state: Binding(get: { state }, set: { value in
                state = value
                if let operation = replace {
                    replace = nil
                    operation()
                    // Equal display state does not restore the old document.
                    state = value
                }
            }), scriptCaller: caller, onURLChanged: { _ in urlPublications += 1 })
        let coordinator = model.makeCoordinatorForTesting()
        coordinator.setWebView(source)
        coordinator.webView(source, didCommit: nil)
        replace = {
            if replacement == "same-caller" {
                coordinator.updateScriptCaller(caller)
            } else if replacement != "document" {
                // Neither caller has an installed binding: nil token equality
                // must not grant ownership to the replacement caller.
                coordinator.updateScriptCaller(nextCaller)
                if replacement == "caller-aba" { coordinator.updateScriptCaller(caller) }
            } else {
                coordinator.webView(source, didCommit: nil)
            }
            urlPublications = 0
        }
        defer { replace = nil; coordinator.tearDownBindingsForDetachedWebView(source) }
        _ = coordinator.setLoading(true, pageURL: URL(string: "https://example.com/retired")!)
        XCTAssertEqual(urlPublications, replacement == "same-caller" ? 1 : 0,
                       "Equal state on the same WebView cannot revive a retired native publication")
    }

    func testFinishCallbackReentryDoesNotExtractReplacementDocument() {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let source = NavigationPublicationProbeWebView(frame: .zero, configuration: .init())
        var replace: (() -> Void)?
        let model = WebView(navigator: navigator, state: .constant(.empty),
            onNavigationFinished: { _ in replace?() })
        let coordinator = model.makeCoordinatorForTesting()
        coordinator.setWebView(source)
        coordinator.webView(source, didCommit: nil)
        replace = {
            coordinator.webView(source, didCommit: nil)
            source.summaryRequests = 0
        }
        defer { replace = nil; coordinator.tearDownBindingsForDetachedWebView(source) }
        coordinator.webView(source, didFinish: nil)
        XCTAssertEqual(source.summaryRequests, 0,
                       "An old finish cannot start extraction after its callback admits another document")
    }

    private func waitForRecordedFallbackRequest(
        on webView: RecordingLoadWebView
    ) async throws {
        // WKWebView may launch its WebContent process lazily. In the macOS
        // test host that startup can temporarily hold the main actor longer
        // than the fallback delay, so wait for the observable request rather
        // than coupling the assertion to a fixed 50 ms sleep.
        for _ in 0..<100 {
            if !webView.loadedRequests.isEmpty { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testRegisteredReturnOwnerRetainsOriginatingPoolUntilTheLeaseReturns() {
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = model.makeCoordinatorForTesting()
        var originalPool: WebViewPool? = WebViewPool(warmUpCount: 0, keepAliveCount: 0)
        weak var weakOriginalPool = originalPool
        let replacementPool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let webView = originalPool!.dequeue {
            EnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 640),
                configuration: WKWebViewConfiguration()
            )
        }
        coordinator.registerReturnOwner(for: webView, pool: originalPool)
        coordinator.webViewPool = replacementPool

        originalPool = nil
        XCTAssertNotNil(weakOriginalPool)
        func returnToOriginatingPool(_ pool: WebViewPool?) {
            guard let pool else {
                XCTFail("The registered lease must retain its originating pool")
                return
            }
            XCTAssertTrue(coordinator.returnPool(for: webView) === pool)
            XCTAssertTrue(
                coordinator.returnWebView(
                    webView,
                    to: pool,
                    resetURL: nil
                )
            )
            XCTAssertEqual(pool.leasedCount, 0)
        }
        returnToOriginatingPool(weakOriginalPool)
        XCTAssertNil(weakOriginalPool)
        XCTAssertEqual(replacementPool.retainedCount, 0)
    }

    func testRegisteredReturnPoolSurvivesConfiguredPoolReplacement() {
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let originalPool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let replacementPool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let webView = originalPool.dequeue {
            EnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 640),
                configuration: WKWebViewConfiguration()
            )
        }
        coordinator.registerReturnOwner(for: webView, pool: originalPool)
        coordinator.webViewPool = replacementPool

        XCTAssertTrue(coordinator.returnPool(for: webView) === originalPool)
        XCTAssertTrue(coordinator.returnWebView(webView, to: originalPool, resetURL: nil))
        XCTAssertEqual(originalPool.leasedCount, 0)
        XCTAssertEqual(originalPool.retainedCount, 1)
        XCTAssertEqual(replacementPool.retainedCount, 0)
    }

    func testRegisteredReturnOwnerRejectsADifferentWebViewInsteadOfUsingTheCurrentPool() {
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let ownedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )
        let staleWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )
        coordinator.registerReturnOwner(for: ownedWebView, pool: pool)
        coordinator.webViewPool = pool

        XCTAssertTrue(coordinator.returnPool(for: ownedWebView) === pool)
        XCTAssertNil(coordinator.returnPool(for: staleWebView))
    }

    func testUnpooledWebViewDoesNotBecomeOwnedByALaterConfiguredPool() {
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let laterPool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )
        coordinator.registerReturnOwner(for: webView, pool: nil)
        coordinator.webViewPool = laterPool

        XCTAssertNil(coordinator.returnPool(for: webView))
        coordinator.releaseUnpooledWebViewOwner(webView)
        XCTAssertTrue(coordinator.returnPool(for: webView) === laterPool)
    }

#if os(iOS)
    func testDismantleTerminalizesLifecycleBeforeReturningTheWebView() {
        let navigator = WebViewNavigator()
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            webViewPool: pool,
            lifecycleConfig: WebViewLifecycleConfig(autoUnloadOnDisappear: true)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let webView = pool.dequeue {
            EnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 640),
                configuration: WKWebViewConfiguration()
            )
        }
        coordinator.registerReturnOwner(for: webView, pool: pool)
        let controller = WebViewController(webView: webView)
        controller.onViewDidAppear = {}
        controller.onViewWillDisappear = {}
        controller.onViewDidDisappear = {}
        controller.onWillAttachToParent = {}
        controller.onDidDetachFromParent = {}

        WebView.dismantleUIViewController(controller, coordinator: coordinator)

        XCTAssertTrue(controller.isWebViewUnloaded)
        XCTAssertNil(controller.onViewDidAppear)
        XCTAssertNil(controller.onViewWillDisappear)
        XCTAssertNil(controller.onViewDidDisappear)
        XCTAssertNil(controller.onWillAttachToParent)
        XCTAssertNil(controller.onDidDetachFromParent)
        XCTAssertEqual(pool.leasedCount, 0)
        XCTAssertEqual(pool.retainedCount, 1)

        coordinator.unloadWebViewIfNeeded(controller: controller)
        XCTAssertEqual(pool.retainedCount, 1)
    }
#endif

#if os(iOS)
    func testAlreadyUnloadedControllerReloadsWhenFutureAutoUnloadIsDisabled() {
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            lifecycleConfig: WebViewLifecycleConfig(autoUnloadOnDisappear: false)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let controller = WebViewController(webView: EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        ))
        controller.isWebViewUnloaded = true
        controller.detachWebView()

        XCTAssertTrue(coordinator.prepareForReloadIfNeeded(controller: controller))
        XCTAssertNil(coordinator.mountedWebView(for: controller))
    }

    func testReloadRejectsAnOverlayCapturedForADifferentSnapshotIdentity() {
        let capturedKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 17,
            width: 320
        )
        let requestedKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 29,
            width: 320
        )
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            lifecycleConfig: WebViewLifecycleConfig(
                autoUnloadOnDisappear: true,
                snapshotCacheKey: requestedKey
            )
        )
        let coordinator = model.makeCoordinatorForTesting()
        let controller = WebViewController(webView: EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        ))
        controller.showSnapshotOverlay(UIImage(), cacheKey: capturedKey)
        controller.isWebViewUnloaded = true
        controller.detachWebView()

        XCTAssertTrue(coordinator.prepareForReloadIfNeeded(controller: controller))
        XCTAssertFalse(
            controller.hasSnapshotOverlay,
            "A snapshot from the prior content identity must not cover the replacement document"
        )
    }

    func testReloadPreservesTheFreshOverlayForTheSameSnapshotIdentity() {
        let cacheKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 17,
            width: 320
        )
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            lifecycleConfig: WebViewLifecycleConfig(
                autoUnloadOnDisappear: true,
                snapshotCacheKey: cacheKey
            )
        )
        let coordinator = model.makeCoordinatorForTesting()
        let controller = WebViewController(webView: EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        ))
        controller.showSnapshotOverlay(UIImage(), cacheKey: cacheKey)
        controller.isWebViewUnloaded = true
        controller.detachWebView()

        XCTAssertTrue(coordinator.prepareForReloadIfNeeded(controller: controller))
        XCTAssertTrue(controller.hasSnapshotOverlay)
        XCTAssertTrue(controller.snapshotOverlayMatches(cacheKey: cacheKey))
    }

    func testContentIdentityChangeClearsAnOverlayDuringInFlightReload() {
        let capturedKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 17,
            width: 320
        )
        let replacementKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 29,
            width: 320
        )
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            lifecycleConfig: WebViewLifecycleConfig(
                autoUnloadOnDisappear: true,
                snapshotCacheKey: capturedKey
            )
        )
        let coordinator = model.makeCoordinatorForTesting()
        let controller = WebViewController(webView: EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        ))
        controller.showSnapshotOverlay(UIImage(), cacheKey: capturedKey)
        controller.isWebViewUnloaded = true
        controller.detachWebView()

        XCTAssertTrue(coordinator.prepareForReloadIfNeeded(controller: controller))
        XCTAssertTrue(controller.hasSnapshotOverlay)

        coordinator.discardSnapshotPresentationIfContentIdentityChanged(
            to: replacementKey
        )

        XCTAssertFalse(
            controller.hasSnapshotOverlay,
            "An in-flight reload must not retain a snapshot after its requested content identity changes"
        )
    }

    func testSnapshotCacheMissIsConsumedBeforeALateEntryCanAppear() {
        let cacheKey = WebViewSnapshotCacheKey(
            htmlHash: UUID().hashValue,
            htmlLength: 17,
            width: 320
        )
        let navigator = WebViewNavigator()
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            lifecycleConfig: WebViewLifecycleConfig(
                autoUnloadOnDisappear: true,
                snapshotCacheKey: cacheKey
            )
        )
        let coordinator = model.makeCoordinatorForTesting()
        let controller = WebViewController(webView: EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        ))
        controller.isWebViewUnloaded = true
        controller.detachWebView()

        XCTAssertTrue(coordinator.prepareForReloadIfNeeded(controller: controller))
        XCTAssertFalse(controller.hasSnapshotOverlay)

        WebViewSnapshotCache.storeSnapshot(UIImage(), height: 640, for: cacheKey)
        coordinator.applyCachedSnapshotIfAvailable(controller: controller)

        XCTAssertFalse(
            controller.hasSnapshotOverlay,
            "A cache entry arriving after reload preparation must not cover an already-settling replacement"
        )
    }

    func testCancelledUnloadRestoresItsTemporarySnapshotBoundsBeforeReappearance() {
        let originalBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let temporaryBounds = CGRect(x: 0, y: 0, width: 320, height: 640)
        let webView = EnhancedWKWebView(
            frame: originalBounds,
            configuration: WKWebViewConfiguration()
        )
        webView.bounds = originalBounds
        let controller = WebViewController(webView: webView)

        controller.beginTemporarySnapshotBoundsOverride(
            for: webView,
            originalBounds: originalBounds,
            temporaryBounds: temporaryBounds
        )
        XCTAssertEqual(webView.bounds, temporaryBounds)

        controller.restoreTemporarySnapshotBoundsIfNeeded()

        XCTAssertEqual(
            webView.bounds,
            originalBounds,
            "Cancelling an unload must not leave the still-mounted WebView at snapshot-only geometry"
        )
    }

    func testCancelledUnloadDoesNotRestoreSnapshotBoundsOverANewerLayout() {
        let originalBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let temporaryBounds = CGRect(x: 0, y: 0, width: 320, height: 640)
        let replacementBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let webView = EnhancedWKWebView(
            frame: originalBounds,
            configuration: WKWebViewConfiguration()
        )
        webView.bounds = originalBounds
        let controller = WebViewController(webView: webView)

        controller.beginTemporarySnapshotBoundsOverride(
            for: webView,
            originalBounds: originalBounds,
            temporaryBounds: temporaryBounds
        )
        webView.bounds = replacementBounds

        controller.restoreTemporarySnapshotBoundsIfNeeded()

        XCTAssertEqual(
            webView.bounds,
            replacementBounds,
            "A delayed cancellation must not overwrite layout that replaced the temporary snapshot bounds"
        )
    }

    func testStaleSnapshotCompletionCannotConsumeANewerBoundsOverride() throws {
        let firstOriginalBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let firstTemporaryBounds = CGRect(x: 0, y: 0, width: 320, height: 640)
        let secondOriginalBounds = CGRect(x: 0, y: 0, width: 2, height: 2)
        let secondTemporaryBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let webView = EnhancedWKWebView(
            frame: firstOriginalBounds,
            configuration: WKWebViewConfiguration()
        )
        webView.bounds = firstOriginalBounds
        let controller = WebViewController(webView: webView)

        let firstToken = try XCTUnwrap(controller.beginTemporarySnapshotBoundsOverride(
            for: webView,
            originalBounds: firstOriginalBounds,
            temporaryBounds: firstTemporaryBounds
        ))
        controller.restoreTemporarySnapshotBoundsIfNeeded()
        webView.bounds = secondOriginalBounds
        let secondToken = try XCTUnwrap(controller.beginTemporarySnapshotBoundsOverride(
            for: webView,
            originalBounds: secondOriginalBounds,
            temporaryBounds: secondTemporaryBounds
        ))

        controller.restoreTemporarySnapshotBoundsIfNeeded(
            expectedToken: firstToken,
            expectedWebView: webView,
            ownerMayRestore: false
        )
        XCTAssertEqual(
            webView.bounds,
            secondTemporaryBounds,
            "A late completion from the cancelled snapshot must not consume its successor's bounds ownership"
        )

        controller.restoreTemporarySnapshotBoundsIfNeeded(
            expectedToken: secondToken,
            expectedWebView: webView
        )
        XCTAssertEqual(webView.bounds, secondOriginalBounds)
    }

    func testReplacingAnUnloadedControllerDoesNotDetachAReusedWebView() {
        let pooledWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )
        let staleController = WebViewController(webView: pooledWebView)
        XCTAssertTrue(staleController.hasAttachedNativeLookupGestureRecognizer)
        staleController.isWebViewUnloaded = true
        staleController.detachWebView()
        XCTAssertFalse(staleController.hasAttachedNativeLookupGestureRecognizer)

        let activeOwnerView = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        activeOwnerView.addSubview(pooledWebView)
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )

        staleController.replaceWebView(replacementWebView)

        XCTAssertTrue(pooledWebView.superview === activeOwnerView)
        XCTAssertTrue(staleController.webView === replacementWebView)
        XCTAssertFalse(staleController.isWebViewUnloaded)
    }

    func testDismantlingAnAlreadyUnloadedControllerDoesNotMutateAReusedWebView() {
        let navigator = WebViewNavigator()
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            webViewPool: pool,
            lifecycleConfig: WebViewLifecycleConfig(autoUnloadOnDisappear: true)
        )
        let coordinator = model.makeCoordinatorForTesting()
        let webView = pool.dequeue {
            EnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 640),
                configuration: WKWebViewConfiguration()
            )
        }
        coordinator.registerReturnOwner(for: webView, pool: pool)
        let staleController = WebViewController(webView: webView)
        staleController.isWebViewUnloaded = true
        staleController.detachWebView()
        XCTAssertTrue(coordinator.returnWebView(webView, to: pool, resetURL: nil))

        let reusedWebView = pool.dequeue {
            XCTFail("The retained WebView should be reused")
            return EnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 320, height: 640),
                configuration: WKWebViewConfiguration()
            )
        }
        XCTAssertTrue(reusedWebView === webView)
        let delegate = WebViewNavigationDelegateSentinel()
        reusedWebView.navigationDelegate = delegate

        WebView.dismantleUIViewController(staleController, coordinator: coordinator)

        XCTAssertTrue(reusedWebView.navigationDelegate === delegate)
        XCTAssertEqual(pool.leasedCount, 1)
        XCTAssertEqual(pool.retainedCount, 0)
    }
#endif

#if os(iOS)
    func testHierarchyOnlyUnloadWaitsForConfirmedDetachmentAndReattachCancels() {
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 640),
            configuration: WKWebViewConfiguration()
        )
        let controller = WebViewController(webView: webView)
        var lifecycleEvents = [String]()
        controller.onWillAttachToParent = {
            lifecycleEvents.append("willAttach")
        }
        controller.onDidDetachFromParent = {
            lifecycleEvents.append("didDetach")
        }

        controller.willMove(toParent: nil)
        XCTAssertEqual(
            lifecycleEvents,
            [],
            "A provisional removal signal must not begin destructive unload work"
        )

        controller.didMove(toParent: nil)
        XCTAssertEqual(lifecycleEvents, ["didDetach"])

        controller.willMove(toParent: UIViewController())
        XCTAssertEqual(
            lifecycleEvents,
            ["didDetach", "willAttach"],
            "A reparenting attach must synchronously cancel any queued detach transaction"
        )
    }
#endif

    func testWebViewUnloadTransactionRequiresTheExactControllerWebViewAndPool() {
        let controller = NSObject()
        let webView = NSObject()
        let pool = NSObject()
        let replacementController = NSObject()
        let replacementWebView = NSObject()
        let replacementPool = NSObject()
        var gate = WebViewUnloadTransactionGate()

        let generation = try! XCTUnwrap(gate.begin(
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))

        XCTAssertTrue(gate.accepts(
            generation,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertFalse(gate.accepts(
            generation,
            controllerID: ObjectIdentifier(replacementController),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertFalse(gate.accepts(
            generation,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(replacementWebView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertFalse(gate.accepts(
            generation,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(replacementPool)
        ))
    }

    func testWebViewUnloadCancellationInvalidatesAnInFlightSnapshot() {
        let controller = NSObject()
        let webView = NSObject()
        let pool = NSObject()
        var gate = WebViewUnloadTransactionGate()
        let generation = try! XCTUnwrap(gate.begin(
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))

        gate.cancel()

        XCTAssertFalse(gate.accepts(
            generation,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertFalse(gate.finish(
            generation,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(webView),
            poolID: ObjectIdentifier(pool)
        ))
    }

    func testLateWebViewUnloadCompletionCannotClearANewerTransaction() {
        let controller = NSObject()
        let oldWebView = NSObject()
        let newWebView = NSObject()
        let pool = NSObject()
        var gate = WebViewUnloadTransactionGate()
        let oldGeneration = try! XCTUnwrap(gate.begin(
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(oldWebView),
            poolID: ObjectIdentifier(pool)
        ))
        gate.cancel()
        let newGeneration = try! XCTUnwrap(gate.begin(
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(newWebView),
            poolID: ObjectIdentifier(pool)
        ))

        XCTAssertFalse(gate.finish(
            oldGeneration,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(oldWebView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertTrue(gate.accepts(
            newGeneration,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(newWebView),
            poolID: ObjectIdentifier(pool)
        ))
        XCTAssertTrue(gate.finish(
            newGeneration,
            controllerID: ObjectIdentifier(controller),
            webViewID: ObjectIdentifier(newWebView),
            poolID: ObjectIdentifier(pool)
        ))
    }

    func testUpdatingAHandlerPreservesItsDocumentCancellationProtocol() {
        let handlers = WebViewMessageHandlers()
            .updatingCancellationHandler("processJapanese") { @MainActor _ in }
            .updating("debugOnlyHandler") { _ in }

        XCTAssertNotNil(handlers.handlers["debugOnlyHandler"])
        XCTAssertNotNil(handlers.cancellationHandlers["processJapanese"])
    }

    func testDocumentCallbackInvalidationCancelsWorkAndSettlesItsProtocolOnce() async {
        let gate = ComposedHandlerCancellationGate()
        let recorder = JavaScriptEvaluationRecorder()
        let counter = DocumentCallbackCancellationCounter()
        let task = Task {
            await gate.enterAndWaitForRelease()
            if Task.isCancelled {
                await recorder.record("cancelled")
            }
        }

        await gate.waitUntilEntered()
        var pendingTasks = [
            UUID(): WebViewPendingDocumentCallbackTask(
                task: task,
                cancellationHandler: { @MainActor in
                    counter.increment()
                }
            )
        ]

        cancelPendingWebViewDocumentCallbackTasks(&pendingTasks)
        cancelPendingWebViewDocumentCallbackTasks(&pendingTasks)
        await gate.release()
        await task.value

        let recorded = await recorder.recordedScripts()
        XCTAssertTrue(pendingTasks.isEmpty)
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(recorded, ["cancelled"])
    }

    func testComposedMessageHandlersStopAfterDocumentOwnerCancellation() async {
        let gate = ComposedHandlerCancellationGate()
        let recorder = JavaScriptEvaluationRecorder()
        let task = Task {
            await WebViewMessageHandlers.runComposedHandlers(
                first: { _ in
                    await gate.enterAndWaitForRelease()
                },
                second: { value in
                    await recorder.record(value)
                },
                message: "second-handler"
            )
        }

        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        await task.value

        let recorded = await recorder.recordedScripts()
        XCTAssertTrue(recorded.isEmpty)
    }

#if os(macOS)
    func testTopLeadingWebViewOriginIncludesWindowChrome() {
        XCTAssertEqual(
            topLeadingWebViewOriginInWindow(
                frameInWindow: CGRect(x: 408, y: 0, width: 842, height: 798),
                contentViewHeight: 798,
                windowChromeTopInset: 52
            ),
            CGPoint(x: 408, y: 52)
        )
    }
#endif

#if os(iOS)
    @MainActor
    func testWebViewCoordinateOriginUsesVisibleBoundsOrigin() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1_024, height: 768))
        let webView = WKWebView(frame: CGRect(x: 450, y: 86, width: 550, height: 640))
        window.addSubview(webView)
        // UIKit conversion is expressed in the view's bounds coordinate
        // space. This mimics the shifted bounds used by the iPad reader host.
        webView.bounds.origin = CGPoint(x: 450, y: 86)

        XCTAssertEqual(
            webViewCoordinateOriginInWindow(webView),
            CGPoint(x: 450, y: 86)
        )
    }
#endif

    func testLegacyCanonicalFrameResolutionFailsClosedForDistinctDuplicateFrames() {
        let firstFrame = NSObject()
        let secondFrame = NSObject()
        let registrations = [
            "first": firstFrame,
            "second": secondFrame,
        ]
        let canonicalKeys = [
            "first": "ebook://book/chapter.xhtml",
            "second": "ebook://book/chapter.xhtml",
        ]

        XCTAssertNil(WebViewScriptCaller.uniqueRegisteredValue(
            in: registrations,
            canonicalKeysByRegistration: canonicalKeys,
            matching: "ebook://book/chapter.xhtml"
        ))
        XCTAssertTrue(WebViewScriptCaller.uniqueRegisteredValue(
            in: ["first": firstFrame],
            canonicalKeysByRegistration: ["first": "ebook://book/chapter.xhtml"],
            matching: "ebook://book/chapter.xhtml"
        ) === firstFrame)
    }

    func testLegacyCanonicalFrameResolutionTreatsMultipleDocumentUUIDsAsAmbiguousEvenWhenSnapshotsAlias() {
        let frame = NSObject()
        let unrelatedFrame = NSObject()
        let registrations = [
            "old-alias": frame,
            "current-alias": frame,
            "other": unrelatedFrame,
        ]
        let canonicalKeys = [
            "old-alias": "ebook://book/chapter.xhtml",
            "current-alias": "ebook://book/chapter.xhtml",
            "other": "ebook://book/other.xhtml",
        ]

        XCTAssertNil(WebViewScriptCaller.uniqueRegisteredValue(
            in: registrations,
            canonicalKeysByRegistration: canonicalKeys,
            matching: "ebook://book/chapter.xhtml"
        ))
        XCTAssertNil(WebViewScriptCaller.uniqueRegisteredValue(
            in: registrations,
            canonicalKeysByRegistration: canonicalKeys,
            matching: "ebook://book/missing.xhtml"
        ))
    }

    func testOnlyReaderShellEvaluationsMayFanOutIntoChildFrames() {
        XCTAssertFalse(WebViewScriptCaller.shouldDuplicateEvaluationIntoChildFrames(
            hasExplicitPrimaryFrame: true
        ))
        XCTAssertTrue(WebViewScriptCaller.shouldDuplicateEvaluationIntoChildFrames(
            hasExplicitPrimaryFrame: false
        ))
    }

    func testLegacyFrameLookupRequiresOneExactCanonicalRegistration() {
        let firstFrame = NSObject()
        let replacementFrame = NSObject()

        XCTAssertTrue(WebViewScriptCaller.uniqueRegisteredValue(
            in: ["first": firstFrame],
            canonicalKeysByRegistration: ["first": "chapter"],
            matching: "chapter"
        ) === firstFrame)
        XCTAssertNil(WebViewScriptCaller.uniqueRegisteredValue(
            in: ["first": firstFrame, "replacement": replacementFrame],
            canonicalKeysByRegistration: [
                "first": "chapter",
                "replacement": "chapter"
            ],
            matching: "chapter"
        ))
        XCTAssertNil(WebViewScriptCaller.uniqueRegisteredValue(
            in: ["first": firstFrame],
            canonicalKeysByRegistration: ["first": "chapter"],
            matching: "missing"
        ))
    }

    func testObservedURLPublicationRequiresCurrentUnpublishedURL() throws {
        let publishedURL = try XCTUnwrap(URL(string: "https://example.com/old"))
        let currentURL = try XCTUnwrap(URL(string: "https://example.com/current"))
        let staleURL = try XCTUnwrap(URL(string: "https://example.com/stale"))

        XCTAssertTrue(WebViewCoordinator.shouldPublishObservedURL(
            currentURL,
            currentWebViewURL: currentURL,
            publishedURL: publishedURL
        ))
        XCTAssertFalse(WebViewCoordinator.shouldPublishObservedURL(
            staleURL,
            currentWebViewURL: currentURL,
            publishedURL: publishedURL
        ))
        XCTAssertFalse(WebViewCoordinator.shouldPublishObservedURL(
            currentURL,
            currentWebViewURL: currentURL,
            publishedURL: currentURL
        ))
        XCTAssertTrue(WebViewCoordinator.shouldPublishObservedURL(
            currentURL,
            currentWebViewURL: currentURL,
            publishedURL: currentURL,
            hasHistoryStateChange: true
        ))
        XCTAssertFalse(WebViewCoordinator.shouldPublishObservedURL(
            nil,
            currentWebViewURL: currentURL,
            publishedURL: publishedURL
        ))
        XCTAssertFalse(WebViewCoordinator.shouldPublishObservedURL(
            currentURL,
            currentWebViewURL: currentURL,
            publishedURL: publishedURL,
            isProvisionallyNavigating: true
        ))
    }

    func testMountedDocumentContextRejectsReplacementAndNewNavigationGeneration() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(oldWebView, paginationReason: "test.context.old")
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: oldWebView))
        coordinator.webView(oldWebView, didCommit: nil)
        let oldContext = coordinator.captureDocumentCallbackContext(for: oldWebView)
        XCTAssertNotNil(oldContext)
        if let oldContext {
            XCTAssertTrue(coordinator.ownsDocumentCallbackContext(oldContext))
        }

        coordinator.scheduleWebViewBinding(
            replacementWebView,
            paginationReason: "test.context.replacement"
        )
        if let oldContext {
            XCTAssertFalse(coordinator.ownsDocumentCallbackContext(oldContext))
        }
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: oldWebView))

        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: replacementWebView))
        coordinator.webView(replacementWebView, didCommit: nil)
        let replacementContext = coordinator.captureDocumentCallbackContext(
            for: replacementWebView
        )
        XCTAssertNotNil(replacementContext)
        if let replacementContext {
            XCTAssertTrue(coordinator.ownsDocumentCallbackContext(replacementContext))
        }

        coordinator.webView(
            replacementWebView,
            didStartProvisionalNavigation: nil
        )
        if let replacementContext {
            XCTAssertFalse(coordinator.ownsDocumentCallbackContext(replacementContext))
        }
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: replacementWebView))

        coordinator.webView(replacementWebView, didCommit: nil)
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: replacementWebView))
    }

    func testProvisionalFailureReactivatesTheSurvivingCommittedDocumentContext() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.provisional")
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
        coordinator.webView(mountedWebView, didCommit: nil)
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))

        coordinator.webView(mountedWebView, didStartProvisionalNavigation: nil)
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))

        coordinator.webView(
            mountedWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        )
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
    }

    func testSupersededProvisionalFailurePreservesTheCommittedDocument() throws {
        let navigator = WebViewNavigator()
        let caller = WebViewScriptCaller()
        var dispositions: [WebViewNavigationFailureDisposition] = []
        let model = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller,
            onNavigationFailedWithDisposition: { _, disposition in dispositions.append(disposition) }
        )
        let coordinator = model.makeCoordinatorForTesting()
        let mounted = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.scheduleWebViewBinding(mounted, paginationReason: "test.superseded-provisional")
        coordinator.webView(mounted, didCommit: nil)
        let frameGeneration = caller.frameContextGenerationForTesting
        let receipts = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let first = try XCTUnwrap(receipts.loadHTMLString("<p>first</p>", baseURL: nil))
        let replacement = try XCTUnwrap(receipts.loadHTMLString("<p>replacement</p>", baseURL: nil))
        mounted.beginUnkeyedNavigation(navigation: first)
        coordinator.webView(mounted, didStartProvisionalNavigation: first)
        mounted.beginUnkeyedNavigation(navigation: replacement)
        coordinator.webView(mounted, didFailProvisionalNavigation: first,
                            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        XCTAssertTrue(dispositions.isEmpty)
        coordinator.webView(mounted, didStartProvisionalNavigation: replacement)
        coordinator.webView(mounted, didFailProvisionalNavigation: replacement,
                            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
        XCTAssertEqual(dispositions, [.preservedCommittedDocument])
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: mounted))
        XCTAssertEqual(caller.frameContextGenerationForTesting, frameGeneration)
    }

    func testInitialProvisionalFailureDoesNotInventACommittedDocumentContext() {
        let navigator = WebViewNavigator()
        var disposition: WebViewNavigationFailureDisposition?
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            onNavigationFailedWithDisposition: { _, receivedDisposition in
                disposition = receivedDisposition
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(
            mountedWebView,
            paginationReason: "test.initial-provisional-failure"
        )
        coordinator.webView(mountedWebView, didStartProvisionalNavigation: nil)
        coordinator.webView(
            mountedWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        )

        XCTAssertEqual(disposition, .terminal)
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
    }

    func testCommittedDocumentProvisionalFailureReportsPreservedDisposition() {
        let navigator = WebViewNavigator()
        var disposition: WebViewNavigationFailureDisposition?
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            onNavigationFailedWithDisposition: { _, receivedDisposition in
                disposition = receivedDisposition
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.preserved")
        coordinator.webView(mountedWebView, didCommit: nil)
        coordinator.webView(mountedWebView, didStartProvisionalNavigation: nil)
        coordinator.webView(
            mountedWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        )

        XCTAssertEqual(disposition, .preservedCommittedDocument)
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
    }

    func testProvisionalFailurePreservesSurvivingDocumentFrameRegistry() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.preserved-frames")
        coordinator.webView(mountedWebView, didCommit: nil)
        let committedFrameGeneration = caller.frameContextGenerationForTesting

        coordinator.webView(mountedWebView, didStartProvisionalNavigation: nil)
        coordinator.webView(
            mountedWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        )

        XCTAssertEqual(caller.frameContextGenerationForTesting, committedFrameGeneration)
        XCTAssertNotNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
    }

    func testInitialProvisionalFailureInvalidatesAnyStaleFrameRegistry() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.terminal-frames")
        let initialFrameGeneration = caller.frameContextGenerationForTesting
        coordinator.webView(mountedWebView, didStartProvisionalNavigation: nil)
        coordinator.webView(
            mountedWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        )

        XCTAssertEqual(caller.frameContextGenerationForTesting, initialFrameGeneration &+ 1)
        XCTAssertNil(coordinator.captureDocumentCallbackContext(for: mountedWebView))
    }

    func testStalePaginationPublicationCannotOverwriteReplacementHost() {
        var state = WebViewState.empty
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            )
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        let oldState = coordinator.paginationController.attach(webView: oldWebView)
        let oldGeneration = coordinator.schedulePaginationStateUpdate(oldState)
        let replacementState = coordinator.paginationController.attach(webView: replacementWebView)
        let replacementGeneration = coordinator.schedulePaginationStateUpdate(replacementState)

        XCTAssertFalse(coordinator.completeScheduledPaginationStateUpdate(
            oldState,
            generation: oldGeneration
        ))
        XCTAssertTrue(coordinator.completeScheduledPaginationStateUpdate(
            replacementState,
            generation: replacementGeneration
        ))
        XCTAssertEqual(
            state.paginationState?.mountedHostIdentifier,
            WebViewPaginationController.hostIdentifier(for: replacementWebView)
        )
    }

    func testStaleScheduledBindingCannotReattachDetachedWebView() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )

        let oldGeneration = coordinator.scheduleWebViewBinding(
            oldWebView,
            paginationReason: "test.binding.old"
        )
        let replacementGeneration = coordinator.scheduleWebViewBinding(
            replacementWebView,
            paginationReason: "test.binding.replacement"
        )

        XCTAssertFalse(coordinator.completeScheduledWebViewBinding(
            oldWebView,
            generation: oldGeneration,
            paginationReason: "test.binding.stale-completion"
        ))
        XCTAssertTrue(coordinator.completeScheduledWebViewBinding(
            replacementWebView,
            generation: replacementGeneration,
            paginationReason: "test.binding.current-completion"
        ))
        XCTAssertTrue(navigator.webView === replacementWebView)
    }

    func testNavigationCommitInvalidatesFrameContextSynchronouslyAndNotifiesOwner() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var invalidationReason: WebViewDocumentContextInvalidationReason?
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller,
            onDocumentContextInvalidated: { _, reason in
                invalidationReason = reason
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.commit")
        let generationBeforeCommit = caller.frameContextGenerationForTesting

        coordinator.webView(mountedWebView, didCommit: nil)

        XCTAssertEqual(
            caller.frameContextGenerationForTesting,
            generationBeforeCommit &+ 1
        )
        XCTAssertEqual(invalidationReason, .navigationCommitted)
    }

    func testWebContentProcessTerminationInvalidatesFrameContextAndNotifiesOwner() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var terminatedState: WebViewState?
        var invalidationReason: WebViewDocumentContextInvalidationReason?
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller,
            onDocumentContextInvalidated: { state, reason in
                terminatedState = state
                invalidationReason = reason
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.termination")
        let generationBeforeTermination = caller.frameContextGenerationForTesting

        coordinator.webViewWebContentProcessDidTerminate(mountedWebView)

        XCTAssertEqual(
            caller.frameContextGenerationForTesting,
            generationBeforeTermination &+ 1
        )
        XCTAssertNotNil(terminatedState)
        XCTAssertFalse(terminatedState?.isLoading ?? true)
        XCTAssertEqual(invalidationReason, .webContentProcessTerminated)
    }

    func testDetachedWebViewInvalidatesTheOwnedContextAndDisconnectsDelegates() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var invalidationReasons = [WebViewDocumentContextInvalidationReason]()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller,
            onDocumentContextInvalidated: { _, reason in
                invalidationReasons.append(reason)
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        mountedWebView.navigationDelegate = coordinator
        mountedWebView.uiDelegate = coordinator
#if os(iOS)
        mountedWebView.scrollView.delegate = coordinator
#endif
        mountedWebView.onDidMoveToWindow = { _ in }
        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.detach")

        coordinator.tearDownBindingsForDetachedWebView(mountedWebView)

        XCTAssertEqual(invalidationReasons, [.webViewDetached])
        XCTAssertNil(mountedWebView.navigationDelegate)
        XCTAssertNil(mountedWebView.uiDelegate)
#if os(iOS)
        XCTAssertNil(mountedWebView.scrollView.delegate)
#endif
        XCTAssertNil(mountedWebView.onDidMoveToWindow)
    }

    func testDetachedWebViewCannotClearOrTerminateTheReplacementDocumentContext() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var invalidationReasons = [WebViewDocumentContextInvalidationReason]()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller,
            onDocumentContextInvalidated: { _, reason in
                invalidationReasons.append(reason)
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let asyncCaller: WebViewScriptCaller.AsyncCaller = { _, _, _, _ in
            WebViewScriptCaller.JavaScriptEvaluationResult(nil)
        }

        coordinator.scheduleWebViewBinding(oldWebView, paginationReason: "test.old")
        coordinator.setWebView(oldWebView)
        coordinator.installScriptCallerBinding(
            for: oldWebView,
            asyncCaller: asyncCaller,
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { CGPoint(x: 1, y: 2) }
        )

        coordinator.scheduleWebViewBinding(replacementWebView, paginationReason: "test.replacement")
        coordinator.setWebView(replacementWebView)
        coordinator.installScriptCallerBinding(
            for: replacementWebView,
            asyncCaller: asyncCaller,
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { CGPoint(x: 3, y: 4) }
        )
        XCTAssertEqual(invalidationReasons, [.webViewDetached])

        coordinator.tearDownBindingsForDetachedWebView(oldWebView)
        coordinator.webViewWebContentProcessDidTerminate(oldWebView)
        XCTAssertEqual(invalidationReasons, [.webViewDetached])
        XCTAssertTrue(navigator.webView === replacementWebView)
        XCTAssertTrue(caller.canEvaluateJavaScript)
        XCTAssertEqual(caller.coordinateOriginInWindow, CGPoint(x: 3, y: 4))

        coordinator.webViewWebContentProcessDidTerminate(replacementWebView)
        XCTAssertEqual(
            invalidationReasons,
            [.webViewDetached, .webContentProcessTerminated]
        )
    }

    func testProvisionalNavigationFailureReachesOwnerFailureCallback() {
        let navigator = WebViewNavigator()
        var failedState: WebViewState?
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            onNavigationFailed: { state in
                failedState = state
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.scheduleWebViewBinding(mountedWebView, paginationReason: "test.provisional-failure")
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)

        coordinator.webView(mountedWebView, didFailProvisionalNavigation: nil, withError: error)

        XCTAssertEqual((failedState?.error as NSError?)?.code, error.code)
        XCTAssertFalse(failedState?.isLoading ?? true)
    }

    func testInFlightDuplicatedEvaluationRejectsReplacementDocumentContext() async {
        let caller = WebViewScriptCaller()
        let gate = JavaScriptEvaluationGate()
        let started = expectation(description: "primary evaluation started")
        caller.asyncCaller = { _, _, _, _ in
            started.fulfill()
            await gate.wait()
            return WebViewScriptCaller.JavaScriptEvaluationResult("stale")
        }

        let evaluation = Task { @MainActor in
            do {
                _ = try await caller.evaluateJavaScript(
                    "mutate-reader-state",
                    duplicateInMultiTargetFrames: true
                )
                XCTFail("Expected the replacement frame context to invalidate the evaluation")
            } catch let error as ScriptCallerError {
                XCTAssertEqual(error, .frameContextChanged)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let generationBeforeReplacement = caller.frameContextGenerationForTesting
        caller.removeAllMultiTargetFrames()
        XCTAssertEqual(
            caller.frameContextGenerationForTesting,
            generationBeforeReplacement &+ 1
        )
        await gate.open()

        await evaluation.value
    }

    func testInFlightMultiTargetEvaluationRejectsReplacementDocumentContext() async {
        let caller = WebViewScriptCaller()
        let gate = JavaScriptEvaluationGate()
        let started = expectation(description: "main-frame fan-out evaluation started")
        let documentGeneration = DocumentGenerationBox()
        caller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { _, _, _, _ in
                started.fulfill()
                await gate.wait()
                return WebViewScriptCaller.JavaScriptEvaluationResult("stale")
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil },
            documentGenerationProvider: { documentGeneration.value }
        )

        let evaluation = Task { @MainActor in
            do {
                _ = try await caller.evaluateJavaScriptInMultiTargetFrames(
                    "mutate-all-reader-frames"
                )
                XCTFail("Expected the replacement document to invalidate fan-out")
            } catch is CancellationError {
                // Exact document-generation replacement is the composed fence.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        documentGeneration.value &+= 1
        await gate.open()

        await evaluation.value
    }

    func testFrameCanonicalizationDecodesReaderLoaderExactlyOnce() throws {
        let contentURL = try XCTUnwrap(URL(
            string: "https://example.com/chapter%2Fpart.xhtml?q=value%252Fencoded#section"
        ))
        let encodedContentURL = try XCTUnwrap(contentURL.absoluteString.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics
        ))
        let loaderURL = try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=\(encodedContentURL)"
        ))

        XCTAssertEqual(
            WebViewScriptCaller.canonicalizedFrameURL(loaderURL).absoluteString,
            contentURL.absoluteString
        )
        XCTAssertNotEqual(
            WebViewScriptCaller.canonicalizedFrameURL(loaderURL).absoluteString,
            "https://example.com/chapter/part.xhtml?q=value%2Fencoded#section"
        )
    }

    func testReaderLoaderCanonicalizationPreservesEscapedReservedCharacters() throws {
        let contentURL = try XCTUnwrap(URL(
            string: "ebook://book/chapter%2Fpart.xhtml?literal=%2523#selection"
        ))
        let encodedContentURL = try XCTUnwrap(
            contentURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        )
        let loaderURL = try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=\(encodedContentURL)"
        ))

        XCTAssertEqual(
            canonicalContentURLForReaderLoader(loaderURL)?.absoluteString,
            contentURL.absoluteString
        )
    }

    func testReaderLoaderCanonicalizationSupportsLegacyDoubleEncoding() throws {
        let contentURL = try XCTUnwrap(URL(
            string: "ebook://book/chapter%2Fpart.xhtml?literal=%2523#selection"
        ))
        let encodedContentURL = try XCTUnwrap(
            contentURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        )
        let doubleEncodedContentURL = try XCTUnwrap(
            encodedContentURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        )
        let loaderURL = try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=\(doubleEncodedContentURL)"
        ))

        XCTAssertEqual(
            canonicalContentURLForReaderLoader(loaderURL)?.absoluteString,
            contentURL.absoluteString
        )
    }

    func testExactRuntimeFrameResolutionAlsoRequiresCanonicalDocumentURL() async throws {
        let configuration = WKWebViewConfiguration()
        let messageHandler = FrameProbeMessageHandler()
        configuration.userContentController.add(messageHandler, name: "frameProbe")
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        let frameExpectation = expectation(description: "child frame registration")
        var childFrame: WKFrameInfo?
        messageHandler.onMessage = { message in
            guard !message.frameInfo.isMainFrame else { return }
            childFrame = message.frameInfo
            frameExpectation.fulfill()
        }
        let childDocument = """
        <script>
        window.webkit.messageHandlers.frameProbe.postMessage('ready')
        </script>
        """
        let srcdoc = childDocument
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        webView.loadHTMLString(
            "<iframe srcdoc=\"\(srcdoc)\"></iframe>",
            // Use a browser-supported document origin for the runtime fixture;
            // the canonical EPUB identity is supplied explicitly to the frame
            // registry below, so this does not depend on an installed custom
            // URL-scheme handler in the XCTest host.
            baseURL: URL(string: "https://example.com/container.xhtml")
        )

        await fulfillment(of: [frameExpectation], timeout: 3)
        let frame = try XCTUnwrap(childFrame)
        let caller = WebViewScriptCaller()
        let requestURL = try XCTUnwrap(frame.request.url)
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "default-runtime-frame"
        ))
        XCTAssertEqual(
            caller.exactFrame(
                forUUID: "default-runtime-frame",
                documentURL: requestURL
            ),
            frame
        )
        if frame.request.mainDocumentURL != requestURL {
            XCTAssertNil(caller.exactFrame(
                forUUID: "default-runtime-frame",
                documentURL: frame.request.mainDocumentURL
            ))
        }

        let documentURL = URL(string: "ebook://book/chapter.xhtml")!
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertEqual(
            caller.exactFrame(
                forUUID: "runtime-frame",
                documentURL: URL(string: "ebook://book/chapter.xhtml#selection")
            ),
            frame
        )
        XCTAssertNil(caller.exactFrame(
            forUUID: "runtime-frame",
            documentURL: URL(string: "ebook://book/other.xhtml")
        ))

        let escapedDocumentURL = try XCTUnwrap(URL(
            string: "ebook://book/chapter%2Fpart.xhtml?literal=%2523#selection"
        ))
        let encodedEscapedDocumentURL = try XCTUnwrap(
            escapedDocumentURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        )
        let escapedLoaderURL = try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=\(encodedEscapedDocumentURL)"
        ))
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "escaped-runtime-frame",
            canonicalURL: escapedLoaderURL
        ))
        XCTAssertEqual(caller.exactFrame(
            forUUID: "escaped-runtime-frame",
            documentURL: escapedDocumentURL
        ), frame)
        XCTAssertNil(caller.exactFrame(
            forUUID: "escaped-runtime-frame",
            documentURL: URL(string: "ebook://book/chapter/part.xhtml?literal=%2523")
        ))

        let replacementURL = URL(string: "ebook://book/replacement.xhtml")!
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "runtime-frame",
            canonicalURL: replacementURL
        ))
        XCTAssertNil(caller.exactFrame(
            forUUID: "runtime-frame",
            documentURL: documentURL
        ))
        XCTAssertEqual(caller.exactFrame(
            forUUID: "runtime-frame",
            documentURL: replacementURL
        ), frame)

        caller.removeAllMultiTargetFrames()
        XCTAssertNil(caller.exactFrame(
            forUUID: "runtime-frame",
            documentURL: replacementURL
        ))
    }


    func testReregisteringExactFrameUnderNewRuntimeUUIDRemovesOldAlias() async throws {
        let configuration = WKWebViewConfiguration()
        let messageHandler = FrameProbeMessageHandler()
        configuration.userContentController.add(messageHandler, name: "frameProbe")
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        let frameExpectation = expectation(description: "child frame registration")
        var childFrame: WKFrameInfo?
        messageHandler.onMessage = { message in
            guard !message.frameInfo.isMainFrame else { return }
            childFrame = message.frameInfo
            frameExpectation.fulfill()
        }
        let childDocument = """
        <script>window.webkit.messageHandlers.frameProbe.postMessage('ready')</script>
        """
        let srcdoc = childDocument
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        webView.loadHTMLString(
            "<iframe srcdoc=\"\(srcdoc)\"></iframe>",
            baseURL: URL(string: "https://example.com/container.xhtml")
        )

        await fulfillment(of: [frameExpectation], timeout: 3)
        let frame = try XCTUnwrap(childFrame)
        let caller = WebViewScriptCaller()
        let documentURL = URL(string: "ebook://book/chapter.xhtml")!

        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "old-runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "new-runtime-frame",
            canonicalURL: documentURL
        ))

        XCTAssertTrue(caller.exactFrame(
            forUUID: "old-runtime-frame",
            documentURL: documentURL
        ) === frame)
        XCTAssertTrue(caller.exactFrame(
            forUUID: "new-runtime-frame",
            documentURL: documentURL
        ) === frame)
    }

    func testReplacingSameURLRegistrationOwnsExactFrameInstance() async throws {
        let configuration = WKWebViewConfiguration()
        let messageHandler = FrameProbeMessageHandler()
        configuration.userContentController.add(messageHandler, name: "frameProbe")
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        let frameExpectation = expectation(description: "two child frame registrations")
        frameExpectation.expectedFulfillmentCount = 2
        var childFrames = [WKFrameInfo]()
        messageHandler.onMessage = { message in
            guard !message.frameInfo.isMainFrame else { return }
            childFrames.append(message.frameInfo)
            frameExpectation.fulfill()
        }
        let childDocument = """
        <script>window.webkit.messageHandlers.frameProbe.postMessage('ready')</script>
        """
        let srcdoc = childDocument
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        webView.loadHTMLString(
            "<iframe srcdoc=\"\(srcdoc)\"></iframe><iframe srcdoc=\"\(srcdoc)\"></iframe>",
            baseURL: URL(string: "https://example.com/container.xhtml")
        )

        await fulfillment(of: [frameExpectation], timeout: 3)
        XCTAssertEqual(childFrames.count, 2)
        let firstFrame = childFrames[0]
        let replacementFrame = childFrames[1]
        XCTAssertFalse(firstFrame === replacementFrame)

        let caller = WebViewScriptCaller()
        let documentURL = URL(string: "ebook://book/shared.xhtml")!
        XCTAssertTrue(caller.addMultiTargetFrame(
            firstFrame,
            uuid: "runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertTrue(caller.addMultiTargetFrame(
            replacementFrame,
            uuid: "replacement-runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertEqual(
            caller.exactFrameIdentifier(for: firstFrame, documentURL: documentURL),
            "runtime-frame"
        )
        XCTAssertEqual(
            caller.exactFrameIdentifier(for: replacementFrame, documentURL: documentURL),
            "replacement-runtime-frame"
        )
        XCTAssertTrue(caller.exactRegisteredFrame(
            expectedFrame: firstFrame,
            frameIdentifier: nil,
            documentURL: documentURL
        ) === firstFrame)
        XCTAssertTrue(caller.exactRegisteredFrame(
            expectedFrame: replacementFrame,
            frameIdentifier: nil,
            documentURL: documentURL
        ) === replacementFrame)
        XCTAssertNil(caller.exactRegisteredFrame(
            expectedFrame: firstFrame,
            frameIdentifier: "replacement-runtime-frame",
            documentURL: documentURL
        ))

        XCTAssertTrue(caller.addMultiTargetFrame(
            replacementFrame,
            uuid: "runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertFalse(caller.addMultiTargetFrame(
            replacementFrame,
            uuid: "runtime-frame",
            canonicalURL: documentURL
        ))
        XCTAssertTrue(caller.exactFrame(
            forUUID: "replacement-runtime-frame",
            documentURL: documentURL
        ) === replacementFrame)
        XCTAssertNil(caller.exactFrameIdentifier(
            for: firstFrame,
            documentURL: documentURL
        ))
        XCTAssertNil(caller.exactRegisteredFrame(
            expectedFrame: firstFrame,
            frameIdentifier: "runtime-frame",
            documentURL: documentURL
        ))
        XCTAssertTrue(caller.exactRegisteredFrame(
            expectedFrame: replacementFrame,
            frameIdentifier: "runtime-frame",
            documentURL: documentURL
        ) === replacementFrame)
    }

    func testRemovingAllRegisteredFramesAlsoClearsMainFrameFallback() async throws {
        let configuration = WKWebViewConfiguration()
        let messageHandler = FrameProbeMessageHandler()
        configuration.userContentController.add(messageHandler, name: "frameProbe")
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: configuration
        )
        let frameExpectation = expectation(description: "main frame registration")
        var mainFrame: WKFrameInfo?
        messageHandler.onMessage = { message in
            guard message.frameInfo.isMainFrame else { return }
            mainFrame = message.frameInfo
            frameExpectation.fulfill()
        }
        webView.loadHTMLString(
            "<script>window.webkit.messageHandlers.frameProbe.postMessage('ready')</script>",
            baseURL: URL(string: "https://example.com/container.xhtml")
        )

        // A full test run creates many WebContent processes before reaching
        // this fixture. Keep requiring a real main-frame message, but allow
        // process startup to settle under that accumulated simulator load.
        await fulfillment(of: [frameExpectation], timeout: 10)
        let frame = try XCTUnwrap(mainFrame)
        let caller = WebViewScriptCaller()
        XCTAssertTrue(caller.addMultiTargetFrame(
            frame,
            uuid: "main-runtime-frame"
        ))
        XCTAssertEqual(caller.mainFrameInfo, frame)
        XCTAssertEqual(
            caller.frame(for: URL(string: "ebook://book/unregistered.xhtml")),
            frame
        )

        caller.removeAllMultiTargetFrames()

        XCTAssertNil(caller.mainFrameInfo)
        XCTAssertNil(caller.frame(for: frame.request.url))
        XCTAssertNil(caller.frame(for: URL(string: "ebook://book/unregistered.xhtml")))
    }

    func testSelectionMessageDecodesClearSeparatelyFromMalformedPayload() throws {
        XCTAssertTrue(WebViewCoordinator.textSelectionValue(from: NSNull()) == nil)
        XCTAssertTrue(WebViewCoordinator.textSelectionValue(from: [:]) == nil)
        XCTAssertTrue(WebViewCoordinator.textSelectionValue(from: ["text": 42]) == nil)
        let text = try XCTUnwrap(WebViewCoordinator.textSelectionValue(from: ["text": "選択"]))
        XCTAssertEqual(text, "選択")
        let clear = try XCTUnwrap(WebViewCoordinator.textSelectionValue(from: ["text": NSNull()]))
        XCTAssertNil(clear)
    }

    func testMultiTargetEvaluationIncludesMainDocumentResult() async throws {
        let caller = WebViewScriptCaller()
        caller.asyncCaller = { script, arguments, frame, _ in
            XCTAssertEqual(script, "return value")
            XCTAssertNil(frame)
            XCTAssertEqual(arguments?["value"] as? Int, 42)
            return WebViewScriptCaller.JavaScriptEvaluationResult("main")
        }

        let results = try await caller.evaluateJavaScriptInMultiTargetFrames(
            "return value",
            arguments: ["value": 42],
            propagatesFrameErrors: true
        )

        XCTAssertEqual(results as? [String], ["main"])
    }

    func testStaleBindingOwnerCannotClearReplacement() async throws {
        let caller = WebViewScriptCaller()
        let staleOwnerID = UUID()
        let activeOwnerID = UUID()

        let initialFrameContextGeneration = caller.frameContextGenerationForTesting
        caller.installBinding(
            ownedBy: staleOwnerID,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult("stale")
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { CGPoint(x: 1, y: 2) }
        )
        XCTAssertEqual(
            caller.frameContextGenerationForTesting,
            initialFrameContextGeneration &+ 1
        )
        caller.installBinding(
            ownedBy: activeOwnerID,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult("active")
            },
            unsafeCaller: { _, _, _ in },
            snapshotCapture: nil,
            coordinateOriginInWindow: { CGPoint(x: 3, y: 4) }
        )

        let activeFrameContextGeneration = caller.frameContextGenerationForTesting
        XCTAssertEqual(activeFrameContextGeneration, initialFrameContextGeneration &+ 2)
        XCTAssertFalse(caller.clearBinding(ownedBy: staleOwnerID))
        XCTAssertEqual(caller.frameContextGenerationForTesting, activeFrameContextGeneration)
        XCTAssertTrue(caller.canEvaluateJavaScript)
        XCTAssertNotNil(caller.unsafeCaller)
        XCTAssertEqual(caller.coordinateOriginInWindow, CGPoint(x: 3, y: 4))
        let activeValue = try await caller.evaluateJavaScript("value") as? String
        XCTAssertEqual(activeValue, "active")

        XCTAssertTrue(caller.clearBinding(ownedBy: activeOwnerID))
        XCTAssertEqual(
            caller.frameContextGenerationForTesting,
            activeFrameContextGeneration &+ 1
        )
        XCTAssertFalse(caller.canEvaluateJavaScript)
        XCTAssertNil(caller.unsafeCaller)
        XCTAssertNil(caller.coordinateOriginInWindow)
    }

    func testExactJavaScriptBindingTokenRejectsReplacementBinding() async throws {
        let caller = WebViewScriptCaller()
        let firstOwnerID = UUID()
        let replacementOwnerID = UUID()
        var firstEvaluationCount = 0
        var replacementEvaluationCount = 0

        caller.installBinding(
            ownedBy: firstOwnerID,
            asyncCaller: { @MainActor _, _, _, _ in
                firstEvaluationCount += 1
                return WebViewScriptCaller.JavaScriptEvaluationResult("first")
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        let firstToken = try XCTUnwrap(caller.currentJavaScriptBindingToken)

        caller.installBinding(
            ownedBy: replacementOwnerID,
            asyncCaller: { @MainActor _, _, _, _ in
                replacementEvaluationCount += 1
                return WebViewScriptCaller.JavaScriptEvaluationResult("replacement")
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )

        do {
            _ = try await caller.evaluateJavaScript(
                "old callback",
                requiring: firstToken
            )
            XCTFail("A replacement binding must not accept older callback work")
        } catch is CancellationError {
        }
        XCTAssertEqual(firstEvaluationCount, 0)
        XCTAssertEqual(replacementEvaluationCount, 0)

        let replacementToken = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let value = try await caller.evaluateJavaScript(
            "current callback",
            requiring: replacementToken
        ) as? String
        XCTAssertEqual(value, "replacement")
        XCTAssertEqual(replacementEvaluationCount, 1)
    }

    func testExactJavaScriptBindingTokenRejectsCompletionAfterReplacement() async throws {
        let caller = WebViewScriptCaller()
        let firstOwnerID = UUID()
        let replacementOwnerID = UUID()
        let firstEvaluationStarted = expectation(description: "first evaluation started")
        var resumeFirstEvaluation: CheckedContinuation<
            WebViewScriptCaller.JavaScriptEvaluationResult,
            Never
        >?
        var replacementEvaluationCount = 0

        caller.installBinding(
            ownedBy: firstOwnerID,
            asyncCaller: { @MainActor _, _, _, _ in
                firstEvaluationStarted.fulfill()
                return await withCheckedContinuation { continuation in
                    resumeFirstEvaluation = continuation
                }
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        let firstToken = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let evaluationTask = Task { @MainActor in
            do {
                _ = try await caller.evaluateJavaScript(
                    "suspended old callback",
                    requiring: firstToken
                )
                XCTFail("Completion from the outgoing binding must be rejected")
            } catch is CancellationError {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        await fulfillment(of: [firstEvaluationStarted], timeout: 1)

        caller.installBinding(
            ownedBy: replacementOwnerID,
            asyncCaller: { @MainActor _, _, _, _ in
                replacementEvaluationCount += 1
                return WebViewScriptCaller.JavaScriptEvaluationResult("replacement")
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        resumeFirstEvaluation?.resume(
            returning: WebViewScriptCaller.JavaScriptEvaluationResult("first")
        )

        await evaluationTask.value
        XCTAssertEqual(replacementEvaluationCount, 0)
    }

    func testCoordinatorPublishesBindingTokenOnlyForExactBoundWebView() throws {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let firstWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.installScriptCallerBinding(
            for: firstWebView,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        XCTAssertNotNil(coordinator.javaScriptBindingToken(for: firstWebView))
        XCTAssertNil(coordinator.javaScriptBindingToken(for: replacementWebView))

        coordinator.installScriptCallerBinding(
            for: replacementWebView,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        XCTAssertNil(coordinator.javaScriptBindingToken(for: firstWebView))
        XCTAssertNotNil(coordinator.javaScriptBindingToken(for: replacementWebView))

        coordinator.tearDownBindingsForDetachedWebView(replacementWebView)
        XCTAssertNil(coordinator.javaScriptBindingToken(for: replacementWebView))
    }

    func testForceClearLoadingIndicatorsCannotClearANewerNavigation() async {
        let oldURL = URL(string: "https://example.com/old")!
        let newURL = URL(string: "https://example.com/new")!
        var state = WebViewState.empty
        state.isLoading = true
        state.isProvisionallyNavigating = true
        state.loadingProgress = 0.4
        state.pageURL = oldURL

        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            )
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()

        navigator.forceClearLoadingIndicators(
            reason: "reader-render-ready",
            pageURL: oldURL
        )

        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isProvisionallyNavigating)
        XCTAssertNil(state.loadingProgress)

        state.isLoading = true
        state.isProvisionallyNavigating = true
        state.loadingProgress = 0.2
        state.pageURL = newURL
        await drainMainDispatchQueue()

        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.isProvisionallyNavigating)
        XCTAssertEqual(state.loadingProgress, 0.2)
        XCTAssertEqual(state.pageURL, newURL)
        _ = coordinator
    }



    func testCoordinatorIgnoresStaleNavigationStartCommitAndFinishFromCurrentWebView() throws {
        var state = WebViewState.empty
        state.pageTitle = "newer"
        state.mainFrameHTTPStatusCode = 418
        var committedCount = 0
        var finishedCount = 0
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            ),
            onNavigationCommitted: { _ in committedCount += 1 },
            onNavigationFinished: { _ in finishedCount += 1 }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)

        let receiptSource = WKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        let staleNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>stale</body></html>",
            baseURL: URL(string: "https://example.com/stale")
        ))
        let latestNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>latest</body></html>",
            baseURL: URL(string: "https://example.com/latest")
        ))
        let latestContentID = WebViewPoolContentID("latest")
        currentWebView.beginUnkeyedNavigation(navigation: staleNavigation)
        currentWebView.beginKeyedNavigation(
            contentID: latestContentID,
            navigation: latestNavigation
        )

        coordinator.webView(
            currentWebView,
            didStartProvisionalNavigation: staleNavigation
        )
        coordinator.webView(currentWebView, didCommit: staleNavigation)
        coordinator.webView(currentWebView, didFinish: staleNavigation)

        XCTAssertEqual(committedCount, 0)
        XCTAssertEqual(finishedCount, 0)
        XCTAssertEqual(state.pageTitle, "newer")
        XCTAssertEqual(state.mainFrameHTTPStatusCode, 418)
        XCTAssertEqual(currentWebView.poolPendingContentID, latestContentID)
    }

    func testCoordinatorIgnoresNavigationCompletionSupersededForPoolReset() throws {
        var state = WebViewState.empty
        state.pageTitle = "replacement"
        var finishedCount = 0
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            ),
            onNavigationFinished: { _ in finishedCount += 1 }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)

        let receiptSource = WKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        let cancelledNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>cancelled</body></html>",
            baseURL: URL(string: "https://example.com/cancelled")
        ))
        currentWebView.beginUnkeyedNavigation(navigation: cancelledNavigation)
        currentWebView.cancelPendingPooledContentNavigation()

        coordinator.webView(currentWebView, didFinish: cancelledNavigation)

        XCTAssertEqual(finishedCount, 0)
        XCTAssertEqual(state.pageTitle, "replacement")
    }

    func testCoordinatorIgnoresStaleNavigationFailuresFromCurrentWebView() throws {
        var state = WebViewState.empty
        state.pageTitle = "newer"
        var failedCount = 0
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            ),
            onNavigationFailed: { _ in failedCount += 1 }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)

        let receiptSource = WKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        let staleProvisionalNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>stale provisional</body></html>",
            baseURL: URL(string: "https://example.com/stale-provisional")
        ))
        let staleCommittedNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>stale committed</body></html>",
            baseURL: URL(string: "https://example.com/stale-committed")
        ))
        let latestNavigation = try XCTUnwrap(receiptSource.loadHTMLString(
            "<html><body>latest</body></html>",
            baseURL: URL(string: "https://example.com/latest")
        ))
        let latestContentID = WebViewPoolContentID("latest")
        currentWebView.beginUnkeyedNavigation(navigation: staleProvisionalNavigation)
        currentWebView.beginUnkeyedNavigation(navigation: staleCommittedNavigation)
        currentWebView.beginKeyedNavigation(
            contentID: latestContentID,
            navigation: latestNavigation
        )
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled
        )

        coordinator.webView(
            currentWebView,
            didFailProvisionalNavigation: staleProvisionalNavigation,
            withError: error
        )
        coordinator.webView(
            currentWebView,
            didFail: staleCommittedNavigation,
            withError: error
        )

        XCTAssertEqual(failedCount, 0)
        XCTAssertEqual(state.pageTitle, "newer")
        XCTAssertNil(state.error)
        XCTAssertEqual(currentWebView.poolPendingContentID, latestContentID)
    }

    func testCoordinatorIgnoresNavigationCompletionFromDetachedWebView() {
        var state = WebViewState.empty
        var finishedCount = 0
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: Binding(
                get: { state },
                set: { state = $0 }
            ),
            onNavigationFinished: { _ in
                finishedCount += 1
            }
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let detachedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)
        state.pageTitle = "current"

        coordinator.webView(detachedWebView, didFinish: nil as WKNavigation?)

        XCTAssertEqual(finishedCount, 0)
        XCTAssertEqual(state.pageTitle, "current")
        XCTAssertTrue(navigator.webView === currentWebView)
    }

    func testExplicitNilContentRulesBypassDoesNotFallBackToConfiguredRules() {
        let configuredRules = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]
        """
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            config: WebViewConfig(contentRules: configuredRules),
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)
        coordinator.recordAppliedContentRules(configuredRules, for: sourceWebView)

        webViewModel.refreshContentRules(
            webView: sourceWebView,
            coordinator: coordinator,
            contentRules: nil
        )

        XCTAssertNil(coordinator.appliedContentRules(for: sourceWebView))
        XCTAssertNil(sourceWebView.persistedAppliedContentRules)
    }



    func testPendingContentRulesDoNotAuthorizeCurrentWebViewState() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let pendingWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let pendingRules = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]
        """

        coordinator.setWebView(currentWebView)
        coordinator.recordAppliedContentRules(nil, for: currentWebView)
        coordinator.scheduleWebViewBinding(
            pendingWebView,
            paginationReason: "content-rule-state-test"
        )
        coordinator.recordAppliedContentRules(pendingRules, for: pendingWebView)

        XCTAssertNil(coordinator.appliedContentRules(for: currentWebView))
        XCTAssertEqual(
            coordinator.appliedContentRules(for: pendingWebView),
            pendingRules
        )
    }

    func testChangingOnlyUserScriptContentWorldReinstallsScript() throws {
        let source = "window.worldOwnership = true"
        let pageScript = WebViewUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        )
        let isolatedWorld = WKContentWorld.world(name: "isolated-world")
        let isolatedScript = WebViewUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: isolatedWorld
        )
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            config: WebViewConfig(userScripts: [pageScript]),
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)

        webViewModel.updateUserScripts(
            webView: sourceWebView,
            coordinator: coordinator,
            forDomain: URL(string: "https://example.com"),
            config: WebViewConfig(userScripts: [pageScript])
        )
        let installedPageScript = try XCTUnwrap(
            sourceWebView.configuration.userContentController.userScripts
                .first(where: { $0.source == source })
        )
        let pageSignature = coordinator.lastInstalledScriptsSignature

        webViewModel.updateUserScripts(
            webView: sourceWebView,
            coordinator: coordinator,
            forDomain: URL(string: "https://example.com"),
            config: WebViewConfig(userScripts: [isolatedScript])
        )

        let installedScript = try XCTUnwrap(
            sourceWebView.configuration.userContentController.userScripts
                .first(where: { $0.source == source })
        )
        XCTAssertFalse(installedScript === installedPageScript)
        XCTAssertNotEqual(coordinator.lastInstalledScriptsSignature, pageSignature)
    }

    func testPendingUserScriptConfigurationPersistsOnExactWebView() {
        let script = WebViewUserScript(
            source: "window.pendingOwner = true",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        let config = WebViewConfig(userScripts: [script])
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            config: config,
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let pendingWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        currentWebView.persistedUserScriptsSignature = "current-owner"
        coordinator.setWebView(currentWebView)

        webViewModel.updateUserScripts(
            webView: pendingWebView,
            coordinator: coordinator,
            forDomain: URL(string: "https://pending.example"),
            config: config
        )

        XCTAssertEqual(
            currentWebView.persistedUserScriptsSignature,
            "current-owner"
        )
        XCTAssertNotNil(pendingWebView.persistedUserScriptsSignature)
        XCTAssertNotEqual(
            pendingWebView.persistedUserScriptsSignature,
            currentWebView.persistedUserScriptsSignature
        )
    }

    func testPendingReplacementDoesNotBlockCurrentContentRuleRestoration() throws {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)

        let currentGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(for: currentWebView)
        )
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            currentGeneration,
            for: currentWebView
        ))

        coordinator.scheduleWebViewBinding(
            replacementWebView,
            paginationReason: "content-rule-owner-test"
        )

        let currentRestorationGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(for: currentWebView)
        )
        let replacementGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(for: replacementWebView)
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            currentGeneration,
            for: currentWebView
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            currentRestorationGeneration,
            for: currentWebView
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: replacementWebView
        ))

        coordinator.tearDownBindingsForDetachedWebView(replacementWebView)
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: replacementWebView
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            currentRestorationGeneration,
            for: currentWebView
        ))
        XCTAssertTrue(navigator.webView === currentWebView)
    }

    func testSupersededPendingReplacementCannotResumeOldContentRuleApplicationAfterRebinding() throws {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let firstReplacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let secondReplacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)

        coordinator.scheduleWebViewBinding(
            firstReplacementWebView,
            paginationReason: "first-content-rule-owner-test"
        )
        let staleGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(for: firstReplacementWebView)
        )

        coordinator.scheduleWebViewBinding(
            secondReplacementWebView,
            paginationReason: "second-content-rule-owner-test"
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            staleGeneration,
            for: firstReplacementWebView
        ))

        coordinator.scheduleWebViewBinding(
            firstReplacementWebView,
            paginationReason: "rebound-content-rule-owner-test"
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            staleGeneration,
            for: firstReplacementWebView
        ))
        XCTAssertTrue(navigator.webView === currentWebView)
    }

    func testWhitespaceEquivalentContentRulesDoNotRequireReapplication() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)

        let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        coordinator.recordAppliedContentRules(
            "  \n\(rules)\n  ",
            for: sourceWebView
        )

        XCTAssertEqual(coordinator.appliedContentRules(for: sourceWebView), rules)
        XCTAssertFalse(coordinator.needsContentRulesApplication(
            rules,
            for: sourceWebView
        ))
        XCTAssertFalse(coordinator.needsContentRulesApplication(
            "\n  \(rules)  \n",
            for: sourceWebView
        ))
        XCTAssertTrue(coordinator.needsContentRulesApplication(
            #"[{"trigger":{"url-filter":"example"},"action":{"type":"block"}}]"#,
            for: sourceWebView
        ))

        coordinator.recordAppliedContentRules("  \n  ", for: sourceWebView)
        XCTAssertNil(coordinator.appliedContentRules(for: sourceWebView))
        XCTAssertFalse(coordinator.needsContentRulesApplication(
            nil,
            for: sourceWebView
        ))
    }

    func testConfiguredContentRulesReconciliationUsesCanonicalAppliedAndPendingIdentity() throws {
        let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            config: WebViewConfig(contentRules: "  \n\(rules)\n  "),
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)
        coordinator.recordAppliedContentRules(rules, for: sourceWebView)
        let generationBeforeReconciliation = sourceWebView.persistedContentRulesApplicationGeneration

        coordinator.applyConfiguredContentRulesIfNeeded(on: sourceWebView)

        XCTAssertEqual(
            sourceWebView.persistedContentRulesApplicationGeneration,
            generationBeforeReconciliation
        )
        XCTAssertEqual(coordinator.appliedContentRules(for: sourceWebView), rules)

        let pendingGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(
                for: sourceWebView,
                pendingContentRules: rules
            )
        )
        coordinator.applyConfiguredContentRulesIfNeeded(on: sourceWebView)

        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            pendingGeneration,
            for: sourceWebView
        ))
        XCTAssertEqual(sourceWebView.persistedPendingContentRules, rules)
    }

    func testUncachedContentRuleReplacementIsTransactionalAndReversionCancelsIt() throws {
        let appliedRules = #"[{"trigger":{"url-filter":"applied"},"action":{"type":"block"}}]"#
        let replacementRules = #"[{"trigger":{"url-filter":"replacement"},"action":{"type":"block"}}]"#
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)
        coordinator.recordAppliedContentRules(appliedRules, for: sourceWebView)

        webViewModel.refreshContentRules(
            webView: sourceWebView,
            coordinator: coordinator,
            contentRules: replacementRules
        )
        let pendingGeneration = sourceWebView.persistedContentRulesApplicationGeneration

        XCTAssertEqual(
            coordinator.appliedContentRules(for: sourceWebView),
            appliedRules
        )
        XCTAssertEqual(sourceWebView.persistedPendingContentRules, replacementRules)
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            pendingGeneration,
            for: sourceWebView
        ))

        webViewModel.refreshContentRules(
            webView: sourceWebView,
            coordinator: coordinator,
            contentRules: appliedRules
        )

        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            pendingGeneration,
            for: sourceWebView
        ))
        XCTAssertEqual(
            coordinator.appliedContentRules(for: sourceWebView),
            appliedRules
        )
        XCTAssertNil(sourceWebView.persistedPendingContentRules)
        XCTAssertNil(sourceWebView.persistedContentRulesApplicationOwner)
    }

    func testPendingContentRulesAreOwnedCanonicallyAndSupersededByClear() throws {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)

        let firstGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(
                for: sourceWebView,
                pendingContentRules: "  first-rules  "
            )
        )
        XCTAssertNil(coordinator.beginContentRulesApplication(
            for: sourceWebView,
            pendingContentRules: "first-rules"
        ))
        XCTAssertFalse(coordinator.needsContentRulesApplication(
            "\nfirst-rules\n",
            for: sourceWebView
        ))
        XCTAssertTrue(coordinator.needsContentRulesApplication(
            nil,
            for: sourceWebView
        ))

        let clearGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(for: sourceWebView)
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            firstGeneration,
            for: sourceWebView
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            clearGeneration,
            for: sourceWebView
        ))
        coordinator.finishContentRulesApplication(
            clearGeneration,
            for: sourceWebView
        )
        XCTAssertFalse(coordinator.needsContentRulesApplication(
            nil,
            for: sourceWebView
        ))
    }

    func testEquivalentPendingContentRuleApplicationDoesNotSupersedeItsOwner() throws {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(sourceWebView)

        let firstGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(
                for: sourceWebView,
                pendingContentRules: "first-rules"
            )
        )
        XCTAssertNil(coordinator.beginContentRulesApplication(
            for: sourceWebView,
            pendingContentRules: "first-rules"
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            firstGeneration,
            for: sourceWebView
        ))

        let replacementGeneration = try XCTUnwrap(
            coordinator.beginContentRulesApplication(
                for: sourceWebView,
                pendingContentRules: "replacement-rules"
            )
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            firstGeneration,
            for: sourceWebView
        ))
        XCTAssertTrue(coordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: sourceWebView
        ))

        coordinator.finishContentRulesApplication(
            replacementGeneration,
            for: sourceWebView
        )
        XCTAssertFalse(coordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: sourceWebView
        ))
        XCTAssertNotNil(coordinator.beginContentRulesApplication(
            for: sourceWebView,
            pendingContentRules: "replacement-rules"
        ))
    }

    func testOutgoingCoordinatorCannotCancelReplacementCoordinatorContentRuleApplication() throws {
        let firstNavigator = WebViewNavigator()
        let firstWebViewModel = WebView(
            navigator: firstNavigator,
            state: .constant(.empty)
        )
        let firstCoordinator = firstWebViewModel.makeCoordinatorForTesting()
        let replacementNavigator = WebViewNavigator()
        let replacementWebViewModel = WebView(
            navigator: replacementNavigator,
            state: .constant(.empty)
        )
        let replacementCoordinator = replacementWebViewModel.makeCoordinatorForTesting()
        let sharedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        firstCoordinator.setWebView(sharedWebView)
        let staleGeneration = try XCTUnwrap(
            firstCoordinator.beginContentRulesApplication(
                for: sharedWebView,
                pendingContentRules: "shared-rules"
            )
        )

        replacementCoordinator.setWebView(sharedWebView)
        XCTAssertFalse(firstCoordinator.acceptsContentRulesApplication(
            staleGeneration,
            for: sharedWebView
        ))
        XCTAssertFalse(replacementCoordinator.needsContentRulesApplication(
            nil,
            for: sharedWebView
        ))

        let replacementGeneration = try XCTUnwrap(
            replacementCoordinator.beginContentRulesApplication(
                for: sharedWebView,
                pendingContentRules: "shared-rules"
            )
        )
        XCTAssertTrue(replacementCoordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: sharedWebView
        ))

        firstCoordinator.tearDownBindingsForDetachedWebView(sharedWebView)

        XCTAssertNil(firstNavigator.webView)
        XCTAssertTrue(replacementNavigator.webView === sharedWebView)
        XCTAssertTrue(replacementCoordinator.acceptsContentRulesApplication(
            replacementGeneration,
            for: sharedWebView
        ))
    }

    func testOutgoingCoordinatorTeardownPreservesReplacementWindowAttachmentCallback() {
        let outgoingNavigator = WebViewNavigator()
        let outgoingWebViewModel = WebView(
            navigator: outgoingNavigator,
            state: .constant(.empty)
        )
        let outgoingCoordinator = outgoingWebViewModel.makeCoordinatorForTesting()
        let replacementNavigator = WebViewNavigator()
        let replacementWebViewModel = WebView(
            navigator: replacementNavigator,
            state: .constant(.empty)
        )
        let replacementCoordinator = replacementWebViewModel.makeCoordinatorForTesting()
        let sharedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        outgoingCoordinator.setWebView(sharedWebView)
        replacementCoordinator.setWebView(sharedWebView)
        let replacementCallback = sharedWebView.onDidMoveToWindow

        outgoingCoordinator.tearDownBindingsForDetachedWebView(sharedWebView)

        XCTAssertNil(outgoingNavigator.webView)
        XCTAssertTrue(replacementNavigator.webView === sharedWebView)
        XCTAssertTrue(
            sharedWebView.persistedWindowAttachmentCallbackOwner === replacementCoordinator
        )
        XCTAssertTrue(sharedWebView.persistedNavigatorOwner === replacementNavigator)
        XCTAssertNotNil(replacementCallback)
        XCTAssertNotNil(sharedWebView.onDidMoveToWindow)
    }

    func testNavigatorOwnershipTransferCancelsOutgoingFallbackLoad() async throws {
        let outgoingNavigator = WebViewNavigator()
        outgoingNavigator.attachFallbackURL = try XCTUnwrap(
            URL(string: "https://outgoing.invalid/fallback")
        )
        outgoingNavigator.attachFallbackDelayNanoseconds = 5_000_000
        let outgoingWebViewModel = WebView(
            navigator: outgoingNavigator,
            state: .constant(.empty)
        )
        let outgoingCoordinator = outgoingWebViewModel.makeCoordinatorForTesting()

        let replacementNavigator = WebViewNavigator()
        replacementNavigator.shouldLoadFallbackOnAttach = false
        let replacementWebViewModel = WebView(
            navigator: replacementNavigator,
            state: .constant(.empty)
        )
        let replacementCoordinator = replacementWebViewModel.makeCoordinatorForTesting()
        let sharedWebView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
#if os(macOS)
        let host = NSView(frame: sharedWebView.frame)
        host.addSubview(sharedWebView)
#elseif os(iOS)
        let host = UIView(frame: sharedWebView.frame)
        host.addSubview(sharedWebView)
#endif

        outgoingCoordinator.setWebView(sharedWebView)
        outgoingNavigator.nativeLookupHitTesting.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "outgoing-target",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        XCTAssertTrue(sharedWebView.persistedNavigatorOwner === outgoingNavigator)
        XCTAssertEqual(outgoingNavigator.nativeLookupHitTesting.targetCount, 1)

        replacementCoordinator.setWebView(sharedWebView)

        XCTAssertNil(outgoingNavigator.webView)
        XCTAssertEqual(outgoingNavigator.nativeLookupHitTesting.targetCount, 0)
        XCTAssertTrue(replacementNavigator.webView === sharedWebView)
        XCTAssertTrue(sharedWebView.persistedNavigatorOwner === replacementNavigator)

        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(sharedWebView.loadedRequests.contains { request in
            request.url == outgoingNavigator.attachFallbackURL
        })
        withExtendedLifetime(host) {}
    }

    func testOutgoingCoordinatorReplacementPreservesTransferredWindowAttachmentCallback() {
        let outgoingNavigator = WebViewNavigator()
        let outgoingWebViewModel = WebView(
            navigator: outgoingNavigator,
            state: .constant(.empty)
        )
        let outgoingCoordinator = outgoingWebViewModel.makeCoordinatorForTesting()
        let replacementNavigator = WebViewNavigator()
        let replacementWebViewModel = WebView(
            navigator: replacementNavigator,
            state: .constant(.empty)
        )
        let replacementCoordinator = replacementWebViewModel.makeCoordinatorForTesting()
        let transferredWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let outgoingReplacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        outgoingCoordinator.setWebView(transferredWebView)
        replacementCoordinator.setWebView(transferredWebView)
        outgoingCoordinator.setWebView(outgoingReplacementWebView)

        XCTAssertTrue(outgoingNavigator.webView === outgoingReplacementWebView)
        XCTAssertTrue(replacementNavigator.webView === transferredWebView)
        XCTAssertTrue(
            transferredWebView.persistedWindowAttachmentCallbackOwner === replacementCoordinator
        )
        XCTAssertTrue(transferredWebView.persistedNavigatorOwner === replacementNavigator)
        XCTAssertNotNil(transferredWebView.onDidMoveToWindow)
        XCTAssertTrue(
            outgoingReplacementWebView.persistedWindowAttachmentCallbackOwner === outgoingCoordinator
        )
    }

    func testAcceptedPooledHTMLLoadCancelsScheduledAttachFallback() async throws {
        let navigator = WebViewNavigator()
        navigator.attachFallbackURL = try XCTUnwrap(URL(
            string: "https://fallback.invalid/blank"
        ))
        navigator.attachFallbackDelayNanoseconds = 5_000_000
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let contentID = WebViewPoolContentID("ready-document")
        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        webView.poolReadyContentID = contentID
#if os(macOS)
        let host = NSView(frame: webView.frame)
        host.addSubview(webView)
#elseif os(iOS)
        let host = UIView(frame: webView.frame)
        host.addSubview(webView)
#endif

        coordinator.setWebView(webView)
        navigator.loadHTML(
            "<p>already loaded</p>",
            baseURL: try XCTUnwrap(URL(string: "https://ready.invalid/document")),
            contentID: contentID
        )

        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(webView.loadedRequests.isEmpty)
        XCTAssertTrue(webView.loadedHTML.isEmpty)
        XCTAssertEqual(webView.poolReadyContentID, contentID)
        withExtendedLifetime(host) {}
    }

    func testStartedAttachFallbackInvalidatesPooledReadyContentBeforeSameIDHTMLLoad() async throws {
        let navigator = WebViewNavigator()
        let fallbackURL = try XCTUnwrap(URL(
            string: "https://fallback.invalid/blank"
        ))
        navigator.attachFallbackURL = fallbackURL
        navigator.attachFallbackDelayNanoseconds = 1_000_000
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let contentID = WebViewPoolContentID("ready-before-fallback")
        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        webView.poolReadyContentID = contentID
#if os(macOS)
        let host = NSView(frame: webView.frame)
        host.addSubview(webView)
#elseif os(iOS)
        let host = UIView(frame: webView.frame)
        host.addSubview(webView)
#endif

        coordinator.setWebView(webView)
        try await waitForRecordedFallbackRequest(on: webView)

        XCTAssertEqual(webView.loadedRequests.last?.url, fallbackURL)
        XCTAssertNil(webView.poolReadyContentID)

        let baseURL = try XCTUnwrap(URL(
            string: "https://reader.example/current"
        ))
        navigator.loadHTML(
            "<p>restore current content</p>",
            baseURL: baseURL,
            contentID: contentID
        )

        XCTAssertEqual(webView.loadedHTML.count, 1)
        XCTAssertEqual(webView.loadedHTML.first?.baseURL, baseURL)
        withExtendedLifetime(host) {}
    }

    func testStartedAttachFallbackClearsPendingPooledContentIdentity() async throws {
        let navigator = WebViewNavigator()
        let fallbackURL = try XCTUnwrap(URL(
            string: "https://fallback.invalid/pending"
        ))
        navigator.attachFallbackURL = fallbackURL
        navigator.attachFallbackDelayNanoseconds = 1_000_000
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let navigationSource = WKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        let pendingNavigation = try XCTUnwrap(navigationSource.loadHTMLString(
            "<p>pending keyed content</p>",
            baseURL: nil
        ))
        webView.beginKeyedNavigation(
            contentID: WebViewPoolContentID("pending-keyed-content"),
            navigation: pendingNavigation
        )
#if os(macOS)
        let host = NSView(frame: webView.frame)
        host.addSubview(webView)
#elseif os(iOS)
        let host = UIView(frame: webView.frame)
        host.addSubview(webView)
#endif

        coordinator.setWebView(webView)
        try await waitForRecordedFallbackRequest(on: webView)

        XCTAssertEqual(webView.loadedRequests.last?.url, fallbackURL)
        XCTAssertNil(webView.poolPendingContentID)
        XCTAssertNil(webView.poolReadyContentID)
        withExtendedLifetime(navigationSource) {}
        withExtendedLifetime(host) {}
    }

    func testStaleProvisionalNavigationDoesNotClearCurrentNativeTargetsOrPooledOwner() throws {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let navigationSource = WKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        let staleNavigation = try XCTUnwrap(navigationSource.loadHTMLString(
            "<p>stale</p>",
            baseURL: nil
        ))
        let currentNavigation = try XCTUnwrap(navigationSource.loadHTMLString(
            "<p>current</p>",
            baseURL: nil
        ))
        let currentContentID = WebViewPoolContentID("current-content")

        coordinator.setWebView(webView)
        webView.beginUnkeyedNavigation(navigation: staleNavigation)
        webView.beginKeyedNavigation(
            contentID: currentContentID,
            navigation: currentNavigation
        )
        navigator.nativeLookupHitTesting.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "current-target",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])

        coordinator.webView(
            webView,
            didStartProvisionalNavigation: staleNavigation
        )

        XCTAssertEqual(navigator.nativeLookupHitTesting.targetCount, 1)
        XCTAssertEqual(webView.poolPendingContentID, currentContentID)
        withExtendedLifetime(navigationSource) {}
    }

    func testUnavailableHistoryNavigationPreservesPooledReadyIdentity() {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let contentID = WebViewPoolContentID("ready-without-history")
        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.setWebView(webView)
        webView.poolReadyContentID = contentID
        navigator.goBack()

        XCTAssertEqual(webView.poolReadyContentID, contentID)
    }

    func testLatestHTMLLoadSupersedesPendingRequestBeforeWebViewBinding() throws {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldRequest = URLRequest(url: try XCTUnwrap(URL(
            string: "https://old.invalid/request"
        )))
        let latestBaseURL = try XCTUnwrap(URL(
            string: "https://latest.invalid/document"
        ))

        navigator.load(oldRequest)
        navigator.loadHTML("<p>latest</p>", baseURL: latestBaseURL)

        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(webView)

        XCTAssertTrue(webView.loadedRequests.isEmpty)
        XCTAssertTrue(webView.loadedData.isEmpty)
        XCTAssertEqual(webView.loadedHTML.count, 1)
        XCTAssertEqual(webView.loadedHTML.first?.html, "<p>latest</p>")
        XCTAssertEqual(webView.loadedHTML.first?.baseURL, latestBaseURL)
    }

    func testLatestDataLoadSupersedesPendingHTMLAndRequestBeforeWebViewBinding() throws {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let oldHTMLBaseURL = try XCTUnwrap(URL(
            string: "https://old.invalid/html"
        ))
        let oldRequest = URLRequest(url: try XCTUnwrap(URL(
            string: "https://old.invalid/request"
        )))
        let latestData = Data("latest".utf8)
        let latestBaseURL = try XCTUnwrap(URL(
            string: "https://latest.invalid/data"
        ))

        navigator.loadHTML("<p>old</p>", baseURL: oldHTMLBaseURL)
        navigator.load(oldRequest)
        navigator.load(
            latestData,
            mimeType: "text/html",
            characterEncodingName: "utf-8",
            baseURL: latestBaseURL
        )

        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(webView)

        XCTAssertTrue(webView.loadedRequests.isEmpty)
        XCTAssertTrue(webView.loadedHTML.isEmpty)
        XCTAssertEqual(webView.loadedData.count, 1)
        XCTAssertEqual(webView.loadedData.first?.data, latestData)
        XCTAssertEqual(webView.loadedData.first?.mimeType, "text/html")
        XCTAssertEqual(webView.loadedData.first?.characterEncodingName, "utf-8")
        XCTAssertEqual(webView.loadedData.first?.baseURL, latestBaseURL)
    }

    func testNavigatorAttachmentPublicationRejectsQueuedAttachAfterDetach() async {
        let navigator = WebViewNavigator()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        navigator.webView = sourceWebView
        navigator.webView = nil
        await drainMainDispatchQueue()

        XCTAssertNil(navigator.webView)
        XCTAssertFalse(navigator.hasAttachedWebView)
    }

    func testNavigatorAttachmentPublicationUsesCurrentReplacementAfterQueuedDetach() async {
        let navigator = WebViewNavigator()
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        navigator.webView = sourceWebView
        await drainMainDispatchQueue()
        XCTAssertTrue(navigator.hasAttachedWebView)

        navigator.webView = nil
        navigator.webView = replacementWebView
        await drainMainDispatchQueue()

        XCTAssertTrue(navigator.webView === replacementWebView)
        XCTAssertTrue(navigator.hasAttachedWebView)
    }

    func testWindowAttachmentCallbackDoesNotFlushPendingRequestBeforeWindowAttachment() async throws {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let webView = RecordingLoadWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
#if os(macOS)
        let host = NSView(frame: webView.frame)
        host.addSubview(webView)
#elseif os(iOS)
        let host = UIView(frame: webView.frame)
        host.addSubview(webView)
#endif
        webView.simulatedURL = try XCTUnwrap(URL(string: "ebook://book/current.xhtml"))
        coordinator.setWebView(webView)
        webView.navigationDelegate = coordinator
        let encodedDestination = try XCTUnwrap(
            "ebook://book/next.xhtml".addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        )
        let request = URLRequest(url: try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=\(encodedDestination)"
        )))

        navigator.load(request)
        XCTAssertEqual(webView.loadedRequests.count, 0)
        XCTAssertNil(webView.window)
        XCTAssertNotNil(webView.superview)

        let attachmentCallback = try XCTUnwrap(webView.onDidMoveToWindow)
        attachmentCallback(true)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(webView.loadedRequests.count, 0)
        _ = host
    }

    func testUnloadTransactionGateRejectsDuplicateAndStaleCompletionAfterCancellation() throws {
        var gate = WebViewUnloadTransactionGate()
        let controller = NSObject()
        let sourceWebView = NSObject()
        let replacementWebView = NSObject()
        let pool = NSObject()
        let controllerID = ObjectIdentifier(controller)
        let sourceWebViewID = ObjectIdentifier(sourceWebView)
        let replacementWebViewID = ObjectIdentifier(replacementWebView)
        let poolID = ObjectIdentifier(pool)

        let firstGeneration = try XCTUnwrap(gate.begin(
            controllerID: controllerID,
            webViewID: sourceWebViewID,
            poolID: poolID
        ))
        XCTAssertNil(gate.begin(
            controllerID: controllerID,
            webViewID: sourceWebViewID,
            poolID: poolID
        ))
        XCTAssertTrue(gate.accepts(
            firstGeneration,
            controllerID: controllerID,
            webViewID: sourceWebViewID,
            poolID: poolID
        ))

        gate.cancel()
        let replacementGeneration = try XCTUnwrap(gate.begin(
            controllerID: controllerID,
            webViewID: replacementWebViewID,
            poolID: poolID
        ))
        XCTAssertFalse(gate.accepts(
            firstGeneration,
            controllerID: controllerID,
            webViewID: sourceWebViewID,
            poolID: poolID
        ))
        XCTAssertTrue(gate.accepts(
            replacementGeneration,
            controllerID: controllerID,
            webViewID: replacementWebViewID,
            poolID: poolID
        ))

        _ = gate.finish(
            firstGeneration,
            controllerID: controllerID,
            webViewID: sourceWebViewID,
            poolID: poolID
        )
        XCTAssertTrue(gate.accepts(
            replacementGeneration,
            controllerID: controllerID,
            webViewID: replacementWebViewID,
            poolID: poolID
        ))
    }

    func testContentRulesBypassGateDoesNotLetOlderCompletionEndNewerBypass() throws {
        var gate = WebViewContentRulesBypassGate()
        let sourceWebView = NSObject()
        let sourceWebViewID = ObjectIdentifier(sourceWebView)
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let firstOwner = WebViewContentRulesBypassOwner(
            webViewID: sourceWebViewID,
            navigationID: ObjectIdentifier(firstNavigation)
        )
        let secondOwner = WebViewContentRulesBypassOwner(
            webViewID: sourceWebViewID,
            navigationID: ObjectIdentifier(secondNavigation)
        )

        gate.register(firstOwner)
        XCTAssertEqual(gate.consumeNext(webViewID: sourceWebViewID), firstOwner)
        gate.register(secondOwner)

        XCTAssertTrue(gate.finish(firstOwner))
        XCTAssertTrue(gate.isBypassing(webViewID: sourceWebViewID))
        XCTAssertEqual(gate.consumeNext(webViewID: sourceWebViewID), secondOwner)
        XCTAssertFalse(gate.finish(firstOwner))
        XCTAssertTrue(gate.isBypassing(webViewID: sourceWebViewID))
        XCTAssertTrue(gate.finish(secondOwner))
        XCTAssertFalse(gate.isBypassing(webViewID: sourceWebViewID))

        gate.register(firstOwner)
        gate.register(secondOwner)
        XCTAssertEqual(gate.consumeNext(webViewID: sourceWebViewID), firstOwner)
        XCTAssertEqual(gate.consumeNext(webViewID: sourceWebViewID), secondOwner)
        XCTAssertTrue(gate.finish(secondOwner))
        XCTAssertTrue(gate.isBypassing(webViewID: sourceWebViewID))
        XCTAssertTrue(gate.finish(firstOwner))
        XCTAssertFalse(gate.isBypassing(webViewID: sourceWebViewID))

        gate.register(firstOwner)
        XCTAssertTrue(gate.cancelAll(webViewID: sourceWebViewID))
        XCTAssertFalse(gate.isBypassing(webViewID: sourceWebViewID))
        XCTAssertNil(gate.consumeNext(webViewID: sourceWebViewID))
    }

    func testContentRulesBypassGateIsolatesPendingReplacementWebViews() throws {
        var gate = WebViewContentRulesBypassGate()
        let currentWebView = NSObject()
        let replacementWebView = NSObject()
        let currentWebViewID = ObjectIdentifier(currentWebView)
        let replacementWebViewID = ObjectIdentifier(replacementWebView)
        let currentNavigation = NSObject()
        let replacementNavigation = NSObject()
        let currentOwner = WebViewContentRulesBypassOwner(
            webViewID: currentWebViewID,
            navigationID: ObjectIdentifier(currentNavigation)
        )
        let replacementOwner = WebViewContentRulesBypassOwner(
            webViewID: replacementWebViewID,
            navigationID: ObjectIdentifier(replacementNavigation)
        )

        gate.register(currentOwner)

        XCTAssertTrue(gate.isBypassing(webViewID: currentWebViewID))
        XCTAssertFalse(gate.isBypassing(webViewID: replacementWebViewID))
        XCTAssertNil(gate.consumeNext(webViewID: replacementWebViewID))
        XCTAssertFalse(gate.cancelAll(webViewID: replacementWebViewID))
        XCTAssertTrue(gate.isBypassing(webViewID: currentWebViewID))

        gate.register(replacementOwner)
        XCTAssertEqual(gate.consumeNext(webViewID: replacementWebViewID), replacementOwner)
        XCTAssertTrue(gate.cancelAll(webViewID: replacementWebViewID))
        XCTAssertFalse(gate.isBypassing(webViewID: replacementWebViewID))
        XCTAssertTrue(gate.isBypassing(webViewID: currentWebViewID))

        XCTAssertEqual(gate.consumeNext(webViewID: currentWebViewID), currentOwner)
        XCTAssertTrue(gate.finish(currentOwner))
        XCTAssertFalse(gate.isBypassing(webViewID: currentWebViewID))
    }

    func testScriptMessageAdmissionRequiresExactCurrentWebViewAndController() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let pendingWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.setWebView(currentWebView)
        coordinator.reconcileMessageHandlers(
            on: currentWebView,
            requiredHandlers: ["current-handler"],
            environmentHandlerNames: ["current-handler"]
        )
        XCTAssertTrue(coordinator.admitsScriptMessage(
            from: currentWebView,
            userContentController: currentWebView.configuration.userContentController
        ))
        XCTAssertFalse(coordinator.admitsScriptMessage(
            from: pendingWebView,
            userContentController: currentWebView.configuration.userContentController
        ))

        coordinator.scheduleWebViewBinding(pendingWebView, paginationReason: "test-pending")
        coordinator.reconcileMessageHandlers(
            on: pendingWebView,
            requiredHandlers: ["pending-handler"],
            environmentHandlerNames: ["pending-handler"]
        )
        XCTAssertFalse(coordinator.admitsScriptMessage(
            from: pendingWebView,
            userContentController: pendingWebView.configuration.userContentController
        ))
        XCTAssertTrue(coordinator.admitsScriptMessage(
            from: currentWebView,
            userContentController: currentWebView.configuration.userContentController
        ))

        coordinator.setWebView(pendingWebView)
        XCTAssertTrue(coordinator.admitsScriptMessage(
            from: pendingWebView,
            userContentController: pendingWebView.configuration.userContentController
        ))
        XCTAssertFalse(coordinator.admitsScriptMessage(
            from: currentWebView,
            userContentController: currentWebView.configuration.userContentController
        ))

        coordinator.tearDownBindingsForDetachedWebView(pendingWebView)
        XCTAssertFalse(coordinator.admitsScriptMessage(
            from: pendingWebView,
            userContentController: pendingWebView.configuration.userContentController
        ))
    }

    func testPendingMessageHandlerConfigurationPreservesCurrentWebViewRegistrations() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let pendingWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let currentHandlers: Set<String> = ["current-handler"]
        let pendingHandlers: Set<String> = ["pending-handler"]
        coordinator.setWebView(currentWebView)
        coordinator.reconcileMessageHandlers(
            on: currentWebView,
            requiredHandlers: currentHandlers,
            environmentHandlerNames: ["current-handler"]
        )
        coordinator.scheduleWebViewBinding(pendingWebView, paginationReason: "test-pending")
        coordinator.reconcileMessageHandlers(
            on: pendingWebView,
            requiredHandlers: pendingHandlers,
            environmentHandlerNames: ["pending-handler"]
        )

        XCTAssertEqual(currentWebView.persistedMessageHandlerNames, currentHandlers)
        XCTAssertEqual(pendingWebView.persistedMessageHandlerNames, pendingHandlers)
        XCTAssertTrue(coordinator.admitsScriptMessage(
            from: currentWebView,
            userContentController: currentWebView.configuration.userContentController
        ))
        XCTAssertFalse(coordinator.admitsScriptMessage(
            from: pendingWebView,
            userContentController: pendingWebView.configuration.userContentController
        ))

        coordinator.tearDownBindingsForDetachedWebView(pendingWebView)
        XCTAssertEqual(currentWebView.persistedMessageHandlerNames, currentHandlers)
        XCTAssertTrue(pendingWebView.persistedMessageHandlerNames.isEmpty)
    }

    func testOldCoordinatorTeardownDoesNotRemoveReplacementMessageHandlers() {
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let oldCoordinator = WebView(
            navigator: WebViewNavigator(),
            state: .constant(.empty)
        ).makeCoordinatorForTesting()
        let replacementCoordinator = WebView(
            navigator: WebViewNavigator(),
            state: .constant(.empty)
        ).makeCoordinatorForTesting()
        let replacementHandlers: Set<String> = ["shared-handler"]
        oldCoordinator.setWebView(sourceWebView)
        oldCoordinator.reconcileMessageHandlers(
            on: sourceWebView,
            requiredHandlers: replacementHandlers,
            environmentHandlerNames: ["shared-handler"]
        )
        replacementCoordinator.setWebView(sourceWebView)
        replacementCoordinator.reconcileMessageHandlers(
            on: sourceWebView,
            requiredHandlers: replacementHandlers,
            environmentHandlerNames: ["shared-handler"]
        )

        oldCoordinator.tearDownBindingsForDetachedWebView(sourceWebView)

        XCTAssertTrue(sourceWebView.persistedMessageHandlerOwner === replacementCoordinator)
        XCTAssertEqual(sourceWebView.persistedMessageHandlerNames, replacementHandlers)
        XCTAssertTrue(replacementCoordinator.admitsScriptMessage(
            from: sourceWebView,
            userContentController: sourceWebView.configuration.userContentController
        ))
    }

    func testTeardownOfDetachedOldWebViewPreservesReplacementOwnership() {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let detachedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let replacementWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )

        coordinator.setWebView(detachedWebView)
        detachedWebView.navigationDelegate = coordinator
        detachedWebView.uiDelegate = coordinator
#if os(iOS)
        detachedWebView.scrollView.delegate = coordinator
#endif
        coordinator.installScriptCallerBinding(
            for: detachedWebView,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )

        coordinator.setWebView(replacementWebView)
        replacementWebView.navigationDelegate = coordinator
        replacementWebView.uiDelegate = coordinator
#if os(iOS)
        replacementWebView.scrollView.delegate = coordinator
#endif
        coordinator.installScriptCallerBinding(
            for: replacementWebView,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        XCTAssertNotNil(coordinator.javaScriptBindingToken(for: replacementWebView))
        navigator.nativeLookupHitTesting.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "replacement-segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])

        coordinator.tearDownBindingsForDetachedWebView(detachedWebView)

        XCTAssertTrue(navigator.webView === replacementWebView)
        XCTAssertNotNil(coordinator.javaScriptBindingToken(for: replacementWebView))
        XCTAssertEqual(navigator.nativeLookupHitTesting.targetCount, 1)
        XCTAssertTrue(replacementWebView.navigationDelegate === coordinator)
        XCTAssertTrue(replacementWebView.uiDelegate === coordinator)
        XCTAssertNotNil(replacementWebView.onDidMoveToWindow)
#if os(iOS)
        XCTAssertTrue(replacementWebView.scrollView.delegate === coordinator)
#endif
        XCTAssertNil(detachedWebView.navigationDelegate)
        XCTAssertNil(detachedWebView.uiDelegate)
        XCTAssertNil(detachedWebView.onDidMoveToWindow)
#if os(iOS)
        XCTAssertNil(detachedWebView.scrollView.delegate)
#endif
    }

#if os(iOS)
    func testSnapshotBoundsAdjustmentCancellationPreventsStaleRestoreAfterReuse() throws {
        let sourceWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 10, height: 20),
            configuration: WKWebViewConfiguration()
        )
        let controller = WebViewController(webView: sourceWebView)
        let originalBounds = CGRect(x: 0, y: 0, width: 10, height: 20)
        sourceWebView.bounds = originalBounds

        let firstGeneration = try XCTUnwrap(
            controller.beginSnapshotBoundsAdjustmentIfNeeded(
                for: sourceWebView,
                targetSize: CGSize(width: 320, height: 480),
                shouldAdjust: true
            )
        )
        XCTAssertEqual(sourceWebView.bounds.size, CGSize(width: 320, height: 480))

        controller.cancelPendingSnapshotBoundsAdjustment()
        XCTAssertEqual(sourceWebView.bounds, originalBounds)

        let secondGeneration = try XCTUnwrap(
            controller.beginSnapshotBoundsAdjustmentIfNeeded(
                for: sourceWebView,
                targetSize: CGSize(width: 640, height: 960),
                shouldAdjust: true
            )
        )
        controller.finishSnapshotBoundsAdjustment(firstGeneration, for: sourceWebView)
        XCTAssertEqual(sourceWebView.bounds.size, CGSize(width: 640, height: 960))

        controller.finishSnapshotBoundsAdjustment(secondGeneration, for: sourceWebView)
        XCTAssertEqual(sourceWebView.bounds, originalBounds)

        let nonOwningGeneration = try XCTUnwrap(
            controller.beginSnapshotBoundsAdjustmentIfNeeded(
                for: sourceWebView,
                targetSize: CGSize(width: 700, height: 1000),
                shouldAdjust: true
            )
        )
        let nonOwningBounds = sourceWebView.bounds
        controller.finishSnapshotBoundsAdjustment(
            nonOwningGeneration,
            for: sourceWebView,
            ownerMayRestore: false
        )
        XCTAssertEqual(
            sourceWebView.bounds,
            nonOwningBounds,
            "A snapshot completion that lost its unload owner must not restore layout state"
        )
        sourceWebView.bounds = originalBounds

        _ = try XCTUnwrap(
            controller.beginSnapshotBoundsAdjustmentIfNeeded(
                for: sourceWebView,
                targetSize: CGSize(width: 800, height: 1200),
                shouldAdjust: true
            )
        )
        let replacementBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        sourceWebView.bounds = replacementBounds
        controller.cancelPendingSnapshotBoundsAdjustment()
        XCTAssertEqual(sourceWebView.bounds, replacementBounds)

        let finalGeneration = try XCTUnwrap(
            controller.beginSnapshotBoundsAdjustmentIfNeeded(
                for: sourceWebView,
                targetSize: CGSize(width: 900, height: 1400),
                shouldAdjust: true
            )
        )
        let relaidOutBounds = CGRect(x: 0, y: 0, width: 430, height: 932)
        sourceWebView.bounds = relaidOutBounds
        controller.finishSnapshotBoundsAdjustment(finalGeneration, for: sourceWebView)
        XCTAssertEqual(sourceWebView.bounds, relaidOutBounds)
    }

    func testDismantlingAlreadyUnloadedControllerDoesNotTearDownReusedSharedNavigatorWebView() {
        let navigator = WebViewNavigator()
        let outgoingModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let outgoingCoordinator = outgoingModel.makeCoordinatorForTesting()
        let replacementCaller = WebViewScriptCaller()
        let replacementModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: replacementCaller
        )
        let replacementCoordinator = replacementModel.makeCoordinatorForTesting()
        let reusedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let outgoingController = WebViewController(webView: reusedWebView)
        outgoingController.isWebViewUnloaded = true

        replacementCoordinator.setWebView(reusedWebView)
        reusedWebView.navigationDelegate = replacementCoordinator
        reusedWebView.uiDelegate = replacementCoordinator
        reusedWebView.scrollView.delegate = replacementCoordinator
        replacementCoordinator.installScriptCallerBinding(
            for: reusedWebView,
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )

        WebView.dismantleUIViewController(
            outgoingController,
            coordinator: outgoingCoordinator
        )

        XCTAssertTrue(navigator.webView === reusedWebView)
        XCTAssertTrue(reusedWebView.navigationDelegate === replacementCoordinator)
        XCTAssertTrue(reusedWebView.uiDelegate === replacementCoordinator)
        XCTAssertTrue(reusedWebView.scrollView.delegate === replacementCoordinator)
        XCTAssertNotNil(replacementCoordinator.javaScriptBindingToken(for: reusedWebView))
    }
#endif



#if os(iOS)
    func testDetachedScrollCallbacksCannotMutateCurrentScrollState() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let currentWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let detachedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(currentWebView)
        coordinator.lastContentOffset = CGPoint(x: 11, y: 12)
        coordinator.accumulatedScrollOffset = 37
        detachedWebView.scrollView.contentOffset = CGPoint(x: 50, y: 60)

        coordinator.scrollViewWillBeginDragging(detachedWebView.scrollView)
        coordinator.scrollViewDidScroll(detachedWebView.scrollView)
        coordinator.scrollViewDidEndDragging(
            detachedWebView.scrollView,
            willDecelerate: false
        )
        coordinator.scrollViewDidEndDecelerating(detachedWebView.scrollView)

        XCTAssertEqual(coordinator.lastContentOffset, CGPoint(x: 11, y: 12))
        XCTAssertEqual(coordinator.accumulatedScrollOffset, 37)
        XCTAssertTrue(navigator.webView === currentWebView)
    }
#endif

    func testCoordinatorTeardownReleasesExactWebViewDelegates() {
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        coordinator.setWebView(mountedWebView)
        mountedWebView.navigationDelegate = coordinator
        mountedWebView.uiDelegate = coordinator
#if os(iOS)
        mountedWebView.scrollView.delegate = coordinator
#endif
        navigator.nativeLookupHitTesting.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "mounted-segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])

        coordinator.tearDownBindingsForDetachedWebView(mountedWebView)

        XCTAssertNil(mountedWebView.navigationDelegate)
        XCTAssertNil(mountedWebView.uiDelegate)
        XCTAssertEqual(navigator.nativeLookupHitTesting.targetCount, 0)
        XCTAssertNil(mountedWebView.onDidMoveToWindow)
#if os(iOS)
        XCTAssertNil(mountedWebView.scrollView.delegate)
#endif
        XCTAssertNil(navigator.webView)
    }

    func testRealWebViewHostSynchronizesOnlyAfterDelayedBindingAndStopsAfterTeardown() async throws {
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            navigator: navigator,
            state: .constant(.empty),
            scriptCaller: caller
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let mountedWebView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: WKWebViewConfiguration()
        )
#if os(macOS)
        let host = WebViewHostNSView(webView: mountedWebView)
        XCTAssertTrue(mountedWebView.superview === host)
#elseif os(iOS)
        let host = WebViewController(webView: mountedWebView)
        host.loadViewIfNeeded()
        XCTAssertTrue(mountedWebView.superview === host.view)
#endif
        let evaluations = JavaScriptEvaluationRecorder()
        var unboundAttempts = [WebViewScriptCaller.UnboundEvaluationAttempt]()
        caller.onUnboundEvaluation = { attempt in
            unboundAttempts.append(attempt)
        }

        let readinessDrivenSynchronization = Task { @MainActor in
            while !caller.hasAsyncCaller {
                await Task.yield()
            }
            guard caller.canEvaluateJavaScript else { return }
            _ = try await caller.evaluateJavaScript("synchronize-reader-dom")
        }

        await Task.yield()
        let scriptsBeforeBinding = await evaluations.recordedScripts()
        XCTAssertEqual(scriptsBeforeBinding, [])
        XCTAssertEqual(unboundAttempts, [])

        coordinator.installScriptCallerBinding(
            for: mountedWebView,
            asyncCaller: { script, _, _, _ in
                await evaluations.record(script)
                return WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { CGPoint(x: 7, y: 8) }
        )

        try await readinessDrivenSynchronization.value
        let scriptsAfterBinding = await evaluations.recordedScripts()
        XCTAssertEqual(scriptsAfterBinding, ["synchronize-reader-dom"])
        XCTAssertEqual(unboundAttempts, [])
        XCTAssertEqual(caller.coordinateOriginInWindow, CGPoint(x: 7, y: 8))

        coordinator.tearDownBindingsForDetachedWebView(mountedWebView)
        XCTAssertNil(caller.coordinateOriginInWindow)
        mountedWebView.removeFromSuperview()
        await Task.yield()

        if caller.canEvaluateJavaScript {
            _ = try await caller.evaluateJavaScript("must-not-run-after-teardown")
        }
        let scriptsAfterTeardown = await evaluations.recordedScripts()
        XCTAssertEqual(scriptsAfterTeardown, ["synchronize-reader-dom"])
        XCTAssertEqual(unboundAttempts, [])
    }


    func testMultiTargetEvaluationCanStopAfterAcceptedResult() async throws {
        let caller = WebViewScriptCaller()
        let state = JavaScriptContinuationState(shouldContinue: true)
        caller.asyncCaller = { _, _, _, _ in
            await MainActor.run {
                state.evaluationCount += 1
            }
            return WebViewScriptCaller.JavaScriptEvaluationResult(["opened": true])
        }

        let results = try await caller.evaluateJavaScriptInMultiTargetFrames(
            "navigation transaction",
            propagatesFrameErrors: true,
            continueWhile: { state.shouldContinue },
            stopAfterResult: { result in
                state.stopEvaluationCount += 1
                return (result as? [String: Any])?["opened"] as? Bool == true
            }
        )

        XCTAssertEqual(state.evaluationCount, 1)
        XCTAssertEqual(state.stopEvaluationCount, 1)
        XCTAssertEqual((results.first as? [String: Any])?["opened"] as? Bool, true)
    }

    func testMultiTargetEvaluationStopsWhenContinuationIsSuperseded() async throws {
        let caller = WebViewScriptCaller()
        let state = JavaScriptContinuationState(shouldContinue: true)
        caller.asyncCaller = { _, _, _, _ in
            await MainActor.run {
                state.evaluationCount += 1
                state.shouldContinue = false
            }
            return WebViewScriptCaller.JavaScriptEvaluationResult("main")
        }

        do {
            _ = try await caller.evaluateJavaScriptInMultiTargetFrames(
                "navigation transaction",
                propagatesFrameErrors: true,
                continueWhile: { state.shouldContinue }
            )
            XCTFail("Expected superseded multi-target evaluation to stop")
        } catch is CancellationError {
            // Expected: the main result cannot authorize later frame evaluation.
        }

        XCTAssertEqual(state.evaluationCount, 1)
    }

    func testMultiTargetEvaluationDoesNotStartWhenContinuationIsAlreadySuperseded() async throws {
        let caller = WebViewScriptCaller()
        let state = JavaScriptContinuationState(shouldContinue: false)
        caller.asyncCaller = { _, _, _, _ in
            await MainActor.run {
                state.evaluationCount += 1
            }
            return WebViewScriptCaller.JavaScriptEvaluationResult("unexpected")
        }

        do {
            _ = try await caller.evaluateJavaScriptInMultiTargetFrames(
                "navigation transaction",
                propagatesFrameErrors: true,
                continueWhile: { state.shouldContinue }
            )
            XCTFail("Expected superseded multi-target evaluation not to start")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(state.evaluationCount, 0)
    }

    func testUnexpectedUnboundEvaluationsInvokeDiagnosticHook() async {
        let caller = WebViewScriptCaller()
        var attempts = [WebViewScriptCaller.UnboundEvaluationAttempt]()
        caller.onUnboundEvaluation = { attempt in
            attempts.append(attempt)
        }

        do {
            _ = try await caller.evaluateJavaScript("unexpected-single")
            XCTFail("Expected an unbound evaluation to throw")
        } catch {
            // The diagnostic attempt below is the behavior under test.
        }

        do {
            _ = try await caller.evaluateJavaScriptInMultiTargetFrames("unexpected-multi")
            XCTFail("Expected an unbound multi-frame evaluation to throw")
        } catch {
            // The diagnostic attempt below is the behavior under test.
        }

        XCTAssertEqual(
            attempts,
            [
                .init(
                    callerID: caller.id,
                    operation: .evaluateJavaScript,
                    script: "unexpected-single"
                ),
                .init(
                    callerID: caller.id,
                    operation: .evaluateJavaScriptInMultiTargetFrames,
                    script: "unexpected-multi"
                )
            ]
        )
    }

    func testNativeLookupHitCarriesThePublishedBindingToken() throws {
        let caller = WebViewScriptCaller()
        caller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { _, _, _, _ in
                WebViewScriptCaller.JavaScriptEvaluationResult(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { .zero }
        )
        let bindingToken = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let target = WebViewNativeLookupHitTarget(
            elementID: "term",
            rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
            javaScriptBindingToken: bindingToken
        )
        let store = WebViewNativeLookupHitTestStore()
        var receivedToken: WebViewScriptCaller.JavaScriptBindingToken?
        store.onHit = { receivedToken = $0.javaScriptBindingToken }

        store.updateTargets([target])
        XCTAssertTrue(store.handleTap(at: CGPoint(x: 10, y: 10)))
        XCTAssertEqual(receivedToken, bindingToken)
    }
}
