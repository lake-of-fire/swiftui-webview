import SwiftUI
import WebKit
import UniformTypeIdentifiers
import OrderedCollections
import LRUCache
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

public class WebViewNavigator: NSObject, ObservableObject {
#if DEBUG
    @Published public var uiTestNavigationDragProbeText = "none"
#endif
#if os(iOS)
    @MainActor
    final class NavigationScrollGesture {
        private(set) weak var coordinator: WebViewCoordinator?
        private let document: WebViewDocumentCallbackContext
        private let navigation: NavigationIntent
        var awaitsDeceleration = false
        var suppressesReveal = false

        init(coordinator: WebViewCoordinator, document: WebViewDocumentCallbackContext) {
            self.coordinator = coordinator
            self.document = document
            navigation = coordinator.navigator.navigationIntent
        }

        var isCurrent: Bool {
            guard let coordinator else { return false }
            return coordinator.ownsDocumentCallbackContext(document)
                && coordinator.navigator.isCurrent(navigation)
        }
    }

    @MainActor var navigationScrollGesture: NavigationScrollGesture?

    @MainActor
    public var isNativeScrollInProgress: Bool {
        guard let scrollView = webView?.scrollView else { return false }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
    }

    /// Keeps a host-requested collapse through settlement even when WebKit's
    /// departure message arrives during the transition out of tracking.
    @MainActor
    public func suppressNavigationRevealForCurrentDrag() {
        guard let gesture = navigationScrollGesture, gesture.isCurrent else { return }
        gesture.suppressesReveal = true
    }

    @MainActor
    func allowsScrollDrivenNavigationVisibility(_ hidden: Bool, for scrollView: UIScrollView) -> Bool {
        guard !hidden, webView?.scrollView === scrollView,
              let gesture = navigationScrollGesture,
              gesture.suppressesReveal, gesture.isCurrent else { return true }
        return false
    }
#endif

    /// Authority for one navigator intent, independent of URL equality. A newer
    /// intent invalidates an older asynchronous resolver before it can dispatch.
    public struct NavigationIntent: Equatable, Sendable {
        let owner: UUID
        let id: UUID
    }

    /// Identity of one accepted native load, independent of resolver intents and
    /// policy callback order. Owned staging and the final request share it.
    public struct IssuedNavigationIdentity: Equatable, Sendable {
        let owner: UUID
        let id: UUID

        /// Matches the progress ID recorded by the admitted native commit.
        public func matchesProgressID(_ progressID: UUID?) -> Bool {
            id == progressID
        }
    }

    public typealias IssuedDataNavigationIdentity = IssuedNavigationIdentity

    /// Evidence that this navigator accepted a request, including queueing it
    /// until its native view attaches. This does not prove a WebKit load began
    /// or completed. Acceptance remains evidence after later supersession.
    public struct NavigationDispatchReceipt: Equatable, Sendable {
        public let intent: NavigationIntent
        public let issuedNavigationIdentity: IssuedNavigationIdentity
    }

    public enum NavigationDispatchResult: Equatable, Sendable {
        case refused
        case issued(NavigationDispatchReceipt)
    }

    /// An accepted URL request outlives WebKit's policy acknowledgment.
    /// A queued receipt does not imply that WebKit has started loading.
    @MainActor public private(set) var latestRequestReceipt: NavigationDispatchReceipt?

    private let navigationIntentOwner = UUID()
    @MainActor private var navigationIntentID = UUID()

    @MainActor
    public var navigationIntent: NavigationIntent {
        NavigationIntent(owner: navigationIntentOwner, id: navigationIntentID)
    }

    @MainActor
    @discardableResult
    public func beginNavigationIntent() -> NavigationIntent {
        beginNavigationIntent(preservingPreparedDataProgress: false)
    }

    @MainActor
    @discardableResult
    func beginNavigationIntent(preservingPreparedDataProgress: Bool) -> NavigationIntent {
        let intent = advanceNavigationIntent()
        // Policy does not expose a WKNavigation. Acknowledging a policy event
        // revokes any pending HTML dispatch, but leaves accepted data progress
        // until the native callback identifies the next navigation.
        if !preservingPreparedDataProgress || !issuedNavigationIsPreparedData {
            progress.sourceID = nil
            publishProgress()
        }
        return intent
    }

    @MainActor
    @discardableResult
    private func advanceNavigationIntent() -> NavigationIntent {
        navigationIntentID = UUID()
#if os(iOS)
        navigationScrollGesture = nil
#endif
        return navigationIntent
    }

    @MainActor
    public func isCurrent(_ intent: NavigationIntent) -> Bool {
        intent == navigationIntent
    }

    @MainActor
    public func isCurrent(_ receipt: NavigationDispatchReceipt) -> Bool {
        isCurrent(receipt.intent) && isCurrent(receipt.issuedNavigationIdentity)
    }

    /// No suspension or publication separates admission from request acceptance.
    /// The receipt must be checked again before a caller reveals presentation.
    @MainActor
    public func dispatch(_ request: URLRequest, for intent: NavigationIntent) -> NavigationDispatchResult {
        guard isCurrent(intent) else { return .refused }
        // Consuming a reservation is itself a new producer event. Replaying the
        // reservation cannot issue another indistinguishable same-URL request.
        return .issued(loadRequest(request))
    }

    private let issuedNavigationOwner = UUID()
    @MainActor public private(set) var issuedNavigationIdentity: IssuedNavigationIdentity?
    @MainActor @Published public private(set) var issuedNavigationProgressID: UUID?
    @MainActor @Published public private(set) var issuedNavigationProgressURL: URL?
    @MainActor @Published public private(set) var issuedNavigationProgressHasStarted = false
    @MainActor @Published public private(set) var issuedNavigationProgressSourceID: UUID?

    private struct NavigationProgress {
        var id: UUID?
        var url: URL?
        var sourceID: UUID?
        var hasStarted = false
        var readerModeIsComplete = false
    }

    @MainActor private var progress = NavigationProgress()
    @MainActor private var isPublishingProgress = false

    // A progress subscriber can synchronously accept a successor request.
    // Publish from accepted state so the outer write cannot leave stale progress.
    @MainActor
    private func publishProgress() {
        guard !isPublishingProgress else { return }
        isPublishingProgress = true
        defer { isPublishingProgress = false }
        while true {
            if issuedNavigationProgressSourceID != progress.sourceID {
                issuedNavigationProgressSourceID = progress.sourceID
            } else if issuedNavigationProgressURL?.absoluteString != progress.url?.absoluteString {
                issuedNavigationProgressURL = progress.url
            } else if issuedNavigationProgressHasStarted != progress.hasStarted {
                issuedNavigationProgressHasStarted = progress.hasStarted
            } else if issuedNavigationProgressID != progress.id {
                issuedNavigationProgressID = progress.id
            } else {
                return
            }
        }
    }

    @MainActor private var issuedNavigationIsPreparedData = false
    @MainActor private weak var progressNavigationWebView: WKWebView?
    @MainActor private weak var progressNativeNavigation: WKNavigation?
    /// Compatibility projection: ordinary requests/reloads never become data loads.
    @MainActor public var issuedDataNavigationIdentity: IssuedDataNavigationIdentity? {
        issuedNavigationIsPreparedData ? issuedNavigationIdentity : nil
    }
    @MainActor private var issuedNativeNavigation: WKNavigation?
    @MainActor private weak var issuedStagingNavigation: WKNavigation?
    @MainActor private weak var issuedNavigationWebView: WKWebView?
    @MainActor private let unpooledDisplacedNavigations = NSMapTable<WKNavigation, WKWebView>.weakToWeakObjects()

    @MainActor
    @discardableResult
    private func recordIssuedNavigation(
        isPreparedData: Bool,
        destinationURL: URL?,
        progressSourceID: UUID? = nil
    ) -> IssuedNavigationIdentity {
        clearIssuedNavigation()
        issuedNavigationIsPreparedData = isPreparedData
        let identity = IssuedNavigationIdentity(owner: issuedNavigationOwner, id: UUID())
        issuedNavigationIdentity = identity
        progress = NavigationProgress(id: identity.id, url: destinationURL, sourceID: progressSourceID)
        return identity
    }

    @MainActor
    private func beginUnkeyedNavigationProgress(destinationURL: URL?) {
        clearIssuedNavigation()
        progress = NavigationProgress(id: UUID(), url: destinationURL)
    }

    @MainActor
    private func retireIssuedNavigation(preservingRequestForRetry: Bool = false) {
        // A failed request still owns restore recovery until another request
        // replaces it. It no longer owns playback or native progress.
        let retryReceipt = preservingRequestForRetry ? latestRequestReceipt : nil
        clearIssuedNavigation()
        latestRequestReceipt = retryReceipt
        publishProgress()
    }

    @MainActor
    private func clearIssuedNavigation() {
        latestRequestReceipt = nil
        issuedNavigationIdentity = nil
        issuedNavigationIsPreparedData = false
        progress = NavigationProgress()
        retireIssuedNativeNavigation()
        progressNativeNavigation = nil
        progressNavigationWebView = nil
    }

    @MainActor
    private func rememberIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView, isStaging: Bool = false) {
        guard issuedNavigationIdentity != nil else { return }
        guard let navigation else {
            if !isStaging { retireIssuedNavigation(preservingRequestForRetry: true) }
            return
        }
        if issuedNativeNavigation !== navigation { retireIssuedNativeNavigation() }
        issuedNativeNavigation = navigation
        progressNativeNavigation = navigation
        progressNavigationWebView = webView
        if isStaging { issuedStagingNavigation = navigation }
        issuedNavigationWebView = webView
    }

    @MainActor
    private func retireIssuedNativeNavigation() {
        if let webView = issuedNavigationWebView {
            rememberDisplacedNavigation(issuedNativeNavigation, in: webView)
        }
        if let navigation = issuedNativeNavigation, progressNativeNavigation === navigation {
            progressNativeNavigation = nil
            progressNavigationWebView = nil
        }
        issuedNativeNavigation = nil
        issuedStagingNavigation = nil
        issuedNavigationWebView = nil
    }

    @MainActor
    private func rememberDisplacedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation else { return }
        if let enhanced = webView as? EnhancedWKWebView {
            enhanced.recordDisplacedNavigation(navigation)
        } else {
            unpooledDisplacedNavigations.setObject(webView, forKey: navigation)
        }
    }

    @MainActor
    func isDisplacedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) -> Bool {
        guard let navigation else { return false }
        if let enhanced = webView as? EnhancedWKWebView {
            return enhanced.isDisplacedNavigation(navigation)
        }
        return unpooledDisplacedNavigations.object(forKey: navigation) === webView
    }

    @MainActor
    func observeStartedIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard issuedNavigationIdentity != nil else { return }
        guard let navigation, issuedNavigationWebView === webView,
              issuedNativeNavigation === navigation else {
            retireIssuedNavigation()
            return
        }
    }

    @MainActor
    func observeFailedIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation else { return }
        if issuedNavigationWebView === webView,
           issuedNativeNavigation === navigation,
           issuedNavigationIdentity != nil {
            if issuedStagingNavigation === navigation {
                // A failed intermediate blank must not revoke the queued URL request.
                retireIssuedNativeNavigation()
            } else {
                retireIssuedNavigation(preservingRequestForRetry: true)
            }
        } else if progressNavigationWebView === webView,
                  progressNativeNavigation === navigation {
            progress = NavigationProgress()
            progressNativeNavigation = nil
            progressNavigationWebView = nil
            publishProgress()
        }
    }

    @MainActor
    func observeStartedNavigationProgress(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation, issuedStagingNavigation !== navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation else { return }
        progress.hasStarted = true
        publishProgress()
    }

    @MainActor
    func progressIdentity(forCommittedNavigation navigation: WKNavigation?, in webView: WKWebView) -> UUID? {
        guard let navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation,
              progress.hasStarted else { return nil }
        return progress.id
    }

    @MainActor
    func observeFinishedNavigationProgress(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation, issuedStagingNavigation !== navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation else { return }
        progressNativeNavigation = nil
        progressNavigationWebView = nil
        progress.id = nil
        progress.url = nil
        progress.hasStarted = false
        if progress.readerModeIsComplete {
            progress.sourceID = nil
        }
        publishProgress()
    }

    @MainActor
    public func captureReaderModeProgressSource(
        progressID: UUID?,
        forCommittedURL url: URL
    ) -> UUID? {
        guard let progressID,
              progress.id == progressID,
              progress.hasStarted,
              !issuedNavigationIsPreparedData,
              !progress.readerModeIsComplete,
              progress.url?.absoluteString == url.absoluteString else {
            return nil
        }
        progress.sourceID = progressID
        publishProgress()
        return canContinueReaderModeNavigation(from: progressID) ? progressID : nil
    }

    /// The address bar keeps its owner until both the prepared navigation
    /// and the Reader document have finished.
    @MainActor
    public func completeReaderModeProgressSource(_ progressSourceID: UUID) {
        guard progress.sourceID == progressSourceID else { return }
        progress.readerModeIsComplete = true
        if progress.id == nil {
            progress.sourceID = nil
            publishProgress()
        }
    }

    @MainActor
    public func canContinueReaderModeNavigation(from sourceID: UUID) -> Bool {
        progress.sourceID == sourceID
            && !issuedNavigationIsPreparedData
            && !progress.readerModeIsComplete
    }

    @MainActor
    public func retireReaderModeProgressSource(_ progressSourceID: UUID) {
        guard progress.sourceID == progressSourceID else { return }
        progress.sourceID = nil
        publishProgress()
    }

    @MainActor
    func retireIssuedNavigationForTerminatedWebView(_ webView: WKWebView) {
        guard ownsBoundWebView(webView) else { return }
        retireIssuedNavigation()
    }

    @MainActor
    public func isCurrent(_ identity: IssuedNavigationIdentity) -> Bool {
        issuedNavigationIdentity == identity
    }

    public struct DebugLoadSnapshot: Sendable {
        public let currentWebViewURL: String
        public let lastRequestURL: String
        public let lastDataLoadBaseURL: String
        public let lastHTMLBaseURL: String
        public let hasAttachedWebView: Bool
        public let isLoading: Bool
    }

    var pendingRequest: URLRequest?
    private var pendingRequestNavigation: WKNavigation?
    private var pendingRequestIdentity = UUID()
    @MainActor private var pendingRequestNativeCallIdentity: UUID?
    @MainActor private var unkeyedNativeCallIdentity: UUID?
    var pendingHTML: (html: String, baseURL: URL?)?
    var pendingHTMLContentID: WebViewPoolContentID?
    var pendingDataLoad: (data: Data, mimeType: String, characterEncodingName: String, baseURL: URL)?
    var lastLoadedRequest: URLRequest?
    var lastLoadedHTML: (html: String, baseURL: URL?)?
    var lastLoadedDataLoad: (data: Data, mimeType: String, characterEncodingName: String, baseURL: URL)?
    @Published public private(set) var hasAttachedWebView = false
#if DEBUG
    /// Counts real main-frame navigation events for the focused startup reload UI test.
    @MainActor @Published public private(set) var uiTestReaderLoadTraceRevision = 0
    @MainActor private var uiTestHTMLDispatchCounts: [String: Int] = [:]
    @MainActor private var uiTestMainFrameStartCounts: [String: Int] = [:]
    @MainActor private var uiTestMainFrameCommitCounts: [String: Int] = [:]
    @MainActor private var uiTestNavigationIdentityByProgressID: [UUID: String] = [:]

    @MainActor
    public func uiTestReaderLoadTraceSummary(for url: URL) -> String {
        let key = url.absoluteString
        return "htmlDispatches=\(uiTestHTMLDispatchCounts[key, default: 0]);mainFrameStarts=\(uiTestMainFrameStartCounts[key, default: 0]);mainFrameCommits=\(uiTestMainFrameCommitCounts[key, default: 0])"
    }

    @MainActor
    func recordUITestHTMLDispatch(baseURL: URL?, progressID: UUID?) {
        guard readerLoadUITestTraceEnabled, let baseURL else { return }
        let key = baseURL.absoluteString
        uiTestHTMLDispatchCounts[key, default: 0] += 1
        if let progressID { uiTestNavigationIdentityByProgressID[progressID] = key }
        uiTestReaderLoadTraceRevision &+= 1
    }

    @MainActor
    func recordUITestMainFrameStart(progressID: UUID?) {
        guard readerLoadUITestTraceEnabled, let progressID,
              let key = uiTestNavigationIdentityByProgressID[progressID] else { return }
        uiTestMainFrameStartCounts[key, default: 0] += 1
        uiTestReaderLoadTraceRevision &+= 1
    }

    @MainActor
    func recordUITestMainFrameCommit(progressID: UUID?) {
        guard readerLoadUITestTraceEnabled, let progressID,
              let key = uiTestNavigationIdentityByProgressID[progressID] else { return }
        uiTestMainFrameCommitCounts[key, default: 0] += 1
        uiTestReaderLoadTraceRevision &+= 1
    }
#endif
    public var debugIdentifier: String?
    public var debugObjectID: String {
        String(describing: ObjectIdentifier(self))
    }
    public let nativeLookupHitTesting = WebViewNativeLookupHitTestStore()
    @MainActor public var ebookSlideChromeLabels: EBookSlideChromeLabels?
    @MainActor public var onEBookSlideTransitionActiveChanged: (@MainActor (Bool) -> Void)?
    @MainActor public var onEBookSlideHighlightTransitionRevealed: (@MainActor (EBookSlideHighlightRevealTransition) -> Void)?
    @MainActor private weak var ebookSlideObserverOwner: AnyObject?

    @MainActor
    public func observeEBookSlide(
        owner: AnyObject,
        activityChanged: @escaping @MainActor (Bool) -> Void,
        highlightsRevealed: @escaping @MainActor (EBookSlideHighlightRevealTransition) -> Void
    ) {
        ebookSlideObserverOwner = owner
        onEBookSlideTransitionActiveChanged = activityChanged
        onEBookSlideHighlightTransitionRevealed = highlightsRevealed
    }

    @MainActor
    public func removeEBookSlideObserver(owner: AnyObject) {
        guard ebookSlideObserverOwner === owner else { return }
        ebookSlideObserverOwner = nil
        onEBookSlideTransitionActiveChanged = nil
        onEBookSlideHighlightTransitionRevealed = nil
    }

    @MainActor private var contentRulesBypassGate = WebViewContentRulesBypassGate()
    @MainActor var pendingRequestLoadGeneration: Int = 0
    @MainActor private var pendingRequestLoadTask: Task<Void, Never>?
    @MainActor private var pendingRequestIssuingGeneration: Int?
    @MainActor private var attachFallbackLoadGeneration: Int = 0
    @MainActor private var attachFallbackLoadTask: Task<Void, Never>?
    @MainActor private var readerLoadTraceID: UUID?
    @MainActor private var publishedInternalReaderLoadID: UUID?
    @MainActor private var preProvisionalWarningGeneration: Int = 0
    @MainActor private var preProvisionalWarningTask: Task<Void, Never>?
    @MainActor var didLogReaderLoadHeartbeatForCurrentRequest = false
    @MainActor var didLogHostPreProvisionalForCurrentRequest = false
    @MainActor private var readerLoadHeartbeatGeneration: Int = 0
    @MainActor private var readerLoadHeartbeatTask: Task<Void, Never>?
    @MainActor private var contentProcessPrewarmGeneration: Int = 0
    @MainActor private var contentProcessPrewarmTask: Task<Void, Never>?
    @MainActor private var contentProcessPrewarmIssuedAt: Date?
    @MainActor private var contentProcessPrewarmCompletedAt: Date?
    @MainActor private var contentProcessPrewarmWebViewID: String?
    @MainActor var readerLoadRequestedAt: Date?
    @MainActor var readerLoadRequestedURL: URL?
    @MainActor var readerLoadIssuedAt: Date?
    @MainActor var readerLoadDirectDataReturnedAt: Date?
    @MainActor var readerLoadProvisionalStartedAt: Date?
    @MainActor var hasPendingInternalReaderLoadBeforeProvisionalStart: Bool {
        publishedInternalReaderLoadID != nil
            && isInternalReaderLoaderURL(readerLoadRequestedURL)
            && readerLoadProvisionalStartedAt == nil
    }
    @MainActor var readerLoadCommittedAt: Date?
    public var attachFallbackURL: URL?
    public var attachFallbackDelayNanoseconds: UInt64 = 250_000_000
    @MainActor
    public var shouldLoadFallbackOnAttach = true {
        didSet {
            if !shouldLoadFallbackOnAttach {
                cancelAttachFallbackLoadTask(
                    reason: attachFallbackLoadTask != nil ? "fallbackDisabled" : nil
                )
            }
        }
    }
    public var paginationStateEnrichment: WebViewPaginationStateEnrichment?
    @MainActor var forceClearLoadingIndicatorsHandler: ((String, URL?) -> Void)?

    @MainActor
    func ownsBoundWebView(_ sourceWebView: WKWebView) -> Bool {
        guard webView === sourceWebView else { return false }
        guard let enhancedWebView = sourceWebView as? EnhancedWKWebView,
              let persistedOwner = enhancedWebView.persistedNavigatorOwner else {
            return true
        }
        return persistedOwner === self
    }

    @MainActor
    func claimWebView(_ sourceWebView: WKWebView) {
        if let currentWebView = webView, currentWebView !== sourceWebView {
            releaseWebViewIfOwned(currentWebView, reason: "navigatorRebound")
        }
        if let enhancedWebView = sourceWebView as? EnhancedWKWebView {
            if let previousOwner = enhancedWebView.persistedNavigatorOwner,
               previousOwner !== self {
                previousOwner.releaseWebViewIfOwned(
                    sourceWebView,
                    reason: "navigatorOwnershipTransferred"
                )
            }
            enhancedWebView.persistedNavigatorOwner = self
        }
        webView = sourceWebView
    }

    @MainActor
    func releaseWebViewIfOwned(_ sourceWebView: WKWebView, reason: String) {
        guard webView === sourceWebView else { return }
        if let enhancedWebView = sourceWebView as? EnhancedWKWebView,
           enhancedWebView.persistedNavigatorOwner === self {
            enhancedWebView.persistedNavigatorOwner = nil
        }
        _ = cancelContentRulesBypass(for: sourceWebView)
        nativeLookupHitTesting.removeAllTargets()
        cancelPendingRequestLoadTask()
        cancelAttachFallbackLoadTask(reason: reason)
        cancelContentProcessPrewarm(reason: reason)
        cancelPreProvisionalWarningTask()
        cancelReaderLoadHeartbeat(reason: reason)
        clearActiveInternalReaderLoadSignal()
        webView = nil
    }

    @MainActor
    public var debugLoadSnapshot: DebugLoadSnapshot {
        DebugLoadSnapshot(
            currentWebViewURL: webView?.url?.absoluteString ?? "nil",
            lastRequestURL: lastLoadedRequest?.url?.absoluteString ?? "nil",
            lastDataLoadBaseURL: lastLoadedDataLoad?.baseURL.absoluteString ?? "nil",
            lastHTMLBaseURL: lastLoadedHTML?.baseURL?.absoluteString ?? "nil",
            hasAttachedWebView: hasAttachedWebView,
            isLoading: webView?.isLoading ?? false
        )
    }

    @MainActor
    public var isReadyForDirectLoad: Bool {
        guard let webView else { return false }
        return webView.window != nil && webView.superview != nil
    }

    @MainActor
    private func beginReaderLoadTrace(for request: URLRequest) {
        let now = Date()
        cancelPreProvisionalWarningTask()
        readerLoadTraceID = UUID()
        didLogReaderLoadHeartbeatForCurrentRequest = false
        didLogHostPreProvisionalForCurrentRequest = false
        cancelReaderLoadHeartbeat()
        readerLoadRequestedAt = now
        readerLoadRequestedURL = request.url
        readerLoadIssuedAt = nil
        readerLoadDirectDataReturnedAt = nil
        readerLoadProvisionalStartedAt = nil
        readerLoadCommittedAt = nil
        syncActiveInternalReaderLoaderSignal()
        readerLoadLog(
            "webViewNavigator.loadRequest",
            [
                "attached": "\(webView != nil)",
                "hasSuperview": "\(webView?.superview != nil)",
                "hasWindow": "\(webView?.window != nil)",
                "url": request.url?.absoluteString ?? "nil"
            ]
        )
#if DEBUG
        if let requestURL = request.url?.absoluteString {
            clearReaderLoaderCorrelationTimestamps(for: requestURL)
        }
#endif
    }

    @MainActor
    private func logPreIssueLoadState(for request: URLRequest, reason: String) {
        guard let webView else { return }
        let estimatedProgress = webView.estimatedProgress
        let isLoading = webView.isLoading
        readerLoadLog(
            "webViewNavigator.preIssueState",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "estimatedProgress": String(format: "%.3f", estimatedProgress),
                "hasSuperview": "\(webView.superview != nil)",
                "hasWindow": "\(webView.window != nil)",
                "isLoading": "\(isLoading)",
                "reason": reason,
                "requestURL": request.url?.absoluteString ?? "nil",
                "sceneState": readerLoadSceneStateString(for: webView),
                "webViewID": readerLoadObjectIDString(webView)
            ]
        )
        let hasPotentialStaleLoad = isLoading
            || (estimatedProgress > readerLoadStaleLoadingStateThreshold && estimatedProgress < 0.999)
        guard hasPotentialStaleLoad else { return }
        readerLoadLog(
            "webViewNavigator.preIssueState.anomaly",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "estimatedProgress": String(format: "%.3f", estimatedProgress),
                "isLoading": "\(isLoading)",
                "reason": reason,
                "requestURL": request.url?.absoluteString ?? "nil"
            ]
        )
    }

    @MainActor
    private func recoverFromStaleAboutBlankIfNeeded(
        for request: URLRequest,
        on webView: WKWebView,
        reason: String
    ) -> Bool {
        guard isInternalReaderLoaderURL(request.url),
              webView.url?.absoluteString == "about:blank"
        else {
            return false
        }

        let estimatedProgress = webView.estimatedProgress
        let isLoading = webView.isLoading
        let hasInFlightAboutBlankLoad = isLoading
            || (estimatedProgress > readerLoadStaleLoadingStateThreshold && estimatedProgress < 0.999)
        guard hasInFlightAboutBlankLoad else {
            return false
        }

        readerLoadLog(
            "webViewNavigator.staleAboutBlankDetected",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "estimatedProgress": String(format: "%.3f", estimatedProgress),
                "isLoading": "\(isLoading)",
                "reason": reason,
                "requestURL": request.url?.absoluteString ?? "nil",
                "sceneState": readerLoadSceneStateString(for: webView),
                "webViewID": readerLoadObjectIDString(webView)
            ]
        )

        webView.stopLoading()
        readerLoadLog(
            "webViewNavigator.staleAboutBlankStopLoading",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "estimatedProgress": String(format: "%.3f", webView.estimatedProgress),
                "isLoading": "\(webView.isLoading)",
                "reason": reason,
                "requestURL": request.url?.absoluteString ?? "nil"
            ]
        )
        return false
    }

    @MainActor
    private func resetInFlightAboutBlankIfNeeded(
        for request: URLRequest,
        on webView: WKWebView,
        reason: String
    ) -> Bool {
        guard let requestURL = request.url,
              requestURL.absoluteString != "about:blank",
              webView.url?.absoluteString == "about:blank"
        else {
            return false
        }
        if let enhanced = webView as? EnhancedWKWebView, !enhanced.didIssueInitialNavigation {
            return false
        }

        let estimatedProgress = webView.estimatedProgress
        let isLoading = webView.isLoading
        let hasInFlightAboutBlankLoad = isLoading
            || (estimatedProgress > readerLoadStaleLoadingStateThreshold && estimatedProgress < 0.999)
        guard hasInFlightAboutBlankLoad else {
            return false
        }

        pendingRequest = request
        readerLoadLog(
            "webViewNavigator.inFlightAboutBlankReset",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "estimatedProgress": String(format: "%.3f", estimatedProgress),
                "isLoading": "\(isLoading)",
                "reason": reason,
                "requestURL": requestURL.absoluteString,
                "sceneState": readerLoadSceneStateString(for: webView),
                "webViewID": readerLoadObjectIDString(webView)
            ]
        )
        let generation = pendingRequestLoadGeneration
        webView.stopLoading()
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView) else { return true }
        schedulePendingRequestLoadRetry(
            request: request,
            webView: webView,
            attempt: 1,
            generation: pendingRequestLoadGeneration
        )
        return true
    }

    @MainActor
    private func markReaderLoadIssued(for request: URLRequest, reason: String) {
        let now = Date()
        readerLoadIssuedAt = now
        syncActiveInternalReaderLoaderSignal()
        schedulePreProvisionalWarningIfNeeded()
        readerLoadLog(
            "webViewNavigator.requestIssued",
            [
                "currentURL": webView?.url?.absoluteString ?? "nil",
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: readerLoadRequestedAt, now: now),
                "estimatedProgress": webView.map { String(format: "%.3f", $0.estimatedProgress) } ?? "nil",
                "hasSuperview": "\(webView?.superview != nil)",
                "hasWindow": "\(webView?.window != nil)",
                "isLoading": "\(webView?.isLoading ?? false)",
                "prewarmCompleted": "\(contentProcessPrewarmCompletedAt != nil)",
                "prewarmElapsed": readerLoadElapsedString(since: contentProcessPrewarmIssuedAt, now: contentProcessPrewarmCompletedAt ?? now),
                "prewarmWebViewID": contentProcessPrewarmWebViewID ?? "nil",
                "reason": reason,
                "requestURL": readerLoadRequestedURL?.absoluteString ?? "nil",
                "url": request.url?.absoluteString ?? "nil"
            ]
        )
        startReaderLoadHeartbeatIfNeeded()
    }

    @MainActor
    func syncActiveInternalReaderLoaderSignal() {
        let nextID: UUID?
        if let requestURL = readerLoadRequestedURL,
           isInternalReaderLoaderURL(requestURL),
           readerLoadIssuedAt != nil,
           readerLoadProvisionalStartedAt == nil {
            nextID = readerLoadTraceID
        } else {
            nextID = nil
        }

        guard nextID != publishedInternalReaderLoadID else { return }
        clearActiveInternalReaderLoadSignal()
        if let nextID {
            WebViewReaderLoadActivity.shared.begin(nextID, owner: self)
            publishedInternalReaderLoadID = nextID
        }

#if DEBUG
        let defaults = UserDefaults.standard
        if let requestURL = readerLoadRequestedURL, nextID != nil {
            defaults.set(requestURL.absoluteString, forKey: activeInternalReaderLoaderURLKey)
            defaults.set(readerLoadTraceID?.uuidString ?? requestURL.absoluteString, forKey: activeInternalReaderLoaderTraceIDKey)
        } else {
            defaults.removeObject(forKey: activeInternalReaderLoaderTraceIDKey)
            defaults.removeObject(forKey: activeInternalReaderLoaderURLKey)
        }
#endif
    }

    @MainActor
    var activeInternalReaderLoadSignalID: UUID? {
        publishedInternalReaderLoadID
    }

    @MainActor
    func clearActiveInternalReaderLoadSignal(matching loadID: UUID?) {
        guard publishedInternalReaderLoadID == loadID else { return }
        clearActiveInternalReaderLoadSignal()
    }

    @MainActor
    func clearActiveInternalReaderLoadSignal() {
        if let publishedInternalReaderLoadID {
            WebViewReaderLoadActivity.shared.end(publishedInternalReaderLoadID)
            self.publishedInternalReaderLoadID = nil
        }
#if DEBUG
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: activeInternalReaderLoaderTraceIDKey)
        defaults.removeObject(forKey: activeInternalReaderLoaderURLKey)
#endif
    }

    @MainActor
    func cancelPreProvisionalWarningTask() {
#if DEBUG
        preProvisionalWarningGeneration &+= 1
        preProvisionalWarningTask?.cancel()
        preProvisionalWarningTask = nil
#endif
    }

    @MainActor
    func schedulePreProvisionalWarningIfNeeded() {
#if DEBUG
        cancelPreProvisionalWarningTask()
        guard let requestURL = readerLoadRequestedURL,
              isInternalReaderLoaderURL(requestURL),
              readerLoadIssuedAt != nil,
              readerLoadProvisionalStartedAt == nil else {
            syncActiveInternalReaderLoaderSignal()
            return
        }
        syncActiveInternalReaderLoaderSignal()
        let generation = preProvisionalWarningGeneration
        let traceID = readerLoadTraceID?.uuidString ?? requestURL.absoluteString
        preProvisionalWarningTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(readerLoadPreProvisionalWarningThreshold * 1_000_000_000))
            guard let self,
                  !Task.isCancelled,
                  self.preProvisionalWarningGeneration == generation,
                  self.readerLoadRequestedURL == requestURL,
                  self.readerLoadProvisionalStartedAt == nil,
                  let issuedAt = self.readerLoadIssuedAt else { return }
            let now = Date()
            readerLoadLog(
                "webViewNavigator.preProvisionalWatchdog",
                [
                    "currentURL": self.webView?.url?.absoluteString ?? "nil",
                    "elapsedSinceIssued": String(format: "%.3fs", now.timeIntervalSince(issuedAt)),
                    "estimatedProgress": self.webView.map { String(format: "%.3f", $0.estimatedProgress) } ?? "nil",
                    "hasSuperview": "\(self.webView?.superview != nil)",
                    "hasWindow": "\(self.webView?.window != nil)",
                    "isLoading": "\(self.webView?.isLoading ?? false)",
                    "requestURL": requestURL.absoluteString,
                    "sceneState": readerLoadSceneStateString(for: self.webView),
                    "traceID": traceID
                ]
            )
        }
#endif
    }

    @MainActor
    func logCompetingOperationIfNeeded(
        _ operation: String,
        metadata: @autoclosure () -> [String: String] = [:]
    ) {
#if DEBUG
        guard let requestURL = readerLoadRequestedURL,
              isInternalReaderLoaderURL(requestURL),
              let issuedAt = readerLoadIssuedAt,
              readerLoadProvisionalStartedAt == nil else { return }
        var payload = metadata()
        payload["currentURL"] = webView?.url?.absoluteString ?? "nil"
        payload["elapsedSinceIssued"] = String(format: "%.3fs", Date().timeIntervalSince(issuedAt))
        payload["estimatedProgress"] = webView.map { String(format: "%.3f", $0.estimatedProgress) } ?? "nil"
        payload["hasSuperview"] = "\(webView?.superview != nil)"
        payload["hasWindow"] = "\(webView?.window != nil)"
        payload["isLoading"] = "\(webView?.isLoading ?? false)"
        payload["requestURL"] = requestURL.absoluteString
        payload["sceneState"] = readerLoadSceneStateString(for: webView)
        payload["traceID"] = readerLoadTraceID?.uuidString ?? requestURL.absoluteString
        readerLoadLog("webViewNavigator.competingOperation.\(operation)", payload)
#endif
    }

    @MainActor
    func cancelReaderLoadHeartbeat(reason: String? = nil) {
#if DEBUG
        readerLoadHeartbeatGeneration &+= 1
        readerLoadHeartbeatTask?.cancel()
        readerLoadHeartbeatTask = nil
        guard let reason else { return }
        readerLoadLog(
            "webViewNavigator.requestHeartbeatCanceled",
            [
                "currentURL": webView?.url?.absoluteString ?? "nil",
                "elapsedSinceIssued": readerLoadElapsedString(since: readerLoadIssuedAt),
                "reason": reason,
                "requestURL": readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
#endif
    }

    @MainActor
    func readerLoadDirectDataReturnedElapsedString(now: Date = Date()) -> String {
        readerLoadElapsedString(since: readerLoadDirectDataReturnedAt, now: now)
    }

    @MainActor
    private func startReaderLoadHeartbeatIfNeeded() {
#if DEBUG
        guard isInternalReaderLoaderURL(readerLoadRequestedURL),
              readerLoadIssuedAt != nil,
              readerLoadProvisionalStartedAt == nil else {
            cancelReaderLoadHeartbeat()
            return
        }
        readerLoadHeartbeatGeneration &+= 1
        let generation = readerLoadHeartbeatGeneration
        readerLoadHeartbeatTask?.cancel()
        readerLoadHeartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let strongSelf = self,
                      strongSelf.readerLoadHeartbeatGeneration == generation,
                      strongSelf.readerLoadIssuedAt != nil,
                      strongSelf.readerLoadProvisionalStartedAt == nil else {
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let strongSelf = self,
                      !Task.isCancelled,
                      strongSelf.readerLoadHeartbeatGeneration == generation,
                      strongSelf.readerLoadIssuedAt != nil,
                      strongSelf.readerLoadProvisionalStartedAt == nil else {
                    return
                }
                guard !strongSelf.didLogReaderLoadHeartbeatForCurrentRequest else {
                    continue
                }
                strongSelf.didLogReaderLoadHeartbeatForCurrentRequest = true
                let webView = strongSelf.webView
                readerLoadLog(
                    "webViewNavigator.requestHeartbeat",
                    [
                        "currentURL": webView?.url?.absoluteString ?? "nil",
                        "elapsedSinceIssued": readerLoadElapsedString(since: strongSelf.readerLoadIssuedAt),
                        "estimatedProgress": webView.map { String(format: "%.3f", $0.estimatedProgress) } ?? "nil",
                        "hasSuperview": "\(webView?.superview != nil)",
                        "hasWindow": "\(webView?.window != nil)",
                        "isLoading": "\(webView?.isLoading ?? false)",
                        "requestURL": strongSelf.readerLoadRequestedURL?.absoluteString ?? "nil",
                        "sceneState": readerLoadSceneStateString(for: webView)
                    ]
                )
            }
        }
#endif
    }

    @MainActor
    private func cancelContentProcessPrewarm(reason: String? = nil) {
        contentProcessPrewarmGeneration &+= 1
        contentProcessPrewarmTask?.cancel()
        contentProcessPrewarmTask = nil
        guard let reason else { return }
        readerLoadLog(
            "webViewNavigator.prewarmCanceled",
            [
                "currentURL": webView?.url?.absoluteString ?? "nil",
                "elapsed": readerLoadElapsedString(since: contentProcessPrewarmIssuedAt),
                "reason": reason,
                "webViewID": contentProcessPrewarmWebViewID ?? readerLoadObjectIDString(webView)
            ]
        )
    }

    @MainActor
    private func scheduleContentProcessPrewarmIfNeeded(on webView: WKWebView) {
        let webViewID = readerLoadObjectIDString(webView)
        readerLoadLog(
            "webViewNavigator.prewarmSkipped",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "reason": "disabledRealWebViewPrewarm",
                "webViewID": webViewID
            ]
        )
    }

    @MainActor
    func cancelPendingRequestLoadTask() {
        pendingRequestLoadGeneration &+= 1
        pendingRequestLoadTask?.cancel()
        pendingRequestLoadTask = nil
        pendingRequestIssuingGeneration = nil
    }

    /// Provisional start can still expose the outgoing document URL. Retire only
    /// the queued request that issued this exact native navigation.
    @MainActor
    func consumePendingRequest(startedBy navigation: WKNavigation?) -> Bool {
        guard let navigation, pendingRequestNavigation === navigation else { return false }
        pendingRequest = nil
        pendingRequestNavigation = nil
        pendingRequestIdentity = UUID()
        cancelPendingRequestLoadTask()
        return true
    }

    @MainActor
    private func supersedePendingLoads(attachFallbackReason: String? = nil) {
        if let attachFallbackReason {
            cancelAttachFallbackLoadTask(reason: attachFallbackReason)
        }
        pendingRequest = nil
        pendingRequestNavigation = nil
        pendingRequestIdentity = UUID()
        pendingHTML = nil
        pendingHTMLContentID = nil
        pendingDataLoad = nil
        cancelPendingRequestLoadTask()
    }

    @MainActor
    @discardableResult
    func performUnkeyedNavigation(
        on sourceWebView: WKWebView,
        reason: String,
        destinationURL: URL? = nil,
        tracksIssuedNavigation: Bool = false,
        _ start: () -> WKNavigation?
    ) -> WKNavigation? {
        guard ownsBoundWebView(sourceWebView) else { return nil }
        (sourceWebView as? EnhancedWKWebView)?.clearStartupPreload()
        let callID = UUID()
        unkeyedNativeCallIdentity = callID
        defer {
            if unkeyedNativeCallIdentity == callID { unkeyedNativeCallIdentity = nil }
        }
        advanceNavigationIntent()
        let issuedIdentity: IssuedNavigationIdentity?
        if tracksIssuedNavigation {
            issuedIdentity = recordIssuedNavigation(isPreparedData: false, destinationURL: destinationURL)
        } else {
            issuedIdentity = nil
            beginUnkeyedNavigationProgress(destinationURL: destinationURL)
        }
        let progressID = progress.id
        let generation = pendingRequestLoadGeneration
        publishProgress()
        guard unkeyedNativeCallIdentity == callID, progress.id == progressID,
              pendingRequestLoadGeneration == generation,
              ownsBoundWebView(sourceWebView) else { return nil }
        let navigation = start()
        guard unkeyedNativeCallIdentity == callID, progress.id == progressID,
              pendingRequestLoadGeneration == generation,
              issuedNavigationIdentity == issuedIdentity,
              ownsBoundWebView(sourceWebView) else {
            rememberDisplacedNavigation(navigation, in: sourceWebView)
            return nil
        }
        guard let navigation else {
            retireIssuedNavigation()
            return nil
        }
        if tracksIssuedNavigation {
            rememberIssuedNavigation(navigation, in: sourceWebView)
        } else {
            progressNativeNavigation = navigation
            progressNavigationWebView = sourceWebView
        }
        beginPooledContentUnkeyedNavigation(
            sourceWebView,
            navigation: navigation
        )
        supersedePendingLoads(attachFallbackReason: reason)
        return navigation
    }

    @MainActor
    private func cancelAttachFallbackLoadTask(reason: String? = nil) {
        attachFallbackLoadGeneration &+= 1
        attachFallbackLoadTask?.cancel()
        attachFallbackLoadTask = nil
        if let reason {
            readerLoadLog(
                "webViewNavigator.attachFallbackCanceled",
                [
                    "reason": reason,
                    "pendingRequest": pendingRequest?.url?.absoluteString ?? "nil",
                    "hasPendingHTML": "\(pendingHTML != nil)",
                    "hasPendingDataLoad": "\(pendingDataLoad != nil)"
                ]
            )
        }
    }

    @MainActor
    private func scheduleAttachFallbackLoad(on webView: WKWebView) {
        cancelAttachFallbackLoadTask()
        let generation = attachFallbackLoadGeneration
        let fallbackURL = attachFallbackURL ?? URL(string: "about:blank")!
        let delayNanoseconds = attachFallbackDelayNanoseconds
        readerLoadLog(
            "webViewNavigator.attachFallbackScheduled",
            [
                "delayMs": "\(delayNanoseconds / 1_000_000)",
                "url": fallbackURL.absoluteString
            ]
        )
        attachFallbackLoadTask = Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            guard self.attachFallbackLoadGeneration == generation else { return }
            guard self.ownsBoundWebView(webView) else { return }
            guard self.shouldLoadFallbackOnAttach else {
                self.attachFallbackLoadTask = nil
                return
            }
            if let requestedURL = self.readerLoadRequestedURL,
               requestedURL.absoluteString != fallbackURL.absoluteString,
               self.readerLoadProvisionalStartedAt == nil,
               (self.readerLoadIssuedAt != nil || webView.isLoading) {
                readerLoadLog(
                    "webViewNavigator.attachFallbackSuppressed",
                    [
                        "reason": "requestInFlight",
                        "url": fallbackURL.absoluteString,
                        "requestURL": requestedURL.absoluteString,
                        "currentURL": webView.url?.absoluteString ?? "nil",
                        "elapsedSinceIssued": readerLoadElapsedString(since: self.readerLoadIssuedAt),
                        "isLoading": "\(webView.isLoading)"
                    ]
                )
                self.attachFallbackLoadTask = nil
                return
            }
            guard self.pendingRequest == nil, self.pendingHTML == nil, self.pendingDataLoad == nil else {
                readerLoadLog(
                    "webViewNavigator.attachFallbackSuppressed",
                    [
                        "reason": "pendingContentArrived",
                        "url": fallbackURL.absoluteString,
                        "pendingRequest": self.pendingRequest?.url?.absoluteString ?? "nil",
                        "hasPendingHTML": "\(self.pendingHTML != nil)",
                        "hasPendingDataLoad": "\(self.pendingDataLoad != nil)"
                    ]
                )
                self.attachFallbackLoadTask = nil
                return
            }
            // Do not let the ownership-reset fallback race a caller that is
            // using a detached WebView directly (for example, a test fixture
            // or an off-window staging view). The attachment callback will
            // schedule/flush the fallback once the view is actually mounted;
            // loading `about:blank` here would replace a direct load that has
            // already been issued on an unattached view.
            guard webView.window != nil || webView.superview != nil else {
                readerLoadLog(
                    "webViewNavigator.attachFallbackSuppressed",
                    [
                        "reason": "webViewNotAttached",
                        "url": fallbackURL.absoluteString
                    ]
                )
                self.attachFallbackLoadTask = nil
                return
            }
            readerLoadLog(
                "webViewNavigator.attachFallbackShown",
                [
                    "url": fallbackURL.absoluteString
                ]
            )
            (webView as? EnhancedWKWebView)?.clearStartupPreload()
            let navigation = webView.load(URLRequest(url: fallbackURL))
            beginPooledContentUnkeyedNavigation(
                webView,
                navigation: navigation
            )
            self.attachFallbackLoadTask = nil
        }
    }

    @MainActor
    private func schedulePendingRequestLoadRetry(
        request: URLRequest,
        webView: WKWebView,
        attempt: Int,
        generation: Int
    ) {
        let requestIdentity = pendingRequestIdentity
        pendingRequestLoadTask?.cancel()
        pendingRequestLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentAttempt = attempt
            var attemptedNativeLoad = false
            while currentAttempt <= 60 {
                // Poll briskly on the first few retries (e.g. immediately after
                // cancelling an in-flight `about:blank` load at startup) before
                // backing off to 100ms.
                let retryDelayNanoseconds: UInt64 = currentAttempt <= 3 ? 15_000_000 : 100_000_000
                try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                guard !Task.isCancelled else { return }
                guard self.pendingRequestLoadGeneration == generation,
                      self.pendingRequestIdentity == requestIdentity,
                      self.ownsBoundWebView(webView) else { return }
                if swiftUIWebViewDebugBuildEnabled
                    && (self.shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                    debugPrint(
                        "# READER navigator.flushPendingRequest.retry.begin",
                        [
                            "navigatorID": self.debugIdentifier ?? "nil",
                            "navigatorObjectID": self.debugObjectID,
                            "url": request.url?.absoluteString ?? "nil",
                            "attempt": currentAttempt
                        ] as [String : Any]
                    )
                }
                guard self.pendingRequest != nil, self.pendingRequestNavigation == nil else { return }
                if webView.window != nil && webView.superview != nil {
                    attemptedNativeLoad = true
                    if swiftUIWebViewDebugBuildEnabled
                        && (self.shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                        debugPrint(
                            "# READER navigator.flushPendingRequest.retry",
                            [
                                "navigatorID": self.debugIdentifier ?? "nil",
                                "navigatorObjectID": self.debugObjectID,
                                "url": request.url?.absoluteString ?? "nil",
                                "attempt": currentAttempt
                            ] as [String : Any]
                        )
                    }
                    self.pendingRequestIssuingGeneration = generation
                    let finished = self.startPendingRequestNavigation(
                        request, on: webView, generation: generation,
                        diagnosticsReason: "retry"
                    )
                    if self.pendingRequestIssuingGeneration == generation {
                        self.pendingRequestIssuingGeneration = nil
                    }
                    if finished {
                        if self.pendingRequestLoadGeneration == generation {
                            self.pendingRequestLoadTask = nil
                        }
                        return
                    }
                }
                currentAttempt += 1
            }
            if swiftUIWebViewDebugBuildEnabled
                && (self.shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                debugPrint(
                    "# READER navigator.flushPendingRequest.retry.exhausted",
                    [
                        "navigatorID": self.debugIdentifier ?? "nil",
                        "navigatorObjectID": self.debugObjectID,
                        "url": request.url?.absoluteString ?? "nil"
                    ] as [String : Any]
                )
            }
            guard !Task.isCancelled, self.pendingRequestLoadGeneration == generation,
                  self.pendingRequestIdentity == requestIdentity, self.ownsBoundWebView(webView),
                  self.pendingRequest != nil, self.pendingRequestNavigation == nil else { return }
            self.pendingRequestLoadTask = nil
            if attemptedNativeLoad, webView.window != nil, webView.superview != nil {
                self.pendingRequest = nil
                self.pendingRequestIdentity = UUID()
                // Reader's restore deadline can still retry this exact accepted request.
                self.retireIssuedNavigation(preservingRequestForRetry: true)
            }
        }
    }

    @MainActor
    private func stagePendingRequestThroughAboutBlank(
        _ request: URLRequest,
        on webView: WKWebView,
        diagnosticsReason: String
    ) {
        pendingRequest = request
        readerLoadLog(
            "webViewNavigator.customSchemeTransitionReset",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "reason": diagnosticsReason,
                "requestURL": request.url?.absoluteString ?? "nil"
            ]
        )
        let generation = pendingRequestLoadGeneration
        let requestIdentity = pendingRequestIdentity
        let issuedIdentity = issuedNavigationIdentity ?? recordIssuedNavigation(
            isPreparedData: false, destinationURL: request.url
        )
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView) else { return }
        webView.stopLoading()
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView) else { return }
        let navigation = webView.load(
            URLRequest(url: URL(string: "about:blank")!)
        )
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView) else {
            rememberDisplacedNavigation(navigation, in: webView)
            return
        }
        rememberIssuedNavigation(navigation, in: webView, isStaging: true)
        beginPooledContentUnkeyedNavigation(
            webView,
            navigation: navigation
        )
        schedulePendingRequestLoadRetry(
            request: request,
            webView: webView,
            attempt: 1,
            generation: pendingRequestLoadGeneration
        )
    }

    @MainActor
    private func issuePendingRequestLoad(_ request: URLRequest, on webView: WKWebView, restartIfSameURL: Bool, diagnosticsReason: String) {
        guard ownsBoundWebView(webView) else { return }
        // Keep the request until its concrete provisional-start receipt, but do
        // not issue it again while WebKit has accepted it or an attempt is active.
        guard pendingRequest != nil, pendingRequestNavigation == nil,
              pendingRequestNativeCallIdentity != pendingRequestIdentity,
              pendingRequestIssuingGeneration == nil,
              pendingRequestLoadTask == nil else { return }
        guard webView.window != nil, webView.superview != nil else {
            if swiftUIWebViewDebugBuildEnabled
                && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                debugPrint(
                    "# READER navigator.flushPendingRequest.deferredBeforeMutation",
                    [
                        "navigatorID": debugIdentifier ?? "nil",
                        "navigatorObjectID": debugObjectID,
                        "url": request.url?.absoluteString ?? "nil",
                        "reason": diagnosticsReason,
                        "windowAttached": webView.window != nil,
                        "superviewAttached": webView.superview != nil
                    ] as [String : Any]
                )
            }
            return
        }
        let generation = pendingRequestLoadGeneration
        pendingRequestIssuingGeneration = generation
        defer {
            if pendingRequestIssuingGeneration == generation {
                pendingRequestIssuingGeneration = nil
            }
        }
        logPreIssueLoadState(for: request, reason: "issuePendingRequestLoad:\(diagnosticsReason)")
        (webView as? EnhancedWKWebView)?.clearStartupPreload()
        if recoverFromStaleAboutBlankIfNeeded(
            for: request,
            on: webView,
            reason: "issuePendingRequestLoad:\(diagnosticsReason)"
        ) {
            return
        }
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView) else { return }
        if resetInFlightAboutBlankIfNeeded(
            for: request,
            on: webView,
            reason: "issuePendingRequestLoad:\(diagnosticsReason)"
        ) {
            return
        }
        if shouldResetThroughAboutBlankBeforeInternalReaderLoad(
            currentURL: webView.url,
            requestURL: request.url
        ) {
            stagePendingRequestThroughAboutBlank(
                request,
                on: webView,
                diagnosticsReason: diagnosticsReason
            )
            return
        }
        let disposition = PendingRequestLoadDisposition.resolve(
            requestURL: request.url,
            hasWindow: webView.window != nil,
            hasSuperview: webView.superview != nil,
            currentURL: webView.url,
            isLoading: webView.isLoading,
            restartIfSameURL: restartIfSameURL
        )
        if swiftUIWebViewDebugBuildEnabled
            && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
            debugPrint(
                "# READER navigator.flushPendingRequest.issue",
                [
                    "navigatorID": debugIdentifier ?? "nil",
                    "navigatorObjectID": debugObjectID,
                    "url": request.url?.absoluteString ?? "nil",
                    "webViewURL": webView.url?.absoluteString ?? "nil",
                    "webViewIsLoading": webView.isLoading,
                    "webViewEstimatedProgress": webView.estimatedProgress,
                    "restartIfSameURL": restartIfSameURL,
                    "disposition": String(describing: disposition),
                    "reason": diagnosticsReason
                ] as [String : Any]
            )
        }
        switch disposition {
        case .deferUntilAttached:
            if swiftUIWebViewDebugBuildEnabled
                && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                debugPrint(
                    "# READER navigator.flushPendingRequest.deferredUntilFullyAttached",
                    [
                        "navigatorID": debugIdentifier ?? "nil",
                        "navigatorObjectID": debugObjectID,
                        "url": request.url?.absoluteString ?? "nil",
                        "reason": diagnosticsReason,
                        "windowAttached": webView.window != nil,
                        "superviewAttached": webView.superview != nil
                ] as [String : Any]
            )
            }
            return
        case .skipAlreadyLoading, .loadFileURL, .loadRequest:
            // A new explicit same-URL intent still loads its complete request.
            if !startPendingRequestNavigation(
                request, on: webView, generation: generation,
                diagnosticsReason: diagnosticsReason
            ) {
                schedulePendingRequestLoadRetry(
                    request: request, webView: webView, attempt: 1,
                    generation: generation
                )
            }
        }
    }

    /// Returns false only when the current request received no native navigation
    /// and needs another bounded attempt. Synchronous native calls may reenter
    /// the navigator; an obsolete return must not claim a successor's request.
    @MainActor
    private func startPendingRequestNavigation(
        _ request: URLRequest, on webView: WKWebView, generation: Int,
        diagnosticsReason: String
    ) -> Bool {
        // The pending-load generation follows accepted request ownership. Native
        // policy acknowledgment may advance the separate resolver intent.
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView), pendingRequest != nil else { return true }
        let requestIdentity = pendingRequestIdentity
        let issuedIdentity = issuedNavigationIdentity ?? recordIssuedNavigation(
            isPreparedData: false, destinationURL: request.url
        )
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView) else { return true }
        markReaderLoadIssued(for: request, reason: "pendingRequest:\(diagnosticsReason)")
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView), pendingRequest != nil else { return true }
        beginPooledContentUnkeyedNavigation(webView)
        pendingRequestNativeCallIdentity = requestIdentity
        (webView as? EnhancedWKWebView)?.didIssueInitialNavigation = true
        let navigation: WKNavigation?
        if let url = request.url, url.isFileURL {
            navigation = webView.loadFileURL(
                url,
                allowingReadAccessTo: url
            )
        } else {
            navigation = webView.load(request)
        }
        if pendingRequestNativeCallIdentity == requestIdentity {
            pendingRequestNativeCallIdentity = nil
        }
        guard pendingRequestLoadGeneration == generation, pendingRequestIdentity == requestIdentity,
              isCurrent(issuedIdentity), ownsBoundWebView(webView), pendingRequest != nil else {
            rememberDisplacedNavigation(navigation, in: webView)
            // A native load may synchronously retire/rebind its host before its
            // optional navigation returns. Hold that same request out of attach
            // flushing until we know whether WebKit accepted it. Equal newer
            // explicit intents have another identity and remain untouched.
            if pendingRequestIdentity == requestIdentity, pendingRequest != nil {
                if navigation != nil {
                    pendingRequest = nil
                    pendingRequestIdentity = UUID()
                } else if let currentWebView = self.webView,
                          ownsBoundWebView(currentWebView) {
                    schedulePendingRequestLoadRetry(
                        request: request, webView: currentWebView, attempt: 1,
                        generation: pendingRequestLoadGeneration
                    )
                }
            }
            return true
        }
        // Nil leaves the exact request eligible for the existing bounded retry.
        guard let navigation else { return false }
        pendingRequestNavigation = navigation
        rememberIssuedNavigation(navigation, in: webView)
        beginPooledContentUnkeyedNavigation(webView, navigation: navigation)
        cancelPendingRequestLoadTask()
        return true
    }

    @MainActor
    func handleWindowAttachmentChanged(webView: WKWebView) {
        guard ownsBoundWebView(webView) else { return }
        let isAttached = webView.window != nil || webView.superview != nil
        let isReadyForRequest = webView.window != nil && webView.superview != nil
        if swiftUIWebViewDebugBuildEnabled
            && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
            debugPrint(
                "# READER navigator.windowAttachmentChanged",
                [
                    "navigatorID": debugIdentifier ?? "nil",
                    "navigatorObjectID": debugObjectID,
                    "isAttached": isAttached,
                    "isReadyForRequest": isReadyForRequest,
                    "pendingURL": pendingRequest?.url?.absoluteString ?? "nil",
                    "webViewURL": webView.url?.absoluteString ?? "nil"
                ] as [String : Any]
            )
        }
        // A superview-only WebView can still be in an off-window staging
        // hierarchy. Do not synchronously launch WebKit's content process for
        // that case: it can hold the main actor long enough to starve the
        // pending attach-fallback transaction. Prewarm once the view is
        // actually window-attached.
        if isReadyForRequest {
            scheduleContentProcessPrewarmIfNeeded(on: webView)
        }
        guard let request = pendingRequest else { return }
        if (webView as? EnhancedWKWebView)?.startupPreload != nil {
            switch adoptStartupPreloadIfPossible(for: request, on: webView) {
            case .adopted, .deferredUntilCoordinator:
                return
            case .notApplicable:
                break
            }
        }
        guard isReadyForRequest else { return }
        if swiftUIWebViewDebugBuildEnabled
            && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
            debugPrint(
                "# READER navigator.flushPendingRequest.attached",
                [
                    "navigatorID": debugIdentifier ?? "nil",
                    "navigatorObjectID": debugObjectID,
                    "url": request.url?.absoluteString ?? "nil"
                ] as [String : Any]
            )
        }
        guard webView.navigationDelegate != nil else {
            if swiftUIWebViewDebugBuildEnabled
                && (shouldLoadFallbackOnAttach || swiftUIWebViewPageTurnDiagnosticsEnabled) {
                debugPrint(
                    "# READER navigator.flushPendingRequest.deferredUntilDelegate",
                    [
                        "navigatorID": debugIdentifier ?? "nil",
                        "navigatorObjectID": debugObjectID,
                        "url": request.url?.absoluteString ?? "nil"
                    ] as [String : Any]
                )
            }
            return
        }
        issuePendingRequestLoad(request, on: webView, restartIfSameURL: true, diagnosticsReason: "windowAttachmentChanged")
    }
    
    @MainActor
    weak var webView: WKWebView? {
        didSet {
            // Initial attachment must preserve requests queued before a native
            // view exists. Detachment and replacement retire their old owner.
            if oldValue != nil, oldValue !== webView {
                advanceNavigationIntent()
                // Ownership retirement cannot make an accepted request eligible
                // for replay (in particular, a POST may already have side effects).
                // Keep only requests that WebKit has not yet accepted so they can
                // retry when a native host becomes available again.
                if pendingRequestNavigation != nil {
                    pendingRequest = nil
                    pendingRequestIdentity = UUID()
                }
                pendingRequestNavigation = nil
                cancelPendingRequestLoadTask()
                retireIssuedNavigation()
            }
            let shouldLogDiagnostics = swiftUIWebViewPageTurnDiagnosticsEnabled
            let nextHasAttachedWebView = webView != nil
            if hasAttachedWebView != nextHasAttachedWebView {
                // Preserve next-turn publication for SwiftUI, but derive the
                // value at execution time because the binding may change again.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let currentHasAttachedWebView = self.webView != nil
                    guard self.hasAttachedWebView != currentHasAttachedWebView else {
                        return
                    }
                    self.hasAttachedWebView = currentHasAttachedWebView
                }
            }
            if swiftUIWebViewDebugBuildEnabled && (shouldLogDiagnostics || !shouldLoadFallbackOnAttach) {
                debugPrint(
                    "# READER navigator.attach",
                    [
                        "navigatorID": debugIdentifier ?? "nil",
                        "navigatorObjectID": debugObjectID,
                        "hasAttachedWebView": webView != nil,
                        "hasPendingHTML": pendingHTML != nil,
                        "hasPendingRequest": pendingRequest != nil,
                        "hasPendingDataLoad": pendingDataLoad != nil
                    ] as [String : Any]
                )
            }
            if oldValue !== webView {
                cancelContentProcessPrewarm(reason: "webViewBindingChanged")
                contentProcessPrewarmIssuedAt = nil
                contentProcessPrewarmCompletedAt = nil
                contentProcessPrewarmWebViewID = nil
            }
            guard let webView else { return }
            if let request = pendingRequest {
                cancelAttachFallbackLoadTask(reason: "pendingRequestFlushedOnAttach")
                switch adoptStartupPreloadIfPossible(for: request, on: webView) {
                case .adopted, .deferredUntilCoordinator:
                    return
                case .notApplicable:
                    break
                }
                if swiftUIWebViewDebugBuildEnabled && (shouldLogDiagnostics || !shouldLoadFallbackOnAttach) {
                    debugPrint(
                        "# READER navigator.flushPendingRequest",
                        [
                            "navigatorID": debugIdentifier ?? "nil",
                            "navigatorObjectID": debugObjectID,
                            "url": request.url?.absoluteString ?? "nil"
                        ] as [String : Any]
                    )
                }
                if webView.window == nil || webView.superview == nil {
                    if swiftUIWebViewDebugBuildEnabled && (shouldLogDiagnostics || !shouldLoadFallbackOnAttach) {
                        debugPrint(
                            "# READER navigator.flushPendingRequest.deferred",
                            [
                                "navigatorID": debugIdentifier ?? "nil",
                                "navigatorObjectID": debugObjectID,
                                "url": request.url?.absoluteString ?? "nil",
                                "windowAttached": webView.window != nil,
                                "superviewAttached": webView.superview != nil
                            ] as [String : Any]
                        )
                    }
                    return
                }
                issuePendingRequestLoad(request, on: webView, restartIfSameURL: true, diagnosticsReason: "webViewDidSet.attached")
                return
            }
            if let pendingDataLoad {
                (webView as? EnhancedWKWebView)?.clearStartupPreload()
                clearPoolContentState(on: webView)
                cancelAttachFallbackLoadTask(reason: "pendingDataLoadFlushedOnAttach")
                if swiftUIWebViewDebugBuildEnabled && (shouldLogDiagnostics || !shouldLoadFallbackOnAttach) {
                    debugPrint(
                        "# READER navigator.flushPendingDataLoad",
                        [
                            "navigatorID": debugIdentifier ?? "nil",
                            "navigatorObjectID": debugObjectID,
                            "bytes": pendingDataLoad.data.count,
                            "mimeType": pendingDataLoad.mimeType,
                            "baseURL": pendingDataLoad.baseURL.absoluteString
                        ] as [String : Any]
                    )
                }
                let issuedIdentity = issuedNavigationIdentity
                let generation = pendingRequestLoadGeneration
                let navigation = webView.load(
                    pendingDataLoad.data,
                    mimeType: pendingDataLoad.mimeType,
                    characterEncodingName: pendingDataLoad.characterEncodingName,
                    baseURL: pendingDataLoad.baseURL
                )
                guard issuedNavigationIdentity == issuedIdentity,
                      pendingRequestLoadGeneration == generation, ownsBoundWebView(webView) else {
                    rememberDisplacedNavigation(navigation, in: webView)
                    return
                }
                rememberIssuedNavigation(navigation, in: webView)
                if navigation != nil {
#if DEBUG
                    if pendingDataLoad.mimeType.caseInsensitiveCompare("text/html") == .orderedSame {
                        recordUITestHTMLDispatch(baseURL: pendingDataLoad.baseURL, progressID: issuedNavigationProgressID)
                    }
#endif
                }
                beginPooledContentUnkeyedNavigation(
                    webView,
                    navigation: navigation
                )
                self.pendingDataLoad = nil
                return
            }
            if let pendingHTML {
                (webView as? EnhancedWKWebView)?.clearStartupPreload()
                if let pendingHTMLContentID,
                   let enhancedWebView = webView as? EnhancedWKWebView,
                   enhancedWebView.poolReadyContentID == pendingHTMLContentID {
                    self.pendingHTML = nil
                    self.pendingHTMLContentID = nil
                    retireIssuedNavigation()
                    return
                }
                cancelAttachFallbackLoadTask(reason: "pendingHTMLFlushedOnAttach")
                if swiftUIWebViewDebugBuildEnabled && (shouldLogDiagnostics || !shouldLoadFallbackOnAttach) {
                    debugPrint(
                        "# READER navigator.flushPendingHTML",
                        [
                            "navigatorID": debugIdentifier ?? "nil",
                            "navigatorObjectID": debugObjectID,
                            "htmlLength": pendingHTML.html.count,
                            "baseURL": pendingHTML.baseURL?.absoluteString ?? "nil"
                        ] as [String : Any]
                    )
                }
                let navigation = loadHTMLContent(
                    pendingHTML.html,
                    baseURL: pendingHTML.baseURL,
                    contentID: pendingHTMLContentID,
                    on: webView
                )
                progressNativeNavigation = navigation
                progressNavigationWebView = webView
                self.pendingHTML = nil
                pendingHTMLContentID = nil
                return
            }
            guard shouldLoadFallbackOnAttach else {
                return
            }
            scheduleAttachFallbackLoad(on: webView)
        }
    }

    @MainActor
    private static let emptyBackForwardList: WKBackForwardList = {
        WKWebView(frame: .zero, configuration: WKWebViewConfiguration()).backForwardList
    }()

    @MainActor
    public var backForwardList: WKBackForwardList {
        webView?.backForwardList ?? Self.emptyBackForwardList
    }
    
    @MainActor
    public func load(_ request: URLRequest) {
        _ = loadRequest(request)
    }

    @MainActor
    private func loadRequest(_ request: URLRequest) -> NavigationDispatchReceipt {
        let intent = advanceNavigationIntent()
        let identity = recordIssuedNavigation(isPreparedData: false, destinationURL: request.url)
        let receipt = NavigationDispatchReceipt(intent: intent, issuedNavigationIdentity: identity)
        latestRequestReceipt = receipt
        lastLoadedRequest = request
        lastLoadedHTML = nil
        lastLoadedDataLoad = nil
        supersedePendingLoads(attachFallbackReason: "explicitRequestLoad")
        pendingRequest = request
        let generation = pendingRequestLoadGeneration
        publishProgress()
        guard pendingRequestLoadGeneration == generation, isCurrent(identity) else { return receipt }
        beginReaderLoadTrace(for: request)
        guard pendingRequestLoadGeneration == generation, isCurrent(identity) else { return receipt }
        if let webView = webView {
            switch adoptStartupPreloadIfPossible(for: request, on: webView) {
            case .adopted, .deferredUntilCoordinator:
                return receipt
            case .notApplicable:
                break
            }
            clearPoolContentState(on: webView)
            guard pendingRequestLoadGeneration == generation, isCurrent(identity) else { return receipt }
            issuePendingRequestLoad(
                request, on: webView, restartIfSameURL: false,
                diagnosticsReason: "navigator.load"
            )
        }
        return receipt
    }

    private enum StartupPreloadAdoptionResult {
        case notApplicable
        case adopted
        case deferredUntilCoordinator
    }

    @MainActor
    private func adoptStartupPreloadIfPossible(
        for request: URLRequest,
        on webView: WKWebView
    ) -> StartupPreloadAdoptionResult {
        guard let enhanced = webView as? EnhancedWKWebView,
              let preload = enhanced.startupPreload else {
            return .notApplicable
        }
        if let requestURL = request.url,
           preload.url == requestURL,
           !preload.didFail {
            guard let coordinator = enhanced.navigationDelegate as? WebViewCoordinator else {
                return .deferredUntilCoordinator
            }
            guard let taken = enhanced.takeStartupPreload() else {
                return .notApplicable
            }
            if let preloadNavigation = taken.navigation {
                if issuedNavigationIdentity != nil {
                    rememberIssuedNavigation(preloadNavigation, in: enhanced)
                } else {
                    progressNativeNavigation = preloadNavigation
                    progressNavigationWebView = enhanced
                }
                beginPooledContentUnkeyedNavigation(
                    enhanced,
                    navigation: preloadNavigation
                )
            } else {
                rememberIssuedNavigation(nil, in: enhanced)
                beginPooledContentUnkeyedNavigation(enhanced)
            }
            enhanced.didIssueInitialNavigation = true
            cancelPendingRequestLoadTask()
            cancelAttachFallbackLoadTask()
            pendingRequest = nil
            pendingRequestNavigation = nil
            pendingRequestIdentity = UUID()
            if taken.didCommit {
                readerLoadCommittedAt = readerLoadCommittedAt ?? Date()
                readerLoadProvisionalStartedAt = readerLoadProvisionalStartedAt ?? readerLoadCommittedAt
            }
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) webview.startupPreload.consumed committed=\(taken.didCommit) finished=\(taken.didFinish)")
            }
#endif
            if taken.didCommit {
                coordinator.scheduleStartupPreloadReconciliation(
                    webView: enhanced,
                    navigation: taken.navigation,
                    didFinish: taken.didFinish,
                    expectedLoadGeneration: pendingRequestLoadGeneration
                )
            }
            if !taken.didFinish {
                startReaderLoadHeartbeatIfNeeded()
            }
            return .adopted
        }
        enhanced.clearStartupPreload()
        enhanced.stopLoading()
        return .notApplicable
    }
    
    @MainActor
    @discardableResult
    public func load(
        _ data: Data,
        mimeType: String,
        characterEncodingName: String,
        baseURL: URL,
        progressSourceID: UUID? = nil
    ) -> Bool {
        loadPreparedData(
            data,
            mimeType: mimeType,
            characterEncodingName: characterEncodingName,
            baseURL: baseURL,
            progressSourceID: progressSourceID
        ) != nil
    }

    /// Return the receipt for this dispatch only. A synchronous observer can
    /// replace the document during progress publication or a WebKit call.
    @MainActor
    public func loadPreparedData(
        _ data: Data,
        mimeType: String,
        characterEncodingName: String,
        baseURL: URL,
        progressSourceID: UUID? = nil
    ) -> IssuedNavigationIdentity? {
        // Eligibility is checked synchronously immediately before this data
        // load creates its new native intent. A retired same-URL source cannot
        // be reattached by a delayed render callback.
        if let progressSourceID, !canContinueReaderModeNavigation(from: progressSourceID) {
            return nil
        }
        // Only an explicitly linked render can continue a restore. An unrelated
        // data load at the same URL must retire the previous request.
        let continuedRequest = latestRequestReceipt.flatMap { receipt in
            receipt.issuedNavigationIdentity.matchesProgressID(progressSourceID) ? receipt : nil
        }
        advanceNavigationIntent()
        let issuedIdentity = recordIssuedNavigation(
            isPreparedData: true,
            destinationURL: baseURL,
            progressSourceID: progressSourceID
        )
        latestRequestReceipt = continuedRequest
        lastLoadedDataLoad = (data: data, mimeType: mimeType, characterEncodingName: characterEncodingName, baseURL: baseURL)
        lastLoadedRequest = nil
        lastLoadedHTML = nil
        supersedePendingLoads(attachFallbackReason: "explicitDataLoad")
        publishProgress()
        guard isCurrent(issuedIdentity) else { return nil }
        cancelReaderLoadHeartbeat(reason: "explicitDataLoad")
        cancelContentProcessPrewarm(reason: "explicitDataLoad")
        cancelPreProvisionalWarningTask()
        readerLoadTraceID = UUID()
        readerLoadRequestedAt = Date()
        readerLoadRequestedURL = baseURL
        readerLoadIssuedAt = readerLoadRequestedAt
        readerLoadDirectDataReturnedAt = nil
        readerLoadProvisionalStartedAt = nil
        readerLoadCommittedAt = nil
        syncActiveInternalReaderLoaderSignal()
        readerLoadLog(
            "webViewNavigator.dataLoadIssued",
            [
                "baseURL": baseURL.absoluteString,
                "bytes": "\(data.count)",
                "hasSuperview": "\(webView?.superview != nil)",
                "hasWindow": "\(webView?.window != nil)",
                "mimeType": mimeType
            ]
        )
        logCompetingOperationIfNeeded(
            "loadData",
            metadata: [
                "baseURL": baseURL.absoluteString,
                "bytes": "\(data.count)"
            ]
        )
        guard isCurrent(issuedIdentity) else { return nil }
        guard let webView else {
            pendingDataLoad = (data: data, mimeType: mimeType, characterEncodingName: characterEncodingName, baseURL: baseURL)
            return issuedIdentity
        }
        (webView as? EnhancedWKWebView)?.clearStartupPreload()
        clearPoolContentState(on: webView)
#if DEBUG
        debugPrint(
            "# READER navigator.load.data",
            "bytes=\(data.count)",
            "mimeType=\(mimeType)",
            "baseURL=\(baseURL.absoluteString)"
        )
#endif
        readerLoadLog(
            "webViewNavigator.dataLoadDirect",
            [
                "baseURL": baseURL.absoluteString,
                "bytes": "\(data.count)",
                "hasSuperview": "\(webView.superview != nil)",
                "hasWindow": "\(webView.window != nil)"
            ]
        )
        (webView as? EnhancedWKWebView)?.didIssueInitialNavigation = true
        let navigation = webView.load(
            data,
            mimeType: mimeType,
            characterEncodingName: characterEncodingName,
            baseURL: baseURL
        )
        guard isCurrent(issuedIdentity), ownsBoundWebView(webView) else {
            rememberDisplacedNavigation(navigation, in: webView)
            return nil
        }
        rememberIssuedNavigation(navigation, in: webView)
        guard navigation != nil else { return nil }
#if DEBUG
        if mimeType.caseInsensitiveCompare("text/html") == .orderedSame {
            recordUITestHTMLDispatch(baseURL: baseURL, progressID: issuedNavigationProgressID)
        }
#endif
        beginPooledContentUnkeyedNavigation(
            webView,
            navigation: navigation
        )
        readerLoadDirectDataReturnedAt = Date()
        readerLoadLog(
            "webViewNavigator.dataLoadReturned",
            [
                "baseURL": baseURL.absoluteString,
                "elapsedSinceDataLoadIssued": readerLoadElapsedString(since: readerLoadIssuedAt, now: readerLoadDirectDataReturnedAt ?? Date())
            ]
        )
        return issuedIdentity
    }

    @MainActor
    public func loadHTML(
        _ html: String,
        baseURL: URL? = nil,
        contentID: WebViewPoolContentID? = nil
    ) {
        advanceNavigationIntent()
        //                debugPrint("# WebViewNavigator.loadHTML(...)", html.prefix(100), baseURL)
        lastLoadedHTML = (html: html, baseURL: baseURL)
        lastLoadedRequest = nil
        lastLoadedDataLoad = nil
        supersedePendingLoads(attachFallbackReason: "explicitHTMLLoad")
        if let contentID,
           let enhancedWebView = webView as? EnhancedWKWebView,
           enhancedWebView.poolReadyContentID == contentID {
            enhancedWebView.clearStartupPreload()
            pendingHTML = nil
            pendingHTMLContentID = nil
            retireIssuedNavigation()
            return
        }
        beginUnkeyedNavigationProgress(destinationURL: baseURL)
        let progressID = progress.id
        publishProgress()
        guard progress.id == progressID else { return }
        cancelReaderLoadHeartbeat(reason: "explicitHTMLLoad")
        cancelContentProcessPrewarm(reason: "explicitHTMLLoad")
        cancelPreProvisionalWarningTask()
        readerLoadTraceID = UUID()
        readerLoadRequestedAt = Date()
        readerLoadRequestedURL = baseURL
        readerLoadIssuedAt = readerLoadRequestedAt
        readerLoadDirectDataReturnedAt = nil
        readerLoadProvisionalStartedAt = nil
        readerLoadCommittedAt = nil
        syncActiveInternalReaderLoaderSignal()
        readerLoadLog(
            "webViewNavigator.htmlLoadIssued",
            [
                "baseURL": baseURL?.absoluteString ?? "nil",
                "bytes": "\(html.utf8.count)",
                "hasSuperview": "\(webView?.superview != nil)",
                "hasWindow": "\(webView?.window != nil)"
            ]
        )
        logCompetingOperationIfNeeded(
            "loadHTML",
            metadata: [
                "baseURL": baseURL?.absoluteString ?? "nil",
                "bytes": "\(html.utf8.count)"
            ]
        )
        guard progress.id == progressID else { return }
        guard let webView else {
            pendingHTML = (html: html, baseURL: baseURL)
            pendingHTMLContentID = contentID
            return
        }
        let navigation = loadHTMLContent(
            html,
            baseURL: baseURL,
            contentID: contentID,
            on: webView
        )
        guard progress.id == progressID, ownsBoundWebView(webView) else { return }
        progressNativeNavigation = navigation
        progressNavigationWebView = webView
    }

    @MainActor
    @discardableResult
    private func loadHTMLContent(
        _ html: String,
        baseURL: URL?,
        contentID: WebViewPoolContentID?,
        on webView: WKWebView
    ) -> WKNavigation? {
        let enhancedWebView = webView as? EnhancedWKWebView
        enhancedWebView?.clearStartupPreload()
        enhancedWebView?.didIssueInitialNavigation = true
        let navigation = webView.loadHTMLString(html, baseURL: baseURL)
        if navigation != nil {
#if DEBUG
            recordUITestHTMLDispatch(baseURL: baseURL, progressID: issuedNavigationProgressID)
#endif
        }
        if let enhancedWebView, let navigation {
            if let contentID {
                enhancedWebView.beginKeyedNavigation(
                    contentID: contentID,
                    navigation: navigation
                )
            } else {
                enhancedWebView.beginUnkeyedNavigation(
                    navigation: navigation
                )
            }
        } else if contentID == nil {
            enhancedWebView?.beginUnkeyedNavigation()
        }
        return navigation
    }

    @MainActor
    private func clearPoolContentState(on webView: WKWebView) {
        beginPooledContentUnkeyedNavigation(webView)
    }
    
    @MainActor
    public func reload() {
        _ = reloadIssuedNavigation()
    }

    /// Only return the exact native reload still owned after WebKit callbacks.
    @MainActor
    @discardableResult
    public func reloadIssuedNavigation() -> IssuedNavigationIdentity? {
        advanceNavigationIntent()
        logCompetingOperationIfNeeded("reload", metadata: [:])
        guard let webView else { retireIssuedNavigation(); return nil }
        let navigation = performUnkeyedNavigation(
            on: webView,
            reason: "reload",
            destinationURL: webView.url,
            tracksIssuedNavigation: true
        ) {
            webView.reload()
        }
        guard let navigation, issuedNativeNavigation === navigation else { return nil }
        return issuedNavigationIdentity
    }

    @MainActor
    public func reloadLast() {
        if let lastLoadedHTML {
            loadHTML(lastLoadedHTML.html, baseURL: lastLoadedHTML.baseURL)
            return
        }
        if let lastLoadedDataLoad {
            load(
                lastLoadedDataLoad.data,
                mimeType: lastLoadedDataLoad.mimeType,
                characterEncodingName: lastLoadedDataLoad.characterEncodingName,
                baseURL: lastLoadedDataLoad.baseURL
            )
            return
        }
        if let lastLoadedRequest {
            load(lastLoadedRequest)
            return
        }
        reload()
    }

    @MainActor
    func prepareForReloadAfterReattach() {
        logCompetingOperationIfNeeded("prepareForReloadAfterReattach", metadata: [:])
        supersedePendingLoads()
        if let lastLoadedHTML {
            pendingHTML = lastLoadedHTML
        } else if let lastLoadedDataLoad {
            pendingDataLoad = lastLoadedDataLoad
        } else if let lastLoadedRequest {
            pendingRequest = lastLoadedRequest
        }
    }

    @MainActor
    public func reloadWithoutContentRules() {
        advanceNavigationIntent()
        logCompetingOperationIfNeeded("reloadWithoutContentRules", metadata: [:])
        guard let webView else { retireIssuedNavigation(); return }
        let navigation = performUnkeyedNavigation(
            on: webView,
            reason: "reloadWithoutContentRules",
            destinationURL: webView.url
        ) {
            webView.reload()
        }
        guard let navigation else { return }
        contentRulesBypassGate.register(
            WebViewContentRulesBypassOwner(
                webViewID: ObjectIdentifier(webView),
                navigationID: ObjectIdentifier(navigation)
            )
        )
    }

    @MainActor
    public func forceClearLoadingIndicators(reason: String, pageURL: URL? = nil) {
        forceClearLoadingIndicatorsHandler?(reason, pageURL)
    }

    @MainActor
    func consumeContentRulesBypass(
        for webView: WKWebView
    ) -> WebViewContentRulesBypassOwner? {
        contentRulesBypassGate.consumeNext(webViewID: ObjectIdentifier(webView))
    }

    @MainActor
    func peekContentRulesBypass(for webView: WKWebView) -> Bool {
        contentRulesBypassGate.isBypassing(webViewID: ObjectIdentifier(webView))
    }

    @MainActor
    func finishContentRulesBypass(
        for navigation: WKNavigation?,
        on webView: WKWebView
    ) -> Bool {
        guard let navigation else { return false }
        return finishContentRulesBypass(
            WebViewContentRulesBypassOwner(
                webViewID: ObjectIdentifier(webView),
                navigationID: ObjectIdentifier(navigation)
            )
        )
    }

    @MainActor
    func finishContentRulesBypass(_ owner: WebViewContentRulesBypassOwner) -> Bool {
        contentRulesBypassGate.finish(owner)
    }

    @MainActor
    func cancelContentRulesBypass(for webView: WKWebView?) -> Bool {
        guard let webView else { return false }
        return contentRulesBypassGate.cancelAll(webViewID: ObjectIdentifier(webView))
    }

    @MainActor
    public func go(_ item: WKBackForwardListItem) {
        advanceNavigationIntent()
        guard let webView else { retireIssuedNavigation(); return }
        performUnkeyedNavigation(on: webView, reason: "goToHistoryItem", destinationURL: item.url) {
            webView.go(to: item)
        }
    }

    @MainActor
    public func goBack() {
        advanceNavigationIntent()
        guard let webView else { retireIssuedNavigation(); return }
        performUnkeyedNavigation(
            on: webView,
            reason: "goBack",
            destinationURL: webView.backForwardList.backItem?.url
        ) {
            webView.goBack()
        }
    }

    @MainActor
    public func goForward() {
        advanceNavigationIntent()
        guard let webView else { retireIssuedNavigation(); return }
        performUnkeyedNavigation(
            on: webView,
            reason: "goForward",
            destinationURL: webView.backForwardList.forwardItem?.url
        ) {
            webView.goForward()
        }
    }

    @MainActor
    public func withAttachedWebView<T>(
        _ operation: (WKWebView) async throws -> T
    ) async rethrows -> T? {
        guard let webView else { return nil }
        return try await operation(webView)
    }

    @MainActor
    public func attachedWebViewHasReadyNavigationState() -> Bool {
        guard let webView else { return false }
        return webView.window != nil
            && webView.superview != nil
            && webView.navigationDelegate != nil
            && !webView.isLoading
    }

    public override init() {
        super.init()
    }
}

