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

final class WebViewSlideSnapshotTests: XCTestCase {
    func makeContext(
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

    func testHarvestCurtainRequiresCurrentVisitAndMarkerEvenWhenSlideCacheMatches() {
        let context = makeContext(totalPages: 12)
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        for hidden in [true, false] {
            func key(_ paint: String?) -> EBookSlideSnapshotCacheKey {
                .init(context: context, pageIndex: 4, capturedNavHidden: hidden,
                      trackingSignature: "stable", readProofToken: nil, stationaryPaint: paint)
            }
            XCTAssertTrue(buffer.store("preview", for: key(nil), anchorPage: hidden ? 3 : 5))
            XCTAssertNotNil(buffer.matchingEntry(forPage: 4, context: context,
                requiredNavHidden: hidden, requiredTrackingSignature: "stable"))
            XCTAssertNil(buffer.stationaryImage(for: key("1:0")))
            XCTAssertNil(buffer.stationaryImage(for: key(nil)))
            XCTAssertTrue(buffer.store("settled", for: key("1:0"), anchorPage: 4))
            XCTAssertEqual(buffer.stationaryImage(for: key("1:0")), "settled")
            XCTAssertNil(buffer.stationaryImage(for: key("1:1")), "Mark updated during capture")
            XCTAssertNil(buffer.stationaryImage(for: key("3:0")), "Back on the page after a round trip")
        }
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

    func testTrackingReuseKeepsExactImageAndNavigationVariantForProvenEntry() throws {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let context = makeContext(totalPages: 10)
        for page in 2...4 {
            XCTAssertTrue(buffer.store(
                "page-\(page)",
                for: .init(
                    context: context,
                    pageIndex: page,
                    capturedNavHidden: page != 2,
                    trackingSignature: page == 4 ? "older" : "v1",
                    readProofToken: page
                ),
                anchorPage: 2
            ))
        }
        let before = try XCTUnwrap(buffer.matchingEntry(forPage: 2, context: context))
        XCTAssertEqual(
            buffer.retainTrackingSnapshots(context: context, from: "v1", to: "v2", proofTokens: [2, 4]),
            [2]
        )
        let retained = try XCTUnwrap(buffer.matchingEntry(
            forPage: 2, context: context, requiredNavHidden: false, requiredTrackingSignature: "v2"
        ))
        XCTAssertEqual(retained.entryID, before.entryID)
        XCTAssertEqual(retained.image, before.image)
        XCTAssertNil(buffer.matchingEntry(
            forPage: 2, context: context, requiredNavHidden: true, requiredTrackingSignature: "v2"
        ))
        XCTAssertNil(buffer.matchingEntry(forPage: 3, context: context, requiredTrackingSignature: "v2"))
        XCTAssertNil(buffer.matchingEntry(forPage: 4, context: context, requiredTrackingSignature: "v2"))
        XCTAssertEqual(buffer.matchingEntry(forPage: 3, context: context)?.image, "page-3")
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

        // Committed turns carry visible motion through the longer settle.
        let fullDuration = EBookSlideGeometry.settleDurationMs(start: 0, end: 1)
        XCTAssertEqual(fullDuration, 594, accuracy: 1)
        XCTAssertEqual(EBookSlideGeometry.settleProgress(t: 134 / fullDuration, start: 0, end: 1), 0.5, accuracy: 0.015)
        XCTAssertEqual(EBookSlideGeometry.settleProgress(t: 307 / fullDuration, start: 0, end: 1), 0.9, accuracy: 0.015)
        XCTAssertEqual(EBookSlideGeometry.settleDurationMs(start: 0.25, end: 1, velocity: 0.004), 526, accuracy: 1)
        XCTAssertEqual(EBookSlideGeometry.settleDurationMs(start: 1, end: 0), 420, accuracy: 1)
        XCTAssertLessThan(EBookSlideGeometry.settleDurationMs(start: 0.9, end: 1), fullDuration)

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
        // Edge shadow spans the full sheet bounds (wrapping seamlessly around top/bottom corner curves)
        // and sits directly behind overSheetView and above underSheetView.
        XCTAssertEqual(overlay.edgeShadowView.bounds.size.width, 390, accuracy: 0.01)
        XCTAssertEqual(overlay.edgeShadowView.bounds.size.height, 844, accuracy: 0.01)
        XCTAssertEqual(overlay.edgeShadowView.center.x, 195, accuracy: 0.01)
        XCTAssertEqual(overlay.edgeShadowView.center.y, 422, accuracy: 0.01)
        let underIdx = overlay.subviews.firstIndex(of: overlay.underSheetView) ?? -1
        let shadowIdx = overlay.subviews.firstIndex(of: overlay.edgeShadowView) ?? -1
        let overIdx = overlay.subviews.firstIndex(of: overlay.overSheetView) ?? -1
        XCTAssertLessThan(underIdx, shadowIdx)
        XCTAssertLessThan(shadowIdx, overIdx)
        XCTAssertNotNil(overlay.edgeShadowView.layer.shadowPath)
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowPath?.boundingBox.height ?? 0, 844, accuracy: 0.5)
        // OLED pure-black paper uses the 1pt contour hairline rather than black drop shadow.
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowOpacity, 0, accuracy: 0.001)

        // Normal light paper activates the rounded-rect drop shadow wrapping around the corners.
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: nil,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        XCTAssertGreaterThan(overlay.edgeShadowView.layer.shadowOpacity, 0)
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowOffset.width, 4, accuracy: 0.01)

        // Clearing back to .zero restores squared opaque sheets and full-height rectangular shadow path.
        overlay.setExplicitContainerCornerRadii(.zero)
        if #available(iOS 26.0, *) {
            XCTAssertFalse(overlay.overSheetView.clipsToBounds)
            XCTAssertTrue(overlay.overSheetView.isOpaque)
        }
        XCTAssertEqual(overlay.edgeShadowView.bounds.height, 844, accuracy: 0.01)
        XCTAssertEqual(overlay.edgeShadowView.layer.shadowPath?.boundingBox.height ?? 0, 844, accuracy: 0.5)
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
            "paintInFlight",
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

    func testMultiPageWindowBufferingPrioritizesImmediateThenLookaheadAndSurvivesRapidTurns() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        // totalPages = 20 => readable pages 1...18.
        let ctx = makeContext(totalPages: 20)
        XCTAssertTrue(buffer.store("p3", for: .init(context: ctx, pageIndex: 3, capturedNavHidden: true, trackingSignature: "v1"), anchorPage: 3))

        // Forward priority order at page 3: +1 (4), -1 (2), +2..+8 (5..11), -2 (1).
        let forwardTargets = buffer.missingWindowTargets(
            currentPage: 3,
            context: ctx,
            preferredDirection: 1,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(forwardTargets, [
            .init(pageIndex: 4, simulatedNavHidden: true, isImmediateNeighbor: true),
            .init(pageIndex: 2, simulatedNavHidden: false, isImmediateNeighbor: true),
            .init(pageIndex: 5, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 6, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 7, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 8, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 9, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 10, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 11, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 1, simulatedNavHidden: false, isImmediateNeighbor: false),
        ])

        for target in forwardTargets {
            XCTAssertTrue(buffer.store(
                "p\(target.pageIndex)",
                for: .init(
                    context: ctx,
                    pageIndex: target.pageIndex,
                    capturedNavHidden: target.simulatedNavHidden,
                    trackingSignature: "v1"
                ),
                anchorPage: 3
            ))
        }
        XCTAssertEqual(buffer.cachedPageCount, 11)
        XCTAssertTrue(buffer.missingWindowTargets(currentPage: 3, context: ctx, preferredDirection: 1, requiredTrackingSignature: "v1").isEmpty)

        // Near-window display preparation radius returns only ±2 pages (1...5).
        let nearPages = buffer.entriesWithin(radius: EBookSlideSnapshotRingBuffer<String>.displayPreparationRadius, of: 3, context: ctx)
            .map(\.key.pageIndex)
        XCTAssertEqual(nearPages, [1, 2, 3, 4, 5])

        // Rapid forward turns 3 -> 4 -> ... -> 11 all hit pre-buffered snapshots without a single miss!
        _ = buffer.promoteToPage(4, context: ctx, liveNavHidden: true, preferredDirection: 1)
        XCTAssertEqual(buffer.current?.image, "p4")
        for bufferedPage in 5...11 {
            XCTAssertEqual(buffer.matchingEntry(forPage: bufferedPage, context: ctx)?.image, "p\(bufferedPage)")
        }
        // Page 1 is now distance -3 (outside forward window [-2...+8]) so it is evicted to bound memory.
        XCTAssertNil(buffer.matchingEntry(forPage: 1, context: ctx))
        XCTAssertEqual(buffer.matchingEntry(forPage: 2, context: ctx)?.image, "p2")

        // Next forward harvest at page 4 prioritizes truly missing +8 (page 12) ahead of
        // page 3 (-1), which already has a valid same-layout snapshot and only needs a navHidden refresh.
        let missingAt4 = buffer.missingWindowTargets(
            currentPage: 4,
            context: ctx,
            preferredDirection: 1,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(missingAt4, [
            .init(pageIndex: 12, simulatedNavHidden: true, isImmediateNeighbor: false),
            .init(pageIndex: 3, simulatedNavHidden: false, isImmediateNeighbor: true),
        ])

        // When trackingSignature bumps to "v2" while page 12 is still absent, immediate stale neighbors
        // (+1=5, -1=3) refresh ahead of absent far lookahead (+8=12) and stale lookahead (6..11, 2),
        // while stale cached snapshots remain usable as frame-0 layout fallbacks.
        XCTAssertEqual(buffer.matchingEntry(forPage: 5, context: ctx)?.image, "p5")
        let missingAfterTrackingBump = buffer.missingWindowTargets(
            currentPage: 4,
            context: ctx,
            preferredDirection: 1,
            requiredTrackingSignature: "v2"
        )
        XCTAssertEqual(missingAfterTrackingBump.map(\.pageIndex), [5, 3, 12, 6, 7, 8, 9, 10, 11, 2])

        // Reversing direction biases the window backward: [-8...+2], prioritizing absent pages ahead of
        // navHidden-only refreshes.
        _ = buffer.promoteToPage(5, context: ctx, liveNavHidden: false, preferredDirection: -1)
        let backwardTargets = buffer.missingWindowTargets(
            currentPage: 5,
            context: ctx,
            preferredDirection: -1,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(backwardTargets, [
            .init(pageIndex: 1, simulatedNavHidden: false, isImmediateNeighbor: false),
            .init(pageIndex: 4, simulatedNavHidden: false, isImmediateNeighbor: true),
            .init(pageIndex: 3, simulatedNavHidden: false, isImmediateNeighbor: false),
        ])
    }

    @MainActor
    func testRapidHarvestCadenceActivatesAfterARepeatAndExpiresOnPauseOrReversal() {
        var cadence = EBookNativeSlideCoordinator.HarvestTurnCadence()
        XCTAssertNil(cadence.rapidDirection(at: 9.0))

        cadence.record(direction: 1, at: 10.0)
        XCTAssertNil(cadence.rapidDirection(at: 10.1))
        cadence.record(direction: 1, at: 10.7)
        XCTAssertEqual(cadence.rapidDirection(at: 10.8), 1)
        XCTAssertNil(cadence.rapidDirection(at: 11.6))

        cadence.record(direction: 1, at: 12.3)
        XCTAssertNil(cadence.rapidDirection(at: 12.3))
        cadence.record(direction: 1, at: 12.7)
        XCTAssertEqual(cadence.rapidDirection(at: 12.8), 1)

        cadence.record(direction: -1, at: 12.9)
        XCTAssertNil(cadence.rapidDirection(at: 13.0))
        cadence.record(direction: -1, at: 13.2)
        XCTAssertEqual(cadence.rapidDirection(at: 13.3), -1)
    }

    func testRapidHarvestRefillsNearPagesAheadOfReverseChromeAcrossRepeatedTurns() {
        for direction in [1, -1] {
            var buffer = EBookSlideSnapshotRingBuffer<Int>()
            let context = makeContext(totalPages: 32)
            let liveNavHidden = direction > 0
            func store(_ page: Int, at anchor: Int, tracking: String = "v1") {
                XCTAssertTrue(buffer.store(
                    page,
                    for: .init(
                        context: context,
                        pageIndex: page,
                        capturedNavHidden: liveNavHidden,
                        trackingSignature: tracking
                    ),
                    anchorPage: anchor
                ))
            }
            func rapidTargets(at page: Int, liveNavHidden: Bool) -> [Int] {
                let missing = buffer.missingWindowTargets(
                    currentPage: page,
                    context: context,
                    preferredDirection: direction,
                    requiredTrackingSignature: "v1"
                )
                return buffer.rapidHarvestBatch(
                    from: missing,
                    currentPage: page,
                    context: context,
                    liveNavHidden: liveNavHidden,
                    requiredTrackingSignature: "v1",
                    direction: direction
                ).map(\.pageIndex)
            }

            let startingPage = 10
            store(startingPage, at: startingPage)
            store(startingPage - direction, at: startingPage)
            XCTAssertTrue(rapidTargets(at: startingPage, liveNavHidden: liveNavHidden).isEmpty)
            store(startingPage + direction, at: startingPage)
            store(startingPage - direction, at: startingPage, tracking: "stale")
            XCTAssertTrue(rapidTargets(at: startingPage, liveNavHidden: liveNavHidden).isEmpty)
            store(startingPage - direction, at: startingPage)
            XCTAssertTrue(rapidTargets(at: startingPage, liveNavHidden: !liveNavHidden).isEmpty)

            for turn in 0...3 {
                let page = startingPage + turn * direction
                _ = buffer.promoteToPage(page, context: context, liveNavHidden: liveNavHidden, preferredDirection: direction)
                let next = buffer.matchingEntry(
                    forPage: page + direction,
                    context: context,
                    requiredNavHidden: liveNavHidden,
                    requiredTrackingSignature: "v1"
                )
                XCTAssertNotNil(next)
                let targets = rapidTargets(at: page, liveNavHidden: liveNavHidden)
                XCTAssertEqual(targets, turn == 0 ? [page + 2 * direction, page + 3 * direction] : [page + 3 * direction])
                for target in targets {
                    store(target, at: page)
                }
                XCTAssertTrue(rapidTargets(at: page, liveNavHidden: liveNavHidden).isEmpty)
                XCTAssertEqual(buffer.matchingEntry(forPage: page + direction, context: context)?.entryID, next?.entryID)
            }
        }
    }

    func testReplaceImageIfExactKeyMatchesSwapsOnlyExactCachedKey() {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx = makeContext(totalPages: 10)
        let key = EBookSlideSnapshotCacheKey(
            context: ctx,
            pageIndex: 4,
            capturedNavHidden: true,
            trackingSignature: "sig-1"
        )
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches("decoded-p4", for: key))

        XCTAssertTrue(buffer.store("raw-p4", for: key, anchorPage: 3))
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches(
            "wrong-nav",
            for: .init(context: ctx, pageIndex: 4, capturedNavHidden: false, trackingSignature: "sig-1")
        ))
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches(
            "wrong-sig",
            for: .init(context: ctx, pageIndex: 4, capturedNavHidden: true, trackingSignature: "sig-2")
        ))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "raw-p4")

        XCTAssertTrue(buffer.replaceImageIfExactKeyMatches("decoded-p4", for: key))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "decoded-p4")

        buffer.purgeAll()
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches("decoded-p4-late", for: key))
        XCTAssertNil(buffer.matchingEntry(forPage: 4, context: ctx))
    }

    func testReplaceImageIfExactKeyMatchesRejectsStaleEntryIDAfterPurgeAndOverwrite() throws {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx = makeContext(totalPages: 10)
        let key = EBookSlideSnapshotCacheKey(
            context: ctx,
            pageIndex: 4,
            capturedNavHidden: true,
            trackingSignature: "sig-1"
        )

        XCTAssertTrue(buffer.store("raw-p4-v1", for: key, anchorPage: 3))
        let firstEntryID = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.entryID, firstEntryID)

        XCTAssertTrue(buffer.replaceImageIfExactKeyMatches("decoded-p4-v1", for: key, expectedEntryID: firstEntryID))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "decoded-p4-v1")
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.entryID, firstEntryID)

        // Purge and re-store the exact same key; monotonic entryID must reject the pre-purge decode.
        buffer.purgeAll()
        XCTAssertTrue(buffer.store("raw-p4-v2", for: key, anchorPage: 3))
        let secondEntryID = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertGreaterThan(secondEntryID, firstEntryID)
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches("stale-decoded-v1", for: key, expectedEntryID: firstEntryID))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "raw-p4-v2")
        XCTAssertTrue(buffer.replaceImageIfExactKeyMatches("decoded-p4-v2", for: key, expectedEntryID: secondEntryID))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "decoded-p4-v2")

        // In-place overwrite without purge also bumps entryID and rejects stale decode from v2.
        XCTAssertTrue(buffer.store("raw-p4-v3", for: key, anchorPage: 3))
        let thirdEntryID = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertGreaterThan(thirdEntryID, secondEntryID)
        XCTAssertFalse(buffer.replaceImageIfExactKeyMatches("stale-decoded-v2", for: key, expectedEntryID: secondEntryID))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "raw-p4-v3")
        XCTAssertTrue(buffer.replaceImageIfExactKeyMatches("decoded-p4-v3", for: key, expectedEntryID: thirdEntryID))
        XCTAssertEqual(buffer.matchingEntry(forPage: 4, context: ctx)?.image, "decoded-p4-v3")
    }

    func testIntraChapterJumpEvictsOutOfWindowPagesInRingBufferAndPruneToWindow() throws {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        // totalPages = 40 => readable pages 1...38.
        let ctx = makeContext(totalPages: 40)
        var initialEntryIDs: [UInt64] = []
        for page in 1...6 {
            XCTAssertTrue(buffer.store(
                "p\(page)",
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 3),
                anchorPage: 3
            ))
            initialEntryIDs.append(try XCTUnwrap(buffer.lastStoredEntryID))
        }
        XCTAssertEqual(buffer.cachedPageCount, 6)

        // Intra-chapter jump to page 25 via pruneToWindow must evict all far-away pages
        // and return their entryIDs for background display-preparation cancellation.
        let evictedIDs = buffer.pruneToWindow(around: 25, context: ctx, preferredDirection: 1)
        XCTAssertEqual(Set(evictedIDs), Set(initialEntryIDs))
        XCTAssertEqual(buffer.cachedPageCount, 0)

        // Storing around page 20, then jumping directly to page 35 via store(..., anchorPage: 35),
        // must also evict the old window so cachedPageCount stays bounded.
        for page in 18...23 {
            XCTAssertTrue(buffer.store(
                "p\(page)",
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: true),
                anchorPage: 20
            ))
        }
        XCTAssertEqual(buffer.cachedPageCount, 6)

        XCTAssertTrue(buffer.store(
            "p35",
            for: .init(context: ctx, pageIndex: 35, capturedNavHidden: false),
            anchorPage: 35
        ))
        XCTAssertEqual(buffer.cachedPageCount, 1)
        XCTAssertEqual(buffer.current?.image, "p35")
        XCTAssertNil(buffer.matchingEntry(forPage: 20, context: ctx))
    }

    func testDirectionalRadiiAndStreakPreservesWarmForwardPagesOnSingleBackwardGlance() {
        // Verify pure directionalRadii helper preserves the exact 10-neighbor memory budget in every state.
        let fullForward = EBookSlideSnapshotRingBuffer<String>.directionalRadii(preferredDirection: 1, streak: 2)
        XCTAssertEqual(fullForward.backward, 2)
        XCTAssertEqual(fullForward.forward, 8)
        XCTAssertEqual(fullForward.backward + fullForward.forward, 10)

        let glanceBackward = EBookSlideSnapshotRingBuffer<String>.directionalRadii(preferredDirection: -1, streak: 1)
        XCTAssertEqual(glanceBackward.backward, 4)
        XCTAssertEqual(glanceBackward.forward, 6)
        XCTAssertEqual(glanceBackward.backward + glanceBackward.forward, 10)

        let fullBackward = EBookSlideSnapshotRingBuffer<String>.directionalRadii(preferredDirection: -1, streak: 2)
        XCTAssertEqual(fullBackward.backward, 8)
        XCTAssertEqual(fullBackward.forward, 2)
        XCTAssertEqual(fullBackward.backward + fullBackward.forward, 10)

        let glanceForward = EBookSlideSnapshotRingBuffer<String>.directionalRadii(preferredDirection: 1, streak: 1)
        XCTAssertEqual(glanceForward.backward, 6)
        XCTAssertEqual(glanceForward.forward, 4)
        XCTAssertEqual(glanceForward.backward + glanceForward.forward, 10)

        // Warm a full forward window around page 10 (pages 8...18 => -2...+8).
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx = makeContext(totalPages: 30)
        for page in 8...18 {
            XCTAssertTrue(buffer.store(
                "p\(page)",
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: page > 10, trackingSignature: "v1"),
                anchorPage: 10
            ))
        }
        XCTAssertEqual(buffer.cachedPageCount, 11)

        // Single backward glance to page 9 (direction = -1, streak = 1 => [-4...+6], i.e. 5...15):
        // Keeps already-warm forward pages 12...15 (+3...+6) while trimming only 16...18.
        _ = buffer.promoteToPage(9, context: ctx, liveNavHidden: false, preferredDirection: -1, directionStreak: 1)
        for kept in 8...15 {
            XCTAssertNotNil(buffer.matchingEntry(forPage: kept, context: ctx), "Expected page \(kept) preserved on single backward glance")
        }
        for evicted in 16...18 {
            XCTAssertNil(buffer.matchingEntry(forPage: evicted, context: ctx))
        }
        let missingAfterGlance = buffer.missingWindowTargets(
            currentPage: 9,
            context: ctx,
            preferredDirection: -1,
            directionStreak: 1,
            requiredTrackingSignature: "v1"
        )
        // Truly absent backward lookahead (7, 6, 5) prioritized ahead of navHidden-only refresh for page 10 (+1).
        XCTAssertEqual(missingAfterGlance.map(\.pageIndex), [7, 6, 5, 10])

        // Second consecutive backward swipe to page 8 (direction = -1, streak = 2 => [-8...+2], i.e. 1...10):
        // Flips fully to 8 backward / 2 forward, evicting 11...15 and targeting 7...1 ahead of navHidden-only 9, 10.
        _ = buffer.promoteToPage(8, context: ctx, liveNavHidden: false, preferredDirection: -1, directionStreak: 2)
        for kept in 8...10 {
            XCTAssertNotNil(buffer.matchingEntry(forPage: kept, context: ctx))
        }
        for evicted in 11...15 {
            XCTAssertNil(buffer.matchingEntry(forPage: evicted, context: ctx))
        }
        let missingAfterFullBackward = buffer.missingWindowTargets(
            currentPage: 8,
            context: ctx,
            preferredDirection: -1,
            directionStreak: 2,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(missingAfterFullBackward.map(\.pageIndex), [7, 6, 5, 4, 3, 2, 1, 9, 10])

        // Populate backward window 1...10, then take one forward step to page 9 (direction = 1, streak = 1 => [-6...+4], i.e. 3...13):
        // Preserves backward pages 3...8 while trimming only 1...2, and targets absent +2...+4 (11...13) ahead of navHidden-only 10.
        for page in 1...7 {
            XCTAssertTrue(buffer.store(
                "p\(page)",
                for: .init(context: ctx, pageIndex: page, capturedNavHidden: false, trackingSignature: "v1"),
                anchorPage: 8
            ))
        }
        _ = buffer.promoteToPage(9, context: ctx, liveNavHidden: true, preferredDirection: 1, directionStreak: 1)
        for kept in 3...10 {
            XCTAssertNotNil(buffer.matchingEntry(forPage: kept, context: ctx))
        }
        XCTAssertNil(buffer.matchingEntry(forPage: 1, context: ctx))
        XCTAssertNil(buffer.matchingEntry(forPage: 2, context: ctx))
        let missingAfterForwardReturn = buffer.missingWindowTargets(
            currentPage: 9,
            context: ctx,
            preferredDirection: 1,
            directionStreak: 1,
            requiredTrackingSignature: "v1"
        )
        XCTAssertEqual(missingAfterForwardReturn.map(\.pageIndex), [11, 12, 13, 10])

        // Second consecutive forward step to page 10 (direction = 1, streak = 2 => [-2...+8], i.e. 8...18):
        _ = buffer.promoteToPage(10, context: ctx, liveNavHidden: true, preferredDirection: 1, directionStreak: 2)
        for evicted in 3...7 {
            XCTAssertNil(buffer.matchingEntry(forPage: evicted, context: ctx))
        }
        XCTAssertNotNil(buffer.matchingEntry(forPage: 8, context: ctx))
        XCTAssertNotNil(buffer.matchingEntry(forPage: 9, context: ctx))
        XCTAssertNotNil(buffer.matchingEntry(forPage: 10, context: ctx))
    }

    func testRingBufferTracksEvictedEntryIDsOnOverwriteIntraChapterJumpContextChangeAndPromote() throws {
        var buffer = EBookSlideSnapshotRingBuffer<String>()
        let ctx1 = makeContext(sectionIndex: 0, totalPages: 40)
        let ctx2 = makeContext(sectionIndex: 1, totalPages: 40)

        // 1. In-place overwrite records the replaced entryID.
        XCTAssertTrue(buffer.store("p5-v1", for: .init(context: ctx1, pageIndex: 5, capturedNavHidden: true), anchorPage: 5))
        let p5v1 = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertEqual(buffer.lastEvictedEntryIDs, [])

        XCTAssertTrue(buffer.store("p5-v2", for: .init(context: ctx1, pageIndex: 5, capturedNavHidden: false), anchorPage: 5))
        let p5v2 = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertEqual(buffer.lastEvictedEntryIDs, [p5v1])

        // 2. Intra-chapter jump via store(..., anchorPage:) records all evicted out-of-window entryIDs.
        XCTAssertTrue(buffer.store("p6", for: .init(context: ctx1, pageIndex: 6, capturedNavHidden: true), anchorPage: 5))
        let p6 = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertTrue(buffer.store("p30", for: .init(context: ctx1, pageIndex: 30, capturedNavHidden: true), anchorPage: 30))
        let p30 = try XCTUnwrap(buffer.lastStoredEntryID)
        XCTAssertEqual(Set(buffer.lastEvictedEntryIDs), Set([p5v2, p6]))

        // 3. promoteToPage records evicted entryIDs.
        XCTAssertTrue(buffer.store("p28", for: .init(context: ctx1, pageIndex: 28, capturedNavHidden: false), anchorPage: 30))
        let p28 = try XCTUnwrap(buffer.lastStoredEntryID)
        _ = buffer.promoteToPage(31, context: ctx1, liveNavHidden: true, preferredDirection: 1, directionStreak: 2)
        XCTAssertEqual(buffer.lastEvictedEntryIDs, [p28])

        // 4. Context change during store or pruneToWindow reports previously cached entryIDs as evicted.
        let contextEvicted = buffer.pruneToWindow(around: 2, context: ctx2, preferredDirection: 1)
        XCTAssertEqual(contextEvicted, [p30])
        XCTAssertEqual(buffer.lastEvictedEntryIDs, [p30])
    }

    @MainActor
    func testCoverLockDirectionForCurrentPageHandlesRubberBandAndBothSlideDirections() {
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: -1, kind: .rubberBand),
            -1,
            "Rubber-band always places currentImage on overSheet regardless of direction"
        )
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: 1, kind: .rubberBand),
            -1
        )
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: 1, kind: .sameSection),
            -1
        )
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: -1, kind: .sameSection),
            1
        )
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: 1, kind: .crossChapter),
            -1
        )
        XCTAssertEqual(
            EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: -1, kind: .crossChapter),
            1
        )

#if os(iOS)
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        let currentImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        overlay.beginSlide(
            direction: -1,
            reading: .ltr,
            kind: .rubberBand,
            currentImage: currentImage,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.lockCommittedCover(
            direction: EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: -1, kind: .rubberBand)
        )
        XCTAssertFalse(overlay.overSheetView.isHidden, "Rubber-band cover lock must keep currentImage overSheetView visible")
        XCTAssertTrue(overlay.underSheetView.isHidden, "Rubber-band cover lock must hide blank underSheetView")
#elseif os(macOS)
        let overlay = SlideTransitionOverlayNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let currentImage = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        overlay.beginSlide(
            direction: -1,
            reading: .ltr,
            kind: .rubberBand,
            currentImage: currentImage,
            neighborImage: nil,
            paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.lockCommittedCover(
            direction: EBookNativeSlideCoordinator.coverLockDirectionForCurrentPage(direction: -1, kind: .rubberBand)
        )
        XCTAssertFalse(overlay.overSheetLayer.isHidden, "Rubber-band cover lock must keep currentImage overSheetLayer visible")
        XCTAssertTrue(overlay.underSheetLayer.isHidden, "Rubber-band cover lock must hide blank underSheetLayer")
#endif
    }

    @MainActor
    func testChainedInitialFlickRejectsReversedVelocityDespiteDistanceFallback() {
        // M4: A reversed flick (negative velocity with >= 2 samples) must NOT commit
        // via the abs(dx) >= 20 distance fallback.
        XCTAssertFalse(
            EBookNativeSlideCoordinator.shouldCommitChainedInitialFlick(
                kind: .sameSection,
                progress: 0.12,
                velocity: -0.002,
                absDeltaX: 48,
                velocitySampleCount: 3
            )
        )
        XCTAssertFalse(
            EBookNativeSlideCoordinator.shouldCommitChainedInitialFlick(
                kind: .sameSection,
                progress: 0.12,
                velocity: -0.0002,
                absDeltaX: 48,
                velocitySampleCount: 2
            )
        )
        // Forward or single-sample fast flicks >= 20pt still commit.
        XCTAssertTrue(
            EBookNativeSlideCoordinator.shouldCommitChainedInitialFlick(
                kind: .sameSection,
                progress: 0.10,
                velocity: 0.0002,
                absDeltaX: 24,
                velocitySampleCount: 2
            )
        )
        XCTAssertTrue(
            EBookNativeSlideCoordinator.shouldCommitChainedInitialFlick(
                kind: .sameSection,
                progress: 0.06,
                velocity: 0,
                absDeltaX: 22,
                velocitySampleCount: 1
            )
        )
        // Rubber-band never commits regardless of progress or velocity.
        XCTAssertFalse(
            EBookNativeSlideCoordinator.shouldCommitChainedInitialFlick(
                kind: .rubberBand,
                progress: 0.85,
                velocity: 0.01,
                absDeltaX: 120,
                velocitySampleCount: 3
            )
        )
    }

#if os(iOS)
    final class StubZoomScrollView: UIScrollView {
        var snapshotViewOverride: ((Bool) -> UIView?)?

        override func snapshotView(afterScreenUpdates afterUpdates: Bool) -> UIView? {
            if let snapshotViewOverride { return snapshotViewOverride(afterUpdates) }
            return super.snapshotView(afterScreenUpdates: afterUpdates)
        }

        var stubZoomScale: CGFloat = 1.0
        override var zoomScale: CGFloat {
            get { stubZoomScale }
            set { stubZoomScale = newValue }
        }
    }

    final class SlideTestWebView: EnhancedWKWebView {
        private var stubScrollView: StubZoomScrollView?
        var snapshotViewOverride: ((Bool) -> UIView?)?
        var evaluatedJavaScripts: [String] = []

        override func evaluateJavaScript(
            _ javaScriptString: String,
            completionHandler: ((Any?, (any Error)?) -> Void)? = nil
        ) {
            evaluatedJavaScripts.append(javaScriptString)
            super.evaluateJavaScript(javaScriptString, completionHandler: completionHandler)
        }

        override func snapshotView(afterScreenUpdates afterUpdates: Bool) -> UIView? {
            if let snapshotViewOverride { return snapshotViewOverride(afterUpdates) }
            return super.snapshotView(afterScreenUpdates: afterUpdates)
        }

        func setStubZoomScale(_ scale: CGFloat?) {
            if let scale {
                let sv = stubScrollView ?? StubZoomScrollView()
                sv.stubZoomScale = scale
                stubScrollView = sv
            } else {
                stubScrollView = nil
            }
        }

        override var scrollView: UIScrollView {
            stubScrollView ?? super.scrollView
        }
    }

    final class SlideTouchTargetMessageProbe: NSObject, WKScriptMessageHandler {
        var receive: ((WKScriptMessage) -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            receive?(message)
        }
    }

    @MainActor
    final class MockSlideHost: EBookNativeSlideHost {
        let slideWebView: SlideTestWebView
        var webView: EnhancedWKWebView { slideWebView }
        var isWebViewUnloaded: Bool = false
        var hasSnapshotOverlay: Bool = false
        var enablesImmediateNativeIdleTouchSlide: Bool = false
        var isWebTextSelectionActiveForSlide: Bool = false
        var isNativeLookupPresentedForSlide: Bool = false
        var shouldSuppressSideButtonPageTurnForLookup: Bool = false
        var slideChromeLabels: EBookSlideChromeLabels?
        var slideTransitionActiveEvents: [Bool] = []
        var cancelLookupCount: Int = 0

        init(frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 844)) {
            let configuration = WKWebViewConfiguration()
            configuration.processPool = webViewProcessPool
            slideWebView = SlideTestWebView(frame: frame, configuration: configuration)
        }

        func cancelNativeLookupForSlidePageTurn() {
            cancelLookupCount += 1
        }

        var onSlideTransitionActiveChanged: ((Bool) -> Void)?
        var slideHighlightTransitionEvents: [EBookSlideHighlightRevealTransition] = []
        var orderedSlideCallbacks: [String] = []
        func notifySlideTransitionActiveChanged(_ isActive: Bool) {
            slideTransitionActiveEvents.append(isActive)
            orderedSlideCallbacks.append("active:\(isActive)")
            onSlideTransitionActiveChanged?(isActive)
        }

        func notifySlideHighlightTransitionRevealed(_ transition: EBookSlideHighlightRevealTransition) {
            slideHighlightTransitionEvents.append(transition)
            orderedSlideCallbacks.append("highlight:\(transition.fromHidden)->\(transition.toHidden)")
        }

        var returnRealDisplayLink = false
        func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink? {
            returnRealDisplayLink ? CADisplayLink(target: target, selector: selector) : nil
        }
    }

    @MainActor
    func sendSlideTouchTarget(
        _ coordinator: EBookNativeSlideCoordinator,
        _ webView: EnhancedWKWebView,
        x: CGFloat,
        y: CGFloat,
        startEpochMs: Double,
        allowLeft: Bool = true,
        allowRight: Bool = true
    ) {
        coordinator.handleMessage([
            "action": "touchTarget",
            "x": Double(x),
            "y": Double(y),
            "startEpochMs": startEpochMs,
            "allowLeft": allowLeft,
            "allowRight": allowRight,
        ], webView: webView)
    }

    // Synthetic gestures and coordinator overrides are only available in Debug.
#if DEBUG
    @MainActor
    func beginEligibleSlideTouch(
        _ tracker: PassiveSlideTouchTrackerGestureRecognizer,
        _ coordinator: EBookNativeSlideCoordinator,
        _ webView: EnhancedWKWebView,
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        startUptime: CFTimeInterval
    ) {
        tracker.beginSyntheticTouchForTesting(x: x, y: y, timeMs: timeMs, startUptime: startUptime)
        sendSlideTouchTarget(coordinator, webView, x: x, y: y, startEpochMs: tracker.touchStartEpochMs)
    }
#endif

    func makeTestImage(color: UIColor = .systemBlue) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
    }

#endif
}
