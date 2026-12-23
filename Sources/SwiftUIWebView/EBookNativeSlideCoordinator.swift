import WebKit
import Foundation
import CoreFoundation
import QuartzCore
#if DEBUG
import OSLog
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
internal protocol EBookNativeSlideHost: AnyObject {
    var webView: EnhancedWKWebView { get }
    var isWebViewUnloaded: Bool { get }
    var hasSnapshotOverlay: Bool { get }
    var enablesImmediateNativeIdleTouchSlide: Bool { get }
    var isWebTextSelectionActiveForSlide: Bool { get }
    var isNativeLookupPresentedForSlide: Bool { get }
    var slideChromeLabels: EBookSlideChromeLabels? { get }
    func cancelNativeLookupForSlidePageTurn()
    func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink?
    func notifySlideTransitionActiveChanged(_ isActive: Bool)
    func notifySlideHighlightTransitionRevealed(_ transition: EBookSlideHighlightRevealTransition)
}

extension EBookNativeSlideHost {
    var enablesImmediateNativeIdleTouchSlide: Bool { false }
    var isWebTextSelectionActiveForSlide: Bool { false }
    var isNativeLookupPresentedForSlide: Bool { false }
    var slideChromeLabels: EBookSlideChromeLabels? { nil }
    func notifySlideTransitionActiveChanged(_: Bool) {}
    func notifySlideHighlightTransitionRevealed(_: EBookSlideHighlightRevealTransition) {}
}

@MainActor
private final class WeakSlideDisplayLinkProxy: NSObject {
    weak var target: EBookNativeSlideCoordinator?
    init(target: EBookNativeSlideCoordinator) {
        self.target = target
    }
    @objc func tick(_ link: CADisplayLink) {
        target?.handleDisplayLinkTick(link)
    }
}

#if os(iOS)
extension WebViewController: EBookNativeSlideHost {}
#endif

@MainActor
final class EBookNativeSlideCoordinator {
    private struct PendingFinishRequest {
        let commit: Bool
        let velocity: Double?
        let force: Bool

        init(commit: Bool, velocity: Double?, force: Bool = false) {
            self.commit = commit
            self.velocity = velocity
            self.force = force
        }
    }

    private struct PendingBeginRequest {
        let seq: Int
        let body: [String: Any]
        weak var webView: EnhancedWKWebView?
        enum Destination { case chapter, sameSection }
        let requiredDestination: Destination
        var latestProgress: Double? = nil
        var pendingFinish: PendingFinishRequest? = nil
        var preemptRequested: Bool = false
    }

    private struct ActiveSession {
        enum Phase: Equatable {
            case awaitingCurrentSnapshot
            case dragging
            case settling(shouldCommit: Bool)
            case covering(isCrossChapter: Bool)
        }

        let seq: Int
        let sectionIndex: Int
        let page: Int
        let targetPage: Int
        let totalPages: Int
        let direction: Int
        let reading: EBookSlideReadingDirection
        let kind: EBookSlideKind
        let hasPrevSection: Bool
        let hasNextSection: Bool
        let startX: CGFloat
        let width: CGFloat
        let baseProgress: Double
        var progress: Double
        var isTouchDriven: Bool
        var phase: Phase = .dragging
        var pendingFinish: PendingFinishRequest? = nil
        var preemptRequested: Bool = false
        var dragPoseDirty: Bool = false
        var isCommitting: Bool = false
        var displayLinkCompleted: Bool = false
        var jsCommitCompleted: Bool = false
        var jsCommitRejected: Bool = false
        var jsCommitDispatched: Bool = false
        var travelDirectionRecorded: Bool = false
        var settleStartMediaTime: CFTimeInterval = 0
        var settleStartProgress: Double = 0
        var settleEndProgress: Double = 0
        var settleVelocity: Double? = nil
        var settleDurationMs: Double = 0
        var compositorSettling = false
        var cachedSettleTrackingSignature: String? = nil
        var commitOverlappedSettle = false
        var publishedChapterContext: EBookSlideSnapshotContext? = nil
        var commitContext: EBookSlideSnapshotContext?
        var isNativeChained: Bool = false
        var hasDeferredIntermediateCommit: Bool = false
        var sourceNavHidden: Bool = false
        var sourceImageNavHidden: Bool? = nil
        var sourceImage: WebViewSnapshotPlatformImage? = nil
        var sourceImageTrackingSignature: String? = nil
        var waitingForNeighborPaint = false
        var destinationImage: WebViewSnapshotPlatformImage? = nil
        var destinationImageNavHidden: Bool? = nil
        var didStartLiveUnderneathJump: Bool = false
        var liveJumpSentToWebKit = false
        var isLiveUnderneathRevealed: Bool = false

        // The visible snapshot may have different highlights from the intended
        // arrival state. Live jumps and blank paper use the source's paint.
        var destinationDisplayedNavHidden: Bool {
            if page == targetPage { return sourceImageNavHidden ?? sourceNavHidden }
            if isLiveUnderneathRevealed || destinationImage == nil { return sourceNavHidden }
            return destinationImageNavHidden ?? sourceNavHidden
        }

        var ownsLiveUnderneathJump: Bool {
            didStartLiveUnderneathJump || isLiveUnderneathRevealed
        }

        /// Expected `navHidden` state on `targetPage`: for a restored cover (`page == targetPage`)
        /// this is the page's preserved `sourceNavHidden`, not the locked sheet's `direction`.
        var destinationNavHidden: Bool {
            page == targetPage ? sourceNavHidden : (direction > 0)
        }

        var awaitingCurrentSnapshot: Bool {
            if case .awaitingCurrentSnapshot = phase { return true }
            return false
        }

        var isSettling: Bool {
            if case .settling = phase { return true }
            return false
        }

        var shouldCommit: Bool {
            switch phase {
            case .settling(let commit): return commit
            case .covering: return true
            case .awaitingCurrentSnapshot, .dragging: return false
            }
        }

        var covering: Bool {
            if case .covering = phase { return true }
            return false
        }

        // A released turn can still be waiting for its incoming image before
        // it enters settling. The capture now belongs to that turn, not idle work.
        var awaitingCommittedPaint: Bool {
            waitingForNeighborPaint && pendingFinish?.commit == true
        }

        var isProtectedFromCancellation: Bool {
            covering || jsCommitDispatched || isCommitting || awaitingCommittedPaint
        }

        mutating func markAwaitingCurrentSnapshot() {
            guard !isSettling, !isProtectedFromCancellation else { return }
            phase = .awaitingCurrentSnapshot
        }

        mutating func markSnapshotReady() {
            guard awaitingCurrentSnapshot else { return }
            phase = .dragging
        }

        mutating func enterSettling(shouldCommit: Bool) {
            guard !isSettling, !isProtectedFromCancellation else { return }
            phase = .settling(shouldCommit: shouldCommit)
        }

        mutating func enterCovering(isCrossChapter: Bool) {
            phase = .covering(isCrossChapter: isCrossChapter)
            isCommitting = true
        }
    }

    private struct KnownState: Equatable {
        let context: EBookSlideSnapshotContext
        let pageIndex: Int
        let liveNavHidden: Bool
        let trackingSignature: String
        let themeBackground: String
        let enabled: Bool
        let reading: EBookSlideReadingDirection
        let hasPrevSection: Bool
        let hasNextSection: Bool

        func updating(
            context: EBookSlideSnapshotContext? = nil,
            pageIndex: Int? = nil,
            liveNavHidden: Bool? = nil,
            trackingSignature: String? = nil,
            themeBackground: String? = nil,
            enabled: Bool? = nil,
            reading: EBookSlideReadingDirection? = nil,
            hasPrevSection: Bool? = nil,
            hasNextSection: Bool? = nil
        ) -> KnownState {
            KnownState(
                context: context ?? self.context,
                pageIndex: pageIndex ?? self.pageIndex,
                liveNavHidden: liveNavHidden ?? self.liveNavHidden,
                trackingSignature: trackingSignature ?? self.trackingSignature,
                themeBackground: themeBackground ?? self.themeBackground,
                enabled: enabled ?? self.enabled,
                reading: reading ?? self.reading,
                hasPrevSection: hasPrevSection ?? self.hasPrevSection,
                hasNextSection: hasNextSection ?? self.hasNextSection
            )
        }
    }

    private struct PendingChainedCommit {
        let sessionSeq: Int
        let sectionIndex: Int
        let targetPage: Int
        let direction: Int
        let kind: EBookSlideKind
        let context: EBookSlideSnapshotContext?
        let sourceNavHidden: Bool?
    }

    private static let idleHarvestDelayNanoseconds: UInt64 = 50_000_000
    private static let postTurnImmediateHarvestDelayNanoseconds: UInt64 = 60_000_000
    private static let postTurnLookaheadHarvestDelayNanoseconds: UInt64 = 320_000_000
    private static let lookaheadContinuationHarvestDelayNanoseconds: UInt64 = 60_000_000
    private static let rapidHarvestDelayNanoseconds: UInt64 = 35_000_000

    internal struct HarvestTurnCadence {
        private static let rapidTurnInterval: CFTimeInterval = 0.85
        private var lastTurn: (direction: Int, time: CFTimeInterval)?
        private var isRapid = false

        mutating func record(direction: Int, at time: CFTimeInterval) {
            isRapid = lastTurn.map {
                $0.direction == direction && time - $0.time <= Self.rapidTurnInterval
            } ?? false
            lastTurn = (direction, time)
        }

        func rapidDirection(at time: CFTimeInterval) -> Int? {
            guard isRapid, let lastTurn, time - lastTurn.time <= Self.rapidTurnInterval else { return nil }
            return lastTurn.direction
        }
    }

    // Warm both swipe directions before speculative pages. Avoid switching
    // paint modes in a lookahead pass, which can restyle the whole chapter.
    internal static func harvestBatch(
        _ missing: [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget],
        liveNavHidden: Bool
    ) -> [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget] {
        let adjacent = missing.filter { $0.isImmediateNeighbor }
        if !adjacent.isEmpty {
            return adjacent.filter { $0.simulatedNavHidden == liveNavHidden }
                + adjacent.filter { $0.simulatedNavHidden != liveNavHidden }
        }
        guard let first = missing.first else { return [] }
        return Array(missing.lazy.filter { $0.simulatedNavHidden == first.simulatedNavHidden }.prefix(3))
    }
    private static let harvestPreflightRetryDelayNanoseconds: UInt64 = 150_000_000
    private static let maxHarvestPreflightRetries = 5
    private static let cachedSettleCommitLeadMs: Double = 115
    private static let neighborPaintHoldTimeoutNanoseconds: UInt64 = 350_000_000
    private static let commitSafetyTimeoutNanoseconds: UInt64 = 4_000_000_000
    private static let crossChapterCoverSafetyTimeoutNanoseconds: UInt64 = 65_000_000_000
    private static let deferredTouchFlickCooldownSeconds: CFTimeInterval = 0.4
#if DEBUG
    private static let debugLogger = Logger(subsystem: "io.manabi.SwiftUIWebView", category: "EBookSlide")
    private static let slideTraceEnabled: Bool = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE"] == "1"
    private static var isSlideTraceEnabled: Bool { slideTraceEnabled }
    private static let slideTraceFilePath: String? = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE_FILE"]
    private static let slideTraceOriginUptime: CFTimeInterval = CACurrentMediaTime()
    private static func trace(_ message: @autoclosure () -> String) {
        guard slideTraceEnabled else { return }
        let tMs = Int((CACurrentMediaTime() - slideTraceOriginUptime) * 1000.0)
        let line = "[SLIDE-TRACE +\(tMs)ms] \(message())"
        NSLog("%@", line)
        if let path = slideTraceFilePath, !path.isEmpty {
            let data = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: path),
               let handle = FileHandle(forWritingAtPath: path) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }
#else
    private static var isSlideTraceEnabled: Bool { false }
    private static func trace(_: @autoclosure () -> String) {}
#endif

    internal static func coverLockDirectionForCurrentPage(direction: Int, kind: EBookSlideKind) -> Int {
        // In `beginSlide`, `.rubberBand` always places `currentImage` on `overSheetView`
        // regardless of `direction`, so locking `currentImage` requires `direction: -1`.
        kind == .rubberBand ? -1 : -direction
    }

    internal static func shouldCommitChainedInitialFlick(
        kind: EBookSlideKind,
        progress: Double,
        velocity: Double,
        absDeltaX: CGFloat,
        velocitySampleCount: Int
    ) -> Bool {
        guard kind != .rubberBand else { return false }
        if EBookSlideGeometry.shouldCommitSlideDrag(progress: progress, velocity: velocity) {
            return true
        }
        return (velocity >= 0 || velocitySampleCount < 2) && absDeltaX >= 20
    }

    internal static func isTransientHarvestPreflightFailure(reason: String) -> Bool {
        switch reason {
        case "busy",
             "loading",
             "pendingNavTransition",
             "navTransitionInFlight",
             "paintInFlight",
             "pendingTrackingRefresh",
             "pendingPageTrackingRefresh",
             "hydrationInFlight",
             "unsettledMetrics",
             "noDocument":
            return true
        default:
            return false
        }
    }

    private weak var host: (any EBookNativeSlideHost)?
    private let overlayView: any EBookSlideOverlayControlling
#if os(iOS)
    private weak var touchTracker: PassiveSlideTouchTrackerGestureRecognizer?
#endif
    private var ringBuffer = EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>()
    private var harvestGate = EBookSlideHarvestGate()
    private var activeSession: ActiveSession? {
        didSet {
#if os(iOS)
            // Transfer ownership without publishing an idle frame during the endcap handoff.
            if oldValue == nil, activeSession != nil, endcapState.isMoving {
                clearEndcapChrome(reset: false)
            }
#endif
        }
    }
    private var knownState: KnownState?
    // All `nonisolated(unsafe)` Task, CADisplayLink, and notification-token properties below are
    // strictly @MainActor-confined during the coordinator's lifetime and are only accessed
    // nonisolated in `deinit` to cancel/invalidate/remove them on teardown.
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    nonisolated(unsafe) private var idleHarvestTask: (task: Task<Void, Never>, deadline: UInt64, state: KnownState?)?
    nonisolated(unsafe) private var activeHarvestTask: Task<Void, Never>?
    private struct PendingClearJSDeferredSwipe {
        let maxTouchStartEpochMs: Double
        let suppressActivePointer: Bool
    }

    nonisolated(unsafe) private var pendingPeekRestoreTask: Task<Void, Never>?
    private var pendingPeekRestoreTaskID: UInt64 = 0
    private var interruptedHarvestRestoreID: UInt64?
    private var restoringInterruptedHarvest: Bool {
        pendingPeekRestoreTask != nil && interruptedHarvestRestoreID == pendingPeekRestoreTaskID
    }
    nonisolated(unsafe) private var pendingBeginSnapshotTask: Task<Void, Never>?
    nonisolated(unsafe) private var pendingTouchNeighborSnapshotTask: Task<Void, Never>?
    private var pendingTouchNeighborSnapshotTaskID: UInt64 = 0
    nonisolated(unsafe) private var clearJSDeferredSwipeTask: Task<Void, Never>?
    private var pendingClearJSDeferredSwipe: PendingClearJSDeferredSwipe?
    nonisolated(unsafe) private var displayPreparationTasks: [UInt64: Task<Void, Never>] = [:]
    private var preparedDisplayEntryIDs: Set<UInt64> = []
    private var activeTouchPeekCurtainImage: WebViewSnapshotPlatformImage?
    private var pendingBeginAfterProtectedCommit: PendingBeginRequest?
    // A chapter publication can invalidate snapshots without ending input.
    // A lifecycle interruption also retires gestures awaiting this commit.
    private var inputInterruptedDuringCommit = false
    private var nextNativeChainedSeq: Int = -1
    private var preparingChapterSeq: Int?
    private var preferredHarvestDirection: Int = 1
    private var preferredHarvestDirectionStreak: Int = 2
    private var harvestTurnCadence = HarvestTurnCadence()
    nonisolated(unsafe) private var inFlightJSCommitTask: Task<Void, Never>?
    private var inFlightJSCommitID: UUID?
    private var inFlightSameSectionCommitTarget: (sectionIndex: Int, pageIndex: Int, navHidden: Bool)?
    private var pendingChainedCommit: PendingChainedCommit?
#if DEBUG
    internal var neighborPaintHoldTimeoutNanosecondsForTesting: UInt64?
    // XCTest may wait for animations to settle between coordinate drags.
    // Withhold one real receipt per direction until the next drag takes
    // ownership, bounded well below the production 4s safety timeout.
    private var delayedDirectionsForUITest: Set<Int> = []
    private func holdSlideReceiptForUITest(_ commit: PendingChainedCommit) async {
        guard Self.slideTraceEnabled, commit.kind == .sameSection,
              ProcessInfo.processInfo.environment["MANABI_SLIDE_TEST_OVERLAP"] == "1",
              delayedDirectionsForUITest.insert(commit.direction).inserted else { return }
        let deadline = CACurrentMediaTime() + 2
        while activeSession?.seq == commit.sessionSeq, !Task.isCancelled, CACurrentMediaTime() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
#endif
    private var currentTouchOwnedByNativeChain = false
    private var currentTouchBeganWhileSlideDisabled = false
    private var lastEndedTouchBeganWhileSlideDisabled = false
    private var lastConsumedNativeTouchStartEpochMs: Double = 0
    private var lastNativeChainedTouchEndUptime: CFTimeInterval = 0
    private var lastNativeChainedTouchEndSectionIndex: Int?
    private var harvestPreflightRetryCount = 0
    nonisolated(unsafe) private var safetyTimeoutTask: Task<Void, Never>?
    private var pendingReharvestAfterCurrent = false
    // Accumulate invalidations while a turn owns the overlay. A full purge
    // supersedes a single-page update. Consume the entire batch before callbacks
    // can enqueue work for the next turn.
    private struct DeferredInvalidation {
        struct Purge {
            var reschedule: Bool
            var clearKnownState: Bool
        }

        struct CurrentPage {
            let index: Int?
            let liveNavHidden: Bool?
        }

        var purge: Purge?
        var currentPage: CurrentPage?
        var requiresStateSync = false
        var tracking: DeferredTrackingUpdate?

        mutating func requestPurge(reschedule: Bool = true, clearKnownState: Bool = false) {
            // A passive refresh cannot override a background or memory purge.
            purge = Purge(
                reschedule: reschedule && (purge?.reschedule ?? true),
                clearKnownState: clearKnownState || purge?.clearKnownState == true
            )
        }

        mutating func invalidatePage(_ index: Int?, liveNavHidden: Bool?) {
            let previous = currentPage?.index == index ? currentPage?.liveNavHidden : nil
            currentPage = CurrentPage(index: index, liveNavHidden: liveNavHidden ?? previous)
        }
    }

    private var invalidation = DeferredInvalidation()
    private struct TrackingSnapshotReuse {
        let from: String
        let tokens: Set<Int>
    }
    private struct DeferredTrackingUpdate {
        let context: EBookSlideSnapshotContext
        let signature: String
        let reuse: TrackingSnapshotReuse?
        var samples: [Int: PageReadSample] = [:]
    }
    private var stateReadyRevision: UInt64 = 0
    private var pendingForceStateSyncHarvest = false
    private var lastCoverLockedAt: CFTimeInterval = 0
#if os(iOS)
    @MainActor
    private struct SheetCornerRadiiSyncState {
        private(set) var lastRadii: EBookSlideCornerRadii?
        private(set) weak var lastWebView: EnhancedWKWebView?
        private(set) var lastDocument: Double?

        mutating func reset() {
            lastRadii = nil
            lastWebView = nil
            lastDocument = nil
        }

        @discardableResult
        mutating func sync(
            _ radii: EBookSlideCornerRadii,
            in webView: EnhancedWKWebView,
            document: Double? = nil,
            force: Bool = false
        ) -> Bool {
            if !force,
               lastRadii == radii,
               lastWebView === webView,
               (document == nil || lastDocument == document) {
                return false
            }
            lastRadii = radii
            lastWebView = webView
            if let document {
                lastDocument = document
            }
            let script = """
            (() => {
                const rootStyle = document.documentElement?.style;
                if (!rootStyle) return;
                rootStyle.setProperty('--mnb-sheet-corner-radius-tl', '\(max(0, radii.topLeft))px');
                rootStyle.setProperty('--mnb-sheet-corner-radius-tr', '\(max(0, radii.topRight))px');
                rootStyle.setProperty('--mnb-sheet-corner-radius-br', '\(max(0, radii.bottomRight))px');
                rootStyle.setProperty('--mnb-sheet-corner-radius-bl', '\(max(0, radii.bottomLeft))px');
            })();
            """
            webView.evaluateJavaScript(script, completionHandler: nil)
            return true
        }

        @discardableResult
        mutating func syncIfRelevant(
            _ radii: EBookSlideCornerRadii,
            in webView: EnhancedWKWebView,
            document: Double? = nil,
            force: Bool = false
        ) -> Bool {
            let hadNonZeroOnWebView = lastWebView === webView && lastRadii?.isZero == false
            guard !radii.isZero || hadNonZeroOnWebView else {
                if let document, lastWebView === webView {
                    lastDocument = document
                }
                return false
            }
            return sync(radii, in: webView, document: document, force: force)
        }
    }

    @MainActor
    private struct EndcapSlideState {
        private(set) var document: Double = 0
        private(set) var sequence: Int = -1
        var chapterLabels: EBookSlideSheetLabels?
        var chapterSnapshot: WebViewSnapshotPlatformImage?
        var themeBackground: String?
        private(set) var chrome: EBookEndcapChromeView?
        private(set) var isActivelySliding: Bool = false
        private weak var nativeSheetSuppressedWebView: EnhancedWKWebView?

        var isMoving: Bool { chrome != nil }

        private mutating func setNativeEndcapSheetSuppressed(
            _ suppressed: Bool,
            in webView: EnhancedWKWebView?
        ) {
            if suppressed, let webView {
                if let previous = nativeSheetSuppressedWebView, previous !== webView {
                    previous.evaluateJavaScript(
                        "delete document.documentElement?.dataset?.mnbNativeEndcapSheet;",
                        completionHandler: nil
                    )
                }
                if nativeSheetSuppressedWebView !== webView {
                    nativeSheetSuppressedWebView = webView
                    webView.evaluateJavaScript(
                        "if (document.documentElement) { document.documentElement.dataset.mnbNativeEndcapSheet = '1'; }",
                        completionHandler: nil
                    )
                }
                return
            }
            if let previous = nativeSheetSuppressedWebView {
                nativeSheetSuppressedWebView = nil
                previous.evaluateJavaScript(
                    "delete document.documentElement?.dataset?.mnbNativeEndcapSheet;",
                    completionHandler: nil
                )
            }
        }

        @discardableResult
        mutating func clearChrome() -> Bool {
            let wasMoving = chrome != nil
            chrome?.removeFromSuperview()
            chrome = nil
            isActivelySliding = false
            setNativeEndcapSheetSuppressed(false, in: nil)
            return wasMoving
        }

        @discardableResult
        mutating func reset() -> Bool {
            let wasMoving = clearChrome()
            sequence = -1
            document = 0
            chapterLabels = nil
            chapterSnapshot = nil
            themeBackground = nil
            return wasMoving
        }

        mutating func invalidateSnapshot() {
            chapterSnapshot = nil
            themeBackground = nil
        }

        mutating func beginDocumentIfNewer(_ newDocument: Double) -> (isNewer: Bool, wasMoving: Bool) {
            guard newDocument > document else { return (false, false) }
            let wasMoving = reset()
            document = newDocument
            return (true, wasMoving)
        }

        mutating func retireOnSettle(
            sequence settledSeq: Int,
            endcapVisible: Bool
        ) -> (handled: Bool, wasMoving: Bool) {
            guard settledSeq == sequence else { return (false, false) }
            let wasMoving = clearChrome()
            if !endcapVisible {
                chapterLabels = nil
                chapterSnapshot = nil
                themeBackground = nil
            }
            return (true, wasMoving)
        }

        mutating func installChrome(
            _ overlay: EBookEndcapChromeView,
            sequence newSequence: Int,
            in container: UIView,
            above webView: EnhancedWKWebView
        ) {
            sequence = newSequence
            chrome?.removeFromSuperview()
            container.insertSubview(overlay, aboveSubview: webView)
            chrome = overlay
            isActivelySliding = true
            setNativeEndcapSheetSuppressed(overlay.hasOpaqueChapterSheet, in: webView)
        }

        mutating func updateMotion(direction: Int, chapterX: Double, progress: Double?) {
            guard chrome != nil else {
                isActivelySliding = false
                return
            }
            // A reverse return parked at chapterX == 0 (progress == 1) is waiting for
            // live controls to hydrate; allow immediate backward slides off that page.
            let isParkedAtChapterRest = direction < 0
                && abs(chapterX) <= 0.5
                && (progress.map { $0 >= 0.999 } ?? true)
            isActivelySliding = !isParkedAtChapterRest
        }

        mutating func retireMarkReadUndo() {
            if chapterLabels?.markReadCanUnmark == true {
                chapterLabels?.retireMarkReadUndo()
            }
            if var applied = chrome?.chapter.appliedLabels, applied.markReadCanUnmark {
                applied.retireMarkReadUndo()
                chrome?.chapter.applyLabels(applied)
            }
        }

        func updateExplicitCornerRadii(_ radii: EBookSlideCornerRadii?) {
            chrome?.setExplicitCornerRadii(radii)
        }
    }

    private var endcapState = EndcapSlideState()
    private var sheetCornerRadiiSync = SheetCornerRadiiSyncState()
    internal var endcapChrome: EBookEndcapChromeView? { endcapState.chrome }
    internal var lastSyncedSheetCornerRadiiForTesting: EBookSlideCornerRadii? { sheetCornerRadiiSync.lastRadii }

    private func handleResolvedCornerRadiiChanged(_ radii: EBookSlideCornerRadii) {
        if let overlay = overlayView as? SlideTransitionOverlayView {
            endcapState.updateExplicitCornerRadii(overlay.explicitCornerRadiiForEndcap)
        }
        guard let targetWebView = host?.webView else { return }
        sheetCornerRadiiSync.sync(radii, in: targetWebView)
    }

    private func clearEndcapChrome(reset: Bool) {
        let wasMoving = reset ? endcapState.reset() : endcapState.clearChrome()
        if wasMoving && activeSession == nil { setSlideTransitionActivePublished(false) }
    }

    private func resolveEndcapChapterSnapshot(
        direction: Int,
        chapterX: Double,
        page: Int,
        in webView: EnhancedWKWebView
    ) -> (image: UIImage?, fallbackView: UIView?) {
        if direction > 0 {
            let resolution = resolveCurrentPageSnapshot(
                forPage: page,
                context: knownState?.context,
                requiredNavHidden: knownState?.liveNavHidden,
                requiredTrackingSignature: knownState?.trackingSignature,
                fallbackToCurtainImage: false,
                webView: webView
            )
            if resolution.isExactMatch, let image = resolution.image {
                endcapState.chapterSnapshot = image
                return (image, nil)
            }
            if !overlayView.isCurtainHidden, let curtainImage = overlayView.curtainImage {
                endcapState.chapterSnapshot = curtainImage
                return (curtainImage, nil)
            }
            // Reject stale ring-buffer snapshots (mismatched navHidden or trackingSignature)
            // and clear any older cached snapshot so we fall back cleanly to live WebView.
            endcapState.invalidateSnapshot()
            if abs(chapterX) <= 0.5, let fallbackView = resolution.fallbackView as? UIView {
                return (nil, fallbackView)
            }
            return (nil, nil)
        }
        // Reverse slide (End of Book -> last page): never snapshot the live
        // WebView since it is displaying the endcap at progress 0.
        if let context = knownState?.context,
           let entry = ringBuffer.matchingEntry(forPage: page, context: context),
           (knownState?.liveNavHidden == nil || knownState?.liveNavHidden == entry.key.capturedNavHidden),
           (knownState?.trackingSignature == nil || knownState?.trackingSignature == entry.key.trackingSignature) {
            endcapState.chapterSnapshot = entry.image
            return (entry.image, nil)
        }
        return (endcapState.chapterSnapshot, nil)
    }

    private func handleEndcapSlide(_ body: [String: Any], in webView: EnhancedWKWebView) {
        guard webView === host?.webView,
              let document = (body["documentStartedAtMs"] as? NSNumber)?.doubleValue,
              document.isFinite, document >= endcapState.document,
              let sequence = (body["seq"] as? NSNumber)?.intValue,
              let package = body["packageURL"] as? String,
              knownState == nil || knownState?.context.packageURL == package else { return }
        let docTransition = endcapState.beginDocumentIfNewer(document)
        if docTransition.isNewer {
            if docTransition.wasMoving && activeSession == nil {
                setSlideTransitionActivePublished(false)
            }
            if let overlay = overlayView as? SlideTransitionOverlayView {
                let needsForce = sheetCornerRadiiSync.lastDocument != document
                    || sheetCornerRadiiSync.lastWebView !== webView
                sheetCornerRadiiSync.syncIfRelevant(
                    overlay.resolvedSheetCornerRadii,
                    in: webView,
                    document: document,
                    force: needsForce
                )
            }
        }
        if body["phase"] as? String == "settled" {
            let result = endcapState.retireOnSettle(
                sequence: sequence,
                endcapVisible: body["endcapVisible"] as? Bool == true
            )
            if result.handled && result.wasMoving && activeSession == nil {
                setSlideTransitionActivePublished(false)
            }
            return
        }
        guard activeSession == nil, body["phase"] as? String == "moving",
              sequence > endcapState.sequence || (sequence == endcapState.sequence && endcapState.isMoving),
              let chapterX = (body["chapterOffsetX"] as? NSNumber)?.doubleValue, chapterX.isFinite,
              let endcapX = (body["endcapOffsetX"] as? NSNumber)?.doubleValue, endcapX.isFinite,
              let container = webView.superview else { return }
        let direction = body["direction"] as? Int ?? 1
        let reading = (body["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
        let progress = (body["progress"] as? NSNumber)?.doubleValue
        if sequence > endcapState.sequence {
            guard let chrome = host?.slideChromeLabels else { return }
            let page = knownState?.pageIndex ?? 1
            if direction == 1 || endcapState.chapterLabels == nil {
                let cachedRead = cachedPageReadState(
                    forPage: page,
                    context: knownState?.context,
                    trackingSignature: knownState?.trackingSignature
                )
                endcapState.chapterLabels = chrome.resolvedLabels(
                    forPage: page, sourcePage: page, sectionIndex: knownState?.context.sectionIndex ?? 0,
                    totalSectionPages: knownState?.context.totalPages ?? 3, hasNextSection: false,
                    navHidden: knownState?.liveNavHidden ?? !chrome.showsTopLabels,
                    kind: .sameSection, isCurrentSheet: true,
                    pageIsReadOverride: cachedRead?.isRead,
                    pageCanUnmarkOverride: cachedRead?.canUnmark
                )
            }
            guard let labels = endcapState.chapterLabels else { return }
            let themeBackground = (body["themeBackground"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? knownState.flatMap { $0.themeBackground.isEmpty ? nil : $0.themeBackground }
                ?? endcapState.themeBackground
            if direction == 1 || endcapState.themeBackground == nil {
                endcapState.themeBackground = themeBackground
            }
            let paper = resolvePaperStyle(themeBackground: themeBackground, webView: webView)
            let snapshot = resolveEndcapChapterSnapshot(
                direction: direction,
                chapterX: chapterX,
                page: page,
                in: webView
            )
            let explicitRadii = (overlayView as? SlideTransitionOverlayView)?.explicitCornerRadiiForEndcap
            let overlay = EBookEndcapChromeView(
                frame: webView.frame,
                labels: labels,
                chapterImage: snapshot.image,
                chapterFallbackView: snapshot.fallbackView,
                paperColor: UIColor.manabiSlideColor(from: paper.rgba),
                isNearBlackPaper: paper.isNearBlack,
                explicitCornerRadii: explicitRadii
            )
            endcapState.installChrome(overlay, sequence: sequence, in: container, above: webView)
            setSlideTransitionActivePublished(true)
        } else if let overlay = endcapState.chrome, overlay.frame != webView.frame {
            overlay.frame = webView.frame
        }
        endcapState.updateMotion(direction: direction, chapterX: chapterX, progress: progress)
        endcapState.chrome?.move(
            chapterX: CGFloat(chapterX),
            endcapX: CGFloat(endcapX),
            shade: CGFloat((body["endcapShade"] as? NSNumber)?.doubleValue ?? 0),
            progress: progress,
            direction: direction,
            reading: reading
        )
    }
#endif
    private var isSlideTransitionActivePublished = false
    private var chromeLabelsAnchor: (chrome: EBookSlideChromeLabels, sectionIndex: Int, pageIndex: Int)?
    private typealias PageReadState = EBookSlideReadCache.PageReadState
    private typealias PageReadSample = EBookSlideReadCache.PageReadSample
    private var pageReads = EBookSlideReadCache()
    private var pageUndoSequence: UInt64 { pageReads.undoSequence }
    private let notificationCenter: NotificationCenter
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    internal func recordPageReadStateForTesting(
        isRead: Bool,
        canUnmark: Bool,
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) {
        recordPageReadState(
            PageReadState(isRead: isRead, canUnmark: canUnmark),
            forPage: pageIndex,
            context: context,
            trackingSignature: trackingSignature
        )
    }

    private func recordPageReadState(
        _ state: PageReadState,
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) {
        guard let context else { return }
        pageReads.record(state, page: pageIndex, context: context,
                         signature: trackingSignature ?? knownState?.trackingSignature ?? "")
    }

    private func cachedPageReadState(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) -> PageReadState? {
        pageReads.state(for: pageIndex, context: context,
                        signature: trackingSignature ?? knownState?.trackingSignature ?? "")
    }

    private func recordCurrentPageReadState(
        _ sample: PageReadSample?,
        pageIndex: Int,
        context: EBookSlideSnapshotContext,
        trackingSignature: String,
        previousIsRead: Bool? = nil,
        source: EBookSlideReadCache.Source = .publication
    ) {
        guard let sample else { return }
        // A confirmed read marker survives retirement of its Undo offer.
        let cached = pageReads.lastReadBit(for: pageIndex, context: context)
        if let previous = previousIsRead ?? cached, previous != sample.state.isRead,
           let removed = ringBuffer.removeEntry(forPage: pageIndex) {
            cancelDisplayPreparationTasks(for: [removed])
        }
        let state = PageReadState(isRead: sample.state.isRead,
                                  canUnmark: sample.state.canUnmark && sample.undoSequence == pageUndoSequence)
        pageReads.record(state, page: pageIndex, context: context, signature: trackingSignature,
                         source: source)
    }

    private func applyTrackingUpdate(_ update: DeferredTrackingUpdate) {
        // Reuse can drop unproven page metadata while leaving the old image
        // available as a fallback. Compare each new sample to its original state.
        let previous = pageReads
        retainTrackingSnapshots(update.reuse, context: update.context, trackingSignature: update.signature)
        for (page, sample) in update.samples {
            recordCurrentPageReadState(sample, pageIndex: page, context: update.context,
                                       trackingSignature: update.signature,
                                       previousIsRead: previous.lastReadBit(for: page, context: update.context))
        }
    }

    private func retainTrackingSnapshots(
        _ reuse: TrackingSnapshotReuse?,
        context: EBookSlideSnapshotContext,
        trackingSignature: String
    ) {
        guard let reuse, reuse.from != trackingSignature else { return }
        let retained = ringBuffer.retainTrackingSnapshots(
            context: context, from: reuse.from, to: trackingSignature, proofTokens: reuse.tokens
        )
        pageReads.retain(retained, context: context, from: reuse.from, to: trackingSignature)
    }

    private func updateNeighborMarkReadLabelIfNeeded(
        state: PageReadState? = nil,
        forSession session: ActiveSession
    ) {
        guard session.kind == .sameSection,
              let anchor = chromeLabelsAnchor,
              anchor.sectionIndex == session.sectionIndex else {
            return
        }
        let state = state ?? cachedPageReadState(
            forPage: session.targetPage,
            context: session.commitContext,
            trackingSignature: knownState?.trackingSignature
        )
        let neighborLabels = anchor.chrome.resolvedLabels(
            forPage: session.targetPage,
            sourcePage: anchor.pageIndex,
            sectionIndex: session.sectionIndex,
            totalSectionPages: session.totalPages,
            hasNextSection: session.hasNextSection,
            navHidden: session.direction > 0,
            kind: session.kind,
            isCurrentSheet: false,
            direction: session.direction,
            pageIsReadOverride: state?.isRead,
            pageCanUnmarkOverride: state?.canUnmark,
            markReadNavHidden: session.destinationDisplayedNavHidden
        )
        overlayView.updateNeighborChromeLabels(neighborLabels, direction: session.direction)
    }

    private struct PendingHighlightTransition {
        let token: Int
        let fromHidden: Bool
        let toHidden: Bool
    }

    private var pendingHighlightTransition: PendingHighlightTransition?

    private func revealPendingHighlights(animate: Bool) {
        guard let pending = pendingHighlightTransition else { return }
        pendingHighlightTransition = nil
        host?.webView.evaluateJavaScript(
            "window.reader?.revealNativeSlideHighlights?.(\(pending.token), { animate: \(animate) })",
            completionHandler: nil
        )
        if animate && pending.fromHidden != pending.toHidden {
            host?.notifySlideHighlightTransitionRevealed(EBookSlideHighlightRevealTransition(
                fromHidden: pending.fromHidden, toHidden: pending.toHidden
            ))
        }
    }

    private func setSlideTransitionActivePublished(_ active: Bool) {
#if os(iOS)
        if !active && endcapChrome != nil { return }
#endif
        if !active { revealPendingHighlights(animate: true) }
        guard isSlideTransitionActivePublished != active else { return }
        isSlideTransitionActivePublished = active
        host?.notifySlideTransitionActiveChanged(active)
    }

    private func applyChromeLabelsForSlide(
        page: Int,
        targetPage: Int,
        sectionIndex: Int,
        totalPages: Int,
        direction: Int,
        hasNextSection: Bool,
        sourceNavHidden: Bool,
        destinationDisplayedNavHidden: Bool,
        sourceImageNavHidden: Bool?,
        kind: EBookSlideKind,
        isChainedContinuation: Bool = false,
        chromeOverride: EBookSlideChromeLabels? = nil
    ) {
        let chrome: EBookSlideChromeLabels
        let anchorPage: Int
        if isChainedContinuation,
           let anchor = chromeLabelsAnchor,
           anchor.sectionIndex == sectionIndex {
            chrome = anchor.chrome
            anchorPage = anchor.pageIndex
        } else {
            guard let resolvedChrome = chromeOverride ?? host?.slideChromeLabels else {
                chromeLabelsAnchor = nil
                overlayView.setChromeLabels(current: nil, neighbor: nil, direction: direction, kind: kind)
                return
            }
            chrome = resolvedChrome
            anchorPage = page
            chromeLabelsAnchor = (chrome: resolvedChrome, sectionIndex: sectionIndex, pageIndex: page)
        }
        let lookupContext = knownState?.context.sectionIndex == sectionIndex ? knownState?.context : nil
        let trackingSig = knownState?.trackingSignature
        var currentPageReadOverride = cachedPageReadState(
            forPage: page,
            context: lookupContext,
            trackingSignature: trackingSig
        )
        if !isChainedContinuation,
           currentPageReadOverride == nil,
           chrome.showsMarkReadButton,
           let lookupContext {
            let live = PageReadState(isRead: chrome.currentPageIsRead, canUnmark: chrome.currentPageCanUnmark)
            recordPageReadState(
                live,
                forPage: page,
                context: lookupContext,
                trackingSignature: trackingSig
            )
            currentPageReadOverride = live
        }
        let neighborPageReadOverride = kind == .sameSection
            ? cachedPageReadState(
                forPage: targetPage,
                context: lookupContext,
                trackingSignature: trackingSig
            )
            : nil
        let currentLabels = chrome.resolvedLabels(
            forPage: page,
            sourcePage: anchorPage,
            sectionIndex: sectionIndex,
            totalSectionPages: totalPages,
            hasNextSection: hasNextSection,
            navHidden: sourceNavHidden,
            kind: kind,
            isCurrentSheet: true,
            direction: direction,
            pageIsReadOverride: currentPageReadOverride?.isRead,
            pageCanUnmarkOverride: currentPageReadOverride?.canUnmark,
            isChainedContinuation: isChainedContinuation,
            markReadNavHidden: sourceImageNavHidden
        )
        let neighborLabels: EBookSlideSheetLabels? = kind == .rubberBand
            ? nil
            : chrome.resolvedLabels(
                forPage: targetPage,
                sourcePage: anchorPage,
                sectionIndex: sectionIndex,
                totalSectionPages: totalPages,
                hasNextSection: hasNextSection,
                navHidden: direction > 0,
                kind: kind,
                isCurrentSheet: false,
                direction: direction,
                pageIsReadOverride: neighborPageReadOverride?.isRead,
                pageCanUnmarkOverride: neighborPageReadOverride?.canUnmark,
                markReadNavHidden: destinationDisplayedNavHidden
            )
        overlayView.setChromeLabels(
            current: currentLabels,
            neighbor: neighborLabels,
            direction: direction,
            kind: kind
        )
    }

    var shouldSuppressUnhandledTap: Bool {
        if activeSession != nil { return true }
#if os(iOS)
        if endcapState.isActivelySliding { return true }
        return touchTracker?.recentEndedTouch(
            withinMs: 80,
            minimumHorizontalTravel: EBookSlideGeometry.horizontalDragClaimThreshold,
            includeConsumed: true
        ) != nil
#else
        return false
#endif
    }

#if os(iOS)
    init(
        host: any EBookNativeSlideHost,
        overlayView: any EBookSlideOverlayControlling,
        touchTracker: PassiveSlideTouchTrackerGestureRecognizer
    ) {
        self.host = host
        self.overlayView = overlayView
        self.touchTracker = touchTracker
        self.notificationCenter = .default
        if let overlay = overlayView as? SlideTransitionOverlayView {
            overlay.onResolvedCornerRadiiChange = { [weak self] radii in
                self?.handleResolvedCornerRadiiChanged(radii)
            }
            overlay.curlTouch = touchTracker
            notificationTokens.append(notificationCenter.addObserver(
                forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
            ) { [weak self, weak overlay] _ in
                MainActor.assumeIsolated {
                    guard let self, let overlay, overlay.curlEnabled != EBookPageCurlPreference.isEnabled else { return }
                    overlay.curlEnabled = EBookPageCurlPreference.isEnabled
                    if overlay.curlEnabled, let state = self.knownState {
                        self.prepareCurlWindow(around: state.pageIndex, context: state.context)
                    }
                }
            })
            notificationTokens.append(notificationCenter.addObserver(
                forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main
            ) { [weak self, weak overlay] _ in
                MainActor.assumeIsolated {
                    guard let self, let overlay else { return }
                    if UIAccessibility.isReduceMotionEnabled {
                        overlay.stopCurlRendering()
                    } else if overlay.curlEnabled, let state = self.knownState {
                        self.prepareCurlWindow(around: state.pageIndex, context: state.context)
                    }
                }
            })
        }

        touchTracker.webContentView = { [weak host] in
            guard let host, !host.isWebViewUnloaded else { return nil }
            return host.webView
        }
        touchTracker.onTouchesBegan = { [weak self] in
            self?.handleTouchesBegan()
        }
        touchTracker.onTouchMoved = { [weak self] x, _ in
            self?.handleTouchMoved(x: x)
        }
        touchTracker.onTouchEnded = { [weak self] x, timeMs, cancelled in
            self?.handleTouchEnded(x: x, timeMs: timeMs, cancelled: cancelled)
        }
        touchTracker.onMultiTouch = { [weak self] in
            self?.handleMultiTouchCancel()
        }

        observeLifecycle()
    }
#elseif os(macOS)
    init(
        host: any EBookNativeSlideHost,
        overlayView: any EBookSlideOverlayControlling,
        notificationCenter: NotificationCenter = .default
    ) {
        self.host = host
        self.overlayView = overlayView
        self.notificationCenter = notificationCenter
        observeLifecycle()
    }
#endif

    private func observeLifecycle() {
#if os(iOS)
        let interruption = UIApplication.didEnterBackgroundNotification
        let reason = "didEnterBackground"
        let activation = UIApplication.didBecomeActiveNotification
        observe(UIApplication.didReceiveMemoryWarningNotification) { coordinator in
            coordinator.cancelDisplayPreparationTasks()
            (coordinator.overlayView as? SlideTransitionOverlayView)?.releaseCurlResourcesIfIdle()
            coordinator.invalidateAndPurge(reason: "memoryWarning", rescheduleHarvest: false)
        }
#elseif os(macOS)
        let interruption = NSApplication.didHideNotification
        let reason = "didHide"
        let activation = NSApplication.didBecomeActiveNotification
#endif
        observe(interruption) { coordinator in
            coordinator.cancelOrRestoreActiveSessionForInterruption()
            coordinator.invalidateAndPurge(reason: reason, rescheduleHarvest: false)
        }
        observe(activation) { $0.handleViewDidAppear() }
    }

    private func observe(
        _ name: Notification.Name,
        action: @escaping @MainActor @Sendable (EBookNativeSlideCoordinator) -> Void
    ) {
        notificationTokens.append(notificationCenter.addObserver(
            forName: name, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if let self { action(self) }
            }
        })
    }

    deinit {
        displayLink?.invalidate()
        idleHarvestTask?.task.cancel()
        activeHarvestTask?.cancel()
        pendingPeekRestoreTask?.cancel()
        pendingBeginSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask?.cancel()
        clearJSDeferredSwipeTask?.cancel()
        for task in displayPreparationTasks.values {
            task.cancel()
        }
        inFlightJSCommitTask?.cancel()
        safetyTimeoutTask?.cancel()
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
    }

    private func clearCommitPipelineState() {
        inputInterruptedDuringCommit = false
#if os(iOS)
        touchTracker?.invalidateTouchTarget()
        touchTracker?.clearEndedTouch()
#endif
        if let pending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        inFlightJSCommitTask?.cancel()
        inFlightJSCommitTask = nil
        inFlightJSCommitID = nil
        inFlightSameSectionCommitTarget = nil
        pendingChainedCommit = nil
        pendingHighlightTransition = nil
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = false
        lastEndedTouchBeganWhileSlideDisabled = false
    }

    private func cancelOrRestoreActiveSessionForInterruption() {
        guard let session = activeSession, !session.isProtectedFromCancellation else { return }
        cancelOrRestoreSessionForInterruption(session)
    }

    private func rollbackCancelledChainedSession(_ session: ActiveSession) {
        let pipelineFinalTarget: (sectionIndex: Int, pageIndex: Int, navHidden: Bool)? = {
            if let pending = pendingChainedCommit {
                return pending.kind == .sameSection ? (pending.sectionIndex, pending.targetPage, pending.direction > 0) : nil
            }
            if inFlightJSCommitTask != nil {
                return inFlightSameSectionCommitTarget
            }
            return nil
        }()
        let pipelineAlreadyLandsOnBasePage = pipelineFinalTarget?.sectionIndex == session.sectionIndex
            && pipelineFinalTarget?.pageIndex == session.page
            && pipelineFinalTarget?.navHidden == session.sourceNavHidden
        let needsBasePageCommit: Bool = {
            if session.ownsLiveUnderneathJump { return true }
            guard invalidation.purge == nil, session.hasDeferredIntermediateCommit else {
                return false
            }
            if inFlightJSCommitTask != nil || pendingChainedCommit != nil {
                return !pipelineAlreadyLandsOnBasePage
            }
            guard let state = knownState, state.context.sectionIndex == session.sectionIndex else {
                return false
            }
            return state.pageIndex != session.page || state.liveNavHidden != session.sourceNavHidden
        }()
        if needsBasePageCommit {
            // Either a live-underneath jump superseded the prior commit, or earlier
            // rapid-chained turns deferred their intermediate JS commits. Re-commit
            // `session.page` behind an opaque cover so cancelling never snaps back 2+ pages.
            restoreInFlightCommitCover(from: session)
            enqueueChainedCommit(PendingChainedCommit(
                sessionSeq: session.seq,
                sectionIndex: session.sectionIndex,
                targetPage: session.page,
                direction: session.sourceNavHidden ? 1 : -1,
                kind: .sameSection,
                context: session.commitContext,
                sourceNavHidden: activeSession?.sourceImageNavHidden ?? session.sourceNavHidden
            ))
            return
        }
        if inFlightJSCommitTask != nil || pendingChainedCommit != nil {
            restoreInFlightCommitCover(from: session)
            return
        }
        let allowHarvest = endActiveSession(hideOverlay: true)
        if !replayPendingBeginIfAvailable(), allowHarvest, knownState?.enabled == true {
            schedulePostTurnHarvest()
        }
    }

    private func cancelOrRestoreSessionForInterruption(_ session: ActiveSession) {
        if session.isNativeChained {
            rollbackCancelledChainedSession(session)
        } else {
            cancelSessionAndNotifyJS(seq: session.seq, notifyJS: true)
        }
    }

    private func cancelDisplayPreparationTasks() {
#if os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard()
#endif
        for task in displayPreparationTasks.values {
            task.cancel()
        }
        displayPreparationTasks.removeAll()
        preparedDisplayEntryIDs.removeAll()
    }

    private func cancelDisplayPreparationTasks(for entryIDs: [UInt64]) {
#if os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard(entryIDs)
#endif
        for entryID in entryIDs {
            displayPreparationTasks.removeValue(forKey: entryID)?.cancel()
            preparedDisplayEntryIDs.remove(entryID)
        }
    }

    private func recordTravelDirection(_ direction: Int, resetStreakToFull: Bool = false) {
        let normalized = direction >= 0 ? 1 : -1
        if resetStreakToFull {
            harvestTurnCadence = HarvestTurnCadence()
        } else {
            harvestTurnCadence.record(direction: normalized, at: CACurrentMediaTime())
        }
        if normalized == preferredHarvestDirection {
            preferredHarvestDirectionStreak = resetStreakToFull
                ? 2
                : min(2, preferredHarvestDirectionStreak + 1)
        } else {
            preferredHarvestDirection = normalized
            preferredHarvestDirectionStreak = resetStreakToFull ? 2 : 1
        }
    }

    @discardableResult
    private func storeInRingBuffer(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        anchorPage: Int? = nil,
        maxNeighbors: Int? = nil
    ) -> UInt64? {
        let resolvedMaxNeighbors = maxNeighbors ?? activeMaxNeighborSnapshots()
        let stored = ringBuffer.store(
            image,
            for: key,
            anchorPage: anchorPage,
            maxNeighbors: resolvedMaxNeighbors
        )
        let evicted = ringBuffer.lastEvictedEntryIDs
        if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
        guard stored else { return nil }
        return ringBuffer.lastStoredEntryID
    }

    @discardableResult
    private func storeInRingBuffer(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        in slot: EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.Slot
    ) -> UInt64? {
        let stored = ringBuffer.store(image, for: key, in: slot)
        let evicted = ringBuffer.lastEvictedEntryIDs
        if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
        guard stored else { return nil }
        return ringBuffer.lastStoredEntryID
    }

    private func activeMaxNeighborSnapshots(for webView: EnhancedWKWebView? = nil) -> Int {
        let resolvedWebView = webView ?? host?.webView
        let pixelCount: Double = {
#if os(iOS)
            let screen = resolvedWebView?.window?.screen ?? UIScreen.main
            let scale = screen.scale
            if let bounds = resolvedWebView?.bounds, bounds.width >= 2, bounds.height >= 2 {
                return Double(bounds.width) * Double(bounds.height) * Double(scale * scale)
            }
            let screenBounds = screen.bounds
            return Double(screenBounds.width) * Double(screenBounds.height) * Double(scale * scale)
#elseif os(macOS)
            guard let resolvedWebView else { return 0 }
            let bounds = resolvedWebView.bounds
            let scale = resolvedWebView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            return Double(bounds.width) * Double(bounds.height) * Double(scale * scale)
#endif
        }()
        return EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.recommendedMaxNeighborSnapshots(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            viewportPixelCount: pixelCount
        )
    }

    private func promoteRingBufferToPage(
        _ newPage: Int,
        context: EBookSlideSnapshotContext,
        preferredDirection: Int,
        directionStreak: Int
    ) {
        let evicted = ringBuffer.pruneToWindow(
            around: newPage,
            context: context,
            preferredDirection: preferredDirection,
            directionStreak: directionStreak,
            maxNeighbors: activeMaxNeighborSnapshots()
        )
        if ringBuffer.isEmpty {
            cancelDisplayPreparationTasks()
        } else if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
    }

#if os(iOS)
    private func prepareCurlWindow(around page: Int, context: EBookSlideSnapshotContext) {
        guard let renderer = (overlayView as? SlideTransitionOverlayView)?.prepareCurlRenderer() else { return }
        // Forward curls use the current sheet, backward curls the previous.
        // The next page is useful for chaining when all three fit in memory.
        let entries = ringBuffer.entriesWithin(radius: 1, of: page, context: context)
            .filter { preparedDisplayEntryIDs.contains($0.entryID) }
            .sorted { abs($0.key.pageIndex - page) < abs($1.key.pageIndex - page) }
        renderer.textures.prepareWindow(entries.map { (image: $0.image, entryID: $0.entryID) })
    }
#endif

    private func prepareNearWindowEntriesForDisplay(
        around anchorPage: Int,
        context: EBookSlideSnapshotContext
    ) {
#if os(iOS)
        prepareCurlWindow(around: anchorPage, context: context)
        let radius = EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.displayPreparationRadius
        let nearEntries = ringBuffer.entriesWithin(radius: radius, of: anchorPage, context: context)
        for entry in nearEntries {
            guard !preparedDisplayEntryIDs.contains(entry.entryID),
                  displayPreparationTasks[entry.entryID] == nil else {
                continue
            }
            scheduleBackgroundDisplayPreparation(for: entry.image, key: entry.key, entryID: entry.entryID)
        }
#endif
    }


    private func resolvedSectionEdges(
        from payload: [String: Any]?,
        sectionIndex: Int?,
        totalPages: Int? = nil
    ) -> (hasPrevSection: Bool, hasNextSection: Bool) {
        let matchingState: KnownState? = {
            guard let state = knownState,
                  let sectionIndex,
                  state.context.sectionIndex == sectionIndex else {
                return nil
            }
            if let totalPages, state.context.totalPages != totalPages {
                return nil
            }
            return state
        }()
        let hasPrev = (payload?["hasPrevSection"] as? Bool) ?? matchingState?.hasPrevSection ?? false
        let hasNext = (payload?["hasNextSection"] as? Bool) ?? matchingState?.hasNextSection ?? false
        return (hasPrev, hasNext)
    }

    private func purgeRingBuffer() {
        harvestTurnCadence = HarvestTurnCadence()
        cancelDisplayPreparationTasks()
        ringBuffer.purgeAll()
        pageReads.purgePages()
    }

    func teardown() {
        resetForWebViewChange(reason: "teardown")
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    func resetForWebViewChange(reason: String) {
        pendingHighlightTransition = nil
#if os(iOS)
        clearEndcapChrome(reset: true)
        sheetCornerRadiiSync.reset()
#endif
        cancelChapterPreparation()
        stopDisplayLink()
        cancelIdleHarvest()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        pendingPeekRestoreTask?.cancel()
        pendingPeekRestoreTask = nil
        pendingPeekRestoreTaskID &+= 1
        interruptedHarvestRestoreID = nil
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        pendingTouchNeighborSnapshotTaskID &+= 1
        clearJSDeferredSwipeTask?.cancel()
        clearJSDeferredSwipeTask = nil
        pendingClearJSDeferredSwipe = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        pendingReharvestAfterCurrent = false
        invalidation = DeferredInvalidation()
        pendingForceStateSyncHarvest = false
        pendingBeginAfterProtectedCommit = nil
        preferredHarvestDirection = 1
        preferredHarvestDirectionStreak = 2
        harvestTurnCadence = HarvestTurnCadence()
        clearCommitPipelineState()
        lastConsumedNativeTouchStartEpochMs = 0
        lastNativeChainedTouchEndUptime = 0
        lastNativeChainedTouchEndSectionIndex = nil
        lastCoverLockedAt = 0
        harvestPreflightRetryCount = 0
        _ = harvestGate.cancelForInvalidation()
        harvestGate.markPeekRestored()
        activeSession = nil
        knownState = nil
        chromeLabelsAnchor = nil
        pageReads = EBookSlideReadCache()
        purgeRingBuffer()
        overlayView.resetAndHide()
        setSlideTransitionActivePublished(false)
    }

    func handleViewportResize(newSize _: CGSize) {
        invalidateAndPurge(reason: "viewportResize", rescheduleHarvest: false)
    }

#if os(macOS)
    func handleBackingScaleChanged() {
        invalidateAndPurge(reason: "backingScaleChanged", rescheduleHarvest: knownState?.enabled == true)
    }
#endif

    func handleViewDidAppear() {
        if activeSession == nil, knownState?.enabled == true, needsHarvestForKnownState() {
            scheduleIdleHarvest()
        }
    }

    func handleViewDidDisappear() {
        cancelOrRestoreActiveSessionForInterruption()
        invalidateAndPurge(reason: "viewDidDisappear", rescheduleHarvest: false)
    }

    func invalidateAndPurge(
        reason: String,
        rescheduleHarvest: Bool,
        updatedLiveNavHidden: Bool? = nil,
        preserveEndcapSnapshot: Bool = false
    ) {
        Self.trace("invalidate reason=\(reason) resched=\(rescheduleHarvest) active=\(activeSession != nil) inFlight=\(inFlightJSCommitTask != nil) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
#if os(iOS)
        if !preserveEndcapSnapshot {
            endcapState.invalidateSnapshot()
        }
        if reason == "close" || reason == "destroy" {
            lastConsumedNativeTouchStartEpochMs = 0
            clearEndcapChrome(reset: true)
        } else if reason == "viewportResize" || reason == "viewDidDisappear" || reason == "didEnterBackground" || reason == "pageTurnStyleInstant" {
            clearEndcapChrome(reset: false)
        }
#endif
        if reason == "navHiddenChanged" {
            // Invalidate the current image immediately. Neighbor images
            // remain usable as fallbacks until the new paint is captured.
            guard activeSession == nil, inFlightJSCommitTask == nil, pendingChainedCommit == nil else {
                invalidation.invalidatePage(knownState?.pageIndex, liveNavHidden: updatedLiveNavHidden)
                return
            }
            invalidation.currentPage = nil
            cancelHarvest(restorePeekIfNeeded: true)
            harvestPreflightRetryCount = 0
            if let updatedLiveNavHidden, let existing = knownState {
                knownState = existing.updating(liveNavHidden: updatedLiveNavHidden)
            }
            if let currentPage = knownState?.pageIndex,
               let removedID = ringBuffer.removeEntry(forPage: currentPage) {
                cancelDisplayPreparationTasks(for: [removedID])
            }
            if rescheduleHarvest, knownState?.enabled == true {
                scheduleIdleHarvest()
            }
            return
        }
        if reason == "viewportResize" {
            if let session = activeSession, session.commitOverlappedSettle {
                // The captured page turns with the old width, so lock it to the
                // resized viewport while the already dispatched navigation finishes.
                invalidation.purge = .init(reschedule: rescheduleHarvest, clearKnownState: true)
                if let pending = pendingBeginAfterProtectedCommit {
                    pendingBeginAfterProtectedCommit = nil
                    dispatchJSCancelOnly(seq: pending.seq)
                }
#if os(iOS)
                touchTracker?.invalidateTouchTarget()
#endif
                if session.isSettling {
                    stopDisplayLink()
                    finishDisplayLinkSettle()
                }
                return
            }
        }
#if os(iOS)
        touchTracker?.invalidateTouchTarget()
#endif
        let isDestructiveInvalidation = reason == "viewportResize"
            || reason == "pageTurnStyleInstant"
            || reason == "close"
            || reason == "destroy"
            || reason == "disabled"
        if (activeSession != nil || inFlightJSCommitTask != nil || pendingChainedCommit != nil)
            && !isDestructiveInvalidation {
            if reason == "didEnterBackground" || reason == "didHide" || reason == "viewDidDisappear" {
                inputInterruptedDuringCommit = true
                if let pending = pendingBeginAfterProtectedCommit {
                    pendingBeginAfterProtectedCommit = nil
                    dispatchJSCancelOnly(seq: pending.seq)
                }
            }
            invalidation.requestPurge(reschedule: rescheduleHarvest)
            return
        }
        invalidation = DeferredInvalidation()
        pendingForceStateSyncHarvest = false
        var skipPeekScrollRestore = false
        if isDestructiveInvalidation {
            if reason == "viewportResize" {
                knownState = nil
            }
            clearCommitPipelineState()
            if let session = activeSession {
                skipPeekScrollRestore = session.shouldCommit && session.isLiveUnderneathRevealed
                endActiveSession(hideOverlay: true, skipPeekScrollRestore: skipPeekScrollRestore)
                if session.seq > 0 && !session.jsCommitCompleted {
                    dispatchJSCancelOnly(seq: session.seq)
                }
            } else {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
            }
        }
        let hasActiveWork = harvestGate.isHarvesting || harvestGate.isPeekActive || pendingPeekRestoreTask != nil
        if ringBuffer.isEmpty && !hasActiveWork {
            cancelDisplayPreparationTasks()
            if !rescheduleHarvest {
                cancelIdleHarvest()
                pendingReharvestAfterCurrent = false
            } else if activeSession == nil, knownState?.enabled == true, idleHarvestTask == nil {
                scheduleIdleHarvest()
            }
            return
        }
#if DEBUG
        Self.debugLogger.debug("invalidate reason=\(reason, privacy: .public) reschedule=\(rescheduleHarvest)")
#endif
        cancelHarvest(restorePeekIfNeeded: !skipPeekScrollRestore)
        harvestPreflightRetryCount = 0
        if let pending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        purgeRingBuffer()
        if rescheduleHarvest, knownState?.enabled == true {
            scheduleIdleHarvest()
        }
    }

    func handleMessage(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard let action = body["action"] as? String else { return }
        switch action {
#if os(iOS)
        case "endcapSlide":
            handleEndcapSlide(body, in: webView)
        case "touchTarget":
            handleTouchTarget(body, webView: webView)
#endif
        case "begin":
            handleBegin(body, webView: webView)
        case "update":
            handleJSUpdate(body)
        case "finish":
            handleJSFinish(body)
        case "preempt":
            handleJSPreempt(body)
        case "cancel":
            let seq = (body["seq"] as? NSNumber)?.intValue
            let force = (body["force"] as? Bool) ?? false
            if let pending = pendingBeginAfterProtectedCommit,
               (seq == nil || seq == pending.seq) {
                pendingBeginAfterProtectedCommit = nil
            }
            if seq == nil && force {
                clearCommitPipelineState()
            }
            if let session = activeSession,
               (seq == nil || seq == session.seq) {
                let canCancelUntargeted = seq == nil
                    && (force || (!session.commitOverlappedSettle && !session.isNativeChained
                        && inFlightJSCommitTask == nil && pendingChainedCommit == nil))
                let canCancelTargeted = seq != nil && !session.isProtectedFromCancellation
                if canCancelUntargeted || canCancelTargeted {
                    let allowHarvest = endActiveSession(hideOverlay: true)
                    if allowHarvest, knownState?.enabled == true {
                        scheduleIdleHarvest()
                    }
                }
            } else if seq == nil && force {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
                let allowHarvest = drainPendingPurgeIfIdle()
                if allowHarvest, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
            }
        case "coverSettled":
            let seq = (body["seq"] as? NSNumber)?.intValue
            if let session = activeSession,
               !session.commitOverlappedSettle,
               (seq == session.seq
                || (seq == nil && !session.isNativeChained && inFlightJSCommitTask == nil && pendingChainedCommit == nil)) {
                let allowHarvest = endActiveSession(hideOverlay: true)
                if allowHarvest, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
            }
        case "pageUndoOffered":
            // Highlight hydration withheld stateReady. Accept only metadata for
            // our exact visible layout, without scheduling or certifying pixels.
            guard host?.webView === webView, let state = knownState,
                  let sample = PageReadSample(body), pageReads.acceptsOffer(sample),
                  body["packageURL"] as? String == state.context.packageURL,
                  body["presentationSignature"] as? String == state.context.presentationSignature,
                  (body["sectionIndex"] as? NSNumber)?.intValue == state.context.sectionIndex,
                  (body["totalPages"] as? NSNumber)?.intValue == state.context.totalPages,
                  (body["pageIndex"] as? NSNumber)?.intValue == state.pageIndex else { return }
            stateReadyRevision &+= 1
            updatePageUndoSequence(sample.undoSequence)
            recordCurrentPageReadState(sample, pageIndex: state.pageIndex, context: state.context,
                                       trackingSignature: state.trackingSignature, source: .offerBeforePaint)
            if invalidation.tracking?.context == state.context {
                invalidation.tracking?.samples[state.pageIndex] = sample
            }
        case "pageUndoRetired":
            guard host?.webView === webView, pageUndoSequence != 0,
                  let packageURL = body["packageURL"] as? String, packageURL == knownState?.context.packageURL,
                  (body["pageUndoSequence"] as? NSNumber)?.uint64Value == pageUndoSequence else { return }
            stateReadyRevision &+= 1 // Fence a preflight sampled before retirement.
            updatePageUndoSequence(0)
        case "stateReady":
            handleStateReady(body, webView: webView)
        case "invalidate":
            let reschedule = (body["reschedule"] as? Bool) ?? false
            let reason = (body["reason"] as? String) ?? "jsInvalidate"
            let liveNavHidden = body["liveNavHidden"] as? Bool
            if reason == "pageTurnStyleInstant" || reason == "close" || reason == "destroy" {
                knownState = nil
            }
            invalidateAndPurge(
                reason: reason,
                rescheduleHarvest: reschedule,
                updatedLiveNavHidden: liveNavHidden
            )
        default:
            break
        }
    }

    // Undo is a native control. Retire its cached eligibility without
    // recapturing the WebKit images or discarding confirmed read markers.
    private func updatePageUndoSequence(_ sequence: UInt64) {
        guard pageUndoSequence != sequence else { return }
        if pageUndoSequence != 0 {
            chromeLabelsAnchor?.chrome.retireMarkReadUndo()
            overlayView.retireMarkReadUndoAppearance()
#if os(iOS)
            endcapState.retireMarkReadUndo()
#endif
        }
        pageReads.setUndoSequence(sequence)
    }

    private func handleStateReady(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard host?.webView === webView else { return }
        stateReadyRevision &+= 1
        let enabled = (body["enabled"] as? Bool) ?? true
        guard enabled else {
            let isBookEndcapDisable = (body["reason"] as? String) == "book-endcap"
            knownState = nil
            invalidateAndPurge(
                reason: "disabled",
                rescheduleHarvest: false,
                preserveEndcapSnapshot: isBookEndcapDisable
            )
            return
        }
        let packageURL = (body["packageURL"] as? String) ?? ""
#if os(iOS)
        if let overlay = overlayView as? SlideTransitionOverlayView {
            let needsForce = knownState == nil
                || knownState?.context.packageURL != packageURL
                || sheetCornerRadiiSync.lastWebView !== webView
            sheetCornerRadiiSync.syncIfRelevant(
                overlay.resolvedSheetCornerRadii,
                in: webView,
                force: needsForce
            )
        }
#endif
        let sectionIndex = (body["sectionIndex"] as? NSNumber)?.intValue ?? 0
        let pageIndex = (body["pageIndex"] as? NSNumber)?.intValue ?? 1
        let totalPages = (body["totalPages"] as? NSNumber)?.intValue ?? 0
        let liveNavHidden = (body["liveNavHidden"] as? Bool) ?? false
        let presentationSignature = (body["presentationSignature"] as? String) ?? ""
        let trackingSignature = (body["trackingSignature"] as? String) ?? ""
        let sample = PageReadSample(body)
        updatePageUndoSequence((body["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0)
        let trackingReuse: TrackingSnapshotReuse? = {
            guard let payload = body["trackingReuse"] as? [String: Any],
                  let from = payload["from"] as? String,
                  let tokens = payload["tokens"] as? [Int], !tokens.isEmpty, tokens.count <= 24 else {
                return nil
            }
            return TrackingSnapshotReuse(from: from, tokens: Set(tokens))
        }()
        let themeBackground = (body["themeBackground"] as? String) ?? ""
        let reading = (body["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let sectionEdges = resolvedSectionEdges(from: body, sectionIndex: sectionIndex)
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        let context = EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSize: webView.bounds.size
        )
        // A destination publication may precede the commit response. Invalidate
        // touches at the actual context change, once per handoff.
#if os(iOS)
        let previousContext = activeSession?.publishedChapterContext ?? knownState?.context
        if let previousContext, previousContext != context {
            touchTracker?.invalidateTouchTarget()
        }
#endif
        if activeSession?.kind == .crossChapter, activeSession?.jsCommitDispatched == true {
            activeSession?.publishedChapterContext = context
        }
        let isIdle = activeSession == nil && inFlightJSCommitTask == nil && pendingChainedCommit == nil
        if isIdle {
            Self.trace("stateReady idle p=\(pageIndex)/\(totalPages) s=\(sectionIndex) navH=\(liveNavHidden) trackSig=\(trackingSignature) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            invalidation.requiresStateSync = false
            invalidation.tracking = nil
            pendingForceStateSyncHarvest = false
            let previousIsRead = pageReads.lastReadBit(for: pageIndex, context: context)
            retainTrackingSnapshots(trackingReuse, context: context, trackingSignature: trackingSignature)
            if let previous = knownState {
                if previous.context == context {
                    let delta = pageIndex - previous.pageIndex
                    if delta == 1 || delta == -1 {
                        recordTravelDirection(delta)
                    } else if delta != 0 {
                        harvestTurnCadence = HarvestTurnCadence()
                    }
                } else {
                    harvestTurnCadence = HarvestTurnCadence()
                    if previous.context.packageURL == context.packageURL,
                       previous.context.sectionIndex != context.sectionIndex {
                        let sectionDelta = context.sectionIndex - previous.context.sectionIndex
                        if sectionDelta == 1 || sectionDelta == -1 {
                            recordTravelDirection(sectionDelta, resetStreakToFull: true)
                        }
                    }
                }
            }
            let maxNeighbors = activeMaxNeighborSnapshots(for: webView)
            let evictedEntryIDs = ringBuffer.pruneToWindow(
                around: pageIndex,
                context: context,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak,
                maxNeighbors: maxNeighbors
            )
            if ringBuffer.isEmpty {
                cancelDisplayPreparationTasks()
            } else if !evictedEntryIDs.isEmpty {
                cancelDisplayPreparationTasks(for: evictedEntryIDs)
            }
            prepareNearWindowEntriesForDisplay(around: pageIndex, context: context)
            knownState = KnownState(
                context: context,
                pageIndex: pageIndex,
                liveNavHidden: liveNavHidden,
                trackingSignature: trackingSignature,
                themeBackground: themeBackground,
                enabled: true,
                reading: reading,
                hasPrevSection: hasPrevSection,
                hasNextSection: hasNextSection
            )
            recordCurrentPageReadState(sample, pageIndex: pageIndex, context: context,
                                       trackingSignature: trackingSignature, previousIsRead: previousIsRead)
            scheduleHarvestForKnownPage(
                maxNeighbors: maxNeighbors,
                immediateDelayNanoseconds: Self.idleHarvestDelayNanoseconds
            )
        } else {
            Self.trace("stateReady busy p=\(pageIndex)/\(totalPages) s=\(sectionIndex) navH=\(liveNavHidden) trackSig=\(trackingSignature) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            let knownContextDiffers = knownState.map { $0.context != context } ?? false
            let ringBufferContextDiffers = ringBuffer.cachedContext.map { $0 != context } ?? false
            if knownState?.context == context, !ringBufferContextDiffers,
               knownState?.trackingSignature == trackingSignature {
                recordCurrentPageReadState(sample, pageIndex: pageIndex, context: context, trackingSignature: trackingSignature)
            }
            if knownContextDiffers || ringBufferContextDiffers {
                invalidation.requestPurge()
                if knownContextDiffers && !inputInterruptedDuringCommit {
                    invalidation.purge?.reschedule = true
                }
            } else if knownState == nil
                || knownState?.trackingSignature != trackingSignature
                || trackingReuse != nil
                || knownState?.liveNavHidden != liveNavHidden {
                invalidation.requiresStateSync = true
                if knownState?.trackingSignature != trackingSignature || trackingReuse != nil {
                    if invalidation.tracking?.signature != trackingSignature
                        || invalidation.tracking?.context != context {
                        var reuse = trackingReuse
                        if let deferred = invalidation.tracking, deferred.context == context {
                            reuse = nil
                            if let earlier = deferred.reuse,
                               let latest = trackingReuse, deferred.signature == latest.from {
                                reuse = TrackingSnapshotReuse(
                                    from: earlier.from, tokens: earlier.tokens.intersection(latest.tokens)
                                )
                            }
                        }
                        invalidation.tracking = DeferredTrackingUpdate(
                            context: context, signature: trackingSignature, reuse: reuse
                        )
                    }
                    if let sample {
                        invalidation.tracking?.samples[pageIndex] = sample
                    }
                } else if invalidation.tracking?.context == context {
                    invalidation.tracking = nil
                }
            } else if invalidation.tracking?.context == context {
                invalidation.tracking = nil
            }
        }
    }

    private func handleBegin(
        _ body: [String: Any],
        webView: EnhancedWKWebView,
        isChainedContinuation: Bool = false,
        hasPendingFinish: Bool = false
    ) {
        guard let seq = (body["seq"] as? NSNumber)?.intValue,
              let direction = (body["direction"] as? NSNumber)?.intValue,
              direction == 1 || direction == -1,
              let readingRaw = body["reading"] as? String,
              let reading = EBookSlideReadingDirection(rawValue: readingRaw),
              let kindRaw = body["kind"] as? String,
              let kind = EBookSlideKind(rawValue: kindRaw) else {
            return
        }
        let sectionIndex = (body["sectionIndex"] as? NSNumber)?.intValue ?? knownState?.context.sectionIndex ?? 0
        let page = (body["page"] as? NSNumber)?.intValue ?? knownState?.pageIndex ?? 1
        let targetPage = (body["targetPage"] as? NSNumber)?.intValue ?? (page + direction)
        let totalPages = (body["totalPages"] as? NSNumber)?.intValue ?? knownState?.context.totalPages ?? 0
        let themeBackground = (body["themeBackground"] as? String) ?? knownState?.themeBackground
        let matchingKnownState: KnownState? = {
            guard let state = knownState,
                  state.context.sectionIndex == sectionIndex,
                  state.context.totalPages == totalPages else {
                return nil
            }
            return state
        }()
        let sectionEdges = resolvedSectionEdges(
            from: body,
            sectionIndex: sectionIndex,
            totalPages: totalPages
        )
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        let isTouchHint = (body["isTouch"] as? Bool) ?? true
        let isDeferredTouchFlick = (body["deferredTouchFlick"] as? Bool) ?? false
        let initialProgress = (body["progress"] as? NSNumber)?.doubleValue ?? 0
        if let session = activeSession, session.seq == seq, session.jsCommitDispatched { return }

        guard !inputInterruptedDuringCommit else {
            dispatchJSCancelOnly(seq: seq)
            return
        }
        let followsChapter = activeSession?.kind == .crossChapter && activeSession?.jsCommitDispatched == true
        let followsChapterDestination = followsChapter && sectionIndex != activeSession?.sectionIndex
        let nativeOwnsSlide = activeSession?.isNativeChained == true && !followsChapter
        let cooldownMatchesSection = lastNativeChainedTouchEndSectionIndex.map { $0 == sectionIndex } ?? true
        // Compare the WebKit timestamp we claimed, not the time the delayed begin arrived.
        let touchEpoch = (body["touchStartEpochMs"] as? NSNumber).flatMap {
            $0.doubleValue.isFinite && $0.doubleValue > 0 ? $0.doubleValue : nil
        }
        let alreadyConsumedFlick: Bool
        if let epoch = touchEpoch {
            alreadyConsumedFlick = epoch <= lastConsumedNativeTouchStartEpochMs
        } else {
            alreadyConsumedFlick = !followsChapterDestination
                && cooldownMatchesSection && lastNativeChainedTouchEndUptime > 0
                && (CACurrentMediaTime() - lastNativeChainedTouchEndUptime) <= Self.deferredTouchFlickCooldownSeconds
        }
        // A native turn still owns all other touch input. A fresh contact
        // resumed from the landing page can wait for the commit receipt.
        let canWaitForNativeCommit = touchEpoch != nil && activeSession?.jsCommitDispatched == true
        if (isTouchHint || isDeferredTouchFlick) && (
            currentTouchOwnedByNativeChain
            || (nativeOwnsSlide && !canWaitForNativeCommit)
            || (isDeferredTouchFlick && pendingChainedCommit != nil)
            || ((isDeferredTouchFlick || touchEpoch != nil) && alreadyConsumedFlick)
        ) {
            dispatchJSCancelOnly(seq: seq)
            return
        }

#if os(iOS)
        let tracker = touchTracker
        let endedFlick = isTouchHint && tracker?.hasActiveTouch != true
            ? tracker?.recentEndedTouch(withinMs: 400)
            : nil
        let touchOwned = isTouchHint && (tracker?.hasActiveTouch == true || endedFlick != nil)
        // A held drag can be released or replaced while the previous turn is
        // committing. Recheck the original DOM contact at admission and replay.
        if isTouchHint, let touchEpoch {
            let dx = endedFlick.map { $0.endX - $0.startX }
                ?? tracker.map { $0.latestX - $0.startX } ?? 0
            let confirmedEpoch = endedFlick?.eligibleTargetEpochMs
                ?? (tracker?.hasActiveTouch == true ? tracker?.eligibleTouchStartEpochMs(for: dx) : nil)
            let expectsLeft = reading == .ltr ? direction > 0 : direction < 0
            guard confirmedEpoch == touchEpoch, (dx < 0) == expectsLeft,
                  canClaimNativeSlideTouch(isReplayingEndedTouch: endedFlick != nil) else {
                dispatchJSCancelOnly(seq: seq)
                return
            }
        }
        if isTouchHint && !touchOwned && !hasPendingFinish {
            // JS won't send `finish` for touch-originated drags, so if UIKit does not own an
            // active or recently-ended touch, cancel immediately without disturbing any active
            // session, native lookup, or background harvest work.
#if DEBUG
            Self.debugLogger.debug(
                "begin aborted (touch not owned) seq=\(seq) s=\(sectionIndex) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue, privacy: .public)"
            )
#endif
            dispatchJSCancelOnly(seq: seq)
            return
        }
#else
        let touchOwned = false
#endif

        // WebKit can release a new gesture before either kind of commit
        // replies, even after coverSettled retired the original session.
        // Validate its source now and again against the actual landing on replay.
        let awaitingCommit = activeSession?.isProtectedFromCancellation == true
            || inFlightJSCommitTask != nil || pendingChainedCommit != nil
        if awaitingCommit, activeSession?.seq != seq {
            let destination: PendingBeginRequest.Destination?
            if followsChapter {
                destination = followsChapterDestination ? .chapter : nil
            } else if let session = activeSession {
                destination = session.kind == .sameSection && !session.jsCommitRejected
                    && session.sectionIndex == sectionIndex && session.targetPage == page
                    && session.totalPages == totalPages ? .sameSection : nil
            } else if let pending = pendingChainedCommit {
                destination = pending.kind == .sameSection && pending.sectionIndex == sectionIndex
                    && pending.targetPage == page ? .sameSection : nil
            } else if let target = inFlightSameSectionCommitTarget {
                destination = target.sectionIndex == sectionIndex && target.pageIndex == page ? .sameSection : nil
            } else {
                destination = sectionIndex != knownState?.context.sectionIndex ? .chapter : nil
            }
            guard let destination, host?.webView === webView,
                  destination == .chapter || invalidation.purge == nil else {
                dispatchJSCancelOnly(seq: seq)
                return
            }
            if let pending = pendingBeginAfterProtectedCommit {
                if pending.seq == seq { return }
                dispatchJSCancelOnly(seq: pending.seq)
            }
            pendingBeginAfterProtectedCommit = PendingBeginRequest(
                seq: seq, body: body, webView: webView, requiredDestination: destination
            )
            preemptForPendingChapterBegin()
            return
        }

        if let state = matchingKnownState {
            knownState = state.updating(
                themeBackground: themeBackground ?? state.themeBackground,
                reading: reading,
                hasPrevSection: hasPrevSection,
                hasNextSection: hasNextSection
            )
        }

        // Stop any pending idle harvest; if a peek was mid-flight keep restoring behind the overlay.
        cancelIdleHarvest()
        interruptHarvestForSlide(showTouchPeekCurtainOnRestore: true)

        // Immediately cancel native lookup recognizer and clear any pressed segment outline on Frame 0.
        host?.cancelNativeLookupForSlidePageTurn()

        if let previousSession = activeSession,
           previousSession.seq != seq {
            cancelChapterPreparation()
            dispatchJSCancelOnly(seq: previousSession.seq)
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            var keepSlideLayersUntilPeekRestore = false
            if pendingPeekRestoreTask != nil {
                if overlayView.curtainImage == nil,
                   let touchPeekCurtain = activeTouchPeekCurtainImage {
                    overlayView.showCurtain(touchPeekCurtain)
                } else if overlayView.curtainImage == nil {
                    if !previousSession.awaitingCurrentSnapshot {
                        overlayView.lockCommittedCover(
                            direction: Self.coverLockDirectionForCurrentPage(
                                direction: previousSession.direction,
                                kind: previousSession.kind
                            )
                        )
                    }
                    keepSlideLayersUntilPeekRestore = true
                }
            }
            activeTouchPeekCurtainImage = nil
            if let stalePending = pendingBeginAfterProtectedCommit {
                pendingBeginAfterProtectedCommit = nil
                if stalePending.seq != seq {
                    dispatchJSCancelOnly(seq: stalePending.seq)
                }
            }
            harvestPreflightRetryCount = 0
            activeSession = nil
            stopDisplayLink()
            if !keepSlideLayersUntilPeekRestore {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
            }
        } else {
            stopDisplayLink()
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil

        let width = max(1, webView.bounds.width)
        let paper = resolvePaperStyle(themeBackground: themeBackground, webView: webView)
        let resolvedPaperRGBA = paper.rgba
        let paperLiftMax = paper.liftMax
        let isNearBlackPaper = paper.isNearBlack

        let lookupContext = matchingKnownState?.context

        let currentResolution = resolveCurrentPageSnapshot(
            forPage: page,
            context: lookupContext,
            requiredNavHidden: knownState?.liveNavHidden,
            requiredTrackingSignature: knownState?.trackingSignature,
            fallbackToCurtainImage: true,
            webView: webView
        )
        let currentMatchesExactTracking = currentResolution.isExactMatch
        let currentImage = currentResolution.image
        let currentFallbackView = currentResolution.fallbackView

        let sourceNavHidden = matchingKnownState?.liveNavHidden ?? knownState?.liveNavHidden ?? false
        let neighborResolution = resolveNeighborSnapshot(
            forPage: targetPage,
            sourceNavHidden: sourceNavHidden,
            kind: kind,
            context: lookupContext,
            requiredTrackingSignature: matchingKnownState?.trackingSignature
        )
        let neighborImage = neighborResolution.image
#if os(iOS)
        let neighborNeedsLiveRefresh = !neighborResolution.isExactMatch
#endif

#if os(iOS)
        let startX: CGFloat = {
            if let tracker, tracker.hasActiveTouch {
                return EBookSlideGeometry.adjustedDragOriginX(
                    startX: tracker.startX,
                    currentX: tracker.latestX
                )
            }
            if let endedFlick {
                return EBookSlideGeometry.adjustedDragOriginX(
                    startX: endedFlick.startX,
                    currentX: endedFlick.endX
                )
            }
            return 0
        }()
        let liveProgress: Double = {
            let sign: Double = reading == .rtl ? 1 : -1
            if let tracker, tracker.hasActiveTouch {
                let signed = sign * Double(tracker.latestX - startX) / Double(width)
                return max(0, min(1, signed * Double(direction)))
            }
            if let endedFlick {
                let signed = sign * Double(endedFlick.endX - startX) / Double(width)
                return max(0, min(1, signed * Double(direction)))
            }
            return max(0, min(1, initialProgress))
        }()
#else
        let startX: CGFloat = 0
        let liveProgress = max(0, min(1, initialProgress))
#endif

        var session = ActiveSession(
            seq: seq,
            sectionIndex: sectionIndex,
            page: page,
            targetPage: targetPage,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            startX: startX,
            width: width,
            baseProgress: 0,
            progress: liveProgress,
            isTouchDriven: touchOwned,
            cachedSettleTrackingSignature: currentMatchesExactTracking && neighborResolution.isExactMatch
                ? matchingKnownState?.trackingSignature : nil,
            commitContext: lookupContext,
            sourceNavHidden: sourceNavHidden,
            sourceImageNavHidden: currentResolution.capturedNavHidden,
            sourceImage: currentFallbackView == nil ? currentImage : nil,
            sourceImageTrackingSignature: currentMatchesExactTracking ? matchingKnownState?.trackingSignature : nil,
            destinationImage: neighborImage,
            destinationImageNavHidden: neighborResolution.capturedNavHidden
        )

        let needsOnDemandCurrent: Bool = {
#if os(macOS)
            return currentImage == nil
#else
            return false
#endif
        }()
        // A forward command (including Mark & Advance) can use the same live
        // destination as a finger drag. The source already covers WebKit, so
        // avoid capturing both pages serially before starting the animation.
        #if os(iOS)
        let canRevealLiveDestination = !touchOwned && !isTouchHint && direction > 0
            && initialProgress <= 0.01 && kind == .sameSection && neighborImage == nil
            && (currentMatchesExactTracking || currentFallbackView != nil)
            && !harvestGate.isPeekActive && pendingPeekRestoreTask == nil
            && !Self.isReduceMotionEnabled
        #else
        let canRevealLiveDestination = false
        #endif
        let needsOnDemandNeighbor: Bool = !touchOwned && !canRevealLiveDestination
            && initialProgress <= 0.01
            && kind == .sameSection
            && !neighborResolution.isExactMatch
            && EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages)

        if (needsOnDemandCurrent || needsOnDemandNeighbor),
           !harvestGate.isPeekActive,
           pendingPeekRestoreTask == nil,
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2 {
            let capturedPreSlideChrome = host?.slideChromeLabels
            session.markAwaitingCurrentSnapshot()
            activeSession = session
            scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
            pendingBeginSnapshotTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                var resolvedCurrent = currentImage
                var resolvedCurrentNavHidden = currentResolution.capturedNavHidden
                if resolvedCurrent == nil {
                    resolvedCurrentNavHidden = self.knownState?.liveNavHidden ?? sourceNavHidden
                    resolvedCurrent = await self.takeFullBoundsSnapshot(of: webView)
                    guard !Task.isCancelled,
                          self.activeSession?.seq == seq,
                          self.activeSession?.awaitingCurrentSnapshot == true else {
                        return
                    }
                    if let resolvedCurrent,
                       let ctx = lookupContext,
                       self.invalidation.currentPage == nil {
                        let key = EBookSlideSnapshotCacheKey(
                            context: ctx,
                            pageIndex: page,
                            capturedNavHidden: resolvedCurrentNavHidden ?? sourceNavHidden,
                            trackingSignature: self.knownState?.trackingSignature ?? ""
                        )
                        _ = self.storeInRingBuffer(resolvedCurrent, for: key, in: .current)
                    }
                }
                var resolvedNeighbor = neighborImage
                var resolvedNeighborNavHidden = neighborResolution.capturedNavHidden
                var startedOnDemandPeek = false
                if needsOnDemandNeighbor,
                   let curtain = resolvedCurrent,
                   self.pendingPeekRestoreTask == nil {
                    if self.harvestGate.isHarvesting && !self.harvestGate.isPeekActive {
                        _ = self.harvestGate.cancelForInvalidation()
                        self.activeHarvestTask?.cancel()
                        self.activeHarvestTask = nil
                    }
                    if !self.harvestGate.isHarvesting,
                       !self.harvestGate.isPeekActive,
                       let peekToken = self.harvestGate.tryBeginHarvest() {
                        if self.harvestGate.markPeekEntered(for: peekToken) {
                            startedOnDemandPeek = true
                            self.overlayView.showCurtain(curtain)
                            CATransaction.flush()
                            let peekResult = await self.callAsyncJS(
                                """
                                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                                    return { ok: false };
                                }
                                return await window.reader.beginSilentSnapshotPeek({
                                    page: page,
                                    simulatedNavHidden: simulatedNavHidden
                                });
                                """,
                                arguments: [
                                    "page": targetPage,
                                    "simulatedNavHidden": sourceNavHidden,
                                ],
                                in: webView
                            ) as? [String: Any]
                            if !Task.isCancelled,
                               self.activeSession?.seq == seq,
                               self.harvestGate.isCurrent(peekToken),
                               (peekResult?["ok"] as? Bool) == true {
                                if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                                    self.recordPageReadState(
                                        pageState,
                                        forPage: targetPage,
                                        context: lookupContext,
                                        trackingSignature: self.knownState?.trackingSignature
                                    )
                                }
#if os(iOS)
                                webView.layoutIfNeeded()
#elseif os(macOS)
                                webView.layoutSubtreeIfNeeded()
#endif
                                if let snapped = await self.takeFullBoundsSnapshot(of: webView),
                                   !Task.isCancelled,
                                   self.activeSession?.seq == seq {
                                    resolvedNeighbor = snapped
                                    resolvedNeighborNavHidden = sourceNavHidden
                                    if let ctx = lookupContext {
                                        let slot: EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.Slot = direction > 0 ? .next : .prev
                                        let key = EBookSlideSnapshotCacheKey(
                                            context: ctx,
                                            pageIndex: targetPage,
                                            capturedNavHidden: sourceNavHidden,
                                            trackingSignature: self.knownState?.trackingSignature ?? ""
                                        )
                                        _ = self.storeInRingBuffer(snapped, for: key, in: slot)
                                    }
                                }
                            }
                        }
                        self.harvestGate.finishHarvest(for: peekToken)
                        if startedOnDemandPeek {
                            // Restore the live DOM asynchronously behind the opaque slide layers;
                            // dispatchJSCompletion awaits pendingPeekRestoreTask before committing.
                            self.triggerPeekRestoreIfNeeded()
                        }
                    }
                }
                guard !Task.isCancelled,
                      var currentSession = self.activeSession,
                      currentSession.seq == seq,
                      currentSession.awaitingCurrentSnapshot else {
                    return
                }
                self.pendingBeginSnapshotTask = nil
                currentSession.sourceImage = currentFallbackView == nil ? resolvedCurrent : nil
                if currentSession.sourceImage != nil {
                    currentSession.sourceImageNavHidden = resolvedCurrentNavHidden
                }
                currentSession.destinationImage = resolvedNeighbor
                currentSession.destinationImageNavHidden = resolvedNeighborNavHidden
                currentSession.markSnapshotReady()
                let deferredFinish = currentSession.pendingFinish
                let wasPreempted = currentSession.preemptRequested
                currentSession.pendingFinish = nil
                self.activeSession = currentSession
                self.overlayView.beginSlide(
                    direction: direction,
                    reading: reading,
                    kind: kind,
                    currentImage: currentFallbackView == nil ? resolvedCurrent : nil,
                    currentFallbackView: currentFallbackView,
                    neighborImage: resolvedNeighbor,
                    paperColor: resolvedPaperRGBA,
                    paperLiftMax: paperLiftMax,
                    isNearBlackPaper: isNearBlackPaper
                )
                self.applyChromeLabelsForSlide(
                    page: page,
                    targetPage: targetPage,
                    sectionIndex: sectionIndex,
                    totalPages: totalPages,
                    direction: direction,
                    hasNextSection: hasNextSection,
                    sourceNavHidden: currentSession.sourceNavHidden,
                    destinationDisplayedNavHidden: currentSession.destinationDisplayedNavHidden,
                    sourceImageNavHidden: currentSession.sourceImageNavHidden,
                    kind: kind,
                    isChainedContinuation: isChainedContinuation,
                    chromeOverride: capturedPreSlideChrome
                )
                self.setSlideTransitionActivePublished(true)
                self.overlayView.updatePose(
                    progress: currentSession.progress,
                    direction: direction,
                    reading: reading,
                    kind: kind
                )
                if let deferredFinish {
                    self.beginSettle(
                        commit: deferredFinish.commit && currentSession.kind != .rubberBand,
                        velocity: deferredFinish.velocity,
                        skipAnimationOverride: wasPreempted
                    )
                }
            }
            return
        }

        overlayView.beginSlide(
            direction: direction,
            reading: reading,
            kind: kind,
            currentImage: currentFallbackView == nil ? currentImage : nil,
            currentFallbackView: currentFallbackView,
            neighborImage: neighborImage,
            paperColor: resolvedPaperRGBA,
            paperLiftMax: paperLiftMax,
            isNearBlackPaper: isNearBlackPaper
        )
        applyChromeLabelsForSlide(
            page: page,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            hasNextSection: hasNextSection,
            sourceNavHidden: session.sourceNavHidden,
            destinationDisplayedNavHidden: session.destinationDisplayedNavHidden,
            sourceImageNavHidden: session.sourceImageNavHidden,
            kind: kind,
            isChainedContinuation: isChainedContinuation
        )
        setSlideTransitionActivePublished(true)
#if DEBUG
        Self.debugLogger.debug(
            "begin seq=\(seq) s=\(sectionIndex) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue, privacy: .public) dir=\(direction) cur=\(currentImage != nil) nbr=\(neighborImage != nil) known=\(self.knownState != nil) touchOwned=\(touchOwned) bg=\(themeBackground ?? "", privacy: .public)"
        )
#endif
        overlayView.updatePose(progress: liveProgress, direction: direction, reading: reading, kind: kind)
        activeSession = session
        Self.trace("begin seq=\(seq) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue) dir=\(direction) curHit=\(currentImage != nil) fallback=\(currentFallbackView != nil) nbrHit=\(neighborImage != nil) touch=\(touchOwned) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
#if os(iOS)
        // If this touch drag started before idle harvest captured the neighbor page:
        // - For forward same-section turns, jump the live WKWebView in ~1 frame behind the opaque
        //   outgoing sheet and reveal it underneath (0 blank-cover hold, works for rapid flicks).
        // - For backward turns (incoming sheet slides on top), capture the neighbor snapshot.
        if touchOwned || canRevealLiveDestination,
           kind == .sameSection,
           neighborNeedsLiveRefresh,
           (currentImage != nil || currentFallbackView != nil),
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2,
           EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            if direction > 0 {
                startLiveUnderneathJump(
                    seq: seq,
                    targetPage: targetPage,
                    lookupContext: lookupContext,
                    curtainFallback: currentImage,
                    webView: webView
                )
            } else {
                startLiveTouchNeighborCapture(
                    seq: seq,
                    direction: direction,
                    targetPage: targetPage,
                    lookupContext: lookupContext,
                    curtainFallback: currentImage,
                    webView: webView
                )
            }
            holdForNeighborPaintIfCapturing(seq: seq)
        }
        if touchOwned && endedFlick == nil {
            startHighFrameRateDisplayLink()
        }

        // If a fast flick already ended in UIKit before JS's `begin` arrived over IPC,
        // compute its real velocity immediately and run the 120Hz CADisplayLink settle.
        if let endedFlick {
            tracker?.consumeEndedTouch()
            if endedFlick.cancelled {
                activeSession?.isTouchDriven = false
                beginSettle(commit: false, velocity: 0)
            } else {
                let sign: Double = reading == .rtl ? 1 : -1
                let velSamples = endedFlick.samples.map { sample in
                    EBookSlideGeometry.VelocitySample(
                        signed: sign * Double(sample.x - endedFlick.startX) / Double(width),
                        timeMs: sample.timeMs
                    )
                }
                let velocity = EBookSlideGeometry.releaseVelocity(
                    samples: velSamples,
                    releaseTimeMs: endedFlick.endTimeMs,
                    direction: direction
                )
                let commit = kind != .rubberBand
                    && EBookSlideGeometry.shouldCommitSlideDrag(
                        progress: activeSession?.progress ?? session.progress,
                        velocity: velocity
                    )
                activeSession?.isTouchDriven = false
                beginSettle(commit: commit, velocity: velocity)
            }
        } else if !session.isTouchDriven {
            scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
        }
#else
        scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
#endif
    }

    private func handleJSUpdate(_ body: [String: Any]) {
        guard let seq = (body["seq"] as? NSNumber)?.intValue,
              let progress = (body["progress"] as? NSNumber)?.doubleValue else {
            return
        }
        let clamped = progress.isFinite ? max(0, min(1, progress)) : 0
        if var pending = pendingBeginAfterProtectedCommit, pending.seq == seq {
            if pending.pendingFinish == nil {
                pending.latestProgress = clamped
                pendingBeginAfterProtectedCommit = pending
            }
            return
        }
        guard var session = activeSession,
              !session.isTouchDriven,
              !session.isSettling,
              !session.covering,
              seq == session.seq else {
            return
        }
        if abs(session.progress - clamped) < 1e-6 { return }
        session.progress = clamped
        activeSession = session
        guard !session.awaitingCurrentSnapshot, !session.waitingForNeighborPaint else { return }
        overlayView.updatePose(
            progress: clamped,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
    }

    private func handleJSFinish(_ body: [String: Any]) {
        let force = (body["force"] as? Bool) ?? false
        guard let seq = (body["seq"] as? NSNumber)?.intValue else {
            return
        }
        let commit = (body["commit"] as? Bool) ?? false
        let velocity = (body["velocity"] as? NSNumber)?.doubleValue
        if var pending = pendingBeginAfterProtectedCommit, pending.seq == seq {
            if pending.pendingFinish == nil || force {
                pending.pendingFinish = PendingFinishRequest(commit: commit, velocity: velocity, force: force)
                pendingBeginAfterProtectedCommit = pending
            }
            return
        }
        guard var session = activeSession,
              (!session.isTouchDriven || force),
              !session.isSettling,
              !session.covering,
              seq == session.seq else {
            return
        }
        if force && session.isTouchDriven {
            session.isTouchDriven = false
            activeSession = session
        }
        if session.awaitingCurrentSnapshot {
            session.pendingFinish = PendingFinishRequest(commit: commit, velocity: velocity, force: force)
            activeSession = session
            return
        }
        beginSettle(commit: commit && session.kind != .rubberBand, velocity: velocity)
    }

    private func handleJSPreempt(_ body: [String: Any]) {
        let seq = (body["seq"] as? NSNumber)?.intValue
        if var pending = pendingBeginAfterProtectedCommit,
           let seq,
           pending.seq == seq {
            pending.preemptRequested = true
            pendingBeginAfterProtectedCommit = pending
            return
        }
        guard var session = activeSession,
              !session.displayLinkCompleted,
              !session.covering else {
            return
        }
        guard seq == nil || seq == session.seq else { return }
        if session.awaitingCurrentSnapshot {
            session.preemptRequested = true
            activeSession = session
            return
        }
        guard session.isSettling else { return }
        session.progress = session.settleEndProgress
        activeSession = session
        overlayView.updatePose(
            progress: session.settleEndProgress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        stopDisplayLink()
        finishDisplayLinkSettle()
    }

    private func cancelPendingPeekRestore(hideCurtain: Bool = true) {
        guard pendingPeekRestoreTask != nil else { return }
        pendingPeekRestoreTask?.cancel()
        pendingPeekRestoreTask = nil
        pendingPeekRestoreTaskID &+= 1
        harvestGate.markPeekRestored()
        if hideCurtain {
            overlayView.hideCurtain()
        }
    }

    private func newerSessionOwnsActivePeek(excludingSeq seq: Int) -> Bool {
        guard let current = activeSession, current.seq != seq else { return false }
        return current.ownsLiveUnderneathJump
            || (pendingTouchNeighborSnapshotTask != nil && harvestGate.isPeekActive)
    }

    private func interruptHarvestForSlide(
        showTouchPeekCurtainOnRestore: Bool = false,
        hideCurtainIfNoRestore: Bool = true,
        cancelTouchNeighborSnapshot: Bool = true
    ) {
        guard harvestGate.isHarvesting || harvestGate.isPeekActive else { return }
        let interruptedIdlePass = activeSession == nil && activeHarvestTask != nil
            && harvestGate.isHarvesting && overlayView.curtainImage != nil
        let needsRestore = harvestGate.cancelForTouchBegan()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        if cancelTouchNeighborSnapshot {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        if needsRestore {
            if showTouchPeekCurtainOnRestore,
               overlayView.curtainImage == nil,
               let touchPeekCurtain = activeTouchPeekCurtainImage {
                overlayView.showCurtain(touchPeekCurtain)
            }
            triggerPeekRestoreIfNeeded()
            if interruptedIdlePass {
                interruptedHarvestRestoreID = pendingPeekRestoreTaskID
            }
        } else if hideCurtainIfNoRestore {
            overlayView.hideCurtain()
        }
    }

    private func resolveCurrentPageSnapshot(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        requiredNavHidden: Bool?,
        requiredTrackingSignature: String?,
        fallbackToCurtainImage: Bool,
        webView: EnhancedWKWebView
    ) -> (image: WebViewSnapshotPlatformImage?, isExactMatch: Bool, fallbackView: AnyObject?, capturedNavHidden: Bool?) {
        // The ring stores a single image per page. Keep its paint metadata
        // even when the live framebuffer is unavailable and we use a soft hit.
        let entry = context.flatMap { ringBuffer.matchingEntry(forPage: pageIndex, context: $0) }
        let isExactMatch = entry.map { entry in
            (requiredNavHidden == nil || requiredNavHidden == entry.key.capturedNavHidden)
                && (requiredTrackingSignature == nil || requiredTrackingSignature == entry.key.trackingSignature)
        } ?? false
        let currentImage = entry?.image ?? (fallbackToCurtainImage ? overlayView.curtainImage : nil)
#if os(iOS)
        // When `current` is missing (e.g., immediate swipe after settle or cross-chapter turn)
        // or its tracking signature is stale, synchronously snapshot the live composited WebView
        // framebuffer (<1ms) so the settled page never blanks out or loses live highlights.
        let fallbackView: AnyObject? = {
            guard currentImage == nil || !isExactMatch else { return nil }
            guard !harvestGate.isPeekActive,
                  pendingPeekRestoreTask == nil,
                  overlayView.isCurtainHidden,
                  webView.window != nil,
                  webView.bounds.width >= 2,
                  webView.bounds.height >= 2 else {
                return nil
            }
            return webView.snapshotView(afterScreenUpdates: false)
        }()
#else
        let fallbackView: AnyObject? = nil
#endif
        return (currentImage, isExactMatch, fallbackView,
                fallbackView == nil ? entry?.key.capturedNavHidden : requiredNavHidden)
    }

    internal func resolveNeighborSnapshot(
        forPage targetPage: Int,
        sourceNavHidden: Bool,
        kind: EBookSlideKind,
        context: EBookSlideSnapshotContext?,
        requiredTrackingSignature: String?
    ) -> (image: WebViewSnapshotPlatformImage?, capturedNavHidden: Bool?, matchesTracking: Bool, isExactMatch: Bool) {
        guard kind == .sameSection, let context,
              let entry = ringBuffer.matchingEntry(forPage: targetPage, context: context) else {
            return (nil, nil, false, false)
        }
        let current = requiredTrackingSignature.map { $0 == entry.key.trackingSignature } ?? true
        let captured = entry.key.capturedNavHidden
        return (entry.image, captured, current, captured == sourceNavHidden && current)
    }

#if os(iOS)
    private static func isNoActivePeekFailure(_ result: [String: Any]?) -> Bool {
        guard let result else { return true }
        switch result["reason"] as? String {
        case "unavailable",
             "navigationInFlight",
             "noDocument",
             "unsettledMetrics",
             "outOfBounds",
             "peekFailed",
             "aborted":
            return true
        default:
            return false
        }
    }

    // A fallback can have the wrong navigation style or stale learning
    // highlights. Keep it covered until the requested refresh finishes.
    // A cache miss has no stale image and can continue animating immediately.
    private func holdForNeighborPaintIfCapturing(seq: Int) {
        guard var session = activeSession, session.seq == seq,
              session.destinationImage != nil, pendingTouchNeighborSnapshotTask != nil else { return }
        session.waitingForNeighborPaint = true
        activeSession = session
        overlayView.updatePose(progress: 0, direction: session.direction, reading: session.reading, kind: session.kind)
    }

    private func finishNeighborPaintCapture(seq: Int) {
        guard var session = activeSession, session.seq == seq, session.waitingForNeighborPaint else { return }
        session.waitingForNeighborPaint = false
        let finish = session.pendingFinish
        session.pendingFinish = nil
        if finish != nil { session.progress = 0 }
        activeSession = session
        if let finish {
            safetyTimeoutTask?.cancel()
            safetyTimeoutTask = nil
            beginSettle(commit: finish.commit, velocity: finish.velocity)
        } else {
            overlayView.updatePose(progress: session.progress, direction: session.direction,
                                   reading: session.reading, kind: session.kind)
        }
    }

    private func installNeighborImage(
        _ image: WebViewSnapshotPlatformImage,
        capturedNavHidden: Bool,
        seq: Int
    ) {
        guard var session = activeSession, session.seq == seq else { return }
        let previousPaint = session.destinationDisplayedNavHidden
        session.destinationImage = image
        session.destinationImageNavHidden = capturedNavHidden
        activeSession = session
        overlayView.updateNeighborImage(image, direction: session.direction)
        if previousPaint != session.destinationDisplayedNavHidden {
            updateNeighborMarkReadLabelIfNeeded(forSession: session)
        }
    }

    private func startLiveUnderneathJump(
        seq: Int,
        targetPage: Int,
        lookupContext: EBookSlideSnapshotContext?,
        curtainFallback: WebViewSnapshotPlatformImage?,
        webView: EnhancedWKWebView
    ) {
        guard let session = activeSession, session.seq == seq else { return }
        let sourceNavHidden = session.sourceNavHidden
        cancelPendingPeekRestore(hideCurtain: true)
        if harvestGate.isHarvesting || harvestGate.isPeekActive {
            _ = harvestGate.cancelForInvalidation()
            activeHarvestTask?.cancel()
            activeHarvestTask = nil
            harvestGate.markPeekRestored()
            overlayView.hideCurtain()
        }
        guard let token = harvestGate.tryBeginHarvest(),
              harvestGate.markPeekEntered(for: token) else {
            return
        }
        if var currentSession = activeSession, currentSession.seq == seq {
            currentSession.didStartLiveUnderneathJump = true
            activeSession = currentSession
        }
        activeTouchPeekCurtainImage = curtainFallback
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTaskID &+= 1
        let taskID = pendingTouchNeighborSnapshotTaskID
        pendingTouchNeighborSnapshotTask = Task { @MainActor [weak self, weak webView] in
            var jumpSucceeded = false
            var jsDidNotEnterPeek = false
            defer {
                if let self {
                    defer {
                        if self.pendingTouchNeighborSnapshotTaskID == taskID {
                            self.pendingTouchNeighborSnapshotTask = nil
                            if !Task.isCancelled { self.finishNeighborPaintCapture(seq: seq) }
                        }
                    }
                    let ownsGate = self.harvestGate.isCurrent(token)
                    self.harvestGate.finishHarvest(for: token)
                    let sessionStillOwnsJump = self.activeSession?.seq == seq
                        && !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false)
                    if jsDidNotEnterPeek {
                        if var currentSession = self.activeSession, currentSession.seq == seq {
                            currentSession.didStartLiveUnderneathJump = false
                            self.activeSession = currentSession
                        }
                        if ownsGate && self.harvestGate.isPeekActive {
                            self.harvestGate.markPeekRestored()
                        }
                    } else if ownsGate && !jumpSucceeded && !sessionStillOwnsJump && self.harvestGate.isPeekActive {
                        self.triggerPeekRestoreIfNeeded()
                    }
                }
            }
            guard let self, let webView,
                  !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  self.activeSession?.jsCommitDispatched != true,
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                jsDidNotEnterPeek = true
                return
            }
            let jumpStart = CACurrentMediaTime()
            let maxNavigationInFlightAttempts = 12
            var jumpResult: [String: Any]?
            var attempts = 0
            while attempts < maxNavigationInFlightAttempts {
                attempts += 1
                guard !Task.isCancelled,
                      self.activeSession?.seq == seq,
                      self.activeSession?.jsCommitDispatched != true,
                      !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                    jsDidNotEnterPeek = true
                    return
                }
                self.activeSession?.liveJumpSentToWebKit = true
                jumpResult = await self.callAsyncJS(
                    """
                    if (typeof window.reader?.beginLiveSlideMissJump !== 'function') {
                        return { ok: false, reason: 'unavailable' };
                    }
                    return await window.reader.beginLiveSlideMissJump({
                        seq: seq,
                        page: page,
                        simulatedNavHidden: simulatedNavHidden
                    });
                    """,
                    arguments: [
                        "seq": seq,
                        "page": targetPage,
                        "simulatedNavHidden": sourceNavHidden,
                    ],
                    in: webView
                ) as? [String: Any]
                if (jumpResult?["ok"] as? Bool) == true {
                    // JS owns the jump even if the task was cancelled during the bridge call.
                    jumpSucceeded = true
                    break
                }
                guard (jumpResult?["reason"] as? String) == "navigationInFlight",
                      attempts < maxNavigationInFlightAttempts else {
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let jumpMs = Int((CACurrentMediaTime() - jumpStart) * 1000.0)
            let ok = (jumpResult?["ok"] as? Bool) == true
            if !ok, Self.isNoActivePeekFailure(jumpResult) {
                jsDidNotEnterPeek = true
            }
            guard !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false),
                  ok else {
                if !ok,
                   !Task.isCancelled,
                   self.activeSession?.seq == seq,
                   self.activeSession?.isLiveUnderneathRevealed != true,
                   self.activeSession?.destinationImage == nil,
                   let ctx = lookupContext,
                   let fallback = self.ringBuffer.matchingEntry(
                       forPage: targetPage,
                       context: ctx,
                       requiredNavHidden: sourceNavHidden
                   ) ?? self.ringBuffer.matchingEntry(forPage: targetPage, context: ctx) {
                    self.installNeighborImage(fallback.image, capturedNavHidden: fallback.key.capturedNavHidden, seq: seq)
                }
                Self.trace("liveJump ABORT seq=\(seq) p=\(targetPage) ms=\(jumpMs) attempts=\(attempts) reason=\(jumpResult?["reason"] ?? "-") ok=\(jumpResult?["ok"] ?? false)")
                return
            }
            // WebKit may finish the jump after the native cover has locked.
            // Keep the successful peek for commit, but never uncover a turn
            // that already dispatched its relocation.
            guard let owner = self.activeSession, !owner.covering, !owner.jsCommitDispatched else { return }
            let pageState = PageReadState(peek: jumpResult, undoSequence: self.pageUndoSequence)
            if let pageState {
                self.recordPageReadState(
                    pageState,
                    forPage: targetPage,
                    context: lookupContext,
                    trackingSignature: self.knownState?.trackingSignature
                )
            }
            if var currentSession = self.activeSession, currentSession.seq == seq {
                let previousPaint = currentSession.destinationDisplayedNavHidden
                currentSession.isLiveUnderneathRevealed = true
                self.activeSession = currentSession
                if pageState != nil || previousPaint != currentSession.destinationDisplayedNavHidden {
                    self.updateNeighborMarkReadLabelIfNeeded(state: pageState, forSession: currentSession)
                }
            }
            self.overlayView.revealLiveWebViewUnderneath(webView, direction: 1)
            Self.trace("liveJump OK seq=\(seq) p=\(targetPage) ms=\(jumpMs) attempts=\(attempts) canSkip=\(jumpResult?["traceCanSkip"] ?? "-") domMs=\(jumpResult?["traceDomMs"] ?? "-") rafMs=\(jumpResult?["traceRafMs"] ?? "-")")
        }
    }

    private func startLiveTouchNeighborCapture(
        seq: Int,
        direction: Int,
        targetPage: Int,
        lookupContext: EBookSlideSnapshotContext?,
        curtainFallback: WebViewSnapshotPlatformImage?,
        webView: EnhancedWKWebView
    ) {
        guard let session = activeSession, session.seq == seq else { return }
        let sourceNavHidden = session.sourceNavHidden
        let restoreToAwait = pendingPeekRestoreTask
        let immediatePeekToken: UInt64?
        let preemptedActivePeekImmediately: Bool
        if restoreToAwait == nil {
            preemptedActivePeekImmediately = harvestGate.isPeekActive
            if harvestGate.isHarvesting || harvestGate.isPeekActive {
                _ = harvestGate.cancelForInvalidation()
                activeHarvestTask?.cancel()
                activeHarvestTask = nil
                harvestGate.markPeekRestored()
                overlayView.hideCurtain()
            }
            guard let token = harvestGate.tryBeginHarvest() else { return }
            guard harvestGate.markPeekEntered(for: token) else {
                harvestGate.finishHarvest(for: token)
                return
            }
            immediatePeekToken = token
            activeTouchPeekCurtainImage = curtainFallback
        } else {
            immediatePeekToken = nil
            preemptedActivePeekImmediately = false
        }
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTaskID &+= 1
        let taskID = pendingTouchNeighborSnapshotTaskID
        pendingTouchNeighborSnapshotTask = Task { @MainActor [weak self, weak webView] in
            var acquiredToken = immediatePeekToken
            var liveCapSucceeded = false
            var jsDidNotEnterPeek = false
            var jsHasOpenPeekFromPreemption = preemptedActivePeekImmediately
            defer {
                if let self {
                    if !liveCapSucceeded {
                        Self.trace("liveCap ABORT seq=\(seq) p=\(targetPage) cancelled=\(Task.isCancelled) settling=\(self.activeSession?.isSettling == true) dispatched=\(self.activeSession?.jsCommitDispatched == true)")
                    }
                    defer {
                        if self.pendingTouchNeighborSnapshotTaskID == taskID {
                            self.pendingTouchNeighborSnapshotTask = nil
                            if !Task.isCancelled { self.finishNeighborPaintCapture(seq: seq) }
                        }
                    }
                    if let peekToken = acquiredToken {
                        let ownsGate = self.harvestGate.isCurrent(peekToken)
                        self.harvestGate.finishHarvest(for: peekToken)
                        let committingThisSession = self.activeSession?.seq == seq
                            && self.activeSession?.shouldCommit == true
                            && self.activeSession?.jsCommitDispatched == true
                        if ownsGate && self.harvestGate.isPeekActive {
                            if jsDidNotEnterPeek {
                                self.harvestGate.markPeekRestored()
                            } else if !committingThisSession {
                                self.triggerPeekRestoreIfNeeded()
                            }
                        }
                    }
                }
            }
            if let restoreToAwait {
                await restoreToAwait.value
            }
            guard let self, let webView,
                  !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  (self.activeSession?.jsCommitDispatched != true || (direction < 0 && self.activeSession?.shouldCommit == true)),
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                if !jsHasOpenPeekFromPreemption {
                    jsDidNotEnterPeek = true
                }
                return
            }
            if acquiredToken == nil {
                if self.harvestGate.isPeekActive {
                    jsHasOpenPeekFromPreemption = true
                }
                if self.harvestGate.isHarvesting || self.harvestGate.isPeekActive {
                    _ = self.harvestGate.cancelForInvalidation()
                    self.activeHarvestTask?.cancel()
                    self.activeHarvestTask = nil
                    self.harvestGate.markPeekRestored()
                    self.overlayView.hideCurtain()
                }
                guard let token = self.harvestGate.tryBeginHarvest() else { return }
                guard self.harvestGate.markPeekEntered(for: token) else {
                    self.harvestGate.finishHarvest(for: token)
                    return
                }
                acquiredToken = token
                self.activeTouchPeekCurtainImage = curtainFallback
            }
            guard let peekToken = acquiredToken else { return }
            let liveCapStartedAt = CACurrentMediaTime()
            let peekResult = await self.callAsyncJS(
                """
                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                    return { ok: false };
                }
                return await window.reader.beginSilentSnapshotPeek({
                    page: page,
                    simulatedNavHidden: simulatedNavHidden,
                    allowDuringCovering: true,
                    nativeCaptureAfterScreenUpdates: true
                });
                """,
                arguments: [
                    "page": targetPage,
                    "simulatedNavHidden": sourceNavHidden,
                ],
                in: webView
            ) as? [String: Any]
            let ok = (peekResult?["ok"] as? Bool) == true
            if !ok, !jsHasOpenPeekFromPreemption, Self.isNoActivePeekFailure(peekResult) {
                jsDidNotEnterPeek = true
            }
            let allowPostPeekCommitHandoff = direction < 0
                && self.activeSession?.shouldCommit == true
            guard !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  (self.activeSession?.jsCommitDispatched != true || allowPostPeekCommitHandoff),
                  self.harvestGate.isCurrent(peekToken),
                  ok else {
                return
            }
            if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                self.recordPageReadState(
                    pageState,
                    forPage: targetPage,
                    context: lookupContext,
                    trackingSignature: self.knownState?.trackingSignature
                )
                if let currentSession = self.activeSession, currentSession.seq == seq {
                    self.updateNeighborMarkReadLabelIfNeeded(state: pageState, forSession: currentSession)
                }
            }
            webView.layoutIfNeeded()
            let liveCapSnapStartedAt = CACurrentMediaTime()
            if let snapped = await self.takeFullBoundsSnapshot(of: webView, prepareForDisplay: false),
               !Task.isCancelled,
               self.activeSession?.seq == seq {
                liveCapSucceeded = true
                let peekMs = Int((liveCapSnapStartedAt - liveCapStartedAt) * 1000.0)
                let snapMs = Int((CACurrentMediaTime() - liveCapSnapStartedAt) * 1000.0)
                Self.trace("liveCap OK seq=\(seq) p=\(targetPage) peekMs=\(peekMs) snapMs=\(snapMs)")
                if let ctx = lookupContext {
                    let key = EBookSlideSnapshotCacheKey(
                        context: ctx,
                        pageIndex: targetPage,
                        capturedNavHidden: sourceNavHidden,
                        trackingSignature: self.knownState?.trackingSignature ?? ""
                    )
                    if let entryID = self.storeInRingBuffer(snapped, for: key, anchorPage: self.activeSession?.page) {
                        self.scheduleBackgroundDisplayPreparation(for: snapped, key: key, entryID: entryID)
                    }
                }
                self.installNeighborImage(snapped, capturedNavHidden: sourceNavHidden, seq: seq)
            }
        }
    }

    @discardableResult
    private func preemptCommittingSettleIfPossible() -> Bool {
        guard var session = activeSession,
              (session.isSettling && session.shouldCommit) || session.awaitingCommittedPaint,
              !session.covering else {
            return false
        }
        if session.awaitingCommittedPaint {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            session.waitingForNeighborPaint = false
            session.pendingFinish = nil
            session.enterSettling(shouldCommit: true)
            session.settleEndProgress = 1.0
        }
        session.progress = session.settleEndProgress
        activeSession = session
        overlayView.updatePose(
            progress: session.settleEndProgress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        stopDisplayLink()
        finishDisplayLinkSettle()
        return true
    }

    private func fireClearJSDeferredSwipe(
        in webView: EnhancedWKWebView,
        maxTouchStartEpochMs: Double,
        suppressActivePointer: Bool = true,
        mergeWithPending: Bool = true
    ) {
        let effectiveEpoch: Double
        let effectiveSuppress: Bool
        if mergeWithPending, let pending = pendingClearJSDeferredSwipe {
            effectiveEpoch = max(pending.maxTouchStartEpochMs, maxTouchStartEpochMs)
            effectiveSuppress = pending.suppressActivePointer || suppressActivePointer
        } else {
            effectiveEpoch = maxTouchStartEpochMs
            effectiveSuppress = suppressActivePointer
        }
        clearJSDeferredSwipeTask?.cancel()
        clearJSDeferredSwipeTask = nil
        pendingClearJSDeferredSwipe = nil
        guard host?.isWebViewUnloaded == false else { return }
        let pending = PendingClearJSDeferredSwipe(
            maxTouchStartEpochMs: effectiveEpoch,
            suppressActivePointer: effectiveSuppress
        )
        pendingClearJSDeferredSwipe = pending
        clearJSDeferredSwipeTask = Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, !Task.isCancelled, self.host?.isWebViewUnloaded == false else { return }
            self.pendingClearJSDeferredSwipe = nil
            _ = await self.callAsyncJS(
                """
                if (typeof window.reader?.view?.renderer?.clearDeferredSlideSwipe === 'function') {
                    window.reader.view.renderer.clearDeferredSlideSwipe({ suppressActivePointer, maxTouchStartEpochMs });
                }
                return null;
                """,
                arguments: [
                    "maxTouchStartEpochMs": effectiveEpoch,
                    "suppressActivePointer": effectiveSuppress,
                ],
                in: webView
            )
        }
    }

    private func handleTouchesBegan() {
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = (knownState?.enabled != true)
        if activeSession?.isLiveUnderneathRevealed == true {
            touchTracker?.authorizeOffscreenShiftedSublayerTouchForChaining()
        }
        if let pending = pendingClearJSDeferredSwipe, pending.suppressActivePointer {
            // Downgrade any unsent clear for a previous touch so it still clears JS's stale
            // deferred flick (bounded by maxTouchStartEpochMs) without suppressing this new touch.
            if let webView = host?.webView {
                fireClearJSDeferredSwipe(
                    in: webView,
                    maxTouchStartEpochMs: pending.maxTouchStartEpochMs,
                    suppressActivePointer: false,
                    mergeWithPending: false
                )
            } else {
                clearJSDeferredSwipeTask?.cancel()
                clearJSDeferredSwipeTask = nil
                pendingClearJSDeferredSwipe = nil
            }
        }
        cancelIdleHarvest()
        if harvestGate.isHarvesting || harvestGate.isPeekActive || activeSession != nil {
            Self.trace("touchesBegan harv=\(harvestGate.isHarvesting) peek=\(harvestGate.isPeekActive) settling=\(activeSession?.isSettling == true) covering=\(activeSession?.covering == true) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        }
        if let session = activeSession,
           session.isSettling,
           !session.covering,
           !session.shouldCommit,
           !session.jsCommitDispatched {
            cancelOrRestoreSessionForInterruption(session)
        }
        if activeSession?.ownsLiveUnderneathJump != true && activeSession?.awaitingCommittedPaint != true {
            interruptHarvestForSlide()
        }
    }

    private func handleTouchTarget(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard let host, host.webView === webView, !host.isWebViewUnloaded,
              let tracker = touchTracker,
              let startEpochMs = (body["startEpochMs"] as? NSNumber)?.doubleValue,
              let x = (body["x"] as? NSNumber)?.doubleValue,
              let y = (body["y"] as? NSNumber)?.doubleValue,
              let allowLeft = body["allowLeft"] as? Bool,
              let allowRight = body["allowRight"] as? Bool else { return }
        if tracker.hasActiveTouch,
           tracker.updateTouchTarget(startEpochMs: startEpochMs, x: x, y: y, allowLeft: allowLeft, allowRight: allowRight) {
            guard tracker.eligibleTouchStartEpochMs(for: tracker.latestX - tracker.startX) != nil,
                  abs(tracker.latestX - tracker.startX) >= EBookSlideGeometry.horizontalDragClaimThreshold else { return }
            // UIKit may have delivered the first movement before the DOM target report.
            handleTouchMoved(x: tracker.latestX)
            return
        }
        guard let ended = tracker.matchEndedTouchTarget(
            startEpochMs: startEpochMs,
            x: x,
            y: y,
            allowLeft: allowLeft,
            allowRight: allowRight
        ) else { return }
        let dx = ended.endX - ended.startX
        let landed = preemptLandedChapterForSwipe(dx: dx, matchedEndedTouch: true)
        if tryStartNativeChainedSlide(
            dx: dx,
            currentX: ended.endX,
            isInitialFlick: true,
            flickTimeMs: ended.endTimeMs,
            endedTouch: ended,
            endedTouchStartEpochMs: startEpochMs
        ) { return }
        // A preceding flick may follow a confirmed chapter landing while the
        // next finger is down, but must never replay into an unrelated idle page.
        guard !tracker.hasActiveTouch || landed else { return }
        tryStartNativeIdleSlide(
            dx: dx,
            currentX: ended.endX,
            isInitialFlick: true,
            flickTimeMs: ended.endTimeMs,
            endedTouch: ended,
            endedTouchStartEpochMs: startEpochMs
        )
    }

    private func canClaimNativeSlideTouch(isReplayingEndedTouch: Bool) -> Bool {
        // matchEndedTouchTarget already checked the ended contact's own
        // horizontal claim. The live tracker may now describe another finger.
        if isReplayingEndedTouch {
            guard !lastEndedTouchBeganWhileSlideDisabled else { return false }
        } else {
            guard !currentTouchBeganWhileSlideDisabled,
                  touchTracker?.touchRejectedAsVerticalOrDelayed != true else { return false }
        }
        guard let host, !host.isWebViewUnloaded, !host.hasSnapshotOverlay,
              !host.isWebTextSelectionActiveForSlide, !host.isNativeLookupPresentedForSlide else { return false }
        return host.webView.scrollView.zoomScale <= 1.01
    }

    internal func canStartNativeChainedSlideNow(isReplayingEndedTouch: Bool = false) -> Bool {
        guard invalidation.purge == nil,
              let session = activeSession,
              !session.jsCommitRejected,
              session.kind == .sameSection,
              (session.isSettling && session.shouldCommit) || session.covering || session.awaitingCommittedPaint else { return false }
        if session.commitOverlappedSettle && session.jsCommitCompleted {
            guard knownState?.context.sectionIndex == session.sectionIndex,
                  knownState?.pageIndex == session.targetPage else { return false }
        }
        return canClaimNativeSlideTouch(isReplayingEndedTouch: isReplayingEndedTouch)
    }

    @discardableResult
    private func tryStartNativeChainedSlide(
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double = 0,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot? = nil,
        endedTouchStartEpochMs: Double? = nil
    ) -> Bool {
        guard canStartNativeChainedSlideNow(isReplayingEndedTouch: endedTouch != nil),
              let host, let outgoingSession = activeSession,
              let tracker = touchTracker,
              let touchStartEpochMs = endedTouchStartEpochMs ?? tracker.eligibleTouchStartEpochMs(for: dx) else {
            return false
        }
        let webView = host.webView
        let width = max(1, webView.bounds.width)
        let basePage = outgoingSession.targetPage
        let sectionIndex = outgoingSession.sectionIndex
        let totalPages = outgoingSession.totalPages
        let reading = outgoingSession.reading
        let matchingKnownState: KnownState? = {
            guard let state = knownState,
                  state.context.sectionIndex == sectionIndex,
                  state.context.totalPages == totalPages else {
                return nil
            }
            return state
        }()
        let context = outgoingSession.commitContext ?? matchingKnownState?.context
        let hasPrevSection = outgoingSession.hasPrevSection
        let hasNextSection = outgoingSession.hasNextSection
        let themeBackground = matchingKnownState?.themeBackground ?? knownState?.themeBackground

        let sign: Double = reading == .rtl ? 1 : -1
        let signedDelta = sign * Double(dx)
        let direction = signedDelta < 0 ? -1 : 1
        let targetPage = basePage + direction
        let kind: EBookSlideKind
        if EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            kind = .sameSection
        } else if targetPage < 1 {
            kind = hasPrevSection ? .crossChapter : .rubberBand
        } else {
            // Do not optimistically chain past the end of the book; let the endcap handoff run cleanly.
            guard hasNextSection else { return false }
            kind = .crossChapter
        }

        if restoringInterruptedHarvest, kind != .sameSection {
            return false
        }

        // Prefer rendered content for the outgoing destination page.
        let outgoingNavHidden = outgoingSession.destinationNavHidden
        let cachedOutgoingImage = context.flatMap {
            ringBuffer.matchingEntry(
                forPage: basePage,
                context: $0,
                requiredNavHidden: outgoingNavHidden,
                requiredTrackingSignature: matchingKnownState?.trackingSignature
            )?.image
        }
        let outgoingFallbackView: AnyObject? = {
            guard cachedOutgoingImage == nil else { return nil }
            // Cancelling a chained drag can leave its frozen source as the locked cover.
            // The WebView may still be committing underneath, so reuse the displayed snapshot.
            if outgoingSession.isNativeChained, outgoingSession.covering,
               outgoingSession.page == outgoingSession.targetPage,
               let coverContext = outgoingSession.commitContext,
               matchingKnownState?.context == coverContext,
               let overlay = overlayView as? SlideTransitionOverlayView,
               let snapshot = overlay.fallbackSnapshotForLockedCover(direction: outgoingSession.direction) {
                return snapshot
            }
            guard !restoringInterruptedHarvest, outgoingSession.page != outgoingSession.targetPage,
                  outgoingSession.isLiveUnderneathRevealed,
                  webView.window != nil,
                  webView.bounds.width >= 2,
                  webView.bounds.height >= 2 else {
                return nil
            }
            if let overlay = overlayView as? SlideTransitionOverlayView {
                return overlay.snapshotForChainedSlide(of: webView)
            }
            return webView.snapshotView(afterScreenUpdates: false)
        }()
        // A paper-backed destination may have rejected a stale image. Do
        // not resurrect that same image as the next drag's outgoing sheet.
        let fallbackEntry = context.flatMap {
            ringBuffer.matchingEntry(forPage: basePage, context: $0,
                                     requiredTrackingSignature: matchingKnownState?.trackingSignature)
        }
        let candidateCurrentImage = cachedOutgoingImage ?? (outgoingFallbackView == nil
            ? outgoingSession.destinationImage ?? fallbackEntry?.image : nil)
        let sourceImageNavHidden: Bool? = {
            if cachedOutgoingImage != nil { return outgoingNavHidden }
            if outgoingFallbackView != nil || outgoingSession.destinationImage != nil {
                return outgoingSession.destinationDisplayedNavHidden
            }
            return fallbackEntry?.key.capturedNavHidden
        }()
        // Only refuse chaining without a source image when chapter context is unknown/mismatched
        // (avoid borrowing stale cross-chapter snapshots). Within the same confirmed chapter,
        // allow rapid multi-page chaining (including into an adjacent chapter) off a paper-backed
        // miss card so consecutive flicks stay responsive.
        let allowsSameChapterPaperChain = (kind == .sameSection || kind == .crossChapter)
            && matchingKnownState != nil
            && matchingKnownState?.context == context
            && outgoingSession.destinationImage == nil
        guard candidateCurrentImage != nil || outgoingFallbackView != nil || allowsSameChapterPaperChain else {
            Self.trace("chainedBegin REJECTED_NO_CUR p=\(basePage)->\(targetPage) kind=\(kind.rawValue) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            return false
        }
        let resolvedCurrentImage = candidateCurrentImage
        // The old source may already have fallen out of the ring. It is
        // usable on reversal only if it has the current page's highlight paint.
        let reversalNeighborFallback: WebViewSnapshotPlatformImage? = {
            guard targetPage == outgoingSession.page,
                  let state = matchingKnownState, state.context == outgoingSession.commitContext,
                  (outgoingSession.sourceImageNavHidden ?? outgoingSession.sourceNavHidden) == outgoingNavHidden,
                  outgoingSession.sourceImageTrackingSignature == state.trackingSignature else { return nil }
            return outgoingSession.sourceImage
        }()

        // When chaining same-section native turns before the outgoing turn has dispatched
        // its JS commit, defer the throwaway intermediate commit so WebKit's main thread
        // stays idle for rapid multi-swipe bursts (including consecutive forward live jumps
        // where the next turn can re-peek directly to targetPage instead of committing first).
        // If this new turn is later cancelled, `rollbackCancelledChainedSession` commits `basePage`.
        // An enqueued task that has not crossed the bridge can be replaced
        // without committing its target. Leave a sent, unresolved jump alone.
        let canReplaceForwardJump = (outgoingSession.isLiveUnderneathRevealed || !outgoingSession.liveJumpSentToWebKit)
            && direction > 0
            && inFlightJSCommitTask == nil
            && pendingChainedCommit == nil
        let deferIntermediateNativeCommit = outgoingSession.isNativeChained
            && outgoingSession.kind == .sameSection
            && kind == .sameSection
            && (!outgoingSession.ownsLiveUnderneathJump || canReplaceForwardJump)
            && !outgoingSession.jsCommitDispatched
            && ((outgoingSession.isSettling && outgoingSession.shouldCommit) || outgoingSession.awaitingCommittedPaint)
        var recordedOutgoingDirection = outgoingSession.travelDirectionRecorded
        if !deferIntermediateNativeCommit,
           ((outgoingSession.isSettling && outgoingSession.shouldCommit) || outgoingSession.awaitingCommittedPaint),
           !outgoingSession.jsCommitDispatched {
            if preemptCommittingSettleIfPossible() {
                recordedOutgoingDirection = activeSession?.travelDirectionRecorded ?? true
            }
        }
        // Drop any unstarted intermediate same-section chained commit queued behind an in-flight
        // commit; this newer same-section turn will either supersede it on commit or restore
        // `basePage` via `rollbackCancelledChainedSession` on cancel.
        let droppedPendingSameSectionCommit = kind == .sameSection
            && !outgoingSession.ownsLiveUnderneathJump
            && pendingChainedCommit?.kind == .sameSection
            && pendingChainedCommit?.sectionIndex == sectionIndex
        if droppedPendingSameSectionCommit {
            pendingChainedCommit = nil
        }
        let carryDeferredIntermediateCommit = deferIntermediateNativeCommit
            || droppedPendingSameSectionCommit
            || (outgoingSession.hasDeferredIntermediateCommit && kind == .sameSection)
        if !recordedOutgoingDirection {
            recordTravelDirection(outgoingSession.direction)
        }
        if let ctx = context {
            promoteRingBufferToPage(
                basePage,
                context: ctx,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak
            )
            prepareNearWindowEntriesForDisplay(around: basePage, context: ctx)
        }

        // Finish the outgoing page's paint under the next card. A cancelled
        // follow-up must not replay its predecessor's chrome animation.
        revealPendingHighlights(animate: false)
        // Fence JS deferred swipe / queued flick and any stale pending JS begin so this gesture
        // cannot trigger a duplicate turn after native already owns it.
        lastConsumedNativeTouchStartEpochMs = max(lastConsumedNativeTouchStartEpochMs, touchStartEpochMs)
        fireClearJSDeferredSwipe(
            in: webView,
            maxTouchStartEpochMs: touchStartEpochMs,
            suppressActivePointer: !tracker.hasActiveTouch || endedTouch == nil
        )
        if outgoingSession.jsCommitCompleted,
           inFlightJSCommitTask == nil,
           pendingChainedCommit == nil {
            endActiveSession(hideOverlay: false)
        }
        if let stalePending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: stalePending.seq)
        }
        host.cancelNativeLookupForSlidePageTurn()
        cancelIdleHarvest()
        if harvestGate.isPeekActive && pendingPeekRestoreTask == nil {
            if outgoingSession.isLiveUnderneathRevealed
                || (deferIntermediateNativeCommit && outgoingSession.ownsLiveUnderneathJump)
                || (outgoingSession.ownsLiveUnderneathJump && inFlightJSCommitTask != nil) {
                // Outgoing session already jumped (or queued a commit that will finalize any live
                // jump) to `basePage`; do not restore it backward while chaining forward.
                activeHarvestTask?.cancel()
                activeHarvestTask = nil
            } else {
                interruptHarvestForSlide(
                    showTouchPeekCurtainOnRestore: true,
                    hideCurtainIfNoRestore: false,
                    cancelTouchNeighborSnapshot: false
                )
            }
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        if pendingPeekRestoreTask == nil {
            activeTouchPeekCurtainImage = nil
        }
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        stopDisplayLink()

        startNativeOwnedSlide(
            tracePrefix: "chainedBegin",
            extraTraceFields: " inFlight=\(inFlightJSCommitTask != nil)",
            webView: webView,
            tracker: tracker,
            width: width,
            basePage: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            context: context,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            sourceNavHidden: outgoingNavHidden,
            trackingSignature: matchingKnownState?.trackingSignature,
            themeBackground: themeBackground,
            currentImage: resolvedCurrentImage,
            currentFallbackView: outgoingFallbackView,
            sourceImageNavHidden: sourceImageNavHidden,
            sourceMatchesExactCache: cachedOutgoingImage != nil,
            neighborFallbackImage: reversalNeighborFallback,
            isChainedContinuation: true,
            outgoingWasNativeChained: outgoingSession.isNativeChained,
            hasDeferredIntermediateCommit: carryDeferredIntermediateCommit,
            dx: dx,
            currentX: currentX,
            isInitialFlick: isInitialFlick,
            flickTimeMs: flickTimeMs,
            endedTouch: endedTouch
        )
        return true
    }

    private func startNativeOwnedSlide(
        tracePrefix: String,
        extraTraceFields: String = "",
        webView: EnhancedWKWebView,
        tracker: PassiveSlideTouchTrackerGestureRecognizer,
        width: CGFloat,
        basePage: Int,
        targetPage: Int,
        sectionIndex: Int,
        totalPages: Int,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        context: EBookSlideSnapshotContext?,
        hasPrevSection: Bool,
        hasNextSection: Bool,
        sourceNavHidden: Bool,
        trackingSignature: String?,
        themeBackground: String?,
        currentImage: WebViewSnapshotPlatformImage?,
        currentFallbackView: AnyObject?,
        sourceImageNavHidden: Bool?,
        sourceMatchesExactCache: Bool,
        neighborFallbackImage: WebViewSnapshotPlatformImage? = nil,
        isChainedContinuation: Bool,
        outgoingWasNativeChained: Bool = false,
        hasDeferredIntermediateCommit: Bool = false,
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot?
    ) {
        let seq = nextNativeChainedSeq
        nextNativeChainedSeq -= 1
        if endedTouch == nil {
            currentTouchOwnedByNativeChain = true
        } else {
            lastNativeChainedTouchEndUptime = CACurrentMediaTime()
            lastNativeChainedTouchEndSectionIndex = sectionIndex
        }

        let sign: Double = reading == .rtl ? 1 : -1
        let paper = resolvePaperStyle(themeBackground: themeBackground, webView: webView)
        let neighborResolution = resolveNeighborSnapshot(
            forPage: targetPage,
            sourceNavHidden: sourceNavHidden,
            kind: kind,
            context: context,
            requiredTrackingSignature: trackingSignature
        )
        // An interrupted idle peek cannot refresh stale highlights mid-drag.
        let safeToDisplay = !restoringInterruptedHarvest || neighborResolution.matchesTracking
        let neighborImage = neighborFallbackImage ?? (safeToDisplay ? neighborResolution.image : nil)
        // Chaining mid-drag can use the cached paint directly, just as a flick
        // does. A stale tracking signature still requires a fresh capture.
        let canReuseChainedPaint = isChainedContinuation && outgoingWasNativeChained
            && trackingSignature != nil && neighborResolution.matchesTracking
        let neighborNeedsLiveRefresh = neighborFallbackImage == nil
            && !neighborResolution.isExactMatch && !canReuseChainedPaint

        let rawStartX = endedTouch?.startX ?? tracker.startX
        let startX = EBookSlideGeometry.adjustedDragOriginX(
            startX: rawStartX,
            currentX: currentX
        )
        let signed = sign * Double(currentX - startX) / Double(width)
        let liveProgress = max(0, min(1, signed * Double(direction)))

        let session = ActiveSession(
            seq: seq,
            sectionIndex: sectionIndex,
            page: basePage,
            targetPage: targetPage,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            startX: startX,
            width: width,
            baseProgress: 0,
            progress: liveProgress,
            isTouchDriven: !isInitialFlick,
            cachedSettleTrackingSignature: sourceMatchesExactCache && !neighborNeedsLiveRefresh
                ? trackingSignature : nil,
            commitContext: context,
            isNativeChained: true,
            hasDeferredIntermediateCommit: hasDeferredIntermediateCommit,
            sourceNavHidden: sourceNavHidden,
            sourceImageNavHidden: sourceImageNavHidden,
            sourceImage: currentFallbackView == nil ? currentImage : nil,
            sourceImageTrackingSignature: sourceMatchesExactCache ? trackingSignature : nil,
            destinationImage: neighborImage,
            destinationImageNavHidden: neighborFallbackImage == nil ? neighborResolution.capturedNavHidden : sourceNavHidden
        )

        overlayView.beginSlide(
            direction: direction,
            reading: reading,
            kind: kind,
            currentImage: currentFallbackView == nil ? currentImage : nil,
            currentFallbackView: currentFallbackView,
            neighborImage: neighborImage,
            paperColor: paper.rgba,
            paperLiftMax: paper.liftMax,
            isNearBlackPaper: paper.isNearBlack
        )
        applyChromeLabelsForSlide(
            page: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            hasNextSection: hasNextSection,
            sourceNavHidden: sourceNavHidden,
            destinationDisplayedNavHidden: session.destinationDisplayedNavHidden,
            sourceImageNavHidden: session.sourceImageNavHidden,
            kind: kind,
            isChainedContinuation: isChainedContinuation
        )
        setSlideTransitionActivePublished(true)
        overlayView.updatePose(progress: liveProgress, direction: direction, reading: reading, kind: kind)
        activeSession = session
        Self.trace("\(tracePrefix) seq=\(seq) p=\(basePage)->\(targetPage)/\(totalPages) kind=\(kind.rawValue) dir=\(direction) curFallback=\(currentFallbackView != nil) nbrHit=\(neighborImage != nil) flick=\(isInitialFlick)\(extraTraceFields) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        // During busy chained turns (when a JS commit is already in flight), rapid
        // initial chained flicks, or while restoring an interrupted idle harvest, skip
        // speculative peek/live-jump IPC (which would spin on navigationInFlight or drop
        // off 120Hz render-server settle). When WebKit is idle on an active chained drag,
        // allow the live-underneath jump / neighbor capture so consecutive drags reveal
        // real page content instead of sliding blank paper.
        let hasInFlightCommit = inFlightJSCommitTask != nil || pendingChainedCommit != nil
        let skipSpeculativePeekForChainedFlick = restoringInterruptedHarvest
            || (isChainedContinuation && outgoingWasNativeChained && neighborImage == nil && hasInFlightCommit)
            || (isInitialFlick
                && isChainedContinuation
                && (outgoingWasNativeChained || (currentImage == nil && currentFallbackView == nil)))
        if kind == .sameSection,
           !skipSpeculativePeekForChainedFlick,
           neighborNeedsLiveRefresh,
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2,
           EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            if direction > 0 {
                startLiveUnderneathJump(
                    seq: seq,
                    targetPage: targetPage,
                    lookupContext: context,
                    curtainFallback: currentImage,
                    webView: webView
                )
            } else {
                startLiveTouchNeighborCapture(
                    seq: seq,
                    direction: direction,
                    targetPage: targetPage,
                    lookupContext: context,
                    curtainFallback: currentImage,
                    webView: webView
                )
            }
            holdForNeighborPaintIfCapturing(seq: seq)
        }

        if isInitialFlick {
            tracker.consumeEndedTouch()
            let rawSamples = endedTouch?.samples ?? tracker.samples
            let velSamples = rawSamples.map { sample in
                EBookSlideGeometry.VelocitySample(
                    signed: sign * Double(sample.x - rawStartX) / Double(width),
                    timeMs: sample.timeMs
                )
            }
            let velocity = EBookSlideGeometry.releaseVelocity(
                samples: velSamples,
                releaseTimeMs: flickTimeMs,
                direction: direction
            )
            let shouldCommit = Self.shouldCommitChainedInitialFlick(
                kind: kind,
                progress: liveProgress,
                velocity: velocity,
                absDeltaX: abs(dx),
                velocitySampleCount: velSamples.count
            )
            activeSession?.isTouchDriven = false
            beginSettle(commit: shouldCommit, velocity: velocity)
        } else {
            startHighFrameRateDisplayLink()
        }
    }

    internal func canStartNativeIdleSlideNow(isReplayingEndedTouch: Bool = false) -> Bool {
        // Already-owned drags run this check at touch sampling frequency. Skip
        // lookup, selection and WebKit queries while a session owns the gesture.
        guard activeSession == nil,
              !endcapState.isActivelySliding,
              let host,
              host.enablesImmediateNativeIdleTouchSlide,
              invalidation.purge == nil,
              inFlightJSCommitTask == nil,
              pendingChainedCommit == nil,
              pendingBeginAfterProtectedCommit == nil,
              (!harvestGate.isPeekActive && pendingPeekRestoreTask == nil) || restoringInterruptedHarvest,
              let state = knownState,
              state.enabled,
              EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(
                  state.pageIndex,
                  totalPages: state.context.totalPages
              ) else {
            return false
        }
        return canClaimNativeSlideTouch(isReplayingEndedTouch: isReplayingEndedTouch)
    }

    @discardableResult
    private func tryStartNativeIdleSlide(
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double = 0,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot? = nil,
        endedTouchStartEpochMs: Double? = nil
    ) -> Bool {
        guard canStartNativeIdleSlideNow(isReplayingEndedTouch: endedTouch != nil),
              let host,
              let state = knownState,
              let tracker = touchTracker,
              let touchStartEpochMs = endedTouchStartEpochMs ?? tracker.eligibleTouchStartEpochMs(for: dx) else {
            return false
        }
        let webView = host.webView
        let width = max(1, webView.bounds.width)
        let basePage = state.pageIndex
        let sectionIndex = state.context.sectionIndex
        let totalPages = state.context.totalPages
        let reading = state.reading
        let context = state.context
        let hasPrevSection = state.hasPrevSection
        let hasNextSection = state.hasNextSection

        let sign: Double = reading == .rtl ? 1 : -1
        let signedDelta = sign * Double(dx)
        let direction = signedDelta < 0 ? -1 : 1
        let targetPage = basePage + direction
        let kind: EBookSlideKind
        if EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(
            targetPage,
            totalPages: totalPages
        ) {
            kind = .sameSection
        } else if targetPage < 1 {
            kind = hasPrevSection ? .crossChapter : .rubberBand
        } else {
            // Let JS handle end-of-book endcap handoff cleanly.
            guard hasNextSection else { return false }
            kind = .crossChapter
        }

        let currentResolution = resolveCurrentPageSnapshot(
            forPage: basePage,
            context: context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature,
            fallbackToCurtainImage: false,
            webView: webView
        )
        let currentMatchesExactTracking = currentResolution.isExactMatch
        let currentImage = currentResolution.image
        // The page being collected is often exactly the page being requested.
        // Start from the verified source immediately, using the usual paper
        // fallback on a miss. The commit still waits for the DOM to return.
        if restoringInterruptedHarvest {
            guard currentMatchesExactTracking, kind == .sameSection else { return false }
        }
        let currentFallbackView = currentResolution.fallbackView
        guard currentImage != nil || currentFallbackView != nil else {
            return false
        }

        lastConsumedNativeTouchStartEpochMs = max(lastConsumedNativeTouchStartEpochMs, touchStartEpochMs)
        fireClearJSDeferredSwipe(
            in: webView,
            maxTouchStartEpochMs: touchStartEpochMs,
            suppressActivePointer: !tracker.hasActiveTouch || endedTouch == nil
        )
        host.cancelNativeLookupForSlidePageTurn()
        cancelIdleHarvest()
        if harvestGate.isHarvesting {
            _ = harvestGate.cancelForTouchBegan()
            activeHarvestTask?.cancel()
            activeHarvestTask = nil
            overlayView.hideCurtain()
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        stopDisplayLink()

        startNativeOwnedSlide(
            tracePrefix: "idleNativeBegin",
            webView: webView,
            tracker: tracker,
            width: width,
            basePage: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            context: context,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            sourceNavHidden: state.liveNavHidden,
            trackingSignature: state.trackingSignature,
            themeBackground: state.themeBackground,
            currentImage: currentImage,
            currentFallbackView: currentFallbackView,
            sourceImageNavHidden: currentResolution.capturedNavHidden,
            sourceMatchesExactCache: currentMatchesExactTracking,
            isChainedContinuation: false,
            dx: dx,
            currentX: currentX,
            isInitialFlick: isInitialFlick,
            flickTimeMs: flickTimeMs,
            endedTouch: endedTouch
        )
        return true
    }

    @discardableResult
    private func preemptLandedChapterForSwipe(dx: CGFloat, matchedEndedTouch: Bool = false) -> Bool {
        guard !inputInterruptedDuringCommit, let session = activeSession, session.kind == .crossChapter,
              session.commitOverlappedSettle, session.jsCommitCompleted,
              let state = knownState, state.context.sectionIndex != session.sectionIndex,
              pendingBeginAfterProtectedCommit == nil,
              matchedEndedTouch || touchTracker?.eligibleTouchStartEpochMs(for: dx) != nil,
              canClaimNativeSlideTouch(isReplayingEndedTouch: matchedEndedTouch) else { return false }
        return preemptCommittingSettleIfPossible()
    }

    private func handleTouchMoved(x: CGFloat) {
        if let tracker = touchTracker, activeSession?.kind == .crossChapter {
            preemptLandedChapterForSwipe(dx: x - tracker.startX)
        }
        if let tracker = touchTracker {
            let dx = x - tracker.startX
            if abs(dx) >= EBookSlideGeometry.horizontalDragClaimThreshold {
                if tryStartNativeChainedSlide(dx: dx, currentX: x, isInitialFlick: false)
                    || tryStartNativeIdleSlide(dx: dx, currentX: x, isInitialFlick: false) {
                    return
                }
            }
        }
        guard var session = activeSession,
              session.isTouchDriven,
              !session.isSettling,
              !session.covering else {
            return
        }
        let sign: Double = session.reading == .rtl ? 1 : -1
        let signed = session.baseProgress + sign * Double(x - session.startX) / Double(max(1, session.width))
        let progress = max(0, min(1, signed * Double(session.direction)))
        session.progress = progress
        if session.waitingForNeighborPaint {
            activeSession = session
        } else if displayLink != nil {
            session.dragPoseDirty = true
            activeSession = session
        } else {
            activeSession = session
            overlayView.updatePose(
                progress: progress,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
        }
    }

    private func handleTouchEnded(x: CGFloat, timeMs: Double, cancelled: Bool) {
        Self.trace("release cancelled=\(cancelled) owned=\(currentTouchOwnedByNativeChain) confirmed=\(touchTracker?.lastEndedTouch?.eligibleTargetEpochMs != nil) session=\(activeSession?.seq ?? 0)")
        defer {
            if currentTouchOwnedByNativeChain {
                lastNativeChainedTouchEndUptime = CACurrentMediaTime()
                lastNativeChainedTouchEndSectionIndex = activeSession?.sectionIndex ?? knownState?.context.sectionIndex
            }
            lastEndedTouchBeganWhileSlideDisabled = currentTouchBeganWhileSlideDisabled
            currentTouchOwnedByNativeChain = false
            currentTouchBeganWhileSlideDisabled = false
        }
        if !cancelled, let tracker = touchTracker, activeSession?.kind == .crossChapter {
            preemptLandedChapterForSwipe(dx: x - tracker.startX)
        }
        if !cancelled, let tracker = touchTracker {
            let dx = x - tracker.startX
            if abs(dx) >= 12 {
                if tryStartNativeChainedSlide(dx: dx, currentX: x, isInitialFlick: true, flickTimeMs: timeMs)
                    || tryStartNativeIdleSlide(dx: dx, currentX: x, isInitialFlick: true, flickTimeMs: timeMs) {
                    return
                }
            }
        }
        guard var session = activeSession,
              session.isTouchDriven,
              !session.isSettling,
              !session.covering else {
            return
        }
        touchTracker?.consumeEndedTouch()
        let sign: Double = session.reading == .rtl ? 1 : -1
        let signed = session.baseProgress + sign * Double(x - session.startX) / Double(max(1, session.width))
        session.progress = max(0, min(1, signed * Double(session.direction)))
        session.isTouchDriven = false
        activeSession = session

        if cancelled {
            beginSettle(commit: false, velocity: 0)
            return
        }
        let rawSamples = touchTracker?.samples ?? []
        let velSamples = rawSamples.map { sample in
            EBookSlideGeometry.VelocitySample(
                signed: session.baseProgress + sign * Double(sample.x - session.startX) / Double(max(1, session.width)),
                timeMs: sample.timeMs
            )
        }
        let velocity = EBookSlideGeometry.releaseVelocity(
            samples: velSamples,
            releaseTimeMs: timeMs,
            direction: session.direction
        )
        let shouldCommit = session.kind != .rubberBand
            && EBookSlideGeometry.shouldCommitSlideDrag(progress: session.progress, velocity: velocity)
        beginSettle(commit: shouldCommit, velocity: velocity)
    }

    private func handleMultiTouchCancel() {
        touchTracker?.invalidateTouchTarget()
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = false
        lastEndedTouchBeganWhileSlideDisabled = false
        cancelOrRestoreActiveSessionForInterruption()
    }
#endif

    private static var isReduceMotionEnabled: Bool {
#if os(iOS)
        UIAccessibility.isReduceMotionEnabled
#elseif os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
#endif
    }

    private func resolvePaperStyle(
        themeBackground: String?,
        webView: EnhancedWKWebView
    ) -> (rgba: EBookSlideRGBA, liftMax: Double, isNearBlack: Bool) {
        let rgba: EBookSlideRGBA = {
            if let parsed = EBookSlideGeometry.parseCSSColor(themeBackground) {
                return parsed
            }
#if os(iOS)
            let traits = webView.traitCollection
            let liveCandidates: [UIColor?] = [
                webView.underPageBackgroundColor,
                webView.scrollView.backgroundColor,
                webView.backgroundColor,
            ]
            for candidate in liveCandidates {
                if let resolved = candidate?.manabiResolvedOpaqueSlideRGBA(traitCollection: traits) {
                    return resolved
                }
            }
            if let resolved = UIColor.systemBackground.manabiResolvedOpaqueSlideRGBA(traitCollection: traits) {
                return resolved
            }
            let luma = UIColor.systemBackground.manabiResolvedPaperLuma(traitCollection: traits)
            return EBookSlideRGBA(r: luma, g: luma, b: luma, a: 1)
#elseif os(macOS)
            let luma = NSColor.windowBackgroundColor.manabiResolvedPaperLuma(appearance: webView.effectiveAppearance)
            return EBookSlideRGBA(r: luma, g: luma, b: luma, a: 1)
#endif
        }()
        let luma = rgba.luma
        return (rgba, EBookSlideGeometry.paperLiftStrength(luma: luma), EBookSlideGeometry.isNearBlackPaper(luma: luma))
    }

    // Native-owned touches bypass the JS preview. Acquire only the adjacent
    // section while the card settles, leaving navigation to the commit.
    private func prepareChapterDuringSettle(_ session: ActiveSession) {
        guard session.kind == .crossChapter, session.isNativeChained, session.shouldCommit,
              let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        let seq = session.seq
        preparingChapterSeq = seq
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, self.host?.webView === webView,
                  self.preparingChapterSeq == seq, self.activeSession?.seq == seq,
                  self.activeSession?.isSettling == true, self.activeSession?.jsCommitDispatched == false else { return }
            _ = await self.callAsyncJS(
                "return window.reader?.view?.renderer?.prepareNativeChapterTurn?.({seq, sectionIndex, direction}) ?? false;",
                arguments: ["seq": seq, "sectionIndex": session.sectionIndex, "direction": session.direction],
                in: webView
            )
        }
    }

    private func cancelChapterPreparation() {
        guard let seq = preparingChapterSeq else { return }
        preparingChapterSeq = nil
        guard let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, self.host?.webView === webView else { return }
            _ = await self.callAsyncJS(
                "return window.reader?.view?.renderer?.cancelNativeChapterTurn?.(seq) ?? false;",
                arguments: ["seq": seq],
                in: webView
            )
        }
    }

    private func beginSettle(commit: Bool, velocity: Double?, skipAnimationOverride: Bool = false) {
        guard var session = activeSession, !session.isSettling else { return }
        let shouldCommit = commit && session.kind != .rubberBand
        if session.waitingForNeighborPaint {
            if shouldCommit && pendingTouchNeighborSnapshotTask != nil && !skipAnimationOverride {
                session.pendingFinish = PendingFinishRequest(commit: true, velocity: velocity)
                activeSession = session
                let paintHoldTimeout: UInt64 = {
#if DEBUG
                    return neighborPaintHoldTimeoutNanosecondsForTesting ?? Self.neighborPaintHoldTimeoutNanoseconds
#else
                    return Self.neighborPaintHoldTimeoutNanoseconds
#endif
                }()
                scheduleSafetyTimeout(seq: session.seq, nanoseconds: paintHoldTimeout)
                return
            }
            session.waitingForNeighborPaint = false
            session.pendingFinish = nil
            session.progress = 0
        }
        let end: Double = shouldCommit ? 1.0 : 0.0
        let start = session.progress
        let durationMs = EBookSlideGeometry.settleDurationMs(
            start: start,
            end: end,
            velocity: velocity ?? 0
        )
        let skipAnimation = skipAnimationOverride
            || Self.isReduceMotionEnabled
            || abs(end - start) <= EBookSlideGeometry.springSettleEpsilon
            || (session.kind == .rubberBand && start <= 0.01)

        session.enterSettling(shouldCommit: shouldCommit)
        // Avoid redundant WebKit/GPU snapshot work colliding with the 120Hz settle
        // animation when the drag is cancelling or we already have the destination image.
        if !shouldCommit || session.destinationImage != nil {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        // Anchored to `CADisplayLink.targetTimestamp` on the first settle tick for
        // jitter-free 120Hz ProMotion frame pacing.
        session.settleStartMediaTime = 0
        session.settleStartProgress = start
        session.settleEndProgress = end
        session.settleVelocity = velocity
        session.settleDurationMs = skipAnimation ? 0 : durationMs
        activeSession = session

        if skipAnimation || durationMs <= 0 {
            stopDisplayLink()
            overlayView.updatePose(
                progress: end,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
            finishDisplayLinkSettle()
            return
        }

        // The display link drives the settle unless both sheets can be animated
        // by the compositor independently of WebKit and the main thread.
        if !startHighFrameRateDisplayLink() {
            overlayView.updatePose(
                progress: end,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
            finishDisplayLinkSettle()
            return
        }
#if os(iOS)
        prepareChapterDuringSettle(session)
        if shouldCommit, !session.ownsLiveUnderneathJump,
           let overlay = overlayView as? SlideTransitionOverlayView {
            let begin = CACurrentMediaTime()
            if overlay.animateCachedSettle(
                start: start, velocity: velocity, durationMs: durationMs, beginTime: begin,
                direction: session.direction, reading: session.reading, kind: session.kind
            ) {
                session.compositorSettling = true
                session.settleStartMediaTime = begin
                activeSession = session
            }
        }
#endif
    }

    @discardableResult
    private func startHighFrameRateDisplayLink() -> Bool {
        if displayLink != nil { return true }
        let proxy = WeakSlideDisplayLinkProxy(target: self)
        guard let link = host?.makeSlideDisplayLink(target: proxy, selector: #selector(WeakSlideDisplayLinkProxy.tick(_:))) else {
            return false
        }
#if os(iOS)
        let screenMaxFPS = Float(max(60, host?.webView.window?.screen.maximumFramesPerSecond ?? 120))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: screenMaxFPS, maximum: screenMaxFPS, preferred: screenMaxFPS)
#elseif os(macOS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
#endif
        link.add(to: .main, forMode: .common)
        displayLink = link
        return true
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        guard var session = activeSession else {
            stopDisplayLink()
            return
        }
        if !session.isSettling {
            guard session.isTouchDriven, !session.covering else {
                stopDisplayLink()
                return
            }
            if session.dragPoseDirty {
                session.dragPoseDirty = false
                activeSession = session
                overlayView.updatePose(
                    progress: session.progress,
                    direction: session.direction,
                    reading: session.reading,
                    kind: session.kind
                )
            }
            return
        }
        guard !session.displayLinkCompleted else {
            stopDisplayLink()
            return
        }
        if session.compositorSettling {
            // A future display-link target can precede the actual final
            // presentation. Wait for the compositor's media-time deadline.
            updateCompositorSettle(elapsedMs: (CACurrentMediaTime() - session.settleStartMediaTime) * 1000)
            return
        }
        let frameTargetTime = link.targetTimestamp
        if session.settleStartMediaTime <= 0 {
            let frameStep = max(1.0 / 120.0, min(1.0 / 30.0, link.targetTimestamp - link.timestamp))
            session.settleStartMediaTime = frameTargetTime - frameStep
        }
        let elapsedMs = (frameTargetTime - session.settleStartMediaTime) * 1000.0
        let t = session.settleDurationMs > 0 ? min(1.0, max(0.0, elapsedMs / session.settleDurationMs)) : 1.0
        let progress = EBookSlideGeometry.settleProgress(
            t: t,
            start: session.settleStartProgress,
            end: session.settleEndProgress,
            velocity: session.settleVelocity,
            duration: session.settleDurationMs
        )
        session.progress = progress
        activeSession = session
        overlayView.updatePose(
            progress: progress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        if t >= 1.0 {
            stopDisplayLink()
            finishDisplayLinkSettle()
        }
    }

    private func updateCompositorSettle(elapsedMs: Double) {
        guard let session = activeSession, session.compositorSettling, session.isSettling else { return }
        if elapsedMs >= session.settleDurationMs {
            stopDisplayLink()
            finishDisplayLinkSettle()
            return
        }
        guard !session.jsCommitDispatched else { return }
        if session.kind == .sameSection {
            let leadMs = min(Self.cachedSettleCommitLeadMs, session.settleDurationMs / 2)
            guard elapsedMs >= session.settleDurationMs - leadMs else { return }
        }
        guard let state = knownState, state.context == session.commitContext,
              pendingPeekRestoreTask == nil, !harvestGate.isPeekActive,
              invalidation.purge == nil, invalidation.currentPage == nil,
              invalidation.tracking == nil, !invalidation.requiresStateSync,
              inFlightJSCommitTask == nil, pendingChainedCommit == nil
        else { return }

        if session.kind == .crossChapter {
            // Start the actual foreground navigation from the first compositor
            // tick. The existing chapter view owns layout and publication, so
            // there is no second iframe, duplicate relocation or speculative UI.
            guard state.pageIndex == session.page else { return }
            dispatchChapterCommit(overlappingSettle: true)
            return
        }
        let canOverlapCachedSettle = session.cachedSettleTrackingSignature == state.trackingSignature
        let canOverlapPaperMissSettle = session.destinationImage == nil && !session.ownsLiveUnderneathJump
        guard canOverlapCachedSettle || canOverlapPaperMissSettle else { return }
        // The opaque sheets continue animating while the live WebView turns
        // behind them. Neither endpoint can release the cover on its own.
        dispatchSameSectionCommit(overlappingSettle: true)
        scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
    }

    private func finishDisplayLinkSettle() {
        guard var session = activeSession, session.isSettling else { return }
        session.progress = session.settleEndProgress
        session.displayLinkCompleted = true
        activeSession = session

        if !session.shouldCommit {
            let seq = session.seq
            if session.isNativeChained {
                rollbackCancelledChainedSession(session)
                return
            }
            let allowHarvest = endActiveSession(hideOverlay: true)
            dispatchJSCancelOnly(seq: seq)
            if allowHarvest, knownState?.enabled == true {
                scheduleIdleHarvest()
            }
            return
        }

        if !session.travelDirectionRecorded {
            session.travelDirectionRecorded = true
            activeSession = session
            recordTravelDirection(
                session.direction,
                resetStreakToFull: session.kind == .crossChapter
            )
        }

        if session.kind == .sameSection {
            session.enterCovering(isCrossChapter: false)
            activeSession = session
            lastCoverLockedAt = CACurrentMediaTime()
            Self.trace("coverLocked seq=\(session.seq) p->\(session.targetPage) overlap=\(session.commitOverlappedSettle) nbrWasNil=\(session.destinationImage == nil)")
            overlayView.lockCommittedCover(direction: session.direction)
            if !finishCommitCoverIfReady() {
                dispatchSameSectionCommit(overlappingSettle: false)
                scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
            }
            return
        }

        // Cross-chapter commit: keep native spinner card covering webView while chapter loads & settles.
        session.enterCovering(isCrossChapter: true)
#if DEBUG && os(iOS)
        lastCoverLockedAt = CACurrentMediaTime()
#endif
        activeSession = session
        overlayView.lockCommittedCover(direction: session.direction)
        if session.jsCommitDispatched {
            finishCommitCoverIfReady()
        } else {
            dispatchChapterCommit(overlappingSettle: false)
        }
    }

    private func dispatchChapterCommit(overlappingSettle: Bool) {
        guard var session = activeSession, session.kind == .crossChapter, !session.jsCommitDispatched else { return }
        session.commitOverlappedSettle = overlappingSettle
        activeSession = session
        purgeRingBuffer()
        if session.isNativeChained {
            session.jsCommitDispatched = true
            activeSession = session
            enqueueChainedCommit(PendingChainedCommit(
                sessionSeq: session.seq,
                sectionIndex: session.sectionIndex,
                targetPage: session.targetPage,
                direction: session.direction,
                kind: .crossChapter,
                context: nil,
                sourceNavHidden: nil
            ))
        } else {
            dispatchJSCompletion(for: session, committed: true)
        }
        scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.crossChapterCoverSafetyTimeoutNanoseconds)
    }

    private func dispatchSameSectionCommit(overlappingSettle: Bool) {
        guard var session = activeSession, !session.jsCommitDispatched else { return }
        if !session.travelDirectionRecorded {
            session.travelDirectionRecorded = true
            recordTravelDirection(session.direction)
        }
        session.commitOverlappedSettle = overlappingSettle
        activeSession = session
        if !session.isNativeChained {
            dispatchJSCompletion(for: session, committed: true)
            return
        }
        session.jsCommitDispatched = true
        activeSession = session
        if let ctx = session.commitContext {
            promoteRingBufferToPage(
                session.targetPage,
                context: ctx,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak
            )
            prepareNearWindowEntriesForDisplay(around: session.targetPage, context: ctx)
        }
        enqueueChainedCommit(PendingChainedCommit(
            sessionSeq: session.seq,
            sectionIndex: session.sectionIndex,
            targetPage: session.targetPage,
            direction: session.direction,
            kind: .sameSection,
            context: session.commitContext,
            sourceNavHidden: session.destinationDisplayedNavHidden
        ))
    }

    @discardableResult
    private func finishCommitCoverIfReady() -> Bool {
        guard let session = activeSession, session.covering, session.jsCommitDispatched,
              inFlightJSCommitTask == nil, pendingChainedCommit == nil,
              !session.commitOverlappedSettle || (session.displayLinkCompleted && session.jsCommitCompleted)
        else { return false }
        let allowHarvest = endActiveSession(hideOverlay: true)
        if !replayPendingBeginIfAvailable(), allowHarvest {
            schedulePostTurnHarvest()
        }
        return true
    }

    private func enqueueChainedCommit(_ commit: PendingChainedCommit) {
        pendingChainedCommit = commit
        if inFlightJSCommitTask == nil {
            startCommitPipelineTask(initialSession: nil, committed: true)
        }
    }

    private func dispatchJSCompletion(for snapshot: ActiveSession, committed: Bool) {
        guard var session = activeSession, session.seq == snapshot.seq, !session.jsCommitDispatched else { return }
        session.jsCommitDispatched = true
        session.isCommitting = committed || session.covering
        activeSession = session
        startCommitPipelineTask(initialSession: snapshot, committed: committed)
    }

    private func startCommitPipelineTask(initialSession: ActiveSession?, committed: Bool) {
        if committed,
           let snapshot = initialSession,
           snapshot.kind == .sameSection,
           snapshot.direction > 0,
           let sourceImage = snapshot.sourceImage,
           let ctx = snapshot.commitContext {
            let trackingSig = knownState?.trackingSignature ?? ""
            // A provisional image may have different paint or tracking. Never
            // promote it to an exact reverse hit under the current live key.
            if snapshot.sourceImageTrackingSignature == trackingSig,
               ringBuffer.matchingEntry(
                forPage: snapshot.page,
                context: ctx,
                requiredNavHidden: snapshot.sourceNavHidden,
                requiredTrackingSignature: trackingSig
            ) == nil {
                let sourceKey = EBookSlideSnapshotCacheKey(
                    context: ctx,
                    pageIndex: snapshot.page,
                    capturedNavHidden: snapshot.sourceNavHidden,
                    trackingSignature: trackingSig
                )
                _ = storeInRingBuffer(sourceImage, for: sourceKey, anchorPage: snapshot.targetPage)
            }
            if cachedPageReadState(forPage: snapshot.page, context: ctx, trackingSignature: trackingSig) == nil,
               let anchor = chromeLabelsAnchor,
               anchor.sectionIndex == snapshot.sectionIndex,
               anchor.pageIndex == snapshot.page,
               anchor.chrome.showsMarkReadButton {
                recordPageReadState(
                    PageReadState(isRead: anchor.chrome.currentPageIsRead, canUnmark: anchor.chrome.currentPageCanUnmark),
                    forPage: snapshot.page,
                    context: ctx,
                    trackingSignature: trackingSig
                )
            }
        }
        // Once a native reverse turn locks its opaque cover, a late
        // preview cannot help the animation. The commit finalizes the JS
        // peek itself. A cancelled snapshot callback must never gate it.
        if committed, let session = activeSession, session.isNativeChained,
           session.kind == .sameSection, session.direction < 0, session.covering,
           session.destinationImage == nil, pendingTouchNeighborSnapshotTask != nil {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            pendingTouchNeighborSnapshotTaskID &+= 1
        }
        let neighborCaptureTask = pendingTouchNeighborSnapshotTask
        let activeUsesLiveUnderneathJump = committed && activeSession?.ownsLiveUnderneathJump == true
        let preserveBackwardNeighborCapture = committed
            && activeSession?.kind == .sameSection
            && (activeSession?.direction ?? 0) < 0
            && activeSession?.destinationImage == nil
            && neighborCaptureTask != nil
        if !activeUsesLiveUnderneathJump && !preserveBackwardNeighborCapture {
            neighborCaptureTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        // A cached drag may animate before the DOM returns, but a navigation
        // must never commit against the speculative position.
        let waitForIdleRestore = restoringInterruptedHarvest
        if committed && !preserveBackwardNeighborCapture && !waitForIdleRestore {
            cancelPendingPeekRestore(hideCurtain: true)
        }

        let taskID = UUID()
        inFlightJSCommitID = taskID
        if committed, let snapshot = initialSession, snapshot.kind == .sameSection {
            inFlightSameSectionCommitTarget = (snapshot.sectionIndex, snapshot.targetPage, snapshot.destinationNavHidden)
        } else {
            inFlightSameSectionCommitTarget = nil
        }
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.inFlightJSCommitID == taskID {
                    self.inFlightJSCommitID = nil
                    self.inFlightJSCommitTask = nil
                    self.inFlightSameSectionCommitTarget = nil
                    // The host can unload while a protected commit waits for
                    // a capture. Release any deferred interruption on that exit.
                    self.drainPendingPurgeIfIdle()
                }
            }
            if !activeUsesLiveUnderneathJump, let neighborCaptureTask {
                await neighborCaptureTask.value
            }
            guard let self, !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
            if committed && preserveBackwardNeighborCapture {
                self.cancelPendingPeekRestore(hideCurtain: true)
            }
            if !committed || waitForIdleRestore, let pendingRestore = self.pendingPeekRestoreTask {
                let waitStart = CACurrentMediaTime()
                await pendingRestore.value
                Self.trace("commit waited pendingPeekRestore ms=\(Int((CACurrentMediaTime() - waitStart) * 1000.0))")
            }
            guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }

            if let snapshot = initialSession {
                guard let webView = self.host?.webView,
                      self.host?.isWebViewUnloaded == false else {
                    self.endActiveSessionIfMatching(seq: snapshot.seq)
                    return
                }
                let seq = snapshot.seq
                let kind = snapshot.kind
                let direction = snapshot.direction
                let expectedTargetPage = snapshot.targetPage
                let commitContext = snapshot.commitContext
                let commitStart = CACurrentMediaTime()
                let prevTrackSig = self.knownState?.trackingSignature ?? ""
                Self.trace("commitStart(init) seq=\(seq) p->\(expectedTargetPage)")
                let result = await self.callAsyncJS(
                    """
                    if (typeof window.manabiCompleteNativeSlideTurn !== 'function') {
                        return { ok: false, moved: false };
                    }
                    return await window.manabiCompleteNativeSlideTurn(seq, committed, {
                        clearDeferredSwipe, maxTouchStartEpochMs, kind, direction, sourceNavHidden
                    });
                    """,
                    arguments: [
                        "seq": seq,
                        "committed": committed,
                        "kind": kind.rawValue,
                        "direction": direction,
                        "sourceNavHidden": snapshot.destinationDisplayedNavHidden,
                        "maxTouchStartEpochMs": self.lastConsumedNativeTouchStartEpochMs,
                        "clearDeferredSwipe": self.pendingChainedCommit != nil || self.activeSession?.isNativeChained == true,
                    ],
                    in: webView
                ) as? [String: Any]
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                let commitMs = Int((CACurrentMediaTime() - commitStart) * 1000.0)
                if committed,
                   (result?["supersededByChainedJump"] as? Bool) != true,
                   !self.newerSessionOwnsActivePeek(excludingSeq: seq) {
                    self.harvestGate.markPeekRestored()
                }
                let newTrackSig = (result?["trackingSignature"] as? String) ?? ""
                Self.trace("commitDone(init) seq=\(seq) p->\(expectedTargetPage) ms=\(commitMs) scrollMs=\(result?["traceScrollMs"] ?? "-") relocMs=\(result?["traceRelocateWaitMs"] ?? "-") paintVer=\(result?["tracePaintVer"] ?? "-") mutVer=\(result?["traceMutVer"] ?? "-") moved=\(result?["moved"] ?? false) nbrWasNil=\(snapshot.destinationImage == nil) sigChanged=\(!newTrackSig.isEmpty && newTrackSig != prevTrackSig)")
                let hasMoreChainedWork = self.pendingChainedCommit != nil
                    || (self.activeSession != nil && self.activeSession?.seq != seq && self.activeSession?.covering != true)
                let commitWasRejected = self.applyJSCommitResult(
                    result,
                    committed: committed,
                    kind: kind,
                    direction: direction,
                    expectedTargetPage: expectedTargetPage,
                    commitContext: commitContext,
                    shouldUpdateRingBuffer: !hasMoreChainedWork
                )
                self.finishJSCommit(seq: seq, rejected: commitWasRejected)
            }

            while !Task.isCancelled,
                  self.inFlightJSCommitID == taskID,
                  let nextCommit = self.pendingChainedCommit {
                if nextCommit.kind == .sameSection,
                   let currentSession = self.activeSession,
                   currentSession.seq != nextCommit.sessionSeq,
                   currentSession.sectionIndex == nextCommit.sectionIndex,
                   currentSession.kind == .sameSection,
                   currentSession.didStartLiveUnderneathJump,
                   !currentSession.isLiveUnderneathRevealed,
                   !(currentSession.isSettling && !currentSession.shouldCommit),
                   let liveJumpTask = self.pendingTouchNeighborSnapshotTask {
                    await liveJumpTask.value
                    guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                    if self.pendingChainedCommit?.sessionSeq != nextCommit.sessionSeq {
                        continue
                    }
                }
                self.pendingChainedCommit = nil
                self.inFlightSameSectionCommitTarget = nextCommit.kind == .sameSection
                    ? (nextCommit.sectionIndex, nextCommit.targetPage, nextCommit.direction > 0)
                    : nil
                self.cancelPendingPeekRestore(hideCurtain: true)
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else {
                    return
                }
                guard let webView = self.host?.webView,
                      self.host?.isWebViewUnloaded == false else {
                    self.endActiveSessionIfMatching(seq: nextCommit.sessionSeq)
                    return
                }
                let chainedCommitStart = CACurrentMediaTime()
                let prevTrackSig = self.knownState?.trackingSignature ?? ""
                Self.trace("commitStart(chain) seq=\(nextCommit.sessionSeq) p->\(nextCommit.targetPage)")
                let result = await self.callAsyncJS(
                    """
                    if (typeof window.manabiCommitNativeChainedTurn !== 'function') {
                        return { ok: false, committed: false, moved: false };
                    }
                    return await window.manabiCommitNativeChainedTurn({
                        sectionIndex: sectionIndex,
                        targetPage: targetPage,
                        direction: direction,
                        kind: kind,
                        seq: seq,
                        sourceNavHidden: sourceNavHidden,
                        maxTouchStartEpochMs: maxTouchStartEpochMs
                    });
                    """,
                    arguments: [
                        "sectionIndex": nextCommit.sectionIndex,
                        "targetPage": nextCommit.targetPage,
                        "direction": nextCommit.direction,
                        "kind": nextCommit.kind.rawValue,
                        "seq": nextCommit.sessionSeq,
                        "sourceNavHidden": nextCommit.sourceNavHidden ?? NSNull(),
                        "maxTouchStartEpochMs": self.lastConsumedNativeTouchStartEpochMs,
                    ],
                    in: webView
                ) as? [String: Any]
#if DEBUG
                await self.holdSlideReceiptForUITest(nextCommit)
#endif
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                let chainedCommitMs = Int((CACurrentMediaTime() - chainedCommitStart) * 1000.0)
                if (result?["supersededByChainedJump"] as? Bool) != true,
                   !self.newerSessionOwnsActivePeek(excludingSeq: nextCommit.sessionSeq) {
                    self.harvestGate.markPeekRestored()
                }
                let newTrackSig = (result?["trackingSignature"] as? String) ?? ""
                Self.trace("commitDone(chain) seq=\(nextCommit.sessionSeq) p->\(nextCommit.targetPage) ms=\(chainedCommitMs) scrollMs=\(result?["traceScrollMs"] ?? "-") relocMs=\(result?["traceRelocateWaitMs"] ?? "-") paintVer=\(result?["tracePaintVer"] ?? "-") mutVer=\(result?["traceMutVer"] ?? "-") moved=\(result?["moved"] ?? false) sigChanged=\(!newTrackSig.isEmpty && newTrackSig != prevTrackSig)")
                let hasMoreChainedWork = self.pendingChainedCommit != nil
                    || (self.activeSession != nil && self.activeSession?.seq != nextCommit.sessionSeq && self.activeSession?.covering != true)
                let commitWasRejected = self.applyJSCommitResult(
                    result,
                    committed: true,
                    kind: nextCommit.kind,
                    direction: nextCommit.direction,
                    expectedTargetPage: nextCommit.targetPage,
                    commitContext: nextCommit.context,
                    shouldUpdateRingBuffer: !hasMoreChainedWork
                )
                self.finishJSCommit(seq: nextCommit.sessionSeq, rejected: commitWasRejected)
            }

            guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
            self.inFlightJSCommitID = nil
            self.inFlightJSCommitTask = nil
            self.inFlightSameSectionCommitTarget = nil

            if self.activeSession != nil {
                self.preemptForPendingChapterBegin()
                self.finishCommitCoverIfReady()
            } else {
                self.setSlideTransitionActivePublished(false)
                if self.activeSession == nil {
                    self.overlayView.hideSlideLayers()
                }
                let allowHarvest = self.drainPendingPurgeIfIdle()
                if !self.replayPendingBeginIfAvailable(), allowHarvest {
                    self.schedulePostTurnHarvest()
                }
            }
        }
        inFlightJSCommitTask = task
    }

    private func finishJSCommit(seq: Int, rejected: Bool) {
        // A rejection cannot authorize a queued turn, even when an earlier
        // state publication already identified its expected landing page.
        if rejected, pendingChainedCommit == nil, activeSession == nil || activeSession?.seq == seq,
           let pending = pendingBeginAfterProtectedCommit, pending.requiredDestination == .sameSection {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        // A cancelled follow-up can already be covering the same page under
        // a new sequence. Its pixels can be retained, but it owns the chrome.
        if pendingChainedCommit != nil || activeSession?.seq != seq {
            revealPendingHighlights(animate: false)
        }
        guard var current = activeSession, current.seq == seq else { return }
        current.jsCommitCompleted = true
        if rejected { current.jsCommitRejected = true }
        activeSession = current
    }

    private func restoreInFlightCommitCover(from session: ActiveSession) {
        stopDisplayLink()
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        let coverDirection = Self.coverLockDirectionForCurrentPage(
            direction: session.direction,
            kind: session.kind
        )
        overlayView.lockCommittedCover(direction: coverDirection)
        // A live fallback view already occupies the locked sheet. A cached
        // image of that page can have different paint and must not replace it.
        let fallback = session.sourceImage == nil && session.sourceImageNavHidden == nil ? session.commitContext.flatMap {
            ringBuffer.matchingEntry(forPage: session.page, context: $0)
        } : nil
        let coverImage = session.sourceImage ?? fallback?.image
        let coverNavHidden = fallback?.key.capturedNavHidden ?? session.sourceImageNavHidden
        var coveringSession = ActiveSession(
            seq: session.seq,
            sectionIndex: session.sectionIndex,
            page: session.page,
            targetPage: session.page,
            totalPages: session.totalPages,
            direction: coverDirection,
            reading: session.reading,
            kind: .sameSection,
            hasPrevSection: session.hasPrevSection,
            hasNextSection: session.hasNextSection,
            startX: session.startX,
            width: session.width,
            baseProgress: 0,
            progress: 1,
            isTouchDriven: false,
            commitContext: session.commitContext,
            isNativeChained: true,
            hasDeferredIntermediateCommit: session.hasDeferredIntermediateCommit,
            sourceNavHidden: session.sourceNavHidden,
            sourceImageNavHidden: coverNavHidden,
            sourceImage: coverImage,
            sourceImageTrackingSignature: fallback?.key.trackingSignature ?? session.sourceImageTrackingSignature,
            destinationImage: coverImage,
            destinationImageNavHidden: coverNavHidden,
            didStartLiveUnderneathJump: session.didStartLiveUnderneathJump,
            liveJumpSentToWebKit: session.liveJumpSentToWebKit,
            isLiveUnderneathRevealed: session.isLiveUnderneathRevealed
        )
        coveringSession.enterCovering(isCrossChapter: false)
        coveringSession.jsCommitDispatched = true
        coveringSession.displayLinkCompleted = true
        coveringSession.travelDirectionRecorded = true
        activeSession = coveringSession
        scheduleSafetyTimeout(seq: coveringSession.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
    }

    /// Returns `true` when a same-section turn failed or JS declined to commit it.
    @discardableResult
    private func applyJSCommitResult(
        _ result: [String: Any]?,
        committed: Bool,
        kind: EBookSlideKind,
        direction: Int,
        expectedTargetPage: Int,
        commitContext: EBookSlideSnapshotContext?,
        shouldUpdateRingBuffer: Bool
    ) -> Bool {
        let ok = (result?["ok"] as? Bool) ?? false
        let moved = (result?["moved"] as? Bool) ?? false
        let reading = (result?["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let liveNavHidden = (result?["liveNavHidden"] as? Bool) ?? (direction > 0)
        let reportedTrackingSignature = result?["trackingSignature"] as? String
        let reportedSection = (result?["sectionIndex"] as? NSNumber)?.intValue
        let reportedPage = (result?["pageIndex"] as? NSNumber)?.intValue
        let reportedTotalPages = (result?["totalPages"] as? NSNumber)?.intValue
        let sectionEdges = resolvedSectionEdges(
            from: result,
            sectionIndex: reportedSection ?? commitContext?.sectionIndex
        )
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection

        guard committed else { return false }
        if (result?["supersededByChainedJump"] as? Bool) == true {
            pendingHighlightTransition = nil
            return false
        }

        if kind == .sameSection, !ok || (!moved && (result?["committed"] as? Bool) == false) {
            // A rejected turn no longer owns the page. Clear any prior chained
            // highlight transition so cover lift cannot replay a stale reveal,
            // and reconcile through the live state path after the chain ends.
            pendingHighlightTransition = nil
            invalidation.requiresStateSync = true
            if let reportedSection, let currentSection = knownState?.context.sectionIndex ?? activeSession?.sectionIndex,
               reportedSection != currentSection {
                // The live reader already left our chapter. Do not chain from
                // its snapshots or discard a new chapter already published.
                invalidation.requestPurge(clearKnownState: true)
                if pendingChainedCommit?.sectionIndex == currentSection { pendingChainedCommit = nil }
                drainPendingPurgeIfIdle()
            } else if !ok, shouldUpdateRingBuffer {
                // A failed bridge call may have moved the WebView before it lost its reply.
                invalidation.requestPurge(clearKnownState: true)
            }
            return true
        }

        if let token = (result?["highlightTransition"] as? NSNumber)?.intValue {
            let fromHidden = (result?["highlightTransitionFromHidden"] as? Bool)
                ?? activeSession?.sourceNavHidden
                ?? !liveNavHidden
            let toHidden = (result?["highlightTransitionToHidden"] as? Bool)
                ?? liveNavHidden
            pendingHighlightTransition = PendingHighlightTransition(
                token: token,
                fromHidden: fromHidden,
                toHidden: toHidden
            )
        } else {
            pendingHighlightTransition = nil
        }
        if let reportedTrackingSignature {
            if let deferred = invalidation.tracking,
               kind == .sameSection, invalidation.purge == nil,
               deferred.context == commitContext, deferred.signature == reportedTrackingSignature {
                applyTrackingUpdate(deferred)
            }
            invalidation.tracking = nil
        }

        let sectionMatchesContext = commitContext.map { ctx in
            (reportedSection == nil || reportedSection == ctx.sectionIndex)
                && (reportedTotalPages == nil || reportedTotalPages == ctx.totalPages)
        } ?? false
        if kind == .crossChapter || (kind == .sameSection && !sectionMatchesContext) {
            recordTravelDirection(direction, resetStreakToFull: true)
            if shouldUpdateRingBuffer {
                purgeRingBuffer()
            } else {
                invalidation.requestPurge()
            }
            if let existing = knownState,
               let sectionIndex = reportedSection,
               let pageIndex = reportedPage,
               let totalPages = reportedTotalPages,
               EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(pageIndex, totalPages: totalPages) {
                let published = activeSession?.publishedChapterContext
                let updatedContext: EBookSlideSnapshotContext
                if let published, published.packageURL == existing.context.packageURL,
                   published.sectionIndex == sectionIndex, published.totalPages == totalPages {
                    updatedContext = published
                } else {
                    updatedContext = existing.context.withSection(sectionIndex: sectionIndex, totalPages: totalPages)
                }
#if os(iOS)
                if updatedContext != (published ?? existing.context) {
                    touchTracker?.invalidateTouchTarget()
                }
#endif
                if activeSession?.kind == .crossChapter {
                    activeSession?.publishedChapterContext = updatedContext
                }
                invalidation.currentPage = nil
                knownState = existing.updating(
                    context: updatedContext,
                    pageIndex: pageIndex,
                    liveNavHidden: liveNavHidden,
                    trackingSignature: reportedTrackingSignature ?? existing.trackingSignature,
                    enabled: true,
                    reading: reading,
                    hasPrevSection: hasPrevSection,
                    hasNextSection: hasNextSection
                )
            }
            return false
        }

        if kind == .sameSection {
            // An offer can arrive while hydration withholds stateReady. Carry
            // the confirmed read bit into the committed signature now, so
            // retiring Undo before a reverse drag leaves the compact Read face.
            if let ctx = commitContext, let reportedTrackingSignature {
                pageReads.commitTrackingSignature(reportedTrackingSignature, context: ctx)
            }
            let landedPage = reportedPage ?? expectedTargetPage
            if moved, let ctx = commitContext {
                if shouldUpdateRingBuffer {
                    promoteRingBufferToPage(
                        landedPage,
                        context: ctx,
                        preferredDirection: preferredHarvestDirection,
                        directionStreak: preferredHarvestDirectionStreak
                    )
                    prepareNearWindowEntriesForDisplay(around: landedPage, context: ctx)
                }
                invalidation.currentPage = nil
                knownState = KnownState(
                    context: ctx,
                    pageIndex: landedPage,
                    liveNavHidden: liveNavHidden,
                    trackingSignature: reportedTrackingSignature ?? knownState?.trackingSignature ?? "",
                    themeBackground: knownState?.themeBackground ?? "",
                    enabled: true,
                    reading: reading,
                    hasPrevSection: hasPrevSection,
                    hasNextSection: hasNextSection
                )
            } else if !moved {
                if ok,
                   let actualPage = reportedPage,
                   let ctx = commitContext {
                    if shouldUpdateRingBuffer {
                        promoteRingBufferToPage(
                            actualPage,
                            context: ctx,
                            preferredDirection: preferredHarvestDirection,
                            directionStreak: preferredHarvestDirectionStreak
                        )
                        prepareNearWindowEntriesForDisplay(around: actualPage, context: ctx)
                    } else if actualPage != expectedTargetPage {
                        invalidation.requestPurge()
                    }
                    invalidation.currentPage = nil
                    knownState = KnownState(
                        context: ctx,
                        pageIndex: actualPage,
                        liveNavHidden: liveNavHidden,
                        trackingSignature: reportedTrackingSignature ?? knownState?.trackingSignature ?? "",
                        themeBackground: knownState?.themeBackground ?? "",
                        enabled: true,
                        reading: reading,
                        hasPrevSection: hasPrevSection,
                        hasNextSection: hasNextSection
                    )
                } else if shouldUpdateRingBuffer {
                    purgeRingBuffer()
                } else {
                    invalidation.requestPurge()
                }
            }
        }
        return false
    }

    private func schedulePostTurnHarvest() {
        scheduleHarvestForKnownPage(
            maxNeighbors: activeMaxNeighborSnapshots(),
            immediateDelayNanoseconds: Self.postTurnImmediateHarvestDelayNanoseconds
        )
    }

    private func scheduleHarvestForKnownPage(maxNeighbors: Int, immediateDelayNanoseconds: UInt64) {
        guard let state = knownState, state.enabled else { return }
        let missing = ringBuffer.missingWindowTargets(
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors,
            requiredTrackingSignature: state.trackingSignature
        )
        let needsCurrent = ringBuffer.matchingEntry(
            forPage: state.pageIndex,
            context: state.context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature
        ) == nil
        guard pendingForceStateSyncHarvest || needsCurrent || !missing.isEmpty else { return }
        harvestPreflightRetryCount = 0
        let delay: UInt64
        if pendingForceStateSyncHarvest || needsCurrent {
            delay = immediateDelayNanoseconds
        } else if !rapidHarvestBatch(from: missing, for: state).isEmpty {
            delay = Self.rapidHarvestDelayNanoseconds
        } else {
            // Only a reverse neighbor or lookahead page with current tracking can
            // wait 320ms for a chrome-only refresh; absent/stale lookahead pages
            // warm quickly so consecutive swipes stay cached.
            let needsNeighbor = missing.contains { target in
                target.isImmediateNeighbor && (
                    target.pageIndex == state.pageIndex + preferredHarvestDirection
                    || ringBuffer.matchingEntry(
                        forPage: target.pageIndex, context: state.context,
                        requiredTrackingSignature: state.trackingSignature
                    ) == nil
                )
            }
            let needsUncachedLookahead = !needsNeighbor && missing.contains { target in
                !target.isImmediateNeighbor
                    && (target.pageIndex - state.pageIndex) * preferredHarvestDirection >= 2
                    && ringBuffer.matchingEntry(
                        forPage: target.pageIndex, context: state.context,
                        requiredTrackingSignature: state.trackingSignature
                    ) == nil
            }
            if needsNeighbor {
                delay = immediateDelayNanoseconds
            } else if needsUncachedLookahead {
                delay = Self.lookaheadContinuationHarvestDelayNanoseconds
            } else {
                delay = Self.postTurnLookaheadHarvestDelayNanoseconds
            }
        }
        scheduleIdleHarvest(delayNanoseconds: delay)
    }

    private func rapidHarvestBatch(
        from missing: [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget],
        for state: KnownState
    ) -> [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget] {
        guard let direction = harvestTurnCadence.rapidDirection(at: CACurrentMediaTime()) else { return [] }
        return ringBuffer.rapidHarvestBatch(
            from: missing,
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature,
            direction: direction
        )
    }

    private func dispatchJSCancelOnly(seq: Int) {
        guard seq > 0, let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        Task { @MainActor [weak self] in
            _ = await self?.callAsyncJS(
                """
                if (typeof window.manabiCompleteNativeSlideTurn === 'function') {
                    return await window.manabiCompleteNativeSlideTurn(seq, false);
                }
                return null;
                """,
                arguments: ["seq": seq],
                in: webView
            )
        }
    }

    private func cancelSessionAndNotifyJS(seq: Int, notifyJS: Bool) {
        let allowHarvest = endActiveSession(hideOverlay: true)
        if notifyJS {
            dispatchJSCancelOnly(seq: seq)
        }
        if allowHarvest, knownState?.enabled == true {
            scheduleIdleHarvest()
        }
    }

    private func endActiveSessionIfMatching(seq: Int) {
        guard activeSession?.seq == seq else { return }
        endActiveSession(hideOverlay: true)
    }

    private func matchesCommitDestination(_ pending: PendingBeginRequest) -> Bool {
        guard let state = knownState, let webView = pending.webView, host?.webView === webView else { return false }
        return pending.body["sectionIndex"] as? Int == state.context.sectionIndex
            && pending.body["page"] as? Int == state.pageIndex
            && pending.body["totalPages"] as? Int == state.context.totalPages
    }

    private func preemptForPendingChapterBegin() {
        guard let session = activeSession, session.kind == .crossChapter, session.jsCommitCompleted,
              let pending = pendingBeginAfterProtectedCommit, pending.requiredDestination == .chapter else { return }
        guard matchesCommitDestination(pending) else {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
            return
        }
        if session.isSettling { handleJSPreempt(["seq": session.seq]) }
    }

    @discardableResult
    private func replayPendingBeginIfAvailable() -> Bool {
        guard activeSession == nil,
              let pending = pendingBeginAfterProtectedCommit else {
            return false
        }
        pendingBeginAfterProtectedCommit = nil
        guard let webView = pending.webView,
              host?.isWebViewUnloaded == false else {
            dispatchJSCancelOnly(seq: pending.seq)
            return false
        }
        if !matchesCommitDestination(pending) {
            dispatchJSCancelOnly(seq: pending.seq)
            return false
        }
        if pending.requiredDestination == .chapter {
            lastNativeChainedTouchEndUptime = 0
            lastNativeChainedTouchEndSectionIndex = nil
        }
        handleBegin(
            pending.body,
            webView: webView,
            isChainedContinuation: pending.requiredDestination != .chapter,
            hasPendingFinish: pending.pendingFinish != nil
        )
        guard activeSession?.seq == pending.seq else {
            return activeSession != nil
        }
        if let latestProgress = pending.latestProgress {
            handleJSUpdate([
                "seq": pending.seq,
                "progress": latestProgress,
            ])
        }
        if let pendingFinish = pending.pendingFinish {
            var finishBody: [String: Any] = [
                "seq": pending.seq,
                "commit": pendingFinish.commit,
                "force": pendingFinish.force,
            ]
            if let velocity = pendingFinish.velocity {
                finishBody["velocity"] = velocity
            }
            handleJSFinish(finishBody)
        }
        if pending.preemptRequested {
            handleJSPreempt(["seq": pending.seq])
        }
        return activeSession != nil
    }

    /// Drains any deferred non-destructive invalidation once no session or JS commit is active.
    /// Returns `false` when the deferred invalidation suppressed re-harvesting (e.g. background/memoryWarning).
    @discardableResult
    private func drainPendingPurgeIfIdle() -> Bool {
        guard activeSession == nil, inFlightJSCommitTask == nil, pendingChainedCommit == nil else {
            return true
        }
        inputInterruptedDuringCommit = false
        let pending = invalidation
        invalidation = DeferredInvalidation()
        if let purge = pending.purge {
            let shouldReschedule = purge.reschedule
            let shouldClearKnownState = purge.clearKnownState
            pendingForceStateSyncHarvest = shouldReschedule && pending.requiresStateSync
            if shouldClearKnownState { knownState = nil }
            // A deferred invalidation can preserve page identity even though
            // the interaction (for example, before backgrounding) has ended.
            if let pending = pendingBeginAfterProtectedCommit,
               shouldClearKnownState || pending.requiredDestination == .sameSection {
                pendingBeginAfterProtectedCommit = nil
                dispatchJSCancelOnly(seq: pending.seq)
            }
            purgeRingBuffer()
            if shouldReschedule && knownState == nil {
                scheduleIdleHarvest()
            }
            return shouldReschedule
        }
        if let currentPage = pending.currentPage {
            let invalidatedPage = currentPage.index
            let updatedLiveNavHidden = currentPage.liveNavHidden
            if let existing = knownState,
               invalidatedPage == nil || invalidatedPage == existing.pageIndex {
                if let updatedLiveNavHidden {
                    knownState = existing.updating(liveNavHidden: updatedLiveNavHidden)
                }
                if let removedID = ringBuffer.removeEntry(forPage: existing.pageIndex) {
                    cancelDisplayPreparationTasks(for: [removedID])
                }
            }
        }
        if pending.requiresStateSync {
            if let deferred = pending.tracking {
                if let existing = knownState, existing.context == deferred.context {
                    applyTrackingUpdate(deferred)
                    knownState = existing.updating(trackingSignature: deferred.signature)
                }
            }
            pendingForceStateSyncHarvest = true
            if knownState?.enabled == true {
                scheduleIdleHarvest()
            }
        }
        return true
    }

    @discardableResult
    private func endActiveSession(hideOverlay: Bool, skipPeekScrollRestore: Bool = false) -> Bool {
        cancelChapterPreparation()
        stopDisplayLink()
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        let touchPeekCurtain = activeTouchPeekCurtainImage
        activeTouchPeekCurtainImage = nil
        if harvestGate.isPeekActive && pendingPeekRestoreTask == nil {
            let needsRestore = harvestGate.cancelForInvalidation()
            if needsRestore {
                if !skipPeekScrollRestore, hideOverlay, overlayView.curtainImage == nil, let touchPeekCurtain {
                    overlayView.showCurtain(touchPeekCurtain)
                }
                triggerPeekRestoreIfNeeded(skipScrollRestore: skipPeekScrollRestore)
            }
        }
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        let endedSession = activeSession
        activeSession = nil
        if hideOverlay {
            // If a rapid drag ended/cancelled while an aborted silent peek is still restoring
            // in WebContent, restore the curtain over the WebView until the restore finishes.
            // When the live drag used a synchronous `snapshotView` fallback (`touchPeekCurtain == nil`),
            // keep the current page's slide layer locked as cover until `triggerPeekRestoreIfNeeded` finishes.
            var keepSlideLayersUntilPeekRestore = false
            if pendingPeekRestoreTask != nil && !skipPeekScrollRestore {
                if overlayView.curtainImage == nil, let touchPeekCurtain {
                    overlayView.showCurtain(touchPeekCurtain)
                } else if overlayView.curtainImage != nil {
                    overlayView.restoreCurtainOverSlideLayers()
                } else if let endedSession, !endedSession.awaitingCurrentSnapshot {
                    let coverDirection = (endedSession.covering && endedSession.shouldCommit && endedSession.kind != .rubberBand && !endedSession.isLiveUnderneathRevealed)
                        ? endedSession.direction
                        : Self.coverLockDirectionForCurrentPage(
                            direction: endedSession.direction,
                            kind: endedSession.kind
                        )
                    overlayView.lockCommittedCover(direction: coverDirection)
                    keepSlideLayersUntilPeekRestore = true
                }
            }
            if !keepSlideLayersUntilPeekRestore {
                if let endedSession, endedSession.covering {
                    let coverMs = lastCoverLockedAt > 0 ? Int((CACurrentMediaTime() - lastCoverLockedAt) * 1000.0) : -1
#if DEBUG && os(iOS)
                    if (overlayView as? SlideTransitionOverlayView)?.curlEnabled == true {
                        os_signpost(.event, log: CurlMetrics.log, name: "Destination synchronization", "%d ms", coverMs)
                    }
#endif
                    Self.trace("overlayHide seq=\(endedSession.seq) p->\(endedSession.targetPage) coverHoldMs=\(coverMs) nbrWasNil=\(endedSession.destinationImage == nil)")
                }
                lastCoverLockedAt = 0
                setSlideTransitionActivePublished(false)
                if activeSession == nil {
                    overlayView.hideSlideLayers()
                }
            }
        }
        return drainPendingPurgeIfIdle()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func scheduleSafetyTimeout(seq: Int, nanoseconds: UInt64) {
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.handleSafetyTimeout(seq: seq)
        }
    }

    private func handleSafetyTimeout(seq: Int) {
        guard activeSession?.seq == seq else { return }
#if os(iOS)
        // Only UIKit touch captures can hold a committed turn for neighbor paint.
        if activeSession?.awaitingCommittedPaint == true {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            finishNeighborPaintCapture(seq: seq)
            return
        }
#endif
        clearCommitPipelineState()
        cancelSessionAndNotifyJS(seq: seq, notifyJS: seq > 0)
    }

    // MARK: - Behind-the-Curtain 3-Slot Harvest

    private func needsHarvestForKnownState() -> Bool {
        guard let state = knownState, state.enabled else { return false }
        if pendingForceStateSyncHarvest { return true }
        let needsCurrent = ringBuffer.matchingEntry(
            forPage: state.pageIndex,
            context: state.context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature
        ) == nil
        if needsCurrent { return true }
        return !ringBuffer.missingWindowTargets(
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: activeMaxNeighborSnapshots(),
            requiredTrackingSignature: state.trackingSignature
        ).isEmpty
    }

    private func consumePendingReharvestIfReady() {
        guard pendingReharvestAfterCurrent,
              !harvestGate.isHarvesting,
              !harvestGate.isPeekActive,
              pendingPeekRestoreTask == nil else {
            return
        }
        pendingReharvestAfterCurrent = false
        if activeSession == nil, needsHarvestForKnownState() {
            scheduleIdleHarvest()
        }
    }

    private func cancelIdleHarvest() {
        idleHarvestTask?.task.cancel()
        idleHarvestTask = nil
    }

    private func scheduleIdleHarvest(delayNanoseconds: UInt64 = EBookNativeSlideCoordinator.idleHarvestDelayNanoseconds) {
        if let state = knownState, !state.enabled {
            cancelIdleHarvest()
            pendingReharvestAfterCurrent = false
            return
        }
        if harvestGate.isHarvesting || harvestGate.isPeekActive || pendingPeekRestoreTask != nil {
            pendingReharvestAfterCurrent = true
            return
        }
        // Repeated stateReady publications must not postpone an earlier refill.
        let deadline = DispatchTime.now().uptimeNanoseconds + delayNanoseconds
        if let pending = idleHarvestTask, pending.deadline <= deadline, pending.state == knownState { return }
        idleHarvestTask?.task.cancel()
        let task = Task { @MainActor [weak self] in
            let now = DispatchTime.now().uptimeNanoseconds
            if now < deadline { try? await Task.sleep(nanoseconds: deadline - now) }
            guard let self, !Task.isCancelled else { return }
            self.idleHarvestTask = nil
            self.startIdleHarvest()
        }
        idleHarvestTask = (task, deadline, knownState)
    }

    private func cancelHarvest(restorePeekIfNeeded: Bool) {
        cancelIdleHarvest()
        pendingReharvestAfterCurrent = false
        let needsRestore = harvestGate.cancelForInvalidation()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        if restorePeekIfNeeded && needsRestore {
            if overlayView.curtainImage == nil, let touchPeekCurtain = activeTouchPeekCurtainImage {
                overlayView.showCurtain(touchPeekCurtain)
            }
            activeTouchPeekCurtainImage = nil
            triggerPeekRestoreIfNeeded()
        } else if !needsRestore {
            activeTouchPeekCurtainImage = nil
            overlayView.hideCurtain()
        } else {
            activeTouchPeekCurtainImage = nil
        }
    }

    private func triggerPeekRestoreIfNeeded(skipScrollRestore: Bool = false) {
        guard pendingPeekRestoreTask == nil else { return }
        pendingPeekRestoreTaskID &+= 1
        let taskID = pendingPeekRestoreTaskID
        pendingPeekRestoreTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.pendingPeekRestoreTaskID == taskID {
                    self.pendingPeekRestoreTask = nil
                    self.consumePendingReharvestIfReady()
                }
            }
            guard let self, self.pendingPeekRestoreTaskID == taskID else { return }
            guard let webView = self.host?.webView,
                  self.host?.isWebViewUnloaded == false else {
                self.harvestGate.markPeekRestored()
                self.overlayView.hideCurtain()
                if self.activeSession == nil,
                   self.inFlightJSCommitTask == nil,
                   self.pendingChainedCommit == nil {
                    self.setSlideTransitionActivePublished(false)
                    if self.activeSession == nil {
                        self.overlayView.hideSlideLayers()
                    }
                }
                return
            }
            _ = await self.callAsyncJS(
                skipScrollRestore
                    ? """
                    if (typeof window.reader?.endSilentSnapshotPeek === 'function') {
                        return await window.reader.endSilentSnapshotPeek({ skipScrollRestore: true });
                    }
                    return null;
                    """
                    : """
                    if (typeof window.reader?.endSilentSnapshotPeek === 'function') {
                        return await window.reader.endSilentSnapshotPeek();
                    }
                    return null;
                    """,
                arguments: [:],
                in: webView
            )
            guard !Task.isCancelled, self.pendingPeekRestoreTaskID == taskID else { return }
            self.harvestGate.markPeekRestored()
            self.overlayView.hideCurtain()
            if self.activeSession == nil,
               self.inFlightJSCommitTask == nil,
               self.pendingChainedCommit == nil {
                self.setSlideTransitionActivePublished(false)
                if self.activeSession == nil {
                    self.overlayView.hideSlideLayers()
                }
            }
        }
    }

    private func isEnvironmentHarvestable(in webView: EnhancedWKWebView) -> Bool {
        guard let host,
              !host.isWebViewUnloaded,
              !host.hasSnapshotOverlay,
              webView.window != nil,
              webView.bounds.width >= 2,
              webView.bounds.height >= 2,
              activeSession == nil,
              inFlightJSCommitTask == nil,
              pendingChainedCommit == nil,
              pendingPeekRestoreTask == nil else {
            return false
        }
#if os(iOS)
        guard UIApplication.shared.applicationState == .active,
              touchTracker?.hasActiveTouch != true else {
            return false
        }
#elseif os(macOS)
        guard webView.window?.isVisible == true,
              !NSApplication.shared.isHidden else {
            return false
        }
#endif
        return true
    }

    private func canBeginHarvest(in webView: EnhancedWKWebView) -> Bool {
        isEnvironmentHarvestable(in: webView)
    }

    private func startIdleHarvest() {
        guard let webView = host?.webView, isEnvironmentHarvestable(in: webView) else { return }
        guard let token = harvestGate.tryBeginHarvest() else {
            pendingReharvestAfterCurrent = true
            return
        }
        activeHarvestTask = Task { @MainActor [weak self, weak webView] in
            guard let self else { return }
            guard let webView else {
                if self.harvestGate.generation == token {
                    self.activeHarvestTask = nil
                }
                self.harvestGate.finishHarvest(for: token)
                self.consumePendingReharvestIfReady()
                return
            }
            await self.runHarvest(token: token, webView: webView)
        }
    }

    private func scheduleBackgroundDisplayPreparation(
        for image: WebViewSnapshotPlatformImage,
        key: EBookSlideSnapshotCacheKey,
        entryID: UInt64
    ) {
#if os(iOS)
        displayPreparationTasks[entryID]?.cancel()
        displayPreparationTasks[entryID] = Task(priority: .utility) { @MainActor [weak self] in
            defer {
                self?.displayPreparationTasks.removeValue(forKey: entryID)
            }
            guard !Task.isCancelled else { return }
            guard let prepared = await image.byPreparingForDisplay(), !Task.isCancelled else { return }
            if self?.ringBuffer.replaceImageIfExactKeyMatches(
                prepared,
                for: key,
                expectedEntryID: entryID
            ) == true {
                self?.preparedDisplayEntryIDs.insert(entryID)
                if let self, let state = self.knownState, key.context == state.context,
                   abs(key.pageIndex - state.pageIndex) <= 1 {
                    self.prepareCurlWindow(around: state.pageIndex, context: state.context)
                }
            }
        }
#endif
    }

    private func takeFullBoundsSnapshot(
        of webView: EnhancedWKWebView,
        prepareForDisplay: Bool = true
    ) async -> WebViewSnapshotPlatformImage? {
        guard webView.window != nil,
              webView.bounds.width >= 2,
              webView.bounds.height >= 2 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.afterScreenUpdates = true
#if DEBUG && os(iOS)
        let captureID = OSSignpostID(log: CurlMetrics.log)
        os_signpost(.begin, log: CurlMetrics.log, name: "Snapshot", signpostID: captureID)
        defer { os_signpost(.end, log: CurlMetrics.log, name: "Snapshot", signpostID: captureID) }
#endif
        let rawImage: WebViewSnapshotPlatformImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, error in
#if DEBUG
                if let error {
                    Self.debugLogger.debug("takeSnapshot failed: \(error.localizedDescription, privacy: .public)")
                } else if let image {
                    Self.debugLogger.debug("takeSnapshot ok size=\(Int(image.size.width))x\(Int(image.size.height))")
                } else {
                    Self.debugLogger.debug("takeSnapshot returned nil image")
                }
#endif
                continuation.resume(returning: image)
            }
        }
        guard let rawImage else { return nil }
#if os(iOS)
        if prepareForDisplay {
            return await rawImage.byPreparingForDisplay() ?? rawImage
        }
        return rawImage
#else
        return rawImage
#endif
    }

    private func runHarvest(token: UInt64, webView: EnhancedWKWebView) async {
        var shouldScheduleTransientRetry = false
        var continuationDelayNanoseconds: UInt64?
        defer {
            if harvestGate.generation == token {
                activeHarvestTask = nil
            }
            harvestGate.finishHarvest(for: token)
            if shouldScheduleTransientRetry,
               activeSession == nil,
               knownState?.enabled != false {
                pendingReharvestAfterCurrent = false
                scheduleIdleHarvest(delayNanoseconds: Self.harvestPreflightRetryDelayNanoseconds)
            } else if let continuationDelayNanoseconds,
                      activeSession == nil,
                      knownState?.enabled != false,
                      needsHarvestForKnownState() {
                pendingReharvestAfterCurrent = false
                scheduleIdleHarvest(delayNanoseconds: continuationDelayNanoseconds)
            } else {
                consumePendingReharvestIfReady()
            }
        }
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        // An idle stateReady can publish a new page without cancelling
        // this harvest. Never let the older JS response prune that window.
        let preflightRevision = stateReadyRevision
        let rawPreflight = await callAsyncJS(
            """
            if (typeof window.reader?.canRunSilentSnapshotHarvest !== 'function') {
                return { ok: false, reason: 'missingReaderMethod' };
            }
            return window.reader.canRunSilentSnapshotHarvest({ includeExpandDiag: includeExpandDiag });
            """,
            arguments: ["includeExpandDiag": Self.isSlideTraceEnabled],
            in: webView
        ) as? [String: Any]
        guard harvestGate.isCurrent(token), !Task.isCancelled, preflightRevision == stateReadyRevision else { return }
        guard let preflight = rawPreflight, (preflight["ok"] as? Bool) == true else {
            let reason = (rawPreflight?["reason"] as? String) ?? "nilResult"
            Self.trace("harvestBlocked reason=\(reason) retry=\(harvestPreflightRetryCount)")
#if DEBUG
            Self.debugLogger.debug("harvest preflight blocked: \(reason, privacy: .public) retry=\(self.harvestPreflightRetryCount)")
#endif
            if Self.isTransientHarvestPreflightFailure(reason: reason),
               harvestPreflightRetryCount < Self.maxHarvestPreflightRetries {
                harvestPreflightRetryCount += 1
                shouldScheduleTransientRetry = true
            }
            return
        }
        harvestPreflightRetryCount = 0
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        let packageURL = (preflight["packageURL"] as? String) ?? ""
        let sectionIndex = (preflight["sectionIndex"] as? NSNumber)?.intValue ?? 0
        let currentPage = (preflight["pageIndex"] as? NSNumber)?.intValue ?? 0
        let totalPages = (preflight["totalPages"] as? NSNumber)?.intValue ?? 0
        let liveNavHidden = (preflight["liveNavHidden"] as? Bool) ?? false
        let presentationSignature = (preflight["presentationSignature"] as? String) ?? ""
        let trackingSignature = (preflight["trackingSignature"] as? String) ?? ""
        let themeBackground = (preflight["themeBackground"] as? String) ?? ""
        let reading = (preflight["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let sectionEdges = resolvedSectionEdges(from: preflight, sectionIndex: sectionIndex)
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        if let expandDiag = preflight["expandDiag"] as? String, !expandDiag.isEmpty {
            Self.trace("harvestExpandDiag s=\(sectionIndex) p=\(currentPage)/\(totalPages) \(expandDiag)")
        }
        guard EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(currentPage, totalPages: totalPages) else {
            return
        }

        let context = EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSize: webView.bounds.size
        )
        let maxNeighbors = activeMaxNeighborSnapshots(for: webView)
        let evictedEntryIDs = ringBuffer.pruneToWindow(
            around: currentPage,
            context: context,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors
        )
        if ringBuffer.isEmpty {
            cancelDisplayPreparationTasks()
        } else if !evictedEntryIDs.isEmpty {
            cancelDisplayPreparationTasks(for: evictedEntryIDs)
        }
        if let previous = knownState, previous.context != context || previous.pageIndex != currentPage {
            harvestTurnCadence = HarvestTurnCadence()
        }
        let state = KnownState(
            context: context,
            pageIndex: currentPage,
            liveNavHidden: liveNavHidden,
            trackingSignature: trackingSignature,
            themeBackground: themeBackground,
            enabled: true,
            reading: reading,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection
        )
        knownState = state
        pendingForceStateSyncHarvest = false
        updatePageUndoSequence((preflight["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0)
        recordCurrentPageReadState(PageReadSample(preflight), pageIndex: currentPage, context: context, trackingSignature: trackingSignature)

        // A turn may have landed on a speculative neighbor with exactly the
        // same tracking signature. Never alternate that image with live pixels
        // between batches. Reuse one verified capture throughout this visit.
        let currentKey = EBookSlideSnapshotCacheKey(
            context: context, pageIndex: currentPage, capturedNavHidden: liveNavHidden,
            trackingSignature: trackingSignature, readProofToken: nil,
            stationaryPaint: preflight["stationaryPaint"] as? String
        )
        var currentImage = ringBuffer.stationaryImage(for: currentKey)

        let harvestPassStart = CACurrentMediaTime()
        if currentImage == nil {
            let curSnapStart = CACurrentMediaTime()
            guard let captured = await takeFullBoundsSnapshot(of: webView, prepareForDisplay: false) else { return }
            let curSnapMs = Int((CACurrentMediaTime() - curSnapStart) * 1000.0)
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                Self.trace("harvestCurrent CANCELLED snapMs=\(curSnapMs)")
                return
            }
            // Verify JS is still stationary on the same page before caching `current`.
            guard let verify = await callAsyncJS(
                """
                if (typeof window.reader?.canRunSilentSnapshotHarvest !== 'function') return { ok: false };
                return window.reader.canRunSilentSnapshotHarvest();
                """,
                arguments: [:],
                in: webView
            ) as? [String: Any],
                  (verify["ok"] as? Bool) == true,
                  (verify["packageURL"] as? String) == packageURL,
                  (verify["sectionIndex"] as? NSNumber)?.intValue == sectionIndex,
                  (verify["pageIndex"] as? NSNumber)?.intValue == currentPage,
                  (verify["totalPages"] as? NSNumber)?.intValue == totalPages,
                  (verify["liveNavHidden"] as? Bool) == liveNavHidden,
                  (verify["presentationSignature"] as? String) == presentationSignature,
                  (verify["trackingSignature"] as? String) == trackingSignature,
                  (verify["stationaryPaint"] as? String) == currentKey.stationaryPaint,
                  (verify["currentPageIsRead"] as? Bool) == (preflight["currentPageIsRead"] as? Bool),
                  preflightRevision == stateReadyRevision else {
                Self.trace("harvestCurrent VERIFY_MISMATCH p=\(currentPage) snapMs=\(curSnapMs)")
                if harvestGate.isCurrent(token), activeSession == nil, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
                return
            }
            Self.trace("harvestCurrent OK p=\(currentPage) snapMs=\(curSnapMs)")
            guard harvestGate.isCurrent(token) else { return }
            if let entryID = storeInRingBuffer(captured, for: currentKey, anchorPage: currentPage, maxNeighbors: maxNeighbors) {
                scheduleBackgroundDisplayPreparation(for: captured, key: currentKey, entryID: entryID)
            }
            currentImage = captured
        }

        // Step B: Cover only the selected missing pages in this pass.
        let missing = ringBuffer.missingWindowTargets(
            currentPage: currentPage,
            context: context,
            liveNavHidden: liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors,
            requiredTrackingSignature: trackingSignature
        )
        guard !missing.isEmpty, let curtain = currentImage else { return }
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        let rapidBatch = rapidHarvestBatch(from: missing, for: state)
        let batch = rapidBatch.isEmpty ? Self.harvestBatch(missing, liveNavHidden: liveNavHidden) : rapidBatch
        let hasMoreTargetsAfterBatch = missing.count > batch.count
        Self.trace("harvestBatchStart p=\(currentPage)/\(totalPages) maxNbr=\(maxNeighbors) batch=[\(batch.map { "\($0.pageIndex)\($0.simulatedNavHidden ? "H" : "V")" }.joined(separator: ","))] remaining=\(missing.count) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")

        overlayView.showCurtain(curtain)
        CATransaction.flush()

        var enteredPeek = false
        var completedFullBatch = true
        var storedCount = 0
        for target in batch {
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                completedFullBatch = false
                break
            }
            guard harvestGate.markPeekEntered(for: token) else {
                completedFullBatch = false
                break
            }
            enteredPeek = true
            let peekStart = CACurrentMediaTime()
            let peekResult = await callAsyncJS(
                """
                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                    return { ok: false };
                }
                return await window.reader.beginSilentSnapshotPeek({
                    page: page,
                    simulatedNavHidden: simulatedNavHidden,
                    nativeCaptureAfterScreenUpdates: true
                });
                """,
                arguments: [
                    "page": target.pageIndex,
                    "simulatedNavHidden": target.simulatedNavHidden,
                ],
                in: webView
            ) as? [String: Any]
            let peekMs = Int((CACurrentMediaTime() - peekStart) * 1000.0)
            guard (peekResult?["ok"] as? Bool) == true,
                  harvestGate.isCurrent(token),
                  canBeginHarvest(in: webView) else {
                Self.trace("harvestPage ABORT_PEEK p=\(target.pageIndex) peekMs=\(peekMs) ok=\(peekResult?["ok"] ?? false)")
                completedFullBatch = false
                break
            }
            if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                recordPageReadState(
                    pageState,
                    forPage: target.pageIndex,
                    context: context,
                    trackingSignature: trackingSignature
                )
            }
#if os(iOS)
            webView.layoutIfNeeded()
#elseif os(macOS)
            webView.layoutSubtreeIfNeeded()
#endif
            let snapStart = CACurrentMediaTime()
            guard let neighborImage = await takeFullBoundsSnapshot(of: webView, prepareForDisplay: false) else {
                completedFullBatch = false
                break
            }
            let snapMs = Int((CACurrentMediaTime() - snapStart) * 1000.0)
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                Self.trace("harvestPage ABORT_SNAP p=\(target.pageIndex) peekMs=\(peekMs) snapMs=\(snapMs)")
                completedFullBatch = false
                break
            }
            let key = EBookSlideSnapshotCacheKey(
                context: context,
                pageIndex: target.pageIndex,
                capturedNavHidden: target.simulatedNavHidden,
                trackingSignature: trackingSignature,
                readProofToken: (peekResult?["nativeSlideReadProofToken"] as? NSNumber)?.intValue
            )
            guard let entryID = storeInRingBuffer(neighborImage, for: key, anchorPage: currentPage, maxNeighbors: maxNeighbors) else {
                completedFullBatch = false
                break
            }
            storedCount += 1
            Self.trace("harvestPage OK p=\(target.pageIndex) navH=\(target.simulatedNavHidden) peekMs=\(peekMs) snapMs=\(snapMs) canSkip=\(peekResult?["traceCanSkip"] ?? "-") hyd=\(peekResult?["traceDidHydrate"] ?? "-") navSync=\(peekResult?["traceNavSync"] ?? "-") domMs=\(peekResult?["traceDomMs"] ?? "-") rafMs=\(peekResult?["traceRafMs"] ?? "-")")
            if abs(target.pageIndex - currentPage) <= EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.displayPreparationRadius {
                scheduleBackgroundDisplayPreparation(for: neighborImage, key: key, entryID: entryID)
            }
#if DEBUG
            Self.debugLogger.debug("harvest stored window page p=\(target.pageIndex) navHidden=\(target.simulatedNavHidden) immediate=\(target.isImmediateNeighbor)")
#endif
        }

        // Step D: Always restore Page k + wait 2 rAFs before lowering the curtain —
        // but ONLY when this harvest token still owns the gate so a superseded harvest
        // never tears down a live-underneath jump or a newer harvest's curtain/peek.
        let restoreStart = CACurrentMediaTime()
        if harvestGate.isCurrent(token) {
            if enteredPeek {
                if let existingRestore = pendingPeekRestoreTask {
                    await existingRestore.value
                } else if harvestGate.isPeekActive {
                    triggerPeekRestoreIfNeeded()
                    if let restoreTask = pendingPeekRestoreTask {
                        await restoreTask.value
                    }
                } else {
                    overlayView.hideCurtain()
                }
            } else {
                overlayView.hideCurtain()
            }
        }
        Self.trace("harvestBatchEnd stored=\(storedCount)/\(batch.count) full=\(completedFullBatch) restoreMs=\(Int((CACurrentMediaTime() - restoreStart) * 1000.0)) totalMs=\(Int((CACurrentMediaTime() - harvestPassStart) * 1000.0)) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        if completedFullBatch,
           storedCount == batch.count,
           hasMoreTargetsAfterBatch,
           harvestGate.isCurrent(token) {
            let remaining = ringBuffer.missingWindowTargets(
                currentPage: currentPage,
                context: context,
                liveNavHidden: liveNavHidden,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak,
                maxNeighbors: maxNeighbors,
                requiredTrackingSignature: trackingSignature
            )
            if !remaining.isEmpty && remaining.count < missing.count {
                continuationDelayNanoseconds = rapidHarvestBatch(from: remaining, for: state).isEmpty
                    ? Self.lookaheadContinuationHarvestDelayNanoseconds
                    : Self.rapidHarvestDelayNanoseconds
            }
        }
    }

    private func callAsyncJS(
        _ body: String,
        arguments: [String: Any],
        in webView: EnhancedWKWebView
    ) async -> Any? {
#if DEBUG
        if let override = callAsyncJSOverrideForTesting {
            return await override(body, arguments)
        }
#endif
        return try? await webView.callAsyncJavaScriptUsingCompletionHandler(
            body,
            arguments: arguments,
            in: nil,
            contentWorld: .page
        )
    }

#if DEBUG
    internal var callAsyncJSOverrideForTesting: (@MainActor (String, [String: Any]) async -> Any?)?
    internal var hasPendingHighlightTransitionForTesting: Bool { pendingHighlightTransition != nil }
    internal var activeSessionSeqForTesting: Int? { activeSession?.seq }
    internal var activeSessionPageForTesting: Int? { activeSession?.page }
    internal var activeSessionTargetPageForTesting: Int? { activeSession?.targetPage }
    internal var activeSessionOwnsLiveUnderneathJumpForTesting: Bool { activeSession?.ownsLiveUnderneathJump ?? false }
    internal var activeSessionDirectionForTesting: Int? { activeSession?.direction }
    internal var activeSessionDestinationNavHiddenForTesting: Bool? { activeSession?.destinationNavHidden }
    internal var activeSessionKindForTesting: EBookSlideKind? { activeSession?.kind }
    internal var activeSessionIsNativeChainedForTesting: Bool { activeSession?.isNativeChained ?? false }
    internal var activeSessionHasPrevSectionForTesting: Bool? { activeSession?.hasPrevSection }
    internal var activeSessionHasNextSectionForTesting: Bool? { activeSession?.hasNextSection }
    internal func runIdleHarvestForTesting() async {
        cancelIdleHarvest()
        startIdleHarvest()
        await activeHarvestTask?.value
    }

    internal var knownStatePageIndexForTesting: Int? { knownState?.pageIndex }
    internal var knownStateLiveNavHiddenForTesting: Bool? { knownState?.liveNavHidden }
    internal var knownStateTrackingSignatureForTesting: String? { knownState?.trackingSignature }
    internal var knownStateHasPrevSectionForTesting: Bool? { knownState?.hasPrevSection }
    internal var knownStateHasNextSectionForTesting: Bool? { knownState?.hasNextSection }
    internal var ringBufferCachedPageCountForTesting: Int { ringBuffer.cachedPageCount }
    internal func ringBufferHasPageForTesting(_ pageIndex: Int) -> Bool {
        guard let ctx = knownState?.context else { return false }
        return ringBuffer.matchingEntry(forPage: pageIndex, context: ctx) != nil
    }
    internal var inputInterruptedDuringCommitForTesting: Bool { inputInterruptedDuringCommit }
    internal var isPendingPurgeAfterActiveSessionForTesting: Bool { invalidation.purge != nil }
    internal var isRestoringInterruptedHarvestForTesting: Bool { restoringInterruptedHarvest }
    internal var isPendingCurrentInvalidationAfterActiveSessionForTesting: Bool {
        invalidation.currentPage != nil
    }
    internal var isPendingStateSyncAfterActiveSessionForTesting: Bool {
        invalidation.requiresStateSync
    }
    internal var isPendingForceStateSyncHarvestForTesting: Bool {
        pendingForceStateSyncHarvest
    }
    internal var idleHarvestDeadlineForTesting: UInt64? { idleHarvestTask?.deadline }
    internal var hasScheduledIdleHarvestForTesting: Bool {
        idleHarvestTask != nil || pendingReharvestAfterCurrent
    }
    internal var preparedDisplayEntryIDsForTesting: Set<UInt64> { preparedDisplayEntryIDs }
    internal var preferredHarvestDirectionForTesting: Int { preferredHarvestDirection }
    internal var preferredHarvestDirectionStreakForTesting: Int { preferredHarvestDirectionStreak }
    internal var hasCommitPipelineWorkForTesting: Bool {
        inFlightJSCommitTask != nil || pendingChainedCommit != nil
    }
    internal var activeDisplayLinkPreferredFrameRateRangeForTesting: CAFrameRateRange? {
        displayLink?.preferredFrameRateRange
    }

    internal func fireSafetyTimeoutForTesting(seq: Int) { handleSafetyTimeout(seq: seq) }

    internal func advanceCompositorSettleForTesting(remainingMs: Double) {
        guard let session = activeSession, session.compositorSettling else { return }
        displayLink?.isPaused = true
        updateCompositorSettle(elapsedMs: session.settleDurationMs - remainingMs)
    }

    internal func storeSnapshotForTesting(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        anchorPage: Int? = nil
    ) {
        _ = storeInRingBuffer(image, for: key, anchorPage: anchorPage)
    }

    internal func markPreparedDisplayEntryForTesting(_ entryID: UInt64) {
        preparedDisplayEntryIDs.insert(entryID)
    }

    internal func lastStoredEntryIDForTesting() -> UInt64? {
        ringBuffer.lastStoredEntryID
    }

    internal func setActiveSessionDestinationImageForTesting(_ image: WebViewSnapshotPlatformImage?) {
        activeSession?.destinationImage = image
    }

    internal func markPeekActiveForTesting() {
        if let token = harvestGate.tryBeginHarvest() {
            _ = harvestGate.markPeekEntered(for: token)
        }
    }

    internal var isPeekActiveForTesting: Bool { harvestGate.isPeekActive }
    internal var hasPendingPeekRestoreForTesting: Bool { pendingPeekRestoreTask != nil }

    internal func seedPendingChainedCommitForTesting(
        sessionSeq: Int = -99,
        sectionIndex: Int = 0,
        targetPage: Int = 2,
        direction: Int = 1,
        kind: EBookSlideKind = .sameSection
    ) {
        pendingChainedCommit = PendingChainedCommit(
            sessionSeq: sessionSeq,
            sectionIndex: sectionIndex,
            targetPage: targetPage,
            direction: direction,
            kind: kind,
            context: knownState?.context,
            sourceNavHidden: nil
        )
    }

    internal func finishInFlightCommitTaskForTesting() {
        inFlightJSCommitTask?.cancel()
        inFlightJSCommitTask = nil
        inFlightJSCommitID = nil
    }

    internal func applyJSCommitResultForTesting(
        _ result: [String: Any]?,
        committed: Bool,
        kind: EBookSlideKind,
        direction: Int,
        expectedTargetPage: Int,
        commitContext: EBookSlideSnapshotContext?,
        shouldUpdateRingBuffer: Bool
    ) {
        applyJSCommitResult(
            result,
            committed: committed,
            kind: kind,
            direction: direction,
            expectedTargetPage: expectedTargetPage,
            commitContext: commitContext,
            shouldUpdateRingBuffer: shouldUpdateRingBuffer
        )
    }
#endif
}


