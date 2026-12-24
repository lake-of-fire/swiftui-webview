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
    func testBothSheetsTrackDragReversalCacheArrivalAndCoverInEachReadingDirection() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let web = MockSlideHost().webView
        let initial = CATransform3DMakeTranslation(9, 4, 0)
        web.layer.sublayerTransform = initial
        let source = makeTestImage(color: .systemRed)
        let destination = makeTestImage(color: .systemBlue)
        overlay.layoutIfNeeded()
        // These distances are independent of the geometry helper. The top
        // card moves a full width and the bottom card moves 35% of a width.
        for reading in [EBookSlideReadingDirection.ltr, .rtl] {
            let sign: CGFloat = reading == .ltr ? -1 : 1
            for turn in [1, -1] {
                for cached in [false, true] {
                    let forward = turn > 0
                    let from = forward ? overlay.overSheetView : overlay.underSheetView
                    let to = forward ? overlay.underSheetView : overlay.overSheetView
                    overlay.beginSlide(direction: turn, reading: reading, kind: .sameSection,
                        currentImage: source, neighborImage: cached ? destination : nil,
                        paperColor: .init(r: 1, g: 1, b: 1), paperLiftMax: 0.125, isNearBlackPaper: false)
                    XCTAssertTrue(from.imageView.image === source)
                    var live = false
                    for progress in [0.1, 0.6, 0.35, 0.8, 1.0] {
                        overlay.updatePose(progress: progress, direction: turn, reading: reading, kind: .sameSection)
                        let context = "\(reading) turn=\(turn) cached=\(cached) at \(progress)"
                        let outgoing = sign * (forward ? 400 : -140) * CGFloat(progress)
                        let incoming = sign * (forward ? -140 : 400) * CGFloat(1 - progress)
                        XCTAssertFalse(from.isHidden, context)
                        XCTAssertFalse(to.isHidden, context)
                        XCTAssertEqual(from.transform.tx, outgoing, accuracy: 0.01, context)
                        XCTAssertEqual(to.transform.tx, incoming, accuracy: 0.01, context)
                        if !cached && forward && progress == 0.1 {
                            overlay.revealLiveWebViewUnderneath(web, direction: turn)
                            live = true
                        }
                        XCTAssertEqual(web.layer.sublayerTransform.m41, initial.m41 + (live ? incoming : 0),
                                       accuracy: 0.01, context)
                        if !cached && progress == 0.35 {
                            overlay.updateNeighborImage(destination, direction: turn)
                            live = false
                            XCTAssertEqual(to.transform.tx, incoming, accuracy: 0.01, context)
                            XCTAssertTrue(CATransform3DEqualToTransform(web.layer.sublayerTransform, initial), context)
                        }
                        if cached || progress == 0.35 || progress >= 0.8 {
                            XCTAssertTrue(to.imageView.image === destination, context)
                            XCTAssertFalse(to.paperView.isHidden, context)
                        }
                    }
                    overlay.lockCommittedCover(direction: turn)
                    XCTAssertTrue(from.isHidden)
                    XCTAssertFalse(to.isHidden)
                    XCTAssertEqual(to.transform, .identity)
                    overlay.resetAndHide()
                }
            }
        }
    }

    @MainActor
    func testForwardPaperLiveAndCachedDestinationsUseTheSameParallax() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let webView = MockSlideHost().webView
        overlay.layoutIfNeeded()
        let currentImage = makeTestImage(color: .systemRed)
        let neighborImage = makeTestImage(color: .systemGreen)
        let initialTransform = CATransform3DMakeTranslation(7, 2, 0)
        webView.layer.sublayerTransform = initialTransform

        func beginSlide(neighborImage: UIImage? = nil) {
            overlay.beginSlide(
                direction: 1,
                reading: .ltr,
                kind: .sameSection,
                currentImage: currentImage,
                neighborImage: neighborImage,
                paperColor: .init(r: 1, g: 1, b: 1),
                paperLiftMax: 0.125,
                isNearBlackPaper: false
            )
            overlay.updatePose(progress: 0.5, direction: 1, reading: .ltr, kind: .sameSection)
        }

        beginSlide()
        XCTAssertEqual(overlay.underSheetView.transform.tx, 70, accuracy: 0.01)
        XCTAssertFalse(overlay.underSheetView.paperView.isHidden)
        XCTAssertNil(overlay.underSheetView.imageView.image)

        overlay.revealLiveWebViewUnderneath(webView, direction: 1)
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        XCTAssertEqual(overlay.underSheetView.transform.tx, 70, accuracy: 0.01)
        XCTAssertEqual(webView.layer.sublayerTransform.m41, 77, accuracy: 0.01)
        overlay.updatePose(progress: 0.75, direction: 1, reading: .ltr, kind: .sameSection)
        XCTAssertEqual(overlay.underSheetView.transform.tx, 35, accuracy: 0.01)
        XCTAssertEqual(webView.layer.sublayerTransform.m41, 42, accuracy: 0.01)
        XCTAssertEqual(webView.transform, .identity)

        // A new flick can replace a still-moving live destination with a cached card.
        beginSlide(neighborImage: neighborImage)
        XCTAssertTrue(CATransform3DEqualToTransform(webView.layer.sublayerTransform, initialTransform))
        XCTAssertEqual(overlay.underSheetView.transform.tx, 70, accuracy: 0.01)
        XCTAssertTrue(overlay.underSheetView.imageView.image === neighborImage)

        overlay.revealLiveWebViewUnderneath(webView, direction: 1)
        overlay.lockCommittedCover(direction: 1)
        XCTAssertTrue(CATransform3DEqualToTransform(webView.layer.sublayerTransform, initialTransform))
        XCTAssertEqual(overlay.underSheetView.transform, .identity)

        beginSlide()
        overlay.revealLiveWebViewUnderneath(webView, direction: 1)
        overlay.resetAndHide()
        XCTAssertTrue(CATransform3DEqualToTransform(webView.layer.sublayerTransform, initialTransform))
        XCTAssertTrue(overlay.isHidden)
    }

    // Exercise the UIKit capture itself, including its synchronization with
    // the render server. Keep timings as evidence, independent of device Hz.
    @MainActor
    func testRealWebViewLiveChainSnapshotFramePacing() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        let web = host.slideWebView
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        let probe = FrameProbe()
        let link = CADisplayLink(target: probe, selector: #selector(FrameProbe.tick(_:)))
        link.preferredFramesPerSecond = scene.screen.maximumFramesPerSecond
        link.add(to: .main, forMode: .common)
        defer {
            link.invalidate()
            overlay.removeFromSuperview()
            window.isHidden = true
        }
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>
                html, body { width: 100%; height: 100%; margin: 0; overflow: hidden }
                /* Keep vertical overflow inside the book. A vertical root
                   scrolls WKWebView's viewport when the page number reflows. */
                main { position: absolute; inset: 0; overflow: hidden; writing-mode: vertical-rl;
                       font: 22px/1.7 system-ui }
            </style>
            <body>
            <div style="position:fixed;inset:0 auto 0 0;width:20px;background:red;z-index:1"></div>
            <div style="position:fixed;inset:0 0 0 auto;width:20px;background:blue;z-index:1"></div>
            <main><b id="page">1</b>\(String(repeating: "図書館で<ruby>本<rt>ほん</rt></ruby>を読む。", count: 80))</main>
            </body>
            """, baseURL: nil)
        let start = CACurrentMediaTime()
        while web.isLoading && CACurrentMediaTime() - start < 5 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(web.isLoading)
        let fitsViewport = try await web.callAsyncJavaScript("""
            await document.fonts.ready
            await new Promise(resolve => requestAnimationFrame(resolve))
            return document.documentElement.scrollWidth === innerWidth && scrollX === 0
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(fitsViewport as? Bool, true)
        func waitForFrames(_ count: Int) async throws {
            let target = probe.ticks.count + count
            let deadline = CACurrentMediaTime() + 1
            while probe.ticks.count < target && CACurrentMediaTime() < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertGreaterThanOrEqual(probe.ticks.count, target)
        }
        var captureMs: [Double] = []
        var frameGapsMs: [Double] = []
        var baselineMs: [Double] = []
        var card: UIView?
        for page in 2...13 {
            overlay.beginSlide(direction: 1, reading: .ltr, kind: .sameSection,
                currentImage: nil, currentFallbackView: card, neighborImage: nil,
                paperColor: .init(r: 1, g: 1, b: 1), paperLiftMax: 0.125, isNearBlackPaper: false)
            _ = try await web.evaluateJavaScript("document.getElementById('page').textContent='\(page)'")
            overlay.revealLiveWebViewUnderneath(web, direction: 1)
            for step in 1...6 {
                overlay.updatePose(progress: Double(step) / 8, direction: 1, reading: .ltr, kind: .sameSection)
                try await waitForFrames(1)
            }
            XCTAssertGreaterThan(web.layer.sublayerTransform.m41, 0)
            let before = probe.ticks.count
            let t = CACurrentMediaTime()
            let snapshot = overlay.snapshotForChainedSlide(of: web)
            captureMs.append((CACurrentMediaTime() - t) * 1000)
            let frozen = try XCTUnwrap(snapshot)
            XCTAssertEqual(frozen.bounds.size, web.bounds.size)
            XCTAssertEqual(frozen.transform, .identity)
            card = frozen
            XCTAssertEqual(web.layer.sublayerTransform.m41, 0)
            try await waitForFrames(2)
            let ticks = probe.ticks
            if before >= 3 && ticks.count >= before + 2 {
                baselineMs.append((ticks[before - 1] - ticks[before - 2]) * 1000)
                frameGapsMs.append(max(ticks[before] - ticks[before - 1], ticks[before + 1] - ticks[before]) * 1000)
            }
        }
        let report = "captureMs=\(captureMs) frameGapsMs=\(frameGapsMs) baselineMs=\(baselineMs)"
        let attachment = XCTAttachment(string: report)
        attachment.name = "Live chain frame timings"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Backwards misses paint a real WKSnapshot rather than a live page.
        // Interleave one native paint barrier with the older double wait.
        func sampleEdge(_ frame: CGImage, x: Int) throws -> [UInt8] {
            let sample = try XCTUnwrap(frame.cropping(to: CGRect(x: x, y: frame.height / 2, width: 1, height: 1)))
            var pixel = [UInt8](repeating: 0, count: 4)
            try pixel.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return pixel
        }
        var doubleWaitMs: [Double] = []
        var nativeWaitMs: [Double] = []
        var widths: [Int] = []
        for page in (1...12).reversed() {
            let nativeOnly = page.isMultiple(of: 2)
            overlay.beginSlide(direction: -1, reading: .ltr, kind: .sameSection,
                currentImage: nil, currentFallbackView: card, neighborImage: nil,
                paperColor: .init(r: 1, g: 1, b: 1), paperLiftMax: 0.125, isNearBlackPaper: false)
            let color = nativeOnly ? "lime" : "red"
            let t = CACurrentMediaTime()
            _ = try await web.callAsyncJavaScript("""
                document.getElementById('page').textContent = '\(page)'
                document.querySelector('div').style.background = '\(color)'
                void document.body.offsetHeight
                if (!nativeOnly) await new Promise(resolve => requestAnimationFrame(resolve))
                return true
                """, arguments: ["nativeOnly": nativeOnly], in: nil, contentWorld: .page)
            let config = WKSnapshotConfiguration()
            config.rect = web.bounds
            config.afterScreenUpdates = true
            let result: UIImage? = await withCheckedContinuation { continuation in
                web.takeSnapshot(with: config) { image, _ in
                    continuation.resume(returning: image)
                }
            }
            let image = try XCTUnwrap(result)
            let ms = (CACurrentMediaTime() - t) * 1000
            if nativeOnly { nativeWaitMs.append(ms) } else { doubleWaitMs.append(ms) }
            let frame = try XCTUnwrap(image.cgImage)
            widths.append(frame.width)
            let left = try sampleEdge(frame, x: 10)
            let right = try sampleEdge(frame, x: frame.width - 11)
            let contrast = Int(left[nativeOnly ? 1 : 0]) - Int(left[nativeOnly ? 0 : 1])
            let blueContrast = Int(right[2]) - Int(max(right[0], right[1]))
            if contrast <= 100 || blueContrast <= 100 {
                let capture = XCTAttachment(image: image)
                capture.name = "Reverse page \(page) expected \(color)"
                capture.lifetime = .keepAlways
                add(capture)
                let viewport = try await web.evaluateJavaScript("""
                    JSON.stringify({marker: document.querySelector('div').getBoundingClientRect(),
                        width: innerWidth, height: innerHeight, x: scrollX, y: scrollY,
                        offset: visualViewport.offsetLeft, scale: visualViewport.scale})
                    """)
                XCTFail("Reverse page \(page) expected \(color)/blue, got \(left)/\(right), size \(frame.width)x\(frame.height), "
                    + "bounds \(web.bounds), offset \(web.scrollView.contentOffset), "
                    + "insets \(web.scrollView.adjustedContentInset), viewport \(viewport ?? "unknown")")
            }
            overlay.updateNeighborImage(image, direction: -1)
            for step in 1...6 {
                overlay.updatePose(progress: Double(step) / 8, direction: -1, reading: .ltr, kind: .sameSection)
                try await waitForFrames(1)
            }
        }
        let reverse = XCTAttachment(string: "doubleWaitMs=\(doubleWaitMs) nativeWaitMs=\(nativeWaitMs) widths=\(widths)")
        reverse.name = "Reverse capture timings"
        reverse.lifetime = .keepAlways
        add(reverse)
    }

#if DEBUG
    @MainActor
    func testChainDuringLiveSettleSnapshotsCenteredDestinationBeforeNextSlide() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        let web = host.slideWebView
        let overlay = SlideTransitionOverlayView(frame: web.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        window.rootViewController?.view.addSubview(web)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        defer {
            coordinator.teardown()
            window.isHidden = true
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let initial = CATransform3DMakeTranslation(7, 2, 0)
        web.layer.sublayerTransform = initial
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": 4, "totalPages": 10]
            }
            return ["ok": true]
        }
        let context = makeContext(packageURL: "ebook://live-parallax", sectionIndex: 0,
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
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        tracker.moveSyntheticTouchForTesting(x: 110, y: 200, timeMs: 30, nowUptime: uptime + 0.030)
        // Hold the first turn in settle until the next display link tick.
        host.returnRealDisplayLink = true
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 40, nowUptime: uptime + 0.040)
        XCTAssertGreaterThan(web.layer.sublayerTransform.m41, initial.m41)
        web.snapshotViewOverride = { _ in
            XCTFail("The outer WebView may still have a shifted composited frame")
            return nil
        }
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 100, startUptime: uptime + 0.100, startEpochMs: 1100)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: 1100)
        tracker.moveSyntheticTouchForTesting(x: 270, y: 200, timeMs: 116, nowUptime: uptime + 0.116)
        XCTAssertTrue(CATransform3DEqualToTransform(web.layer.sublayerTransform, initial))
        XCTAssertNotNil(overlay.overSheetView.attachedFallbackSnapshot)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 5)
    }
#endif

    @MainActor
    func testDetachingLiveSlideRestoresWebViewTransform() {
        let web = MockSlideHost().webView
        let initial = CATransform3DMakeTranslation(7, 2, 0)
        web.layer.sublayerTransform = initial
        let container = UIView(frame: web.bounds)
        let overlay = SlideTransitionOverlayView(frame: web.bounds)
        container.addSubview(overlay)
        overlay.beginSlide(direction: 1, reading: .ltr, kind: .sameSection, currentImage: makeTestImage(),
                           neighborImage: nil, paperColor: .init(r: 1, g: 1, b: 1), paperLiftMax: 0.125, isNearBlackPaper: false)
        overlay.updatePose(progress: 0.5, direction: 1, reading: .ltr, kind: .sameSection)
        overlay.revealLiveWebViewUnderneath(web, direction: 1)
        XCTAssertGreaterThan(web.layer.sublayerTransform.m41, initial.m41)
        overlay.removeFromSuperview()
        XCTAssertTrue(CATransform3DEqualToTransform(web.layer.sublayerTransform, initial))
    }

#if DEBUG
    @MainActor
    func testReentrantSlideStartDuringTransitionInactiveCallbackPreservesNewOverlayLayers() {
        let host = MockSlideHost()
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        let img = makeTestImage()
        coordinator.handleMessage([
            "action": "begin",
            "seq": 1,
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 6,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": false,
            "hasPrevSection": false,
            "hasNextSection": false,
            "themeBackground": "#ffffff",
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 1)
        XCTAssertFalse(overlay.isHidden)

        // When session 1 ends and publishes inactive, synchronously start session 2 from the callback.
        var startedReentrant = false
        host.onSlideTransitionActiveChanged = { isActive in
            guard !isActive, !startedReentrant else { return }
            startedReentrant = true
            coordinator.handleMessage([
                "action": "begin",
                "seq": 2,
                "sectionIndex": 0,
                "page": 2,
                "targetPage": 3,
                "totalPages": 6,
                "direction": 1,
                "reading": "ltr",
                "kind": "sameSection",
                "isTouch": false,
                "hasPrevSection": false,
                "hasNextSection": false,
                "themeBackground": "#ffffff",
                "progress": 0.1,
            ], webView: host.webView)
            overlay.updateNeighborImage(img, direction: 1)
        }

        coordinator.handleMessage(["action": "cancel", "seq": 1], webView: host.webView)
        XCTAssertTrue(startedReentrant)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 2)
        XCTAssertFalse(overlay.isHidden, "Hiding session 1 must not hide overlay layers belonging to re-entrant session 2")
    }

    @MainActor
    func testRecentEndedTouchRejectsCancelledInvalidatedAndClearedTouches() {
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = false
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
            "packageURL": "ebook://recent-ended-touch",
            "sectionIndex": 0,
            "pageIndex": 2,
            "totalPages": 6,
            "liveNavHidden": false,
            "presentationSignature": "light",
            "trackingSignature": "sig-1",
            "themeBackground": "#ffffff",
            "reading": "ltr",
            "hasPrevSection": false,
            "hasNextSection": false,
        ], webView: host.webView)

        let now = CACurrentMediaTime()
        let nowMs = now * 1000.0

        // 1. Cancelled touch must be rejected by recentEndedTouch and handleBegin.
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: nowMs - 24, startUptime: now - 0.024, startEpochMs: 1_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: nowMs - 12, nowUptime: now - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: nowMs, nowUptime: now, cancelled: true)
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Cancelled touch must not be adopted by recentEndedTouch")
        coordinator.handleMessage([
            "action": "begin",
            "seq": 10,
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 6,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": true,
            "hasPrevSection": false,
            "hasNextSection": false,
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertNil(coordinator.activeSessionSeqForTesting, "handleBegin must not adopt a cancelled ended touch")

        // 2. Explicitly invalidated touch must be rejected by recentEndedTouch and handleBegin.
        let now2 = CACurrentMediaTime()
        let now2Ms = now2 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: now2Ms - 24, startUptime: now2 - 0.024, startEpochMs: 2_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: now2Ms - 12, nowUptime: now2 - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: now2Ms, nowUptime: now2, cancelled: false)
        XCTAssertNotNil(tracker.recentEndedTouch(withinMs: 400))
        tracker.invalidateTouchTarget()
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Invalidated touch must not be adopted by recentEndedTouch")
        coordinator.handleMessage([
            "action": "begin",
            "seq": 11,
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 6,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": true,
            "hasPrevSection": false,
            "hasNextSection": false,
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertNil(coordinator.activeSessionSeqForTesting, "handleBegin must not adopt an invalidated ended touch")

        // 3. DOM target rejection (allowLeft/allowRight == false) after touch end must invalidate and block handleBegin.
        let now3 = CACurrentMediaTime()
        let now3Ms = now3 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: now3Ms - 24, startUptime: now3 - 0.024, startEpochMs: 3_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: now3Ms - 12, nowUptime: now3 - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: now3Ms, nowUptime: now3, cancelled: false)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 3_000, allowLeft: false, allowRight: false)
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Disallowed DOM target must invalidate recentEndedTouch")

        // 3b. Active-phase DOM target rejection (allowLeft/allowRight == false before touch end)
        //     must survive finishTrackedTouch and block recentEndedTouch and handleBegin.
        let now3b = CACurrentMediaTime()
        let now3bMs = now3b * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: now3bMs - 24, startUptime: now3b - 0.024, startEpochMs: 3_500)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 3_500, allowLeft: false, allowRight: false)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: now3bMs - 12, nowUptime: now3b - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: now3bMs, nowUptime: now3b, cancelled: false)
        XCTAssertNil(tracker.recentEndedTouch(withinMs: 400), "Active-phase disallowed DOM target must remain invalidated after touch end")
        coordinator.handleMessage([
            "action": "begin",
            "seq": 12,
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 6,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": true,
            "hasPrevSection": false,
            "hasNextSection": false,
            "progress": 0.2,
        ], webView: host.webView)
        XCTAssertNil(coordinator.activeSessionSeqForTesting, "handleBegin must not adopt a touch rejected during active phase")

        // 3c. Geometry mismatch on a late touchTarget (short < 12px flick with allowed DOM target)
        //     must record resolution without invalidating recentEndedTouch for JS handleBegin.
        let now3c = CACurrentMediaTime()
        let now3cMs = now3c * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: now3cMs - 24, startUptime: now3c - 0.024, startEpochMs: 3_750)
        tracker.moveSyntheticTouchForTesting(x: 256, y: 300, timeMs: now3cMs - 12, nowUptime: now3c - 0.012)
        tracker.endSyntheticTouchForTesting(x: 252, y: 300, timeMs: now3cMs, nowUptime: now3c, cancelled: false)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 3_750, allowLeft: true, allowRight: true)
        XCTAssertEqual(tracker.lastEndedTouch?.hadTouchTargetResolution, true)
        XCTAssertEqual(tracker.lastEndedTouch?.touchTargetInvalidated, false)
        XCTAssertNotNil(tracker.recentEndedTouch(withinMs: 400), "Geometry mismatch on allowed DOM target must not invalidate recentEndedTouch")

        // 4. Valid touchTarget when immediate native idle slide is disabled still allows JS handleBegin adoption,
        //    and resetForWebViewChange clears lastEndedTouch completely.
        let now4 = CACurrentMediaTime()
        let now4Ms = now4 * 1000.0
        tracker.beginSyntheticTouchForTesting(x: 260, y: 300, timeMs: now4Ms - 24, startUptime: now4 - 0.024, startEpochMs: 4_000)
        tracker.moveSyntheticTouchForTesting(x: 180, y: 300, timeMs: now4Ms - 12, nowUptime: now4 - 0.012)
        tracker.endSyntheticTouchForTesting(x: 120, y: 300, timeMs: now4Ms, nowUptime: now4, cancelled: false)
        sendSlideTouchTarget(coordinator, host.webView, x: 260, y: 300, startEpochMs: 4_000, allowLeft: true, allowRight: true)
        tracker.reset()
        XCTAssertNotNil(tracker.recentEndedTouch(withinMs: 400), "Valid touchTarget when native idle slide is unavailable must survive UIKit reset and remain adoptable by handleBegin")
        tracker.consumeEndedTouch()
        tracker.reset()
        XCTAssertNil(tracker.lastEndedTouch, "Consumed ended touch must be cleared on UIKit reset")
        coordinator.resetForWebViewChange(reason: "test")
        XCTAssertNil(tracker.lastEndedTouch, "resetForWebViewChange must clear lastEndedTouch")
    }

    @MainActor
    func testHandleViewportResizeClearsKnownStateAndFinalizesCommittedLiveUnderneathPeekWithoutScrollRestore() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        window.addSubview(host.webView)
        window.makeKeyAndVisible()
        defer {
            host.webView.removeFromSuperview()
            window.isHidden = true
        }

        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var skipScrollRestorePeekCalls = 0
        var fullScrollRestorePeekCalls = 0
        var cancelTurnCalls = 0
        var cancelledTurnSeqs: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": args["page"] ?? 3]
            }
            if body.contains("endSilentSnapshotPeek({ skipScrollRestore: true })") {
                skipScrollRestorePeekCalls += 1
                return ["ok": true]
            }
            if body.contains("endSilentSnapshotPeek()") {
                fullScrollRestorePeekCalls += 1
                return ["ok": true, "restored": true]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)") {
                cancelTurnCalls += 1
                if let seq = (args["seq"] as? NSNumber)?.intValue ?? (args["seq"] as? Int) {
                    cancelledTurnSeqs.append(seq)
                }
                return ["ok": true, "committed": false, "moved": false]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://resize-live-jump",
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
            packageURL: "ebook://resize-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)
        XCTAssertTrue(coordinator.canStartNativeIdleSlideNow())

        // Start a forward touch drag where neighbor page 3 is uncached so live-underneath jump reveals it.
        let t0 = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 320, y: 200, timeMs: t0 * 1000.0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: (t0 + 0.02) * 1000.0, nowUptime: t0 + 0.02)
        XCTAssertNotNil(coordinator.activeSessionSeqForTesting)

        for _ in 0..<20 where !overlay.underSheetView.paperView.isHidden {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden, "Live underneath jump should have revealed page 3")

        // Release as a committing flick (shouldCommit == true, isLiveUnderneathRevealed == true).
        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: (t0 + 0.04) * 1000.0, nowUptime: t0 + 0.04, cancelled: false)

        // Trigger viewport resize mid-commit.
        coordinator.handleViewportResize(newSize: CGSize(width: 844, height: 390))

        for _ in 0..<20 where skipScrollRestorePeekCalls == 0 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertFalse(coordinator.canStartNativeIdleSlideNow(), "handleViewportResize must clear stale knownState until post-reflow stateReady arrives")
        XCTAssertEqual(skipScrollRestorePeekCalls, 1, "Committed live-underneath turn must finalize peek with skipScrollRestore: true")
        XCTAssertEqual(fullScrollRestorePeekCalls, 0, "Committed live-underneath turn must not snap backward via scroll-restoring endSilentSnapshotPeek()")
        XCTAssertEqual(cancelTurnCalls, 0, "handleViewportResize must not dispatch JS rollback cancel for a native-initiated (seq < 0) turn")

        // JS-initiated (seq > 0) committed live-underneath turn must still finalize peek without
        // restoring scroll AND dispatch JS cancel-only cleanup for `#pendingNativeSlideTurns`.
        host.enablesImmediateNativeIdleTouchSlide = false
        coordinator.handleMessage([
            "action": "stateReady",
            "enabled": true,
            "packageURL": "ebook://resize-live-jump",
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
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)

        let t1 = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: t1 * 1000.0, startUptime: t1, startEpochMs: 9_000)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: (t1 + 0.02) * 1000.0, nowUptime: t1 + 0.02)
        coordinator.handleMessage([
            "action": "begin",
            "seq": 42,
            "sectionIndex": 0,
            "page": 2,
            "targetPage": 3,
            "totalPages": 10,
            "direction": 1,
            "reading": "ltr",
            "kind": "sameSection",
            "isTouch": true,
            "hasPrevSection": true,
            "hasNextSection": true,
            "progress": 0.4,
        ], webView: host.webView)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 42)

        for _ in 0..<20 where !overlay.underSheetView.paperView.isHidden {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden, "JS-initiated live underneath jump should have revealed page 3")

        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: (t1 + 0.04) * 1000.0, nowUptime: t1 + 0.04, cancelled: false)
        coordinator.handleViewportResize(newSize: CGSize(width: 390, height: 844))

        for _ in 0..<20 where skipScrollRestorePeekCalls < 2 || cancelTurnCalls < 1 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(skipScrollRestorePeekCalls, 2, "JS-initiated committed live-underneath turn must finalize peek with skipScrollRestore: true")
        XCTAssertEqual(fullScrollRestorePeekCalls, 0, "JS-initiated committed live-underneath turn must not snap backward via scroll-restoring endSilentSnapshotPeek()")
        XCTAssertEqual(cancelTurnCalls, 1, "JS-initiated (seq > 0) turn interrupted by viewportResize must dispatch JS cancel-only cleanup")
        XCTAssertEqual(cancelledTurnSeqs, [42])
    }

    @MainActor
    func testViewportResizeDuringCommitOverlappedSettleClearsKnownStateAndResyncsAfterPostResizeStateReady() async throws {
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
        let commitGate = AsyncStream<Void>.makeStream()
        defer {
            commitGate.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }

        let context = makeContext(packageURL: "ebook://resize-overlap-resync", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": false, "themeBackground": "#ffffff", "reading": "ltr",
        ], webView: web)
        for page in 3...4 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: false, trackingSignature: "stable"
            ), anchorPage: 3)
        }
        var sawCommit = false
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCompleteNativeSlideTurn"), args["committed"] as? Bool == true {
                sawCommit = true
                for await _ in commitGate.stream { break }
                return ["ok": true, "committed": true, "moved": true, "sectionIndex": 0,
                        "pageIndex": 4, "totalPages": 10, "trackingSignature": "stable", "liveNavHidden": true]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "begin", "seq": 1, "sectionIndex": 0,
            "page": 3, "targetPage": 4, "totalPages": 10, "direction": 1, "reading": "ltr",
            "kind": "sameSection", "isTouch": false, "progress": 0.001, "themeBackground": "#ffffff",
        ], webView: web)
        coordinator.handleMessage(["action": "finish", "seq": 1, "commit": true], webView: web)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 50)
        for _ in 0..<50 where !sawCommit {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(sawCommit)

        // Viewport resize during commitOverlappedSettle defers purge and schedules clearing knownState.
        coordinator.handleViewportResize(newSize: CGSize(width: 640, height: 320))
        XCTAssertTrue(coordinator.isPendingPurgeAfterActiveSessionForTesting)

        // Post-rotation stateReady with changed context arrives while commit is still active;
        // it must override the suppressed reschedule flag so harvest re-syncs once idle.
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 5, "totalPages": 14,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "stable",
            "liveNavHidden": false, "themeBackground": "#ffffff", "reading": "ltr",
        ], webView: web)

        commitGate.continuation.finish()
        for _ in 0..<100 where coordinator.activeSessionSeqForTesting != nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertNil(coordinator.knownStatePageIndexForTesting, "Deferred viewportResize must clear stale pre-resize knownState")
        XCTAssertEqual(coordinator.ringBufferCachedPageCountForTesting, 0)
        XCTAssertTrue(coordinator.hasScheduledIdleHarvestForTesting, "Post-resize stateReady during active session must re-enable idle harvest re-sync")
    }

    @MainActor
    func testViewportResizeMidSettleOnCommittingLiveUnderneathJumpPreservesSkipPeekScrollRestore() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.returnRealDisplayLink = true
        host.enablesImmediateNativeIdleTouchSlide = true
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.curlEnabled = false
        window.rootViewController?.view.addSubview(host.webView)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
        }

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(
            host: host,
            overlayView: overlay,
            touchTracker: tracker
        )
        defer { coordinator.teardown() }

        var skipScrollRestorePeekCalls = 0
        var fullScrollRestorePeekCalls = 0
        var cancelTurnCalls = 0
        var cancelledTurnSeqs: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginLiveSlideMissJump") {
                return ["ok": true, "page": args["page"] ?? 3]
            }
            if body.contains("endSilentSnapshotPeek({ skipScrollRestore: true })") {
                skipScrollRestorePeekCalls += 1
                return ["ok": true]
            }
            if body.contains("endSilentSnapshotPeek()") {
                fullScrollRestorePeekCalls += 1
                return ["ok": true, "restored": true]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)") {
                cancelTurnCalls += 1
                if let seq = (args["seq"] as? NSNumber)?.intValue ?? (args["seq"] as? Int) {
                    cancelledTurnSeqs.append(seq)
                }
                return ["ok": true, "committed": false, "moved": false]
            }
            return ["ok": true]
        }

        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://resize-mid-settle-live-jump",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let currentImg = makeTestImage(color: .systemBlue)

        // Native-initiated committing live-underneath turn interrupted while still settling (before covering).
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10, "liveNavHidden": false,
            "presentationSignature": "light", "trackingSignature": "sig-1",
            "themeBackground": "#ffffff", "reading": "ltr", "hasPrevSection": true, "hasNextSection": true,
        ], webView: host.webView)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)

        let t0 = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, host.webView, x: 320, y: 200, timeMs: t0 * 1000.0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: (t0 + 0.02) * 1000.0, nowUptime: t0 + 0.02)
        for _ in 0..<20 where !overlay.underSheetView.paperView.isHidden {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: (t0 + 0.04) * 1000.0, nowUptime: t0 + 0.04, cancelled: false)
        XCTAssertNotNil(coordinator.activeSessionSeqForTesting, "Session should be mid-settle on real display link")

        coordinator.handleViewportResize(newSize: CGSize(width: 844, height: 390))
        for _ in 0..<20 where skipScrollRestorePeekCalls == 0 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertNil(coordinator.knownStatePageIndexForTesting)
        XCTAssertEqual(skipScrollRestorePeekCalls, 1, "Mid-settle native committing live jump must finalize peek with skipScrollRestore: true")
        XCTAssertEqual(fullScrollRestorePeekCalls, 0, "Mid-settle native committing live jump must not snap backward via scroll-restoring peek end")
        XCTAssertEqual(cancelTurnCalls, 0)

        // JS-initiated committing live-underneath turn interrupted while still settling (before covering).
        host.enablesImmediateNativeIdleTouchSlide = false
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10, "liveNavHidden": false,
            "presentationSignature": "light", "trackingSignature": "sig-2",
            "themeBackground": "#ffffff", "reading": "ltr", "hasPrevSection": true, "hasNextSection": true,
        ], webView: host.webView)
        coordinator.storeSnapshotForTesting(currentImg, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-2"), anchorPage: 2)

        let t1 = CACurrentMediaTime()
        tracker.beginSyntheticTouchForTesting(x: 320, y: 200, timeMs: t1 * 1000.0, startUptime: t1, startEpochMs: 11_000)
        tracker.moveSyntheticTouchForTesting(x: 160, y: 200, timeMs: (t1 + 0.02) * 1000.0, nowUptime: t1 + 0.02)
        coordinator.handleMessage([
            "action": "begin", "seq": 52, "sectionIndex": 0, "page": 2, "targetPage": 3, "totalPages": 10,
            "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": true,
            "hasPrevSection": true, "hasNextSection": true, "progress": 0.4,
        ], webView: host.webView)
        for _ in 0..<20 where !overlay.underSheetView.paperView.isHidden {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(overlay.underSheetView.paperView.isHidden)
        tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: (t1 + 0.04) * 1000.0, nowUptime: t1 + 0.04, cancelled: false)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 52)

        coordinator.handleViewportResize(newSize: CGSize(width: 390, height: 844))
        for _ in 0..<20 where skipScrollRestorePeekCalls < 2 || cancelTurnCalls < 1 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        XCTAssertEqual(skipScrollRestorePeekCalls, 2, "Mid-settle JS committing live jump must finalize peek with skipScrollRestore: true")
        XCTAssertEqual(fullScrollRestorePeekCalls, 0, "Mid-settle JS committing live jump must not snap backward via scroll-restoring peek end")
        XCTAssertEqual(cancelTurnCalls, 1)
        XCTAssertEqual(cancelledTurnSeqs, [52])
    }

    @MainActor
    func testOldHarvestPreflightCannotReplaceNewerPublishedPage() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: window.bounds)
        window.rootViewController?.view.addSubview(host.webView)
        window.makeKeyAndVisible()
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        defer {
            coordinator.callAsyncJSOverrideForTesting = nil
            coordinator.teardown()
            window.isHidden = true
        }
        let context = EBookSlideSnapshotContext(packageURL: "ebook://stale-harvest", sectionIndex: 0,
            totalPages: 30, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        let old: [String: Any] = [
            "action": "stateReady", "ok": true, "packageURL": context.packageURL, "sectionIndex": 0,
            "pageIndex": 2, "totalPages": 30, "presentationSignature": "light", "trackingSignature": "old",
        ]
        coordinator.handleMessage(old, webView: host.webView)
        var published = false
        let image = makeTestImage()
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            guard body.contains("canRunSilentSnapshotHarvest") else { return nil }
            // Publish during the JS call before it delivers its stale result.
            var newer = old
            newer["pageIndex"] = 22
            newer["trackingSignature"] = "new"
            coordinator.handleMessage(newer, webView: host.webView)
            coordinator.storeSnapshotForTesting(image, for: .init(context: context, pageIndex: 22,
                capturedNavHidden: false, trackingSignature: "new"), anchorPage: 22)
            published = true
            return old
        }
        await coordinator.runIdleHarvestForTesting()
        XCTAssertTrue(published)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 22)
        XCTAssertEqual(coordinator.knownStateTrackingSignatureForTesting, "new")
        XCTAssertTrue(coordinator.ringBufferHasPageForTesting(22))
    }

    @MainActor
    func testHandleBeginInterruptingIdleHarvestSetsInterruptedHarvestRestoreIDAndWaitsBeforeCommit() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let host = MockSlideHost(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController?.view.addSubview(host.webView)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
        }

        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host, overlayView: overlay, touchTracker: tracker)
        let peekGate = AsyncStream<Void>.makeStream()
        let restoreGate = AsyncStream<Void>.makeStream()
        defer {
            peekGate.continuation.finish()
            restoreGate.continuation.finish()
            coordinator.teardown()
        }

        let ctx = EBookSlideSnapshotContext(
            packageURL: "ebook://begin-interrupt-harvest",
            sectionIndex: 0,
            totalPages: 10,
            presentationSignature: "light",
            viewportSize: host.webView.bounds.size
        )
        let statePayload: [String: Any] = [
            "ok": true, "action": "stateReady", "enabled": true, "packageURL": ctx.packageURL,
            "sectionIndex": 0, "pageIndex": 2, "totalPages": 10, "liveNavHidden": false,
            "presentationSignature": "light", "trackingSignature": "sig-1",
            "themeBackground": "#ffffff", "reading": "ltr", "hasPrevSection": true, "hasNextSection": true,
            "stationaryPaint": "2:1", "currentPageIsRead": true,
        ]
        var sawBeginSilentPeek = false
        var events: [String] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("canRunSilentSnapshotHarvest") {
                return statePayload
            }
            if body.contains("beginSilentSnapshotPeek") {
                sawBeginSilentPeek = true
                for await _ in peekGate.stream { break }
                return ["ok": true, "page": args["page"] ?? 3, "totalPages": 10]
            }
            if body.contains("endSilentSnapshotPeek()") {
                for await _ in restoreGate.stream { break }
                events.append("restoreCompleted")
                return ["ok": true, "restored": true]
            }
            if body.contains("manabiCompleteNativeSlideTurn") {
                events.append("commitStarted")
                return [
                    "ok": true, "committed": true, "moved": true,
                    "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
                    "liveNavHidden": true, "trackingSignature": "sig-1",
                ]
            }
            return ["ok": true]
        }

        // The page we just landed on is a previously harvested neighbor.
        // Its tracking key matches but its paint predates this visit.
        let img = makeTestImage(color: .systemIndigo)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "sig-1"), anchorPage: 2)
        coordinator.storeSnapshotForTesting(img, for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-1"), anchorPage: 2)
        coordinator.handleMessage(statePayload, webView: host.webView)

        let deadline = CACurrentMediaTime() + 3.0
        while !sawBeginSilentPeek && CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sawBeginSilentPeek, "Idle harvest should have entered speculative peek for missing neighbor")
        XCTAssertTrue(coordinator.isPeekActiveForTesting)
        let curtain = try XCTUnwrap(overlay.curtainImage)
        XCTAssertEqual(curtain.size.width, host.webView.bounds.width, accuracy: 1,
                       "Speculative 20pt fixture image flashed over the settled page")

        // Interrupt directly via handleBegin (no preceding handleTouchesBegan).
        coordinator.handleMessage([
            "action": "begin", "seq": 77, "sectionIndex": 0, "page": 2, "targetPage": 3, "totalPages": 10,
            "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false,
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: host.webView)
        XCTAssertTrue(coordinator.hasPendingPeekRestoreForTesting)
        XCTAssertTrue(coordinator.isRestoringInterruptedHarvestForTesting, "handleBegin interrupting active idle harvest must mark interruptedHarvestRestoreID")

        // Commit immediately while restore is still suspended: commit must wait for peek restore, never cancel it.
        coordinator.handleMessage(["action": "finish", "seq": 77, "commit": true, "force": true], webView: host.webView)
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(events, [], "Commit must await interrupted idle-harvest peek restoration before firing JS turn")

        restoreGate.continuation.finish()
        peekGate.continuation.finish()
        let commitDeadline = CACurrentMediaTime() + 2.0
        while events.count < 2 && CACurrentMediaTime() < commitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(events, ["restoreCompleted", "commitStarted"])
    }

    @MainActor
    func testDeferredFlickFromNewContactIsAcceptedImmediatelyAfterNativeTurn() async throws {
        try await exerciseDeferredFlick(beforeReply: false, landedPage: 3)
    }

    @MainActor
    func testDeferredFlickArrivingBeforeNativeCommitReplyRequiresActualDestination() async throws {
        try await exerciseDeferredFlick(beforeReply: true, landedPage: 3)
        try await exerciseDeferredFlick(beforeReply: true, landedPage: 2)
    }

    @MainActor
    func testBackgroundingDiscardsDeferredFlickBeforeNativeCommitReply() async throws {
        try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, background: true)
    }

    @MainActor
    func testDeferredInputChecksJSManagedLandingWithAndWithoutCover() async throws {
        for owner in [DeferredCommitOwner.jsWithCover, .jsAfterCover] {
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 2, owner: owner)
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, owner: owner)
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, background: true, owner: owner)
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, owner: owner, crossChapter: true)
        }
    }

    enum DeferredCommitOwner { case native, jsWithCover, jsAfterCover }
    enum HeldDrag { case confirmed, missingTarget, replaced, revoked }

    @MainActor
    func testHeldDragDuringNativeReplyRequiresTheSameConfirmedContactAtReplay() async throws {
        for drag in [HeldDrag.confirmed, .missingTarget, .replaced, .revoked] {
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, held: drag)
        }
    }

    @MainActor
    func exerciseDeferredFlick(
        beforeReply: Bool, landedPage: Int, background: Bool = false,
        owner: DeferredCommitOwner = .native, crossChapter: Bool = false, held: HeldDrag? = nil
    ) async throws {
        let expectsReplay = landedPage == 3 && !background && (held == nil || held == .confirmed)
        let totalPages = crossChapter ? 5 : 10
        let host = MockSlideHost()
        host.enablesImmediateNativeIdleTouchSlide = true
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        let coordinator = EBookNativeSlideCoordinator(host: host,
            overlayView: SlideTransitionOverlayView(frame: host.webView.bounds), touchTracker: tracker)
        defer { coordinator.teardown() }
        let ctx = makeContext(packageURL: "ebook://deferred-contact", sectionIndex: 0,
                              totalPages: totalPages, presentationSignature: "light", viewportSize: host.webView.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "packageURL": ctx.packageURL, "sectionIndex": 0, "pageIndex": 2,
            "totalPages": totalPages, "presentationSignature": "light", "trackingSignature": "s", "reading": "ltr",
            "hasNextSection": true,
        ], webView: host.webView)
        for page in 2...3 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "s"
            ), anchorPage: 2)
        }
        func deferred(_ seq: Int, epoch: Double?) {
            var body: [String: Any] = [
                "action": "begin", "seq": seq, "sectionIndex": 0, "page": 3, "targetPage": 4, "totalPages": totalPages,
                "direction": 1, "reading": "ltr", "kind": crossChapter ? "crossChapter" : "sameSection",
                "isTouch": held != nil, "deferredTouchFlick": held == nil, "hasNextSection": true,
            ]
            body["touchStartEpochMs"] = epoch
            coordinator.handleMessage(body, webView: host.webView)
        }
        var cancelledFollowUp = false
        var receivedCommit = false
        defer { coordinator.callAsyncJSOverrideForTesting = nil }
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") || args["committed"] as? Bool == true {
                receivedCommit = true
                XCTAssertEqual(args["maxTouchStartEpochMs"] as? Double, owner == .native ? 1010 : 0)
                if beforeReply {
                    if owner == .jsAfterCover {
                        coordinator.handleMessage(["action": "coverSettled", "seq": 77], webView: host.webView)
                        XCTAssertNil(coordinator.activeSessionSeqForTesting)
                    }
                    if let held {
                        // The snapshot overlay prevented immediate native pickup.
                        // WebKit resumes the same 7pt drag as the overlay leaves.
                        host.hasSnapshotOverlay = true
                        tracker.beginSyntheticTouchForTesting(x: 230, y: 200, timeMs: 60, startEpochMs: 1060)
                        if held != .missingTarget {
                            self.sendSlideTouchTarget(coordinator, host.webView, x: 230, y: 200, startEpochMs: 1070)
                        }
                        tracker.moveSyntheticTouchForTesting(x: 223, y: 200, timeMs: 70)
                        host.hasSnapshotOverlay = false
                    }
                    deferred(82, epoch: 1070)
                    XCTAssertNotEqual(coordinator.activeSessionSeqForTesting, 82)
                    if held == .revoked {
                        self.sendSlideTouchTarget(coordinator, host.webView, x: 230, y: 200,
                                                  startEpochMs: 1070, allowLeft: false, allowRight: false)
                    } else if held == .replaced {
                        tracker.endSyntheticTouchForTesting(x: 223, y: 200, timeMs: 76)
                        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 90, startEpochMs: 1090)
                    }
                    if background {
                        coordinator.invalidateAndPurge(reason: "didEnterBackground", rescheduleHarvest: false)
                    }
                }
                return ["ok": true, "committed": landedPage == 3, "moved": landedPage == 3, "sectionIndex": 0,
                        "pageIndex": landedPage, "totalPages": totalPages, "liveNavHidden": true, "trackingSignature": "s"]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)"), args["seq"] as? Int == 82 {
                cancelledFollowUp = true
            }
            return ["ok": true]
        }
        if owner != .native {
            coordinator.handleMessage([
                "action": "begin", "seq": 77, "sectionIndex": 0, "page": 2, "targetPage": 3, "totalPages": totalPages,
                "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false, "hasNextSection": true,
            ], webView: host.webView)
            coordinator.handleMessage(["action": "finish", "seq": 77, "commit": true], webView: host.webView)
        } else {
            let start = CACurrentMediaTime()
            tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 0, startUptime: start, startEpochMs: 1000)
            sendSlideTouchTarget(coordinator, host.webView, x: 300, y: 200, startEpochMs: 1010)
            tracker.moveSyntheticTouchForTesting(x: 190, y: 200, timeMs: 16, nowUptime: start + 0.016)
            tracker.endSyntheticTouchForTesting(x: 60, y: 200, timeMs: 32, nowUptime: start + 0.032)
        }
        for _ in 0..<100 {
            if receivedCommit && !coordinator.hasCommitPipelineWorkForTesting
                && (expectsReplay || cancelledFollowUp) { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(receivedCommit)
        XCTAssertFalse(coordinator.hasCommitPipelineWorkForTesting)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, landedPage)
        if beforeReply {
            XCTAssertEqual(coordinator.activeSessionSeqForTesting, expectsReplay ? 82 : nil)
            if crossChapter { XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter) }
            XCTAssertEqual(cancelledFollowUp, !expectsReplay)
            return
        }
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        deferred(80, epoch: nil)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        deferred(81, epoch: 1010)
        XCTAssertNil(coordinator.activeSessionSeqForTesting)
        deferred(82, epoch: 1070)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 82)
    }

    @MainActor
    func testFollowUpDeferredFlickOnDestinationChapterExemptFromChainedTouchCooldown() async throws {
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

        let context = makeContext(packageURL: "ebook://chapter-cooldown", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 8, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": false, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true,
        ], webView: web)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 8, capturedNavHidden: false, trackingSignature: "sig-0"
        ), anchorPage: 8)

        var chapterCommitDispatched = false
        var cancelledSeqs: [Int] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("manabiCommitNativeChainedTurn") {
                chapterCommitDispatched = true
                return [
                    "ok": true, "moved": true,
                    "sectionIndex": 1, "pageIndex": 1, "totalPages": 8,
                    "liveNavHidden": false, "trackingSignature": "sig-1",
                    "hasPrevSection": true, "hasNextSection": true,
                ]
            }
            if body.contains("manabiCompleteNativeSlideTurn(seq, false)"),
               let seq = (args["seq"] as? NSNumber)?.intValue ?? (args["seq"] as? Int) {
                cancelledSeqs.append(seq)
                return ["ok": true, "committed": false, "moved": false]
            }
            return ["ok": true]
        }

        // Start and release a native-chained cross-chapter flick (sets lastNativeChainedTouchEndUptime).
        let touchStart = CACurrentMediaTime()
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: touchStart)
        let consumedEpoch = tracker.touchStartEpochMs
        tracker.moveSyntheticTouchForTesting(x: 220, y: 200, timeMs: 16, nowUptime: touchStart + 0.016)
        tracker.endSyntheticTouchForTesting(x: 100, y: 200, timeMs: 32, nowUptime: touchStart + 0.032)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter)

        // Dispatch overlapped cross-chapter commit while keeping the settle animation alive.
        coordinator.advanceCompositorSettleForTesting(remainingMs: 50)
        for _ in 0..<50 where !chapterCommitDispatched || coordinator.knownStatePageIndexForTesting != 1 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(chapterCommitDispatched)
        XCTAssertEqual(coordinator.knownStatePageIndexForTesting, 1)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter)

        // A stale deferred flick on the OLD chapter (sectionIndex 0) within 400ms must still be cancelled.
        coordinator.handleMessage([
            "action": "begin", "seq": 81, "sectionIndex": 0, "page": 8, "targetPage": 7, "totalPages": 10,
            "direction": -1, "reading": "ltr", "kind": "sameSection", "isTouch": false,
            "deferredTouchFlick": true, "hasPrevSection": true, "hasNextSection": true,
        ], webView: web)
        for _ in 0..<20 where !cancelledSeqs.contains(81) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(cancelledSeqs.contains(81), "Stale deferred flick on old chapter must still be rejected")

        // A known duplicate cannot borrow the legacy chapter cooldown exemption.
        coordinator.handleMessage([
            "action": "begin", "seq": 83, "sectionIndex": 1, "page": 1, "targetPage": 2, "totalPages": 8,
            "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false,
            "deferredTouchFlick": true, "touchStartEpochMs": consumedEpoch,
        ], webView: web)
        XCTAssertEqual(coordinator.activeSessionKindForTesting, .crossChapter)

        // A legitimate follow-up deferred flick on the NEW destination chapter (sectionIndex 1)
        // within 400ms must be exempted from withinChainedTouchFlickCooldown and accepted.
        coordinator.handleMessage([
            "action": "begin", "seq": 82, "sectionIndex": 1, "page": 1, "targetPage": 2, "totalPages": 8,
            "direction": 1, "reading": "ltr", "kind": "sameSection", "isTouch": false,
            "deferredTouchFlick": true, "hasPrevSection": true, "hasNextSection": true,
        ], webView: web)
        XCTAssertEqual(coordinator.activeSessionSeqForTesting, 82, "Follow-up deferred flick on newly landed destination chapter must not be cancelled by cooldown")
        XCTAssertFalse(cancelledSeqs.contains(82))
    }
#endif

    @MainActor
    func testAnimateCachedSettleSupportsPaperSettleLocksHighRefreshRateAndSkipsZeroShadowOpacity() throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("Requires a foreground window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let overlay = SlideTransitionOverlayView(frame: window.bounds)
        window.rootViewController?.view.addSubview(overlay)
        window.makeKeyAndVisible()
        overlay.curlEnabled = false
        defer { window.isHidden = true }

        // Same-section paper-to-paper settle (cache miss) succeeds and locks preferredFrameRateRange to screen maxFPS.
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: nil,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1),
            paperLiftMax: 0.04,
            isNearBlackPaper: false
        )
        XCTAssertTrue(overlay.animateCachedSettle(
            start: 0.25,
            velocity: 1.4,
            durationMs: 220,
            beginTime: CACurrentMediaTime(),
            direction: 1,
            reading: .ltr,
            kind: .sameSection
        ), "Same-section paper-backed settle must be allowed on cache miss")
        let maxFPS = Float(window.screen.maximumFramesPerSecond)
        let moveAnim = overlay.overSheetView.layer.animation(forKey: "reader.card.transform.translation.x")
        XCTAssertNotNil(moveAnim)
        XCTAssertEqual(moveAnim?.preferredFrameRateRange.minimum, maxFPS)
        XCTAssertEqual(moveAnim?.preferredFrameRateRange.maximum, maxFPS)
        XCTAssertEqual(moveAnim?.preferredFrameRateRange.preferred, maxFPS)
        XCTAssertNotNil(overlay.edgeShadowView.layer.animation(forKey: "reader.card.shadowOpacity"))

        // Near-black OLED paper has zero shadow opacity and skips the redundant shadowOpacity CAKeyframeAnimation.
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: nil,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0),
            paperLiftMax: 0,
            isNearBlackPaper: true
        )
        XCTAssertTrue(overlay.animateCachedSettle(
            start: 0.25,
            velocity: 1.4,
            durationMs: 220,
            beginTime: CACurrentMediaTime(),
            direction: 1,
            reading: .ltr,
            kind: .sameSection
        ))
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowOpacity, 0)
        XCTAssertNil(overlay.edgeShadowView.layer.animation(forKey: "reader.card.shadowOpacity"))
    }

#if DEBUG
    @MainActor
    func testChainedDragRequiresConfirmationForEachContactEvenWithNoKnownScrollers() async throws {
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

        let context = makeContext(packageURL: "ebook://instant-chain", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...5 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }
        coordinator.callAsyncJSOverrideForTesting = { body, _ in
            if body.contains("manabiCommitNativeChainedTurn") {
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-0", "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }

        // Even older viewers reporting no scrollers can have a form control
        // that never sends a touch target or a newly scrollable element.
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)
        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 32, nowUptime: t0 + 0.032)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        let t1 = t0 + 0.06
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 60, startUptime: t1, startEpochMs: baseEpochMs + 200)
        tracker.moveSyntheticTouchForTesting(x: 260, y: 200, timeMs: 76, nowUptime: t1 + 0.016)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)
        tracker.endSyntheticTouchForTesting(x: 100, y: 200, timeMs: 92, nowUptime: t1 + 0.032)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3, "A control drag must not become a flick on release")

        let t1b = t1 + 0.06
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 110, startUptime: t1b, startEpochMs: baseEpochMs + 500)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: tracker.touchStartEpochMs, allowLeft: false, allowRight: true)
        tracker.moveSyntheticTouchForTesting(x: 260, y: 200, timeMs: 126, nowUptime: t1b + 0.016)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3, "Respect the nested scroller's direction")
        tracker.endSyntheticTouchForTesting(x: 260, y: 200, timeMs: 136, nowUptime: t1b + 0.026)

        let t2 = t1b + 0.06
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 160, startUptime: t2, startEpochMs: baseEpochMs + 800)
        tracker.moveSyntheticTouchForTesting(x: 260, y: 200, timeMs: 176, nowUptime: t2 + 0.016)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3, "Wait for this contact’s own target")
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: tracker.touchStartEpochMs)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4, "Chain as soon as this touch is eligible")
    }

    @MainActor
    func testRapidMultiPagePaperChainingAndSkipsSpeculativePeekDuringBusyJSCommit() async throws {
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
        let commitGate = AsyncStream<Void>.makeStream()
        defer {
            commitGate.continuation.finish()
            coordinator.teardown()
            window.isHidden = true
        }

        let context = makeContext(packageURL: "ebook://rapid-paper-chain", sectionIndex: 0,
                                  totalPages: 10, presentationSignature: "light", viewportSize: web.bounds.size)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 2, capturedNavHidden: true, trackingSignature: "sig-0"
        ), anchorPage: 2)
        coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
            context: context, pageIndex: 3, capturedNavHidden: true, trackingSignature: "sig-0"
        ), anchorPage: 2)

        var silentPeekCalls = 0
        var commitCalls = 0
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("beginSilentSnapshotPeek") {
                silentPeekCalls += 1
                return ["ok": true, "page": args["page"] ?? 4, "totalPages": 10]
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                commitCalls += 1
                for await _ in commitGate.stream { break }
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": 5, "totalPages": 10,
                        "liveNavHidden": true, "trackingSignature": "sig-0", "hasPrevSection": true, "hasNextSection": true]
            }
            return ["ok": true]
        }

        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 10,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        // Flick 1: page 2 -> 3 (cached). Advance settle past overlap lead so its JS commit is in-flight
        // (blocked on commitGate) when Flick 2 & Flick 3 chain rapidly behind it.
        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 32, nowUptime: t0 + 0.032)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)
        coordinator.advanceCompositorSettleForTesting(remainingMs: 50)
        for _ in 0..<20 where commitCalls == 0 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(commitCalls, 1)
        let peeksBeforeBusyChain = silentPeekCalls

        // Flick 2: page 3 -> 4 (page 4 is uncached while Flick 1's JS commit is still busy).
        let t1 = t0 + 0.05
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 50, startUptime: t1, startEpochMs: baseEpochMs + 200)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: tracker.touchStartEpochMs)
        tracker.moveSyntheticTouchForTesting(x: 210, y: 200, timeMs: 60, nowUptime: t1 + 0.01)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        XCTAssertFalse(coordinator.activeSessionOwnsLiveUnderneathJumpForTesting)
        tracker.endSyntheticTouchForTesting(x: 120, y: 200, timeMs: 70, nowUptime: t1 + 0.02)
        XCTAssertEqual(coordinator.activeSessionPageForTesting, 3)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)

        // Flick 3: page 4 -> 5 while page 4 is a paper-backed cache miss AND inFlightJSCommitTask is busy.
        let t2 = t1 + 0.05
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 100, startUptime: t2, startEpochMs: baseEpochMs + 400)
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: tracker.touchStartEpochMs)
        tracker.endSyntheticTouchForTesting(x: 120, y: 200, timeMs: 120, nowUptime: t2 + 0.02)
        XCTAssertEqual(coordinator.activeSessionPageForTesting, 4, "Rapid same-chapter paper-to-paper chain must succeed")
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 5)
        await Task.yield()
        XCTAssertEqual(silentPeekCalls, peeksBeforeBusyChain, "Busy chained flicks must skip speculative peek")
    }

    @MainActor
    func testEndedChainedFlickWaitsForMatchingWebKitEpochBeforeClearingDeferredSwipe() async throws {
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

        let context = makeContext(packageURL: "ebook://late-target-refence", sectionIndex: 0,
                                  totalPages: 8, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...5 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }
        var clearDeferredEpochs: [Double] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("clearDeferredSlideSwipe"), let epoch = args["maxTouchStartEpochMs"] as? Double {
                clearDeferredEpochs.append(epoch)
                return nil
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 8,
                        "liveNavHidden": true, "trackingSignature": "sig-0",
                        "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 8,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 32, nowUptime: t0 + 0.032)

        // WebKit is still resolving the target when UIKit ends the flick.
        let t1 = t0 + 0.05
        let uikitEpoch = baseEpochMs + 200
        let webkitEpoch = uikitEpoch + 6
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 50, startUptime: t1, startEpochMs: uikitEpoch)
        tracker.endSyntheticTouchForTesting(x: 110, y: 200, timeMs: 70, nowUptime: t1 + 0.02)
        tracker.reset()
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)
        // The target stays on page 3 until WebKit confirms the ended flick.
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: webkitEpoch)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)
        for _ in 0..<20 where !clearDeferredEpochs.contains(webkitEpoch) {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(clearDeferredEpochs.contains(webkitEpoch),
                      "Clear only the confirmed WebKit contact")
    }

    @MainActor
    func testLateTouch1TargetAfterConfirmedTouch2ChainDoesNotDowngradeClearDeferredSwipe() async throws {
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

        let context = makeContext(packageURL: "ebook://late-target-no-downgrade", sectionIndex: 0,
                                  totalPages: 8, presentationSignature: "light", viewportSize: web.bounds.size)
        for page in 2...6 {
            coordinator.storeSnapshotForTesting(makeTestImage(), for: .init(
                context: context, pageIndex: page, capturedNavHidden: true, trackingSignature: "sig-0"
            ), anchorPage: 2)
        }
        var clearDeferredCalls: [(epoch: Double, suppress: Bool)] = []
        coordinator.callAsyncJSOverrideForTesting = { body, args in
            if body.contains("clearDeferredSlideSwipe"),
               let epoch = args["maxTouchStartEpochMs"] as? Double,
               let suppress = args["suppressActivePointer"] as? Bool {
                clearDeferredCalls.append((epoch: epoch, suppress: suppress))
                return nil
            }
            if body.contains("manabiCommitNativeChainedTurn") {
                return ["ok": true, "moved": true, "sectionIndex": 0, "pageIndex": 3, "totalPages": 8,
                        "liveNavHidden": true, "trackingSignature": "sig-0",
                        "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false]
            }
            return ["ok": true]
        }
        coordinator.handleMessage([
            "action": "stateReady", "enabled": true, "sectionIndex": 0, "pageIndex": 2, "totalPages": 8,
            "packageURL": context.packageURL, "presentationSignature": "light", "trackingSignature": "sig-0",
            "liveNavHidden": true, "themeBackground": "#ffffff", "reading": "ltr",
            "hasPrevSection": true, "hasNextSection": true, "hasHorizontalNestedScrollers": false,
        ], webView: web)

        let t0 = CACurrentMediaTime()
        let baseEpochMs = Date().timeIntervalSince1970 * 1000.0
        beginEligibleSlideTouch(tracker, coordinator, web, x: 300, y: 200, timeMs: 0, startUptime: t0)
        tracker.moveSyntheticTouchForTesting(x: 200, y: 200, timeMs: 16, nowUptime: t0 + 0.016)
        tracker.endSyntheticTouchForTesting(x: 80, y: 200, timeMs: 32, nowUptime: t0 + 0.032)
        tracker.reset()
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        // Touch 1 ends without a confirmed WebKit target, so the visible target stays on page 3.
        let t1 = t0 + 0.05
        let touch1UIKitEpoch = baseEpochMs + 200
        let touch1WebKitEpoch = touch1UIKitEpoch + 6
        tracker.beginSyntheticTouchForTesting(x: 300, y: 200, timeMs: 50, startUptime: t1, startEpochMs: touch1UIKitEpoch)
        tracker.endSyntheticTouchForTesting(x: 110, y: 200, timeMs: 70, nowUptime: t1 + 0.02)
        tracker.reset()
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 3)

        // Touch 2 is confirmed at a distinct x, then starts a 0ms chained drag (page 3 -> 4),
        // scheduling a pending clearDeferredSlideSwipe(maxTouchStartEpochMs: touch2Epoch, suppressActivePointer: true).
        let t2 = t1 + 0.05
        let touch2Epoch = baseEpochMs + 250
        tracker.beginSyntheticTouchForTesting(x: 260, y: 200, timeMs: 100, startUptime: t2, startEpochMs: touch2Epoch)
        sendSlideTouchTarget(coordinator, web, x: 260, y: 200, startEpochMs: touch2Epoch)
        tracker.moveSyntheticTouchForTesting(x: 220, y: 200, timeMs: 116, nowUptime: t2 + 0.016)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)

        // Delayed Touch 1 cannot change page 4 or replace Touch 2's newer deferred-swipe clear.
        sendSlideTouchTarget(coordinator, web, x: 300, y: 200, startEpochMs: touch1WebKitEpoch)
        XCTAssertEqual(coordinator.activeSessionTargetPageForTesting, 4)

        for _ in 0..<20 where clearDeferredCalls.isEmpty {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let finalCall = try XCTUnwrap(clearDeferredCalls.last)
        XCTAssertGreaterThanOrEqual(finalCall.epoch, touch2Epoch,
                                    "Delayed Touch 1 touchTarget must not downgrade Touch 2's pending maxTouchStartEpochMs")
        XCTAssertTrue(finalCall.suppress,
                      "Delayed Touch 1 touchTarget must preserve suppressActivePointer == true while Touch 2 is native-chained")
    }
#endif

    @MainActor
    func testEBookMarkReadControlHitTestsAsUIControlOverWKWebViewAndAbsorbsWhenBusy() {
        struct WebViewBackdrop: UIViewRepresentable {
            let webView: WKWebView
            func makeUIView(context: Context) -> WKWebView { webView }
            func updateUIView(_ uiView: WKWebView, context: Context) {}
        }

        struct HostOverlay: View {
            let webView: WKWebView
            let isRead: Bool
            let canUnmark: Bool
            let navigationHidden: Bool
            let isEnabled: Bool
            let absorbsTouches: Bool
            let onTap: () -> Void

            var body: some View {
                ZStack {
                    WebViewBackdrop(webView: webView)
                    VStack {
                        Spacer(minLength: 0)
                        EBookMarkReadControl(
                            isRead: isRead,
                            canUnmark: canUnmark,
                            navigationHidden: navigationHidden,
                            isEnabled: isEnabled,
                            absorbsTouches: absorbsTouches,
                            accessibilityLabel: isRead ? "Unmark Page as Read" : "Mark Read",
                            accessibilityValue: isRead ? "read" : (navigationHidden ? "navigation-hidden" : "navigation-visible"),
                            action: onTap
                        )
                        .frame(width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
                        .padding(.bottom, 27)
                    }
                    .ignoresSafeArea(.container, edges: .bottom)
                    .zIndex(2)
                }
            }
        }

        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { window.isHidden = true }
        let webView = WKWebView(frame: window.bounds)
        var tapCount = 0
        let hosting = UIHostingController(rootView: HostOverlay(
            webView: webView,
            isRead: false,
            canUnmark: false,
            navigationHidden: false,
            isEnabled: true,
            absorbsTouches: true,
            onTap: { tapCount += 1 }
        ))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        window.layoutIfNeeded()

        func assertStablePressSize(_ control: EBookMarkReadControlView, file: StaticString = #filePath, line: UInt = #line) {
            control.isHighlighted = true
            XCTAssertTrue(control.transform.isIdentity, "Pressing must preserve the control size", file: file, line: line)
            control.isHighlighted = false
            XCTAssertTrue(control.transform.isIdentity, "Releasing must preserve the control size", file: file, line: line)
        }

        let controlCenter = CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 27 - EBookMarkReadFace.controlSize / 2)

        // 1. Unread + nav visible: must hit EBookMarkReadControlView (UIControl), never WKWebView.
        let hitUnreadVisible = window.hitTest(controlCenter, with: nil)
        guard let control = hitUnreadVisible as? EBookMarkReadControlView else {
            return XCTFail("Expected EBookMarkReadControlView hit over WKWebView, got \(String(describing: hitUnreadVisible))")
        }
        XCTAssertTrue(control is UIControl)
        XCTAssertEqual(control.renderedNavigationHiddenForTesting, false)
        assertStablePressSize(control)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(tapCount, 1)
        XCTAssertTrue(control.accessibilityActivate())
        XCTAssertEqual(tapCount, 2)

        // 2. Unread + nav hidden: still hits UIControl even near lower edge (inside bottom safe area).
        hosting.rootView = HostOverlay(
            webView: webView,
            isRead: false,
            canUnmark: false,
            navigationHidden: true,
            isEnabled: true,
            absorbsTouches: true,
            onTap: { tapCount += 1 }
        )
        hosting.view.layoutIfNeeded()
        let lowerEdge = CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 27 - 5)
        let hitUnreadHidden = window.hitTest(lowerEdge, with: nil)
        XCTAssertTrue(hitUnreadHidden is EBookMarkReadControlView,
                      "Expected lower edge of shrunk unread Mark Read button to hit UIControl, got \(String(describing: hitUnreadHidden))")
        XCTAssertEqual((hitUnreadHidden as? EBookMarkReadControlView)?.renderedNavigationHiddenForTesting, true)

        // 3. Undo follows the same navigation-hidden size as the unread face.
        hosting.rootView = HostOverlay(
            webView: webView,
            isRead: true,
            canUnmark: true,
            navigationHidden: true,
            isEnabled: true,
            absorbsTouches: true,
            onTap: { tapCount += 1 }
        )
        hosting.view.layoutIfNeeded()
        guard let hitRead = window.hitTest(controlCenter, with: nil) as? EBookMarkReadControlView else {
            return XCTFail("Expected Undo to hit EBookMarkReadControlView")
        }
        XCTAssertFalse(hitRead.renderedNavigationHiddenForTesting)
        assertStablePressSize(hitRead)
        hitRead.sendActions(for: .touchUpInside)
        XCTAssertEqual(tapCount, 3)

        // 4. Visible + disabled (e.g. busy): must still absorb taps (never leak to WKWebView) without firing action.
        hosting.rootView = HostOverlay(
            webView: webView,
            isRead: false,
            canUnmark: false,
            navigationHidden: false,
            isEnabled: false,
            absorbsTouches: true,
            onTap: { tapCount += 1 }
        )
        hosting.view.layoutIfNeeded()
        let hitDisabledVisible = window.hitTest(controlCenter, with: nil) as? EBookMarkReadControlView
        XCTAssertNotNil(hitDisabledVisible, "Visible disabled Mark Read button must absorb touches instead of leaking to WKWebView")
        hitDisabledVisible?.sendActions(for: .touchUpInside)
        XCTAssertFalse(hitDisabledVisible?.accessibilityActivate() ?? true)
        XCTAssertEqual(tapCount, 3)

        // 5. Hidden (absorbsTouches == false): must pass through to WKWebView underneath.
        hosting.rootView = HostOverlay(
            webView: webView,
            isRead: false,
            canUnmark: false,
            navigationHidden: true,
            isEnabled: false,
            absorbsTouches: false,
            onTap: { tapCount += 1 }
        )
        hosting.view.layoutIfNeeded()
        let hitHidden = window.hitTest(controlCenter, with: nil)
        XCTAssertFalse(hitHidden is EBookMarkReadControlView,
                       "Hidden Mark Read button must pass touches through to WKWebView")
    }

    @MainActor
    func testSlideCoveredAndRetiredMarkReadControlRejectsQueuedActivation() {
        let control = EBookMarkReadControlView(frame: CGRect(x: 0, y: 0, width: 43, height: 43))
        var count = 0
        func update(covered: Bool) {
            control.update(
                isRead: false, canUnmark: false, navigationHidden: false, isCommandPending: false,
                animatesNavigationTransition: !covered, navigationTransitionDuration: 0.3,
                isEnabled: true, absorbsTouches: !covered, accessibilityLabel: "Mark Read",
                accessibilityValue: "", isDarkMode: false, onTap: { count += 1 }
            )
        }
        update(covered: false)
        XCTAssertTrue(control.isAccessibilityElement)
        XCTAssertTrue(control.accessibilityActivate())
        update(covered: true)
        XCTAssertFalse(control.isAccessibilityElement)
        XCTAssertFalse(control.accessibilityActivate())
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(count, 1)

        update(covered: false)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(count, 2)
        var revision = 1
        control.captureActivation = { startedAt in
            XCTAssertEqual(startedAt, 123)
            let original = revision
            return {
                guard original == revision else { return false }
                count += 1
                return true
            }
        }
        control.admitTouch(startedAt: 123)
        revision += 1
        update(covered: false)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(count, 2, "An identical unread face must not acquire a previous page's touch")
        control.admitTouch(startedAt: 123)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(count, 3)
        EBookMarkReadControl.dismantleUIView(control, coordinator: ())
        XCTAssertFalse(control.isAccessibilityElement)
        XCTAssertFalse(control.accessibilityActivate())
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(count, 3)
    }

    @MainActor
    func testEBookMarkReadIgnoresDelayedTouchFromBeforeSettlement() {
        let control = EBookMarkReadControlView(frame: CGRect(x: 0, y: 0, width: 43, height: 43))
        var taps = 0
        control.captureActivation = { startedAt in
            guard startedAt > 20 else { return nil }
            return { taps += 1; return true }
        }
        XCTAssertFalse(control.admitTouch(startedAt: 19))
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(taps, 0)
        XCTAssertTrue(control.admitTouch(startedAt: 21))
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(taps, 1)
    }

    @MainActor
    func testEBookMarkReadReleaseKeepsItsOriginalActivationAcrossViewUpdates() {
        let control = EBookMarkReadControlView(frame: CGRect(x: 0, y: 0, width: 43, height: 43))
        var actions = [Int]()
        func updateLegacyAction(_ id: Int) {
            control.update(
                isRead: false, canUnmark: false, navigationHidden: false, isCommandPending: false,
                animatesNavigationTransition: false, navigationTransitionDuration: 0.3,
                isEnabled: true, absorbsTouches: true, accessibilityLabel: "Mark Read",
                accessibilityValue: "", isDarkMode: false, onTap: { actions.append(id) }
            )
        }
        func installAction(_ id: Int) {
            control.captureActivation = { _ in
                return {
                    actions.append(id)
                    return true
                }
            }
        }

        updateLegacyAction(1)
        control.admitTouch(startedAt: 123)
        installAction(2)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [1], "Opting in mid-press cannot replace the legacy action")

        control.admitTouch(startedAt: 123)
        control.captureActivation = nil
        updateLegacyAction(3)
        control.sendActions(for: .touchUpInside)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [1, 2], "Opting out mid-press cannot replace or replay the captured action")
        XCTAssertTrue(control.accessibilityActivate())
        XCTAssertEqual(actions, [1, 2, 3])

        control.captureActivation = { _ in nil }
        control.admitTouch(startedAt: 123)
        control.captureActivation = nil
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [1, 2, 3], "A rejected press cannot fall back to a newer legacy action")

        installAction(4)
        control.admitTouch(startedAt: 123)
        control.sendActions(for: .touchCancel)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [1, 2, 3])
    }

    @MainActor
    func testOldReaderCannotRemoveItsReplacementSlideObservers() {
        let navigator = WebViewNavigator()
        let original = NSObject()
        let replacement = NSObject()
        navigator.observeEBookSlide(
            owner: original,
            activityChanged: { _ in XCTFail("Retired reader received activity") },
            highlightsRevealed: { _ in XCTFail("Retired reader received highlights") }
        )
        var activity: [Bool] = []
        var revealed: [Bool] = []
        navigator.observeEBookSlide(
            owner: replacement,
            activityChanged: { activity.append($0) },
            highlightsRevealed: { revealed.append($0.toHidden) }
        )
        navigator.removeEBookSlideObserver(owner: original)
        navigator.onEBookSlideTransitionActiveChanged?(true)
        navigator.onEBookSlideHighlightTransitionRevealed?(.init(fromHidden: false, toHidden: true))
        XCTAssertEqual(activity, [true])
        XCTAssertEqual(revealed, [true])
        navigator.removeEBookSlideObserver(owner: replacement)
        XCTAssertNil(navigator.onEBookSlideTransitionActiveChanged)
        XCTAssertNil(navigator.onEBookSlideHighlightTransitionRevealed)
    }

}
#endif
