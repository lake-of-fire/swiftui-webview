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
    @MainActor
    func testAsymmetricContinuousCornerShadowPathMatchesRoundedCornersWithoutInwardRecession() {
        let rect = CGRect(x: 0, y: 0, width: 390, height: 844)
        let radii = EBookSlideCornerRadii(topLeft: 55, topRight: 0, bottomLeft: 47, bottomRight: 0)
        let path = SlideEdgeShadowView.makeContinuousRoundedRectPath(in: rect, radii: radii)
        XCTAssertEqual(path.boundingBox.width, 390, accuracy: 0.5)
        XCTAssertEqual(path.boundingBox.height, 844, accuracy: 0.5)
        // Top-right and bottom-right have 0 radius (sharp corners must stay inside path).
        XCTAssertTrue(path.contains(CGPoint(x: 389, y: 1)))
        XCTAssertTrue(path.contains(CGPoint(x: 389, y: 843)))
        // Top-left 55pt corner excludes extreme corner vertex (1, 1)...
        XCTAssertFalse(path.contains(CGPoint(x: 1, y: 1)))
        // ...and at 45 degrees from the corner, an exact 55pt continuous corner passes near
        // (16.1, 16.1), whereas the old 1.28x circular bug receded inward to (20.6, 20.6).
        // Verify (18, 18) is INSIDE the path (would fail if receded inward by 6pt).
        XCTAssertTrue(path.contains(CGPoint(x: 18, y: 18)))
        // Bottom-left 47pt corner similarly excludes (1, 843) while containing (16, 828).
        XCTAssertFalse(path.contains(CGPoint(x: 1, y: 843)))
        XCTAssertTrue(path.contains(CGPoint(x: 16, y: 828)))
    }

    func testCardChromeUsesLiveVisibilityOnlyForTheOriginalOutgoingPage() {
        let chrome = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "5 pages left in book",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "20%", currentPageNumber: 3,
            totalBookPages: 10, topInset: 24, bottomPadding: 73, showsMarkReadButton: true,
            liveNavigationHidden: true)
        let live = chrome.resolvedLabels(forPage: 3, sourcePage: 3, sectionIndex: 0,
            totalSectionPages: 10, hasNextSection: false, navHidden: false,
            kind: .sameSection, isCurrentSheet: true)
        XCTAssertTrue(live.markReadNavHidden)
        XCTAssertEqual(live.topPrimaryText, "")
        let returning = chrome.resolvedLabels(forPage: 3, sourcePage: 3, sectionIndex: 0,
            totalSectionPages: 10, hasNextSection: false, navHidden: false,
            kind: .sameSection, isCurrentSheet: true, isChainedContinuation: true)
        XCTAssertFalse(returning.markReadNavHidden)
        XCTAssertEqual(returning.topPrimaryText, "Book")
        XCTAssertEqual(returning.topSecondaryText, "5 pages left in book")

        let tablet = EBookSlideChromeLabels(bookTitleLabel: "", pagesLeftLabel: "",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: false,
            usesPhoneTopLayout: false, bottomPercentText: "100%", currentPageNumber: 8,
            totalBookPages: 8, topInset: 24, bottomPadding: 73)
        let previous = tablet.resolvedLabels(forPage: 7, sourcePage: 8, sectionIndex: 0,
            totalSectionPages: 10, hasNextSection: false, navHidden: false,
            kind: .sameSection, isCurrentSheet: false, direction: -1)
        XCTAssertEqual(previous.topPrimaryText, "1 page left in book")
    }

    @MainActor
    func testChromeLabelsPreserveIPadCurrentPagesLeftAndChainedPageDeltas() {
        let iPadChrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: false, // ReaderContainer passes false on iPad
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: false,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 24,
            bottomPadding: 93
        )
        let currentLabels = iPadChrome.resolvedLabels(
            forPage: 3,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: true
        )
        XCTAssertEqual(currentLabels.topPrimaryText, "5 pages left in chapter")
        XCTAssertEqual(currentLabels.topSecondaryText, "")
        XCTAssertEqual(currentLabels.bottomPercentText, "20%")

        let prevLabels = iPadChrome.resolvedLabels(
            forPage: 2,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: false
        )
        XCTAssertEqual(prevLabels.topPrimaryText, "6 pages left in chapter")
        XCTAssertEqual(prevLabels.topSecondaryText, "")
        XCTAssertEqual(prevLabels.bottomPercentText, "19%")
    }

    @MainActor
    func testImmediateCardsUseSourceHighlightPaintAndLookaheadPredictsNextSource() {
        let context = EBookSlideSnapshotContext(packageURL: "ebook://paint", sectionIndex: 2,
            totalPages: 12, presentationSignature: "light", viewportSize: CGSize(width: 390, height: 844))
        for hidden in [true, false] {
            let targets = EBookSlideSnapshotRingBuffer<String>().missingWindowTargets(
                currentPage: 5, context: context, liveNavHidden: hidden)
            XCTAssertEqual(targets.filter(\.isImmediateNeighbor).map(\.simulatedNavHidden), [hidden, hidden])
            XCTAssertEqual(targets.first { $0.pageIndex == 7 }?.simulatedNavHidden, true)
        }
    }

    @MainActor
    func testSnapshotPassCapturesBothNeighborsBeforeSpeculativePages() {
        typealias Target = EBookSlideSnapshotRingBuffer<UIImage>.WindowHarvestTarget
        let targets = [10, 11, 12, 13, 14, 8, 7].map {
            Target(pageIndex: $0, simulatedNavHidden: $0 > 9, isImmediateNeighbor: abs($0 - 9) == 1)
        }
        XCTAssertEqual(EBookNativeSlideCoordinator.harvestBatch(targets, liveNavHidden: true).map(\.pageIndex), [10, 8])
        XCTAssertEqual(EBookNativeSlideCoordinator.harvestBatch(targets, liveNavHidden: false).map(\.pageIndex), [8, 10])
        let distant = targets.filter { !$0.isImmediateNeighbor }
        XCTAssertEqual(EBookNativeSlideCoordinator.harvestBatch(distant, liveNavHidden: true).map(\.pageIndex), [11, 12, 13])
    }

    @MainActor
    final class FrameProbe: NSObject {
        var ticks: [CFTimeInterval] = []
        @objc func tick(_ link: CADisplayLink) { ticks.append(link.timestamp) }
    }

#if DEBUG
    @MainActor
    func testCachedCompositorSettleWaitsForBothTheAnimationAndItsCommit() async throws {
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
        let nativeReply = AsyncStream<Void>.makeStream()
        defer {
            nativeReply.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }
        let context = makeContext(packageURL: "ebook://overlap", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": false, "themeBackground": "#ffffff", "reading": "ltr",
        ], webView: web)
        for page in 3...5 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: page > 4, trackingSignature: "stable"
            ), anchorPage: 3)
        }
        var commitments: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { [weak coordinator] body, args in
            guard let seq = args["seq"] as? Int else { return ["ok": false] }
            if body.contains("manabiCompleteNativeSlideTurn"), args["committed"] as? Bool == true {
                commitments.append(seq)
                coordinator?.handleMessage(["action": "coverSettled", "seq": seq], webView: web)
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": 4,
                        "totalPages": 10, "trackingSignature": "stable", "liveNavHidden": true]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                commitments.append(seq)
                XCTAssertEqual(args["targetPage"] as? Int, 5)
                for await _ in nativeReply.stream { break }
                return ["ok": false, "moved": false]
            }
            return ["ok": false]
        }

        let begin: [String: Any] = ["action": "begin", "seq": 1, "sectionIndex": 0,
            "page": 3, "targetPage": 4, "totalPages": 10, "direction": 1, "reading": "ltr",
            "kind": "sameSection", "isTouch": false, "progress": 0.001, "themeBackground": "#ffffff"]
        let animationKey = "reader.card.transform.translation.x"
        coordinator.handleMessage(begin, webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 1, "commit": true], webView: web)
        let animation = try XCTUnwrap(overlay.overSheetView.layer.animation(forKey: animationKey))
        XCTAssertEqual(animation.preferredFrameRateRange.preferred, Float(scene.screen.maximumFramesPerSecond))
        coordinator.advanceCompositorSettleForTesting(remainingMs: 150)
        XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 100)
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
        for _ in 0..<100 where coordinator.hasCommitPipelineWorkForTesting {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(commitments, [1])
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 4)
        coordinator.handleMessage(begin, webView: web)
        coordinator.handleMessage(["action": "cancel", "seq": 1], webView: web)
        coordinator.handleMessage(["action": "cancel"], webView: web)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertNotNil(overlay.overSheetView.layer.animation(forKey: animationKey))
        coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertTrue(overlay.isHidden)

        // The live page has now finished dimming. Seed the refreshed current
        // snapshot so the next turn exercises the exact cached-pair path.
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 4, capturedNavHidden: true, trackingSignature: "stable"
        ), anchorPage: 4)
        let touchStart = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, web, x: 250, y: 200, timeMs: 0, startUptime: touchStart)
        tracker.moveSyntheticTouchForTesting(x: 210, y: 200, timeMs: 20, nowUptime: touchStart + 0.02)
        tracker.endSyntheticTouchForTesting(x: 145, y: 200, timeMs: 35, nowUptime: touchStart + 0.035)
        let nativeSeq = try XCTUnwrap(coordinator.activeSessionSeqForTesting)
        XCTAssertLessThan(nativeSeq, 0)
        XCTAssertNotNil(overlay.overSheetView.layer.animation(forKey: animationKey))
        coordinator.advanceCompositorSettleForTesting(remainingMs: 1)
        for _ in 0..<100 where commitments.count < 2 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(commitments, [1, nativeSeq])
        XCTAssertFalse(overlay.isHidden)
        coordinator.handleViewportResize(newSize: CGSize(width: 320, height: 640))
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)
        XCTAssertNil(overlay.overSheetView.layer.animation(forKey: animationKey))
        XCTAssertFalse(overlay.underSheetView.isHidden)
        XCTAssertFalse(overlay.isHidden)
        nativeReply.continuation.finish()
        for _ in 0..<100 where coordinator.activeSessionSeqForTesting != nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(commitments, [1, nativeSeq])
        XCTAssertNil(coordinator.knownStatePageIndexForTesting)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 0)

        // A new tracking revision can arrive before the lead frame without
        // immediately replacing the current state. Fall back to the final tick.
        var ready: [String: Any] = [
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": false, "reading": "ltr",
        ]
        coordinator.handleMessage(ready, webView: web)
        for page in 3...4 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: false, trackingSignature: "stable"
            ), anchorPage: 3)
        }
        coordinator.handleMessage(begin.merging(["seq": 3]) { _, new in new }, webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 3, "commit": true], webView: web)
        ready["trackingSignature"] = "updated"
        coordinator.handleMessage(ready, webView: web)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 50)
        XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting)
        coordinator.advanceCompositorSettleForTesting(remainingMs: -1)
        XCTAssertTrue(coordinator.hasCommitPipelineWorkForTesting)
    }

    // Use real WebKit captures with a deterministic chapter and bridge. Report
    // device timings for comparisons without wall-clock performance assertions.
    @MainActor
    func testDeviceCardSnapshotHandoff() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        overlay.curlEnabled = false
        let probe = FrameProbe()
        let link = CADisplayLink(target: probe, selector: #selector(FrameProbe.tick(_:)))
        link.preferredFramesPerSecond = scene.screen.maximumFramesPerSecond
        link.add(to: .main, forMode: .common)
        defer {
            link.invalidate()
            coordinator.teardown()
            window.isHidden = true
        }
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="writing-mode:vertical-rl;font:22px/1.7 system-ui">
            <b id="page">9</b>\(String(repeating: "図書館で<ruby>本<rt>ほん</rt></ruby>を読む。", count: 80))
            </body>
            """, baseURL: nil)
        let start = CACurrentMediaTime()
        while web.isLoading && CACurrentMediaTime() - start < 5 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Establish an idle callback baseline without a running slide, JS
        // navigation, or capture. Include test-host startup in this sample.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let idleGaps = zip(probe.ticks.dropFirst(), probe.ticks).map { $0 - $1 }
        let idleMaxMs = Int((idleGaps.max() ?? 0) * 1000)
        var state: [String: Any] = ["action": "stateReady", "enabled": true, "ok": true,
            "packageURL": "ebook://profile", "sectionIndex": 0, "pageIndex": 9, "totalPages": 26,
            "liveNavHidden": true, "presentationSignature": "light", "trackingSignature": "stable",
            "themeBackground": "#ffffff", "reading": "ltr"]
        var batches: [[Int]] = []
        var passStart: CFTimeInterval?
        var passTimes: [Int] = []
        var destination = 9
        var commitAt = start
        var commitReturnedAt = start
        var coverReleasedAt = start
        var committedSequences: [Int] = []
        var waitingForTouch = true
        host.onSlideTransitionActiveChanged = { isActive in
            if !isActive { coverReleasedAt = CACurrentMediaTime() }
        }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("canRunSilentSnapshotHarvest") {
                var preflight = state
                preflight["stationaryPaint"] = "\(committedSequences.count):0"
                return preflight
            }
            if body.contains("beginSilentSnapshotPeek"), let page = args["page"] as? Int {
                if passStart == nil {
                    passStart = CACurrentMediaTime()
                    batches.append([])
                }
                batches[batches.count - 1].append(page)
                if batches.count == 2 {
                    let deadline = CACurrentMediaTime() + 4
                    while waitingForTouch && !Task.isCancelled && CACurrentMediaTime() < deadline {
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                }
                _ = try? await web.evaluateJavaScript("document.getElementById('page').textContent='\(page)'")
                return ["ok": true, "page": page]
            }
            if body.contains("endSilentSnapshotPeek"), let since = passStart {
                passTimes.append(Int((CACurrentMediaTime() - since) * 1000))
                // The real viewer holds restoration for two display frames.
                let frame = probe.ticks.count
                let restoreBegan = CACurrentMediaTime()
                while probe.ticks.count < frame + 2 && CACurrentMediaTime() - restoreBegan < 0.3 {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                passStart = nil
                _ = try? await web.evaluateJavaScript("document.getElementById('page').textContent='\(state["pageIndex"]!)'")
            }
            let initialCommit = body.contains("manabiCompleteNativeSlideTurn")
                && args["committed"] as? Bool == true
            if initialCommit || body.contains("manabiCommitNativeChainedTurn") {
                if !initialCommit { XCTAssertEqual(args["targetPage"] as? Int, destination) }
                committedSequences.append(args["seq"] as? Int ?? 0)
                commitAt = CACurrentMediaTime()
                state["pageIndex"] = destination
                state["liveNavHidden"] = destination == 10
                _ = try? await web.evaluateJavaScript("document.getElementById('page').textContent='\(destination)'")
                commitReturnedAt = CACurrentMediaTime()
                return state.merging(["committed": true, "moved": true]) { _, new in new }
            }
            return ["ok": true]
        }
        coordinator.handleMessage(state, webView: web)
        let deadline = CACurrentMediaTime() + 8
        while (coordinator.ringBufferCachedPageCountForTesting < 3 || coordinator.isPeekActiveForTesting)
            && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(10))
        XCTAssertEqual(batches.first, [10, 8])
        // Interrupt a speculative capture after both adjacent pages are hot.
        // Replay an eligible finger drag once per frame until claimed.
        let peekDeadline = CACurrentMediaTime() + 3
        while !coordinator.isPeekActiveForTesting && CACurrentMediaTime() < peekDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(coordinator.isPeekActiveForTesting)
        waitingForTouch = false
        host.enablesImmediateNativeIdleTouchSlide = true
        let touchStart = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, web, x: 250, y: 300, timeMs: touchStart * 1000, startUptime: touchStart)
        for step in 1...20 {
            tracker.moveSyntheticTouchForTesting(x: 250 - CGFloat(step * 6), y: 300, timeMs: CACurrentMediaTime() * 1000)
            if coordinator.activeSessionSeqForTesting != nil { break }
            try await Task.sleep(nanoseconds: 8_333_333)
        }
        let claimMs = (CACurrentMediaTime() - touchStart) * 1000
        let claimedDuringRestore = coordinator.hasPendingPeekRestoreForTesting
        XCTAssertTrue(claimedDuringRestore, "An exact cached pair should respond before the DOM restores")
        XCTAssertNotNil(coordinator.activeSessionSeqForTesting)
        tracker.endSyntheticTouchForTesting(x: tracker.latestX, y: 300, timeMs: CACurrentMediaTime() * 1000, cancelled: true)
        while (coordinator.activeSessionSeqForTesting != nil || coordinator.hasPendingPeekRestoreForTesting)
            && CACurrentMediaTime() - touchStart < 3 {
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 9)
        host.enablesImmediateNativeIdleTouchSlide = false
        let coldPasses = batches
        let coldTimes = passTimes
        // The fixture's page pixels do not depend on navigation chrome.
        // Use the WebKit-captured current page for the backward turn as well.
        let context = makeContext(packageURL: "ebook://profile", sectionIndex: 0, totalPages: 26,
                                  presentationSignature: "light", viewportSize: web.bounds.size)
        let pageNine = try XCTUnwrap(coordinator.resolveNeighborSnapshot(
            forPage: 9, sourceNavHidden: false, kind: .sameSection, context: context, requiredTrackingSignature: "stable"
        ).image)
        let pageTen = try XCTUnwrap(coordinator.resolveNeighborSnapshot(
            forPage: 10, sourceNavHidden: true, kind: .sameSection, context: context, requiredTrackingSignature: "stable"
        ).image)
        state["liveNavHidden"] = false
        coordinator.handleMessage(state, webView: web)
        coordinator.storeSnapshotForTesting(pageNine, for: .init(
            context: context, pageIndex: 9, capturedNavHidden: false, trackingSignature: "stable"
        ), anchorPage: 9)
        var turns: [String] = []
        var expectedCommits: [Int] = []
        let sheets = [overlay.overSheetView, overlay.underSheetView]
        let layers = sheets.flatMap { [$0.layer, $0.shadeView.layer, $0.liftView.layer] }
            + [overlay.edgeShadowView.layer, overlay.edgeShadowView.hairlineLayer]
        func assertReset() {
            for layer in layers {
                XCTAssertFalse(layer.animationKeys()?.contains { $0.hasPrefix("reader.card.") } == true)
            }
            for sheet in sheets { XCTAssertTrue(sheet.transform.isIdentity) }
        }
        for seq in 1...7 {
            let page = try XCTUnwrap(coordinator.knownStatePageIndexForTesting)
            destination = seq.isMultiple(of: 2) ? 9 : 10
            // Model the completed post-transition refresh. The fixture has no
            // status highlights so the actual page pixels are unchanged.
            for (index, image) in [(9, pageNine), (10, pageTen)] {
                coordinator.storeSnapshotForTesting(image, for: .init(
                    context: context, pageIndex: index, capturedNavHidden: page == 10, trackingSignature: "stable"
                ), anchorPage: page)
            }
            let began = CACurrentMediaTime()
            probe.ticks.removeAll(keepingCapacity: true)
            let nativeTurn = seq.isMultiple(of: 2)
            if nativeTurn {
                host.enablesImmediateNativeIdleTouchSlide = true
                beginEligibleSlideTouch(tracker, coordinator, web, x: 100, y: 200, timeMs: 0, startUptime: began)
                tracker.moveSyntheticTouchForTesting(x: 135, y: 200, timeMs: 20, nowUptime: began + 0.02)
                tracker.endSyntheticTouchForTesting(x: 220, y: 200, timeMs: 35, nowUptime: began + 0.035)
                host.enablesImmediateNativeIdleTouchSlide = false
            } else {
                coordinator.handleMessage(["action": "begin", "seq": seq, "sectionIndex": 0,
                    "page": page, "targetPage": destination, "totalPages": 26,
                    "direction": destination - page, "reading": "ltr", "kind": "sameSection",
                    "isTouch": false, "progress": 0.001, "themeBackground": "#ffffff"], webView: web)
                coordinator.handleMessage(["action": "finish", "seq": seq, "commit": true], webView: web)
            }
            let activeSeq = nativeTurn ? try XCTUnwrap(coordinator.activeSessionSeqForTesting) : seq
            if nativeTurn { XCTAssertLessThan(activeSeq, 0) }
            let setupMs = (CACurrentMediaTime() - began) * 1000
            let animationKey = "reader.card.transform.translation.x"
            let layer = overlay.overSheetView.layer
            let animation = layer.animation(forKey: animationKey)
            if !UIAccessibility.isReduceMotionEnabled {
                XCTAssertNotNil(animation)
            }
            let animationEnd = animation.map { layer.convertTime($0.beginTime + $0.duration, to: nil) }
            if seq == 5 {
                coordinator.handleMessage(["action": "preempt", "seq": seq], webView: web)
            } else if seq == 7 {
                coordinator.handleViewportResize(newSize: CGSize(width: 320, height: 640))
                assertReset()
                break
            }
            expectedCommits.append(activeSeq)
            while coordinator.activeSessionSeqForTesting != nil && CACurrentMediaTime() - began < 3 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            XCTAssertEqual(coordinator.knownStatePageIndexForTesting, destination)
            assertReset()
            guard seq <= 4 else { continue }
            let gaps = zip(probe.ticks.dropFirst(), probe.ticks).map { $0 - $1 }
            let largestGap = gaps.indices.max { gaps[$0] < gaps[$1] }
            let gapAt = largestGap.map { Int((probe.ticks[$0] - began) * 1000) } ?? -1
            let overlap = animationEnd.map { Int(($0 - commitAt) * 1000) }
            let coverHold = animationEnd.map { Int((coverReleasedAt - $0) * 1000) }
            turns.append([
                "seq=\(activeSeq)", "setup=\(Int(setupMs))", "commitStart=\(Int((commitAt - began) * 1000))",
                "commitDuration=\(Int((commitReturnedAt - commitAt) * 1000))",
                "reveal=\(Int((coverReleasedAt - began) * 1000))",
                "overlap=\(overlap.map(String.init) ?? "-")", "coverHold=\(coverHold.map(String.init) ?? "-")",
                "frames=\(probe.ticks.count)", "worstGap=\(Int((gaps.max() ?? 0) * 1000))", "gapAt=\(gapAt)",
            ].joined(separator: " "))
        }
        XCTAssertEqual(committedSequences, expectedCommits)
        let report = "idleMaxMs=\(idleMaxMs) claimMs=\(claimMs) duringRestore=\(claimedDuringRestore) coldPages=\(coldPasses) coldMs=\(coldTimes) turnsMs=\(turns) allBatches=\(batches)"
        let attachment = XCTAttachment(string: report)
        attachment.name = "Card snapshot timings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testProgrammaticAdvanceStartsMovingBeforeUncachedDestinationReplies() async throws {
        guard !UIAccessibility.isReduceMotionEnabled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires an animated foreground window")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        host.returnRealDisplayLink = true
        let web = host.webView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        let gate = AsyncStream<Void>.makeStream()
        defer {
            gate.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }
        // A just-constructed WKWebView may have no rendered framebuffer.
        // Mark & Advance always starts with an already displayed page.
        web.loadHTMLString("<body>Marked page</body>", baseURL: nil)
        for _ in 0..<150 where web.isLoading {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(web.snapshotView(afterScreenUpdates: true))
        var jumps = 0
        var commits = 0
        let state: [String: Any] = [
            "action": "stateReady", "enabled": true, "packageURL": "ebook://mark-advance",
            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10, "liveNavHidden": false,
            "presentationSignature": "light", "trackingSignature": "marked", "reading": "ltr",
        ]
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                jumps += 1
                XCTAssertEqual(args["page"] as? Int, 3)
                for await _ in gate.stream { break }
                return ["ok": true, "page": 3, "totalPages": 10]
            }
            if body.contains("manabiCompleteNativeSlideTurn") {
                commits += 1
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0,
                        "pageIndex": 3, "totalPages": 10, "liveNavHidden": true, "trackingSignature": "marked"]
            }
            return ["ok": false]
        }
        coordinator.handleMessage(state, webView: web)
        coordinator.handleMessage([
            "action": "begin", "seq": 91, "page": 2, "targetPage": 3, "sectionIndex": 0, "totalPages": 10,
            "reading": "ltr", "direction": 1, "kind": "sameSection", "isTouch": false, "progress": 0.001,
        ], webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 91, "commit": true], webView: web)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true])
        XCTAssertNotNil(coordinator.activeDisplayLinkPreferredFrameRateRangeForTesting)
        for _ in 0..<60 where jumps == 0 || abs(overlay.overSheetView.transform.tx) < 2 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(jumps, 1)
        XCTAssertGreaterThan(abs(overlay.overSheetView.transform.tx), 1)
        XCTAssertEqual(commits, 0)
        gate.continuation.finish()
        for _ in 0..<160 where coordinator.activeSessionSeqForTesting != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 3)
        XCTAssertTrue(CATransform3DIsIdentity(web.layer.sublayerTransform))
    }

    @MainActor
    func testProgrammaticPageTurnRuns120HzDisplayLinkAndChainedSwipesAdvanceChromeLabels() {
        let host = MockSlideHost()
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
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 107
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
            "packageURL": "ebook://prog-chain",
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
            packageURL: "ebook://prog-chain",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        for p in 2...5 {
            coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: p, capturedNavHidden: p > 4, trackingSignature: "sig-1"), anchorPage: 3)
        }

        // Programmatic forward turn (keyboard ArrowRight / edge tap): isTouch = false, begin + finish.
        coordinator.handleMessage([
            "action": "begin",
            "seq": 10,
            "sectionIndex": 0,
            "page": 3,
            "targetPage": 4,
            "totalPages": 10,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": false,
            "progress": 0.001,
            "themeBackground": "#ffffff",
            "hasPrevSection": true,
            "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true])
        XCTAssertEqual(overlay.overSheetView.topSecondaryLabel.text, "5 pages left in chapter")
        XCTAssertEqual(overlay.overSheetView.bottomPercentLabel.text, "20%")
        XCTAssertEqual(overlay.underSheetView.bottomPercentLabel.text, "21%")

        coordinator.handleMessage([
            "action": "finish",
            "seq": 10,
            "commit": true,
        ], webView: host.webView)
        let frameRateRange = coordinator.activeDisplayLinkPreferredFrameRateRangeForTesting
        XCTAssertNotNil(frameRateRange)
        XCTAssertEqual(frameRateRange?.preferred, 120)
        XCTAssertEqual(frameRateRange?.minimum, 120)
        XCTAssertEqual(frameRateRange?.maximum, 120)

        // While page 3 -> 4 is settling (before SwiftUI updates slideChromeLabels),
        // chain a swipe forward (4 -> 5) and verify outgoing shows page 4 (21%) and incoming shows page 5 (22%)!
        // Page 3 owns the visible header. Pages 4 and 5 have hidden navigation,
        // including when page 4 becomes the next outgoing card.
        XCTAssertFalse(overlay.overSheetView.topPrimaryLabel.isHidden)
        XCTAssertEqual(overlay.overSheetView.topPrimaryLabel.text, "Test Book")
        XCTAssertTrue(overlay.underSheetView.topPrimaryLabel.isHidden)
        XCTAssertTrue(overlay.underSheetView.topSecondaryLabel.isHidden)

        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "4 pages left in chapter",
            showsTopLabels: false,
            showsPagesLeft: false,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "21%",
            currentPageNumber: 22,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73
        )
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 200, y: 300, timeMs: 100, startUptime: 20.0)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 300, timeMs: 108, nowUptime: 20.008)
        XCTAssertTrue(overlay.overSheetView.topPrimaryLabel.isHidden)
        XCTAssertTrue(overlay.overSheetView.topSecondaryLabel.isHidden)
        XCTAssertEqual(overlay.overSheetView.bottomPercentLabel.text, "21%")
        XCTAssertTrue(overlay.underSheetView.topPrimaryLabel.isHidden)
        XCTAssertTrue(overlay.underSheetView.topSecondaryLabel.isHidden)
        XCTAssertEqual(overlay.underSheetView.bottomPercentLabel.text, "22%")
    }
#endif

    func testChromeLabelsFollowEachSheetAcrossDirectionsAndCrossChapter() {
        let visibleChrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: true,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73
        )
        let forwardNeighbor = visibleChrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1
        )
        XCTAssertEqual(forwardNeighbor.topPrimaryText, "")
        XCTAssertEqual(forwardNeighbor.topSecondaryText, "")
        XCTAssertEqual(forwardNeighbor.bottomPercentText, "21%")

        let crossChapterForward = visibleChrome.resolvedLabels(
            forPage: 1,
            sourcePage: 8,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .crossChapter,
            isCurrentSheet: false,
            direction: 1
        )
        XCTAssertEqual(crossChapterForward.topPrimaryText, "")
        XCTAssertEqual(crossChapterForward.topSecondaryText, "")
        XCTAssertEqual(crossChapterForward.bottomPercentText, "21%")

        let crossChapterBackward = visibleChrome.resolvedLabels(
            forPage: -1,
            sourcePage: 1,
            sectionIndex: 1,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .crossChapter,
            isCurrentSheet: false,
            direction: -1
        )
        XCTAssertEqual(crossChapterBackward.topPrimaryText, "Test Book")
        XCTAssertEqual(crossChapterBackward.topSecondaryText, "")
        XCTAssertEqual(crossChapterBackward.bottomPercentText, "19%")

        let hiddenTopChrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: false,
            showsPagesLeft: false,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73
        )
        let backwardNeighborWhenHidden = hiddenTopChrome.resolvedLabels(
            forPage: 2,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: -1
        )
        XCTAssertEqual(backwardNeighborWhenHidden.topPrimaryText, "Test Book")
        XCTAssertEqual(backwardNeighborWhenHidden.topSecondaryText, "6 pages left in chapter")
        XCTAssertEqual(backwardNeighborWhenHidden.bottomPercentText, "19%")
    }

    @MainActor
    func testSlideEdgeOutlineIsOnePixelFaintGrayDuringSlideOnly() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        let img = makeTestImage()

        // Hidden at rest before any slide begins.
        XCTAssertTrue(overlay.edgeShadowView.isHidden)

        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: img,
            neighborImage: img,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.updatePose(progress: 0.4, direction: 1, reading: .ltr, kind: .sameSection)

        // Visible during active slide on standard light paper with 1-pixel exterior stroke.
        XCTAssertFalse(overlay.edgeShadowView.isHidden)
        XCTAssertGreaterThan(overlay.edgeShadowView.alpha, 0)
        XCTAssertFalse(overlay.edgeShadowView.hairlineLayer.isHidden)
        let scale = max(1, overlay.edgeShadowView.hairlineLayer.contentsScale)
        XCTAssertEqual(overlay.edgeShadowView.hairlineLayer.lineWidth, 2.0 / scale, accuracy: 0.001)
        XCTAssertEqual(
            overlay.edgeShadowView.hairlineLayer.strokeColor,
            SlideEdgeShadowView.standardEdgeOutlineColor.cgColor
        )

        // Hidden at rest poses (progress 0 and 1) and during rubber-band bounces.
        overlay.updatePose(progress: 0.0, direction: 1, reading: .ltr, kind: .sameSection)
        XCTAssertTrue(overlay.edgeShadowView.isHidden)
        overlay.updatePose(progress: 1.0, direction: 1, reading: .ltr, kind: .sameSection)
        XCTAssertTrue(overlay.edgeShadowView.isHidden)
        overlay.updatePose(progress: 0.3, direction: -1, reading: .ltr, kind: .rubberBand)
        XCTAssertTrue(overlay.edgeShadowView.isHidden)

        // Near-black OLED paper uses the near-black faint gray outline with drop shadow suppressed.
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: img,
            neighborImage: img,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0),
            paperLiftMax: 0,
            isNearBlackPaper: true
        )
        overlay.updatePose(progress: 0.5, direction: 1, reading: .rtl, kind: .sameSection)
        XCTAssertFalse(overlay.edgeShadowView.isHidden)
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowOpacity, 0)
        XCTAssertEqual(
            overlay.edgeShadowView.hairlineLayer.strokeColor,
            SlideEdgeShadowView.nearBlackEdgeOutlineColor.cgColor
        )

        // Hidden again once the slide ends.
        overlay.hideSlideLayers()
        XCTAssertTrue(overlay.edgeShadowView.isHidden)
    }

#if DEBUG
    @MainActor
    func testEndcapMovesOnlyTheLastPageButtonAndRejectsLateMotion() {
        let host = MockSlideHost()
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host,
            overlayView: SlideTransitionOverlayView(frame: container.bounds), touchTracker: tracker)
        defer { coordinator.teardown() }
        host.slideChromeLabels = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true)
        var motion: [String: Any] = ["action": "endcapSlide", "documentStartedAtMs": 10,
            "seq": 5, "direction": 1, "packageURL": "book", "phase": "moving",
            "chapterOffsetX": -260, "endcapOffsetX": 30]
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.frame.minX, -260)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.showsMarkReadButton, true)
        XCTAssertEqual(coordinator.endcapChrome?.endcap.appliedLabels?.showsMarkReadButton, false)
        XCTAssertEqual(coordinator.endcapChrome?.endcap.bottomPercentLabel.text, "100%")
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNil(coordinator.endcapChrome)
        coordinator.invalidateAndPurge(reason: "pageTurnStyleInstant", rescheduleHarvest: false)
        host.slideChromeLabels = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: false)
        motion["seq"] = 6
        motion["direction"] = -1
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.showsMarkReadButton, true)

        // The user can leave the last real page before WebKit's handoff ends.
        coordinator.handleMessage([
            "action": "begin", "seq": 7, "direction": -1, "reading": "ltr", "kind": "sameSection",
            "sectionIndex": 0, "page": 10, "targetPage": 9, "totalPages": 12, "isTouch": false, "progress": 0.2,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 7)
        XCTAssertNil(coordinator.endcapChrome)
        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true, false, true])
        coordinator.handleMessage(["action": "coverSettled", "seq": 7], webView: host.webView)
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNil(coordinator.endcapChrome)
        XCTAssertEqual(host.slideTransitionActiveEvents, [true, false, true, false])
        coordinator.resetForWebViewChange(reason: "test")
        XCTAssertEqual(host.slideTransitionActiveEvents, [true, false, true, false])
    }
#endif

    @MainActor
    func testEndcapChromeRendersOpaqueSheetCornerRadiiAndEdgeShadowWithSnapshot() {
        let host = MockSlideHost()
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let overlayView = SlideTransitionOverlayView(frame: container.bounds)
        let radii = EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 55, bottomRight: 55)
        overlayView.setExplicitContainerCornerRadii(radii)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        let snapshotImage = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        overlayView.showCurtain(snapshotImage)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true
        )

        var motion: [String: Any] = [
            "action": "endcapSlide",
            "documentStartedAtMs": 20,
            "seq": 1,
            "direction": 1,
            "reading": "rtl",
            "progress": 0.25,
            "packageURL": "book",
            "phase": "moving",
            "chapterOffsetX": 97.5,
            "endcapOffsetX": -102.375,
            "endcapShade": 0.21,
        ]
        coordinator.handleMessage(motion, webView: host.webView)
        guard let chrome = coordinator.endcapChrome else {
            return XCTFail("Expected active EBookEndcapChromeView")
        }
        XCTAssertTrue(chrome.hasOpaqueChapterSheet)
        XCTAssertTrue(chrome.chapter.hasStaticSnapshot)
        XCTAssertEqual(chrome.resolvedSheetCornerRadii, radii)
        XCTAssertFalse(chrome.edgeShadowView.isHidden)
        XCTAssertEqual(chrome.chapter.frame.minX, 97.5, accuracy: 0.5)
        XCTAssertEqual(chrome.edgeShadowView.frame.minX, 97.5, accuracy: 0.5)
        XCTAssertEqual(chrome.subviews.count, 3)
        XCTAssertTrue(chrome.subviews[1] === chrome.edgeShadowView)
        XCTAssertTrue(chrome.subviews[2] === chrome.chapter)

        // Settling onto the endcap preserves the verified last-page snapshot even
        // after ebook-viewer posts stateReady(enabled: false, reason: "book-endcap").
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNil(coordinator.endcapChrome)
        coordinator.handleMessage(
            ["action": "stateReady", "enabled": false, "reason": "book-endcap"],
            webView: host.webView
        )

        motion["seq"] = 2
        motion["direction"] = -1
        motion["progress"] = 0.5
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = 195.0
        motion["endcapOffsetX"] = -68.0
        motion["themeBackground"] = "rgb(49, 50, 52)"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, false)
        XCTAssertGreaterThan(coordinator.endcapChrome?.edgeShadowView.layer.shadowOpacity ?? 0, 0)

        // Reverse move without explicit progress still hides shadow at settled chapterX == 0 (progress == 1).
        coordinator.endcapChrome?.move(
            chapterX: 0,
            endcapX: 0,
            shade: 0,
            progress: nil,
            direction: -1,
            reading: .rtl
        )
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, true)

        // Pure black paper suppresses the drop shadow while keeping the hairline contour.
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        motion["seq"] = 3
        motion["direction"] = -1
        motion["progress"] = 0.5
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = 195.0
        motion["endcapOffsetX"] = -68.0
        motion["themeBackground"] = "rgb(0, 0, 0)"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, false)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.layer.shadowOpacity ?? -1, 0, accuracy: 0.0001)

        // Non-endcap stateReady disable (e.g. progress-applied after Finish Book) clears cached snapshot.
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        coordinator.handleMessage(
            ["action": "stateReady", "enabled": false, "reason": "progress-applied"],
            webView: host.webView
        )
        overlayView.hideCurtain()
        motion["seq"] = 4
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, false)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, true)
    }

    @MainActor
    func testEndcapSlideRejectsStaleRingBufferSnapshotAndFallsBackCleanly() {
        let host = MockSlideHost()
        let window = UIWindow(frame: host.webView.frame)
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }
        let overlayView = SlideTransitionOverlayView(frame: window.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let packageURL = "ebook://endcap-stale-snapshot"
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": packageURL,
            "sectionIndex": 0,
            "pageIndex": 10,
            "totalPages": 12,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-fresh",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": false,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: 0,
            totalPages: 12,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true
        )

        // Seed an exact snapshot first so endcapState caches it, then replace with stale entries.
        let exactImage = makeTestImage(color: .systemGreen)
        coordinator.storeSnapshotForTesting(
            exactImage,
            for: .init(context: ctx, pageIndex: 10, capturedNavHidden: false, trackingSignature: "sig-fresh"),
            anchorPage: 10
        )
        var motion: [String: Any] = [
            "action": "endcapSlide",
            "documentStartedAtMs": 30,
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "progress": 0.3,
            "packageURL": packageURL,
            "phase": "moving",
            "chapterOffsetX": -117.0,
            "endcapOffsetX": 95.0,
            "endcapShade": 0.15,
        ]
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertTrue(coordinator.endcapChrome?.chapter.imageView.image === exactImage)
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)

        // Replace ring-buffer entry with a stale trackingSignature snapshot.
        let staleTrackingImage = makeTestImage(color: .systemRed)
        coordinator.storeSnapshotForTesting(
            staleTrackingImage,
            for: .init(context: ctx, pageIndex: 10, capturedNavHidden: false, trackingSignature: "sig-stale"),
            anchorPage: 10
        )
        motion["seq"] = 2
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = -117.0
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(
            coordinator.endcapChrome?.hasOpaqueChapterSheet,
            false,
            "Moved forward endcap slide (abs(chapterX) > 0.5) must reject stale trackingSignature ring-buffer snapshot"
        )
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, true)

        // Settling onto the endcap after rejecting stale snapshot must NOT resurrect the older cached image on reverse.
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        motion["seq"] = 3
        motion["direction"] = -1
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, false)

        // Replace ring-buffer entry with a mismatched capturedNavHidden snapshot.
        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        let staleNavImage = makeTestImage(color: .systemOrange)
        coordinator.storeSnapshotForTesting(
            staleNavImage,
            for: .init(context: ctx, pageIndex: 10, capturedNavHidden: true, trackingSignature: "sig-fresh"),
            anchorPage: 10
        )
        motion["seq"] = 4
        motion["direction"] = 1
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = -117.0
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(
            coordinator.endcapChrome?.hasOpaqueChapterSheet,
            false,
            "Moved forward endcap slide must reject stale capturedNavHidden ring-buffer snapshot"
        )

        // At rest (abs(chapterX) <= 0.5), stale ring-buffer entry falls back to live WebView snapshotView.
        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        let liveFallback = UIView(frame: host.webView.bounds)
        host.slideWebView.snapshotViewOverride = { _ in liveFallback }
        motion["seq"] = 5
        motion["direction"] = 1
        motion["phase"] = "moving"
        motion["progress"] = 0.0
        motion["chapterOffsetX"] = 0.0
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertTrue(coordinator.endcapChrome?.chapter.attachedFallbackSnapshot === liveFallback)
        XCTAssertNil(coordinator.endcapChrome?.chapter.imageView.image)
    }

    @MainActor
    func testSheetCornerRadiiSyncClearsToZeroAndResyncsAfterReset() {
        let host = MockSlideHost()
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let overlayView = SlideTransitionOverlayView(frame: container.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let rounded = EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 47, bottomRight: 47)
        overlayView.setExplicitContainerCornerRadii(rounded)
        XCTAssertEqual(coordinator.lastSyncedSheetCornerRadiiForTesting, rounded)
        XCTAssertEqual(host.slideWebView.evaluatedJavaScripts.count, 1)
        XCTAssertTrue(host.slideWebView.evaluatedJavaScripts[0].contains("'55.0px'"))
        XCTAssertTrue(host.slideWebView.evaluatedJavaScripts[0].contains("'47.0px'"))

        // Start an active endcap chrome so we also verify live corner-radius updates.
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true
        )
        overlayView.showCurtain(makeTestImage(color: .white))
        coordinator.handleMessage([
            "action": "endcapSlide",
            "documentStartedAtMs": 40,
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "progress": 0.4,
            "packageURL": "book",
            "phase": "moving",
            "chapterOffsetX": -156.0,
            "endcapOffsetX": 82.0,
            "endcapShade": 0.18,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.resolvedSheetCornerRadii, rounded)

        // Transitioning back to .zero (e.g. iPad Split View / Stage Manager) must sync 0px to CSS
        // and update active endcapChrome rather than leaking stale 55px corner radii.
        let countBeforeZero = host.slideWebView.evaluatedJavaScripts.count
        overlayView.setExplicitContainerCornerRadii(.zero)
        XCTAssertEqual(coordinator.lastSyncedSheetCornerRadiiForTesting, .zero)
        XCTAssertEqual(host.slideWebView.evaluatedJavaScripts.count, countBeforeZero + 1)
        let zeroScript = host.slideWebView.evaluatedJavaScripts.last ?? ""
        XCTAssertTrue(zeroScript.contains("'--mnb-sheet-corner-radius-tl', '0.0px'"))
        XCTAssertTrue(zeroScript.contains("'--mnb-sheet-corner-radius-tr', '0.0px'"))
        XCTAssertTrue(zeroScript.contains("'--mnb-sheet-corner-radius-br', '0.0px'"))
        XCTAssertTrue(zeroScript.contains("'--mnb-sheet-corner-radius-bl', '0.0px'"))
        XCTAssertEqual(coordinator.endcapChrome?.resolvedSheetCornerRadii, .zero)

        // Re-syncs cleanly after resetForWebViewChange.
        coordinator.resetForWebViewChange(reason: "test")
        XCTAssertNil(coordinator.lastSyncedSheetCornerRadiiForTesting)
        let countAfterReset = host.slideWebView.evaluatedJavaScripts.count
        overlayView.setExplicitContainerCornerRadii(rounded)
        XCTAssertEqual(host.slideWebView.evaluatedJavaScripts.count, countAfterReset + 1)
        XCTAssertEqual(coordinator.lastSyncedSheetCornerRadiiForTesting, rounded)
        overlayView.setExplicitContainerCornerRadii(.zero)
        XCTAssertEqual(host.slideWebView.evaluatedJavaScripts.count, countAfterReset + 2)
        XCTAssertEqual(coordinator.lastSyncedSheetCornerRadiiForTesting, .zero)
    }

    @MainActor
    func testEndcapChromeLayoutSubviewsPreservesActiveDragAndOpaqueAvoidsVerticalClip() {
        let initialFrame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let labels = EBookSlideSheetLabels(
            topPrimaryText: "Book",
            bottomPercentText: "100%",
            topInset: 59,
            bottomPadding: 24,
            showsMarkReadButton: true
        )
        let radii = EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 55, bottomRight: 55)

        // 1. Opaque chapter sheet: no hard vertical clip on exposed, and layoutSubviews preserves drag offsets.
        let opaqueChrome = EBookEndcapChromeView(
            frame: initialFrame,
            labels: labels,
            chapterImage: makeTestImage(color: .white),
            paperColor: .white,
            isNearBlackPaper: false,
            explicitCornerRadii: radii
        )
        opaqueChrome.move(
            chapterX: -120,
            endcapX: 42,
            shade: 0.2,
            progress: 0.3,
            direction: 1,
            reading: .ltr
        )
        XCTAssertFalse(opaqueChrome.exposed.isHidden)
        XCTAssertEqual(opaqueChrome.exposed.frame, opaqueChrome.bounds)
        XCTAssertEqual(opaqueChrome.endcap.frame.minX, 42, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.chapter.frame.minX, -120, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.edgeShadowView.frame.minX, -120, accuracy: 0.01)

        opaqueChrome.setNeedsLayout()
        opaqueChrome.layoutIfNeeded()
        XCTAssertEqual(opaqueChrome.exposed.frame, opaqueChrome.bounds)
        XCTAssertEqual(opaqueChrome.endcap.frame.minX, 42, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.chapter.frame.minX, -120, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.edgeShadowView.frame.minX, -120, accuracy: 0.01)

        // Resizing bounds recalculates sheet sizes without corrupting drag offsets.
        opaqueChrome.frame = CGRect(x: 0, y: 0, width: 500, height: 900)
        opaqueChrome.layoutIfNeeded()
        XCTAssertEqual(opaqueChrome.exposed.frame, CGRect(x: 0, y: 0, width: 500, height: 900))
        XCTAssertEqual(opaqueChrome.chapter.bounds.size, CGSize(width: 500, height: 900))
        XCTAssertEqual(opaqueChrome.chapter.frame.minX, -120, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.endcap.frame.minX, 42, accuracy: 0.01)
        XCTAssertEqual(opaqueChrome.endcap.frame.width, 500, accuracy: 0.01)

        // At rest (chapterX == 0), exposed and edge shadow both hide.
        opaqueChrome.move(chapterX: 0, endcapX: 136.5, shade: 0.28, progress: 0, direction: 1, reading: .ltr)
        XCTAssertTrue(opaqueChrome.exposed.isHidden)
        XCTAssertTrue(opaqueChrome.edgeShadowView.isHidden)

        // 2. Transparent fallback: clips exposed to uncovered slice and preserves offsets across layoutSubviews & resize.
        let transparentChrome = EBookEndcapChromeView(
            frame: initialFrame,
            labels: labels,
            chapterImage: nil,
            chapterFallbackView: nil,
            paperColor: .white,
            isNearBlackPaper: false,
            explicitCornerRadii: radii
        )
        transparentChrome.move(chapterX: -120, endcapX: 42, shade: 0.2, progress: 0.3, direction: 1, reading: .ltr)
        XCTAssertFalse(transparentChrome.exposed.isHidden)
        XCTAssertEqual(transparentChrome.exposed.frame, CGRect(x: 270, y: 0, width: 120, height: 844))
        XCTAssertEqual(transparentChrome.endcap.frame.minX, 42 - 270, accuracy: 0.01)

        transparentChrome.setNeedsLayout()
        transparentChrome.layoutIfNeeded()
        XCTAssertEqual(transparentChrome.exposed.frame, CGRect(x: 270, y: 0, width: 120, height: 844))
        XCTAssertEqual(transparentChrome.endcap.frame.minX, 42 - 270, accuracy: 0.01)

        transparentChrome.frame = CGRect(x: 0, y: 0, width: 500, height: 900)
        transparentChrome.layoutIfNeeded()
        XCTAssertEqual(transparentChrome.exposed.frame, CGRect(x: 380, y: 0, width: 120, height: 900))
        XCTAssertEqual(transparentChrome.endcap.frame.minX, 42 - 380, accuracy: 0.01)
    }

    @MainActor
    func testEndcapStateLifecycleRefreshesLabelsAndRetiresMarkReadUndo() {
        let host = MockSlideHost()
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let overlayView = SlideTransitionOverlayView(frame: container.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let packageURL = "ebook://endcap-undo-lifecycle"
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": packageURL,
            "sectionIndex": 0,
            "pageIndex": 10,
            "totalPages": 12,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": false,
            "pageIsRead": true,
            "pageCanUnmark": true,
            "pageUndoSequence": 7,
        ], webView: host.webView)
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73,
            showsMarkReadButton: true, currentPageIsRead: true, currentPageCanUnmark: true
        )

        var motion: [String: Any] = [
            "action": "endcapSlide",
            "documentStartedAtMs": 50,
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "progress": 0.4,
            "packageURL": packageURL,
            "phase": "moving",
            "chapterOffsetX": -156.0,
            "endcapOffsetX": 82.0,
            "endcapShade": 0.18,
        ]
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadIsRead, true)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadCanUnmark, true)

        // Undo retiring while endcap slide is live must update both live chrome and cached labels.
        coordinator.handleMessage([
            "action": "pageUndoRetired",
            "packageURL": packageURL,
            "pageUndoSequence": 7,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadIsRead, true)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadCanUnmark, false)

        // Settling onto the endcap and sliding back must carry the retired (non-Undo) state.
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        motion["seq"] = 2
        motion["direction"] = -1
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadIsRead, true)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadCanUnmark, false)

        // Settling back to the last page clears cached labels; next forward slide picks up fresh navHidden/markRead.
        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        coordinator.invalidateAndPurge(reason: "navHiddenChanged", rescheduleHarvest: false, updatedLiveNavHidden: true)
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73,
            showsMarkReadButton: true, currentPageIsRead: false, currentPageCanUnmark: false,
            liveNavigationHidden: true
        )
        coordinator.recordPageReadStateForTesting(
            isRead: false,
            canUnmark: false,
            forPage: 10,
            context: EBookSlideSnapshotContext(
                packageURL: packageURL,
                sectionIndex: 0,
                totalPages: 12,
                presentationSignature: "light",
                viewportSize: host.webView.bounds.size
            ),
            trackingSignature: "sig-1"
        )
        motion["seq"] = 3
        motion["direction"] = 1
        motion["phase"] = "moving"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadNavHidden, true)
        XCTAssertEqual(coordinator.endcapChrome?.chapter.appliedLabels?.markReadIsRead, false)
    }

#if DEBUG
    @MainActor
    func testEndcapPaperColorFallbackNativeSheetSuppressionAndIdleSlideFence() {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let overlayView = SlideTransitionOverlayView(frame: container.bounds)
        let snapshotImage = makeTestImage(color: .white)
        overlayView.showCurtain(snapshotImage)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let packageURL = "ebook://endcap-paper-and-fence"
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": packageURL,
            "sectionIndex": 0,
            "pageIndex": 10,
            "totalPages": 12,
            "liveNavHidden": false,
            "presentationSignature": "dark-gray",
            "trackingSignature": "sig-1",
            "themeBackground": "",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": false,
        ], webView: host.webView)
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true
        )

        // 1. When themeBackground is nil/empty, resolvePaperStyle uses live webView underPageBackgroundColor
        //    (e.g., Dark Gray #313234 keeps drop shadow active instead of falling back to pure-black systemBackground).
        let darkGray = UIColor(red: 49.0 / 255.0, green: 50.0 / 255.0, blue: 52.0 / 255.0, alpha: 1)
        host.webView.underPageBackgroundColor = darkGray
        var motion: [String: Any] = [
            "action": "endcapSlide",
            "documentStartedAtMs": 60,
            "seq": 1,
            "direction": 1,
            "reading": "ltr",
            "progress": 0.4,
            "packageURL": packageURL,
            "phase": "moving",
            "chapterOffsetX": -156.0,
            "endcapOffsetX": 82.0,
            "endcapShade": 0.18,
            "themeBackground": NSNull(),
        ]
        coordinator.handleMessage(motion, webView: host.webView)
        guard let chrome = coordinator.endcapChrome else {
            return XCTFail("Expected active endcap chrome")
        }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(chrome.chapter.paperView.backgroundColor?.getRed(&r, green: &g, blue: &b, alpha: &a) == true)
        XCTAssertEqual(r, 49.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(g, 50.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(b, 52.0 / 255.0, accuracy: 0.01)
        XCTAssertGreaterThan(chrome.edgeShadowView.layer.shadowOpacity, 0)

        // 2. Opaque native endcap sheet suppresses CSS backdrop hairline and fences idle touch slides & taps.
        XCTAssertTrue(host.slideWebView.evaluatedJavaScripts.contains { $0.contains("mnbNativeEndcapSheet = '1'") })
        XCTAssertTrue(coordinator.shouldSuppressUnhandledTap)
        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow())

        // 3. Settling onto endcap clears the CSS suppression flag; reverse slide preserves cached themeBackground
        //    across stateReady(enabled: false, reason: "book-endcap") even when webView color changes.
        let beige = UIColor(red: 247.0 / 255.0, green: 240.0 / 255.0, blue: 216.0 / 255.0, alpha: 1)
        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertTrue(host.slideWebView.evaluatedJavaScripts.last?.contains("delete document.documentElement?.dataset?.mnbNativeEndcapSheet") == true)
        XCTAssertFalse(coordinator.shouldSuppressUnhandledTap)

        // Verify Beige fallback when themeBackground is nil.
        host.webView.underPageBackgroundColor = beige
        coordinator.handleMessage(["action": "stateReady", "enabled": false, "reason": "book-endcap"], webView: host.webView)
        motion["seq"] = 2
        motion["direction"] = -1
        motion["progress"] = 0.5
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = -195.0
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertTrue(coordinator.endcapChrome?.chapter.paperView.backgroundColor?.getRed(&r, green: &g, blue: &b, alpha: &a) == true)
        XCTAssertEqual(r, 247.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(g, 240.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(b, 216.0 / 255.0, accuracy: 0.01)
        XCTAssertTrue(coordinator.shouldSuppressUnhandledTap)

        // Parked reverse handoff at chapterX == 0, progress == 1 releases the active-slide fence so
        // the user can immediately swipe backward off the last real page.
        motion["progress"] = 1.0
        motion["chapterOffsetX"] = 0.0
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertFalse(coordinator.shouldSuppressUnhandledTap)

        // Re-enter active forward motion and verify didEnterBackground clears stale chrome and publishes false.
        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        motion["seq"] = 3
        motion["direction"] = 1
        motion["progress"] = 0.35
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = -136.5
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNotNil(coordinator.endcapChrome)
        XCTAssertEqual(host.slideTransitionActiveEvents.last, true)
        coordinator.invalidateAndPurge(reason: "didEnterBackground", rescheduleHarvest: false)
        XCTAssertNil(coordinator.endcapChrome)
        XCTAssertEqual(host.slideTransitionActiveEvents.last, false)
        XCTAssertFalse(coordinator.shouldSuppressUnhandledTap)
    }
#endif

    @MainActor
    func testEndcapChromeFallbackSnapshotResizeAndLTRRTLMovePoses() {
        let initialFrame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let labels = EBookSlideSheetLabels(
            topPrimaryText: "Book",
            bottomPercentText: "100%",
            topInset: 59,
            bottomPadding: 24,
            showsMarkReadButton: true
        )
        let fallbackSnapshot = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let chrome = EBookEndcapChromeView(
            frame: initialFrame,
            labels: labels,
            chapterImage: nil,
            chapterFallbackView: fallbackSnapshot,
            paperColor: .white,
            isNearBlackPaper: false,
            explicitCornerRadii: EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 55, bottomRight: 55)
        )
        XCTAssertTrue(chrome.hasOpaqueChapterSheet)
        XCTAssertEqual(chrome.chapter.attachedFallbackSnapshot?.frame, initialFrame)

        // Resizing EBookEndcapChromeView updates attachedFallbackSnapshot frame via layoutSubviews.
        let resizedFrame = CGRect(x: 0, y: 0, width: 500, height: 900)
        chrome.frame = resizedFrame
        chrome.layoutIfNeeded()
        chrome.chapter.layoutIfNeeded()
        XCTAssertEqual(chrome.chapter.attachedFallbackSnapshot?.frame, resizedFrame)

        // Verify LTR and RTL forward/reverse move poses at progress 0, 0.5, and 1.
        for reading in [EBookSlideReadingDirection.ltr, .rtl] {
            let sign: CGFloat = reading == .rtl ? 1 : -1
            // Forward progress 0 -> rest (hidden shadow, hidden exposed)
            chrome.move(chapterX: 0, endcapX: -sign * 175, shade: 0.35, progress: 0, direction: 1, reading: reading)
            XCTAssertTrue(chrome.exposed.isHidden)
            XCTAssertTrue(chrome.edgeShadowView.isHidden)
            // Forward progress 0.5 -> moving (visible shadow on leading/trailing edge)
            chrome.move(chapterX: sign * 250, endcapX: -sign * 87.5, shade: 0.175, progress: 0.5, direction: 1, reading: reading)
            XCTAssertFalse(chrome.exposed.isHidden)
            XCTAssertFalse(chrome.edgeShadowView.isHidden)
            XCTAssertEqual(chrome.chapter.frame.minX, sign * 250, accuracy: 0.5)
            XCTAssertEqual(chrome.edgeShadowView.frame.minX, sign * 250, accuracy: 0.5)
            // Forward progress 1 -> settled on endcap (hidden shadow, visible exposed)
            chrome.move(chapterX: sign * 500, endcapX: 0, shade: 0, progress: 1, direction: 1, reading: reading)
            XCTAssertFalse(chrome.exposed.isHidden)
            XCTAssertTrue(chrome.edgeShadowView.isHidden)
            // Reverse progress 0 -> starting off-screen (hidden shadow, visible exposed)
            chrome.move(chapterX: sign * 500, endcapX: 0, shade: 0, progress: 0, direction: -1, reading: reading)
            XCTAssertFalse(chrome.exposed.isHidden)
            XCTAssertTrue(chrome.edgeShadowView.isHidden)
            // Reverse progress 0.5 -> sliding back in (visible shadow)
            chrome.move(chapterX: sign * 250, endcapX: -sign * 87.5, shade: 0.175, progress: 0.5, direction: -1, reading: reading)
            XCTAssertFalse(chrome.exposed.isHidden)
            XCTAssertFalse(chrome.edgeShadowView.isHidden)
            // Reverse progress 1 -> settled back on chapter (hidden shadow, hidden exposed)
            chrome.move(chapterX: 0, endcapX: -sign * 175, shade: 0.35, progress: 1, direction: -1, reading: reading)
            XCTAssertTrue(chrome.exposed.isHidden)
            XCTAssertTrue(chrome.edgeShadowView.isHidden)
        }
    }

    @MainActor
    func testEndcapChromeWorksCleanlyWhenPageCurlIsEnabled() {
        let host = MockSlideHost()
        let container = UIView(frame: host.webView.frame)
        container.addSubview(host.webView)
        let overlayView = SlideTransitionOverlayView(frame: container.bounds)
        overlayView.curlEnabled = true
        let radii = EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 55, bottomRight: 55)
        overlayView.setExplicitContainerCornerRadii(radii)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        let snapshotImage = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        overlayView.showCurtain(snapshotImage)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlayView,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }
        host.slideChromeLabels = EBookSlideChromeLabels(
            bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: true, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "100%", currentPageNumber: 10,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true
        )

        var motion: [String: Any] = [
            "action": "endcapSlide",
            "documentStartedAtMs": 20,
            "seq": 1,
            "direction": 1,
            "reading": "rtl",
            "progress": 0.25,
            "packageURL": "book",
            "phase": "moving",
            "chapterOffsetX": 97.5,
            "endcapOffsetX": -102.375,
            "endcapShade": 0.21,
        ]
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, false)
        XCTAssertNil(overlayView.curlSurface)

        motion["phase"] = "settled"
        motion["endcapVisible"] = true
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNil(coordinator.endcapChrome)
        XCTAssertTrue(overlayView.curlEnabled)

        coordinator.handleMessage(
            ["action": "stateReady", "enabled": false, "reason": "book-endcap"],
            webView: host.webView
        )
        motion["seq"] = 2
        motion["direction"] = -1
        motion["progress"] = 0.5
        motion["phase"] = "moving"
        motion["chapterOffsetX"] = 195.0
        motion["endcapOffsetX"] = -68.0
        motion["themeBackground"] = "rgb(49, 50, 52)"
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertEqual(coordinator.endcapChrome?.hasOpaqueChapterSheet, true)
        XCTAssertEqual(coordinator.endcapChrome?.edgeShadowView.isHidden, false)
        XCTAssertNil(overlayView.curlSurface)

        motion["phase"] = "settled"
        motion["endcapVisible"] = false
        coordinator.handleMessage(motion, webView: host.webView)
        XCTAssertNil(coordinator.endcapChrome)
        XCTAssertTrue(overlayView.curlEnabled)
    }

    @MainActor
    func testMarkReadFeedbackStaysFullSizeUntilUndoExpires() {
        for hidden in [false, true] {
            let unread = EBookMarkReadFace(isRead: false, navigationHidden: hidden)
            let pending = EBookMarkReadFace(isRead: false, navigationHidden: hidden, isCommandPending: true)
            let earlyRead = EBookMarkReadFace(isRead: true, navigationHidden: hidden, isCommandPending: true)
            let undo = EBookMarkReadFace(isRead: true, canUnmark: true, navigationHidden: hidden)
            let expired = EBookMarkReadFace(isRead: true, navigationHidden: hidden)

            XCTAssertEqual(unread.diameter, hidden ? 37 : 43)
            XCTAssertEqual(unread.renderedNavigationHidden, hidden)
            for face in [pending, earlyRead, undo] {
                XCTAssertEqual(face.diameter, 43)
                XCTAssertFalse(face.renderedNavigationHidden)
            }
            XCTAssertFalse(pending.isRead)
            XCTAssertFalse(earlyRead.canUnmark)
            XCTAssertEqual(earlyRead.state, .marking)
            XCTAssertTrue(unread.state.acceptsTap)
            XCTAssertFalse(pending.state.acceptsTap)
            XCTAssertTrue(undo.state.acceptsTap)
            XCTAssertFalse(expired.state.acceptsTap)
            XCTAssertEqual(EBookMarkReadState(isRead: true, canUnmark: true, commandPending: true), .undoing)
            XCTAssertFalse(EBookMarkReadState.undoing.acceptsTap)
            let undoing = EBookMarkReadFace(isRead: true, canUnmark: true, navigationHidden: hidden, isCommandPending: true)
            XCTAssertTrue(pending.showsGreenCheck)
            XCTAssertGreaterThanOrEqual(pending.readFillOpacity, 0.85)
            XCTAssertFalse(undoing.showsGreenCheck)
            XCTAssertLessThan(undoing.readFillOpacity, pending.readFillOpacity)
            XCTAssertEqual(undoing.diameter, 43)
            XCTAssertLessThan(pending.readFillOpacity, undo.readFillOpacity)
            XCTAssertEqual(earlyRead.readFillOpacity, pending.readFillOpacity)
            XCTAssertEqual(expired.readFillOpacity, undo.readFillOpacity)
            XCTAssertEqual(expired.diameter, 23)
            XCTAssertFalse(expired.renderedNavigationHidden)
        }
    }

    @MainActor
    func testPendingMarkTintBelongsOnlyToTheFirstOutgoingCard() {
        let sheet = SlideSheetLayerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        for hidden in [true, false] {
            let chrome = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
                showsTopLabels: !hidden, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
                usesPhoneTopLayout: true, bottomPercentText: "30%", currentPageNumber: 4,
                totalBookPages: 11, topInset: 20, bottomPadding: 73, showsMarkReadButton: true,
                currentPageMarkReadCommandPending: true)
            for (page, current, chained, pending) in [(3, true, false, true), (3, true, true, false),
                                                       (3, true, false, true), (4, false, false, false)] {
                let labels = chrome.resolvedLabels(forPage: page, sourcePage: 3, sectionIndex: 0,
                    totalSectionPages: 10, hasNextSection: true, navHidden: hidden,
                    kind: .sameSection, isCurrentSheet: current, pageIsReadOverride: false,
                    isChainedContinuation: chained)
                sheet.applyLabels(labels)
                XCTAssertFalse(labels.markReadIsRead)
                XCTAssertFalse(labels.markReadCanUnmark)
                XCTAssertEqual(labels.markReadCommandPending, pending)
                XCTAssertEqual(sheet.markReadFace?.diameter, hidden && !pending ? 37 : 43)
                XCTAssertEqual((sheet.markReadFace?.readFillOpacity ?? 0) > 0, pending)
            }
        }
    }

    @MainActor
    func testOutgoingCardKeepsThePressedCommandAcrossPublicationAndUndoRetirement() {
        let sheet = SlideSheetLayerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        for undo in [false, true] {
            let expected: EBookMarkReadState = undo ? .undoing : .marking
            for hidden in [false, true] {
                var chrome = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
                    showsTopLabels: !hidden, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
                    usesPhoneTopLayout: true, bottomPercentText: "30%", currentPageNumber: 4,
                    totalBookPages: 11, topInset: 20, bottomPadding: 73, showsMarkReadButton: true,
                    currentPageIsRead: undo, currentPageCanUnmark: undo,
                    currentPageMarkReadCommandPending: true, liveNavigationHidden: hidden)

                // The page sample can report the new read bit before the command
                // finishes. A reverse turn can also reuse that exact same page.
                func resolve(chained: Bool = false) -> EBookSlideSheetLabels {
                    chrome.resolvedLabels(forPage: 3, sourcePage: 3, sectionIndex: 0,
                        totalSectionPages: 10, hasNextSection: true, navHidden: hidden,
                        kind: .sameSection, isCurrentSheet: true,
                        pageIsReadOverride: !undo, pageCanUnmarkOverride: !undo,
                        isChainedContinuation: chained)
                }
                sheet.applyLabels(resolve())
                XCTAssertEqual(sheet.markReadFace?.state, expected)
                XCTAssertEqual(sheet.markReadFace?.diameter, 43)
                sheet.applyLabels(resolve(chained: true))
                XCTAssertEqual(sheet.markReadFace?.state, undo ? .unread : .undoable)

                // A capability retiring during a drag changes admission, never
                // the intent of the command already animating on the sheet.
                var active = chrome.resolvedLabels(forPage: 3, sourcePage: 3, sectionIndex: 0,
                    totalSectionPages: 10, hasNextSection: true, navHidden: hidden,
                    kind: .sameSection, isCurrentSheet: true)
                active.retireMarkReadUndo()
                chrome.retireMarkReadUndo()
                XCTAssertFalse(active.markReadCanUnmark)
                sheet.applyLabels(active)
                XCTAssertEqual(sheet.markReadFace?.state, expected)
                sheet.applyLabels(resolve())
                XCTAssertEqual(sheet.markReadFace?.state, expected)
            }
        }
    }

    @MainActor
    func testRenderedReadCircleStaysCenteredOverHomeIndicator() throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window")
        }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        let sheet = SlideSheetLayerView(frame: window.bounds)
        controller.view.addSubview(sheet)
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        // Put the bottom of the host inside the home-indicator inset. The
        // frame alone won't detect SwiftUI moving its contents up to avoid it.
        for canUndo in [true, false] {
            sheet.applyLabels(.init(showsMarkReadButton: true, markReadIsRead: true,
                                    markReadCanUnmark: canUndo, markReadBottomPadding: 14))
            let control = sheet.markReadContainerView
            sheet.layoutIfNeeded()
            control.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: control.bounds, format: format).image { _ in
                control.drawHierarchy(in: control.bounds, afterScreenUpdates: true)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let width = cgImage.width, height = cgImage.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: control.bounds)
            }
            let greenRows = (0..<height).filter { y in
                (0..<width).contains { x in
                    let index = 4 * (y * width + x)
                    return Int(pixels[index + 1]) - Int(pixels[index]) > 40
                }
            }
            let first = try XCTUnwrap(greenRows.first)
            let last = try XCTUnwrap(greenRows.last)
            XCTAssertEqual(CGFloat(first + last + 1) / 2, control.bounds.midY, accuracy: 0.5)
            XCTAssertEqual(last - first + 1, canUndo ? 43 : 23, accuracy: 1)
        }
    }

#if DEBUG
    @MainActor
    func testUndoExpiresOnDisplayedCardWhileDragging() {
        let host = MockSlideHost()
        host.slideChromeLabels = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "20%", currentPageNumber: 3,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true,
            currentPageIsRead: true, currentPageCanUnmark: true)
        let overlay = SlideTransitionOverlayView(frame: host.webView.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }
        let state: [String: Any] = [
            "action": "stateReady", "enabled": true, "packageURL": "ebook://undo-slide",
            "sectionIndex": 1, "pageIndex": 3, "totalPages": 10, "presentationSignature": "light",
            "trackingSignature": "sig-1", "currentPageIsRead": true, "currentPageCanUnmark": true,
            "pageUndoSequence": 9,
        ]
        coordinator.handleMessage(state, webView: host.webView)
        let context = EBookSlideSnapshotContext(packageURL: "ebook://undo-slide", sectionIndex: 1,
            totalPages: 10, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        for page in [3, 4] {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(context: context,
                pageIndex: page, capturedNavHidden: page > 3, trackingSignature: "sig-1"), anchorPage: 3)
        }
        tracker.beginSyntheticTouchForTesting(x: 250, y: 300, timeMs: 0, startUptime: 8, startEpochMs: 1_000)
        tracker.moveSyntheticTouchForTesting(x: 175, y: 300, timeMs: 16, nowUptime: 8.016)
        coordinator.handleMessage([
            "action": "begin", "seq": 77, "direction": 1, "reading": "ltr", "kind": "sameSection",
            "sectionIndex": 1, "page": 3, "targetPage": 4, "totalPages": 10, "isTouch": true, "progress": 0.2,
        ], webView: host.webView)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 43)
        func retire(_ sequence: Int) {
            coordinator.handleMessage(["action": "pageUndoRetired", "packageURL": "ebook://undo-slide",
                                       "pageUndoSequence": sequence], webView: host.webView)
        }
        retire(8)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 43)
        retire(9)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 23)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 77)
    }

    @MainActor
    func testImmediateReverseUsesUndoOfferedDuringForwardSlide() {
        checkReverseUndo(changedTracking: false)
    }

    @MainActor
    func testReverseRetainsUndoAcrossTrackingChange() {
        checkReverseUndo(changedTracking: true)
    }

    @MainActor
    func testReverseCannotRestoreRetiredUndoAtCommit() {
        checkReverseUndo(changedTracking: true, retirement: .beforeCommit)
    }

    @MainActor
    func testRetiredUndoStillRecordsReadAndEvictsTheUnreadCard() {
        checkReverseUndo(changedTracking: true, retirement: .beforeCommit, wasUnread: true)
    }

    @MainActor
    func testUndoWhileHydratingReachesFirstAndReverseCardsWithoutPromotingStalePixels() {
        checkReverseUndo(changedTracking: true, hydrationBlocked: true)
    }

    @MainActor
    func testUndoRetiredAfterHydratingTurnKeepsCompactReadOnReverse() {
        checkReverseUndo(changedTracking: true, retirement: .beforeReverse, hydrationBlocked: true)
    }

    @MainActor
    func testUndoRetiredBeforeHydratingTurnCommitsKeepsCompactReadOnReverse() {
        checkReverseUndo(changedTracking: true, retirement: .beforeCommit, hydrationBlocked: true)
    }

    @MainActor
    func testHydratingOfferDropsTheUnreadImageBeforeAdvance() {
        checkReverseUndo(changedTracking: true, wasUnread: true, hydrationBlocked: true)
    }
#endif

    func testHydrationOfferCannotOutliveItsReceiptOrMoveToAnotherLayout() throws {
        var cache = EBookSlideReadCache()
        let context = EBookSlideSnapshotContext(packageURL: "ebook://cache", sectionIndex: 1,
            totalPages: 8, presentationSignature: "light", viewportSize: CGSize(width: 390, height: 844))
        let sample = try XCTUnwrap(EBookSlideReadCache.PageReadSample([
            "currentPageIsRead": true, "currentPageCanUnmark": true, "pageUndoSequence": 8
        ]))
        XCTAssertTrue(cache.acceptsOffer(sample))
        cache.setUndoSequence(8)
        cache.record(sample.state, page: 3, context: context, signature: "before", source: .offerBeforePaint)
        cache.record(.init(isRead: false, canUnmark: false), page: 4, context: context, signature: "before")
        cache.commitTrackingSignature("after", context: context)
        XCTAssertNil(cache.state(for: 4, context: context, signature: "after"))
        cache.retain([4], context: context, from: "before", to: "after")
        XCTAssertEqual(cache.state(for: 4, context: context, signature: "after")?.isRead, false)
        XCTAssertEqual(cache.state(for: 3, context: context, signature: "after")?.canUnmark, true)
        XCTAssertNil(cache.state(for: 3, context: context.withSection(sectionIndex: 2, totalPages: 8), signature: "after"))
        cache.setUndoSequence(0)
        XCTAssertFalse(cache.acceptsOffer(sample))
        XCTAssertEqual(cache.state(for: 3, context: context, signature: "after")?.canUnmark, false)
        cache.setUndoSequence(9)
        XCTAssertFalse(cache.acceptsOffer(sample))
        XCTAssertNil(cache.state(for: 3, context: context, signature: "newer"))
    }

#if DEBUG
    enum UndoRetirement { case beforeCommit, beforeReverse, duringReverse }

    @MainActor
    func checkReverseUndo(changedTracking: Bool, retirement: UndoRetirement = .duringReverse,
                                  wasUnread: Bool = false, hydrationBlocked: Bool = false) {
        let host = MockSlideHost()
        host.slideChromeLabels = EBookSlideChromeLabels(bookTitleLabel: "Book", pagesLeftLabel: "",
            showsTopLabels: false, showsPagesLeft: false, allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true, bottomPercentText: "20%", currentPageNumber: 3,
            totalBookPages: 10, topInset: 59, bottomPadding: 73, showsMarkReadButton: true,
            currentPageIsRead: !wasUnread)
        let overlay = SlideTransitionOverlayView(frame: host.webView.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer { coordinator.teardown() }

        let context = EBookSlideSnapshotContext(packageURL: "ebook://undo-reverse", sectionIndex: 1,
            totalPages: 10, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        var state: [String: Any] = [
            "action": "stateReady", "packageURL": context.packageURL, "sectionIndex": 1, "pageIndex": 3,
            "totalPages": 10, "presentationSignature": "light", "trackingSignature": "sig-1",
            "currentPageIsRead": !wasUnread, "currentPageCanUnmark": false, "pageUndoSequence": 0,
        ]
        coordinator.handleMessage(state, webView: host.webView)
        for page in [3, 4] {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(context: context,
                pageIndex: page, capturedNavHidden: page == 4, trackingSignature: "sig-1",
                readProofToken: page), anchorPage: 3)
        }

        func begin(_ sequence: Int, from source: Int, to target: Int) {
            coordinator.handleMessage([
                "action": "begin", "seq": sequence, "direction": target - source, "reading": "ltr",
                "kind": "sameSection", "sectionIndex": 1, "page": source, "targetPage": target,
                "totalPages": 10, "isTouch": false, "progress": 0.2,
            ], webView: host.webView)
        }
        if hydrationBlocked {
            var offer = state
            offer["action"] = "pageUndoOffered"
            offer["pageUndoSequence"] = 10
            offer["currentPageIsRead"] = true
            offer["currentPageCanUnmark"] = true
            // A stale context must not even advance the accepted receipt.
            for (key, value) in [("sectionIndex", 2 as Any), ("pageIndex", 4), ("totalPages", 11),
                                 ("packageURL", "ebook://other"), ("presentationSignature", "dark")] {
                var stale = offer
                stale[key] = value
                stale["pageUndoSequence"] = 11
                coordinator.handleMessage(stale, webView: host.webView)
            }
            XCTAssertTrue(coordinator.ringBufferHasPageForTesting(3))
            coordinator.handleMessage(offer, webView: host.webView)
            XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "sig-1")
            XCTAssertEqual(coordinator.ringBufferHasPageForTesting(3), !wasUnread)
            XCTAssertTrue(coordinator.ringBufferHasPageForTesting(4))
            if wasUnread { return }
        }
        begin(77, from: 3, to: 4)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.isRead, !wasUnread)
        if !wasUnread { XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, hydrationBlocked ? 43 : 23) }
        state["currentPageIsRead"] = true
        state["currentPageCanUnmark"] = true
        state["pageUndoSequence"] = 10
        let signature = changedTracking ? "sig-2" : "sig-1"
        if changedTracking {
            state["trackingSignature"] = signature
            state["trackingReuse"] = ["from": "sig-1", "tokens": wasUnread ? [4] : [3, 4]]
        }
        if !hydrationBlocked {
            coordinator.handleMessage(state, webView: host.webView)
        }
        func retire() {
            coordinator.handleMessage(["action": "pageUndoRetired", "packageURL": context.packageURL,
                                       "pageUndoSequence": 10], webView: host.webView)
        }
        if retirement == .beforeCommit { retire() }
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(3))

        coordinator.applyJSCommitResultForTesting(
            ["ok": true, "moved": true, "sectionIndex": 1, "pageIndex": 4, "totalPages": 10,
             "liveNavHidden": true, "trackingSignature": signature],
            committed: true, kind: .sameSection, direction: 1, expectedTargetPage: 4,
            commitContext: context, shouldUpdateRingBuffer: true
        )
        coordinator.handleMessage(["action": "coverSettled", "seq": 77], webView: host.webView)
        XCTAssertEqual(coordinator.ringBufferHasPageForTesting(3), !wasUnread)
        if retirement == .beforeReverse { retire() }
        begin(78, from: 4, to: 3)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 78)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.isRead, true)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, retirement == .duringReverse ? 43 : 23)
        guard retirement == .duringReverse else { return }

        coordinator.handleMessage(["action": "pageUndoRetired", "packageURL": context.packageURL,
                                   "pageUndoSequence": 9], webView: host.webView)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 43)
        retire()
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 23)
    }
#endif

    @MainActor
    func testSlideChromeLabelsResolvePerSheetMarkReadButtonIndependently() {
        let chrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: false,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73,
            showsMarkReadButton: true,
            hidesMarkReadWhenNavHidden: false,
            currentPageIsRead: true,
            currentPageCanUnmark: true,
            markReadBottomPadding: 27,
            isDarkMode: false
        )

        let outgoing = chrome.resolvedLabels(
            forPage: 3,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: true,
            direction: 1
        )
        let incomingUnread = chrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: false,
            pageCanUnmarkOverride: true
        )
        let incomingUnknown = chrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: nil
        )
        let incomingCrossChapter = chrome.resolvedLabels(
            forPage: 1,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .crossChapter,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: true
        )

        XCTAssertTrue(outgoing.showsMarkReadButton)
        XCTAssertTrue(outgoing.markReadIsRead)
        XCTAssertTrue(outgoing.markReadCanUnmark)
        XCTAssertFalse(outgoing.markReadNavHidden)

        XCTAssertTrue(incomingUnread.showsMarkReadButton)
        XCTAssertFalse(incomingUnread.markReadIsRead)
        XCTAssertFalse(incomingUnread.markReadCanUnmark)
        XCTAssertTrue(incomingUnread.markReadNavHidden)

        XCTAssertFalse(incomingUnknown.showsMarkReadButton)
        XCTAssertFalse(incomingCrossChapter.showsMarkReadButton)

        // Two buttons can render simultaneously on overSheetView and underSheetView during slide.
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: makeTestImage(),
            neighborImage: makeTestImage(),
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.setChromeLabels(current: outgoing, neighbor: incomingUnread, direction: 1, kind: .sameSection)
        overlay.layoutIfNeeded()
        XCTAssertFalse(overlay.overSheetView.markReadContainerView.isHidden)
        XCTAssertFalse(overlay.underSheetView.markReadContainerView.isHidden)
        XCTAssertEqual(overlay.overSheetView.markReadFace?.diameter, 43)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.diameter, 37)

        let sheet = overlay.underSheetView
        XCTAssertEqual(sheet.markReadFace?.navigationHidden, true)
        XCTAssertEqual(EBookMarkReadFace(isRead: false, navigationHidden: false).diameter, 43)
        XCTAssertEqual(sheet.markReadContainerView.frame.width, 43)
        XCTAssertEqual(sheet.markReadContainerView.alpha, 1)

        // Updating neighbor labels dynamically reflects newly-discovered read state.
        let incomingRead = chrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: true
        )
        overlay.updateNeighborChromeLabels(incomingRead, direction: 1)
        overlay.layoutIfNeeded()
        XCTAssertFalse(incomingRead.markReadCanUnmark, "Undo eligibility must not transfer between read pages")
        XCTAssertEqual(overlay.underSheetView.markReadFace?.diameter, 23)
        XCTAssertEqual(EBookMarkReadFace(isRead: true, navigationHidden: false).diameter, 23)

        let incomingUndo = chrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: true,
            pageCanUnmarkOverride: true
        )
        overlay.updateNeighborChromeLabels(incomingUndo, direction: 1)
        overlay.layoutIfNeeded()
        XCTAssertTrue(incomingUndo.markReadCanUnmark)
        XCTAssertEqual(overlay.underSheetView.markReadFace?.diameter, 43)

        // Both the original read face and the newly marked neighbor stay
        // centered in the same 43pt control as the live SwiftUI overlay.
        for card in [overlay.overSheetView, overlay.underSheetView] {
            guard let host = card.markReadHost else { return XCTFail("Missing card button") }
            XCTAssertEqual(host.view.frame, card.markReadContainerView.bounds)
            XCTAssertEqual(card.bounds.maxY - card.markReadContainerView.frame.midY, 27 + 43.0 / 2)
            if #available(iOS 16.4, *) {
                XCTAssertTrue(host.safeAreaRegions.isEmpty)
            }
        }
        overlay.hideSlideLayers()
    }

    func testSlideChromeLabelsHandleChainedUnknownReadStateAndPerSheetPagesLeft() {
        // Starting on a read page (showsPagesLeft == false):
        let readChrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "5 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: false,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "20%",
            currentPageNumber: 21,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73,
            showsMarkReadButton: true,
            hidesMarkReadWhenNavHidden: false,
            currentPageIsRead: true,
            markReadBottomPadding: 27,
            isDarkMode: false
        )
        // Chained outgoing sheet for page 4 (anchor was page 3) with unknown read state must NOT inherit page 3's isRead.
        let chainedOutgoingUnknown = readChrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: true,
            kind: .sameSection,
            isCurrentSheet: true,
            direction: 1,
            pageIsReadOverride: nil
        )
        XCTAssertFalse(chainedOutgoingUnknown.showsMarkReadButton)

        // Incoming unread sheet from a read page restores "pages left" on iPhone.
        let incomingUnreadFromRead = readChrome.resolvedLabels(
            forPage: 4,
            sourcePage: 3,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: 1,
            pageIsReadOverride: false
        )
        XCTAssertEqual(incomingUnreadFromRead.topSecondaryText, "4 pages left in chapter")

        // Starting on an unread page (showsPagesLeft == true), sliding backward to a read page hides "pages left".
        let unreadChrome = EBookSlideChromeLabels(
            bookTitleLabel: "Test Book",
            pagesLeftLabel: "4 pages left in chapter",
            showsTopLabels: true,
            showsPagesLeft: true,
            allowsTopLabelsWhenNavVisible: true,
            usesPhoneTopLayout: true,
            bottomPercentText: "21%",
            currentPageNumber: 22,
            totalBookPages: 101,
            topInset: 59,
            bottomPadding: 73,
            showsMarkReadButton: true,
            hidesMarkReadWhenNavHidden: false,
            currentPageIsRead: false,
            markReadBottomPadding: 27,
            isDarkMode: false
        )
        let incomingReadFromUnread = unreadChrome.resolvedLabels(
            forPage: 3,
            sourcePage: 4,
            sectionIndex: 0,
            totalSectionPages: 10,
            hasNextSection: true,
            navHidden: false,
            kind: .sameSection,
            isCurrentSheet: false,
            direction: -1,
            pageIsReadOverride: true
        )
        XCTAssertTrue(incomingReadFromUnread.showsMarkReadButton)
        XCTAssertTrue(incomingReadFromUnread.markReadIsRead)
        XCTAssertEqual(incomingReadFromUnread.topSecondaryText, "")
    }

#if DEBUG
    @MainActor
    func testTouchStartedWhileSlideDisabledDoesNotTriggerExtraPageTurnWhenReenabledMidSwipe() {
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

        // End of Book active -> native slide disabled.
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": false,
            "reason": "book-endcap",
        ], webView: host.webView)

        // User begins swiping backward on End of Book.
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 200, y: 300, timeMs: 0, startUptime: 20.0)

        // Mid-swipe, End of Book leaves and re-enables native slide on the last page (page 8 of 10).
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "reason": "book-endcap",
            "packageURL": "ebook://endcap-swipe",
            "sectionIndex": 0,
            "pageIndex": 8,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "dark",
            "trackingSignature": "sig-1",
            "themeBackground": "#000000",
            "reading": "rtl",
            "hasPrevSection": false,
            "hasNextSection": false,
        ], webView: host.webView)
        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://endcap-swipe",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "dark",
            viewportSize: host.webView.bounds.size
        )
        let img = makeTestImage()
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 8, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 8)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 7, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 8)

        // Continuing and releasing that SAME swipe must NOT start a second backward slide to page 7.
        tracker.moveSyntheticTouchForTesting(x: 120, y: 300, timeMs: 24, nowUptime: 20.024)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        tracker.endSyntheticTouchForTesting(x: 80, y: 300, timeMs: 40, cancelled: false)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)

        // A subsequent fresh touch on the last page MUST slide backward normally.
        XCTAssertTrue(coordinator.canStartNativeIdleSlideNow())
        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow(isReplayingEndedTouch: true))
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 200, y: 300, timeMs: 200, startUptime: 20.2)
        tracker.moveSyntheticTouchForTesting(x: 185, y: 300, timeMs: 216, nowUptime: 20.216)
        XCTAssertNotNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(coordinator.activeSessionDirectionForTesting, -1)
    }

    @MainActor
    func testMultiTouchCancelClearsDisabledTouchGuardAfterEndcapReenable() {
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
            "enabled": false,
            "reason": "book-endcap",
        ], webView: host.webView)

        tracker.beginSyntheticTouchForTesting(x: 200, y: 300, timeMs: 0, startUptime: 30.0)
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "reason": "book-endcap",
            "packageURL": "ebook://endcap-multitouch",
            "sectionIndex": 0,
            "pageIndex": 8,
            "totalPages": 10,
            "liveNavHidden": false,
            "presentationSignature": "dark",
            "trackingSignature": "sig-1",
            "themeBackground": "#000000",
            "reading": "rtl",
            "hasPrevSection": false,
            "hasNextSection": false,
        ], webView: host.webView)

        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow())
        // Multi-touch cancels the tracked touch without firing onTouchEnded.
        tracker.onMultiTouch?()
        XCTAssertTrue(coordinator.canStartNativeIdleSlideNow())
    }
#endif

}
#endif
