import CoreGraphics
import JavaScriptCore
import WebKit
import XCTest
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import SwiftUIWebView

final class WebViewNavigationScrollDocumentTests: XCTestCase {
    @MainActor
    func testPageTurnSurfaceRequiresItsOriginalWindowAndSize() throws {
        let frame = CGRect(x: 0, y: 0, width: 400, height: 500)
        let webView = WKWebView(frame: frame)
        XCTAssertNil(EBookPageTurnSurface(webView))
#if os(iOS)
        let firstWindow = UIWindow(frame: frame)
        let secondWindow = UIWindow(frame: frame)
        firstWindow.addSubview(webView)
#else
        let firstWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let secondWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        firstWindow.contentView?.addSubview(webView)
#endif
        try withExtendedLifetime(firstWindow) {
            let origin = try XCTUnwrap(EBookPageTurnSurface(webView))
            XCTAssertTrue(origin.matches(webView))
            webView.frame.size.width -= 1
            XCTAssertFalse(origin.matches(webView))
            webView.frame = frame
            XCTAssertTrue(origin.matches(webView))
            webView.removeFromSuperview()
            XCTAssertFalse(origin.matches(webView))
#if os(iOS)
            secondWindow.addSubview(webView)
#else
            secondWindow.contentView?.addSubview(webView)
#endif
            XCTAssertFalse(origin.matches(webView))
            XCTAssertTrue(EBookPageTurnSurface(webView)?.matches(webView) == true)
        }
    }

    func testIncomingPageMovesFromTheExposedEdgeInBothDirections() {
        for target in [CGFloat(-1), CGFloat(1)] {
            let start = EBookPageTurnMotion.incomingTranslation(offset: 0, target: target, width: 400)
            let middle = EBookPageTurnMotion.incomingTranslation(offset: target / 2, target: target, width: 400)
            XCTAssertEqual(start, -target * 140, accuracy: 0.001)
            XCTAssertEqual(middle, start / 2, accuracy: 0.001)
            XCTAssertEqual(EBookPageTurnMotion.incomingTranslation(offset: target, target: target, width: 400), 0)
        }
    }

    func testBottomTapMustStartAfterLastSlideAndOutsideActiveSlide() {
        var gate = EBookPageTurnTouchGate()
        XCTAssertTrue(gate.allows(startedAt: 10))
        gate.begin()
        XCTAssertFalse(gate.allows(startedAt: 10))
        gate.end(at: 10.1)
        XCTAssertFalse(gate.allows(startedAt: 10.01))
        XCTAssertFalse(gate.allows(startedAt: 10.1))
        gate.end(at: 10.2)
        XCTAssertTrue(gate.allows(startedAt: 10.101))
        gate.begin()
        gate.end(at: 10.4)
        XCTAssertFalse(gate.allows(startedAt: 10.3))
        XCTAssertTrue(gate.allows(startedAt: 10.401))
    }

    func testPageTurnDefaultsRespectInstantAndRecoverUnsupportedValues() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(EBookPageTurnStyle.current(in: defaults), .slide)
        defaults.set("instant", forKey: EBookPageTurnStyle.storageKey)
        XCTAssertEqual(EBookPageTurnStyle.current(in: defaults), .instant)
        defaults.set("unknown", forKey: EBookPageTurnStyle.storageKey)
        XCTAssertEqual(EBookPageTurnStyle.current(in: defaults), .slide)
    }

#if DEBUG && os(iOS)
    func testCornerSteeringAndReversal() {
        let size = CGSize(width: 390, height: 844)
        func fold(_ y: CGFloat, _ current: CGFloat, _ amount: Double = 0.45) -> CurlFold {
            CurlFold(size: size, amount: amount, startY: y, currentY: current)
        }
        let top = fold(12, 12), bottom = fold(832, 832), middle = fold(422, 422)
        XCTAssertLessThan(top.normal.y, 0)
        XCTAssertEqual(top.normal.y, -bottom.normal.y, accuracy: 0.0001)
        XCTAssertEqual(middle.normal.y, 0)
        XCTAssertLessThan(top.radius, middle.radius)
        XCTAssertNotEqual(top.normal.y, fold(12, 86).normal.y)
        XCTAssertGreaterThan(fold(12, 12, 0.2).tangent, top.tangent)
        XCTAssertEqual(fold(12, 12).tangent, top.tangent)
    }

    func testIncomingCornerAndVerticalSteering() {
        let size = CGSize(width: 390, height: 844)
        for incoming in [false, true] {
            func fold(_ y: CGFloat, _ current: CGFloat) -> CurlFold {
                CurlFold(size: size, amount: 0.5, startY: y, currentY: current, incoming: incoming)
            }
            // Intersect the cylindrical silhouette with each horizontal edge.
            // The incoming material occupies the other side of the silhouette.
            func topLead(_ f: CurlFold) -> Float {
                let top = (f.tangent + f.radius) / f.normal.x
                let bottom = (f.tangent + f.radius - 844 * f.normal.y) / f.normal.x
                return incoming ? top - bottom : bottom - top
            }
            XCTAssertGreaterThan(topLead(fold(12, 12)), 0)
            XCTAssertLessThan(topLead(fold(832, 832)), 0)
            // Project a material point beyond the cylinder onto the back plane.
            // Horizontal mirroring for RTL leaves its vertical coordinate intact.
            func projectedY(_ f: CurlFold) -> Float {
                let distance = 390 * f.normal.x + 422 * f.normal.y - f.tangent
                XCTAssertGreaterThan(distance, Float.pi * f.radius)
                return 422 - (2 * distance - Float.pi * f.radius) * f.normal.y
            }
            XCTAssertGreaterThan(projectedY(fold(422, 512)), 422)
            XCTAssertLessThan(projectedY(fold(422, 332)), 422)
        }
    }

#endif

    func testSameWebViewSuccessorRejectsOldAndMissingStampsAcrossChannels() {
        let webView = NSObject()
        let host = ObjectIdentifier(webView)
        let first = WebViewDocumentCallbackContext(webViewID: host, generation: 1)
        let successor = WebViewDocumentCallbackContext(webViewID: host, generation: 2)
        let oldStamp = WebViewNavigationScrollDocument(context: first, sequence: 15)
        let currentStamp = WebViewNavigationScrollDocument(context: successor, sequence: 16)
        let messages: [(String, [String: Any])] = [
            ("ebookNavigationVisibility", ["source": "nonEBookDocumentScroll"]),
            ("ebookSlideController", ["action": "stateReady"]),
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
        context.evaluateScript("""
        const ownershipEvents = [];
        const document = { dispatchEvent(event) { ownershipEvents.push(event.type); } };
        class Event { constructor(type) { this.type = type; } }
        """)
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
        XCTAssertEqual(context.evaluateScript("ownershipEvents.join(',')")?.toString(),
                       "swiftUIWebViewNavigationScrollDocumentChanged,swiftUIWebViewNavigationScrollDocumentChanged")
    }
}
