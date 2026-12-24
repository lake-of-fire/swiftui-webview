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
#if os(iOS)
    func handleResolvedCornerRadiiChanged(_ radii: EBookSlideCornerRadii) {
        if let overlay = overlayView as? SlideTransitionOverlayView {
            endcapState.updateExplicitCornerRadii(overlay.explicitCornerRadiiForEndcap)
        }
        guard let targetWebView = host?.webView else { return }
        sheetCornerRadiiSync.sync(radii, in: targetWebView)
    }

    func clearEndcapChrome(reset: Bool) {
        let wasMoving = reset ? endcapState.reset() : endcapState.clearChrome()
        if wasMoving && activeSession == nil { setSlideTransitionActivePublished(false) }
    }

    func resolveEndcapChapterSnapshot(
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

    func handleEndcapSlide(_ body: [String: Any], in webView: EnhancedWKWebView) {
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

    func recordPageReadState(
        _ state: PageReadState,
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) {
        guard let context else { return }
        pageReads.record(state, page: pageIndex, context: context,
                         signature: trackingSignature ?? knownState?.trackingSignature ?? "")
    }

    func cachedPageReadState(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) -> PageReadState? {
        pageReads.state(for: pageIndex, context: context,
                        signature: trackingSignature ?? knownState?.trackingSignature ?? "")
    }

    func recordCurrentPageReadState(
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

    func applyTrackingUpdate(_ update: DeferredTrackingUpdate) {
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

    func retainTrackingSnapshots(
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

    func updateNeighborMarkReadLabelIfNeeded(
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


    func revealPendingHighlights(animate: Bool) {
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

    func setSlideTransitionActivePublished(_ active: Bool) {
#if os(iOS)
        if !active && endcapChrome != nil { return }
#endif
        if !active { revealPendingHighlights(animate: true) }
        guard isSlideTransitionActivePublished != active else { return }
        isSlideTransitionActivePublished = active
        host?.notifySlideTransitionActiveChanged(active)
    }

    func applyChromeLabelsForSlide(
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
    func updatePageUndoSequence(_ sequence: UInt64) {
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

    func handleStateReady(_ body: [String: Any], webView: EnhancedWKWebView) {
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

    func handleBegin(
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

        let isSideButton = (body["isSideButton"] as? Bool) ?? false
        if isSideButton, host?.shouldSuppressSideButtonPageTurnForLookup == true {
            dispatchJSCancelOnly(seq: seq)
            return
        }

        #if os(iOS)
        let endedTouchStartedWhileSlideDisabled = touchTracker?.hasActiveTouch != true
            && lastEndedTouchBeganWhileSlideDisabled
        #else
        let endedTouchStartedWhileSlideDisabled = false
        #endif
        if (isTouchHint || isDeferredTouchFlick),
           (host?.shouldSuppressSlidePageTurnForLookup == true
            || currentTouchBeganWhileSlideDisabled
            || endedTouchStartedWhileSlideDisabled) {
            dispatchJSCancelOnly(seq: seq)
            return
        }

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

    func handleJSUpdate(_ body: [String: Any]) {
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

    func handleJSFinish(_ body: [String: Any]) {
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

    func handleJSPreempt(_ body: [String: Any]) {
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

    func cancelPendingPeekRestore(hideCurtain: Bool = true) {
        guard pendingPeekRestoreTask != nil else { return }
        pendingPeekRestoreTask?.cancel()
        pendingPeekRestoreTask = nil
        pendingPeekRestoreTaskID &+= 1
        harvestGate.markPeekRestored()
        if hideCurtain {
            overlayView.hideCurtain()
        }
    }

    func newerSessionOwnsActivePeek(excludingSeq seq: Int) -> Bool {
        guard let current = activeSession, current.seq != seq else { return false }
        return current.ownsLiveUnderneathJump
            || (pendingTouchNeighborSnapshotTask != nil && harvestGate.isPeekActive)
    }

    func interruptHarvestForSlide(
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

    func resolveCurrentPageSnapshot(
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

}
