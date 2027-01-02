import XCTest
import WebKit
@testable import SwiftUIWebView

@MainActor
final class WebViewMainFrameDocumentsTests: XCTestCase {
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

    func testExplicitNavigationActionAllowPreservesMainFrameDocumentMetadata() async throws {
        final class StaticHTMLSchemeHandler: NSObject, WKURLSchemeHandler {
            func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
                guard let url = urlSchemeTask.request.url else { return }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html; charset=utf-8"]
                )!
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(Data("<!doctype html><html><body>allowed</body></html>".utf8))
                urlSchemeTask.didFinish()
            }
            func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
        }

        let targetURL = try XCTUnwrap(URL(string: "w4test://example.org/doc.html"))
        let committedExpectation = expectation(description: "Main frame commit event received")
        var committedEvent: WebViewMainFrameEvent?
        let model = WebView(
            navigator: WebViewNavigator(),
            state: .constant(.empty),
            scriptCaller: WebViewScriptCaller(),
            onMainFrameDocument: { event, _ in
                if case .committed = event {
                    committedEvent = event
                    committedExpectation.fulfill()
                }
            },
            onNavigationAction: { _ in .allow }
        )
        let coordinator = model.makeCoordinatorForTesting()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(StaticHTMLSchemeHandler(), forURLScheme: "w4test")
        let webView = EnhancedWKWebView(frame: .zero, configuration: configuration)
        coordinator.scheduleWebViewBinding(webView, paginationReason: "test.explicit-allow")
        webView.navigationDelegate = coordinator
        defer {
            coordinator.tearDownBindingsForDetachedWebView(webView)
            webView.navigationDelegate = nil
        }

        webView.load(URLRequest(url: targetURL))
        await fulfillment(of: [committedExpectation], timeout: 5)

        guard case let .committed(_, url, request, _, mimeType, httpStatus) = committedEvent else {
            return XCTFail("Expected .committed event, got \(String(describing: committedEvent))")
        }
        XCTAssertEqual(url, targetURL)
        XCTAssertEqual(request?.url, targetURL)
        XCTAssertEqual(mimeType, "text/html")
        // WebKit converts HTTPURLResponse returned from a custom WKURLSchemeHandler
        // into a plain URLResponse, so httpStatus is nil on non-http(s) schemes.
        XCTAssertNil(httpStatus)

        let httpURL = try XCTUnwrap(URL(string: "https://example.org/doc.html"))
        let navigation = NSObject()
        var documents = WebViewMainFrameDocuments()
        documents.allow(URLRequest(url: httpURL), type: .other, navigation: navigation)
        documents.start(navigation)
        let httpResponse = try XCTUnwrap(HTTPURLResponse(
            url: httpURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        ))
        documents.respond(httpResponse, navigation: navigation)
        guard case let .committed(_, directURL, directRequest, _, directMimeType, directHTTPStatus) =
                documents.commit(navigation, url: httpURL, item: nil) else {
            return XCTFail("Expected .committed event from WebViewMainFrameDocuments")
        }
        XCTAssertEqual(directURL, httpURL)
        XCTAssertEqual(directRequest?.url, httpURL)
        XCTAssertEqual(directMimeType, "text/html")
        XCTAssertEqual(directHTTPStatus, 200)
    }

    func testLegacyFragmentAddChangeAndStripDoNotConsumeReload() throws {
        let plain = try XCTUnwrap(URL(string: "https://example.org/article"))
        let fragA = try XCTUnwrap(URL(string: "https://example.org/article#a"))
        let fragB = try XCTUnwrap(URL(string: "https://example.org/article#b"))
        let cases: [(from: URL, to: URL, type: WKNavigationType)] = [
            (plain, fragA, .linkActivated),
            (plain, fragA, .other),
            (fragA, fragB, .other),
            (fragA, plain, .linkActivated),
            (fragA, plain, .other),
        ]
        for (from, to, navType) in cases {
            var documents = WebViewMainFrameDocuments()
            documents.allow(URLRequest(url: to), type: navType, navigation: nil, currentURL: from)
            documents.beginPolicy()
            let reloadNav = NSObject()
            documents.allow(URLRequest(url: to), type: .reload, navigation: nil, currentURL: to)
            documents.start(reloadNav)
            documents.respond(URLResponse(url: to, mimeType: "text/html",
                                          expectedContentLength: 4, textEncodingName: "utf-8"),
                              navigation: nil)
            guard case let .committed(_, _, req, type, mime, _) = documents.commit(reloadNav, url: to, item: nil)
            else { return XCTFail("Missing commit for \(from) -> \(to)") }
            XCTAssertEqual(req?.url, to, "\(from) -> \(to) (\(navType.rawValue))")
            XCTAssertEqual(type, .reload, "\(from) -> \(to) (\(navType.rawValue))")
            XCTAssertEqual(mime, "text/html", "\(from) -> \(to) (\(navType.rawValue))")
        }

        // Same-URL navigation on a fragment URL is a real load, not skipped.
        var documents = WebViewMainFrameDocuments()
        let nav = NSObject()
        documents.allow(URLRequest(url: fragA), type: .reload, navigation: nil, currentURL: fragA)
        documents.start(nav)
        documents.respond(URLResponse(url: fragA, mimeType: "text/html",
                                      expectedContentLength: 4, textEncodingName: "utf-8"),
                          navigation: nil)
        guard case let .committed(_, _, req, type, mime, _) = documents.commit(nav, url: fragA, item: nil)
        else { return XCTFail("Missing commit for same-URL fragment reload") }
        XCTAssertEqual(req?.url, fragA)
        XCTAssertEqual(type, .reload)
        XCTAssertEqual(mime, "text/html")
    }
}
