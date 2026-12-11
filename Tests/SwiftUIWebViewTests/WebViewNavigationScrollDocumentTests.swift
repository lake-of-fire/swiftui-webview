import JavaScriptCore
import XCTest
@testable import SwiftUIWebView

final class WebViewNavigationScrollDocumentTests: XCTestCase {
    func testSameWebViewSuccessorRejectsOldAndMissingStampsOnBothChannels() {
        let webView = NSObject()
        let host = ObjectIdentifier(webView)
        let first = WebViewDocumentCallbackContext(webViewID: host, generation: 1)
        let successor = WebViewDocumentCallbackContext(webViewID: host, generation: 2)
        let oldStamp = WebViewNavigationScrollDocument(context: first, sequence: 15)
        let currentStamp = WebViewNavigationScrollDocument(context: successor, sequence: 16)
        let messages: [(String, [String: Any])] = [
            ("ebookNavigationVisibility", ["source": "nonEBookDocumentScroll"]),
            ("swiftUIWebViewUnhandledTap", [
                "reason": "documentScrollBottom", "hideNavigationDueToScroll": false,
            ]),
        ]

        for (name, body) in messages {
            XCTAssertTrue(WebViewNavigationScrollDocument.requiresSender(name: name, body: body))
            XCTAssertFalse(currentStamp.admits(oldStamp.identifier, isMainFrame: true, current: successor))
            XCTAssertFalse(currentStamp.admits(nil, isMainFrame: true, current: successor))
            XCTAssertFalse(currentStamp.admits(currentStamp.identifier, isMainFrame: false, current: successor))
            XCTAssertFalse(currentStamp.admits(currentStamp.identifier, isMainFrame: true, current: nil))
            XCTAssertTrue(currentStamp.admits(currentStamp.identifier, isMainFrame: true, current: successor))
        }
        XCTAssertFalse(WebViewNavigationScrollDocument.requiresSender(
            name: "swiftUIWebViewUnhandledTap", body: ["reason": "pointerUpBlankTap"]
        ))
        XCTAssertFalse(WebViewNavigationScrollDocument.requiresSender(
            name: "ebookNavigationVisibility", body: ["source": "toolbar.blankTap"]
        ))
    }

    func testLateInstallCannotOverwriteTheNewCommitOnAReusedDOM() throws {
        let context = try XCTUnwrap(JSContext())
        let webView = NSObject()
        let page = WebViewDocumentCallbackContext(webViewID: ObjectIdentifier(webView), generation: 1)
        let oldStamp = WebViewNavigationScrollDocument(context: page, sequence: 15)
        let newStamp = WebViewNavigationScrollDocument(context: page, sequence: 16)
        context.evaluateScript("var document = {};")
        let install = try XCTUnwrap(context.evaluateScript(
            "(identifier) => { " + WebViewNavigationScrollDocument.installJavaScript + " }"
        ))
        install.call(withArguments: [oldStamp.identifier])
        XCTAssertEqual(context.evaluateScript(WebViewNavigationScrollSemantics.scrollDocumentJavaScript)?.toString(),
                       oldStamp.identifier)
        install.call(withArguments: [newStamp.identifier])
        install.call(withArguments: [oldStamp.identifier])
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript(WebViewNavigationScrollSemantics.scrollDocumentJavaScript)?.toString(),
                       newStamp.identifier)
    }
}
