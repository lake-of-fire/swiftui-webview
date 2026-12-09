import CoreGraphics
import XCTest
@testable import SwiftUIWebView

final class WebViewSlideSnapshotTests: XCTestCase {
    private func makeContext(
        packageURL: String = "ebook://book-1",
        sectionIndex: Int = 2,
        totalPages: Int = 6,
        presentationSignature: String = "light|beige|18px",
        viewportSize: CGSize = CGSize(width: 390, height: 844)
    ) -> EBookSlideSnapshotContext {
        EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSize: viewportSize
        )
    }

    func testRingBufferForwardAndBackwardPromotionAndNavHiddenRecapture() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx = makeContext(totalPages: 6) // readable pages: 1, 2, 3, 4

        XCTAssertTrue(buffer.store("p1-shown", for: .init(context: ctx, pageIndex: 1, capturedNavHidden: false), in: .prev))
        XCTAssertTrue(buffer.store("p2-shown", for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false), in: .current))
        XCTAssertTrue(buffer.store("p3-hidden", for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true), in: .next))

        // Forward turn 2 -> 3 with liveNavHidden == true:
        // next (p3-hidden) -> current (no recapture needed), current (p2-shown) -> prev, next cleared.
        let needsRecaptureForward = buffer.promoteAfterForwardTurn(context: ctx, newPage: 3, liveNavHidden: true)
        XCTAssertFalse(needsRecaptureForward)
        XCTAssertEqual(buffer.current?.image, "p3-hidden")
        XCTAssertEqual(buffer.current?.key.pageIndex, 3)
        XCTAssertEqual(buffer.prev?.image, "p2-shown")
        XCTAssertEqual(buffer.prev?.key.pageIndex, 2)
        XCTAssertNil(buffer.next)

        // Forward missing neighbor should only ask for p4 (navHidden = true) because p2 is already warm with navHidden = false.
        let missingAt3 = buffer.missingNeighborTargets(currentPage: 3, context: ctx)
        XCTAssertEqual(missingAt3, [.init(slot: .next, pageIndex: 4, simulatedNavHidden: true)])

        // Store p4-hidden, then turn backward 3 -> 2 while liveNavHidden unexpectedly remains true -> flags recapture!
        XCTAssertTrue(buffer.store("p4-hidden", for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true), in: .next))
        let needsRecaptureBackward = buffer.promoteAfterBackwardTurn(context: ctx, newPage: 2, liveNavHidden: true)
        XCTAssertTrue(needsRecaptureBackward)
        XCTAssertEqual(buffer.current?.image, "p2-shown")
        XCTAssertEqual(buffer.next?.image, "p3-hidden")
        XCTAssertNil(buffer.prev)

        // When liveNavHidden matches capturedNavHidden, matchingEntry returns entry; otherwise nil.
        XCTAssertNotNil(buffer.matchingEntry(in: .current, context: ctx, pageIndex: 2, requiredNavHidden: false))
        XCTAssertNil(buffer.matchingEntry(in: .current, context: ctx, pageIndex: 2, requiredNavHidden: true))
    }

    func testRingBufferClampsToReadablePagesAndRejectsSentinels() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        // totalPages = 4 => readable pages are 1 and 2 (0 and 3 are blank sentinel columns).
        let ctx = makeContext(totalPages: 4)
        XCTAssertFalse(EBookSlideSnapshotRingBuffer<String>.isValidReadablePage(0, totalPages: 4))
        XCTAssertTrue(EBookSlideSnapshotRingBuffer<String>.isValidReadablePage(1, totalPages: 4))
        XCTAssertTrue(EBookSlideSnapshotRingBuffer<String>.isValidReadablePage(2, totalPages: 4))
        XCTAssertFalse(EBookSlideSnapshotRingBuffer<String>.isValidReadablePage(3, totalPages: 4))
        XCTAssertFalse(EBookSlideSnapshotRingBuffer<String>.isValidReadablePage(1, totalPages: 2))

        XCTAssertFalse(buffer.store("sentinel-0", for: .init(context: ctx, pageIndex: 0, capturedNavHidden: false), in: .prev))
        XCTAssertFalse(buffer.store("sentinel-3", for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true), in: .next))
        XCTAssertNil(buffer.prev)
        XCTAssertNil(buffer.next)

        // On first page (1), only next (2) is eligible; never sentinel 0.
        XCTAssertEqual(
            buffer.missingNeighborTargets(currentPage: 1, context: ctx),
            [.init(slot: .next, pageIndex: 2, simulatedNavHidden: true)]
        )
        // On last page (2), only prev (1) is eligible; never sentinel 3.
        XCTAssertEqual(
            buffer.missingNeighborTargets(currentPage: 2, context: ctx),
            [.init(slot: .prev, pageIndex: 1, simulatedNavHidden: false)]
        )
        // Single-page chapter (totalPages = 3 => only page 1) has zero same-section neighbors.
        let singlePageCtx = makeContext(totalPages: 3)
        XCTAssertEqual(buffer.missingNeighborTargets(currentPage: 1, context: singlePageCtx), [])
    }

    func testRingBufferInvalidatesOnContextChangeAndPurgeAll() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let base = makeContext()
        XCTAssertTrue(buffer.store("p2", for: .init(context: base, pageIndex: 2, capturedNavHidden: false), in: .current))
        XCTAssertTrue(buffer.store("p3", for: .init(context: base, pageIndex: 3, capturedNavHidden: true), in: .next))

        // Theme/font signature change purges everything.
        buffer.invalidateIfContextChanged(makeContext(presentationSignature: "dark|black|20px"))
        XCTAssertNil(buffer.current)
        XCTAssertNil(buffer.next)

        // Viewport size change (> 0.1pt) purges everything.
        XCTAssertTrue(buffer.store("p2", for: .init(context: base, pageIndex: 2, capturedNavHidden: false), in: .current))
        buffer.invalidateIfContextChanged(makeContext(viewportSize: CGSize(width: 430, height: 932)))
        XCTAssertNil(buffer.current)

        // Section change and explicit purgeAll clear all slots.
        XCTAssertTrue(buffer.store("p2", for: .init(context: base, pageIndex: 2, capturedNavHidden: false), in: .current))
        buffer.invalidateIfContextChanged(makeContext(sectionIndex: 3))
        XCTAssertNil(buffer.current)

        XCTAssertTrue(buffer.store("p2", for: .init(context: base, pageIndex: 2, capturedNavHidden: false), in: .current))
        buffer.purgeAll()
        XCTAssertNil(buffer.prev)
        XCTAssertNil(buffer.current)
        XCTAssertNil(buffer.next)
    }

    func testRingBufferTrackingSignatureTriggersSoftReharvestWithoutPurgingLayoutFallback() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx = makeContext(totalPages: 6)
        XCTAssertTrue(buffer.store(
            "p2-v1",
            for: .init(context: ctx, pageIndex: 2, capturedNavHidden: false, trackingSignature: "v1"),
            in: .current
        ))
        XCTAssertTrue(buffer.store(
            "p3-v1",
            for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "v1"),
            in: .next
        ))

        // Same structural layout context + bumped trackingSignature:
        // exact match returns nil (so idle harvest refreshes both current & neighbors),
        // while same-layout fallback remains available for instant frame-0 drag.
        buffer.invalidateIfContextChanged(ctx)
        XCTAssertNil(buffer.matchingEntry(
            in: .current,
            context: ctx,
            pageIndex: 2,
            requiredNavHidden: false,
            requiredTrackingSignature: "v2"
        ))
        XCTAssertEqual(
            buffer.matchingEntry(in: .current, context: ctx, pageIndex: 2, requiredNavHidden: false)?.image,
            "p2-v1"
        )
        XCTAssertEqual(
            buffer.missingNeighborTargets(currentPage: 2, context: ctx, requiredTrackingSignature: "v2"),
            [
                .init(slot: .next, pageIndex: 3, simulatedNavHidden: true),
                .init(slot: .prev, pageIndex: 1, simulatedNavHidden: false),
            ]
        )
        XCTAssertEqual(
            buffer.missingNeighborTargets(currentPage: 2, context: ctx, requiredTrackingSignature: "v1"),
            [.init(slot: .prev, pageIndex: 1, simulatedNavHidden: false)]
        )
    }

    func testHarvestGateCancelsImmediatelyOnTouchBeganAndTracksPeekRestore() {
        var gate = EBookSlideHarvestGate()
        let token1 = gate.beginHarvest()
        XCTAssertTrue(gate.isHarvesting)
        XCTAssertTrue(gate.isCurrent(token1))
        XCTAssertFalse(gate.isPeekActive)

        // Touch before peek starts cancels without needing DOM restore.
        XCTAssertFalse(gate.cancelForTouchBegan())
        XCTAssertFalse(gate.isHarvesting)
        XCTAssertFalse(gate.isCurrent(token1))
        XCTAssertFalse(gate.markPeekEntered(for: token1))

        // Touch while peek is active returns true so coordinator runs endSilentSnapshotPeek.
        let token2 = gate.beginHarvest()
        XCTAssertTrue(gate.markPeekEntered(for: token2))
        XCTAssertTrue(gate.isPeekActive)
        XCTAssertTrue(gate.cancelForTouchBegan())
        XCTAssertFalse(gate.isHarvesting)
        XCTAssertFalse(gate.isCurrent(token2))
        XCTAssertTrue(gate.isPeekActive)

        gate.markPeekRestored()
        XCTAssertFalse(gate.isPeekActive)

        // Finishing an old token never clears a newer harvest.
        let token3 = gate.beginHarvest()
        gate.finishHarvest(for: token2)
        XCTAssertTrue(gate.isCurrent(token3))
        gate.finishHarvest(for: token3)
        XCTAssertFalse(gate.isHarvesting)
    }

    func testSlideGeometrySettleProgressAndVelocityParity() {
        // LTR forward slide moves current sheet left and reveals shadowed neighbor behind it with 35% parallax & 35% scrim.
        let ltrMid = EBookSlideGeometry.slideGeometry(value: 0.5, turn: 1, reading: .ltr, width: 400, paperLiftMax: 0.125)
        XCTAssertEqual(ltrMid.currentX, -200, accuracy: 0.001)
        XCTAssertEqual(ltrMid.neighborX, 70, accuracy: 0.001)
        XCTAssertEqual(ltrMid.currentShade, 0, accuracy: 0.001)
        XCTAssertEqual(ltrMid.neighborShade, 0.175, accuracy: 0.001)
        XCTAssertEqual(ltrMid.currentLift, 0.0625, accuracy: 0.001)
        XCTAssertEqual(ltrMid.neighborLift, 0, accuracy: 0.001)

        // RTL forward slide moves current sheet right.
        let rtlMid = EBookSlideGeometry.slideGeometry(value: 0.5, turn: 1, reading: .rtl, width: 400, paperLiftMax: 0.125)
        XCTAssertEqual(rtlMid.currentX, 200, accuracy: 0.001)
        XCTAssertEqual(rtlMid.neighborX, -70, accuracy: 0.001)

        // Backward slide keeps incoming sheet pure and applies both outgoing lift + under-sheet scrim to current sheet.
        let bwdMid = EBookSlideGeometry.slideGeometry(value: 0.5, turn: -1, reading: .rtl, width: 400, paperLiftMax: 0.125)
        XCTAssertEqual(bwdMid.currentX, -70, accuracy: 0.001)
        XCTAssertEqual(bwdMid.neighborX, 200, accuracy: 0.001)
        XCTAssertEqual(bwdMid.currentShade, 0.175, accuracy: 0.001)
        XCTAssertEqual(bwdMid.neighborShade, 0, accuracy: 0.001)
        XCTAssertEqual(bwdMid.currentLift, 0.0625, accuracy: 0.001)
        XCTAssertEqual(bwdMid.neighborLift, 0, accuracy: 0.001)

        // Rubber band offset grows monotonically and stays strictly bounded below 14% width.
        let rbSmall = abs(EBookSlideGeometry.edgeRubberBandOffset(value: 0.2, turn: -1, reading: .rtl, width: 400))
        let rbFull = abs(EBookSlideGeometry.edgeRubberBandOffset(value: 1.0, turn: -1, reading: .rtl, width: 400))
        XCTAssertGreaterThan(rbFull, rbSmall)
        XCTAssertLessThan(rbFull, 56.0)

        // Programmatic settle (velocity == nil) matches critically damped spring (omega=18, ~513ms full settle).
        let fullDuration = EBookSlideGeometry.settleDurationMs(start: 0, end: 1, velocity: 0)
        XCTAssertGreaterThanOrEqual(fullDuration, 505)
        XCTAssertLessThanOrEqual(fullDuration, 520)
        XCTAssertLessThan(EBookSlideGeometry.settleDurationMs(start: 0.9, end: 1, velocity: 0), fullDuration)
        let at93ms = EBookSlideGeometry.settleProgress(t: 93.0 / fullDuration, start: 0, end: 1, velocity: nil, duration: fullDuration)
        let at216ms = EBookSlideGeometry.settleProgress(t: 216.0 / fullDuration, start: 0, end: 1, velocity: nil, duration: fullDuration)
        XCTAssertEqual(at93ms, 0.5, accuracy: 0.015)
        XCTAssertEqual(at216ms, 0.9, accuracy: 0.015)

        // Pointer release settle is monotonic, overshoot-free, and continuous across velocity = 0.
        let cases: [(Double, Double, Double)] = [
            (0.15, 1.0, 0.003),
            (0.15, 1.0, 0.025),
            (0.6, 1.0, 0.0),
            (0.35, 0.0, -0.002),
            (0.4, 0.0, 0.0002),
        ]
        for (start, end, velocity) in cases {
            let duration = EBookSlideGeometry.settleDurationMs(start: start, end: end, velocity: velocity)
            var previous = start
            let increasing = end >= start
            for step in 1...20 {
                let value = EBookSlideGeometry.settleProgress(
                    t: Double(step) / 20.0,
                    start: start,
                    end: end,
                    velocity: velocity,
                    duration: duration
                )
                if increasing {
                    XCTAssertGreaterThanOrEqual(value, previous - 1e-12)
                    XCTAssertLessThanOrEqual(value, end + 1e-12)
                } else {
                    XCTAssertLessThanOrEqual(value, previous + 1e-12)
                    XCTAssertGreaterThanOrEqual(value, end - 1e-12)
                }
                previous = value
            }
        }
        let belowZero = EBookSlideGeometry.settleProgress(t: 0.25, start: 0.3, end: 1, velocity: -0.0001, duration: 480)
        let atZero = EBookSlideGeometry.settleProgress(t: 0.25, start: 0.3, end: 1, velocity: 0, duration: 480)
        let aboveZero = EBookSlideGeometry.settleProgress(t: 0.25, start: 0.3, end: 1, velocity: 0.0001, duration: 480)
        XCTAssertLessThan(abs(atZero - belowZero), 0.01)
        XCTAssertLessThan(abs(aboveZero - atZero), 0.01)

        // Release velocity rejects paused drags (> 90ms) and honors flick threshold.
        let samples = [
            EBookSlideGeometry.VelocitySample(signed: 0.05, timeMs: 100),
            EBookSlideGeometry.VelocitySample(signed: 0.20, timeMs: 150),
        ]
        let velocity = EBookSlideGeometry.releaseVelocity(samples: samples, releaseTimeMs: 160, direction: 1)
        XCTAssertEqual(velocity, 0.003, accuracy: 1e-6)
        XCTAssertTrue(EBookSlideGeometry.shouldCommitSlideDrag(progress: 0.12, velocity: velocity))
        XCTAssertEqual(EBookSlideGeometry.releaseVelocity(samples: samples, releaseTimeMs: 300, direction: 1), 0)
        XCTAssertFalse(EBookSlideGeometry.shouldCommitSlideDrag(progress: 0.12, velocity: 0))
        XCTAssertTrue(EBookSlideGeometry.shouldCommitSlideDrag(progress: 0.5, velocity: 0))

        // Edge shadow is hidden at endpoints and positioned along the leading edge of the top sheet mid-drag.
        let edgeHidden = EBookSlideGeometry.edgeShadowMetrics(
            pose: EBookSlideGeometry.slideGeometry(value: 0, turn: 1, reading: .rtl, width: 400),
            turn: 1,
            reading: .rtl,
            width: 400
        )
        XCTAssertFalse(edgeHidden.visible)
        let edgeRTL = EBookSlideGeometry.edgeShadowMetrics(pose: rtlMid, turn: 1, reading: .rtl, width: 400)
        XCTAssertTrue(edgeRTL.visible)
        XCTAssertTrue(edgeRTL.isLeftSide)
        XCTAssertEqual(edgeRTL.x, 200 - EBookSlideGeometry.edgeShadowWidth, accuracy: 0.001)
        XCTAssertEqual(edgeRTL.opacity, 1.0, accuracy: 0.001)
    }

    func testHarvestGateTryBeginRejectsOverlappingHarvestOrActivePeek() {
        var gate = EBookSlideHarvestGate()
        guard let first = gate.tryBeginHarvest() else {
            return XCTFail("Expected initial tryBeginHarvest to succeed")
        }
        XCTAssertTrue(gate.isCurrent(first))
        // Overlapping idle harvest while first is still running must be rejected instead of preempting it.
        XCTAssertNil(gate.tryBeginHarvest())
        XCTAssertTrue(gate.isCurrent(first))

        // Enter peek, cancel for invalidation leaving peek active until JS restores.
        XCTAssertTrue(gate.markPeekEntered(for: first))
        XCTAssertNil(gate.tryBeginHarvest())
        XCTAssertTrue(gate.cancelForInvalidation())
        XCTAssertFalse(gate.isHarvesting)
        XCTAssertTrue(gate.isPeekActive)
        XCTAssertNil(gate.tryBeginHarvest(), "Must not start new harvest while silent DOM peek restore is pending")

        gate.markPeekRestored()
        guard let second = gate.tryBeginHarvest() else {
            return XCTFail("Expected tryBeginHarvest to succeed after peek restore")
        }
        XCTAssertNotEqual(first, second)
        gate.finishHarvest(for: second)
        XCTAssertNotNil(gate.tryBeginHarvest())
    }

    func testRingBufferIsEmptyTracksStorageAndPurge() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        XCTAssertTrue(buffer.isEmpty)
        let context = makeContext()
        let key = EBookSlideSnapshotCacheKey(
            context: context,
            pageIndex: 1,
            capturedNavHidden: false,
            trackingSignature: "v1"
        )
        XCTAssertTrue(buffer.store("img", for: key, in: .current))
        XCTAssertFalse(buffer.isEmpty)
        buffer.purgeAll()
        XCTAssertTrue(buffer.isEmpty)
    }

    func testSlideCornerRadiiMappingClampingAndEdgeInsets() {
        let ltr = EBookSlideCornerRadii(
            topLeading: 55,
            topTrailing: 44,
            bottomLeading: 33,
            bottomTrailing: 22,
            isRightToLeft: false
        )
        XCTAssertFalse(ltr.isZero)
        XCTAssertEqual(ltr.topLeft, 55)
        XCTAssertEqual(ltr.topRight, 44)
        XCTAssertEqual(ltr.bottomLeft, 33)
        XCTAssertEqual(ltr.bottomRight, 22)
        XCTAssertEqual(ltr.verticalEdgeInsets(isLeftSide: true).top, 55)
        XCTAssertEqual(ltr.verticalEdgeInsets(isLeftSide: true).bottom, 33)
        XCTAssertEqual(ltr.verticalEdgeInsets(isLeftSide: false).top, 44)
        XCTAssertEqual(ltr.verticalEdgeInsets(isLeftSide: false).bottom, 22)

        let rtl = EBookSlideCornerRadii(
            topLeading: 55,
            topTrailing: 44,
            bottomLeading: 33,
            bottomTrailing: 22,
            isRightToLeft: true
        )
        XCTAssertEqual(rtl.topLeft, 44)
        XCTAssertEqual(rtl.topRight, 55)
        XCTAssertEqual(rtl.bottomLeft, 22)
        XCTAssertEqual(rtl.bottomRight, 33)

        let sanitized = EBookSlideCornerRadii(topLeft: -10, topRight: .nan, bottomLeft: .infinity, bottomRight: 0)
        XCTAssertTrue(sanitized.isZero)
        XCTAssertEqual(sanitized, .zero)
    }

    func testCrossPlatformSlideColorParsingAndPaperLiftStrength() {
        let srgb = EBookSlideGeometry.parseCSSColor("color(srgb 0.9686 0.9412 0.8471)")
        XCTAssertNotNil(srgb)
        XCTAssertEqual(srgb?.r ?? -1, 0.9686, accuracy: 0.002)
        XCTAssertEqual(srgb?.g ?? -1, 0.9412, accuracy: 0.002)
        XCTAssertEqual(srgb?.b ?? -1, 0.8471, accuracy: 0.002)
        XCTAssertEqual(srgb?.a ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(EBookSlideGeometry.paperLiftStrength(luma: srgb?.luma ?? 1), 0, accuracy: 1e-12)
        XCTAssertFalse(EBookSlideGeometry.isNearBlackPaper(luma: srgb?.luma ?? 1))

        let pureBlack = EBookSlideGeometry.parseCSSColor("#000000")
        XCTAssertNotNil(pureBlack)
        XCTAssertEqual(EBookSlideGeometry.paperLiftStrength(luma: pureBlack?.luma ?? 1), 0.125, accuracy: 1e-12)
        XCTAssertTrue(EBookSlideGeometry.isNearBlackPaper(luma: pureBlack?.luma ?? 1))

        let charcoal = EBookSlideGeometry.parseCSSColor("#1c1c1e")
        XCTAssertNotNil(charcoal)
        let charcoalLift = EBookSlideGeometry.paperLiftStrength(luma: charcoal?.luma ?? 1)
        XCTAssertGreaterThan(charcoalLift, 0.05)
        XCTAssertLessThan(charcoalLift, 0.125)
        XCTAssertFalse(EBookSlideGeometry.isNearBlackPaper(luma: charcoal?.luma ?? 1))

        let pureWhite = EBookSlideGeometry.parseCSSColor("#ffffff")
        XCTAssertEqual(EBookSlideGeometry.paperLiftStrength(luma: pureWhite?.luma ?? 0), 0, accuracy: 1e-12)

        XCTAssertNotNil(EBookSlideGeometry.parseCSSColor("color(srgb 0 0 0 / 1)"))
        XCTAssertNil(EBookSlideGeometry.parseCSSColor("color(srgb 1 1 1 / 0)"))
        XCTAssertNotNil(EBookSlideGeometry.parseCSSColor("color(display-p3 0.97 0.94 0.85)"))
        XCTAssertNil(EBookSlideGeometry.parseCSSColor("color(display-p3 0 0 0 / 0.005)"))
        XCTAssertNil(EBookSlideGeometry.parseCSSColor("rgba(0, 0, 0, 0)"))
        XCTAssertNil(EBookSlideGeometry.parseCSSColor("transparent"))
        XCTAssertNil(EBookSlideGeometry.parseCSSColor("#00000000"))
        XCTAssertNotNil(EBookSlideGeometry.parseCSSColor("#f7f0d8"))
    }

#if os(iOS)
    func testSlideColorParsingHandlesCSSColor4AndTransparent() {
        let srgb = UIColor.manabiSlideColor(fromCSS: "color(srgb 0.9686 0.9412 0.8471)")
        XCTAssertNotNil(srgb)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(srgb?.getRed(&r, green: &g, blue: &b, alpha: &a) == true)
        XCTAssertEqual(r, 0.9686, accuracy: 0.002)
        XCTAssertEqual(g, 0.9412, accuracy: 0.002)
        XCTAssertEqual(b, 0.8471, accuracy: 0.002)
        XCTAssertEqual(a, 1.0, accuracy: 0.001)

        let srgbAlpha = UIColor.manabiSlideColor(fromCSS: "color(srgb 0 0 0 / 1)")
        XCTAssertNotNil(srgbAlpha)
        XCTAssertNil(UIColor.manabiSlideColor(fromCSS: "color(srgb 1 1 1 / 0)"))
        XCTAssertNotNil(UIColor.manabiSlideColor(fromCSS: "color(display-p3 0.97 0.94 0.85)"))
        XCTAssertNil(UIColor.manabiSlideColor(fromCSS: "color(display-p3 0 0 0 / 0.005)"))
        XCTAssertNil(UIColor.manabiSlideColor(fromCSS: "rgba(0, 0, 0, 0)"))
        XCTAssertNil(UIColor.manabiSlideColor(fromCSS: "transparent"))
        XCTAssertNil(UIColor.manabiSlideColor(fromCSS: "#00000000"))
        XCTAssertNotNil(UIColor.manabiSlideColor(fromCSS: "#f7f0d8"))
    }

    @MainActor
    func testIOSSlideOverlayAppliesContainerCornerRadiiAndEdgeShadowInsets() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        overlay.layoutIfNeeded()

        let radii = EBookSlideCornerRadii(topLeft: 55, topRight: 55, bottomLeft: 47, bottomRight: 47)
        overlay.setExplicitContainerCornerRadii(radii)
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: nil,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0, a: 1),
            paperLiftMax: 0.125,
            isNearBlackPaper: true
        )
        if #available(iOS 26.0, *) {
            XCTAssertTrue(overlay.overSheetView.clipsToBounds)
            XCTAssertFalse(overlay.overSheetView.isOpaque)
            XCTAssertTrue(overlay.underSheetView.clipsToBounds)
            XCTAssertFalse(overlay.underSheetView.isOpaque)
        }
        // Edge shadow spans strictly between topLeft (55) and bottomLeft (47) corner curves.
        XCTAssertEqual(overlay.edgeShadowView.bounds.height, 844 - 55 - 47, accuracy: 0.01)
        XCTAssertEqual(overlay.edgeShadowView.center.y, 55 + (844 - 55 - 47) * 0.5, accuracy: 0.01)

        // Clearing back to .zero restores squared opaque sheets and full-height edge shadow.
        overlay.setExplicitContainerCornerRadii(.zero)
        if #available(iOS 26.0, *) {
            XCTAssertFalse(overlay.overSheetView.clipsToBounds)
            XCTAssertTrue(overlay.overSheetView.isOpaque)
        }
        XCTAssertEqual(overlay.edgeShadowView.bounds.height, 844, accuracy: 0.01)
    }
#elseif os(macOS)
    @MainActor
    func testMacOverlayCurtainOrientationAndLayerPose() throws {
        // Build a 100x100 NSImage with RED on the top half and BLUE on the bottom half (AppKit coords: y=0 is bottom).
        let size = NSSize(width: 100, height: 100)
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.red.setFill()
            NSRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.5).fill()
            NSColor.blue.setFill()
            NSRect(x: 0, y: rect.height * 0.5, width: rect.width, height: rect.height * 0.5).fill()
            return true
        }

        let overlay = SlideTransitionOverlayNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        overlay.layoutSubtreeIfNeeded()
        overlay.showCurtain(image)

        // Curtain must populate CALayer contents synchronously before CATransaction.flush().
        XCTAssertFalse(overlay.isHidden)
        XCTAssertFalse(overlay.curtainLayer.isHidden)
        XCTAssertNotNil(overlay.curtainLayer.contents)

        // Render overlay into a top-down RGBA bitmap and verify top=RED, bottom=BLUE (not upside down!).
        let w = 100, h = 100
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return XCTFail("Failed to create CGContext")
        }
        // CoreGraphics bitmap row 0 is at the top of the memory buffer when we flip the CTM so y=0 is top.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        let rootLayer = try XCTUnwrap(overlay.layer)
        rootLayer.render(in: ctx)

        let topIdx = (25 * w + 50) * 4
        let botIdx = (75 * w + 50) * 4
        XCTAssertGreaterThan(pixels[topIdx + 0], 200, "Top half should be RED (got R=\(pixels[topIdx]) G=\(pixels[topIdx+1]) B=\(pixels[topIdx+2]))")
        XCTAssertLessThan(pixels[topIdx + 2], 40, "Top half should not be BLUE")
        XCTAssertGreaterThan(pixels[botIdx + 2], 200, "Bottom half should be BLUE (got R=\(pixels[botIdx]) G=\(pixels[botIdx+1]) B=\(pixels[botIdx+2]))")
        XCTAssertLessThan(pixels[botIdx + 0], 40, "Bottom half should not be RED")

        // Verify forward RTL pose: 35% parallax, outgoing top lift, under-sheet 35% scrim.
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: image,
            neighborImage: image,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0, a: 1),
            paperLiftMax: 0.125,
            isNearBlackPaper: true
        )
        overlay.updatePose(progress: 0.5, direction: 1, reading: .rtl, kind: .sameSection)
        XCTAssertEqual(overlay.overSheetLayer.transform.m41, 50.0, accuracy: 0.01)
        XCTAssertEqual(overlay.underSheetLayer.transform.m41, -17.5, accuracy: 0.01)
        XCTAssertEqual(Double(overlay.overSheetLayer.liftLayer.opacity), 0.0625, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.overSheetLayer.shadeLayer.opacity), 0.0, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.underSheetLayer.liftLayer.opacity), 0.0, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.underSheetLayer.shadeLayer.opacity), 0.175, accuracy: 0.001)
        XCTAssertFalse(overlay.edgeShadowLayer.isHidden)
        XCTAssertEqual(overlay.edgeShadowLayer.transform.m41, 30.0, accuracy: 0.01)

        // Verify backward RTL pose: incoming top stays pure black; outgoing under sheet lifts + dims.
        overlay.beginSlide(
            direction: -1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: image,
            neighborImage: image,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0, a: 1),
            paperLiftMax: 0.125,
            isNearBlackPaper: true
        )
        overlay.updatePose(progress: 0.5, direction: -1, reading: .rtl, kind: .sameSection)
        XCTAssertEqual(overlay.underSheetLayer.transform.m41, -17.5, accuracy: 0.01)
        XCTAssertEqual(overlay.overSheetLayer.transform.m41, 50.0, accuracy: 0.01)
        XCTAssertEqual(Double(overlay.underSheetLayer.liftLayer.opacity), 0.0625, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.underSheetLayer.shadeLayer.opacity), 0.175, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.overSheetLayer.liftLayer.opacity), 0.0, accuracy: 0.001)
        XCTAssertEqual(Double(overlay.overSheetLayer.shadeLayer.opacity), 0.0, accuracy: 0.001)

        // Verify cross-chapter spinner z-order & theme-matched contrast on pure black vs light paper.
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .crossChapter,
            currentImage: image,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0, a: 1),
            paperLiftMax: 0.125,
            isNearBlackPaper: true
        )
        XCTAssertFalse(overlay.spinnerView.isHidden)
        XCTAssertGreaterThan(overlay.spinnerView.layer?.zPosition ?? 0, overlay.underSheetLayer.zPosition)
        XCTAssertLessThan(overlay.spinnerView.layer?.zPosition ?? 999, overlay.overSheetLayer.zPosition)
        XCTAssertEqual(overlay.spinnerView.appearance?.name, .darkAqua)

        overlay.beginSlide(
            direction: -1,
            reading: .rtl,
            kind: .crossChapter,
            currentImage: image,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0.0,
            isNearBlackPaper: false
        )
        XCTAssertGreaterThan(overlay.spinnerView.layer?.zPosition ?? 0, overlay.overSheetLayer.zPosition)
        XCTAssertLessThan(overlay.spinnerView.layer?.zPosition ?? 999, overlay.edgeShadowLayer.zPosition)
        XCTAssertEqual(overlay.spinnerView.appearance?.name, .aqua)

        // Verify hot-swapping neighbor image updates the correct sheet layer without clearing slide pose.
        overlay.beginSlide(
            direction: 1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: image,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0.0,
            isNearBlackPaper: false
        )
        XCTAssertTrue(overlay.underSheetLayer.imageLayer.isHidden)
        overlay.updateNeighborImage(image, direction: 1)
        XCTAssertFalse(overlay.underSheetLayer.imageLayer.isHidden)

        overlay.beginSlide(
            direction: -1,
            reading: .rtl,
            kind: .sameSection,
            currentImage: image,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0.0,
            isNearBlackPaper: false
        )
        XCTAssertTrue(overlay.overSheetLayer.imageLayer.isHidden)
        overlay.updateNeighborImage(image, direction: -1)
        XCTAssertFalse(overlay.overSheetLayer.imageLayer.isHidden)
    }
#endif

    @MainActor
    func testTransientHarvestPreflightFailureClassification() {
        for transient in [
            "busy",
            "loading",
            "pendingNavTransition",
            "navTransitionInFlight",
            "pendingTrackingRefresh",
            "hydrationInFlight",
            "unsettledMetrics",
            "noDocument",
        ] {
            XCTAssertTrue(
                EBookNativeSlideCoordinator.isTransientHarvestPreflightFailure(reason: transient),
                "Expected \(transient) to retry idle harvest"
            )
        }
        for nonTransient in [
            "closed",
            "noRenderer",
            "notSlidePaginated",
            "lookupPresented",
            "sidebarOpen",
            "endcapVisible",
            "selectionActive",
        ] {
            XCTAssertFalse(
                EBookNativeSlideCoordinator.isTransientHarvestPreflightFailure(reason: nonTransient),
                "Expected \(nonTransient) not to trigger retry loop"
            )
        }
    }
}
