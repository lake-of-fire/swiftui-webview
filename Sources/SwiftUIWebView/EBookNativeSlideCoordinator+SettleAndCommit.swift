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
extension EBookNativeSlideCoordinator {
    static var isReduceMotionEnabled: Bool {
#if os(iOS)
        UIAccessibility.isReduceMotionEnabled
#elseif os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
#endif
    }

    func resolvePaperStyle(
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
    func prepareChapterDuringSettle(_ session: ActiveSession) {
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

    func cancelChapterPreparation() {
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

    func beginSettle(commit: Bool, velocity: Double?, skipAnimationOverride: Bool = false) {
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
    func startHighFrameRateDisplayLink() -> Bool {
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

    func handleDisplayLinkTick(_ link: CADisplayLink) {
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

    func updateCompositorSettle(elapsedMs: Double) {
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

    func finishDisplayLinkSettle() {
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

    func dispatchChapterCommit(overlappingSettle: Bool) {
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

    func dispatchSameSectionCommit(overlappingSettle: Bool) {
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
    func finishCommitCoverIfReady() -> Bool {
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

    func enqueueChainedCommit(_ commit: PendingChainedCommit) {
        pendingChainedCommit = commit
        if inFlightJSCommitTask == nil {
            startCommitPipelineTask(initialSession: nil, committed: true)
        }
    }

    func dispatchJSCompletion(for snapshot: ActiveSession, committed: Bool) {
        guard var session = activeSession, session.seq == snapshot.seq, !session.jsCommitDispatched else { return }
        session.jsCommitDispatched = true
        session.isCommitting = committed || session.covering
        activeSession = session
        startCommitPipelineTask(initialSession: snapshot, committed: committed)
    }

    func startCommitPipelineTask(initialSession: ActiveSession?, committed: Bool) {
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

    func finishJSCommit(seq: Int, rejected: Bool) {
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

    func restoreInFlightCommitCover(from session: ActiveSession) {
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
    func applyJSCommitResult(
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

    func schedulePostTurnHarvest() {
        scheduleHarvestForKnownPage(
            maxNeighbors: activeMaxNeighborSnapshots(),
            immediateDelayNanoseconds: Self.postTurnImmediateHarvestDelayNanoseconds
        )
    }

    func scheduleHarvestForKnownPage(maxNeighbors: Int, immediateDelayNanoseconds: UInt64) {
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

    func rapidHarvestBatch(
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

    func dispatchJSCancelOnly(seq: Int) {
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

    func cancelSessionAndNotifyJS(seq: Int, notifyJS: Bool) {
        let allowHarvest = endActiveSession(hideOverlay: true)
        if notifyJS {
            dispatchJSCancelOnly(seq: seq)
        }
        if allowHarvest, knownState?.enabled == true {
            scheduleIdleHarvest()
        }
    }

    func endActiveSessionIfMatching(seq: Int) {
        guard activeSession?.seq == seq else { return }
        endActiveSession(hideOverlay: true)
    }

    func matchesCommitDestination(_ pending: PendingBeginRequest) -> Bool {
        guard let state = knownState, let webView = pending.webView, host?.webView === webView else { return false }
        return pending.body["sectionIndex"] as? Int == state.context.sectionIndex
            && pending.body["page"] as? Int == state.pageIndex
            && pending.body["totalPages"] as? Int == state.context.totalPages
    }

    func preemptForPendingChapterBegin() {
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
    func replayPendingBeginIfAvailable() -> Bool {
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
    func drainPendingPurgeIfIdle() -> Bool {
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
    func endActiveSession(hideOverlay: Bool, skipPeekScrollRestore: Bool = false) -> Bool {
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

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    func scheduleSafetyTimeout(seq: Int, nanoseconds: UInt64) {
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.handleSafetyTimeout(seq: seq)
        }
    }

    func handleSafetyTimeout(seq: Int) {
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

}
