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
    func testChapterNavigationOverlapsTheCardAndWaitsForBothCompletions() async throws {
        try await exerciseChapterOverlap(.uninterrupted)
    }

    @MainActor
    func testConfirmedChapterAcceptsNextTurnBeforeAnimationEnds() async throws {
        try await exerciseChapterOverlap(.afterReply)
        try await exerciseChapterOverlap(.beforeReply)
    }

    @MainActor
    func testNewChapterSwipeCanInterruptOnlyAfterLanding() async throws {
        try await exerciseChapterOverlap(.nativeSwipe)
    }

    @MainActor
    func testDelayedDestinationFlickCanInterruptLandedChapterWithAnotherFingerDown() async throws {
        try await exerciseChapterOverlap(.delayedDestinationFlick)
    }

    @MainActor
    func testChapterTimeoutCancelsQueuedTurn() async throws {
        try await exerciseChapterOverlap(.timeout)
    }

    @MainActor
    func testDestinationTouchSurvivesEarlyChapterPublication() async throws {
        try await exerciseChapterOverlap(.earlyPublication)
    }

    @MainActor
    func testChapterCommitDoesNotReplayGesturesAcrossLifecycleInterruption() async throws {
        try await exerciseChapterOverlap(.background)
        try await exerciseChapterOverlap(.hide)
        try await exerciseChapterOverlap(.disappear)
    }

    enum ChapterFollowUp {
        case uninterrupted, beforeReply, afterReply, nativeSwipe, delayedDestinationFlick, timeout, earlyPublication
        case background, hide, disappear
    }

    @MainActor
    func exerciseChapterOverlap(_ followUp: ChapterFollowUp) async throws {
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
        let reply = AsyncStream<Void>.makeStream()
        defer {
            reply.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }
        var commits: [Int] = []
        var cancellations: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { [weak coordinator] body, args in
            guard let seq = args["seq"] as? Int else { return ["ok": false] }
            if body.contains("manabiCompleteNativeSlideTurn"), args["committed"] == nil {
                cancellations.append(seq)
            }
            if body.contains("manabiCompleteNativeSlideTurn"), args["committed"] as? Bool == true {
                XCTAssertEqual(args["kind"] as? String, "crossChapter")
                XCTAssertEqual(args["direction"] as? Int, 1)
                commits.append(seq)
                if followUp == .timeout { for await _ in reply.stream { break } }
                coordinator?.handleMessage(["action": "coverSettled", "seq": seq], webView: web)
                return ["ok": true, "moved": true, "sectionIndex": 3, "pageIndex": 1, "totalPages": 6]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                commits.append(seq)
                XCTAssertEqual(args["kind"] as? String, "crossChapter")
                XCTAssertEqual(args["direction"] as? Int, -1)
                for await _ in reply.stream { break }
                return ["ok": true, "moved": true, "sectionIndex": 2, "pageIndex": 4, "totalPages": 6]
            }
            return ["ok": true]
        }
        func seed(_ section: Int, page: Int) {
            let context = makeContext(sectionIndex: section, viewportSize: web.bounds.size)
            coordinator.handleMessage([
                "action": "stateReady", "enabled": true, "sectionIndex": section, "pageIndex": page,
                "totalPages": 6, "packageURL": context.packageURL, "presentationSignature": context.presentationSignature,
                "reading": "ltr", "liveNavHidden": false, "hasPrevSection": true, "hasNextSection": true,
            ], webView: web)
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: false
            ), anchorPage: page)
        }
        seed(2, page: 4)
        coordinator.handleMessage([
            "action": "begin", "seq": 9, "sectionIndex": 2, "page": 4, "targetPage": 5,
            "totalPages": 6, "direction": 1, "reading": "ltr", "kind": "crossChapter", "isTouch": false,
        ], webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 9, "commit": true], webView: web)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 300)
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
        func beginNextTurn(page: Int, seq: Int = 10, isTouch: Bool = false) {
            coordinator.handleMessage([
                "action": "begin", "seq": seq, "sectionIndex": 3, "page": page, "targetPage": page + 1,
                "totalPages": 6, "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": isTouch,
            ], webView: web)
        }
        if followUp == .timeout {
            for _ in 0..<100 where commits.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
            XCTAssertEqual(commits, [9])
            beginNextTurn(page: 1)
            coordinator.fireSafetyTimeoutForTesting(seq: 9)
            reply.continuation.yield(())
            for _ in 0..<100 where !cancellations.contains(10) { try await Task.sleep(nanoseconds: 2_000_000) }
            XCTAssertTrue(cancellations.contains(10))
            XCTAssertTrue(coordinator.canStartNativeIdleSlideNow())
            XCTAssertNil(coordinator.activeSessionSeqForTesting)
            return
        }
        if followUp == .background || followUp == .hide || followUp == .disappear {
            beginNextTurn(page: 1)
            if followUp == .disappear {
                coordinator.handleViewDidDisappear()
            } else {
                coordinator.invalidateAndPurge(
                    reason: followUp == .hide ? "didHide" : "didEnterBackground", rescheduleHarvest: false
                )
            }
            // Publishing the landing page must not reopen input from the interrupted turn.
            seed(3, page: 1)
            beginNextTurn(page: 1, seq: 11)
            for _ in 0..<100 where coordinator.hasCommitPipelineWorkForTesting || cancellations.count < 2 {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertEqual(cancellations.sorted(), [10, 11])
            XCTAssertEqual(commits, [9])
            XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1)
            coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
            XCTAssertNil(coordinator.activeSessionSeqForTesting)
            coordinator.handleViewDidAppear()
            beginNextTurn(page: 1, seq: 12)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 12)
            return
        }
        if followUp == .nativeSwipe { seed(2, page: 4) }
        if followUp == .earlyPublication {
            seed(3, page: 1)
            beginEligibleSlideTouch(tracker, coordinator, web, x: 260, y: 200, timeMs: 0, startUptime: 100)
            seed(3, page: 1)
        }
        if followUp == .beforeReply {
            beginNextTurn(page: 1)
            beginNextTurn(page: 1, seq: 11, isTouch: true)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9)
        }
        for _ in 0..<100 where coordinator.hasCommitPipelineWorkForTesting {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(commits, [9])
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1)
        if followUp == .beforeReply {
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 10)
            return
        }
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9)
        if followUp == .delayedDestinationFlick {
            seed(3, page: 1)
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: makeContext(sectionIndex: 3, viewportSize: web.bounds.size),
                pageIndex: 2, capturedNavHidden: false
            ), anchorPage: 1)
            tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 0, startUptime: 100, startEpochMs: 1000)
            tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 24, nowUptime: 100.024)
            tracker.beginSyntheticTouchForTesting(x: 180, y: 300, timeMs: 60, startUptime: 100.06, startEpochMs: 1060)
            tracker.moveSyntheticTouchForTesting(x: 180, y: 330, timeMs: 72, nowUptime: 100.072)
            XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9)
            sendSlideTouchTarget(coordinator, web, x: 260, y: 200, startEpochMs: 1002)
            XCTAssertLessThan(try XCTUnwrap(coordinator.activeSessionSeqForTesting), 0)
            XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 2)
            XCTAssertTrue(tracker.hasActiveTouch)
            XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed)
            return
        }
        if followUp == .afterReply {
            beginNextTurn(page: 1, seq: 11, isTouch: true)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9, "An unowned touch cannot preempt the animation")
            beginNextTurn(page: 2, seq: 12)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9, "A mismatched begin must leave the chapter animation alone")
            beginNextTurn(page: 1)
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 10)
            return
        }
        if followUp == .nativeSwipe || followUp == .earlyPublication {
            if followUp == .nativeSwipe {
                beginEligibleSlideTouch(tracker, coordinator, web, x: 260, y: 200, timeMs: 0, startUptime: 100)
                seed(3, page: 1)
            }
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, 9, "A touch alone must not shorten the animation")
            tracker.moveSyntheticTouchForTesting(x: 140, y: 200, timeMs: 40, nowUptime: 100.04)
            XCTAssertLessThan(try XCTUnwrap(coordinator.activeSessionSeqForTesting), 0)
            return
        }
        coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        seed(3, page: 1)
        beginEligibleSlideTouch(tracker, coordinator, web, x: 50, y: 200, timeMs: 0, startUptime: 100)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: 40, nowUptime: 100.04)
        tracker.endSyntheticTouchForTesting(x: 200, y: 200, timeMs: 50, nowUptime: 100.05)
        let seq = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertLessThan(seq, 0)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 200)
        for _ in 0..<100 where commits.count < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(commits, [9, seq])
        coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, seq)
        XCTAssertFalse(overlay.isHidden)
        reply.continuation.yield(())
        for _ in 0..<100 where coordinator.hasCommitPipelineWorkForTesting {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 4)
        XCTAssertEqual(commits, [9, seq])
    }

    @MainActor
    func testNativeChapterAcquisitionBelongsToCommittedTouchAndReleasesOnReset() async throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "Requires an animated settle")
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        host.returnRealDisplayLink = true
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host, overlayView: SlideTransitionOverlayView(frame: host.webView.bounds), touchTracker: tracker
        )
        defer { coordinator.teardown() }
        let context = makeContext()
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": context.packageURL,
            "sectionIndex": 2, "pageIndex": 4, "totalPages": 6, "hasNextSection": true,
            "reading": "ltr", "presentationSignature": context.presentationSignature,
        ], webView: host.webView)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 4, capturedNavHidden: false
        ), anchorPage: 4)
        var prepared: [Int] = []
        var cancelled: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("prepareNativeChapterTurn") {
                XCTAssertEqual(args["sectionIndex"] as? Int, 2)
                XCTAssertEqual(args["direction"] as? Int, 1)
                prepared.append(args["seq"] as? Int ?? 0)
            } else if body.contains("cancelNativeChapterTurn") {
                cancelled.append(args["seq"] as? Int ?? 0)
            }
            return true
        }
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 340, y: 200, timeMs: 0, startUptime: 100)
        tracker.moveSyntheticTouchForTesting(x: 95, y: 200, timeMs: 80, nowUptime: 100.08)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter)
        XCTAssertTrue(prepared.isEmpty)
        let seq = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        tracker.endSyntheticTouchForTesting(x: 95, y: 200, timeMs: 90, nowUptime: 100.09)
        for _ in 0..<20 where prepared.isEmpty { await Task.yield() }
        XCTAssertEqual(prepared, [seq])
        coordinator.resetForWebViewChange(reason: "test")
        for _ in 0..<20 where cancelled.isEmpty { await Task.yield() }
        XCTAssertEqual(cancelled, [seq])
    }

    @MainActor
    func testNativeChainedSlideGuardsVerticalLatchDelayedLatchZoomIdlePeekAndPendingPurge() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer {
            host.slideWebView.setStubZoomScale(nil)
            coordinator.teardown()
        }

        // Seed enabled knownState for section 1 (pages 1..4).
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-1",
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        // H1: Idle peek must NOT enable native chained slide hijacking when activeSession == nil.
        coordinator.markPeekActiveForTesting()
        XCTAssertFalse(
            coordinator.canStartNativeChainedSlideNow(),
            "Idle peek without an active slide session must not hijack touches"
        )
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 0, startUptime: 100.0)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: 16, nowUptime: 100.016)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        tracker.endSyntheticTouchForTesting(x: 220, y: 200, timeMs: 32, nowUptime: 100.032)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // Start a non-touch session and finish it into `.covering` (makeSlideDisplayLink returns nil).
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-1",
            sectionIndex: 1,
            totalPages: 6,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 2,
            "targetPage": 3,
            "totalPages": 6,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "finish",
            "seq": 1,
            "commit": true,
        ], webView: host.webView)
        XCTAssertTrue(coordinator.canStartNativeChainedSlideNow())

        func assertBlocked(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(coordinator.canStartNativeChainedSlideNow(), file: file, line: line)
            XCTAssertFalse(coordinator.canStartNativeChainedSlideNow(isReplayingEndedTouch: true), file: file, line: line)
        }
        host.hasSnapshotOverlay = true
        assertBlocked()
        host.hasSnapshotOverlay = false
        host.isWebTextSelectionActiveForSlide = true
        assertBlocked()
        host.isWebTextSelectionActiveForSlide = false
        host.isNativeLookupPresentedForSlide = true
        assertBlocked()
        host.isNativeLookupPresentedForSlide = false
        host.isWebViewUnloaded = true
        assertBlocked()
        host.isWebViewUnloaded = false
        XCTAssertTrue(coordinator.canStartNativeChainedSlideNow(isReplayingEndedTouch: true))

        // A nested scroller advertises no page turn. Ignore both a drag and a coalesced release.
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 44, startUptime: 100.044)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: 52, nowUptime: 100.052)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        tracker.endSyntheticTouchForTesting(x: 220, y: 200, timeMs: 60, nowUptime: 100.060)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 68, startUptime: 100.068)
        tracker.endSyntheticTouchForTesting(x: 200, y: 200, timeMs: 84, nowUptime: 100.084)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)

        // H1: Zoom > 1.01 must block native chained slide.
        host.slideWebView.setStubZoomScale(1.5)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow())
        host.slideWebView.setStubZoomScale(1.0)
        XCTAssertTrue(coordinator.canStartNativeChainedSlideNow())

        // H1: Vertical drag latch — moving vertically first latches rejection even if later drifting horizontally.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 100, startUptime: 200.0)
        tracker.moveSyntheticTouchForTesting(x: 298, y: 214, timeMs: 116, nowUptime: 200.016)
        XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow())
        tracker.moveSyntheticTouchForTesting(x: 220, y: 214, timeMs: 132, nowUptime: 200.032)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1, "Vertical-latched touch must not start native chain on later horizontal drift")
        tracker.endSyntheticTouchForTesting(x: 200, y: 214, timeMs: 148, nowUptime: 200.048)

        // H1: Delayed touch (> 0.45s long-press/selection handle drag) latches rejection.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 200, startUptime: 300.0)
        tracker.moveSyntheticTouchForTesting(x: 260, y: 200, timeMs: 700, nowUptime: 300.50)
        XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow())
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        tracker.endSyntheticTouchForTesting(x: 220, y: 200, timeMs: 720, nowUptime: 300.52)

        // H4: pendingPurgeAfterActiveSession blocks native chained slide.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 800, startUptime: 400.0)
        coordinator.invalidateAndPurge(reason: "trackingChange", rescheduleHarvest: true)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow())
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: 816, nowUptime: 400.016)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1, "Deferred purge must prevent starting a chained slide over stale snapshots")
        tracker.endSyntheticTouchForTesting(x: 220, y: 200, timeMs: 832, nowUptime: 400.032)
    }

    @MainActor
    func testMismatchedSectionContextDoesNotFallbackToOldChapterOrFlagsAndRespectsSessionSectionEdges() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        // Known state is for section 1 with hasNextSection: true and cached snapshots for pages 1..4.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-1",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: host.webView)
        let oldCtx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-1",
            sectionIndex: 1,
            totalPages: 6,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let oldImg = makeTestImage(color: .systemRed)
        for p in 1...4 {
            coordinator.storeSnapshotForTesting(oldImg, for: .init(context: oldCtx, pageIndex: p, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        }

        // Start a session in section 2 (last chapter: hasPrevSection: true, hasNextSection: false)
        // moving from page 3 -> page 4 (last readable page of totalPages: 6).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 5,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 2,
            "page": 3,
            "targetPage": 4,
            "totalPages": 6,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": false,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "finish",
            "seq": 5,
            "commit": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionHasPrevSectionForTesting, true)
        XCTAssertEqual(coordinator.activeSessionHasNextSectionForTesting, false)

        // M1 + H2: With destinationImage == nil and mismatched knownState (section 1 != section 2),
        // chaining backward MUST NOT fall back to section 1's context/snapshots.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 100, y: 200, timeMs: 0, startUptime: 500.0)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 200, timeMs: 16, nowUptime: 500.016)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 5, "Must not borrow old chapter snapshot or slide blank-on-blank")
        tracker.endSyntheticTouchForTesting(x: 180, y: 200, timeMs: 32, nowUptime: 500.032)

        // Now supply a real destinationImage for section 2 page 4; chaining FORWARD past page 4
        // must respect section 2's hasNextSection == false (NOT section 1's hasNextSection == true)
        // and refuse to chain past end-of-book.
        coordinator.setActiveSessionDestinationImageForTesting(makeTestImage(color: .systemGreen))
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 100, startUptime: 501.0)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: 116, nowUptime: 501.016)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 5, "Must use session.hasNextSection (false), not old chapter's true")
        tracker.endSyntheticTouchForTesting(x: 240, y: 200, timeMs: 132, nowUptime: 501.032)

        // Chaining BACKWARD (page 4 -> page 3) succeeds using section 2's destinationImage.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 100, y: 200, timeMs: 200, startUptime: 502.0)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 200, timeMs: 216, nowUptime: 502.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .sameSection)
        tracker.endSyntheticTouchForTesting(x: 200, y: 200, timeMs: 232, nowUptime: 502.032)

        // H3: Immediately after native-chained touch ended, a late deferredTouchFlick begin must be rejected.
        let seqAfterChain = coordinator.activeSessionSeqForTesting
        coordinator.handleMessage([
            "action": "begin",
            "seq": 99,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 2,
            "page": 3,
            "targetPage": 4,
            "totalPages": 6,
            "isTouch": false,
            "deferredTouchFlick": true,
            "hasPrevSection": true,
            "hasNextSection": false,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, seqAfterChain)
    }

    @MainActor
    func testStaleTouchBeginDoesNotCancelActiveSessionOrLookup() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        // Start a valid non-touch session (seq 10).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 10,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 1,
            "targetPage": 2,
            "totalPages": 6,
            "isTouch": false,
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 10)
        host.cancelLookupCount = 0

        // H5: Send a stale touch-originated begin while UIKit has no active or recently-ended touch.
        // It must be rejected BEFORE cancelling lookup or tearing down session 10.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 11,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 0,
            "page": 1,
            "targetPage": 2,
            "totalPages": 6,
            "isTouch": true,
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 10, "Stale touch begin must not tear down existing active session")
        XCTAssertEqual(host.cancelLookupCount, 0, "Stale touch begin must not cancel native lookup")
    }

    @MainActor
    func testChapterChangeRevokesOldTouchTargetInEitherPublicationOrder() {
        for replyFirst in [true, false] {
            let host = MockSlideHost()
            let tracker = PassiveSlideTouchTrackerGestureRecognizer()
            let coordinator = EBookNativeSlideCoordinator(
                host: host, overlayView: SlideTransitionOverlayView(frame: host.webView.bounds), touchTracker: tracker
            )
            defer { coordinator.teardown() }
            func publish(_ section: Int) {
                coordinator.handleMessage([
                    "action": "stateReady", "sectionIndex": section, "pageIndex": 1, "totalPages": 6,
                    "packageURL": "ebook://book", "presentationSignature": "light",
                ], webView: host.webView)
            }
            publish(2)
            beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 200, y: 200, timeMs: 0, startUptime: 100)
            tracker.moveSyntheticTouchForTesting(x: 120, y: 200, timeMs: 40, nowUptime: 100.04)
            XCTAssertNotNil(tracker.eligibleTouchStartEpochMs(for: -80))
            if !replyFirst { publish(3) }
            coordinator.applyJSCommitResultForTesting(
                ["ok": true, "moved": true, "sectionIndex": 3, "pageIndex": 1, "totalPages": 6],
                committed: true, kind: .crossChapter, direction: 1, expectedTargetPage: 1,
                commitContext: nil, shouldUpdateRingBuffer: true
            )
            if replyFirst { publish(3) }
            XCTAssertNil(tracker.eligibleTouchStartEpochMs(for: -80))
        }
    }

    @MainActor
    func testRepeatedPagePublicationsPreserveEarliestRefillAndPrioritizeReverseAtEdge() throws {
        let host = MockSlideHost()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host, overlayView: SlideTransitionOverlayView(frame: host.webView.bounds), touchTracker: tracker
        )
        defer { coordinator.teardown() }
        let context = makeContext(viewportSize: host.webView.bounds.size)
        func publish() {
            coordinator.handleMessage([
                "action": "stateReady", "sectionIndex": context.sectionIndex, "pageIndex": 4, "totalPages": 6,
                "packageURL": context.packageURL, "presentationSignature": context.presentationSignature,
                "liveNavHidden": true, "trackingSignature": "new",
            ], webView: host.webView)
        }
        func store(_ page: Int, tracking: String) {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: tracking
            ), anchorPage: 4)
        }
        store(4, tracking: "new")
        store(3, tracking: "new")
        let start = DispatchTime.now().uptimeNanoseconds
        publish()
        let chromeOnly = try XCTUnwrap(coordinator.idleHarvestDeadlineForTesting)
        XCTAssertGreaterThanOrEqual(chromeOnly, start + 320_000_000)
        store(3, tracking: "old")
        publish()
        let urgent = try XCTUnwrap(coordinator.idleHarvestDeadlineForTesting)
        XCTAssertLessThan(urgent, chromeOnly)
        XCTAssertLessThanOrEqual(urgent, DispatchTime.now().uptimeNanoseconds + 90_000_000)
        publish()
        XCTAssertEqual(coordinator.idleHarvestDeadlineForTesting, urgent)
        tracker.beginSyntheticTouchForTesting(x: 100, y: 200, timeMs: 0)
        XCTAssertNil(coordinator.idleHarvestDeadlineForTesting)
    }

    @MainActor
    func testSectionChangeInStateReadyAndApplyJSCommitResultDoesNotInheritOldSectionEdges() {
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
            "packageURL": "ebook://book-edges",
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.knownStateHasPrevSectionForTesting, true)
        XCTAssertEqual(coordinator.knownStateHasNextSectionForTesting, true)

        // Section 2 stateReady omits hasPrevSection/hasNextSection: must NOT inherit section 1's true flags.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-edges",
            "sectionIndex": 2,
            "pageIndex": 1,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
        ], webView: host.webView)
        XCTAssertEqual(coordinator.knownStateHasPrevSectionForTesting, false)
        XCTAssertEqual(coordinator.knownStateHasNextSectionForTesting, false)

        // Re-seed section 2 with hasNextSection: true, then crossChapter commit into section 3 omitting edges.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-edges",
            "sectionIndex": 2,
            "pageIndex": 4,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": true,
                "sectionIndex": 3,
                "pageIndex": 1,
                "totalPages": 5,
                "liveNavHidden": false,
                "reading": "ltr",
            ],
            committed: true,
            kind: .crossChapter,
            direction: 1,
            expectedTargetPage: 1,
            commitContext: nil,
            shouldUpdateRingBuffer: true
        )
        XCTAssertEqual(coordinator.knownStateHasPrevSectionForTesting, false)
        XCTAssertEqual(coordinator.knownStateHasNextSectionForTesting, false)
    }

    @MainActor
    func testFailedTurnOneFollowedByCancelledChainedDragPurgesStaleRingBufferAndUpdatesKnownState() {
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
            "packageURL": "ebook://book-chain-recover",
            "sectionIndex": 1,
            "pageIndex": 1,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-chain-recover",
            sectionIndex: 1,
            totalPages: 6,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...4 {
            coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 1)
        }

        // Start Turn 1 (page 1 -> 2) and settle into covering.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 1,
            "targetPage": 2,
            "totalPages": 6,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "finish",
            "seq": 1,
            "commit": true,
        ], webView: host.webView)

        // Start chained drag Turn 2 (page 2 -> 3), which optimistically promotes ringBuffer to page 2.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 0, startUptime: 600.0)
        tracker.moveSyntheticTouchForTesting(x: 280, y: 200, timeMs: 16, nowUptime: 600.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)

        // Simulate Turn 1 resolving with moved == false (remained on page 1) while Turn 2 is dragging.
        coordinator.finishInFlightCommitTaskForTesting()
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": false,
                "sectionIndex": 1,
                "pageIndex": 1,
                "totalPages": 6,
                "liveNavHidden": false,
                "reading": "ltr",
                "hasPrevSection": true,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 2,
            commitContext: ctx,
            shouldUpdateRingBuffer: false
        )
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        // Cancel Turn 2 (release back near start): deferred purge must clear stale promoted ringBuffer.
        tracker.endSyntheticTouchForTesting(x: 298, y: 200, timeMs: 40, nowUptime: 600.040, cancelled: true)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 0)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)
    }

    @MainActor
    func testForcedUntargetedCancelClearsCommitPipelineWhenActiveSessionIsNil() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        coordinator.seedPendingChainedCommitForTesting()
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)

        coordinator.handleMessage([
            "action": "cancel",
            "force": true,
        ], webView: host.webView)
        XCTAssertFalse(
            coordinator.hasCommitPipelineWorkForTesting,
            "Forced untargeted cancel must clear pending commit pipeline even when activeSession is nil"
        )
    }

    @MainActor
    func testVerticalAndDelayedEndedTouchesAreFilteredFromRecentEndedTouchAndSmallDriftLongPressRejects() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let nowMs = CACurrentMediaTime() * 1000.0

        // Vertical drag with >= 6pt horizontal drift must mark rejectedAsVerticalOrDelayed and be ignored.
        tracker.beginSyntheticTouchForTesting(x: 200, y: 200, timeMs: nowMs - 40, startUptime: 700.0)
        tracker.moveSyntheticTouchForTesting(x: 202, y: 220, timeMs: nowMs - 20, nowUptime: 700.020)
        XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed)
        tracker.endSyntheticTouchForTesting(x: 215, y: 250, timeMs: nowMs, nowUptime: 700.040)
        XCTAssertEqual(tracker.lastEndedTouch?.rejectedAsVerticalOrDelayed, true)
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Vertical-latched ended touch must not qualify as a horizontal flick")
        XCTAssertFalse(coordinator.shouldSuppressUnhandledTap)

        // Delayed long-press (> 0.45s) with tiny drift (< 8pt) must latch rejected immediately.
        tracker.beginSyntheticTouchForTesting(x: 200, y: 200, timeMs: nowMs - 600, startUptime: 800.0)
        tracker.moveSyntheticTouchForTesting(x: 203, y: 200, timeMs: nowMs - 50, nowUptime: 800.55)
        XCTAssertTrue(tracker.touchRejectedAsVerticalOrDelayed, "Delayed long-press must reject even below 8pt movement")
        tracker.endSyntheticTouchForTesting(x: 215, y: 200, timeMs: nowMs, nowUptime: 800.60)
        XCTAssertEqual(tracker.lastEndedTouch?.rejectedAsVerticalOrDelayed, true)
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Delayed ended touch must not qualify as a horizontal flick")
    }

    @MainActor
    func testStateReadyWhileBusyDoesNotEvictLookaheadOrPurgeImmediatelyAndDefersPurgeOnContextMismatch() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        // Seed idle state on page 2 of an 8-page chapter and cache pages 1..5 (including lookahead page 5).
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-busy-ready",
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-busy-ready",
            sectionIndex: 1,
            totalPages: 8,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...5 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "sig-1"),
                anchorPage: 2
            )
        }
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 5)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 2)

        // Start an active session (page 2 -> 3).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 2,
            "targetPage": 3,
            "totalPages": 8,
            "isTouch": false,
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)

        // A late same-context stateReady for page 1 while active must NOT prune lookahead page 5
        // (window around page 1 is max 4) and must NOT rewind knownState or flag deferred purge.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-busy-ready",
            "sectionIndex": 1,
            "pageIndex": 1,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 5)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 2)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        // A mismatched-context stateReady while active must NOT purge immediately or rewind knownState;
        // instead it must mark a deferred purge to run once the active session settles.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-busy-ready",
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "dark",
            "trackingSignature": "sig-1",
            "themeBackground": "#000000",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 5)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 2)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        // Ending the active session drains the deferred purge cleanly.
        coordinator.handleMessage([
            "action": "cancel",
            "seq": 1,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 0)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        // Also verify pendingChainedCommit (with activeSession == nil) keeps busy protection intact.
        for page in 1...5 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "sig-1"),
                anchorPage: 2
            )
        }
        coordinator.seedPendingChainedCommitForTesting(sectionIndex: 1, targetPage: 3, direction: 1)
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-busy-ready",
            "sectionIndex": 1,
            "pageIndex": 1,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
        ], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 5)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-busy-ready",
            "sectionIndex": 2,
            "pageIndex": 1,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
        ], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 5)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)
    }

    @MainActor
    func testNavHiddenChangedPreservesNeighborSnapshotsAndCommitPropagatesTrackingSignature() {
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
            "packageURL": "ebook://book-nav-toggle",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 14,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-nav-toggle",
            sectionIndex: 1,
            totalPages: 14,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...10 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "sig-1"),
                anchorPage: 3
            )
        }
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 10)

        // Toggling nav bar visibility invalidates only stationary page 3; pre-buffered neighbors stay warm.
        coordinator.handleMessage([
            "action": "invalidate",
            "reason": "navHiddenChanged",
            "reschedule": false,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.ringBufferHasPageForTesting(3))
        for neighbor in [1, 2, 4, 5, 6, 7, 8, 9, 10] {
            XCTAssertTrue(
                coordinator.ringBufferHasPageForTesting(neighbor),
                "Expected neighbor page \(neighbor) to survive navHiddenChanged invalidation"
            )
        }
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 9)

        // Slide commit result propagates updated trackingSignature into knownState.
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": true,
                "sectionIndex": 1,
                "pageIndex": 4,
                "totalPages": 14,
                "liveNavHidden": true,
                "trackingSignature": "sig-2",
                "reading": "ltr",
                "hasPrevSection": true,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 4,
            commitContext: ctx,
            shouldUpdateRingBuffer: true
        )
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 4)
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "sig-2")
    }

    @MainActor
    func testPreparedDisplayEntryIDsCleanedOnOverwriteJumpAndPromote() throws {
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
            packageURL: "ebook://book-prep-hygiene",
            sectionIndex: 0,
            totalPages: 40,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()

        // Store page 5 and mark it prepared; overwriting page 5 must remove the old entryID.
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 5, capturedNavHidden: true, trackingSignature: "v1"), anchorPage: 5)
        let id5v1 = try XCTUnwrap(coordinator.lastStoredEntryIDForTesting())
        coordinator.markPreparedDisplayEntryForTesting(id5v1)
        XCTAssertTrue(coordinator.preparedDisplayEntryIDsForTesting.contains(id5v1))

        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 5, capturedNavHidden: true, trackingSignature: "v2"), anchorPage: 5)
        let id5v2 = try XCTUnwrap(coordinator.lastStoredEntryIDForTesting())
        coordinator.markPreparedDisplayEntryForTesting(id5v2)
        XCTAssertFalse(coordinator.preparedDisplayEntryIDsForTesting.contains(id5v1))
        XCTAssertTrue(coordinator.preparedDisplayEntryIDsForTesting.contains(id5v2))

        // Intra-chapter jump via store must purge evicted entryIDs from preparedDisplayEntryIDs.
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 30, capturedNavHidden: false, trackingSignature: "v2"), anchorPage: 30)
        let id30 = try XCTUnwrap(coordinator.lastStoredEntryIDForTesting())
        coordinator.markPreparedDisplayEntryForTesting(id30)
        XCTAssertFalse(coordinator.preparedDisplayEntryIDsForTesting.contains(id5v2))
        XCTAssertTrue(coordinator.preparedDisplayEntryIDsForTesting.contains(id30))

        // Commit promotion that evicts page 28 must remove page 28's entryID from preparedDisplayEntryIDs.
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 28, capturedNavHidden: false, trackingSignature: "v2"), anchorPage: 30)
        let id28 = try XCTUnwrap(coordinator.lastStoredEntryIDForTesting())
        coordinator.markPreparedDisplayEntryForTesting(id28)
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": true,
                "sectionIndex": 0,
                "pageIndex": 31,
                "totalPages": 40,
                "liveNavHidden": true,
                "trackingSignature": "v2",
                "reading": "ltr",
                "hasPrevSection": true,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 31,
            commitContext: ctx,
            shouldUpdateRingBuffer: true
        )
        XCTAssertFalse(coordinator.preparedDisplayEntryIDsForTesting.contains(id28))
        XCTAssertTrue(coordinator.preparedDisplayEntryIDsForTesting.contains(id30))
    }

    @MainActor
    func testNavHiddenChangedDuringActiveSessionDefersCurrentOnlyInvalidationWithoutPurgingNeighbors() {
        checkDeferredCurrentInvalidation(samePageCommit: false)
        checkDeferredCurrentInvalidation(samePageCommit: true)
    }

    @MainActor
    func checkDeferredCurrentInvalidation(samePageCommit: Bool) {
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
            "packageURL": "ebook://book-nav-deferred",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 14,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-nav-deferred",
            sectionIndex: 1,
            totalPages: 14,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...6 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "sig-1"),
                anchorPage: 3
            )
        }

        // Start a non-touch slide session so coordinator is busy.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 42,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 3,
            "targetPage": 4,
            "totalPages": 14,
            "isTouch": false,
            "progress": 0.25,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 42)

        // navHiddenChanged while session is active defers current-only invalidation without requesting full purge.
        coordinator.handleMessage([
            "action": "invalidate",
            "reason": "navHiddenChanged",
            "reschedule": false,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertTrue(coordinator.isPendingCurrentInvalidationAfterActiveSessionForTesting)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 6)

        if samePageCommit {
            coordinator.invalidateAndPurge(reason: "navHiddenChanged", rescheduleHarvest: false, updatedLiveNavHidden: true)
            coordinator.applyJSCommitResultForTesting([
                "ok": true, "committed": true, "moved": false, "sectionIndex": 1,
                "pageIndex": 3, "totalPages": 14, "liveNavHidden": false,
            ], committed: true, kind: .sameSection, direction: -1, expectedTargetPage: 3,
               commitContext: ctx, shouldUpdateRingBuffer: true)
            coordinator.handleMessage(["action": "coverSettled", "seq": 42], webView: host.webView)
            XCTAssertFalse(coordinator.isPendingCurrentInvalidationAfterActiveSessionForTesting)
            XCTAssertEqual(coordinator.knownStateLiveNavHiddenForTesting, false)
            XCTAssertTrue(coordinator.ringBufferHasPageForTesting(3))
            return
        }

        // A later invalidation with no value must preserve the last explicit
        // visibility for this page until the cancelled turn is drained.
        coordinator.invalidateAndPurge(reason: "navHiddenChanged", rescheduleHarvest: false, updatedLiveNavHidden: true)
        coordinator.invalidateAndPurge(reason: "navHiddenChanged", rescheduleHarvest: false)
        // Cancelling the session drains the deferred current-only invalidation: page 3 removed, neighbors survive.
        coordinator.handleMessage([
            "action": "cancel",
            "seq": 42,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.isPendingCurrentInvalidationAfterActiveSessionForTesting)
        XCTAssertEqual(coordinator.knownStateLiveNavHiddenForTesting, true)
        XCTAssertFalse(coordinator.ringBufferHasPageForTesting(3))
        for neighbor in [1, 2, 4, 5, 6] {
            XCTAssertTrue(coordinator.ringBufferHasPageForTesting(neighbor))
        }
    }

    @MainActor
    func testCoordinatorDirectionStreakTracksIdleTurnsAndCrossChapterResets() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        func sendStateReady(section: Int, page: Int, totalPages: Int = 20, trackingSignature: String = "v1") {
            coordinator.handleMessage([
                "action": "stateReady",
                "enabled": true,
                "packageURL": "ebook://book-streak",
                "sectionIndex": section,
                "pageIndex": page,
                "totalPages": totalPages,
                "liveNavHidden": false,
                "presentationSignature": "light",
                "trackingSignature": trackingSignature,
                "themeBackground": "#ffffff",
                "reading": "ltr",
                "hasPrevSection": section > 0,
                "hasNextSection": true,
            ], webView: host.webView)
        }

        // Initial open starts forward-biased (+8 / -2).
        sendStateReady(section: 1, page: 10)
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, 1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)

        // Same-page tracking update does not disturb direction or streak.
        sendStateReady(section: 1, page: 10, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, 1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)

        // Single backward turn -> (-1, streak 1 => -4 / +6).
        sendStateReady(section: 1, page: 9, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, -1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 1)

        // Second consecutive backward turn -> (-1, streak 2 => -8 / +2).
        sendStateReady(section: 1, page: 8, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, -1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)

        // Single forward return -> (+1, streak 1 => +4 / -6).
        sendStateReady(section: 1, page: 9, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, 1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 1)

        // Second consecutive forward turn -> (+1, streak 2 => +8 / -2).
        sendStateReady(section: 1, page: 10, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, 1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)

        // Cross-chapter landing into previous section resets streak immediately to full backward (-1, streak 2).
        sendStateReady(section: 0, page: 18, trackingSignature: "v2")
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, -1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)
    }

    @MainActor
    func testChainedSwipePreemptingReverseSettleAndCancelledChainDoNotCorruptDirectionStreak() {
        let host = MockSlideHost()
        host.returnRealDisplayLink = true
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
            "packageURL": "ebook://book-chain-streak",
            "sectionIndex": 1,
            "pageIndex": 10,
            "totalPages": 25,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "v1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-chain-streak",
            sectionIndex: 1,
            totalPages: 25,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for p in 8...18 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: p, capturedNavHidden: p > 10, trackingSignature: "v1"),
                anchorPage: 10
            )
        }
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, 1)
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 2)

        // Start a single backward turn (10 -> 9) and begin settling (displayLink keeps it in isSettling).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 10,
            "direction": -1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 10,
            "targetPage": 9,
            "totalPages": 25,
            "isTouch": false,
            "progress": 0.4,
        ], webView: host.webView)
        coordinator.handleMessage([
            "action": "finish",
            "seq": 10,
            "commit": true,
        ], webView: host.webView)
        // Preempting the settling reverse turn via a chained forward drag must record (-1) ONLY ONCE
        // (streak == 1, preserving forward lookahead pages 10...15 rather than collapsing to streak 2).
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 300, y: 200, timeMs: 0, startUptime: 100.0)
        tracker.moveSyntheticTouchForTesting(x: 240, y: 200, timeMs: 16, nowUptime: 100.016)
        XCTAssertTrue(coordinator.activeSessionIsNativeChainedForTesting)
        XCTAssertEqual(coordinator.preferredHarvestDirectionForTesting, -1)
        XCTAssertEqual(
            coordinator.preferredHarvestDirectionStreakForTesting,
            1,
            "Preempting a settling reverse turn must not double-record its direction into streak 2"
        )
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(14), "Single-glance transition window must retain forward pages")

        // Cancel that chained forward drag while turn 10's JS commit is still in flight -> restoreInFlightCommitCover.
        host.returnRealDisplayLink = false
        tracker.endSyntheticTouchForTesting(x: 240, y: 200, timeMs: 32, nowUptime: 100.032, cancelled: true)
        // Starting another chained swipe off the cancelled-swipe cover must NOT record the cancelled +1 direction.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 100, y: 200, timeMs: 50, startUptime: 100.05)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 200, timeMs: 66, nowUptime: 100.066)
        XCTAssertEqual(
            coordinator.preferredHarvestDirectionForTesting,
            -1,
            "Starting a chained swipe off a cancelled-swipe cover must not record the cancelled swipe direction"
        )
        XCTAssertEqual(coordinator.preferredHarvestDirectionStreakForTesting, 1)
    }

    @MainActor
    func testStateReadyTrackingSignatureBumpDuringActiveCancelledDragDefersSyncAndSchedulesHarvestOnIdle() {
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
            "packageURL": "ebook://book-state-sync",
            "sectionIndex": 1,
            "pageIndex": 3,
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
            packageURL: "ebook://book-state-sync",
            sectionIndex: 1,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...6 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "sig-1"),
                anchorPage: 3
            )
        }

        // Start a slide session so the coordinator is not idle.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 77,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 3,
            "targetPage": 4,
            "totalPages": 10,
            "isTouch": false,
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 77)

        // A same-context trackingSignature bump arriving mid-drag must NOT be dropped.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-state-sync",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertTrue(coordinator.isPendingStateSyncAfterActiveSessionForTesting)

        // Cancelling the drag drains the deferred state sync, updates trackingSignature,
        // marks forced state-sync harvest, and schedules an idle harvest.
        coordinator.handleMessage([
            "action": "cancel",
            "seq": 77,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.isPendingStateSyncAfterActiveSessionForTesting)
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "sig-2")
        XCTAssertTrue(coordinator.isPendingForceStateSyncHarvestForTesting)
        XCTAssertTrue(coordinator.hasScheduledIdleHarvestForTesting)
    }

    @MainActor
    func testNavHiddenChangedDeferredDuringCommitDoesNotEvictNewlyLandedPageAndUpdatesIdleLiveNavHidden() {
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
            "packageURL": "ebook://book-nav-commit",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 14,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book-nav-commit",
            sectionIndex: 1,
            totalPages: 14,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for page in 1...6 {
            coordinator.storeSnapshotForTesting(
                img,
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "sig-1"),
                anchorPage: 3
            )
        }

        // Start a session turning from page 3 -> page 4.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 55,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 3,
            "targetPage": 4,
            "totalPages": 14,
            "isTouch": false,
            "progress": 0.4,
        ], webView: host.webView)

        // navHiddenChanged arrives while page 3 is still active -> deferred for page 3 only.
        coordinator.handleMessage([
            "action": "invalidate",
            "reason": "navHiddenChanged",
            "reschedule": false,
            "liveNavHidden": true,
        ], webView: host.webView)
        XCTAssertTrue(coordinator.isPendingCurrentInvalidationAfterActiveSessionForTesting)

        // Commit lands on page 4 (p -> p+1) before the session ends.
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": true,
                "sectionIndex": 1,
                "pageIndex": 4,
                "totalPages": 14,
                "liveNavHidden": true,
                "trackingSignature": "sig-1",
                "reading": "ltr",
                "hasPrevSection": true,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 4,
            commitContext: ctx,
            shouldUpdateRingBuffer: true
        )

        // Ending the session drains deferred invalidation: because knownState moved to page 4,
        // the deferred page-3 invalidation MUST NOT evict the newly landed page 4.
        coordinator.handleMessage([
            "action": "coverSettled",
            "seq": 55,
        ], webView: host.webView)
        XCTAssertFalse(coordinator.isPendingCurrentInvalidationAfterActiveSessionForTesting)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 4)
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(4))

        // While idle, navHiddenChanged with liveNavHidden updates knownState.liveNavHidden immediately
        // and evicts only the current page (4), keeping neighbors intact.
        coordinator.handleMessage([
            "action": "invalidate",
            "reason": "navHiddenChanged",
            "reschedule": false,
            "liveNavHidden": false,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.knownStateLiveNavHiddenForTesting, false)
        XCTAssertFalse(coordinator.ringBufferHasPageForTesting(4))
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(5))
    }

    @MainActor
    final class RecordingSlideOverlay: EBookSlideOverlayControlling {
        var curtainImage: WebViewSnapshotPlatformImage?
        var isCurtainHidden: Bool = true
        var events: [String] = []

        func showCurtain(_ image: WebViewSnapshotPlatformImage) {
            curtainImage = image
            isCurtainHidden = false
            events.append("showCurtain")
        }

        func hideCurtain() {
            curtainImage = nil
            isCurtainHidden = true
            events.append("hideCurtain")
        }

        func restoreCurtainOverSlideLayers() {
            isCurtainHidden = false
            events.append("restoreCurtainOverSlideLayers")
        }

        func beginSlide(
            direction _: Int,
            reading _: EBookSlideReadingDirection,
            kind _: EBookSlideKind,
            currentImage _: WebViewSnapshotPlatformImage?,
            currentFallbackView _: AnyObject?,
            neighborImage _: WebViewSnapshotPlatformImage?,
            paperColor _: EBookSlideRGBA,
            paperLiftMax _: Double,
            isNearBlackPaper _: Bool
        ) {
            events.append("beginSlide")
        }

        func updatePose(
            progress _: Double,
            direction _: Int,
            reading _: EBookSlideReadingDirection,
            kind _: EBookSlideKind
        ) {}

        func updateNeighborImage(_: WebViewSnapshotPlatformImage, direction _: Int) {}
        func lockCommittedCover(direction _: Int) { events.append("lockCommittedCover") }
        func hideSlideLayers() { events.append("hideSlideLayers") }
        func resetAndHide() {
            curtainImage = nil
            isCurtainHidden = true
            events.append("resetAndHide")
        }
    }

    @MainActor
    func testHandleBeginSupersedingSessionDuringPendingPeekRestoreWithoutCurtainDoesNotHideSlideLayers() {
        let host = MockSlideHost()
        let overlay = RecordingSlideOverlay()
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
            "packageURL": "ebook://book-peek-supersede",
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 8,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        // Begin a non-protected session (seq 10) with no curtain image (mirrors live touch fallback path).
        coordinator.handleMessage([
            "action": "begin",
            "seq": 10,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 2,
            "targetPage": 3,
            "totalPages": 8,
            "isTouch": false,
            "progress": 0.15,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 10)
        XCTAssertNil(overlay.curtainImage)

        // Simulate an active peek with no curtain fallback image, then supersede seq 10 with seq 11.
        // handleBegin starts pendingPeekRestoreTask while curtainImage == nil and must NOT call
        // hideSlideLayers() prematurely before beginSlide replaces the layers.
        coordinator.markPeekActiveForTesting()
        overlay.events.removeAll()

        coordinator.handleMessage([
            "action": "begin",
            "seq": 11,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 2,
            "targetPage": 3,
            "totalPages": 8,
            "isTouch": false,
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 11)
        XCTAssertFalse(
            overlay.events.contains("hideSlideLayers"),
            "Superseding an active session while pendingPeekRestoreTask is active and curtainImage == nil must not hide slide layers prematurely"
        )
        XCTAssertTrue(overlay.events.contains("beginSlide"))
    }

    @MainActor
    func testCommitReportedTrackingSignatureNotClobberedByEarlierDeferredStateReady() throws {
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
            "packageURL": "ebook://book-sig-order",
            "sectionIndex": 1,
            "pageIndex": 3,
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
            packageURL: "ebook://book-sig-order",
            sectionIndex: 1,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 3)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 3)

        // Start a slide turn so subsequent stateReady is deferred during the active session.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 21,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "sectionIndex": 1,
            "page": 3,
            "targetPage": 4,
            "totalPages": 10,
            "isTouch": false,
            "progress": 0.25,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 21)

        // Earlier mid-session stateReady reports sig-2 while the commit is in flight.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book-sig-order",
            "sectionIndex": 1,
            "pageIndex": 3,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-2",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertTrue(coordinator.isPendingStateSyncAfterActiveSessionForTesting)

        // Commit settles with an even newer trackingSignature ("sig-3").
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "moved": true,
                "sectionIndex": 1,
                "pageIndex": 4,
                "totalPages": 10,
                "liveNavHidden": true,
                "trackingSignature": "sig-3",
                "reading": "ltr",
                "hasPrevSection": true,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 4,
            commitContext: ctx,
            shouldUpdateRingBuffer: true
        )
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "sig-3")

        // Ending the active session drains pendingStateSyncAfterActiveSession without clobbering "sig-3" back to "sig-2".
        coordinator.handleMessage([
            "action": "coverSettled",
            "seq": 21,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "sig-3")
        XCTAssertTrue(coordinator.isPendingForceStateSyncHarvestForTesting)
    }

    @MainActor
    func testRejectedChainedTurnKeepsCurrentPageAndRequestsLiveState() {
        let host = MockSlideHost()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: RecordingSlideOverlay(), touchTracker: tracker)
        defer { coordinator.teardown() }
        let context = makeContext(packageURL: "ebook://rejected", sectionIndex: 1, totalPages: 8,
                                  presentationSignature: "light", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": context.packageURL,
            "sectionIndex": 1, "pageIndex": 2, "totalPages": 8, "liveNavHidden": true,
            "presentationSignature": "light", "trackingSignature": "current", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: host.webView)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 2, capturedNavHidden: true, trackingSignature: "current"
        ), anchorPage: 2)
        coordinator.applyJSCommitResultForTesting([
            "ok": true, "committed": false, "moved": false, "reason": "sectionChanged",
            "sectionIndex": 1, "pageIndex": 1, "totalPages": 8, "liveNavHidden": false,
            "trackingSignature": "stale",
        ], committed: true, kind: .sameSection, direction: -1, expectedTargetPage: 3,
           commitContext: context.withSection(sectionIndex: 0, totalPages: 8), shouldUpdateRingBuffer: true)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 2)
        XCTAssertEqual(coordinator.knownStateLiveNavHiddenForTesting, true)
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "current")
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(2))
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertTrue(coordinator.isPendingStateSyncAfterActiveSessionForTesting)
    }

    @MainActor
    func testRejectedTurnFencesTheOldChapterUntilLiveStateIsPublished() {
        let host = MockSlideHost()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: RecordingSlideOverlay(), touchTracker: tracker)
        defer { coordinator.teardown() }
        let context = makeContext(packageURL: "ebook://stale-section", sectionIndex: 0, totalPages: 8,
                                  presentationSignature: "light", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "packageURL": context.packageURL, "sectionIndex": 0, "pageIndex": 2,
            "totalPages": 8, "presentationSignature": "light", "trackingSignature": "old",
        ], webView: host.webView)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 2, capturedNavHidden: false, trackingSignature: "old"
        ), anchorPage: 2)
        coordinator.handleMessage([
            "action": "begin", "seq": 7, "direction": 1, "reading": "ltr", "kind": "sameSection",
            "sectionIndex": 0, "page": 2, "targetPage": 3, "totalPages": 8, "isTouch": false, "progress": 0.2,
        ], webView: host.webView)
        coordinator.applyJSCommitResultForTesting([
            "ok": true, "committed": false, "moved": false, "reason": "sectionChanged", "sectionIndex": 1,
        ], committed: true, kind: .sameSection, direction: 1, expectedTargetPage: 3,
           commitContext: context, shouldUpdateRingBuffer: true)
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertFalse(coordinator.canStartNativeChainedSlideNow())
        coordinator.handleMessage(["action": "coverSettled", "seq": 7], webView: host.webView)
        XCTAssertNil(coordinator.knownStatePageIndexForTesting)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 0)
        XCTAssertTrue(coordinator.isPendingForceStateSyncHarvestForTesting)
    }

    @MainActor
    func testSupersededByChainedJumpCommitResultDoesNotPurgeRingBuffer() {
        let host = MockSlideHost()
        let overlay = RecordingSlideOverlay()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://book",
            sectionIndex: 0,
            totalPages: 12,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://book",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 12,
            "liveNavHidden": true,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "rtl",
            "hasPrevSection": false,
            "hasNextSection": true,
        ], webView: host.webView)
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(
            img,
            for: .init(context: ctx, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 2
        )
        coordinator.storeSnapshotForTesting(
            img,
            for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true, trackingSignature: "sig-1"),
            anchorPage: 2
        )
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 2)

        // When an intermediate commit returns supersededByChainedJump=true with pageIndex != expectedTargetPage,
        // applyJSCommitResult must not mark a deferred purge or wipe cached entries.
        coordinator.applyJSCommitResultForTesting(
            [
                "ok": true,
                "committed": true,
                "moved": false,
                "supersededByChainedJump": true,
                "sectionIndex": 0,
                "pageIndex": 5,
                "totalPages": 12,
                "liveNavHidden": true,
                "trackingSignature": "sig-1",
                "reading": "rtl",
                "hasPrevSection": false,
                "hasNextSection": true,
            ],
            committed: true,
            kind: .sameSection,
            direction: 1,
            expectedTargetPage: 3,
            commitContext: ctx,
            shouldUpdateRingBuffer: false
        )
        XCTAssertFalse(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 2)
    }

    @MainActor
    func testSlideTransitionOverlayRevealLiveWebViewUnderneathMakesUnderSheetTransparent() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let webView = MockSlideHost().webView
        let img = makeTestImage()
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: img,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0.05,
            isNearBlackPaper: false
        )
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)

        overlay.updatePose(progress: 0.5, direction: 1, reading: .rtl, kind: .sameSection)

        // Backward direction must not reveal live WebView underneath.
        overlay.revealLiveWebViewUnderneath(webView, direction: -1)
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)

        // Forward direction makes underSheetView transparent so live WebView shows underneath.
        overlay.revealLiveWebViewUnderneath(webView, direction: 1)
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        XCTAssertTrue(overlay.underSheetView.imageView.isHidden)
        XCTAssertEqual(webView.layer.sublayerTransform.m41, -68.25, accuracy: 0.01)

        // Updating image or starting a new slide restores opaque paperView.
        overlay.updateNeighborImage(img, direction: 1)
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)
        XCTAssertFalse(overlay.underSheetView.imageView.isHidden)
        XCTAssertEqual(webView.layer.sublayerTransform.m41, 0, accuracy: 0.01)
    }

    @MainActor
    func testSideButtonBeginSuppressedDuringLookupWithoutBlockingBoundaryTurn() async {
        let host = MockSlideHost()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(host.webView)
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

        var cancelledSeqs: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCompleteNativeSlideTurn"),
               args["committed"] == nil,
               let seq = args["seq"] as? Int {
                cancelledSeqs.append(seq)
            }
            return ["ok": true]
        }

        func beginMessage(seq: Int, isSideButton: Bool) -> [String: Any] {
            var message: [String: Any] = [
                "action": "begin",
                "seq": seq,
                "direction": 1,
                "reading": "ltr",
                "kind": "sameSection",
                "sectionIndex": 1,
                "page": 2,
                "targetPage": 3,
                "totalPages": 6,
                "isTouch": false,
                "hasPrevSection": true,
                "hasNextSection": true,
            ]
            if isSideButton {
                message["isSideButton"] = true
            }
            return message
        }

        host.shouldSuppressSideButtonPageTurnForLookup = true
        coordinator.handleMessage(beginMessage(seq: 11, isSideButton: true), webView: host.webView)
        await Task.yield()
        await Task.yield()
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(host.cancelLookupCount, 0)
        XCTAssertEqual(cancelledSeqs, [11])

        // Non-side-button (e.g. lookup boundary) turn must still be admitted while lookup is presented.
        coordinator.handleMessage(beginMessage(seq: 12, isSideButton: false), webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 12)
        coordinator.handleMessage(["action": "cancel", "seq": 12], webView: host.webView)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // Once lookup + suppression cooldown clear, side-button turn is admitted again.
        host.shouldSuppressSideButtonPageTurnForLookup = false
        coordinator.handleMessage(beginMessage(seq: 13, isSideButton: true), webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 13)
        coordinator.handleMessage(["action": "cancel", "seq": 13], webView: host.webView)
    }

    @MainActor
    func testTouchStartedDuringLookupCannotTriggerSlideBeginAfterDismissal() async {
        let host = MockSlideHost()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(host.webView)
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

        var cancelledSeqs: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCompleteNativeSlideTurn"),
               args["committed"] == nil,
               let seq = args["seq"] as? Int {
                cancelledSeqs.append(seq)
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "sectionIndex": 1,
            "pageIndex": 2,
            "totalPages": 6,
            "reading": "ltr",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)

        func touchBeginMessage(seq: Int, deferredTouchFlick: Bool = false) -> [String: Any] {
            [
                "action": "begin",
                "seq": seq,
                "direction": 1,
                "reading": "ltr",
                "kind": "sameSection",
                "sectionIndex": 1,
                "page": 2,
                "targetPage": 3,
                "totalPages": 6,
                "isTouch": true,
                "deferredTouchFlick": deferredTouchFlick,
                "hasPrevSection": true,
                "hasNextSection": true,
            ]
        }

        // Touch begins while lookup is presented, then lookup closes before begin arrives.
        host.isNativeLookupPresentedForSlide = true
        tracker.beginSyntheticTouchForTesting(x: 340, y: 400, timeMs: 0, startUptime: 10.0)
        host.isNativeLookupPresentedForSlide = false
        coordinator.handleMessage(touchBeginMessage(seq: 21), webView: host.webView)
        await Task.yield()
        await Task.yield()
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(cancelledSeqs, [21])

        // Even after that touch ends, a deferred flick replayed from it is rejected.
        tracker.endSyntheticTouchForTesting(x: 332, y: 400, timeMs: 40, nowUptime: 10.04)
        coordinator.handleMessage(touchBeginMessage(seq: 22, deferredTouchFlick: true), webView: host.webView)
        await Task.yield()
        await Task.yield()
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(cancelledSeqs, [21, 22])

        // A brand-new touch started after lookup dismissal is admitted normally.
        tracker.beginSyntheticTouchForTesting(x: 340, y: 400, timeMs: 200, startUptime: 10.2)
        coordinator.handleMessage(touchBeginMessage(seq: 23), webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 23)
        coordinator.handleMessage(["action": "cancel", "seq": 23], webView: host.webView)
    }
#endif

}
#endif
