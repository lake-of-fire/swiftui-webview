import XCTest
import WebKit
@testable import SwiftUIWebView

@MainActor
private final class TrustedUserActionMessageRecorder: NSObject,
    WKScriptMessageHandler {
    private(set) var bodies = [Any]()

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        bodies.append(message.body)
    }
}

@MainActor
final class WebViewTrustedUserActionTests: XCTestCase {
    private let document = WebViewTrustedUserActionAdmissionStore.DocumentIdentity(
        webViewID: ObjectIdentifier(NSObject()),
        generation: 7
    )
    private let frame = WebViewTrustedUserActionFrameIdentity(
        isMainFrame: true,
        requestURL: "https://example.com/article",
        mainDocumentURL: "https://example.com/article",
        securityOrigin: "https|example.com|0"
    )

    func testAdmissionIsOneShotAndActionBound() {
        let store = WebViewTrustedUserActionAdmissionStore()
        XCTAssertTrue(store.admit(
            action: "markSectionAsRead",
            scope: "section-1",
            document: document,
            frame: frame,
            now: 10
        ))
        XCTAssertNil(store.consume(
            action: "startOver",
            document: document,
            frame: frame,
            now: 10.1
        ))
        XCTAssertEqual(store.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 10.1
        ), WebViewTrustedUserAction(
            action: "markSectionAsRead",
            scope: "section-1"
        ))
        XCTAssertNil(store.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 10.2
        ))
    }

    func testAdmissionDoesNotCrossDocumentFrameOrExpiry() {
        let store = WebViewTrustedUserActionAdmissionStore()
        XCTAssertTrue(store.admit(
            action: "showOriginal",
            scope: nil,
            document: document,
            frame: frame,
            now: 20
        ))
        XCTAssertNil(store.consume(
            action: "showOriginal",
            document: .init(
                webViewID: document.webViewID,
                generation: document.generation + 1
            ),
            frame: frame,
            now: 20.1
        ))
        XCTAssertNil(store.consume(
            action: "showOriginal",
            document: document,
            frame: .init(
                isMainFrame: false,
                requestURL: frame.requestURL,
                mainDocumentURL: frame.mainDocumentURL,
                securityOrigin: frame.securityOrigin
            ),
            now: 20.1
        ))
        XCTAssertNil(store.consume(
            action: "showOriginal",
            document: document,
            frame: frame,
            now: 20 + WebViewTrustedUserActionAdmissionStore.lifetime + 0.1
        ))
    }

    func testBrokerAdmissionSpendsOriginalClickLifetime() {
        let store = WebViewTrustedUserActionAdmissionStore()
        let observedAt = 100_000.0
        let encodedScope = WebViewTrustedUserActionAdmissionStore
            .brokerScopePrefix + "100000:section-1"
        XCTAssertTrue(store.admit(
            action: "markSectionAsRead",
            scope: encodedScope,
            document: document,
            frame: frame,
            now: 50,
            wallClockNowUnixMilliseconds: 101_000
        ))
        let action = store.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 50.49
        )
        XCTAssertEqual(action?.scope, "section-1")
        XCTAssertEqual(action?.observedAtUnixMilliseconds, observedAt)

        let expiringStore = WebViewTrustedUserActionAdmissionStore()
        XCTAssertTrue(expiringStore.admit(
            action: "markSectionAsRead",
            scope: encodedScope,
            document: document,
            frame: frame,
            now: 60,
            wallClockNowUnixMilliseconds: 101_000
        ))
        XCTAssertNil(expiringStore.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 60.51
        ))
    }

    func testBrokerAdmissionRejectsAlreadyExpiredInitialDelivery() {
        let store = WebViewTrustedUserActionAdmissionStore()
        let encodedScope = WebViewTrustedUserActionAdmissionStore
            .brokerScopePrefix + "100000:-"
        XCTAssertFalse(store.admit(
            action: "startOver",
            scope: encodedScope,
            document: document,
            frame: frame,
            now: 70,
            wallClockNowUnixMilliseconds: 101_501
        ))
        XCTAssertNil(store.consume(
            action: "startOver",
            document: document,
            frame: frame,
            now: 70
        ))
    }

    func testBrokerAdmissionRejectsImplausibleFutureTimestampAndMalformedEnvelope() {
        let store = WebViewTrustedUserActionAdmissionStore()
        let future = WebViewTrustedUserActionAdmissionStore
            .brokerScopePrefix + "106000:-"
        XCTAssertFalse(store.admit(
            action: "startOver",
            scope: future,
            document: document,
            frame: frame,
            now: 80,
            wallClockNowUnixMilliseconds: 100_000
        ))
        let malformed = WebViewTrustedUserActionAdmissionStore
            .brokerScopePrefix + "not-a-time:section-1"
        XCTAssertFalse(store.admit(
            action: "markSectionAsRead",
            scope: malformed,
            document: document,
            frame: frame,
            now: 80,
            wallClockNowUnixMilliseconds: 100_000
        ))
    }

    func testInvalidationRemovesAllAdmissions() {
        let store = WebViewTrustedUserActionAdmissionStore()
        XCTAssertTrue(store.admit(
            action: "startOver",
            scope: nil,
            document: document,
            frame: frame,
            now: 30
        ))
        store.invalidateAll()
        XCTAssertNil(store.consume(
            action: "startOver",
            document: document,
            frame: frame,
            now: 30.1
        ))
    }

    func testNativeBatchCreatesExactOneShotAdmissionsAndRevokesRemainder() {
        let store = WebViewTrustedUserActionAdmissionStore()
        let ids = store.admitNativeBatch(
            action: "markSectionAsRead",
            count: 2,
            document: document,
            frame: frame,
            now: 40
        )
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(store.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 40.1
        )?.source, .nativeAuthorizedOperation)
        store.revoke(ids)
        XCTAssertNil(store.consume(
            action: "markSectionAsRead",
            document: document,
            frame: frame,
            now: 40.1
        ))
    }

    func testPageWorldCannotMintAdmissionByAddingAuthorizationAttributes()
        async throws {
        let recorder = TrustedUserActionMessageRecorder()
        let contentController = WKUserContentController()
        var brokerScript = WebViewTrustedUserActionBroker.userScript
        contentController.addUserScript(
            brokerScript.webKitUserScript
        )
        contentController.add(
            recorder,
            contentWorld: WebViewTrustedUserActionBroker.world,
            name: WebViewTrustedUserActionBroker.handlerName
        )
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString(
            """
            <!doctype html><html><body>
              <button id="attack"
                data-manabi-trusted-action="startOver">Unrelated</button>
              <button id="synthetic" class="mnb-start-over-button">
                Synthetic
              </button>
              <script>
                document.getElementById('attack').click();
                document.getElementById('synthetic').click();
                try {
                  window.webkit.messageHandlers
                    .swiftUIWebViewTrustedUserAction.postMessage({
                      action: 'startOver'
                    });
                } catch (_error) {}
              </script>
            </body></html>
            """,
            baseURL: URL(string: "https://example.com/article")
        )
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(recorder.bodies.isEmpty)
        _ = webView
    }

    func testBookEndcapActionAdmissionIsOneShotAndRejectsSyntheticClicks()
        async throws {
        let store = WebViewTrustedUserActionAdmissionStore()
        XCTAssertTrue(store.admit(
            action: "ebookFinishBookRequest",
            scope: nil,
            document: document,
            frame: frame,
            now: 90
        ))
        XCTAssertTrue(store.admit(
            action: "ebookBookAction",
            scope: nil,
            document: document,
            frame: frame,
            now: 90
        ))
        XCTAssertEqual(
            store.consume(
                action: "ebookFinishBookRequest",
                document: document,
                frame: frame,
                now: 90.1
            )?.action,
            "ebookFinishBookRequest"
        )
        XCTAssertNil(store.consume(
            action: "ebookFinishBookRequest",
            document: document,
            frame: frame,
            now: 90.2
        ))
        XCTAssertEqual(
            store.consume(
                action: "ebookBookAction",
                document: document,
                frame: frame,
                now: 90.2
            )?.action,
            "ebookBookAction"
        )

        let recorder = TrustedUserActionMessageRecorder()
        let contentController = WKUserContentController()
        var brokerScript = WebViewTrustedUserActionBroker.userScript
        contentController.addUserScript(brokerScript.webKitUserScript)
        contentController.add(
            recorder,
            contentWorld: WebViewTrustedUserActionBroker.world,
            name: WebViewTrustedUserActionBroker.handlerName
        )
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString(
            """
            <!doctype html><html><body>
              <button id="endcap" class="manabi-book-endcap-action">
                Finish Book
              </button>
              <script>
                document.getElementById('endcap').click();
              </script>
            </body></html>
            """,
            baseURL: URL(string: "ebook://ebook/load/book.epub")
        )
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(recorder.bodies.isEmpty)
        _ = webView
    }
}
