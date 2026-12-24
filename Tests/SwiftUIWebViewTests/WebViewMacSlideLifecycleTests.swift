#if os(macOS) && DEBUG
import AppKit
import QuartzCore
import WebKit
import XCTest
@testable import SwiftUIWebView

final class WebViewMacSlideLifecycleTests: XCTestCase {
    @MainActor
    private final class MacSlideHost: EBookNativeSlideHost {
        let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let isWebViewUnloaded = false
        let hasSnapshotOverlay = false
        func cancelNativeLookupForSlidePageTurn() {}
        func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink? { nil }
    }

    @MainActor
    func testMacHideNotificationInterruptsInputDuringProtectedCommit() async {
        let center = NotificationCenter()
        let host = MacSlideHost()
        let coordinator = EBookNativeSlideCoordinator(
            host: host, overlayView: SlideTransitionOverlayNSView(frame: .zero), notificationCenter: center
        )
        defer { coordinator.teardown() }
        coordinator.seedPendingChainedCommitForTesting(kind: .crossChapter)
        XCTAssertFalse(coordinator.inputInterruptedDuringCommitForTesting)
        center.post(name: NSApplication.didHideNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while !coordinator.inputInterruptedDuringCommitForTesting && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(coordinator.inputInterruptedDuringCommitForTesting)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)
    }
}
#endif
