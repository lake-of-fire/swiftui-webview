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
    // MARK: - Behind-the-Curtain 3-Slot Harvest

    func needsHarvestForKnownState() -> Bool {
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

    func consumePendingReharvestIfReady() {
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

    func cancelIdleHarvest() {
        idleHarvestTask?.task.cancel()
        idleHarvestTask = nil
    }

    func scheduleIdleHarvest(delayNanoseconds: UInt64 = EBookNativeSlideCoordinator.idleHarvestDelayNanoseconds) {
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

    func cancelHarvest(restorePeekIfNeeded: Bool) {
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

    func triggerPeekRestoreIfNeeded(skipScrollRestore: Bool = false) {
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

    func isEnvironmentHarvestable(in webView: EnhancedWKWebView) -> Bool {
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

    func canBeginHarvest(in webView: EnhancedWKWebView) -> Bool {
        isEnvironmentHarvestable(in: webView)
    }

    func startIdleHarvest() {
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

    func scheduleBackgroundDisplayPreparation(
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

    func takeFullBoundsSnapshot(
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

    func runHarvest(token: UInt64, webView: EnhancedWKWebView) async {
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

    func callAsyncJS(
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
