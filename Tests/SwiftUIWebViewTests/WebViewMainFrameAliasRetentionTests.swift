import Foundation
import WebKit
import XCTest
@testable import SwiftUIWebView

private final class MainAliasProbe: NSObject, WKScriptMessageHandler {
    var onMessage: ((WKScriptMessage) -> Void)?
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) { onMessage?(message) }
}

@MainActor
final class WebViewMainFrameAliasRetentionTests: XCTestCase {
    private func frames() async throws -> (WKWebView, WKFrameInfo, WKFrameInfo) {
        let shared = try await WebViewSharedFrameFixture.frames(in: self)
        return (shared.view, shared.main, shared.first)
    }

    func testReplacingOneOfTwoMainAliasesPreservesMainFallback() async throws {
        let (view, main, child) = try await frames()
        defer { withExtendedLifetime(view) {} }
        let caller = WebViewScriptCaller()
        caller.addMultiTargetFrame(main, uuid: "main-a", canonicalURL: URL(string: "ebook://book/a"))
        caller.addMultiTargetFrame(main, uuid: "main-b", canonicalURL: URL(string: "ebook://book/b"))
        XCTAssertTrue(caller.mainFrameInfo === main)
        caller.addMultiTargetFrame(child, uuid: "main-a", canonicalURL: URL(string: "ebook://book/child"))
        XCTAssertTrue(caller.mainFrameInfo === main)
        XCTAssertTrue(caller.frame(for: nil) === main)
        XCTAssertTrue(caller.frame(forUUID: "main-b") === main)
    }

    func testReplacingFinalMainAliasClearsFallback() async throws {
        let (view, main, child) = try await frames()
        defer { withExtendedLifetime(view) {} }
        let caller = WebViewScriptCaller()
        caller.addMultiTargetFrame(main, uuid: "main-a")
        caller.addMultiTargetFrame(main, uuid: "main-b")
        caller.addMultiTargetFrame(child, uuid: "main-a")
        XCTAssertTrue(caller.mainFrameInfo === main)
        caller.addMultiTargetFrame(child, uuid: "main-b")
        XCTAssertNil(caller.mainFrameInfo)
    }

    func testRemoveAllStillClearsAliasedMainFallback() async throws {
        let (view, main, _) = try await frames()
        defer { withExtendedLifetime(view) {} }
        let caller = WebViewScriptCaller()
        caller.addMultiTargetFrame(main, uuid: "main-a")
        caller.addMultiTargetFrame(main, uuid: "main-b")
        caller.removeAllMultiTargetFrames()
        XCTAssertNil(caller.mainFrameInfo)
        XCTAssertNil(caller.frame(forUUID: "main-a"))
        XCTAssertNil(caller.frame(forUUID: "main-b"))
    }
}
