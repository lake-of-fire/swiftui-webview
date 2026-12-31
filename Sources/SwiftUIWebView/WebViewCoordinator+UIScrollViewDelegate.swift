#if os(iOS)
import SwiftUI
import UIKit
import WebKit

extension WebViewCoordinator: UIScrollViewDelegate {
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard let webView = navigator.webView, webView.scrollView === scrollView else { return }
        deferredDownwardNavigationDrag = nil
        let ownsCallback = beginScrollCallback(for: webView)
        let startOffset = scrollView.contentOffset
        let documentContext = captureDocumentCallbackContext(for: webView)
        navigator.navigationScrollGesture = documentContext.map {
            WebViewNavigator.NavigationScrollGesture(coordinator: self, document: $0)
        }
        let shouldDeferHide = shouldSuppressNativeDownwardNavigationHide?() == true
        guard ownsCallback() else { return }
        let capturedDocument = shouldDeferHide ? documentContext : nil
        if let document = capturedDocument {
            deferredDownwardNavigationDrag = DeferredDownwardNavigationDrag(
                startOffset: startOffset,
                document: document,
                navigation: navigator.navigationIntent
            )
        }
        publishScrollBottomState(for: scrollView)
        guard ownsCallback() else { return }
        lastContentOffset = scrollView.contentOffset
        accumulatedScrollOffset = 0
#if DEBUG
        let offsets = verticalScrollOffsets(in: scrollView)
        navigator.uiTestNavigationDragProbeText = "event=begin;start=\(startOffset.y);eligible=\(shouldDeferHide);context=\(capturedDocument == nil ? "none" : "captured");deferred=\(deferredDownwardNavigationDrag != nil);projected=none;max=\(offsets.upperBound);settled=none;hide=none"
#endif
        refreshNavigationScrollSemantics(scrollView)
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity _: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard let webView = navigator.webView, webView.scrollView === scrollView,
              let drag = deferredDownwardNavigationDrag,
              ownsDocumentCallbackContext(drag.document),
              navigator.isCurrent(drag.navigation) else { return }

        let projectedTargetY = targetContentOffset.pointee.y
        guard projectedTargetY.isFinite else { return }

        // The native projection can veto a hide if momentum will reach the end.
        // Measure the downward travel only at settlement, using the actual offset.
        let offsets = verticalScrollOffsets(in: scrollView)
        let projectedBottom = Self.verticalScrollOffsetIsAtEnd(projectedTargetY, offsets: offsets)
        drag.projectsShortOfBottom = !projectedBottom
#if DEBUG
        let remainingAtRelease = offsets.upperBound - scrollView.contentOffset.y
        let acceptedProbe = navigator.uiTestNavigationDragProbeText
        navigator.uiTestNavigationDragProbeText = "\(acceptedProbe);event=willEnd-accepted;start=\(drag.startOffset.y);projected=\(projectedTargetY);max=\(offsets.upperBound);settled=none;projectedBottom=\(projectedBottom);remainingAtRelease=\(remainingAtRelease)"
#endif
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard let webView = navigator.webView, webView.scrollView === scrollView else { return }
        let gesture = ownedNavigationScrollGesture
        if decelerate {
            gesture?.awaitsDeceleration = true
            _ = beginScrollCallback(for: webView)
            publishScrollBottomState(for: scrollView)
        } else {
            finishScrollGesture(for: webView, reason: "scroll.endDrag", completingGesture: gesture)
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard let webView = navigator.webView, webView.scrollView === scrollView else { return }
        let gesture = ownedNavigationScrollGesture
        finishScrollGesture(
            for: webView,
            reason: "scroll.endDecelerating",
            completingGesture: gesture?.awaitsDeceleration == true ? gesture : nil
        )
    }

    private var ownedNavigationScrollGesture: WebViewNavigator.NavigationScrollGesture? {
        guard let gesture = navigator.navigationScrollGesture,
              gesture.coordinator === self, gesture.isCurrent else { return nil }
        return gesture
    }

    private func finishScrollGesture(
        for webView: WKWebView,
        reason: String,
        completingGesture: WebViewNavigator.NavigationScrollGesture?
    ) {
        defer {
            // Bottom publication can reenter and start another gesture.
            if let completingGesture, navigator.navigationScrollGesture === completingGesture {
                navigator.navigationScrollGesture = nil
            }
        }
        let scrollView = webView.scrollView
        let ownsCallback = beginScrollCallback(for: webView)
        let ownsSettlement = navigationCallbackFence(for: webView)
        let drag = deferredDownwardNavigationDrag
        publishScrollBottomState(for: scrollView)
        // A nested scroll sample can supersede offset bookkeeping without
        // invalidating the same drag's one settlement.
        if let drag, ownsSettlement() {
            finishDeferredDownwardNavigationDrag(drag, in: scrollView)
        }
        guard ownsCallback() else { return }
        accumulatedScrollOffset = 0
        lastContentOffset = scrollView.contentOffset
        refreshPaginationReadback(reason: reason)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard let webView = navigator.webView, webView.scrollView === scrollView else { return }
        let ownsCallback = beginScrollCallback(for: webView)
        publishScrollBottomState(for: scrollView)
        guard ownsCallback() else { return }
        refreshPaginationReadback(reason: "scroll.endAnimation")
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let webView = navigator.webView, webView.scrollView === scrollView else { return }
        let ownsCallback = beginScrollCallback(for: webView)
        publishScrollBottomState(for: scrollView)
        guard ownsCallback() else { return }
        guard scrollView.isTracking || scrollView.isDragging else { return }

        let currentOffset = scrollView.contentOffset
        let threshold: CGFloat = accumulatedScrollOffset > 0 ? 50.0 : 10.0
        let deltaX = currentOffset.x - lastContentOffset.x
        let deltaY = currentOffset.y - lastContentOffset.y
        let scrollDifference = resolvedScrollDifference(deltaX: deltaX, deltaY: deltaY)
        accumulatedScrollOffset += scrollDifference

        if abs(accumulatedScrollOffset) >= threshold {
            let newValue = accumulatedScrollOffset > 0
            let isVerticalScroll = navigationScrollAxis == .vertical || abs(deltaY) >= abs(deltaX)
            let suppressesHide = newValue && isVerticalScroll
                && shouldSuppressNativeDownwardNavigationHide?() == true
            guard ownsCallback() else { return }
            if !suppressesHide,
               newValue != currentHideNavigationDueToScroll,
               navigator.allowsScrollDrivenNavigationVisibility(newValue, for: scrollView) {
#if DEBUG
                debugPrint(
                    "# TABBAR webScrollHideNav",
                    "new=\(newValue)",
                    "old=\(currentHideNavigationDueToScroll)",
                    "offsetX=\(String(format: "%.1f", currentOffset.x))",
                    "offsetY=\(String(format: "%.1f", currentOffset.y))",
                    "axis=\(navigationScrollAxis == .horizontal ? "horizontal" : "vertical")",
                    "horizontalSign=\(String(format: "%.1f", horizontalForwardSign))",
                    "delta=\(String(format: "%.1f", scrollDifference))",
                    "accumulated=\(String(format: "%.1f", accumulatedScrollOffset))",
                    "threshold=\(String(format: "%.1f", threshold))"
                )
#endif
                withAnimation(.easeIn(duration: newValue ? 0.3 : 0.1)) {
                    self.setHideNavigationDueToScroll(newValue, cause: "native-live")
                }
            }
            guard ownsCallback() else { return }
            accumulatedScrollOffset = 0 // Reset after state change
        }

        lastContentOffset = currentOffset
    }

    private func finishDeferredDownwardNavigationDrag(
        _ drag: DeferredDownwardNavigationDrag,
        in scrollView: UIScrollView
    ) {
        guard deferredDownwardNavigationDrag === drag else { return }
        deferredDownwardNavigationDrag = nil
        let offsets = verticalScrollOffsets(in: scrollView)
        let settledOffset = scrollView.contentOffset
        let shouldHide = drag.projectsShortOfBottom
            && shouldSuppressNativeDownwardNavigationHide?() == true
            && ownsDocumentCallbackContext(drag.document)
            && navigator.isCurrent(drag.navigation)
            && !currentHideNavigationDueToScroll
            && Self.shouldHideNavigationAfterVerticalDrag(
                from: drag.startOffset,
                to: settledOffset,
                offsets: offsets
            )
#if DEBUG
        let priorProbe = navigator.uiTestNavigationDragProbeText
        navigator.uiTestNavigationDragProbeText = "\(priorProbe);event=settlement;max=\(offsets.upperBound);settled=\(settledOffset.y);hide=\(shouldHide)"
#endif
        guard shouldHide, deferredDownwardNavigationDrag == nil,
              ownsDocumentCallbackContext(drag.document), navigator.isCurrent(drag.navigation) else { return }

        // Recheck after settlement in case layout or the viewport moved during
        // deceleration. This also keeps the hide from changing the drag's insets.
        withAnimation(.easeIn(duration: 0.3)) {
            setHideNavigationDueToScroll(true, cause: "native-settlement")
        }
    }

    /// Both bottom-state and navigation bindings can synchronously reenter the delegate.
    private func beginScrollCallback(for webView: WKWebView) -> @MainActor () -> Bool {
        scrollCallbackGeneration &+= 1
        let generation = scrollCallbackGeneration
        // Retain both participants through this synchronous publication. The
        // release optimizer previously destroyed a local weak capture before
        // its final invocation during native scroll reentry.
        let context = captureDocumentCallbackContext(for: webView)
        let ownsNavigation = navigationCallbackFence(for: webView)
        return {
            self.scrollCallbackGeneration == generation
                && ownsNavigation()
                && self.captureDocumentCallbackContext(for: webView) == context
        }
    }

    @MainActor
    internal func installScrollBottomStateObservations(for scrollView: UIScrollView) {
        guard onScrollBottomStateChanged != nil else {
            scrollBottomContentSizeObservation?.invalidate()
            scrollBottomContentSizeObservation = nil
            scrollBottomBoundsObservation?.invalidate()
            scrollBottomBoundsObservation = nil
            scrollBottomContentInsetObservation?.invalidate()
            scrollBottomContentInsetObservation = nil
            scrollBottomObservedScrollView = nil
            lastPublishedScrollBottomState = nil
            initialScrollBottomPublication?.rendererWaitState = .retired
            return
        }
        guard scrollBottomObservedScrollView !== scrollView else { return }

        scrollBottomObservedScrollView = scrollView
        lastPublishedScrollBottomState = nil
        initialScrollBottomPublication?.rendererWaitState = .retired
        scrollBottomContentSizeObservation = scrollView.observe(\.contentSize, options: [.initial, .new]) { [weak self, weak scrollView] _, _ in
            Task { @MainActor in
                guard let scrollView else { return }
                self?.publishScrollBottomState(for: scrollView)
            }
        }
        scrollBottomBoundsObservation = scrollView.observe(\.bounds, options: [.initial, .new]) { [weak self, weak scrollView] _, _ in
            Task { @MainActor in
                guard let scrollView else { return }
                self?.publishScrollBottomState(for: scrollView)
            }
        }
        scrollBottomContentInsetObservation = scrollView.observe(\.contentInset, options: [.initial, .new]) { [weak self, weak scrollView] _, _ in
            Task { @MainActor in
                guard let scrollView else { return }
                self?.publishScrollBottomState(for: scrollView)
            }
        }
        // A retired publication proves this document has already reached finish.
        // Reinstalling its observers must not depend on another finish callback.
        if let webView = navigator.webView,
           webView.scrollView === scrollView,
           let publication = initialScrollBottomPublication,
           publication.context == captureDocumentCallbackContext(for: webView) {
            publishInitialScrollBottomState(for: webView)
        }
    }

    /// A loaded document must reach its reset consumer even with unchanged geometry.
    /// Call after the finish callback, once per active document context.
    @MainActor
    internal func publishInitialScrollBottomState(for webView: WKWebView) {
        guard let context = captureDocumentCallbackContext(for: webView),
              initialScrollBottomPublication?.context != context
                || initialScrollBottomPublication?.rendererWaitState == .retired else { return }
        // Reserve before dispatch: repeated finish must not schedule another replay.
        // A new identity also fences resets that reuse the same document context.
        let publication = InitialScrollBottomPublication(context: context)
        initialScrollBottomPublication = publication
        let binding = javaScriptBindingToken(for: webView)
        let callerGeneration = scriptCallerReplacementGeneration
        startScrollBottomDeadline(for: webView, publication: publication)
        // didFinish can precede native geometry delivery. An intervening renderer
        // frame lets WebKit deliver layout without a timer or a DOM scan.
        webView.__callAsyncJavaScript(
            "await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))); return true;",
            arguments: [:], inFrame: nil, in: .defaultClient
        ) { [weak self, weak webView, weak publication] _, error in
            guard let self, let webView, let publication,
                  self.initialScrollBottomPublication === publication,
                  publication.rendererWaitState == .pending,
                  self.ownsDocumentCallbackContext(context) else { return }
            guard self.scriptCallerReplacementGeneration == callerGeneration,
                  self.javaScriptBindingToken(for: webView) == binding else {
                // The document still needs its initial sample. Retire this owner’s
                // reply and wait for layout under the current caller/binding.
                self.initialScrollBottomPublication = nil
                self.publishInitialScrollBottomState(for: webView)
                return
            }
            // A failed renderer wait does not sample geometry or retry. A later native
            // geometry event can still recover after resolving the document's axis.
            guard error == nil else {
                publication.rendererWaitState = .needsScrollSemantics
                return
            }
            publication.rendererWaitState = .resolvingScrollSemantics
            self.refreshNavigationScrollSemantics(webView.scrollView, completing: publication)
        }
    }

    @MainActor
    private func startScrollBottomDeadline(
        for webView: WKWebView, publication: InitialScrollBottomPublication
    ) {
        publication.deadlineTask?.cancel()
        publication.deadlineTask = Task { @MainActor [weak self, weak webView, weak publication] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) }
            catch { return }
            guard !Task.isCancelled, let self, let webView, let publication else { return }
            self.expireScrollBottomWait(for: webView, publication: publication)
        }
    }

    @MainActor
    internal func expireScrollBottomWait(
        for webView: WKWebView, publication: InitialScrollBottomPublication
    ) {
        guard initialScrollBottomPublication === publication,
              captureDocumentCallbackContext(for: webView) == publication.context,
              publication.rendererWaitState == .pending
                || publication.rendererWaitState == .resolvingScrollSemantics else { return }
        // A fresh native geometry event can recover without reusing a held callback.
        publication.rendererWaitState = .needsScrollSemantics
    }

    @MainActor
    internal func publishScrollBottomState(for scrollView: UIScrollView) {
        guard let webView = navigator.webView,
              webView.scrollView === scrollView,
              let onScrollBottomStateChanged else {
            return
        }
        if let publication = initialScrollBottomPublication,
           publication.rendererWaitState == .needsScrollSemantics,
           publication.context == captureDocumentCallbackContext(for: webView) {
            publication.rendererWaitState = .resolvingScrollSemantics
            refreshNavigationScrollSemantics(scrollView, completing: publication)
            return
        }
        guard canPublishScrollBottomState(for: webView) else { return }

        let isAtEnd = scrollOffsetIsAtEnd(scrollView.contentOffset, in: scrollView)
        guard lastPublishedScrollBottomState != isAtEnd else { return }
        lastPublishedScrollBottomState = isAtEnd
        onScrollBottomStateChanged(isAtEnd)
    }

    private func verticalScrollOffsets(in scrollView: UIScrollView) -> ClosedRange<CGFloat> {
        let minimum = -scrollView.adjustedContentInset.top
        let maximum = max(
            minimum,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        return minimum...maximum
    }

    static func shouldHideNavigationAfterVerticalDrag(
        from start: CGPoint,
        to destination: CGPoint,
        offsets: ClosedRange<CGFloat>
    ) -> Bool {
        guard !verticalScrollOffsetIsAtEnd(destination.y, offsets: offsets) else { return false }
        let startY = min(max(start.y, offsets.lowerBound), offsets.upperBound)
        let destinationY = min(max(destination.y, offsets.lowerBound), offsets.upperBound)
        let downwardTravel = destinationY - startY
        return downwardTravel > 24 && downwardTravel >= abs(destination.x - start.x)
    }

    private static func verticalScrollOffsetIsAtEnd(_ offset: CGFloat, offsets: ClosedRange<CGFloat>) -> Bool {
        offsets.upperBound - offsets.lowerBound <= 1 || offset >= offsets.upperBound - 2
    }

    private func scrollOffsetIsAtEnd(_ offset: CGPoint, in scrollView: UIScrollView) -> Bool {
        let isAtEnd: Bool
        switch navigationScrollAxis {
        case .vertical:
            isAtEnd = Self.verticalScrollOffsetIsAtEnd(offset.y, offsets: verticalScrollOffsets(in: scrollView))
        case .horizontal:
            let minimumOffset = -scrollView.adjustedContentInset.left
            let maximumOffset = max(
                minimumOffset,
                scrollView.contentSize.width - scrollView.bounds.width + scrollView.adjustedContentInset.right
            )
            if maximumOffset - minimumOffset <= 1 {
                isAtEnd = true
            } else if horizontalForwardSign < 0 {
                isAtEnd = offset.x <= minimumOffset + 2
            } else {
                isAtEnd = offset.x >= maximumOffset - 2
            }
        }

        return isAtEnd
    }

    private func resolvedScrollDifference(deltaX: CGFloat, deltaY: CGFloat) -> CGFloat {
        let xMagnitude = abs(deltaX)
        let yMagnitude = abs(deltaY)
        switch navigationScrollAxis {
        case .vertical:
            return yMagnitude >= xMagnitude ? deltaY : deltaX
        case .horizontal:
            if xMagnitude >= yMagnitude {
                return deltaX * horizontalForwardSign
            }
            // Keep nav behavior responsive if a gesture jitters across axes.
            return deltaY
        }
    }

    @MainActor
    internal func refreshNavigationScrollSemantics(
        _ scrollView: UIScrollView, completing publication: InitialScrollBottomPublication? = nil
    ) {
        guard let webView = navigator.webView,
              webView.scrollView === scrollView,
              let documentContext = captureDocumentCallbackContext(for: webView) else { return }
        // The initial sample must establish this document's axis before native
        // geometry can promote a sheet. A simultaneous drag can use that read.
        if publication == nil, let initial = initialScrollBottomPublication,
           initial.context == documentContext, initial.rendererWaitState == .resolvingScrollSemantics {
            return
        }
        navigationScrollSemanticsGeneration &+= 1
        let semanticsGeneration = navigationScrollSemanticsGeneration
        let bindingToken = javaScriptBindingToken(for: webView)
        let callerGeneration = scriptCallerReplacementGeneration
        if let publication { startScrollBottomDeadline(for: webView, publication: publication) }
        webView.evaluateJavaScript(WebViewNavigationScrollSemantics.javaScript) { [weak self, weak webView, weak scrollView] value, error in
            guard let self,
                  let webView,
                  let scrollView,
                  self.navigationScrollSemanticsGeneration == semanticsGeneration,
                  self.ownsDocumentCallbackContext(documentContext),
                  self.navigator.webView === webView,
                  webView.scrollView === scrollView else {
                return
            }
            if let publication {
                guard self.initialScrollBottomPublication === publication,
                      publication.rendererWaitState == .resolvingScrollSemantics else { return }
                guard self.javaScriptBindingToken(for: webView) == bindingToken,
                      self.scriptCallerReplacementGeneration == callerGeneration else {
                    self.initialScrollBottomPublication = nil
                    self.publishInitialScrollBottomState(for: webView)
                    return
                }
            } else {
                guard self.javaScriptBindingToken(for: webView) == bindingToken,
                      self.scriptCallerReplacementGeneration == callerGeneration else { return }
            }
            guard error == nil,
                  let payload = value as? [String: Any],
                  let axis = payload["axis"] as? String,
                  axis == "horizontal" || axis == "vertical" else {
                publication?.rendererWaitState = .needsScrollSemantics
                return
            }
            let previousAxis = self.navigationScrollAxis
            let previousSign = self.horizontalForwardSign
            if axis == "horizontal" {
                self.navigationScrollAxis = .horizontal
            } else {
                self.navigationScrollAxis = .vertical
            }
            if let sign = payload["horizontalForwardSign"] as? Double, sign < 0 {
                self.horizontalForwardSign = -1
            } else {
                self.horizontalForwardSign = 1
            }
            if let publication {
                publication.rendererWaitState = .completed
                publication.deadlineTask?.cancel()
                publication.deadlineTask = nil
                self.lastPublishedScrollBottomState = nil
            } else if previousAxis == self.navigationScrollAxis && previousSign == self.horizontalForwardSign {
                return
            }
            self.publishScrollBottomState(for: scrollView)
        }
    }
}
#endif
