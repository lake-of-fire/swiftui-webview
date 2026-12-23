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
    private final class StubZoomScrollView: UIScrollView {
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

    private final class SlideTestWebView: EnhancedWKWebView {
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

    private final class SlideTouchTargetMessageProbe: NSObject, WKScriptMessageHandler {
        var receive: ((WKScriptMessage) -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            receive?(message)
        }
    }

    @MainActor
    private final class MockSlideHost: EBookNativeSlideHost {
        let slideWebView: SlideTestWebView
        var webView: EnhancedWKWebView { slideWebView }
        var isWebViewUnloaded: Bool = false
        var hasSnapshotOverlay: Bool = false
        var enablesImmediateNativeIdleTouchSlide: Bool = false
        var isWebTextSelectionActiveForSlide: Bool = false
        var isNativeLookupPresentedForSlide: Bool = false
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
    private func sendSlideTouchTarget(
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
    private func beginEligibleSlideTouch(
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

    private func makeTestImage(color: UIColor = .systemBlue) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
    }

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

    private enum ChapterFollowUp {
        case uninterrupted, beforeReply, afterReply, nativeSwipe, delayedDestinationFlick, timeout, earlyPublication
        case background, hide, disappear
    }

    @MainActor
    private func exerciseChapterOverlap(_ followUp: ChapterFollowUp) async throws {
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
    private func checkDeferredCurrentInvalidation(samePageCommit: Bool) {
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
    private final class RecordingSlideOverlay: EBookSlideOverlayControlling {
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
#endif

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

    private func unreadSlideChrome(liveNavigationHidden: Bool? = false) -> EBookSlideChromeLabels {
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
    private func checkRapidReversalPaint(drag: Bool, staleTracking: Bool) async throws {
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
    private func checkDelayedLiveJump(chain: Bool) async throws {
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
    private func checkQuickReverseRelease(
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
    private final class FrameProbe: NSObject {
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
    private enum UndoRetirement { case beforeCommit, beforeReverse, duringReverse }

    @MainActor
    private func checkReverseUndo(changedTracking: Bool, retirement: UndoRetirement = .duringReverse,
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

    private enum DeferredCommitOwner { case native, jsWithCover, jsAfterCover }
    private enum HeldDrag { case confirmed, missingTarget, replaced, revoked }

    @MainActor
    func testHeldDragDuringNativeReplyRequiresTheSameConfirmedContactAtReplay() async throws {
        for drag in [HeldDrag.confirmed, .missingTarget, .replaced, .revoked] {
            try await exerciseDeferredFlick(beforeReply: true, landedPage: 3, held: drag)
        }
    }

    @MainActor
    private func exerciseDeferredFlick(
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
    private func exerciseRapidFiveSwipeBurst(heldDrags: Bool) async throws {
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
    private func checkInterruptedHarvestDrag(direction: Int, cached: Bool) async throws {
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
    private func exerciseRejectedOverlappedCommit(name: String, receipt: [String: Any]?) async throws {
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
    private func exerciseUncachedDrags(direction: Int, stallLastPreview: Bool = false) async throws {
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
#endif
}
