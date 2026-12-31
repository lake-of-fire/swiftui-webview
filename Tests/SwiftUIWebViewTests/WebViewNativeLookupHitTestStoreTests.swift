import XCTest
#if os(macOS)
import AppKit
#endif
#if os(iOS) || os(macOS)
import WebKit
#endif
@testable import SwiftUIWebView

@MainActor
final class WebViewNativeLookupHitTestStoreTests: XCTestCase {
#if os(macOS)
    func testMacHostPassesPointerEventsToWebKitAndRecognizesSegmentClicks() throws {
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let originalRecognizers = webView.gestureRecognizers
        let host = WebViewHostNSView(webView: webView)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        defer { host.teardownNativeLookupHitTest(); window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        let store = WebViewNativeLookupHitTestStore()
        host.setNativeLookupHitTestStore(store)
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "visible-word",
                rects: [CGRect(x: 8, y: 8, width: 30, height: 24)]
            )
        ])
        XCTAssertEqual(host.frame.size, CGSize(width: 320, height: 480))
        XCTAssertEqual(webView.frame.size, host.frame.size)
        XCTAssertTrue(store.containsClaimableTarget(at: CGPoint(x: 16, y: 16)))
        // WebKit receives raw pointer events, including drags on text. The
        // recognizer attached to WebKit owns the native lookup interaction.
        let overlay = try XCTUnwrap(host.subviews.last)
        XCTAssertNil(overlay.hitTest(CGPoint(x: 16, y: 16)))
        let segmentPoint = host.convert(CGPoint(x: 16, y: 16), to: host.superview)
        let segmentHit = try XCTUnwrap(host.hitTest(segmentPoint))
        XCTAssertTrue(segmentHit === webView || segmentHit.isDescendant(of: webView))
        let addedClicks = webView.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
            .filter { click in !originalRecognizers.contains { $0 === click } }
        XCTAssertEqual(addedClicks.count, 1)
        let click = try XCTUnwrap(addedClicks.first)
        XCTAssertFalse(click.delaysPrimaryMouseButtonEvents)
        XCTAssertEqual(click.numberOfClicksRequired, 1)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: host.convert(CGPoint(x: 16, y: 16), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let location = overlay.convert(event.locationInWindow, from: nil)
        XCTAssertEqual(location, CGPoint(x: 16, y: 16))
        XCTAssertEqual(store.hitTarget(at: location, in: overlay.bounds.size)?.elementID, "visible-word")
        click.mouseDown(with: event)
        XCTAssertEqual(store.activeNativeTouchElementID, "visible-word")

        let blankPoint = host.convert(CGPoint(x: 200, y: 300), to: host.superview)
        let blankHit = host.hitTest(blankPoint)
        XCTAssertTrue(
            blankHit === webView || blankHit?.isDescendant(of: webView) == true,
            "A blank click must reach WebKit instead of the native segment overlay"
        )
        host.cancelNativeLookupForSlidePageTurn()
        XCTAssertNil(store.activeNativeTouchElementID)
        let hitAfterCancellation = try XCTUnwrap(host.hitTest(blankPoint))
        XCTAssertTrue(hitAfterCancellation === webView || hitAfterCancellation.isDescendant(of: webView))
    }
#endif

    func testActiveTextSelectionPassesNativeLookupTouchesThrough() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit = false
        store.onHit = { _ in dispatchedHit = true }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])

        store.updateWebTextSelection(active: true)

        XCTAssertTrue(store.hasActiveWebTextSelection)
        XCTAssertFalse(store.handleTap(at: CGPoint(x: 10, y: 10)))
        XCTAssertFalse(dispatchedHit)
    }

    func testCollapsedTextSelectionImmediatelyRestoresNativeLookupTouches() {
        let store = WebViewNativeLookupHitTestStore()
        store.updateWebTextSelection(active: true)

        store.updateWebTextSelection(active: false)

        XCTAssertFalse(store.hasActiveWebTextSelection)
    }

    func testNavigationResetClearsTextSelection() {
        let store = WebViewNativeLookupHitTestStore()
        store.updateWebTextSelection(active: true)

        store.removeAllTargets()

        XCTAssertFalse(store.hasActiveWebTextSelection)
    }

    func testActiveTextSelectionProtectsLookupFromBlankTap() {
        let store = WebViewNativeLookupHitTestStore()
        var closeCount = 0
        store.onActiveLookupBlankTap = { closeCount += 1 }
        store.updateWebTextSelection(active: true)

        store.closeActiveLookupFromBlankTap()
        XCTAssertEqual(closeCount, 0)

        store.updateWebTextSelection(active: false)
        store.closeActiveLookupFromBlankTap()
        XCTAssertEqual(closeCount, 1)
    }

    func testActiveTargetMatcherCanRejectTheSameSectionLocalIDFromAnotherDocument() {
        let store = WebViewNativeLookupHitTestStore()
        let firstDocumentURL = URL(string: "ebook://book/chapter-1.xhtml")!
        let secondDocumentURL = URL(string: "ebook://book/chapter-2.xhtml")!
        let firstTarget = WebViewNativeLookupHitTarget(
            elementID: "shared-section-local-id",
            rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
            documentURL: firstDocumentURL
        )
        let secondTarget = WebViewNativeLookupHitTarget(
            elementID: "shared-section-local-id",
            rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
            documentURL: secondDocumentURL
        )
        store.activeLookupElementID = { "shared-section-local-id" }
        store.activeElementID = "shared-section-local-id"
        store.activeLookupTargetMatches = { target in
            target.documentURL == firstDocumentURL
        }

        XCTAssertTrue(store.matchesActiveLookupTarget(firstTarget))
        XCTAssertFalse(store.matchesActiveLookupTarget(secondTarget))
    }

    func testNewDocumentTouchStopsMomentumBeforeCapturingTheTapGeneration() {
        @MainActor final class Coast: WebViewLookupSelectionDragDelegate {
            var advancing = true
            func stopSelectionMomentum() { advancing = false }
            func beginSelectionDrag(at origin: CGPoint, initialTranslation: CGSize, timestamp: TimeInterval) -> Bool { false }
            func moveSelectionDrag(by translation: CGSize, timestamp: TimeInterval) {}
            func finishSelectionDrag(cancelled: Bool, timestamp: TimeInterval) {}
        }
        let store = WebViewNativeLookupHitTestStore()
        let coast = Coast()
        store.selectionDragDelegate = coast
        store.isLookupPresented = { true }
        let id = UUID()
        store.activeLookupInteractionID = { coast.advancing ? UUID() : id }
        XCTAssertNil(store.lookupDismissalInteractionID(startY: 820, windowBottom: 844, bottomInset: 34))
        XCTAssertTrue(coast.advancing)
        let tap = store.lookupDismissalInteractionID(startY: 120, windowBottom: 844, bottomInset: 34)
        XCTAssertEqual(tap, id)
        XCTAssertTrue(store.isActiveLookupInteractionCurrent(tap))
    }

    func testHomeIndicatorSwipeCannotAcquireLookupDismissalAtTouchDown() {
        let store = WebViewNativeLookupHitTestStore()
        let id = UUID()
        store.isLookupPresented = { true }
        store.activeLookupInteractionID = { id }
        for (bottom, inset): (CGFloat, CGFloat) in [(844, 34), (390, 21), (1024, 20)] {
            let edge = bottom - inset
            XCTAssertNil(store.lookupDismissalInteractionID(startY: bottom - 1, windowBottom: bottom, bottomInset: inset))
            XCTAssertNil(store.lookupDismissalInteractionID(startY: edge, windowBottom: bottom, bottomInset: inset))
            XCTAssertEqual(store.lookupDismissalInteractionID(startY: edge - 1, windowBottom: bottom, bottomInset: inset), id)
        }
        XCTAssertEqual(store.lookupDismissalInteractionID(startY: 667, windowBottom: 668, bottomInset: 0), id)
        store.updateWebTextSelection(active: true)
        XCTAssertNil(store.lookupDismissalInteractionID(startY: 200, windowBottom: 844, bottomInset: 34))
    }

    func testOutsideDragDismissesOnceAtThresholdAndSuppressesPaginationUntilRelease() {
        let store = WebViewNativeLookupHitTestStore()
        let id = UUID()
        var closes = 0
        var suppressionEvents = 0
        store.isLookupPresented = { true }
        store.activeLookupInteractionID = { id }
        store.onActiveLookupBlankTap = { closes += 1 }
        store.onLookupDismissedForPaginationSuppression = { suppressionEvents += 1 }
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 0, interactionID: id))
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 5.9, interactionID: id))
        XCTAssertEqual(closes, 0)
        XCTAssertTrue(store.beginLookupDismissalDrag(distance: 6, interactionID: id))
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 24, interactionID: id))
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(suppressionEvents, 1)
        store.isLookupPresented = { false }
        XCTAssertTrue(store.isLookupDismissalPaginationSuppressed)
        XCTAssertTrue(store.shouldSuppressSideButtonPageTurnForNativeLookup)
        store.endLookupDismissalDrag()
        store.endLookupDismissalDrag()
        XCTAssertEqual(suppressionEvents, 2)
        XCTAssertTrue(store.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertEqual(closes, 1)
    }

    func testOutsideDragRequiresOriginalPresentationWithoutSelectionEvenInArticleMode() {
        let store = WebViewNativeLookupHitTestStore()
        let id = UUID()
        store.activeLookupInteractionID = { id }
        var closes = 0
        store.onActiveLookupBlankTap = { closes += 1 }
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 8, interactionID: id))
        store.isLookupPresented = { true }
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 8, interactionID: UUID()))
        store.updateWebTextSelection(active: true)
        XCTAssertFalse(store.beginLookupDismissalDrag(distance: 8, interactionID: id))
        store.updateWebTextSelection(active: false)
        XCTAssertEqual(closes, 0)
        // Article mode has no native hit targets. Dismissal belongs to the popover itself.
        store.isEnabled = false
        XCTAssertTrue(store.beginLookupDismissalDrag(distance: 8, interactionID: id))
        XCTAssertEqual(closes, 1)
        store.endLookupDismissalDrag()
    }

    func testBlankTapDismissesOnlyAnActiveLookupWithoutTextSelection() {
        let store = WebViewNativeLookupHitTestStore()
        var closeCount = 0
        store.activeLookupElementID = { nil }
        store.onActiveLookupBlankTap = { closeCount += 1 }

        XCTAssertFalse(store.closeActiveLookupFromBlankTapIfNeeded())
        XCTAssertFalse(store.shouldSuppressUnhandledTapForNativeLookup)

        store.activeLookupElementID = { "segment" }
        XCTAssertTrue(store.closeActiveLookupFromBlankTapIfNeeded())
        XCTAssertEqual(closeCount, 1)
        XCTAssertTrue(
            store.shouldSuppressUnhandledTapForNativeLookup,
            "Dismissing an active lookup via blank tap must suppress the paired unhandled tap from also toggling navigation chrome"
        )

        store.updateWebTextSelection(active: true)
        XCTAssertFalse(store.closeActiveLookupFromBlankTapIfNeeded())
        XCTAssertEqual(closeCount, 1)
    }

    @MainActor
    func testLookupPresentedWithoutElementIDAndActiveTargetDismissalSuppressPagination() {
        let store = WebViewNativeLookupHitTestStore()
        var closeCount = 0
        var activeTargetDismissCount = 0
        var jsSuppressCount = 0
        store.activeLookupElementID = { nil }
        store.isLookupPresented = { true }
        store.onActiveLookupBlankTap = { closeCount += 1 }
        store.onActiveTargetTouchDown = { _ in activeTargetDismissCount += 1 }
        store.onLookupDismissedForPaginationSuppression = { jsSuppressCount += 1 }

        XCTAssertTrue(store.hasActiveLookupForInteraction)
        XCTAssertTrue(store.shouldSuppressSideButtonPageTurnForNativeLookup)
        XCTAssertTrue(store.closeActiveLookupFromBlankTapIfNeeded())
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(jsSuppressCount, 1)

        // Even after lookup reports dismissed, cooldown keeps suppression active.
        store.isLookupPresented = { false }
        XCTAssertFalse(store.hasActiveLookupForInteraction)
        XCTAssertTrue(store.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertTrue(store.shouldSuppressSideButtonPageTurnForNativeLookup)

        let freshStore = WebViewNativeLookupHitTestStore()
        var freshTargetDismissCount = 0
        var freshSuppressCount = 0
        freshStore.onActiveTargetTouchDown = { _ in freshTargetDismissCount += 1 }
        freshStore.onLookupDismissedForPaginationSuppression = { freshSuppressCount += 1 }
        let target = WebViewNativeLookupHitTarget(
            elementID: "word-1",
            rects: [CGRect(x: 10, y: 20, width: 40, height: 20)]
        )
        freshStore.dismissActiveLookupFromActiveTargetTap(target)
        XCTAssertEqual(freshTargetDismissCount, 1)
        XCTAssertEqual(freshSuppressCount, 1)
        XCTAssertTrue(freshStore.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertTrue(freshStore.shouldSuppressSideButtonPageTurnForNativeLookup)

        let touchstartStore = WebViewNativeLookupHitTestStore()
        var touchstartSuppressCount = 0
        touchstartStore.onLookupDismissedForPaginationSuppression = { touchstartSuppressCount += 1 }
        touchstartStore.suppressPaginationAfterLookupDismissal()
        XCTAssertEqual(touchstartSuppressCount, 1)
        XCTAssertTrue(touchstartStore.shouldSuppressSideButtonPageTurnForNativeLookup)
    }

    func testLookupInteractionOwnershipRejectsAReplacedLookup() {
        let store = WebViewNativeLookupHitTestStore()
        let firstLookupID = UUID()
        let replacementLookupID = UUID()
        var activeLookupID: UUID? = firstLookupID
        store.activeLookupInteractionID = { activeLookupID }

        let capturedLookupID = store.captureActiveLookupInteractionID()
        XCTAssertTrue(store.isActiveLookupInteractionCurrent(capturedLookupID))

        activeLookupID = replacementLookupID

        XCTAssertFalse(store.isActiveLookupInteractionCurrent(capturedLookupID))
        XCTAssertTrue(store.isActiveLookupInteractionCurrent(replacementLookupID))
    }

    func testLookupInteractionOwnershipRejectsAnOpenAndCloseABASequence() {
        let store = WebViewNativeLookupHitTestStore()
        var interactionGenerationID: UUID? = UUID()
        store.activeLookupInteractionID = { interactionGenerationID }

        let capturedGenerationID = store.captureActiveLookupInteractionID()
        XCTAssertTrue(store.isActiveLookupInteractionCurrent(capturedGenerationID))

        interactionGenerationID = UUID() // A newer lookup opens.
        interactionGenerationID = UUID() // The newer lookup closes before this touch ends.

        XCTAssertFalse(store.isActiveLookupInteractionCurrent(capturedGenerationID))
    }

    func testLookupInteractionOwnershipAllowsUnchangedLookupAndLegacyClients() {
        let store = WebViewNativeLookupHitTestStore()
        let lookupID = UUID()
        store.activeLookupInteractionID = { lookupID }

        XCTAssertTrue(store.isActiveLookupInteractionCurrent(lookupID))
        XCTAssertFalse(store.isActiveLookupInteractionCurrent(nil))

        store.activeLookupInteractionID = nil

        XCTAssertTrue(store.isActiveLookupInteractionCurrent(nil))
    }

    func testHitCarriesExactPublicationIdentityAndReplacementInvalidatesIt() throws {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit: WebViewNativeLookupHit?
        store.onHit = { dispatchedHit = $0 }
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 10
        )

        XCTAssertTrue(store.handleTap(at: CGPoint(x: 10, y: 10)))
        let publicationID = try XCTUnwrap(dispatchedHit?.nativeLookupPublicationID)
        XCTAssertTrue(store.isPublicationCurrent(publicationID))

        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 11
        )

        XCTAssertFalse(store.isPublicationCurrent(publicationID))
    }

    func testDirectTapHonorsDisabledNativeLookupHitTesting() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit = false
        store.onHit = { _ in dispatchedHit = true }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        store.isEnabled = false

        XCTAssertFalse(store.handleTap(at: CGPoint(x: 10, y: 10)))
        XCTAssertFalse(dispatchedHit)
    }

    func testCapturedTapRejectsAReplacedPublicationAndDisabledLegacyTarget() throws {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedElementIDs = [String]()
        store.onHit = { dispatchedElementIDs.append($0.elementID) }
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 10
        )
        let staleTarget = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 10, y: 10)))

        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 11
        )

        XCTAssertFalse(store.handleTap(on: staleTarget, at: CGPoint(x: 10, y: 10)))
        XCTAssertTrue(dispatchedElementIDs.isEmpty)

        let legacyTarget = WebViewNativeLookupHitTarget(
            elementID: "legacy",
            rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
        )
        store.isEnabled = false

        XCTAssertFalse(store.handleTap(on: legacyTarget, at: CGPoint(x: 10, y: 10)))
        XCTAssertTrue(dispatchedElementIDs.isEmpty)
    }

    func testCapturedTapRebasesChildFrameCoordinatesFromTheOverlayWindowOrigin() throws {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit: WebViewNativeLookupHit?
        store.onHit = { dispatchedHit = $0 }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "child-segment",
                rects: [CGRect(x: 30, y: 40, width: 20, height: 20)],
                coordinateOriginInWindow: CGPoint(x: 100, y: 200),
                nativeLookupFrameKey: "child-frame"
            )
        ])
        let overlayWindowOrigin = CGPoint(x: 120, y: 230)
        let target = try XCTUnwrap(
            store.hitTarget(
                at: CGPoint(x: 10, y: 10),
                in: CGSize(width: 320, height: 480),
                coordinateViewWindowOrigin: overlayWindowOrigin
            )
        )

        XCTAssertTrue(
            store.handleTap(
                on: target,
                at: CGPoint(x: 12, y: 14),
                in: CGSize(width: 320, height: 480),
                coordinateViewWindowOrigin: overlayWindowOrigin
            )
        )
        XCTAssertEqual(dispatchedHit?.debugHitTestPoint, CGPoint(x: 32, y: 44))
        XCTAssertEqual(dispatchedHit?.debugHitTestRebaseX, 20)
        XCTAssertEqual(dispatchedHit?.debugHitTestRebaseY, 30)
    }

    func testCapturedNativeTouchRequiresTheExactPublicationAndLookupGeneration() throws {
        let store = WebViewNativeLookupHitTestStore()
        var lookupInteractionID: UUID? = UUID()
        store.activeLookupInteractionID = { lookupInteractionID }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                nativeLookupFrameKey: "frame"
            )
        ])
        let target = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 10, y: 10)))
        let capturedLookupInteractionID = store.captureActiveLookupInteractionID()
        store.beginNativeTouchStream(on: target)

        XCTAssertTrue(
            store.isCapturedNativeTouchCurrent(
                target,
                lookupInteractionID: capturedLookupInteractionID
            )
        )

        store.isEnabled = false
        XCTAssertFalse(
            store.isCapturedNativeTouchCurrent(
                target,
                lookupInteractionID: capturedLookupInteractionID
            )
        )
        store.isEnabled = true

        lookupInteractionID = UUID()
        XCTAssertFalse(
            store.isCapturedNativeTouchCurrent(
                target,
                lookupInteractionID: capturedLookupInteractionID
            )
        )

        lookupInteractionID = capturedLookupInteractionID
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame"
        )
        XCTAssertFalse(
            store.isCapturedNativeTouchCurrent(
                target,
                lookupInteractionID: capturedLookupInteractionID
            )
        )
    }

    func testUnrelatedFrameReplacementPreservesHitPublicationIdentity() throws {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit: WebViewNativeLookupHit?
        store.onHit = { dispatchedHit = $0 }
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "source",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "source-frame"
                )
            ],
            replacingNativeLookupFrameKey: "source-frame",
            publicationSequence: 10
        )
        XCTAssertTrue(store.handleTap(at: CGPoint(x: 10, y: 10)))
        let publicationID = try XCTUnwrap(dispatchedHit?.nativeLookupPublicationID)

        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "destination",
                    rects: [CGRect(x: 40, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "destination-frame"
                )
            ],
            replacingNativeLookupFrameKey: "destination-frame",
            publicationSequence: 11
        )

        XCTAssertTrue(store.isPublicationCurrent(publicationID))
    }

    func testStalePublishedTargetCannotRebindTouchToMatchingReplacement() throws {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 10
        )
        let staleTarget = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 10, y: 10)))

        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 11
        )
        store.beginNativeTouchStream(on: staleTarget)

        XCTAssertFalse(store.isActiveNativeTouchPublicationCurrent)
    }

#if DEBUG
    func testTargetPublicationProbeDoesNotNotifyForRedundantEmptyClear() {
        let store = WebViewNativeLookupHitTestStore()
        var notificationCount = 0
        store.onTargetsChanged = {
            notificationCount += 1
        }

        store.removeAllTargets()
        XCTAssertEqual(notificationCount, 0)

        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                lookupPayload: ["surface": "猫"]
            )
        ])
        XCTAssertEqual(notificationCount, 1)
        XCTAssertTrue(store.uiTestTargetProbeText.contains("revision=1"))
        XCTAssertTrue(store.uiTestTargetProbeText.contains("targetCount=1"))
        XCTAssertTrue(store.uiTestTargetProbeText.contains("surfaces=猫"))

        store.removeAllTargets()
        store.removeAllTargets()
        XCTAssertEqual(notificationCount, 2)
        XCTAssertTrue(store.uiTestTargetProbeText.contains("revision=2"))
        XCTAssertTrue(store.uiTestTargetProbeText.contains("targetCount=0"))
    }

    func testTargetPublicationProbeSupportsIndependentObservers() {
        let store = WebViewNativeLookupHitTestStore()
        var firstCount = 0
        var secondCount = 0
        let firstID = store.addTargetsChangedObserver {
            firstCount += 1
        }
        _ = store.addTargetsChangedObserver {
            secondCount += 1
        }

        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        XCTAssertEqual(firstCount, 1)
        XCTAssertEqual(secondCount, 1)

        store.removeTargetsChangedObserver(firstID)
        store.removeAllTargets()
        XCTAssertEqual(firstCount, 1)
        XCTAssertEqual(secondCount, 2)
    }

#endif

    func testLateBarrierRemovesOnlyOlderFramePublications() {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "source-frame",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    lookupPayload: ["surface": "source"],
                    nativeLookupFrameKey: "frame-source"
                )
            ],
            replacingNativeLookupFrameKey: "frame-source",
            publicationSequence: 10
        )
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "legacy-frame",
                    rects: [CGRect(x: 20, y: 0, width: 20, height: 20)],
                    lookupPayload: ["surface": "legacy"],
                    nativeLookupFrameKey: "frame-legacy"
                )
            ],
            replacingNativeLookupFrameKey: "frame-legacy"
        )
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "destination-frame",
                    rects: [CGRect(x: 40, y: 0, width: 20, height: 20)],
                    lookupPayload: ["surface": "destination"],
                    nativeLookupFrameKey: "frame-destination"
                )
            ],
            replacingNativeLookupFrameKey: "frame-destination",
            publicationSequence: 20
        )

        XCTAssertEqual(store.removeTargets(publishedAtOrBefore: 15), 2)
        XCTAssertEqual(store.targetCount, 1)
#if DEBUG
        XCTAssertTrue(store.uiTestTargetProbeText.contains("surfaces=destination"))
        XCTAssertFalse(store.uiTestTargetProbeText.contains("surfaces=source"))
        XCTAssertFalse(store.uiTestTargetProbeText.contains("surfaces=legacy"))
#endif
    }


    func testEmptyFramePublicationRemovesOnlyThatFramesTargets() {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "source",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-source"
                )
            ],
            replacingNativeLookupFrameKey: "frame-source",
            publicationSequence: 10
        )
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "destination",
                    rects: [CGRect(x: 40, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-destination"
                )
            ],
            replacingNativeLookupFrameKey: "frame-destination",
            publicationSequence: 11
        )

        store.updateTargets(
            [],
            replacingNativeLookupFrameKey: "frame-source",
            publicationSequence: 12
        )

        XCTAssertFalse(store.handleTap(at: CGPoint(x: 10, y: 10)))
        XCTAssertTrue(store.handleTap(at: CGPoint(x: 50, y: 10)))
        XCTAssertEqual(store.targetCount, 1)
    }

    func testSelectivePruningInvalidatesOnlyTouchOwnedByRemovedPublication() throws {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "source",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-source"
                )
            ],
            replacingNativeLookupFrameKey: "frame-source",
            publicationSequence: 10
        )
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "destination",
                    rects: [CGRect(x: 40, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-destination"
                )
            ],
            replacingNativeLookupFrameKey: "frame-destination",
            publicationSequence: 20
        )
        let sourceTarget = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 10, y: 10)))
        store.beginNativeTouchStream(on: sourceTarget)
        XCTAssertTrue(store.isActiveNativeTouchPublicationCurrent)

        XCTAssertEqual(store.removeTargets(publishedAtOrBefore: 15), 1)

        XCTAssertFalse(store.isActiveNativeTouchPublicationCurrent)
        XCTAssertEqual(store.targetCount, 1)
        XCTAssertEqual(store.hitTarget(at: CGPoint(x: 50, y: 10))?.elementID, "destination")
    }

    func testSelectivePruningPreservesTouchOwnedByNewerPublication() throws {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "source",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-source"
                )
            ],
            replacingNativeLookupFrameKey: "frame-source",
            publicationSequence: 10
        )
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "destination",
                    rects: [CGRect(x: 40, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame-destination"
                )
            ],
            replacingNativeLookupFrameKey: "frame-destination",
            publicationSequence: 20
        )
        let destinationTarget = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 50, y: 10)))
        store.beginNativeTouchStream(on: destinationTarget)

        XCTAssertEqual(store.removeTargets(publishedAtOrBefore: 15), 1)

        XCTAssertTrue(store.isActiveNativeTouchPublicationCurrent)
        store.finishNativeTouchStream(reason: "test")
        XCTAssertFalse(store.isActiveNativeTouchPublicationCurrent)
    }

    func testReplacingExactFrameInvalidatesItsActiveTouchPublication() throws {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 10
        )
        let originalTarget = try XCTUnwrap(store.hitTarget(at: CGPoint(x: 10, y: 10)))
        store.beginNativeTouchStream(on: originalTarget)

        store.updateTargets(
            [
                WebViewNativeLookupHitTarget(
                    elementID: "segment",
                    rects: [CGRect(x: 0, y: 0, width: 20, height: 20)],
                    nativeLookupFrameKey: "frame"
                )
            ],
            replacingNativeLookupFrameKey: "frame",
            publicationSequence: 11
        )

        XCTAssertFalse(store.isActiveNativeTouchPublicationCurrent)
    }

#if DEBUG
    func testUITestTapDispatchesFirstGeometryTargetWithoutRequiringEagerPayload() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit: WebViewNativeLookupHit?
        store.onHit = {
            dispatchedHit = $0
        }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "without-payload",
                rects: [CGRect(x: 0, y: 0, width: 10, height: 10)],
                documentURL: URL(string: "ebook://book/chapter.xhtml")
            ),
            WebViewNativeLookupHitTarget(
                elementID: "lookup-target",
                rects: [CGRect(x: 40, y: 60, width: 20, height: 30)],
                lookupPayload: ["surface": "読む"]
            )
        ])

        XCTAssertTrue(store.handleUITestTapOnFirstLookupTarget())
        XCTAssertEqual(dispatchedHit?.elementID, "without-payload")
        XCTAssertEqual(dispatchedHit?.point, CGPoint(x: 5, y: 5))
        XCTAssertNil(dispatchedHit?.lookupPayload)
        XCTAssertEqual(dispatchedHit?.documentURL, URL(string: "ebook://book/chapter.xhtml"))
    }

    func testUITestTapCanRetargetToDifferentElementWhileLookupIsActive() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedElementIDs = [String]()
        store.onHit = {
            dispatchedElementIDs.append($0.elementID)
        }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "first",
                rects: [CGRect(x: 0, y: 0, width: 10, height: 10)]
            ),
            WebViewNativeLookupHitTarget(
                elementID: "second",
                rects: [CGRect(x: 20, y: 0, width: 10, height: 10)]
            ),
        ])

        XCTAssertTrue(store.handleUITestTapOnFirstLookupTarget())
        XCTAssertTrue(store.handleUITestTapOnLookupTarget(differentFrom: "first"))
        XCTAssertEqual(dispatchedElementIDs, ["first", "second"])
    }

    func testUITestTapCanSelectLastVisibleTargetForBoundaryNavigation() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit: WebViewNativeLookupHit?
        store.onHit = { dispatchedHit = $0 }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "first",
                rects: [CGRect(x: 0, y: 0, width: 10, height: 10)]
            ),
            WebViewNativeLookupHitTarget(
                elementID: "last",
                rects: [CGRect(x: 40, y: 60, width: 20, height: 30)]
            ),
        ])

        XCTAssertTrue(store.handleUITestTapOnLastLookupTarget())
        XCTAssertEqual(dispatchedHit?.elementID, "last")
        XCTAssertEqual(dispatchedHit?.point, CGPoint(x: 50, y: 75))
    }

#endif

    func testWrappedSegmentDoesNotClaimBlankSpaceBetweenComponentRects() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedHit = false
        store.onHit = { _ in dispatchedHit = true }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "wrapped-segment",
                rects: [
                    CGRect(x: 0, y: 0, width: 20, height: 10),
                    CGRect(x: 40, y: 20, width: 20, height: 10),
                ]
            )
        ])
        let blankPointWithinHitSlop = CGPoint(x: 25, y: 5)

        XCTAssertNil(store.hitTarget(at: blankPointWithinHitSlop))
        XCTAssertFalse(store.containsClaimableTarget(at: blankPointWithinHitSlop))
        XCTAssertFalse(store.handleTap(at: blankPointWithinHitSlop))
        XCTAssertFalse(dispatchedHit)
    }

    func testExpandedHitTargetIsExplicitAndDoesNotChangeClaimableArea() {
        let store = WebViewNativeLookupHitTestStore()
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 10)]
            )
        ])
        let nearbyPoint = CGPoint(x: 25, y: 5)

        XCTAssertNil(store.hitTarget(at: nearbyPoint))
        XCTAssertFalse(store.containsClaimableTarget(at: nearbyPoint))
        XCTAssertEqual(store.expandedHitTarget(at: nearbyPoint)?.elementID, "segment")
        XCTAssertTrue(store.containsExpandedTarget(at: nearbyPoint))
    }

    func testExactComponentRectStillDispatchesWrappedSegment() {
        let store = WebViewNativeLookupHitTestStore()
        var dispatchedElementID: String?
        store.onHit = { dispatchedElementID = $0.elementID }
        store.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "wrapped-segment",
                rects: [
                    CGRect(x: 0, y: 0, width: 20, height: 10),
                    CGRect(x: 40, y: 20, width: 20, height: 10),
                ]
            )
        ])
        let secondLinePoint = CGPoint(x: 50, y: 25)

        XCTAssertEqual(store.hitTarget(at: secondLinePoint)?.elementID, "wrapped-segment")
        XCTAssertTrue(store.containsClaimableTarget(at: secondLinePoint))
        XCTAssertTrue(store.handleTap(at: secondLinePoint))
        XCTAssertEqual(dispatchedElementID, "wrapped-segment")
    }

    func testReaderInteractionCallbacksRemainAvailableAcrossTargetReset() {
        let store = WebViewNativeLookupHitTestStore()
        var cancellationReason: String?
        var swipe: CGPoint?
        var completedHandoffElementID: String?
        store.onExternalTouchInteractionCancelled = {
            cancellationReason = $0
        }
        store.onSegmentSwipe = { dx, dy in
            swipe = CGPoint(x: dx, y: dy)
        }
        store.onPressedTargetHandoffCompleted = {
            completedHandoffElementID = $0
        }

        store.updateWebTextSelection(
            active: true,
            textLength: 2,
            source: "test"
        )
        store.cancelActiveTouchInteraction(reason: "page-turn")
        store.dispatchSegmentSwipe(dx: -30, dy: 4)
        store.completePressedTargetHandoff(elementID: "segment")
        XCTAssertTrue(store.shouldPassThroughForWebTextSelection)
        store.removeAllTargets()

        XCTAssertEqual(cancellationReason, "page-turn")
        XCTAssertEqual(swipe, CGPoint(x: -30, y: 4))
        XCTAssertEqual(completedHandoffElementID, "segment")
        XCTAssertFalse(store.shouldPassThroughForWebTextSelection)
    }

    @MainActor
    func testRemoveAllTargetsClearsLookupDismissalSuppressionWindows() {
        let store = WebViewNativeLookupHitTestStore()
        store.suppressPaginationAfterLookupDismissal(duration: 0.7)

        XCTAssertTrue(store.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertTrue(store.shouldSuppressSideButtonPageTurnForNativeLookup)
        XCTAssertTrue(store.isLookupDismissalPaginationSuppressed)

        store.removeAllTargets()

        XCTAssertFalse(store.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertFalse(store.shouldSuppressSideButtonPageTurnForNativeLookup)
        XCTAssertFalse(store.isLookupDismissalPaginationSuppressed)
    }

    @MainActor
    func testLookupDismissalSuppressionDoesNotTriggerOnNormalWordTouch() {
        let store = WebViewNativeLookupHitTestStore()
        let target = WebViewNativeLookupHitTarget(
            elementID: "word-1",
            rects: [CGRect(x: 10, y: 20, width: 40, height: 20)]
        )
        store.updateTargets([target])
        store.beginNativeTouchStream(on: target)

        XCTAssertTrue(store.shouldSuppressUnhandledTapForNativeLookup)
        XCTAssertFalse(store.isLookupDismissalPaginationSuppressed)

        store.activeLookupElementID = { "word-1" }
        XCTAssertTrue(store.isLookupDismissalPaginationSuppressed)

        store.activeLookupElementID = { nil }
        store.suppressPaginationAfterLookupDismissal(duration: 0.7)
        XCTAssertTrue(store.isLookupDismissalPaginationSuppressed)
    }

    @MainActor
    func testSuppressPaginationWithoutJSNotificationArmsNativeSuppressionOnly() {
        let store = WebViewNativeLookupHitTestStore()
        var notifyCount = 0
        store.onLookupDismissedForPaginationSuppression = { notifyCount += 1 }

        store.suppressPaginationAfterLookupDismissal(duration: 0.7, notifyJS: false)

        XCTAssertEqual(notifyCount, 0)
        XCTAssertTrue(store.isLookupDismissalPaginationSuppressed)
        XCTAssertTrue(store.shouldSuppressSideButtonPageTurnForNativeLookup)
        XCTAssertTrue(store.shouldSuppressUnhandledTapForNativeLookup)
    }

    #if os(iOS)
    func testReplacingHostStoreFinishesThePreviousStoreTouch() throws {
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let host = WebViewController(webView: webView)
        host.loadViewIfNeeded()
        let replacedStore = WebViewNativeLookupHitTestStore()
        let currentStore = WebViewNativeLookupHitTestStore()

        host.setNativeLookupHitTestStore(replacedStore)
        replacedStore.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "replaced-segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        let replacedTarget = try XCTUnwrap(
            replacedStore.hitTarget(at: CGPoint(x: 10, y: 10))
        )
        replacedStore.beginNativeTouchStream(on: replacedTarget)
        XCTAssertTrue(replacedStore.isActiveNativeTouchPublicationCurrent)

        host.setNativeLookupHitTestStore(currentStore)

        XCTAssertFalse(replacedStore.isActiveNativeTouchPublicationCurrent)
        XCTAssertNil(replacedStore.activeNativeTouchElementID)
    }

    func testReplacedHostStoreCannotCancelCurrentStoreTouch() throws {
        let webView = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        let host = WebViewController(webView: webView)
        host.loadViewIfNeeded()
        let replacedStore = WebViewNativeLookupHitTestStore()
        let currentStore = WebViewNativeLookupHitTestStore()

        host.setNativeLookupHitTestStore(replacedStore)
        replacedStore.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "replaced-segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        let replacedTarget = try XCTUnwrap(
            replacedStore.hitTarget(at: CGPoint(x: 10, y: 10))
        )
        replacedStore.beginNativeTouchStream(on: replacedTarget)
        XCTAssertTrue(replacedStore.isActiveNativeTouchPublicationCurrent)

        host.setNativeLookupHitTestStore(currentStore)
        XCTAssertFalse(replacedStore.isActiveNativeTouchPublicationCurrent)
        currentStore.updateTargets([
            WebViewNativeLookupHitTarget(
                elementID: "current-segment",
                rects: [CGRect(x: 0, y: 0, width: 20, height: 20)]
            )
        ])
        let currentTarget = try XCTUnwrap(
            currentStore.hitTarget(at: CGPoint(x: 10, y: 10))
        )
        currentStore.beginNativeTouchStream(on: currentTarget)
        XCTAssertTrue(currentStore.isActiveNativeTouchPublicationCurrent)

        replacedStore.cancelActiveTouchInteraction(reason: "stale-store")

        XCTAssertTrue(currentStore.isActiveNativeTouchPublicationCurrent)
        currentStore.cancelActiveTouchInteraction(reason: "current-store")
        XCTAssertFalse(currentStore.isActiveNativeTouchPublicationCurrent)
    }
    #endif
}
