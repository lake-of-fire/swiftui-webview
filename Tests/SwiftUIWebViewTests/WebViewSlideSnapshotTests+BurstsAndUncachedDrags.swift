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
#if DEBUG
    @MainActor
    func testIncomingSlideCardHoldsSourceMarkReadNavHiddenAndNotifiesHighlightRevealBeforeCoverLift() async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: true,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 2,
            totalBookPages: 10,
            topInset: 59,
            bottomPadding: 73,
            showsMarkReadButton: true,
            hidesMarkReadWhenNavHidden: false,
            currentPageIsRead: false,
            currentPageCanUnmark: false,
            liveNavigationHidden: false,
            markReadBottomPadding: 27,
            isDarkMode: false
        )
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("manabiFinishNativeSlide") || body.contains("manabiCommitNativeChainedTurn") {
                return [
                    "ok": true,
                    "moved": true,
                    "reading": "ltr",
                    "liveNavHidden": true,
                    "sectionIndex": 0,
                    "pageIndex": 2,
                    "totalPages": 10,
                    "trackingSignature": "sig-1",
                    "hasPrevSection": false,
                    "hasNextSection": true,
                    "hasHorizontalNestedScrollers": false,
                    "highlightTransition": 7,
                    "highlightTransitionFromHidden": false,
                    "highlightTransitionToHidden": true
                ]
            }
            return ["ok": true]
        }

        let context = makeContext(
            packageURL: "ebook://mark-read-highlight-sync",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: web.bounds.size
        )
        coordinator.storeSnapshotForTesting(
            makeTestImage(),
            for: .init(context: context, pageIndex: 1, capturedNavHidden: false, trackingSignature: "sig-1"),
            anchorPage: 1
        )
        coordinator.storeSnapshotForTesting(
            makeTestImage(),
            for: .init(context: context, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"),
            anchorPage: 1
        )
        coordinator.handleMessage([
            "action": "stateReady",
            "packageURL": "ebook://mark-read-highlight-sync",
            "presentationSignature": "light",
            "sectionIndex": 0,
            "pageIndex": 1,
            "totalPages": 10,
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": true,
            "viewportWidth": Double(web.bounds.width),
            "viewportHeight": Double(web.bounds.height),
            "paperColor": "#ffffff",
            "liveNavHidden": false,
            "trackingSignature": "sig-1",
            "hasHorizontalNestedScrollers": false
        ], webView: web)
        coordinator.recordPageReadStateForTesting(isRead: false, canUnmark: false, forPage: 1, context: context, trackingSignature: "sig-1")
        coordinator.recordPageReadStateForTesting(isRead: false, canUnmark: false, forPage: 2, context: context, trackingSignature: "sig-1")

        let t0 = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 200, timeMs: 16, nowUptime: t0 + 0.016)

        // Incoming card for page 2 (forward turn from navHidden=false -> true) must keep
        // unread Mark Read face in sourceNavHidden (false, 43pt) matching the staged highlights.
        XCTAssertEqual(overlay.overSheetView.markReadFace?.navigationHidden, false)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.navigationHidden, false)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.diameter, EBookMarkReadFace.controlSize)

        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: 32, nowUptime: t0 + 0.032)
        for _ in 0..<120 where host.slideHighlightTransitionEvents.isEmpty {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(
            host.slideHighlightTransitionEvents,
            [EBookSlideHighlightRevealTransition(fromHidden: false, toHidden: true)]
        )
        guard let highlightIdx = host.orderedSlideCallbacks.firstIndex(of: "highlight:false->true"),
              let inactiveIdx = host.orderedSlideCallbacks.lastIndex(of: "active:false") else {
            return XCTFail("Expected highlight reveal before cover lift, got \(host.orderedSlideCallbacks)")
        }
        XCTAssertLessThan(highlightIdx, inactiveIdx,
                          "Highlight transition must be staged on host immediately before slide cover lifts")
    }

    @MainActor
    func testRapidFiveSwipeBurstCoalescesIntermediateCommitsAndPreservesCancelRollback() async throws {
        try await exerciseRapidFiveSwipeBurst(heldDrags: false)
    }

    @MainActor
    func testRapidMovingContactsChainBeforeReleaseEvenWithDelayedTouchTargets() async throws {
        try await exerciseRapidFiveSwipeBurst(heldDrags: true)
    }

    @MainActor
    func exerciseRapidFiveSwipeBurst(heldDrags: Bool) async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let context = makeContext(packageURL: "ebook://rapid-five-burst", sectionIndex: 0,
                                  totalPages: 12, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...3 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }
        var committedPages: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn"),
               let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) {
                committedPages.append(page)
                let dir = (args["direction"] as? NSNumber)?.intValue ?? (args["direction"] as? Int) ?? 1
                return [
                    "ok": true, "committed": true, "moved": true,
                    "sectionIndex": 0, "pageIndex": page, "totalPages": 12,
                    "liveNavHidden": dir > 0, "trackingSignature": "sig-0",
                    "hasPrevSection": true, "hasNextSection": true,
                ]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 12,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        // Rapid 5-swipe forward burst (pages 2 -> 3 -> 4 -> 5 -> 6 -> 7) outrunning cache at same thumb spot.
        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        for step in 0..<5 {
            let offsetMs = Double(step) * 65.0
            let startUptime = t0 + offsetMs / 1000.0
            let startEpoch = baseEpochMs + offsetMs
            tracker.beginSyntheticTouchForTesting(x: 300, y: 420, timeMs: offsetMs, startUptime: startUptime, startEpochMs: startEpoch)
            if heldDrags && !step.isMultiple(of: 2) {
                tracker.moveSyntheticTouchForTesting(x: 265, y: 420, timeMs: offsetMs + 9, nowUptime: startUptime + 0.009)
            }
            sendSlideTouchTarget(coordinator, web, x: 300, y: 420, startEpochMs: startEpoch + 3)
            if heldDrags || step == 0 {
                tracker.moveSyntheticTouchForTesting(x: 200, y: 420, timeMs: offsetMs + 14, nowUptime: startUptime + 0.014)
            }
            if heldDrags {
                tracker.moveSyntheticTouchForTesting(x: 155, y: 420, timeMs: offsetMs + 35, nowUptime: startUptime + 0.035)
                XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3 + step,
                               "Drag \(step + 1) must take over before lift-off")
            }
            let durationMs = heldDrags ? 55.0 : 28.0
            tracker.endSyntheticTouchForTesting(x: 100, y: 420, timeMs: offsetMs + durationMs, nowUptime: startUptime + durationMs / 1000)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3 + step,
                           "Swipe \(step + 1) of 5 must respond immediately without dropping")
        }
        await Task.yield()
        XCTAssertTrue(committedPages.isEmpty,
                      "Rapid same-section burst must defer intermediate JS commits instead of starving WebKit, got \(committedPages)")

        // Let the final page 7 settle and verify ONE single coalesced commit fires directly to page 7.
        for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || committedPages.isEmpty {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(committedPages, [7], "5-swipe burst must coalesce into one JS commit for page 7")
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 7)

        // Now chain backward 7 -> 6 -> 5 (deferring 6), then drag 5 -> 4 and CANCEL back to 5.
        // For held drags, isolate the second (uncached) drag from a
        // nav-style refresh on the first one.
        for page in [5, 6, 7] where !heldDrags || page != 5 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: heldDrags || page == 7, trackingSignature: "sig-0"
            ), anchorPage: 7)
        }
        let tBack = CACurrentMediaTime()
        let backEpoch = Date().timeIntervalSince1970 * 1000.0
        // Swipe back 7 -> 6
        tracker.beginSyntheticTouchForTesting(x: 90, y: 420, timeMs: 0, startUptime: tBack, startEpochMs: backEpoch)
        sendSlideTouchTarget(coordinator, web, x: 90, y: 420, startEpochMs: backEpoch + 2)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 420, timeMs: 14, nowUptime: tBack + 0.014)
        tracker.endSyntheticTouchForTesting(x: 290, y: 420, timeMs: 28, nowUptime: tBack + 0.028)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 6)
        // Swipe back 6 -> 5 (defers 6)
        tracker.beginSyntheticTouchForTesting(x: 90, y: 420, timeMs: 65, startUptime: tBack + 0.065, startEpochMs: backEpoch + 65)
        if heldDrags {
            tracker.moveSyntheticTouchForTesting(x: 125, y: 420, timeMs: 75, nowUptime: tBack + 0.075)
        }
        sendSlideTouchTarget(coordinator, web, x: 90, y: 420, startEpochMs: backEpoch + 67)
        if heldDrags {
            tracker.moveSyntheticTouchForTesting(x: 210, y: 420, timeMs: 98, nowUptime: tBack + 0.098)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 5)
            XCTAssertTrue(coordinator.isPeekActiveForTesting,
                          "An idle reverse miss should start painting page 5")
            XCTAssertGreaterThan(abs(overlay.underSheetView.transform.tx), 0,
                                 "Capture must not pin the drag at its origin")
        }
        tracker.endSyntheticTouchForTesting(x: 290, y: 420, timeMs: heldDrags ? 120 : 93, nowUptime: tBack + (heldDrags ? 0.120 : 0.093))
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 5)
        // Drag 5 -> 4 slightly and cancel back to 5
        tracker.beginSyntheticTouchForTesting(x: 90, y: 420, timeMs: 130, startUptime: tBack + 0.130, startEpochMs: backEpoch + 130)
        sendSlideTouchTarget(coordinator, web, x: 90, y: 420, startEpochMs: backEpoch + 132)
        tracker.moveSyntheticTouchForTesting(x: 130, y: 420, timeMs: 146, nowUptime: tBack + 0.146)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        tracker.endSyntheticTouchForTesting(x: 100, y: 420, timeMs: 180, nowUptime: tBack + 0.180, cancelled: true)

        for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || committedPages.count < 2 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(committedPages, [7, 5], "Cancelling 5 -> 4 after deferred backward chain must commit page 5 instead of snapping back to page 7")
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 5)
    }

    @MainActor
    func testChainingPreemptsAwaitingCommittedPaintAndBoundedTimeoutCompletesTurn() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost(frame: window.bounds)
        host.enablesImmediateNativeIdleTouchSlide = true
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer { host.webView.removeFromSuperview(); window.isHidden = true }

        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }

        let context = makeContext(packageURL: "ebook://paint-hold-preempt", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": context.packageURL,
            "sectionIndex": 0, "pageIndex": 4, "totalPages": 10, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "s", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: host.webView)
        // Page 4 exact, page 3 stale navHidden (triggers waitingForNeighborPaint on reverse flick).
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 4, capturedNavHidden: true, trackingSignature: "s"
        ), anchorPage: 4)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 3, capturedNavHidden: false, trackingSignature: "s"
        ), anchorPage: 4)

        let peekGate = AsyncStream<Void>.makeStream()
        defer { peekGate.continuation.finish() }
        var peekStarted = false
        var committedTargets: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginSilentSnapshotPeek") {
                peekStarted = true
                for await _ in peekGate.stream { break }
                return ["ok": false, "reason": "unavailable"]
            }
            if body.contains("manabiCommitNativeChainedTurn"),
               let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) {
                committedTargets.append(page)
                return ["ok": true, "committed": true, "moved": true,
                        "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": false, "trackingSignature": "s",
                        "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }

        // Part A: Reverse flick 4 -> 3 enters awaitingCommittedPaint while peek is suspended.
        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 80, y: 240, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
        sendSlideTouchTarget(coordinator, host.webView, x: 80, y: 240, startEpochMs: epoch0 + 2)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 240, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 310, y: 240, timeMs: 32, nowUptime: t0 + 0.032)
        for _ in 0..<40 where !peekStarted {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(peekStarted)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)
        XCTAssertTrue(coordinator.canStartNativeChainedSlideNow(),
                      "awaitingCommittedPaint must allow rapid follow-up swipe to preempt and chain")

        // Follow-up reverse swipe 3 -> 2 must immediately preempt the held paint capture.
        let t1 = t0 + 0.065
        let epoch1 = epoch0 + 65
        tracker.beginSyntheticTouchForTesting(x: 80, y: 240, timeMs: 65, startUptime: t1, startEpochMs: epoch1)
        sendSlideTouchTarget(coordinator, host.webView, x: 80, y: 240, startEpochMs: epoch1 + 2)
        tracker.endSyntheticTouchForTesting(x: 310, y: 240, timeMs: 90, nowUptime: t1 + 0.025)
        XCTAssertEqual(coordinator.activeSessionPageForTesting, 3)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 2,
                       "Next reverse swipe must advance to page 2 instead of being ignored during waitingForNeighborPaint")

        // Let page 2 commit cleanly.
        peekGate.continuation.finish()
        for _ in 0..<80 where coordinator.activeSessionSeqForTesting != nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(committedTargets, [2])

        // Part B: A single reverse turn stuck in waitingForNeighborPaint must release after the
        // bounded paint-hold timeout and COMMIT the turn instead of freezing or cancelling it.
        let stalledGate = AsyncStream<Void>.makeStream()
        defer { stalledGate.continuation.finish() }
        coordinator.neighborPaintHoldTimeoutNanosecondsForTesting = 40_000_000
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 2, capturedNavHidden: false, trackingSignature: "s"
        ), anchorPage: 2)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 1, capturedNavHidden: true, trackingSignature: "s"
        ), anchorPage: 2)
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginSilentSnapshotPeek") {
                for await _ in stalledGate.stream { break }
                return ["ok": false, "reason": "unavailable"]
            }
            if body.contains("manabiCommitNativeChainedTurn"),
               let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) {
                committedTargets.append(page)
                return ["ok": true, "committed": true, "moved": true,
                        "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": false, "trackingSignature": "s",
                        "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }
        let t2 = CACurrentMediaTime()
        let epoch2 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 80, y: 240, timeMs: 0, startUptime: t2, startEpochMs: epoch2)
        sendSlideTouchTarget(coordinator, host.webView, x: 80, y: 240, startEpochMs: epoch2 + 2)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 240, timeMs: 16, nowUptime: t2 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 310, y: 240, timeMs: 32, nowUptime: t2 + 0.032)

        for _ in 0..<80 where committedTargets.count < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(committedTargets, [2, 1],
                       "Bounded neighbor paint-hold timeout must complete and commit the turn instead of cancelling")
    }

    @MainActor
    func testRapidSameSpotThumbFlicksUnderEightyMsDoNotCollideAsAmbiguous() {
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let t0 = CACurrentMediaTime()

        // Flick 1 begins at (300, 500), ends at 28ms.
        tracker.beginSyntheticTouchForTesting(x: 300, y: 500, timeMs: 0, startUptime: t0, startEpochMs: 1000)
        tracker.endSyntheticTouchForTesting(x: 120, y: 500, timeMs: 28, nowUptime: t0 + 0.028)

        // Flick 2 begins 65ms later at the exact same thumb spot BEFORE Flick 1's touchTarget arrives.
        tracker.beginSyntheticTouchForTesting(x: 300, y: 500, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: 1065)

        // Flick 1's touchTarget (1004ms) cannot belong to Flick 2 (1065ms, 61ms in the future) and must match Flick 1.
        let ended = tracker.matchEndedTouchTarget(
            startEpochMs: 1004, x: 300, y: 500, allowLeft: true, allowRight: true, nowUptime: t0 + 0.070
        )
        XCTAssertNotNil(ended, "Flick 1's target must not collide as ambiguous with a newer contact 61ms later")

        // Flick 2's touchTarget (1068ms) must then cleanly match Flick 2 without colliding with resolved Flick 1.
        XCTAssertTrue(
            tracker.updateTouchTarget(startEpochMs: 1068, x: 300, y: 500, allowLeft: true, allowRight: true),
            "Flick 2's target must resolve cleanly after Flick 1 matched"
        )
    }

    @MainActor
    func testPaperBackedChainCanCrossChapterBoundary() async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        // Section has 6 totalPages (readable pages 1..4). Seed only pages 2 & 3 so page 4 is a paper miss.
        let context = makeContext(packageURL: "ebook://paper-cross-chapter", sectionIndex: 0,
                                  totalPages: 6, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...3 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                return ["ok": true, "committed": true, "moved": true,
                        "sectionIndex": 1, "pageIndex": 1, "totalPages": 8,
                        "liveNavHidden": false, "trackingSignature": "sig-1",
                        "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 6,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        // Swipe 1: 2 -> 3 (cached)
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 14, nowUptime: t0 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 28, nowUptime: t0 + 0.028)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        // Swipe 2: 3 -> 4 (page 4 is uncached last readable page -> paper-backed card)
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: epoch0 + 200)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: epoch0 + 202)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 90, nowUptime: t0 + 0.090)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)

        // Swipe 3: 4 -> next chapter (crossChapter off a paper-backed card must succeed, not REJECTED_NO_CUR!)
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 130, startUptime: t0 + 0.130, startEpochMs: epoch0 + 400)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: epoch0 + 402)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 155, nowUptime: t0 + 0.155)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter,
                       "Rapid paper-backed chain reaching the last page must be able to chain into the next chapter")
    }

    @MainActor
    func testChainingCachedPagesSucceedsDuringInterruptedHarvestRestore() async throws {
        try await checkInterruptedHarvestDrag(direction: 1, cached: true)
    }

    @MainActor
    func testMissingNeighborAcceptsMovingContactsInBothDirectionsBeforeHarvestRestores() async throws {
        for direction in [1, -1] {
            try await checkInterruptedHarvestDrag(direction: direction, cached: false)
        }
    }

    @MainActor
    func checkInterruptedHarvestDrag(direction: Int, cached: Bool) async throws {
        let base = direction > 0 ? 2 : 6
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        let peekGate = AsyncStream<Void>.makeStream()
        let restoreGate = AsyncStream<Void>.makeStream()
        defer {
            peekGate.continuation.finish()
            restoreGate.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }

        var sawPeek = false
        var events: [String] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("canRunSilentSnapshotHarvest") {
                return ["ok": true, "packageURL": "ebook://chain-restore", "sectionIndex": 0, "pageIndex": base,
                        "totalPages": 10, "liveNavHidden": true, "presentationSignature": "light",
                        "trackingSignature": "sig-1"]
            }
            if body.contains("beginSilentSnapshotPeek") {
                sawPeek = true
                for await _ in peekGate.stream { break }
                return ["ok": false]
            }
            if body.contains("endSilentSnapshotPeek") {
                for await _ in restoreGate.stream { break }
                events.append("restoreCompleted")
                return ["ok": true]
            }
            if body.contains("manabiCommitNativeChainedTurn"),
               let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) {
                events.append("commit:\(page)")
                return ["ok": true, "committed": true, "moved": true,
                        "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-1",
                        "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }

        let ctx = makeContext(packageURL: "ebook://chain-restore", sectionIndex: 0, totalPages: 10,
                              presentationSignature: "light", viewportSize: web.bounds.size)
        for page in base...(base + (cached ? 2 : 0)) {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-1"
            ), anchorPage: base)
        }
        if !cached && direction < 0 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: base - 1, capturedNavHidden: true, trackingSignature: "obsolete"
            ), anchorPage: base)
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": base, "totalPages": 10, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "sig-1", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: web)

        let deadline = CACurrentMediaTime() + 3.0
        while !sawPeek && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sawPeek)

        // Keep the restore suspended through two contacts. Check the moving
        // sheet before lift-off, independently of the final navigation receipt.
        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        var timings: [Double] = []
        for step in 1...2 {
            let offset = Double(step - 1) * 90
            let start = t0 + offset / 1000
            let x: CGFloat = direction > 0 ? 300 : 90
            let sign = CGFloat(direction)
            tracker.beginSyntheticTouchForTesting(x: x, y: 200, timeMs: offset,
                startUptime: start, startEpochMs: epoch0 + offset)
            let began = CACurrentMediaTime()
            tracker.moveSyntheticTouchForTesting(x: x - sign * 95, y: 200,
                timeMs: offset + 14, nowUptime: start + 0.014)
            sendSlideTouchTarget(coordinator, web, x: Double(x), y: 200, startEpochMs: epoch0 + offset + 2)
            timings.append((CACurrentMediaTime() - began) * 1000)
            XCTAssertTrue(coordinator.isRestoringInterruptedHarvestForTesting)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, base + step * direction)
            XCTAssertTrue(overlay.isCurtainHidden)
            if !cached && direction < 0 {
                let intermediate = step == 1 ? overlay.overSheetView : overlay.underSheetView
                XCTAssertNil(intermediate.imageView.image, "A second drag must not resurrect stale highlights")
            }
            XCTAssertGreaterThan(abs(overlay.underSheetView.transform.tx), 1)
            tracker.endSyntheticTouchForTesting(x: x - sign * 210, y: 200,
                timeMs: offset + 45, nowUptime: start + 0.045)
            await Task.yield()
            XCTAssertTrue(events.isEmpty)
        }
        let report = XCTAttachment(string: "direction=\(direction) cached=\(cached) claimMs=\(timings)")
        report.name = "Swipe during restore \(direction)"
        report.lifetime = .keepAlways
        add(report)

        // Release restore and verify the coalesced commit runs cleanly AFTER restore completes.
        restoreGate.continuation.finish()
        peekGate.continuation.finish()
        for _ in 0..<120 where events.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(events, ["restoreCompleted", "commit:\(base + 2 * direction)"])
    }

    @MainActor
    func testCancelAfterDroppingQueuedCommitDuringRestoreCommitsBasePage() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost(frame: window.bounds)
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.addSubview(web)
        window.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        let peekGate = AsyncStream<Void>.makeStream()
        let restoreGate = AsyncStream<Void>.makeStream()
        defer {
            peekGate.continuation.finish()
            restoreGate.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }

        var sawPeek = false
        var events: [String] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("canRunSilentSnapshotHarvest") {
                return ["ok": true, "packageURL": "ebook://chain-restore-cancel", "sectionIndex": 0, "pageIndex": 2,
                        "totalPages": 10, "liveNavHidden": true, "presentationSignature": "light",
                        "trackingSignature": "sig-1"]
            }
            if body.contains("beginSilentSnapshotPeek") {
                sawPeek = true
                for await _ in peekGate.stream { break }
                return ["ok": false]
            }
            if body.contains("endSilentSnapshotPeek") {
                for await _ in restoreGate.stream { break }
                events.append("restoreCompleted")
                return ["ok": true]
            }
            if body.contains("manabiCommitNativeChainedTurn"),
               let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) {
                events.append("commit:\(page)")
                return ["ok": true, "committed": true, "moved": true,
                        "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-1",
                        "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }

        let ctx = makeContext(packageURL: "ebook://chain-restore-cancel", sectionIndex: 0, totalPages: 10,
                              presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...4 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-1"
            ), anchorPage: 2)
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "sig-1", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: web)

        let deadline = CACurrentMediaTime() + 3.0
        while !sawPeek && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sawPeek)

        // Swipe 1 (2 -> 3) interrupts idle harvest and immediately finishes settle (returnRealDisplayLink == false),
        // entering covering and suspending the commit pipeline on pendingRestore before popping page 3.
        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: epoch0 + 2)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 14, nowUptime: t0 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 28, nowUptime: t0 + 0.028)
        XCTAssertTrue(coordinator.isRestoringInterruptedHarvestForTesting)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        // Drag 3 -> 4 drops the unstarted queued page 3 commit while restore is still suspended,
        // then cancels back to page 3. Rollback must re-enqueue page 3 instead of assuming it is still in flight.
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: epoch0 + 65)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: epoch0 + 67)
        tracker.moveSyntheticTouchForTesting(x: 250, y: 200, timeMs: 80, nowUptime: t0 + 0.080)
        XCTAssertEqual(coordinator.activeSessionPageForTesting, 3)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        tracker.endSyntheticTouchForTesting(x: 295, y: 200, timeMs: 100, nowUptime: t0 + 0.100, cancelled: true)

        restoreGate.continuation.finish()
        peekGate.continuation.finish()
        for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || events.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(events, ["restoreCompleted", "commit:3"],
                       "Cancelling after dropping an unstarted queued commit must re-enqueue basePage so WebView does not snap back")
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 3)
    }

    @MainActor
    func testRapidChainedCommitsClearStaleHighlightTransitionAndSyncSamePageReversal() async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let ctx = makeContext(packageURL: "ebook://chained-highlight-sync", sectionIndex: 0, totalPages: 10,
                              presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 1...3 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-1"
            ), anchorPage: 1)
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 1, "totalPages": 10, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "sig-1", "reading": "ltr",
            "hasPrevSection": false, "hasNextSection": true,
        ], webView: web)

        // Part A: Rapid reversal p1(navHidden=true) -> p2(deferred) -> p1(dir=-1) commits targetPage=1
        // with sourceNavHidden=true and direction=-1. When JS returns moved=false with updated
        // liveNavHidden=false + highlightTransition(true->false), cover lift must notify the reveal.
        var commitPayloads: [[String: Any]] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                commitPayloads.append(args)
                return [
                    "ok": true, "committed": true, "moved": false,
                    "sectionIndex": 0, "pageIndex": 1, "totalPages": 10,
                    "liveNavHidden": false, "trackingSignature": "sig-1",
                    "hasPrevSection": false, "hasNextSection": true,
                    "highlightTransition": 11,
                    "highlightTransitionFromHidden": true,
                    "highlightTransitionToHidden": false,
                ]
            }
            return ["ok": true]
        }

        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        // Swipe 1: p1 -> p2 (forward, navHidden true -> true)
        tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch0 + 2)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 14, nowUptime: t0 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 28, nowUptime: t0 + 0.028)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 2)

        // Swipe 2: p2 -> p1 (backward reversal, defers p2 commit)
        tracker.beginSyntheticTouchForTesting(x: 90, y: 300, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: epoch0 + 65)
        sendSlideTouchTarget(coordinator, web, x: 90, y: 300, startEpochMs: epoch0 + 67)
        tracker.endSyntheticTouchForTesting(x: 300, y: 300, timeMs: 90, nowUptime: t0 + 0.090)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 1)

        for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || commitPayloads.isEmpty {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(commitPayloads.count, 1)
        XCTAssertEqual((commitPayloads[0]["targetPage"] as? NSNumber)?.intValue ?? (commitPayloads[0]["targetPage"] as? Int), 1)
        XCTAssertEqual((commitPayloads[0]["direction"] as? NSNumber)?.intValue ?? (commitPayloads[0]["direction"] as? Int), -1)
        XCTAssertEqual(commitPayloads[0]["sourceNavHidden"] as? Bool, true)
        XCTAssertEqual(
            host.slideHighlightTransitionEvents,
            [EBookSlideHighlightRevealTransition(fromHidden: true, toHidden: false)]
        )

        // Part B: Commit 1 (p1 -> p2, false -> true) returns a highlightTransition while Commit 2
        // (p2 -> p3, true -> true) chains behind it and returns no highlightTransition.
        // Lifting p3's cover must NOT replay Commit 1's stale false->true highlight transition.
        host.slideHighlightTransitionEvents.removeAll()
        commitPayloads.removeAll()
        let firstCommitGate = AsyncStream<Void>.makeStream()
        defer { firstCommitGate.continuation.finish() }
        var firstCommitStarted = false
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                commitPayloads.append(args)
                let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) ?? 2
                if page == 2 {
                    firstCommitStarted = true
                    for await _ in firstCommitGate.stream { break }
                    return [
                        "ok": true, "committed": true, "moved": true,
                        "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-1",
                        "hasPrevSection": false, "hasNextSection": true,
                        "highlightTransition": 21,
                        "highlightTransitionFromHidden": false,
                        "highlightTransitionToHidden": true,
                    ]
                }
                return [
                    "ok": true, "committed": true, "moved": true,
                    "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                    "liveNavHidden": true, "trackingSignature": "sig-1",
                    "hasPrevSection": false, "hasNextSection": true,
                ]
            }
            return ["ok": true]
        }

        // Force p1 -> p2 to commit immediately (no real display link) so it is in-flight when p2 -> p3 chains.
        host.returnRealDisplayLink = false
        let t1 = CACurrentMediaTime()
        let epoch1 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 0, startUptime: t1, startEpochMs: epoch1)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch1 + 2)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 14, nowUptime: t1 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 28, nowUptime: t1 + 0.028)
        for _ in 0..<40 where !firstCommitStarted {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(firstCommitStarted)

        // Chain p2 -> p3 while p1 -> p2 commit is still in flight.
        tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 65, startUptime: t1 + 0.065, startEpochMs: epoch1 + 65)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch1 + 67)
        tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 90, nowUptime: t1 + 0.090)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        firstCommitGate.continuation.finish()
        for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || commitPayloads.count < 2 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(commitPayloads.count, 2)
        XCTAssertEqual(commitPayloads[1]["sourceNavHidden"] as? Bool, true)
        XCTAssertTrue(host.slideHighlightTransitionEvents.isEmpty,
                      "Subsequent chained commit without a highlight transition must clear stale pendingHighlightTransition, got \(host.slideHighlightTransitionEvents)")
    }

    @MainActor
    func testRejectedChainedTurnClearsPriorPendingHighlightTransitionBeforeCoverLift() async {
        for reason in ["paintSuperseded", "sectionChanged"] {
            let host = MockSlideHost()
            host.returnRealDisplayLink = false
            host.enablesImmediateNativeIdleTouchSlide = true
            let web = host.webView
            web.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let window = UIWindow(frame: web.frame)
            window.addSubview(web)
            window.makeKeyAndVisible()
            defer {
                web.removeFromSuperview()
                window.isHidden = true
            }

            let overlay = RecordingSlideOverlay()
            let tracker = PassiveSlideTouchTrackerGestureRecognizer()
            let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
            defer { coordinator.teardown() }

            let ctx = EBookSlideSnapshotContext(
                packageURL: "ebook://rejected-highlight-\(reason)",
                sectionIndex: 0,
                totalPages: 10,
                presentationSignature: "light",
                viewportSize: web.bounds.size
            )
            coordinator.handleMessage([
                "action": "stateReady",
                "enabled": true,
                "packageURL": ctx.packageURL,
                "sectionIndex": 0,
                "pageIndex": 1,
                "totalPages": 10,
                "liveNavHidden": false,
                "presentationSignature": "light",
                "trackingSignature": "sig-1",
                "themeBackground": "#ffffff",
                "reading": "ltr",
                "hasPrevSection": false,
                "hasNextSection": true,
            ], webView: web)
            for page in 1...3 {
                coordinator.storeSnapshotForTesting(
                    makeTestImage(),
                    for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 1, trackingSignature: "sig-1"),
                    anchorPage: 1
                )
            }

            let firstCommitGate = AsyncStream<Void>.makeStream()
            defer { firstCommitGate.continuation.finish() }
            var firstCommitStarted = false
            var commitPayloads: [[String: Any]] = []
            coordinator.callAsyncJSOverrideForTesting = { body, args in
                if body.contains("manabiCommitNativeChainedTurn") {
                    commitPayloads.append(args)
                    let page = (args["targetPage"] as? NSNumber)?.intValue ?? (args["targetPage"] as? Int) ?? 2
                    if page == 2 {
                        firstCommitStarted = true
                        for await _ in firstCommitGate.stream { break }
                        return [
                            "ok": true, "committed": true, "moved": true,
                            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
                            "liveNavHidden": true, "trackingSignature": "sig-1",
                            "hasPrevSection": false, "hasNextSection": true,
                            "highlightTransition": 31,
                            "highlightTransitionFromHidden": false,
                            "highlightTransitionToHidden": true,
                        ]
                    }
                    return [
                        "ok": true, "committed": false, "moved": false, "reason": reason,
                        "sectionIndex": reason == "sectionChanged" ? 1 : 0,
                        "pageIndex": 1, "totalPages": 10,
                        "liveNavHidden": false, "trackingSignature": "stale",
                    ]
                }
                return ["ok": true]
            }

            let t0 = CACurrentMediaTime()
            let epoch0 = Date().timeIntervalSince1970 * 1000.0
            tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
            sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch0 + 2)
            tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 14, nowUptime: t0 + 0.014)
            tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 28, nowUptime: t0 + 0.028)
            for _ in 0..<40 where !firstCommitStarted {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertTrue(firstCommitStarted, "Expected initial chained commit to start for \(reason)")

            // Chain p2 -> p3 while p1 -> p2 commit is still in flight.
            tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 65, startUptime: t0 + 0.065, startEpochMs: epoch0 + 65)
            sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch0 + 67)
            tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 90, nowUptime: t0 + 0.090)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

            firstCommitGate.continuation.finish()
            for _ in 0..<120 where coordinator.activeSessionSeqForTesting != nil || commitPayloads.count < 2 {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(commitPayloads.count, 2, "Expected both commits to run for \(reason)")
            XCTAssertTrue(
                host.slideHighlightTransitionEvents.isEmpty,
                "Rejected (\(reason)) chained turn must clear prior pendingHighlightTransition before cover lift, got \(host.slideHighlightTransitionEvents)"
            )
            XCTAssertTrue(coordinator.isPendingForceStateSyncHarvestForTesting)
        }
    }

    @MainActor
    func testPipelineAbortClearsStalePendingHighlightTransitionOnSafetyTimeoutAndForcedCancel() async {
        for abortMode in ["safetyTimeout", "forcedCancel"] {
            let host = MockSlideHost()
            host.returnRealDisplayLink = false
            let web = host.webView
            web.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let window = UIWindow(frame: web.frame)
            window.addSubview(web)
            window.makeKeyAndVisible()
            defer {
                web.removeFromSuperview()
                window.isHidden = true
            }

            let coordinator = EBookNativeSlideCoordinator(
                host: host,
                overlayView: RecordingSlideOverlay(),
                touchTracker: PassiveSlideTouchTrackerGestureRecognizer()
            )
            defer { coordinator.teardown() }

            let ctx = EBookSlideSnapshotContext(
                packageURL: "ebook://abort-\(abortMode)",
                sectionIndex: 0,
                totalPages: 10,
                presentationSignature: "light",
                viewportSize: web.bounds.size
            )
            coordinator.handleMessage([
                "action": "stateReady",
                "enabled": true,
                "packageURL": ctx.packageURL,
                "sectionIndex": 0,
                "pageIndex": 1,
                "totalPages": 10,
                "liveNavHidden": false,
                "presentationSignature": "light",
                "trackingSignature": "sig-1",
                "themeBackground": "#ffffff",
                "reading": "ltr",
                "hasPrevSection": false,
                "hasNextSection": true,
            ], webView: web)
            coordinator.storeSnapshotForTesting(
                makeTestImage(),
                for: .init(context: ctx, pageIndex: 1, capturedNavHidden: false, trackingSignature: "sig-1"),
                anchorPage: 1
            )
            coordinator.storeSnapshotForTesting(
                makeTestImage(),
                for: .init(context: ctx, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-1"),
                anchorPage: 1
            )
            coordinator.handleMessage([
                "action": "begin",
                "seq": 55,
                "sectionIndex": 0,
                "page": 1,
                "targetPage": 2,
                "totalPages": 10,
                "direction": 1,
                "reading": "ltr",
                "kind": "sameSection",
                "isTouch": false,
            ], webView: web)
            // Arm a pendingHighlightTransition from an earlier commit while cover is still up.
            coordinator.applyJSCommitResultForTesting([
                "ok": true, "committed": true, "moved": true,
                "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
                "liveNavHidden": true, "trackingSignature": "sig-1",
                "highlightTransition": 77,
                "highlightTransitionFromHidden": false,
                "highlightTransitionToHidden": true,
            ], committed: true, kind: .sameSection, direction: 1, expectedTargetPage: 2, commitContext: ctx, shouldUpdateRingBuffer: false)

            if abortMode == "safetyTimeout" {
                coordinator.fireSafetyTimeoutForTesting(seq: 55)
            } else {
                coordinator.handleMessage(["action": "cancel", "force": true], webView: web)
            }
            XCTAssertNil(coordinator.activeSessionSeqForTesting)
            XCTAssertTrue(
                host.slideHighlightTransitionEvents.isEmpty,
                "\(abortMode) must clear stale pendingHighlightTransition before lifting the cover, got \(host.slideHighlightTransitionEvents)"
            )
        }
    }

    @MainActor
    func testRejectedOverlappedCommitPreventsChainingOffSameTargetPage() async throws {
        let failures: [(name: String, receipt: [String: Any]?)] = [
            ("declined turn", ["ok": true, "committed": false, "moved": false, "reason": "paintSuperseded"]),
            ("busy renderer", ["ok": false, "committed": false, "moved": false, "reason": "busy"]),
            ("navigation error", ["ok": false, "committed": true, "moved": false, "error": "navigation failed"]),
            ("missing bridge reply", nil),
        ]
        for (name, receipt) in failures {
            try await exerciseRejectedOverlappedCommit(name: name, receipt: receipt)
        }
    }

    @MainActor
    func exerciseRejectedOverlappedCommit(name: String, receipt: [String: Any]?) async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://rejected-overlap-chain",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: web.bounds.size
        )
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": ctx.packageURL,
            "sectionIndex": 0,
            "pageIndex": 1,
            "totalPages": 10,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: web)
        // Both cards must match the source paint. A mismatch would start a
        // live jump and dispatch page 2 instead of deferring that first turn.
        for page in 1...3 {
            coordinator.storeSnapshotForTesting(
                makeTestImage(),
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-1"),
                anchorPage: 1
            )
        }

        var rejectedSequences: [Int] = []
        var cancelledSequences: [Int] = []
        let commitReply = AsyncStream<Void>.makeStream()
        defer { commitReply.continuation.finish() }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                XCTAssertEqual(args["targetPage"] as? Int, 1)
                if let seq = args["seq"] as? Int { rejectedSequences.append(seq) }
                for await _ in commitReply.stream { break }
                return receipt
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)"), let seq = args["seq"] as? Int {
                cancelledSequences.append(seq)
            }
            return ["ok": true]
        }

        // Turn 1: p1 -> p2 (stays settling on compositor, deferred commit).
        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 300, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 300, startEpochMs: epoch0 + 2)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 14, nowUptime: t0 + 0.014)
        tracker.endSyntheticTouchForTesting(x: 90, y: 300, timeMs: 28, nowUptime: t0 + 0.028)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 2)

        XCTAssertFalse(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)

        // Turn 2: chain p2 -> p1 (targetPage == knownState.pageIndex == 1).
        tracker.beginSyntheticTouchForTesting(x: 90, y: 300, timeMs: 45, startUptime: t0 + 0.045, startEpochMs: epoch0 + 45)
        sendSlideTouchTarget(coordinator, web, x: 90, y: 300, startEpochMs: epoch0 + 47)
        tracker.endSyntheticTouchForTesting(x: 300, y: 300, timeMs: 70, nowUptime: t0 + 0.070)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 1)

        let reversal = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 30)
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
        // Page 1 still matches the old live state, so matching page metrics
        // cannot authorize follow-up input after the overlapping commit fails.
        coordinator.handleMessage([
            "action": "begin", "seq": 90, "sectionIndex": 0, "page": 1, "targetPage": 2, "totalPages": 10,
            "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false, "progress": 0.2,
        ], webView: web)
        commitReply.continuation.finish()
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.hasCommitPipelineWorkForTesting && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting, name)
        XCTAssertEqual(rejectedSequences, [reversal], name)
        XCTAssertTrue(coordinator.isPendingStateSyncAfterActiveSessionForTesting, name)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 1)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow(), name)
        while cancelledSequences.isEmpty && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(cancelledSequences, [90], name)
        coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
        XCTAssertNil(coordinator.activeSessionSeqForTesting, name)
        XCTAssertTrue(coordinator.isPendingForceStateSyncHarvestForTesting, name)
        if receipt?["ok"] as? Bool == true {
            XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1, name)
        } else {
            XCTAssertNil(coordinator.knownStatePageIndexForTesting, name)
            XCTAssertFalse(coordinator.canStartNativeIdleSlideNow(), name)
        }
    }

    @MainActor
    func testDOMTargetUsesInsetAtContactStartWithoutChangingPhysicalTravel() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 430, height: 900))
        let web = WKWebView(frame: CGRect(x: 10, y: 12, width: 390, height: 844))
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.contentInset = UIEdgeInsets(top: 47, left: 22, bottom: 34, right: 0)
        web.scrollView.contentOffset = CGPoint(x: -22, y: -47)
        container.addSubview(web)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        container.addGestureRecognizer(tracker)
        tracker.webContentView = { [weak web] in web }
        let start = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 326, y: 451, timeMs: 0, startUptime: start, startEpochMs: 1000)
        web.scrollView.contentOffset = .zero
        tracker.moveSyntheticTouchForTesting(x: 246, y: 451, timeMs: 25, nowUptime: start + 0.025)
        XCTAssertFalse(tracker.updateTouchTarget(startEpochMs: 1001, x: 316, y: 439, allowLeft: true, allowRight: true))
        XCTAssertTrue(tracker.updateTouchTarget(startEpochMs: 1001, x: 294, y: 392, allowLeft: true, allowRight: false))
        XCTAssertEqual(tracker.latestX - tracker.startX, -80)
        XCTAssertEqual(tracker.eligibleTouchStartEpochMs(for: -80), 1001)
        XCTAssertNil(tracker.eligibleTouchStartEpochMs(for: 80))
    }

    @MainActor
    func testLiveUnderneathSublayerShiftMatchesShiftedDomTouchTargetAndChainsEdgeStripDrag() async throws {
        XCTAssertTrue(EBookNativeSlideCoordinator.isTransientHarvestPreflightFailure(reason: "pendingPageTrackingRefresh"))

        for reading in [EBookSlideReadingDirection.rtl, .ltr] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIViewController()
            let host = MockSlideHost(frame: window.bounds)
            host.returnRealDisplayLink = true
            host.enablesImmediateNativeIdleTouchSlide = true
            let web = host.webView
            let overlay = SlideTransitionOverlayView(frame: window.bounds)
            window.rootViewController?.view.addSubview(web)
            window.rootViewController?.view.addSubview(overlay)
            window.makeKeyAndVisible()
            overlay.curlEnabled = false

            let tracker = PassiveSlideTouchTrackerGestureRecognizer()
            window.rootViewController?.view.addGestureRecognizer(tracker)
            let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
            defer {
                coordinator.teardown()
                tracker.view?.removeGestureRecognizer(tracker)
                window.isHidden = true
            }

            let ctx = EBookSlideSnapshotContext(
                packageURL: "ebook://sublayer-shift-\(reading.rawValue)",
                sectionIndex: 0,
                totalPages: 10,
                presentationSignature: "light",
                viewportSize: web.bounds.size
            )
            coordinator.handleMessage([
                "action": "stateReady",
                "enabled": true,
                "packageURL": ctx.packageURL,
                "sectionIndex": 0,
                "pageIndex": 1,
                "totalPages": 10,
                "liveNavHidden": true,
                "presentationSignature": "light",
                "trackingSignature": "sig-1",
                "themeBackground": "#ffffff",
                "reading": reading.rawValue,
                "hasPrevSection": false,
                "hasNextSection": true,
            ], webView: web)
            // Cache page 1 only so the forward swipe to page 2 triggers startLiveUnderneathJump.
            coordinator.storeSnapshotForTesting(
                makeTestImage(),
                for: .init(context: ctx, pageIndex: 1, capturedNavHidden: true, trackingSignature: "sig-1"),
                anchorPage: 1
            )
            coordinator.callAsyncJSOverrideForTesting = { body, args in
                if body.contains("beginLiveSlideMissJump") {
                    return ["ok": true, "page": args["page"] ?? 2, "totalPages": 10]
                }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 10]
            }

            // Drag 1: forward swipe p1 -> p2 with cache miss triggers live-underneath reveal.
            let t0 = CACurrentMediaTime()
            let epoch0 = Date().timeIntervalSince1970 * 1000.0
            let forwardStartX: CGFloat = reading == .rtl ? 120 : 280
            let forwardMoveX: CGFloat = reading == .rtl ? 220 : 180
            let forwardEndX: CGFloat = reading == .rtl ? 280 : 120
            tracker.beginSyntheticTouchForTesting(x: forwardStartX, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
            sendSlideTouchTarget(coordinator, web, x: Double(forwardStartX), y: 300, startEpochMs: epoch0 + 2)
            tracker.moveSyntheticTouchForTesting(x: forwardMoveX, y: 300, timeMs: 12, nowUptime: t0 + 0.012)
            let deadline = ContinuousClock.now + .seconds(2)
            while abs(web.layer.sublayerTransform.m41) < 10 && ContinuousClock.now < deadline {
                await Task.yield()
            }
            let shiftX = web.layer.sublayerTransform.m41
            XCTAssertGreaterThan(abs(shiftX), 10, "Live-underneath forward slide must apply sublayerTransform.m41 (\(reading.rawValue))")
            tracker.endSyntheticTouchForTesting(x: forwardEndX, y: 300, timeMs: 24, nowUptime: t0 + 0.024)
            let turn1Seq = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 2)

            // Case A: While Turn 1 is settling with sublayerTransform.m41 != 0, a touch landing inside
            // the shifted WKContentView reports shifted DOM coordinates (x - m41) and MUST match & chain!
            let innerTouchX: CGFloat = 195
            let shiftedDomX = Double(innerTouchX - shiftX)
            let epoch1 = epoch0 + 60
            tracker.beginSyntheticTouchForTesting(x: innerTouchX, y: 300, timeMs: 60, startUptime: t0 + 0.060, startEpochMs: epoch1)
            XCTAssertFalse(tracker.activeTouchMissedShiftedSublayer)
            sendSlideTouchTarget(coordinator, web, x: shiftedDomX, y: 300, startEpochMs: epoch1 + 2)
            let innerMoveX: CGFloat = reading == .rtl ? innerTouchX + 60 : innerTouchX - 60
            tracker.moveSyntheticTouchForTesting(x: innerMoveX, y: 300, timeMs: 74, nowUptime: t0 + 0.074)
            XCTAssertNotEqual(coordinator.activeSessionSeqForTesting, turn1Seq, "Shifted DOM touchTarget must chain forward slide (\(reading.rawValue))")
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3, "Shifted DOM touchTarget must advance to page 3 (\(reading.rawValue))")
            tracker.endSyntheticTouchForTesting(x: reading == .rtl ? innerTouchX + 110 : innerTouchX - 110, y: 300, timeMs: 88, nowUptime: t0 + 0.088)
        }

        // Case B: Touch landing in the exposed edge strip shifted off WKContentView's bounds
        // (where WebKit never fires pointerdown) must still chain on horizontal drag while settling.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        window.rootViewController?.view.addGestureRecognizer(tracker)
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            tracker.view?.removeGestureRecognizer(tracker)
            window.isHidden = true
        }
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://edge-strip-chain",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: web.bounds.size
        )
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": ctx.packageURL,
            "sectionIndex": 0,
            "pageIndex": 1,
            "totalPages": 10,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "rtl",
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: web)
        coordinator.storeSnapshotForTesting(
            makeTestImage(),
            for: .init(context: ctx, pageIndex: 1, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 1
        )
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": args["page"] ?? 2, "totalPages": 10]
            }
            return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 10]
        }

        let t0 = CACurrentMediaTime()
        let epoch0 = Date().timeIntervalSince1970 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 120, y: 300, timeMs: 0, startUptime: t0, startEpochMs: epoch0)
        sendSlideTouchTarget(coordinator, web, x: 120, y: 300, startEpochMs: epoch0 + 2)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 300, timeMs: 12, nowUptime: t0 + 0.012)
        let deadline = ContinuousClock.now + .seconds(2)
        while abs(web.layer.sublayerTransform.m41) < 10 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        let shiftX = web.layer.sublayerTransform.m41
        XCTAssertLessThan(shiftX, -10)
        tracker.endSyntheticTouchForTesting(x: 260, y: 300, timeMs: 24, nowUptime: t0 + 0.024)
        let turn1Seq = try XCTUnwrap(coordinator.activeSessionSeqForTesting)

        // Touch in the rightmost exposed strip (e.g. x = 385, domX = 385 - shiftX > 390):
        // no WebKit touchTarget arrives, yet a reverse drag must return to page 1.
        let edgeX: CGFloat = 385
        XCTAssertGreaterThan(edgeX - shiftX, web.bounds.width)
        let epoch1 = epoch0 + 60
        tracker.beginSyntheticTouchForTesting(x: edgeX, y: 300, timeMs: 60, startUptime: t0 + 0.060, startEpochMs: epoch1)
        XCTAssertTrue(tracker.activeTouchMissedShiftedSublayer)
        // First verify vertical movement does NOT chain.
        tracker.moveSyntheticTouchForTesting(x: edgeX, y: 340, timeMs: 70, nowUptime: t0 + 0.070)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, turn1Seq)
        tracker.endSyntheticTouchForTesting(x: edgeX, y: 360, timeMs: 80, nowUptime: t0 + 0.080)

        // A leftward drag reverses the RTL turn from the same exposed strip.
        let epoch2 = epoch0 + 100
        tracker.beginSyntheticTouchForTesting(x: edgeX, y: 300, timeMs: 100, startUptime: t0 + 0.100, startEpochMs: epoch2)
        XCTAssertTrue(tracker.activeTouchMissedShiftedSublayer)
        tracker.moveSyntheticTouchForTesting(x: edgeX - 60, y: 300, timeMs: 112, nowUptime: t0 + 0.112)
        XCTAssertNotEqual(coordinator.activeSessionSeqForTesting, turn1Seq, "Edge-strip horizontal drag must chain even without WebKit touchTarget")
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 1)
        tracker.endSyntheticTouchForTesting(x: edgeX - 110, y: 300, timeMs: 124, nowUptime: t0 + 0.124)
    }

    @MainActor
    func testUncachedForwardDragsRevealEachLivePage() async throws {
        try await exerciseUncachedDrags(direction: 1)
    }

    @MainActor
    func testUncachedBackwardDragsCaptureEachIncomingPage() async throws {
        try await exerciseUncachedDrags(direction: -1)
    }

    @MainActor
    func testReleasedBackwardChainCommitsWithoutWaitingForSlowPreview() async throws {
        try await exerciseUncachedDrags(direction: -1, stallLastPreview: true)
    }

    @MainActor
    func exerciseUncachedDrags(direction: Int, stallLastPreview: Bool = false) async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let origin = direction > 0 ? 1 : 6
        let ctx = makeContext(packageURL: "ebook://chained-live-jumps", sectionIndex: 0,
                              totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        web.loadHTMLString("<meta name=viewport content='width=device-width'><body>Origin</body>", baseURL: nil)
        let loadDeadline = ContinuousClock.now + .seconds(5)
        while web.isLoading && ContinuousClock.now < loadDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: ctx, pageIndex: origin, capturedNavHidden: true, trackingSignature: "sig-0"
        ), anchorPage: origin)

        // WebKit callbacks can outlive Task cancellation.
        var stalledPreview: CheckedContinuation<Void, Never>?
        defer { stalledPreview?.resume() }
        var previews: [Int] = []
        var commits: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") || body.contains("beginSilentSnapshotPeek"),
               let page = args["page"] as? Int {
                previews.append(page)
                if stallLastPreview && page == origin + 3 * direction {
                    await withCheckedContinuation { stalledPreview = $0 }
                    return ["ok": false, "reason": "aborted"]
                }
                let color = page.isMultiple(of: 2) ? "red" : "lime"
                _ = try? await web.evaluateJavaScript("document.body.style.background = '\(color)'; document.body.textContent = '\(page)'")
                return ["ok": true, "page": page, "totalPages": 10]
            }
            if body.contains("manabiCommitNativeChainedTurn"), let page = args["targetPage"] as? Int {
                commits.append(page)
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": direction > 0, "trackingSignature": "sig-0", "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": origin, "totalPages": 10,
            "packageURL": ctx.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": origin > 1, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        let epoch = Date().timeIntervalSince1970 * 1000
        for step in 1...3 {
            let page = origin + direction * step
            let x: CGFloat = direction > 0 ? 300 : 80
            let start = CACurrentMediaTime()
            tracker.beginSyntheticTouchForTesting(x: x, y: 200, timeMs: 0, startUptime: start,
                                                  startEpochMs: epoch + Double(step) * 200)
            sendSlideTouchTarget(coordinator, web, x: x, y: 200, startEpochMs: tracker.touchStartEpochMs)
            tracker.moveSyntheticTouchForTesting(x: x - CGFloat(direction * 100), y: 200,
                                                 timeMs: 16, nowUptime: start + 0.016)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, page)
            let deadline = ContinuousClock.now + .seconds(2)
            if stallLastPreview && step == 3 {
                while previews.last != page && ContinuousClock.now < deadline { await Task.yield() }
                XCTAssertEqual(previews.last, page)
                tracker.endSyntheticTouchForTesting(x: x - CGFloat(direction * 210), y: 200,
                                                    timeMs: 60, nowUptime: start + 0.060)
                coordinator.handleMessage(["action": "preempt"], webView: web)
                break
            }
            while ContinuousClock.now < deadline {
                if direction > 0 ? overlay.underSheetView.paperView.isHidden : overlay.overSheetView.hasStaticSnapshot { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertEqual(previews.last, page)
            XCTAssertTrue(commits.isEmpty, "Intermediate pages should paint without committing")
            if direction > 0 {
                XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
                let displayed = try await web.evaluateJavaScript("document.body.textContent")
                XCTAssertEqual(displayed as? String, String(page))
            } else {
                let image = try XCTUnwrap(overlay.overSheetView.imageView.image?.cgImage)
                var pixel = [UInt8](repeating: 0, count: 4)
                try pixel.withUnsafeMutableBytes { bytes in
                    let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                        bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                let expectedChannel = page.isMultiple(of: 2) ? 0 : 1
                XCTAssertGreaterThan(pixel[expectedChannel], 180)
                XCTAssertLessThan(pixel[1 - expectedChannel], 70, "Wrong page or blank paper on page \(page)")
            }
            tracker.endSyntheticTouchForTesting(x: x - CGFloat(direction * 210), y: 200,
                                                timeMs: 60, nowUptime: start + 0.060)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.activeSessionSeqForTesting != nil && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(commits, [origin + direction * 3])
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, origin + direction * 3)
    }

    @MainActor
    func testPaperMissCompositorSettleOverlapsCommitDuringLeadWindow() async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.teardown()
            window.isHidden = true
        }

        let ctx = makeContext(packageURL: "ebook://paper-miss-overlap", sectionIndex: 0,
                              totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...3 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }

        var committedPages: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn"), let page = args["targetPage"] as? Int {
                committedPages.append(page)
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": page, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-0", "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
            "packageURL": ctx.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        // Turn 1: p2 -> p3 (cached, stays settling without dispatching commit).
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 90, y: 200, timeMs: 32, nowUptime: t0 + 0.032)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        // Turn 2: immediate initial flick p3 -> p4 (page 4 is uncached -> paper-backed compositor settle).
        let t1 = t0 + 0.05
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 50, startUptime: t1, startEpochMs: baseEpochMs + 200)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: tracker.touchStartEpochMs)
        tracker.endSyntheticTouchForTesting(x: 120, y: 200, timeMs: 70, nowUptime: t1 + 0.02)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        XCTAssertFalse(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)
        XCTAssertTrue(committedPages.isEmpty)

        // Advancing into the compositor settle lead window must start committing page 4
        // before the settle animation finishes so the blank paper cover lifts promptly.
        coordinator.advanceCompositorSettleForTesting(remainingMs: 50)
        for _ in 0..<20 where committedPages.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(committedPages, [4])
    }
#endif

    @MainActor
    func testUnloadedSameSectionSheetDelaysSpinnerAndCancelsWhenContentArrives() async throws {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.spinnerAppearanceDelay = 0.08
        let loadedPage = makeTestImage()
        let paper = EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1)

        // 1. Unloaded destination starts delayed (hidden immediately) and cancels when image arrives in time.
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: loadedPage,
            neighborImage: nil,
            paperColor: paper,
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        XCTAssertFalse(overlay.overSheetView.hasPendingOrVisibleLoadingSpinner)
        XCTAssertTrue(overlay.underSheetView.hasPendingOrVisibleLoadingSpinner)
        XCTAssertFalse(
            overlay.underSheetView.isLoadingSpinnerVisible,
            "Loading spinner must wait for the appearance delay instead of popping in immediately"
        )
        overlay.updateNeighborImage(loadedPage, direction: 1)
        XCTAssertFalse(overlay.underSheetView.hasPendingOrVisibleLoadingSpinner)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(
            overlay.underSheetView.isLoadingSpinnerVisible,
            "Arriving snapshot before the delay must cancel the loading spinner"
        )

        // 2. Revealing the live WebView underneath before the delay also cancels the spinner.
        overlay.hideSlideLayers()
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: loadedPage,
            neighborImage: nil,
            paperColor: paper,
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        XCTAssertTrue(overlay.underSheetView.hasPendingOrVisibleLoadingSpinner)
        overlay.underSheetView.setTransparentForLiveWebView(true)
        XCTAssertFalse(overlay.underSheetView.hasPendingOrVisibleLoadingSpinner)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(overlay.underSheetView.isLoadingSpinnerVisible)
    }

    @MainActor
    func testUnloadedSheetShowsDelayedSpinnerOnPageAndCarriesAcrossChainedSwipe() async throws {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.spinnerAppearanceDelay = 0.04
        let page1Image = makeTestImage()
        let page3Image = makeTestImage()
        let paper = EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1)

        // Slide 1: Page 1 (loaded) -> Page 2 (unloaded).
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: page1Image,
            neighborImage: nil,
            paperColor: paper,
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.updatePose(progress: 0.5, direction: 1, reading: .ltr, kind: .sameSection)
        XCTAssertFalse(overlay.underSheetView.isLoadingSpinnerVisible)
        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertTrue(
            overlay.underSheetView.isLoadingSpinnerVisible,
            "Unloaded page sheet must display its spinner after the appearance delay"
        )
        XCTAssertTrue(
            overlay.underSheetView.loadingSpinnerView.superview === overlay.underSheetView,
            "Spinner must live on the unloaded page sheet so it translates with that page"
        )
        XCTAssertFalse(overlay.overSheetView.isLoadingSpinnerVisible)

        // Slide 2: User swipes unloaded Page 2 away toward loaded Page 3 before Page 2 finishes loading.
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: nil,
            neighborImage: page3Image,
            paperColor: paper,
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.updatePose(progress: 0.4, direction: 1, reading: .ltr, kind: .sameSection)
        XCTAssertTrue(
            overlay.overSheetView.isLoadingSpinnerVisible,
            "Swiping an unloaded page away must keep its spinner moving on the outgoing page sheet"
        )
        XCTAssertTrue(
            overlay.overSheetView.loadingSpinnerView.superview === overlay.overSheetView
        )
        XCTAssertNotEqual(overlay.overSheetView.transform.tx, 0)
        XCTAssertFalse(
            overlay.underSheetView.hasPendingOrVisibleLoadingSpinner,
            "Loaded destination page underneath must not show a spinner"
        )

        // Locking committed cover onto loaded Page 3 must clear the hidden outgoing sheet's spinner.
        overlay.lockCommittedCover(direction: 1)
        XCTAssertFalse(overlay.overSheetView.hasPendingOrVisibleLoadingSpinner)
        XCTAssertFalse(overlay.overSheetView.isLoadingSpinnerVisible)

        // Rubber-band edge bounce must never schedule a spinner on the empty background sheet.
        overlay.hideSlideLayers()
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .rubberBand,
            currentImage: page1Image,
            neighborImage: nil,
            paperColor: paper,
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        XCTAssertFalse(overlay.overSheetView.hasPendingOrVisibleLoadingSpinner)
        XCTAssertFalse(overlay.underSheetView.hasPendingOrVisibleLoadingSpinner)
    }
}
#endif
