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


#if os(iOS)
@MainActor
extension EBookNativeSlideCoordinator {
    static func isNoActivePeekFailure(_ result: [String: Any]?) -> Bool {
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
    func holdForNeighborPaintIfCapturing(seq: Int) {
        guard var session = activeSession, session.seq == seq,
              session.destinationImage != nil, pendingTouchNeighborSnapshotTask != nil else { return }
        session.waitingForNeighborPaint = true
        activeSession = session
        overlayView.updatePose(progress: 0, direction: session.direction, reading: session.reading, kind: session.kind)
    }

    func finishNeighborPaintCapture(seq: Int) {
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

    func installNeighborImage(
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

    func startLiveUnderneathJump(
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

    func startLiveTouchNeighborCapture(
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
    func preemptCommittingSettleIfPossible() -> Bool {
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

    func fireClearJSDeferredSwipe(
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

    func handleTouchesBegan() {
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = (knownState?.enabled != true)
            || (host?.shouldSuppressSlidePageTurnForLookup == true)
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

    func handleTouchTarget(_ body: [String: Any], webView: EnhancedWKWebView) {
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

    func canClaimNativeSlideTouch(isReplayingEndedTouch: Bool) -> Bool {
        // matchEndedTouchTarget already checked the ended contact's own
        // horizontal claim. The live tracker may now describe another finger.
        if isReplayingEndedTouch {
            guard !lastEndedTouchBeganWhileSlideDisabled else { return false }
        } else {
            guard !currentTouchBeganWhileSlideDisabled,
                  touchTracker?.touchRejectedAsVerticalOrDelayed != true else { return false }
        }
        guard let host, !host.isWebViewUnloaded, !host.hasSnapshotOverlay,
              !host.isWebTextSelectionActiveForSlide, !host.shouldSuppressSlidePageTurnForLookup else { return false }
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
    func tryStartNativeChainedSlide(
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

    func startNativeOwnedSlide(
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
    func tryStartNativeIdleSlide(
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
    func preemptLandedChapterForSwipe(dx: CGFloat, matchedEndedTouch: Bool = false) -> Bool {
        guard !inputInterruptedDuringCommit, let session = activeSession, session.kind == .crossChapter,
              session.commitOverlappedSettle, session.jsCommitCompleted,
              let state = knownState, state.context.sectionIndex != session.sectionIndex,
              pendingBeginAfterProtectedCommit == nil,
              matchedEndedTouch || touchTracker?.eligibleTouchStartEpochMs(for: dx) != nil,
              canClaimNativeSlideTouch(isReplayingEndedTouch: matchedEndedTouch) else { return false }
        return preemptCommittingSettleIfPossible()
    }

    func handleTouchMoved(x: CGFloat) {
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
        if host?.shouldSuppressSlidePageTurnForLookup == true {
            session.isTouchDriven = false
            activeSession = session
            beginSettle(commit: false, velocity: 0)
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

    func handleTouchEnded(x: CGFloat, timeMs: Double, cancelled: Bool) {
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

        if cancelled || host?.shouldSuppressSlidePageTurnForLookup == true {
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

    func handleMultiTouchCancel() {
        touchTracker?.invalidateTouchTarget()
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = false
        lastEndedTouchBeganWhileSlideDisabled = false
        cancelOrRestoreActiveSessionForInterruption()
    }
}
#endif
