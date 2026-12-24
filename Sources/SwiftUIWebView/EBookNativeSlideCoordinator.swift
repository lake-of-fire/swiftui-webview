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
    var shouldSuppressSlidePageTurnForLookup: Bool { get }
    var shouldSuppressSideButtonPageTurnForLookup: Bool { get }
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
    var shouldSuppressSlidePageTurnForLookup: Bool { isNativeLookupPresentedForSlide }
    var shouldSuppressSideButtonPageTurnForLookup: Bool { false }
    var slideChromeLabels: EBookSlideChromeLabels? { nil }
    func notifySlideTransitionActiveChanged(_: Bool) {}
    func notifySlideHighlightTransitionRevealed(_: EBookSlideHighlightRevealTransition) {}
}

@MainActor
final class WeakSlideDisplayLinkProxy: NSObject {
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
    struct PendingFinishRequest {
        let commit: Bool
        let velocity: Double?
        let force: Bool

        init(commit: Bool, velocity: Double?, force: Bool = false) {
            self.commit = commit
            self.velocity = velocity
            self.force = force
        }
    }

    struct PendingBeginRequest {
        let seq: Int
        let body: [String: Any]
        weak var webView: EnhancedWKWebView?
        enum Destination { case chapter, sameSection }
        let requiredDestination: Destination
        var latestProgress: Double? = nil
        var pendingFinish: PendingFinishRequest? = nil
        var preemptRequested: Bool = false
    }

    struct ActiveSession {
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

    struct KnownState: Equatable {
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

    struct PendingChainedCommit {
        let sessionSeq: Int
        let sectionIndex: Int
        let targetPage: Int
        let direction: Int
        let kind: EBookSlideKind
        let context: EBookSlideSnapshotContext?
        let sourceNavHidden: Bool?
    }

    static let idleHarvestDelayNanoseconds: UInt64 = 50_000_000
    static let postTurnImmediateHarvestDelayNanoseconds: UInt64 = 60_000_000
    static let postTurnLookaheadHarvestDelayNanoseconds: UInt64 = 320_000_000
    static let lookaheadContinuationHarvestDelayNanoseconds: UInt64 = 60_000_000
    static let rapidHarvestDelayNanoseconds: UInt64 = 35_000_000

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
    static let harvestPreflightRetryDelayNanoseconds: UInt64 = 150_000_000
    static let maxHarvestPreflightRetries = 5
    static let cachedSettleCommitLeadMs: Double = 115
    static let neighborPaintHoldTimeoutNanoseconds: UInt64 = 350_000_000
    static let commitSafetyTimeoutNanoseconds: UInt64 = 4_000_000_000
    static let crossChapterCoverSafetyTimeoutNanoseconds: UInt64 = 65_000_000_000
    static let deferredTouchFlickCooldownSeconds: CFTimeInterval = 0.4
#if DEBUG
    static let debugLogger = Logger(subsystem: "io.manabi.SwiftUIWebView", category: "EBookSlide")
    static let slideTraceEnabled: Bool = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE"] == "1"
    static var isSlideTraceEnabled: Bool { slideTraceEnabled }
    static let slideTraceFilePath: String? = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE_FILE"]
    static let slideTraceOriginUptime: CFTimeInterval = CACurrentMediaTime()
    static func trace(_ message: @autoclosure () -> String) {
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
    static var isSlideTraceEnabled: Bool { false }
    static func trace(_: @autoclosure () -> String) {}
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

    weak var host: (any EBookNativeSlideHost)?
    let overlayView: any EBookSlideOverlayControlling
#if os(iOS)
    weak var touchTracker: PassiveSlideTouchTrackerGestureRecognizer?
#endif
    var ringBuffer = EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>()
    var harvestGate = EBookSlideHarvestGate()
    var activeSession: ActiveSession? {
        didSet {
#if os(iOS)
            // Transfer ownership without publishing an idle frame during the endcap handoff.
            if oldValue == nil, activeSession != nil, endcapState.isMoving {
                clearEndcapChrome(reset: false)
            }
#endif
        }
    }
    var knownState: KnownState?
    // All `nonisolated(unsafe)` Task, CADisplayLink, and notification-token properties below are
    // strictly @MainActor-confined during the coordinator's lifetime and are only accessed
    // nonisolated in `deinit` to cancel/invalidate/remove them on teardown.
    nonisolated(unsafe) var displayLink: CADisplayLink?
    nonisolated(unsafe) var idleHarvestTask: (task: Task<Void, Never>, deadline: UInt64, state: KnownState?)?
    nonisolated(unsafe) var activeHarvestTask: Task<Void, Never>?
    struct PendingClearJSDeferredSwipe {
        let maxTouchStartEpochMs: Double
        let suppressActivePointer: Bool
    }

    nonisolated(unsafe) var pendingPeekRestoreTask: Task<Void, Never>?
    var pendingPeekRestoreTaskID: UInt64 = 0
    var interruptedHarvestRestoreID: UInt64?
    var restoringInterruptedHarvest: Bool {
        pendingPeekRestoreTask != nil && interruptedHarvestRestoreID == pendingPeekRestoreTaskID
    }
    nonisolated(unsafe) var pendingBeginSnapshotTask: Task<Void, Never>?
    nonisolated(unsafe) var pendingTouchNeighborSnapshotTask: Task<Void, Never>?
    var pendingTouchNeighborSnapshotTaskID: UInt64 = 0
    nonisolated(unsafe) var clearJSDeferredSwipeTask: Task<Void, Never>?
    var pendingClearJSDeferredSwipe: PendingClearJSDeferredSwipe?
    nonisolated(unsafe) var displayPreparationTasks: [UInt64: Task<Void, Never>] = [:]
    var preparedDisplayEntryIDs: Set<UInt64> = []
    var activeTouchPeekCurtainImage: WebViewSnapshotPlatformImage?
    var pendingBeginAfterProtectedCommit: PendingBeginRequest?
    // A chapter publication can invalidate snapshots without ending input.
    // A lifecycle interruption also retires gestures awaiting this commit.
    var inputInterruptedDuringCommit = false
    var nextNativeChainedSeq: Int = -1
    var preparingChapterSeq: Int?
    var preferredHarvestDirection: Int = 1
    var preferredHarvestDirectionStreak: Int = 2
    var harvestTurnCadence = HarvestTurnCadence()
    nonisolated(unsafe) var inFlightJSCommitTask: Task<Void, Never>?
    var inFlightJSCommitID: UUID?
    var inFlightSameSectionCommitTarget: (sectionIndex: Int, pageIndex: Int, navHidden: Bool)?
    var pendingChainedCommit: PendingChainedCommit?
#if DEBUG
    internal var neighborPaintHoldTimeoutNanosecondsForTesting: UInt64?
    // XCTest may wait for animations to settle between coordinate drags.
    // Withhold one real receipt per direction until the next drag takes
    // ownership, bounded well below the production 4s safety timeout.
    var delayedDirectionsForUITest: Set<Int> = []
    func holdSlideReceiptForUITest(_ commit: PendingChainedCommit) async {
        guard Self.slideTraceEnabled, commit.kind == .sameSection,
              ProcessInfo.processInfo.environment["MANABI_SLIDE_TEST_OVERLAP"] == "1",
              delayedDirectionsForUITest.insert(commit.direction).inserted else { return }
        let deadline = CACurrentMediaTime() + 2
        while activeSession?.seq == commit.sessionSeq, !Task.isCancelled, CACurrentMediaTime() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
#endif
    var currentTouchOwnedByNativeChain = false
    var currentTouchBeganWhileSlideDisabled = false
    var lastEndedTouchBeganWhileSlideDisabled = false
    var lastConsumedNativeTouchStartEpochMs: Double = 0
    var lastNativeChainedTouchEndUptime: CFTimeInterval = 0
    var lastNativeChainedTouchEndSectionIndex: Int?
    var harvestPreflightRetryCount = 0
    nonisolated(unsafe) var safetyTimeoutTask: Task<Void, Never>?
    var pendingReharvestAfterCurrent = false
    // Accumulate invalidations while a turn owns the overlay. A full purge
    // supersedes a single-page update. Consume the entire batch before callbacks
    // can enqueue work for the next turn.
    struct DeferredInvalidation {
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

    var invalidation = DeferredInvalidation()
    struct TrackingSnapshotReuse {
        let from: String
        let tokens: Set<Int>
    }
    struct DeferredTrackingUpdate {
        let context: EBookSlideSnapshotContext
        let signature: String
        let reuse: TrackingSnapshotReuse?
        var samples: [Int: PageReadSample] = [:]
    }
    var stateReadyRevision: UInt64 = 0
    var pendingForceStateSyncHarvest = false
    var lastCoverLockedAt: CFTimeInterval = 0
#if os(iOS)
    @MainActor
    struct SheetCornerRadiiSyncState {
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
    struct EndcapSlideState {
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

    var endcapState = EndcapSlideState()
    var sheetCornerRadiiSync = SheetCornerRadiiSyncState()
    internal var endcapChrome: EBookEndcapChromeView? { endcapState.chrome }
    internal var lastSyncedSheetCornerRadiiForTesting: EBookSlideCornerRadii? { sheetCornerRadiiSync.lastRadii }

#endif
    var isSlideTransitionActivePublished = false
    var chromeLabelsAnchor: (chrome: EBookSlideChromeLabels, sectionIndex: Int, pageIndex: Int)?
    typealias PageReadState = EBookSlideReadCache.PageReadState
    typealias PageReadSample = EBookSlideReadCache.PageReadSample
    var pageReads = EBookSlideReadCache()
    var pageUndoSequence: UInt64 { pageReads.undoSequence }
    let notificationCenter: NotificationCenter
    nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []


    struct PendingHighlightTransition {
        let token: Int
        let fromHidden: Bool
        let toHidden: Bool
    }

    var pendingHighlightTransition: PendingHighlightTransition?


#if DEBUG
    internal var callAsyncJSOverrideForTesting: (@MainActor (String, [String: Any]) async -> Any?)?
#endif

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

    func observeLifecycle() {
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

    func observe(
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

    func clearCommitPipelineState() {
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

    func cancelOrRestoreActiveSessionForInterruption() {
        guard let session = activeSession, !session.isProtectedFromCancellation else { return }
        cancelOrRestoreSessionForInterruption(session)
    }

    func rollbackCancelledChainedSession(_ session: ActiveSession) {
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

    func cancelOrRestoreSessionForInterruption(_ session: ActiveSession) {
        if session.isNativeChained {
            rollbackCancelledChainedSession(session)
        } else {
            cancelSessionAndNotifyJS(seq: session.seq, notifyJS: true)
        }
    }

    func cancelDisplayPreparationTasks() {
#if os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard()
#endif
        for task in displayPreparationTasks.values {
            task.cancel()
        }
        displayPreparationTasks.removeAll()
        preparedDisplayEntryIDs.removeAll()
    }

    func cancelDisplayPreparationTasks(for entryIDs: [UInt64]) {
#if os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard(entryIDs)
#endif
        for entryID in entryIDs {
            displayPreparationTasks.removeValue(forKey: entryID)?.cancel()
            preparedDisplayEntryIDs.remove(entryID)
        }
    }

    func recordTravelDirection(_ direction: Int, resetStreakToFull: Bool = false) {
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
    func storeInRingBuffer(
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
    func storeInRingBuffer(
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

    func activeMaxNeighborSnapshots(for webView: EnhancedWKWebView? = nil) -> Int {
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

    func promoteRingBufferToPage(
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
    func prepareCurlWindow(around page: Int, context: EBookSlideSnapshotContext) {
        guard let renderer = (overlayView as? SlideTransitionOverlayView)?.prepareCurlRenderer() else { return }
        // Forward curls use the current sheet, backward curls the previous.
        // The next page is useful for chaining when all three fit in memory.
        let entries = ringBuffer.entriesWithin(radius: 1, of: page, context: context)
            .filter { preparedDisplayEntryIDs.contains($0.entryID) }
            .sorted { abs($0.key.pageIndex - page) < abs($1.key.pageIndex - page) }
        renderer.textures.prepareWindow(entries.map { (image: $0.image, entryID: $0.entryID) })
    }
#endif

    func prepareNearWindowEntriesForDisplay(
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


    func resolvedSectionEdges(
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

    func purgeRingBuffer() {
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

}
