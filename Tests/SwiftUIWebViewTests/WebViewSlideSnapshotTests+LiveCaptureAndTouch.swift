import CoreGraphics
import WebKit
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#if DEBUG
import Metal
#endif
#elseif os(macOS)
import AppKit
#endif
@testable import SwiftUIWebView


#if os(iOS)
extension WebViewSlideSnapshotTests {
    func testRecommendedMaxNeighborSnapshotsAndScaledDirectionalRadii() {
        typealias Buffer = EBookSlideSnapshotRingBuffer<String>

        // macOS always gets full 10-neighbor budget regardless of viewport pixel area.
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 4_000_000_000,
                viewportPixelCount: 8_000_000,
                isMacOS: true
            ),
            10
        )

        // Modern iOS (>= 5.5 GB RAM, iPhone viewport <= 4.5M px) gets full 10-neighbor budget.
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 6_000_000_000,
                viewportPixelCount: 1320 * 2868,
                isMacOS: false
            ),
            10
        )

        // Lower-RAM iOS (< 5.5 GB) caps at 7 neighbors.
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 4_000_000_000,
                viewportPixelCount: 1170 * 2532,
                isMacOS: false
            ),
            7
        )

        // Large-viewport iOS (e.g. 13" iPad Pro > 4.5M px) caps at 7 neighbors even with high RAM.
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 16_000_000_000,
                viewportPixelCount: 2064 * 2752,
                isMacOS: false
            ),
            7
        )

        // Non-finite viewport pixel counts fall back conservatively to the constrained budget on iOS.
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 16_000_000_000,
                viewportPixelCount: .nan,
                isMacOS: false
            ),
            7
        )
        XCTAssertEqual(
            Buffer.recommendedMaxNeighborSnapshots(
                physicalMemoryBytes: 16_000_000_000,
                viewportPixelCount: .infinity,
                isMacOS: false
            ),
            7
        )

        // Scaled directionalRadii for 7-neighbor constrained budget:
        // Sustained: +5 / -2 (and -5 / +2); Single-glance reversal: -3 / +4 (and -4 / +3).
        let constrainedFwd = Buffer.directionalRadii(preferredDirection: 1, streak: 2, maxNeighbors: 7)
        XCTAssertEqual(constrainedFwd.backward, 2)
        XCTAssertEqual(constrainedFwd.forward, 5)
        let constrainedBwdGlance = Buffer.directionalRadii(preferredDirection: -1, streak: 1, maxNeighbors: 7)
        XCTAssertEqual(constrainedBwdGlance.backward, 3)
        XCTAssertEqual(constrainedBwdGlance.forward, 4)
        let constrainedBwd = Buffer.directionalRadii(preferredDirection: -1, streak: 2, maxNeighbors: 7)
        XCTAssertEqual(constrainedBwd.backward, 5)
        XCTAssertEqual(constrainedBwd.forward, 2)
        let constrainedFwdGlance = Buffer.directionalRadii(preferredDirection: 1, streak: 1, maxNeighbors: 7)
        XCTAssertEqual(constrainedFwdGlance.backward, 4)
        XCTAssertEqual(constrainedFwdGlance.forward, 3)

        // Verify pruneToWindow and missingWindowTargets honor maxNeighbors: 7.
        var buffer = Buffer()
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://constrained",
            sectionIndex: 0,
            totalPages: 25,
            presentationSignature: "light",
            viewportSize: CGSize(width: 1032, height: 1376)
        )
        for p in 1...20 {
            buffer.store("p\(p)", for: .init(context: ctx, pageIndex: p, capturedNavHidden: p > 10, trackingSignature: "v1"), anchorPage: 10)
        }
        _ = buffer.pruneToWindow(around: 10, context: ctx, preferredDirection: 1, directionStreak: 2, maxNeighbors: 7)
        XCTAssertEqual(buffer.cachedPageCount, 8) // current (10) + 2 behind (8, 9) + 5 ahead (11...15)
        XCTAssertNil(buffer.matchingEntry(forPage: 7, context: ctx))
        XCTAssertNotNil(buffer.matchingEntry(forPage: 8, context: ctx))
        XCTAssertNotNil(buffer.matchingEntry(forPage: 15, context: ctx))
        XCTAssertNil(buffer.matchingEntry(forPage: 16, context: ctx))

        let emptyTargets = Buffer().missingWindowTargets(
            currentPage: 10,
            context: ctx,
            preferredDirection: -1,
            directionStreak: 1,
            maxNeighbors: 7,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(emptyTargets.map(\.pageIndex), [9, 11, 8, 7, 12, 13, 14])

        // Direct store(_:for:anchorPage:maxNeighbors:) bounds entries to the constrained radius (±5 for maxNeighbors=7).
        var constrainedStoreBuffer = Buffer()
        for p in 1...20 {
            constrainedStoreBuffer.store(
                "p\(p)",
                for: .init(context: ctx, pageIndex: p, capturedNavHidden: p > 10, trackingSignature: "v1"),
                anchorPage: 10,
                maxNeighbors: 7
            )
        }
        XCTAssertNil(constrainedStoreBuffer.matchingEntry(forPage: 4, context: ctx))
        XCTAssertNotNil(constrainedStoreBuffer.matchingEntry(forPage: 5, context: ctx))
        XCTAssertNotNil(constrainedStoreBuffer.matchingEntry(forPage: 15, context: ctx))
        XCTAssertNil(constrainedStoreBuffer.matchingEntry(forPage: 16, context: ctx))
    }

#if DEBUG
    @MainActor
    func testResolveNeighborSnapshotEnforcesExactNavHiddenAndTrackingForForwardWhileAllowingBackwardFallback() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://neighbor-resolution",
            sectionIndex: 0,
            totalPages: 12,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        // Page 4 cached as visible (V) with tracking v1; Page 6 cached as hidden (H) with tracking v1.
        coordinator.storeSnapshotForTesting(
            img,
            for: .init(context: ctx, pageIndex: 4, capturedNavHidden: false, trackingSignature: "v1"),
            anchorPage: 5
        )
        coordinator.storeSnapshotForTesting(
            img,
            for: .init(context: ctx, pageIndex: 6, capturedNavHidden: true, trackingSignature: "v1"),
            anchorPage: 5
        )

        // Exact forward hit (H + v1).
        let exactFwd = coordinator.resolveNeighborSnapshot(
            forPage: 6, sourceNavHidden: true, kind: .sameSection, context: ctx, requiredTrackingSignature: "v1"
        )
        XCTAssertNotNil(exactFwd.image)
        XCTAssertTrue(exactFwd.isExactMatch)

        // Forward navHidden mismatch (Page 4 is V, forward needs H) -> returns non-blank fallback with isExactMatch = false so live-underneath jump refreshes without blank flash.
        let navMismatchFwd = coordinator.resolveNeighborSnapshot(
            forPage: 4, sourceNavHidden: true, kind: .sameSection, context: ctx, requiredTrackingSignature: "v1"
        )
        XCTAssertNotNil(navMismatchFwd.image)
        XCTAssertFalse(navMismatchFwd.isExactMatch)
        XCTAssertEqual(navMismatchFwd.capturedNavHidden, false)
        XCTAssertTrue(navMismatchFwd.matchesTracking)

        // Forward trackingSignature mismatch (Page 6 is v1, live is v2) -> returns non-blank fallback with isExactMatch = false so live-underneath jump refreshes without blank flash.
        let trackingMismatchFwd = coordinator.resolveNeighborSnapshot(
            forPage: 6, sourceNavHidden: true, kind: .sameSection, context: ctx, requiredTrackingSignature: "v2"
        )
        XCTAssertNotNil(trackingMismatchFwd.image)
        XCTAssertFalse(trackingMismatchFwd.isExactMatch)
        XCTAssertEqual(trackingMismatchFwd.capturedNavHidden, true)
        XCTAssertFalse(trackingMismatchFwd.matchesTracking)

        // Backward navHidden mismatch (Page 6 is H, backward needs V) -> returns non-blank fallback with isExactMatch = false so live capture refreshes it.
        let navMismatchBwd = coordinator.resolveNeighborSnapshot(
            forPage: 6, sourceNavHidden: false, kind: .sameSection, context: ctx, requiredTrackingSignature: "v1"
        )
        XCTAssertNotNil(navMismatchBwd.image)
        XCTAssertFalse(navMismatchBwd.isExactMatch)
        XCTAssertEqual(navMismatchBwd.capturedNavHidden, true)

        let miss = coordinator.resolveNeighborSnapshot(
            forPage: 7, sourceNavHidden: false, kind: .sameSection, context: ctx, requiredTrackingSignature: "v1"
        )
        XCTAssertNil(miss.capturedNavHidden)
        XCTAssertFalse(miss.matchesTracking)

        // Exact backward hit (Page 4 is V + v1).
        let exactBwd = coordinator.resolveNeighborSnapshot(
            forPage: 4, sourceNavHidden: false, kind: .sameSection, context: ctx, requiredTrackingSignature: "v1"
        )
        XCTAssertNotNil(exactBwd.image)
        XCTAssertTrue(exactBwd.isExactMatch)
    }

    @MainActor
    func testProtectedActiveSessionBeginDoesNotCancelPeekOrTriggerRestore() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://protected-peek",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://protected-peek",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(
            img,
            for: .init(context: ctx, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 2
        )

        // Start session seq=1 and protect it with a pending chained commit + active peek (simulating live jump).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)

        coordinator.seedPendingChainedCommitForTesting(sessionSeq: -1, sectionIndex: 0, targetPage: 3)
        coordinator.markPeekActiveForTesting()
        XCTAssertTrue(coordinator.isPeekActiveForTesting)
        XCTAssertFalse(coordinator.hasPendingPeekRestoreForTesting)

        // Incoming JS begin (seq=2) must queue behind the protected commit without cancelling the active peek or triggering peek restore.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 2,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 3,
            "targetPage": 4,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        XCTAssertTrue(coordinator.isPeekActiveForTesting, "Queued begin behind protected session must not cancel active peek")
        XCTAssertFalse(coordinator.hasPendingPeekRestoreForTesting, "Queued begin behind protected session must not trigger backward peek restore")
    }

    @MainActor
    func testViewDidDisappearDefersPurgeAndPreservesActivePeekDuringProtectedSession() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://disappear-protected",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://disappear-protected",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        coordinator.storeSnapshotForTesting(
            makeTestImage(),
            for: .init(context: ctx, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 2
        )
        coordinator.storeSnapshotForTesting(
            makeTestImage(),
            for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 2
        )

        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        // Transition session seq=1 into protected committing/covering state.
        coordinator.handleMessage([
            "action": "finish",
            "seq": 1,
            "commit": true,
            "force": true,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "preempt",
            "seq": 1,
        ], webView: host.webView)
        coordinator.markPeekActiveForTesting()

        coordinator.handleViewDidDisappear()

        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting, "viewDidDisappear during protected session must defer purge")
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 2, "ringBuffer must not be purged mid-session")
        XCTAssertTrue(coordinator.isPeekActiveForTesting, "viewDidDisappear must not rip active peek out from under a protected session")
        XCTAssertFalse(coordinator.hasPendingPeekRestoreForTesting)
    }

    @MainActor
    func testRestoredCoverFromCancelledChainedTurnPreservesLockedSheetDirectionAndSourceNavHidden() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://restored-cover-nav",
            "sectionIndex": 0,
            "pageIndex": 3,
            "totalPages": 10,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://restored-cover-nav",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)

        // Turn 1: backward turn 3 -> 2 (so Page 2's destinationNavHidden is false / nav visible).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": -1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 3,
            "targetPage": 2,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "finish",
            "seq": 1,
            "commit": true,
            "force": true,
        ], webView: host.webView)
        coordinator.handleMessage(["action": "preempt", "seq": 1], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, false)

        coordinator.applyJSCommitResultForTesting([
            "ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 2,
            "totalPages": 10, "liveNavHidden": false, "highlightTransition": 92,
            "highlightTransitionFromHidden": true, "highlightTransitionToHidden": false,
        ], committed: true, kind: .sameSection, direction: -1, expectedTargetPage: 2,
           commitContext: ctx, shouldUpdateRingBuffer: true)
        XCTAssertTrue(coordinator.hasPendingHighlightTransitionForTesting)

        // Turn 2: chain forward 2 -> 3 while Turn 1 is still committing, then cancel Turn 2.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 0, startUptime: 100.0)
        tracker.moveSyntheticTouchForTesting(x: 270, y: 200, timeMs: 16, nowUptime: 100.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)

        XCTAssertFalse(coordinator.hasPendingHighlightTransitionForTesting)
        XCTAssertTrue(host.slideHighlightTransitionEvents.isEmpty)

        // Cancel chained drag back to progress 0 (restores cover on Page 2).
        tracker.endSyntheticTouchForTesting(x: 298, y: 200, timeMs: 32, nowUptime: 100.032, cancelled: true)
        coordinator.handleMessage(["action": "preempt"], webView: host.webView)

        XCTAssertFalse(coordinator.hasPendingHighlightTransitionForTesting)
        XCTAssertTrue(host.slideHighlightTransitionEvents.isEmpty)

        // For a cancelled forward drag, Page 2 resides on overSheetView -> coverDirection must be -1,
        // overSheetView must stay visible, and destinationNavHidden must stay false (not +1's true).
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1, "Restored cover session direction must match the locked sheet (overSheetView = -1)")
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, false, "Restored cover session must preserve Page 2's sourceNavHidden (false), not the cancelled forward drag's direction")
        XCTAssertFalse(overlay.overSheetView.isHidden)
        XCTAssertTrue(overlay.underSheetView.isHidden)
    }

    @MainActor
    func testCancelledCacheMissChainReusesTheFrozenCoverForTheNextDrag() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        window.addSubview(web)
        window.addSubview(overlay)
        window.makeKeyAndVisible()
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let page4Snapshot = UIView(frame: web.bounds)
        var snapshotCount = 0
        // The live WebView can still be shifted by parallax. Only its scroll
        // viewport is a centered source for the frozen cover.
        host.slideWebView.snapshotViewOverride = { _ in
            XCTFail("A live chain must not snapshot the shifted outer WebView")
            return nil
        }
        host.slideWebView.setStubZoomScale(1)
        let viewport = try XCTUnwrap(web.scrollView as? StubZoomScrollView)
        viewport.frame = web.bounds
        viewport.snapshotViewOverride = { afterUpdates in
            XCTAssertFalse(afterUpdates)
            snapshotCount += 1
            return snapshotCount == 1 ? page4Snapshot : nil
        }
        let commitStarted = expectation(description: "Page 4 commit started")
        let commitHold = AsyncStream<Void>.makeStream()
        defer { commitHold.continuation.finish() }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": 4, "totalPages": 10]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, committed") {
                XCTAssertEqual(args["maxTouchStartEpochMs"] as? Double, 0)
                commitStarted.fulfill()
                for await _ in commitHold.stream { break }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 4,
                        "highlightTransition": 93, "highlightTransitionFromHidden": false, "highlightTransitionToHidden": true]
            }
            return ["ok": true]
        }

        let context = makeContext(packageURL: "ebook://cancelled-cache-miss-chain", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
        ], webView: web)
        for page in [3, 5] {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "stable"
            ), anchorPage: 3)
        }

        let uptime = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: uptime, startEpochMs: 1000)
        coordinator.handleMessage([
            "action": "begin", "seq": 1, "sectionIndex": 0, "page": 3, "targetPage": 4,
            "totalPages": 10, "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": true,
        ], webView: web)
        for _ in 0..<100 where !overlay.underSheetView.paperView.isHidden {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden, "Page 4 must first be revealed live")
        tracker.moveSyntheticTouchForTesting(x: 110, y: 200, timeMs: 30, nowUptime: uptime + 0.030)
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 40, nowUptime: uptime + 0.040)
        await fulfillment(of: [commitStarted], timeout: 2)
        XCTAssertFalse(coordinator.ringBufferHasPageForTesting(4))

        func startDrag(from x: CGFloat, to endX: CGFloat, timeMs: Double) {
            let start = uptime + timeMs / 1000
            let epochMs = 1000 + timeMs
            tracker.beginSyntheticTouchForTesting(x: x, y: 200, timeMs: timeMs, startUptime: start, startEpochMs: epochMs)
            sendSlideTouchTarget(coordinator, web, x: x, y: 200, startEpochMs: epochMs)
            tracker.moveSyntheticTouchForTesting(x: endX, y: 200, timeMs: timeMs + 16, nowUptime: start + 0.016)
        }

        func cancelDrag(timeMs: Double) {
            tracker.endSyntheticTouchForTesting(x: tracker.latestX, y: 200, timeMs: timeMs,
                                                nowUptime: uptime + timeMs / 1000, cancelled: true)
        }

        startDrag(from: 300, to: 270, timeMs: 100)
        let firstDrag = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertLessThan(firstDrag, 0)
        XCTAssertTrue(page4Snapshot.superview === overlay.overSheetView)
        cancelDrag(timeMs: 130)
        XCTAssertTrue(page4Snapshot.superview === overlay.overSheetView)

        startDrag(from: 60, to: 90, timeMs: 200)
        let reverseDrag = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertNotEqual(reverseDrag, firstDrag)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
        XCTAssertTrue(page4Snapshot.superview === overlay.underSheetView)
        cancelDrag(timeMs: 230)

        startDrag(from: 300, to: 270, timeMs: 300)
        XCTAssertNotEqual(coordinator.activeSessionSeqForTesting, reverseDrag)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)
        XCTAssertTrue(page4Snapshot.superview === overlay.overSheetView)
        XCTAssertEqual(snapshotCount, 1, "Retries must reuse the frozen cover while the WebView is still committing")
        cancelDrag(timeMs: 330)
        // Release the original reply only after the cancelled follow-up locked its cover.
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        commitHold.continuation.finish()
        for _ in 0..<100 where coordinator.hasCommitPipelineWorkForTesting {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 4)
        XCTAssertTrue(host.slideHighlightTransitionEvents.isEmpty)
    }

    func unreadSlideChrome(liveNavigationHidden: Bool? = false) -> EBookSlideChromeLabels {
        EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true, showsPagesLeft: true, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "10%", currentPageNumber: 2, totalBookPages: 10,
            topInset: 59, bottomPadding: 73, showsMarkReadButton: true, liveNavigationHidden: liveNavigationHidden
        )
    }

    @MainActor
    func testRapidReversalCommitsTheDisplayedPaintWithoutHoldingAChainedDragForNavAlone() async throws {
        try await checkRapidReversalPaint(drag: false, staleTracking: false)
        try await checkRapidReversalPaint(drag: true, staleTracking: false)
        try await checkRapidReversalPaint(drag: true, staleTracking: true)
    }

    @MainActor
    func checkRapidReversalPaint(drag: Bool, staleTracking: Bool) async throws {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        host.slideChromeLabels = unreadSlideChrome()
        let web = host.webView
        let window = UIWindow(frame: web.bounds)
        window.addSubview(web)
        window.makeKeyAndVisible()
        let overlay = SlideTransitionOverlayView(frame: web.bounds)
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            web.removeFromSuperview()
            window.isHidden = true
        }

        let ctx = makeContext(packageURL: "ebook://reverse-cached-paint", sectionIndex: 0, totalPages: 10,
                              presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 1, "totalPages": 10, "liveNavHidden": false,
            "presentationSignature": "light", "trackingSignature": "s", "reading": "ltr",
            "hasPrevSection": false, "hasNextSection": true,
        ], webView: web)
        for page in 1...2 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "s"
            ), anchorPage: 1)
        }
        var peekCount = 0
        var commits: [[String: Any]] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginSilentSnapshotPeek"), commits.isEmpty {
                peekCount += 1
                return ["ok": false, "reason": "unavailable"]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                commits.append(args)
                return ["ok": true, "committed": true, "moved": false, "sectionIndex": 0,
                        "pageIndex": 1, "totalPages": 10, "liveNavHidden": false, "trackingSignature": "s"]
            }
            return ["ok": true]
        }

        // The mock display link finishes immediately. Reverse before the queued
        // page 2 commit can run, while the cache still has page 1's visible paint.
        let t0 = CACurrentMediaTime()
        let epoch = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 14, nowUptime: t0 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 60, y: 300, timeMs: 28, nowUptime: t0 + 0.028)
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, true)
        if staleTracking {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: 1, capturedNavHidden: false, trackingSignature: "old"
            ), anchorPage: 2)
        }
        tracker.beginSyntheticTouchForTesting(x: 60, y: 300, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: epoch + 65)
        sendSlideTouchTarget(coordinator, web, x: 60, y: 300, startEpochMs: epoch + 65)
        if drag {
            tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 79, nowUptime: t0 + 0.079)
            if staleTracking {
                XCTAssertEqual(abs(overlay.overSheetView.transform.tx), web.bounds.width, accuracy: 1)
            } else {
                XCTAssertLessThan(abs(overlay.overSheetView.transform.tx), web.bounds.width - 50)
            }
        }
        tracker.endSyntheticTouchForTesting(x: 320, y: 300, timeMs: 93, nowUptime: t0 + 0.093)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 1)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.navigationHidden, false)
        XCTAssertEqual(overlay.overSheetView.appliedLabels?.topPrimaryText, "Book")

        for _ in 0..<80 where commits.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(peekCount, staleTracking ? 1 : 0)
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits.first?["targetPage"] as? Int, 1)
        XCTAssertEqual(commits.first?["sourceNavHidden"] as? Bool, false)
    }

    @MainActor
    func testHandleBeginKeepsStaleForwardFallbackWhenLiveUnderneathJumpIsIneligible() {
        let host = MockSlideHost()
        host.slideChromeLabels = unreadSlideChrome(liveNavigationHidden: nil)
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://ineligible-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://ineligible-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)
        let staleNeighborImg = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-2"), anchorPage: 2)
        // Both cards have hidden-navigation paint. Page 3 also has older tracking.
        coordinator.storeSnapshotForTesting(staleNeighborImg, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)

        // MockSlideHost.webView has window == nil, so live-underneath jump cannot run.
        // Touch-owned forward begin must keep the cached fallback instead of sliding blank paper.
        coordinator.recordPageReadStateForTesting(isRead: false, canUnmark: false, forPage: 3, context: ctx, trackingSignature: "sig-2")
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: 200.0)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 7,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 7)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.navigationHidden, true)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.navigationHidden, true)
        XCTAssertTrue(overlay.underSheetView.imageView.image === staleNeighborImg, "When live-underneath jump is ineligible, forward drag must fall back to cached neighbor image instead of blank paper")
    }

    @MainActor
    func testSuccessfulLiveJumpReplyAfterChainingDoesNotRestoreTheViewport() async throws {
        try await checkDelayedLiveJump(chain: true)
    }

    @MainActor
    func testSuccessfulLiveJumpAfterCoverLockKeepsTheSheetOpaque() async throws {
        try await checkDelayedLiveJump(chain: false)
    }

    @MainActor
    func checkDelayedLiveJump(chain: Bool) async throws {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let window = UIWindow(frame: web.bounds)
        window.addSubview(web)
        window.makeKeyAndVisible()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let overlay = SlideTransitionOverlayView(frame: web.bounds)
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        let commitHold = AsyncStream<Void>.makeStream()
        let jumpHold = AsyncStream<Void>.makeStream()
        defer {
            jumpHold.continuation.finish()
            commitHold.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }
        let context = makeContext(packageURL: "ebook://jump-cancel-race", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "packageURL": context.packageURL, "sectionIndex": 0, "pageIndex": 2,
            "totalPages": 10, "presentationSignature": "light", "trackingSignature": "s", "reading": "ltr",
        ], webView: web)
        for page in [2, 4] {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: page == 4, trackingSignature: "s"
            ), anchorPage: 2)
        }
        var jumpStarted = false
        var jumpReturned = false
        var restores = 0
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("beginLiveSlideMissJump") {
                jumpStarted = true
                for await _ in jumpHold.stream { break }
                jumpReturned = true
                return ["ok": true, "page": 3, "totalPages": 10]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                for await _ in commitHold.stream { break }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 3]
            }
            if body.contains("endSilentSnapshotPeek") { restores += 1 }
            return ["ok": true]
        }
        let start = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: start, startEpochMs: 1000)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 200, timeMs: 14, nowUptime: start + 0.014)
        for _ in 0..<50 where !jumpStarted { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(jumpStarted)
        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: 28, nowUptime: start + 0.028)
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
        if chain {
            tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 80, startUptime: start + 0.080, startEpochMs: 1080)
            sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1080)
            tracker.moveSyntheticTouchForTesting(x: 220, y: 200, timeMs: 94, nowUptime: start + 0.094)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        } else {
            XCTAssertTrue(overlay.overSheetView.isHidden)
            XCTAssertFalse(overlay.underSheetView.paperView.isHidden)
        }
        jumpHold.continuation.finish()
        for _ in 0..<50 where !jumpReturned { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(jumpReturned)
        await Task.yield()
        XCTAssertFalse(coordinator.hasPendingPeekRestoreForTesting)
        XCTAssertEqual(restores, 0)
        XCTAssertTrue(coordinator.isPeekActiveForTesting)
        if !chain {
            XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
            XCTAssertTrue(overlay.overSheetView.isHidden)
            XCTAssertFalse(overlay.underSheetView.isHidden)
            XCTAssertFalse(overlay.underSheetView.paperView.isHidden)
        }
    }

    @MainActor
    func testInitialChainedFlickAndEndedFlickBeginPreserveLiveUnderneathJumpOwnership() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let jumpHold = AsyncStream<Void>.makeStream()
        let commitHold = AsyncStream<Void>.makeStream()
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("beginLiveSlideMissJump") {
                for await _ in jumpHold.stream { break }
                return ["ok": true, "page": 4, "totalPages": 10]
            }
            if body.contains("manabiCompleteNativeSlideTurn") || body.contains("manabiCommitNativeChainedTurn") {
                for await _ in commitHold.stream { break }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10]
            }
            return ["ok": true, "moved": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://fast-flick-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://fast-flick-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img2 = makeTestImage(color: .systemBlue)
        coordinator.storeSnapshotForTesting(img2, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)

        // 1. Ended fast flick arriving before handleBegin must keep ownsLiveUnderneathJump = true.
        // Model distinct contacts on the same spot with consistent UIKit and
        // DOM clocks. Back-to-back wall-clock samples would overlap the touches.
        let now = CACurrentMediaTime() - 0.100
        let nowMs = now * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: nowMs - 32, startUptime: now - 0.032, startEpochMs: 1000)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: nowMs - 16, nowUptime: now - 0.016)
        tracker.endSyntheticTouchForTesting(x: 180, y: 200, timeMs: nowMs - 5, nowUptime: now - 0.005)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 11,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 11)
        XCTAssertTrue(
            coordinator.activeSessionOwnsLiveUnderneathJumpForTesting,
            "handleBegin with endedFlick must not clobber didStartLiveUnderneathJump set by startLiveUnderneathJump"
        )

        // 2. While Turn 1 is covering on Page 3, fire an initial chained flick (3 -> 4) onto a miss.
        let img3 = makeTestImage(color: .systemGreen)
        coordinator.storeSnapshotForTesting(img3, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)

        let now2 = now + 0.100
        let now2Ms = now2 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: now2Ms - 16, startUptime: now2 - 0.016, startEpochMs: 1116)
        sendSlideTouchTarget(coordinator, host.webView, x: 320, y: 200, startEpochMs: 1116)
        tracker.endSyntheticTouchForTesting(x: 260, y: 200, timeMs: now2Ms, nowUptime: now2)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertTrue(
            coordinator.activeSessionOwnsLiveUnderneathJumpForTesting,
            "tryStartNativeChainedSlide(isInitialFlick: true) must preserve didStartLiveUnderneathJump"
        )

        jumpHold.continuation.finish()
        commitHold.continuation.finish()
    }

    @MainActor
    func testAbortedLiveUnderneathJumpClearsOwnershipAndRestoresFallbackImage() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": false, "reason": "aborted"]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://aborted-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://aborted-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)
        let staleFallbackImg = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(staleFallbackImg, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)

        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: 0, startUptime: 300.0)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 21,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertTrue(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)

        for _ in 0..<20 where coordinator.isPeekActiveForTesting || coordinator.activeSessionOwnsLiveUnderneathJumpForTesting {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting, "Aborted live jump must clear didStartLiveUnderneathJump")
        XCTAssertFalse(coordinator.isPeekActiveForTesting, "Aborted live jump must clear harvestGate.isPeekActive")
        XCTAssertFalse(coordinator.hasPendingPeekRestoreForTesting, "Aborted live jump must not launch redundant peek restore")
        XCTAssertTrue(overlay.underSheetView.imageView.image === staleFallbackImg, "Aborted live jump must recover cached fallback image")
    }

    @MainActor
    func testLiveUnderneathJumpRetriesNavigationInFlightAndKeepsStaleFallbackUntilRevealed() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        host.slideChromeLabels = unreadSlideChrome()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var jumpCalls = 0
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                jumpCalls += 1
                if jumpCalls < 3 {
                    return ["ok": false, "reason": "navigationInFlight"]
                }
                return ["ok": true, "page": args["page"] ?? 3]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://retry-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://retry-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        coordinator.recordPageReadStateForTesting(isRead: false, canUnmark: false, forPage: 3, context: ctx, trackingSignature: "sig-2")
        let currentImg = makeTestImage(color: .systemBlue)
        let staleFallbackImg = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(staleFallbackImg, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)

        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: 0, startUptime: 300.0)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 25,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        tracker.moveSyntheticTouchForTesting(x: 215, y: 200, timeMs: 20, nowUptime: 300.02)
        // Keep the fallback behind the unmoved outgoing sheet until the live page is ready.
        XCTAssertEqual(overlay.overSheetView.transform.tx, 0, accuracy: 0.01)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.navigationHidden, true)
        XCTAssertTrue(overlay.underSheetView.imageView.image === staleFallbackImg)
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)

        for _ in 0..<40 where !overlay.underSheetView.paperView.isHidden {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(jumpCalls, 3, "startLiveUnderneathJump must retry navigationInFlight until JS is idle")
        XCTAssertLessThan(overlay.overSheetView.transform.tx, -50)
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden, "Successful retry must reveal the live WebView underneath")
        XCTAssertGreaterThan(overlay.underSheetView.transform.tx, 0)
        XCTAssertEqual(host.webView.layer.sublayerTransform.m41, overlay.underSheetView.transform.tx, accuracy: 0.01)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.navigationHidden, false)
        XCTAssertTrue(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)
    }

    @MainActor
    func testQuickReverseReleaseWaitsForReplacementPaintAndRecoversFromCaptureFailure() async {
        await checkQuickReverseRelease(neighborNavHidden: false, neighborTracking: "s")
    }

    @MainActor
    func testQuickReverseReleaseWaitsForChangedTrackingWithSameNavigation() async {
        await checkQuickReverseRelease(neighborNavHidden: true, neighborTracking: "old")
    }

    @MainActor
    func testTapDuringReversePaintDoesNotCancelTheReleasedTurn() async {
        await checkQuickReverseRelease(neighborNavHidden: true, neighborTracking: "old", tapWhileWaiting: true)
    }

    @MainActor
    func checkQuickReverseRelease(
        neighborNavHidden: Bool, neighborTracking: String, tapWhileWaiting: Bool = false
    ) async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer { host.webView.removeFromSuperview(); window.isHidden = true }
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }
        let context = EBookSlideSnapshotContext(packageURL: "ebook://reverse-paint", sectionIndex: 0,
            totalPages: 10, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage(["action": "stateReady", "enabled": true, "packageURL": context.packageURL,
            "sectionIndex": 0, "pageIndex": 3, "totalPages": 10, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "s", "reading": "ltr"], webView: host.webView)
        for page in [2, 3] {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(context: context,
                pageIndex: page, capturedNavHidden: page == 3 || neighborNavHidden,
                trackingSignature: page == 3 ? "s" : neighborTracking), anchorPage: 3)
        }
        var requestedPaint: Bool?
        var allowResponse = false
        var committedTurns = 0
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginSilentSnapshotPeek") {
                requestedPaint = args["simulatedNavHidden"] as? Bool
                while !allowResponse && !Task.isCancelled { await Task.yield() }
                return ["ok": false, "reason": "unavailable"]
            }
            if body.contains("manabiCompleteNativeSlideTurn"), args["committed"] as? Bool == true {
                committedTurns += 1
            }
            return ["ok": true, "moved": true, "page": 2]
        }
        tracker.beginSyntheticTouchForTesting(x: 60, y: 220, timeMs: 0)
        coordinator.handleMessage(["action": "begin", "seq": 34, "direction": -1, "reading": "ltr",
            "kind": "sameSection", "sectionIndex": 0, "page": 3, "targetPage": 2, "totalPages": 10,
            "isTouch": true], webView: host.webView)
        tracker.moveSyntheticTouchForTesting(x: 285, y: 220, timeMs: 40)
        tracker.endSyntheticTouchForTesting(x: 310, y: 220, timeMs: 50)
        for _ in 0..<40 where requestedPaint == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(requestedPaint, true)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 34)
        XCTAssertEqual(abs(overlay.overSheetView.transform.tx), window.bounds.width, accuracy: 1)
        XCTAssertNotNil(overlay.overSheetView.imageView.image)
        if tapWhileWaiting {
            tracker.reset()
            tracker.beginSyntheticTouchForTesting(x: 190, y: 300, timeMs: 75)
            tracker.endSyntheticTouchForTesting(x: 190, y: 300, timeMs: 90)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 34)
        }
        allowResponse = true
        for _ in 0..<80 where coordinator.activeSessionSeqForTesting != nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(committedTurns, 1)
    }

    @MainActor
    func testLiveUnderneathJumpExhaustingNavigationInFlightKeepsStaleFallbackAndRestoresPeekState() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var jumpCalls = 0
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("beginLiveSlideMissJump") {
                jumpCalls += 1
                return ["ok": false, "reason": "navigationInFlight"]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://exhaust-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://exhaust-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)
        let staleFallbackImg = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(staleFallbackImg, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)

        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: 0, startUptime: 310.0)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 26,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        for _ in 0..<60 where coordinator.activeSessionOwnsLiveUnderneathJumpForTesting {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(jumpCalls, 12, "Exhausting navigationInFlight retries must stop at the 12-attempt cap")
        XCTAssertFalse(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting, "Failed live jump must clear didStartLiveUnderneathJump")
        XCTAssertFalse(coordinator.isPeekActiveForTesting, "Failed no-peek live jump must release harvestGate peek state")
        XCTAssertTrue(overlay.underSheetView.imageView.image === staleFallbackImg, "Non-blank stale fallback must remain visible")
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)
    }

    @MainActor
    func testCancelledForwardDragWithStaleFallbackAndLiveJumpRestoresPeekCleanly() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var endPeekCalls = 0
        var cancelTurnCalls = 0
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": args["page"] ?? 3]
            }
            if body.contains("endSilentSnapshotPeek") {
                endPeekCalls += 1
                return ["ok": true, "restored": true]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)") {
                cancelTurnCalls += 1
                return ["ok": true, "committed": false, "moved": false]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://cancel-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://cancel-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)
        let staleFallbackImg = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(staleFallbackImg, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)

        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: 0, startUptime: 320.0)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 27,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        for _ in 0..<20 where !overlay.underSheetView.paperView.isHidden {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        XCTAssertTrue(coordinator.isPeekActiveForTesting)

        // Cancel drag back to 0: overlay must restore peek, cancel JS turn, and leave no stuck cover/peek.
        tracker.endSyntheticTouchForTesting(x: 320, y: 200, timeMs: 120, cancelled: true)
        for _ in 0..<30 where coordinator.isPeekActiveForTesting || coordinator.activeSessionSeqForTesting != nil || cancelTurnCalls == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(endPeekCalls, 1, "Cancelling after live jump must restore silent peek in JS")
        XCTAssertEqual(cancelTurnCalls, 1, "Cancelling non-chained live jump must notify JS cancel")
        XCTAssertFalse(coordinator.isPeekActiveForTesting, "Peek gate must be restored after cancel")
        XCTAssertTrue(overlay.isHidden, "Overlay must hide cleanly with no stuck cover")
    }

    @MainActor
    func testCommitPipelineAwaitsNewerLiveJumpBeforeDispatchingIntermediateChainedCommit() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var events: [String] = []
        var initialCommitFinished = false
        var releaseInitialCommit: CheckedContinuation<[String: Any], Never>?
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCompleteNativeSlideTurn") {
                return await withCheckedContinuation { continuation in
                    releaseInitialCommit = continuation
                }
            }
            if body.contains("beginLiveSlideMissJump") {
                let page = (args["page"] as? Int) ?? 0
                if !initialCommitFinished {
                    return ["ok": false, "reason": "navigationInFlight"]
                }
                events.append("liveJump:\(page)")
                return ["ok": true, "page": page]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                let page = (args["targetPage"] as? Int) ?? 0
                events.append("chainedCommit:\(page)")
                return [
                    "ok": true,
                    "committed": true,
                    "moved": false,
                    "supersededByChainedJump": true,
                    "sectionIndex": 0,
                    "pageIndex": 5,
                    "totalPages": 10,
                    "liveNavHidden": true,
                    "reading": "ltr",
                    "hasPrevSection": true,
                    "hasNextSection": true,
                ]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://yield-live-jump",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://yield-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        for p in 2...4 {
            coordinator.storeSnapshotForTesting(
                makeTestImage(color: .systemBlue),
                for: .init(context: ctx, pageIndex: p, capturedNavHidden: p > 3, trackingSignature: "sig-2"),
                anchorPage: 2
            )
        }

        // Start initial turn 2 -> 3 and settle it into covering so initial JS commit is in-flight.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 30,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage(["action": "finish", "seq": 30, "commit": true, "force": true], webView: host.webView)
        coordinator.handleMessage(["action": "preempt", "seq": 30], webView: host.webView)
        for _ in 0..<20 where releaseInitialCommit == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(releaseInitialCommit)

        // Chain 3 -> 4 (fast flick -> settles & enqueues pendingChainedCommit for page 4 when preempted).
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 320, y: 200, timeMs: 0, startUptime: 330.0)
        tracker.endSyntheticTouchForTesting(x: 240, y: 200, timeMs: 30, nowUptime: 330.03, cancelled: false)
        // Store stale fallback for page 5 around anchorPage 4 so chaining 4 -> 5 launches startLiveUnderneathJump.
        coordinator.storeSnapshotForTesting(
            makeTestImage(color: .systemOrange),
            for: .init(context: ctx, pageIndex: 5, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 4
        )

        // Chain 4 -> 5 while page 4 is settling -> preempts 4 (enqueues page 4 in pendingChainedCommit)
        // and starts a live-underneath jump for page 5 that retries navigationInFlight until turn 30 completes.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 320, y: 200, timeMs: 40, startUptime: 330.04)
        tracker.moveSyntheticTouchForTesting(x: 280, y: 200, timeMs: 50, nowUptime: 330.05)
        XCTAssertTrue(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)

        // Complete initial commit 2 -> 3: 3 -> 4 was deferred when 4 -> 5 chained, so the
        // commit pipeline runs liveJump:5 directly without dispatching a throwaway chainedCommit:4.
        initialCommitFinished = true
        releaseInitialCommit?.resume(returning: [
            "ok": true,
            "committed": true,
            "moved": true,
            "sectionIndex": 0,
            "pageIndex": 3,
            "totalPages": 10,
            "liveNavHidden": true,
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ])

        for _ in 0..<40 where events.isEmpty {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(events, ["liveJump:5"], "Chaining 4 -> 5 must coalesce the unstarted 3 -> 4 commit and let liveJump:5 finish directly")
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)

        // Cancelling the 4 -> 5 drag must still commit page 4 cleanly instead of snapping back to page 3.
        tracker.endSyntheticTouchForTesting(x: 315, y: 200, timeMs: 80, nowUptime: 330.08, cancelled: true)
        for _ in 0..<40 where events.count < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(events, ["liveJump:5", "chainedCommit:4"], "Cancelling 4 -> 5 after deferring 3 -> 4 must roll back to page 4")
    }

    @MainActor
    func testCompletingPriorCommitPreservesNewerBackwardTouchCapturePeek() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let commitGate = AsyncStream<Void>.makeStream()
        let backwardPeekGate = AsyncStream<Void>.makeStream()
        var sawBackwardPeekCall = false
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("manabiCompleteNativeSlideTurn") {
                for await _ in commitGate.stream { break }
                return [
                    "ok": true,
                    "committed": true,
                    "moved": true,
                    "sectionIndex": 0,
                    "pageIndex": 3,
                    "totalPages": 10,
                    "liveNavHidden": true,
                    "reading": "ltr",
                    "hasPrevSection": true,
                    "hasNextSection": true,
                ]
            }
            if body.contains("beginSilentSnapshotPeek") {
                sawBackwardPeekCall = true
                for await _ in backwardPeekGate.stream { break }
                return ["ok": true, "page": 2, "totalPages": 10]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://prior-commit-bwd-peek",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://prior-commit-bwd-peek",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)

        // Start Turn 1 (2 -> 3) and enter covering while its JS commit is still in flight.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 31,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage(["action": "finish", "seq": 31, "commit": true, "force": true], webView: host.webView)
        coordinator.handleMessage(["action": "preempt", "seq": 31], webView: host.webView)

        // Start chained backward drag (3 -> 2) onto a cache miss -> launches backward touch peek.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 100, y: 200, timeMs: 0, startUptime: 400.0)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: 16, nowUptime: 400.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
        XCTAssertTrue(coordinator.isPeekActiveForTesting)

        for _ in 0..<20 where !sawBackwardPeekCall {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(sawBackwardPeekCall)

        // Release Turn 1's JS commit while Turn 2's backward touch capture still owns the peek.
        commitGate.continuation.finish()
        for _ in 0..<20 where coordinator.hasCommitPipelineWorkForTesting {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(
            coordinator.isPeekActiveForTesting,
            "Completing Turn 1's JS commit must not clear harvestGate.isPeekActive owned by Turn 2's in-flight backward touch capture"
        )

        backwardPeekGate.continuation.finish()
    }

    @MainActor
    func testSecondChainedDragOffRestoredCoverPreservesSourceNavHidden() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://second-chain-restored-cover",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://second-chain-restored-cover",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)

        // Turn 1: forward 2 -> 3 (Page 3 has destinationNavHidden = true), enters covering while JS commit is pending.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 41,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage(["action": "finish", "seq": 41, "commit": true, "force": true], webView: host.webView)
        coordinator.handleMessage(["action": "preempt", "seq": 41], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, true)

        // Turn 2: backward chained drag 3 -> 2, then cancel -> restores cover on Page 3.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 100, y: 200, timeMs: 0, startUptime: 500.0)
        tracker.moveSyntheticTouchForTesting(x: 150, y: 200, timeMs: 16, nowUptime: 500.016)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
        tracker.endSyntheticTouchForTesting(x: 102, y: 200, timeMs: 32, nowUptime: 500.032, cancelled: true)
        coordinator.handleMessage(["action": "preempt"], webView: host.webView)

        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, true)

        // Turn 3: start a second chained drag forward (3 -> 4) off the restored cover, then cancel again.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 100, startUptime: 501.0)
        tracker.moveSyntheticTouchForTesting(x: 250, y: 200, timeMs: 116, nowUptime: 501.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)
        tracker.endSyntheticTouchForTesting(x: 298, y: 200, timeMs: 132, nowUptime: 501.032, cancelled: true)
        coordinator.handleMessage(["action": "preempt"], webView: host.webView)

        // Even though coverDirection is now -1 (overSheetView), destinationNavHidden must stay true (Page 3's preserved sourceNavHidden).
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
        XCTAssertEqual(coordinator.activeSessionDestinationNavHiddenForTesting, true)
        XCTAssertFalse(overlay.overSheetView.isHidden)
        XCTAssertTrue(overlay.underSheetView.isHidden)
    }
#endif

    func testAdjustedDragOriginXEliminatesStartJumpAndPreservesFastFlicks() {
        // Crossing 4pt threshold gently: starts right near 0pt travel (no big jump).
        let gentleOrigin = EBookSlideGeometry.adjustedDragOriginX(startX: 300, currentX: 295.5)
        XCTAssertEqual(gentleOrigin, 296, accuracy: 0.001)
        XCTAssertEqual(abs(295.5 - gentleOrigin), 0.5, accuracy: 0.001)

        // Rightward gentle drag crossing 4pt threshold.
        let rightOrigin = EBookSlideGeometry.adjustedDragOriginX(startX: 100, currentX: 104.5)
        XCTAssertEqual(rightOrigin, 104, accuracy: 0.001)

        // Fast 1-frame flick jumping 20pt: subtracts only the 4pt dead zone, preserving 16pt travel.
        let flickOrigin = EBookSlideGeometry.adjustedDragOriginX(startX: 300, currentX: 280)
        XCTAssertEqual(flickOrigin, 296, accuracy: 0.001)
        XCTAssertEqual(abs(280 - flickOrigin), 16, accuracy: 0.001)
    }

#if DEBUG
    @MainActor
    func testPageCurlUsesOneRTLCommitAndHoldsTheDestinationUntilSynchronization() async throws {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        let overlay = SlideTransitionOverlayView(frame: host.webView.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }
        overlay.curlEnabled = true
        let ctx = makeContext(packageURL: "ebook://curl", sectionIndex: 0, totalPages: 10,
                              presentationSignature: "vertical", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": ctx.packageURL, "presentationSignature": "vertical", "trackingSignature": "a",
            "liveNavHidden": false, "themeBackground": "#141924", "reading": "rtl",
        ], webView: host.webView)
        for page in 3...4 {
            let key = EBookSlideSnapshotCacheKey(context: ctx, pageIndex: page, capturedNavHidden: page == 4,
                                                trackingSignature: "a")
            coordinator.storeSnapshotForTesting(PageCurlFixtures.page(dark: true, index: page - 3), for: key, anchorPage: 3)
        }
        var commits = [Int]()
        let synchronization = AsyncStream<Void>.makeStream()
        defer { synchronization.continuation.finish() }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                commits.append(args["targetPage"] as? Int ?? -1)
                for await _ in synchronization.stream { break }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 4,
                        "totalPages": 10, "liveNavHidden": true, "reading": "rtl", "trackingSignature": "a"]
            }
            return ["ok": true]
        }
        for cancel in [true, false] {
            // Display preparation can replace the cached image between drags.
            let destination = try XCTUnwrap(coordinator.resolveNeighborSnapshot(
                forPage: 4, sourceNavHidden: true, kind: .sameSection, context: ctx, requiredTrackingSignature: "a"
            ).image)
            beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 18, y: 54, timeMs: 0, startUptime: 10)
            tracker.moveSyntheticTouchForTesting(x: 24, y: 54, timeMs: 10, nowUptime: 10.01)
            XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)
            if !UIAccessibility.isReduceMotionEnabled && MTLCreateSystemDefaultDevice() != nil {
                XCTAssertNotNil(overlay.curlSurface)
            }
            tracker.moveSyntheticTouchForTesting(x: 278, y: 82, timeMs: 118, nowUptime: 10.118)
            tracker.endSyntheticTouchForTesting(x: 302, y: 82, timeMs: 130, nowUptime: 10.13, cancelled: cancel)
            if !cancel {
                for _ in 0..<200 where commits.isEmpty {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                XCTAssertEqual(commits, [4])
                XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
                XCTAssertNil(overlay.curlSurface)
                XCTAssertFalse(overlay.isHidden)
                XCTAssertFalse(overlay.underSheetView.isHidden)
                XCTAssertFalse(overlay.underSheetView.imageView.isHidden)
                XCTAssertTrue(overlay.underSheetView.imageView.image === destination)
                XCTAssertTrue(overlay.overSheetView.isHidden)
                synchronization.continuation.finish()
            }
            for _ in 0..<200 where coordinator.hasCommitPipelineWorkForTesting {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting)
            XCTAssertTrue(overlay.isHidden)
            XCTAssertNil(overlay.underSheetView.imageView.image)
            XCTAssertNil(overlay.curlSurface)
            XCTAssertEqual(coordinator.knownStatePageIndexForTesting, cancel ? 3 : 4)
            XCTAssertEqual(commits, cancel ? [] : [4])
        }
        XCTAssertEqual(host.slideTransitionActiveEvents, [true, false, true, false])
    }

    @MainActor
    func testImmediateNativeIdleTouchSlideStartsAt4ptWithZeroJumpAndSlidingChromeLabels() async {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: true,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 0,
            bottomPadding: 73
        )
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://idle-instant",
            "sectionIndex": 0,
            "pageIndex": 3,
            "totalPages": 10, // readable 1..8 -> page 3 has 5 pages left
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://idle-instant",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)

        // Guard checks: active text selection or presented lookup popover must block immediate native idle pickup.
        host.isWebTextSelectionActiveForSlide = true
        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow())
        host.isWebTextSelectionActiveForSlide = false
        host.isNativeLookupPresentedForSlide = true
        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow())
        host.isNativeLookupPresentedForSlide = false
        XCTAssertTrue(coordinator.canStartNativeIdleSlideNow())

        // An inside-scroller drag and a coalesced flick cannot start without the DOM target.
        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 0, startUptime: 8.0, startEpochMs: 1_000)
        tracker.moveSyntheticTouchForTesting(x: 140, y: 300, timeMs: 16, nowUptime: 8.016)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        tracker.endSyntheticTouchForTesting(x: 60, y: 300, timeMs: 32, nowUptime: 8.032)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 100, startUptime: 8.100, startEpochMs: 1_100)
        sendSlideTouchTarget(coordinator, host.webView, x: 200, y: 300, startEpochMs: 1_000)
        sendSlideTouchTarget(coordinator, host.webView, x: 100, y: 300, startEpochMs: 1_100)
        tracker.endSyntheticTouchForTesting(x: 60, y: 300, timeMs: 116, nowUptime: 8.116)
        XCTAssertNil(coordinator.activeSessionSeqForTesting, "Ignore permission for an earlier touch or another hit target")

        // Reversing after the first motion on an ineligible side must not begin a drag or flick.
        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 124, startUptime: 8.124, startEpochMs: 1_124)
        sendSlideTouchTarget(coordinator, host.webView, x: 200, y: 300, startEpochMs: 1_124, allowLeft: false)
        tracker.moveSyntheticTouchForTesting(x: 140, y: 300, timeMs: 140, nowUptime: 8.140)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 300, timeMs: 156, nowUptime: 8.156)
        tracker.endSyntheticTouchForTesting(x: 280, y: 300, timeMs: 172, nowUptime: 8.172)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // A cancellation revokes eligibility before UIKit delivers the release.
        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 180, startUptime: 8.180, startEpochMs: 1_180)
        sendSlideTouchTarget(coordinator, host.webView, x: 200, y: 300, startEpochMs: 1_180)
        sendSlideTouchTarget(coordinator, host.webView, x: 200, y: 300, startEpochMs: 1_180, allowLeft: false, allowRight: false)
        tracker.endSyntheticTouchForTesting(x: 60, y: 300, timeMs: 196, nowUptime: 8.196)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(host.cancelLookupCount, 0)

        // Receive the page's horizontal eligibility through WKWebView before moving.
        let contentController = host.webView.configuration.userContentController
        let bridge = SlideTouchTargetMessageProbe()
        let targetReceived = expectation(description: "WKWebView touch target")
        bridge.receive = { message in
            guard message.frameInfo.isMainFrame,
                  let webView = message.webView as? EnhancedWKWebView,
                  let body = message.body as? [String: Any] else {
                XCTFail("Expected the reader's main-frame target message")
                targetReceived.fulfill()
                return
            }
            coordinator.handleMessage(body, webView: webView)
            targetReceived.fulfill()
        }
        contentController.add(bridge, name: "ebookSlideController")
        defer { contentController.removeScriptMessageHandler(forName: "ebookSlideController") }
        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 0, startUptime: 10.0)
        host.webView.loadHTMLString("""
            <meta name="viewport" content="width=device-width">
            <p>Chapter text</p>
            <script>
            window.webkit.messageHandlers.ebookSlideController.postMessage({
                action: 'touchTarget', startEpochMs: \(tracker.touchStartEpochMs),
                x: 200, y: 300, allowLeft: true, allowRight: true
            });
            </script>
            """, baseURL: nil)
        await fulfillment(of: [targetReceived], timeout: 10)

        // Below 4pt must not start.
        tracker.moveSyntheticTouchForTesting(x: 203.5, y: 300, timeMs: 8, nowUptime: 10.008)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // Crossing 4pt rightward (backward in LTR: page 3 -> page 2) starts immediately in UIKit with ~0pt start jump!
        tracker.moveSyntheticTouchForTesting(x: 204.5, y: 300, timeMs: 16, nowUptime: 10.016)
        XCTAssertNotNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true])
        // Current page (underSheetView on backward turn) has 5 pages left + 20%;
        // Peeked previous page (overSheetView on backward turn) has 6 pages left + 19%!
        XCTAssertEqual(overlay.underSheetView.topPrimaryLabel.text, "Test Book")
        XCTAssertEqual(overlay.underSheetView.topSecondaryLabel.text, "5 pages left in chapter")
        XCTAssertEqual(overlay.underSheetView.bottomPercentLabel.text, "20%")
        XCTAssertEqual(overlay.overSheetView.topPrimaryLabel.text, "Test Book")
        XCTAssertEqual(overlay.overSheetView.topSecondaryLabel.text, "6 pages left in chapter")
        XCTAssertEqual(overlay.overSheetView.bottomPercentLabel.text, "19%")

        // Releasing without crossing commit threshold cancels cleanly and emits slideTransitionActive = false.
        tracker.endSyntheticTouchForTesting(x: 204.5, y: 300, timeMs: 24, nowUptime: 10.024)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true, false])
    }

    @MainActor
    func testLateTargetCannotClaimVerticalScrollAfterSmallHorizontalStart() {
        for targetAfterLift in [false, true] {
            let host = MockSlideHost()
            host.enablesImmediateNativeIdleTouchSlide = true
            let web = host.webView
            let tracker = PassiveSlideTouchTrackerGestureRecognizer()
            let overlay = SlideTransitionOverlayView(frame: web.bounds)
            let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
            defer { coordinator.teardown() }
            let context = makeContext(packageURL: "ebook://vertical-drift", sectionIndex: 0,
                                      totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
            coordinator.handleMessage([
                "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
                "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "s",
                "liveNavHidden": false, "reading": "ltr",
            ], webView: web)
            for page in [3, 4] {
                coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                    context: context, pageIndex: page, capturedNavHidden: false, trackingSignature: "s"
                ), anchorPage: 3)
            }

            let time = CACurrentMediaTime()
            tracker.beginSyntheticTouchForTesting(x: 300, y: 170, timeMs: 0, startUptime: time, startEpochMs: 1000)
            tracker.moveSyntheticTouchForTesting(x: 294, y: 170, timeMs: 8, nowUptime: time + 0.008)
            tracker.moveSyntheticTouchForTesting(x: 105, y: 410, timeMs: 36, nowUptime: time + 0.036)
            if !targetAfterLift {
                sendSlideTouchTarget(coordinator, web, x: 300, y: 170, startEpochMs: 1000)
                XCTAssertNil(coordinator.activeSessionSeqForTesting)
            }
            tracker.endSyntheticTouchForTesting(x: 100, y: 420, timeMs: 40, nowUptime: time + 0.040)
            tracker.reset()
            if targetAfterLift {
                sendSlideTouchTarget(coordinator, web, x: 300, y: 170, startEpochMs: 1000)
            }
            XCTAssertTrue(host.slideTransitionActiveEvents.isEmpty, "A vertical scroll must never start a card")

            // A confirmed horizontal drag owns the card even if the finger later drifts vertically.
            tracker.beginSyntheticTouchForTesting(x: 300, y: 170, timeMs: 200, startUptime: time + 0.2, startEpochMs: 1200)
            sendSlideTouchTarget(coordinator, web, x: 300, y: 170, startEpochMs: 1200)
            tracker.moveSyntheticTouchForTesting(x: 270, y: 170, timeMs: 208, nowUptime: time + 0.208)
            let owned = coordinator.activeSessionSeqForTesting
            XCTAssertNotNil(owned)
            tracker.moveSyntheticTouchForTesting(x: 105, y: 410, timeMs: 236, nowUptime: time + 0.236)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, owned)
            tracker.endSyntheticTouchForTesting(x: 100, y: 420, timeMs: 240, nowUptime: time + 0.240, cancelled: true)
        }
    }

    @MainActor
    func testFastFlickEndingBeforeTouchTargetInitiatesIdleFlickOnceAndResistsStaleMessages() {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://fast-flick",
            "sectionIndex": 0,
            "pageIndex": 3,
            "totalPages": 10,
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": true,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff"
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://fast-flick",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 4, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)

        // Cancelled flick must not start even if touchTarget arrives immediately afterward.
        let cancelledEnd = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: 0, startUptime: cancelledEnd - 0.024, startEpochMs: 1_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: 12, nowUptime: cancelledEnd - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: 24, nowUptime: cancelledEnd, cancelled: true)
        XCTAssertEqual(tracker.lastEndedTouch?.touchTargetInvalidated, true)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 1_000)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // Explicit invalidation after touch end (e.g. coordinator interruption) must still block a late touchTarget.
        let invalidatedEnd = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: 50, startUptime: invalidatedEnd - 0.024, startEpochMs: 1_500)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: 62, nowUptime: invalidatedEnd - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: 74, nowUptime: invalidatedEnd)
        XCTAssertEqual(tracker.lastEndedTouch?.touchTargetInvalidated, false)
        tracker.invalidateTouchTarget()
        XCTAssertEqual(tracker.lastEndedTouch?.touchTargetInvalidated, true)
        tracker.reset()
        XCTAssertNil(tracker.lastEndedTouch)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 1_500)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // Fast flick finishes in UIKit before WebKit's async touchTarget arrives
        // (with 65ms cross-process epoch jitter, within the 80ms tolerance).
        let fastFlickEnd = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: 100, startUptime: fastFlickEnd - 0.024, startEpochMs: 2_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: 112, nowUptime: fastFlickEnd - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: 124, nowUptime: fastFlickEnd)
        tracker.reset() // UIKit resets the recognizer before the late WebKit report.
        XCTAssertEqual(tracker.lastEndedTouch?.touchTargetInvalidated, false)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 2_065)
        let firstSeq = coordinator.activeSessionSeqForTesting
        XCTAssertNotNil(firstSeq, "Late touchTarget within recency window must start the ended fast flick")
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, 1)

        // Duplicate touchTarget for the same ended touch must never double-fire.
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 2_065)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, firstSeq)

        // A second, reverse flick can land before the first turn's commit returns.
        // It still needs its own DOM eligibility, even across the UIKit reset.
        let reverseEnd = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 120, y: 300, timeMs: 200, startUptime: reverseEnd - 0.024, startEpochMs: 2_500)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: 212, nowUptime: reverseEnd - 0.012)
        tracker.endSyntheticTouchForTesting(x: 260, y: 300, timeMs: 224, nowUptime: reverseEnd)
        tracker.reset()
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, firstSeq)
        sendSlideTouchTarget(coordinator, host.webView, x: 120, y: 300, startEpochMs: 2_500)
        XCTAssertNotEqual(coordinator.activeSessionSeqForTesting, firstSeq)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)

        // Epoch delta beyond 80ms must be rejected even on an active touch.
        let toleranceCheckStart = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: 300, startUptime: toleranceCheckStart, startEpochMs: 3_000)
        XCTAssertFalse(tracker.updateTouchTarget(startEpochMs: 3_085, x: 260, y: 300, allowLeft: true, allowRight: true))
        XCTAssertTrue(tracker.updateTouchTarget(startEpochMs: 3_075, x: 260, y: 300, allowLeft: true, allowRight: true))
    }

    @MainActor
    func testDelayedFlickDuringProgrammaticTurnDoesNotBorrowTheNextTouch() throws {
        let host = MockSlideHost()
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: web.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }
        let context = makeContext(packageURL: "ebook://rapid", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": false, "themeBackground": "#ffffff", "reading": "ltr",
        ], webView: web)
        for page in 3...6 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "stable"
            ), anchorPage: 3)
        }
        coordinator.handleMessage([
            "action": "begin", "seq": 1, "sectionIndex": 0, "page": 3, "targetPage": 4,
            "totalPages": 10, "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false,
        ], webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 1, "commit": true], webView: web)
        let time = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: time, startEpochMs: 1000)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 30, nowUptime: time + 0.030)
        tracker.reset()
        tracker.beginSyntheticTouchForTesting(x: 280, y: 200, timeMs: 60, startUptime: time + 0.060, startEpochMs: 1060)
        XCTAssertNil(tracker.recentEndedTouch())
        // Both starts are inside the clock tolerance but the coordinates disambiguate them.
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1001)
        let chained = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertLessThan(chained, 0)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1001)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1001, allowLeft: false, allowRight: false)
        tracker.moveSyntheticTouchForTesting(x: 210, y: 200, timeMs: 75, nowUptime: time + 0.075)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, chained)
        sendSlideTouchTarget(coordinator, web, x: 280, y: 200, startEpochMs: 1061)
        XCTAssertNotEqual(try XCTUnwrap(coordinator.activeSessionSeqForTesting), chained)
        tracker.endSyntheticTouchForTesting(x: 110, y: 200, timeMs: 90, nowUptime: time + 0.090)
    }

    @MainActor
    func testTapResetCannotTransferPermissionOrRevocationToSwipeAtSamePosition() {
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 0, startEpochMs: 1000)
        tracker.endSyntheticTouchForTesting(x: 260, y: 200, timeMs: 20)
        tracker.reset()
        XCTAssertNil(tracker.lastEndedTouch)
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 60, startEpochMs: 1060)
        for allowed in [true, false] {
            XCTAssertFalse(tracker.updateTouchTarget(startEpochMs: 1065, x: 260, y: 200,
                                                     allowLeft: allowed, allowRight: allowed))
        }
        XCTAssertTrue(tracker.updateTouchTarget(startEpochMs: 1090, x: 260, y: 200, allowLeft: true, allowRight: true))
    }

    @MainActor
    func testInterveningTapCannotTransferADelayedTargetToThirdContact() {
        for allowed in [true, false] {
            let tracker = PassiveSlideTouchTrackerGestureRecognizer()
            let starts: [(CGFloat, Double)] = [(260, 0), (180, 50)]
            for (x, time) in starts {
                tracker.beginSyntheticTouchForTesting(x: x, y: 200, timeMs: time, startEpochMs: 1000 + time)
                tracker.endSyntheticTouchForTesting(x: x, y: 200, timeMs: time + 20, cancelled: true)
                tracker.reset()
            }
            tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 100, startEpochMs: 1100)
            XCTAssertFalse(tracker.updateTouchTarget(startEpochMs: 1065, x: 260, y: 200,
                                                     allowLeft: allowed, allowRight: allowed))
            XCTAssertTrue(tracker.updateTouchTarget(startEpochMs: 1101, x: 260, y: 200,
                                                    allowLeft: true, allowRight: true))
        }
    }

    @MainActor
    func testOlderContactCanVetoButNeverReplayAnEndedFlick() {
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 0, startEpochMs: 1000)
        tracker.endSyntheticTouchForTesting(x: 260, y: 200, timeMs: 20)
        tracker.reset()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 100, startEpochMs: 1100)
        tracker.endSyntheticTouchForTesting(x: 120, y: 200, timeMs: 120)
        tracker.reset()
        tracker.beginSyntheticTouchForTesting(x: 180, y: 200, timeMs: 180, startEpochMs: 1180)
        func match(_ timestamp: Double) -> Bool {
            tracker.matchEndedTouchTarget(startEpochMs: timestamp, x: 260, y: 200,
                                           allowLeft: true, allowRight: true) != nil
        }
        XCTAssertFalse(match(1000))
        XCTAssertFalse(match(1065), "The first contact can still explain this report for the middle flick")
        XCTAssertTrue(match(1101))
        XCTAssertFalse(match(1101))
    }

    @MainActor
    func testEndedTargetRequiresExactRetainedContactIdentity() {
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 0, startEpochMs: 1000)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 24)
        // A replaced contact has a start but no corresponding release.
        tracker.beginSyntheticTouchForTesting(x: 210, y: 200, timeMs: 50, startEpochMs: 1050)
        tracker.beginSyntheticTouchForTesting(x: 180, y: 200, timeMs: 100, startEpochMs: 1100)
        XCTAssertNil(tracker.matchEndedTouchTarget(
            startEpochMs: 1051, x: 210, y: 200, allowLeft: true, allowRight: true
        ))
    }

    @MainActor
    func testDelayedTargetCannotClaimNewerEndedFlickOrCrossInvalidation() {
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let time = CACurrentMediaTime()
        func begin(_ ms: Double) {
            tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: ms,
                startUptime: time + ms / 1000, startEpochMs: 1000 + ms)
        }
        func match(_ ms: Double) -> Bool {
            tracker.matchEndedTouchTarget(startEpochMs: 1000 + ms, x: 260, y: 200,
                allowLeft: true, allowRight: true) != nil
        }
        begin(0)
        tracker.endSyntheticTouchForTesting(x: 120, y: 200, timeMs: 24, nowUptime: time + 0.024)
        begin(50)
        tracker.endSyntheticTouchForTesting(x: 130, y: 200, timeMs: 74, nowUptime: time + 0.074)
        XCTAssertFalse(match(0))
        XCTAssertFalse(match(65), "The first flick's target can be delayed by 65 ms")
        XCTAssertTrue(match(85), "Only the second flick is within the 80 ms tolerance")
        XCTAssertFalse(match(85))
        begin(100)
        tracker.endSyntheticTouchForTesting(x: 140, y: 200, timeMs: 124, nowUptime: time + 0.124)
        begin(150)
        tracker.invalidateTouchTarget()
        XCTAssertFalse(match(100))
        XCTAssertFalse(tracker.updateTouchTarget(startEpochMs: 1150, x: 260, y: 200, allowLeft: true, allowRight: true))
    }
#endif

}
#endif
