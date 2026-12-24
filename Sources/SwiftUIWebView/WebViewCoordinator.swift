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

@MainActor
public class WebViewCoordinator: NSObject {
    private let webView: WebView
    
    var navigator: WebViewNavigator
    var scriptCaller: WebViewScriptCaller?
    internal private(set) var scriptCallerReplacementGeneration: UInt64 = 0
    private let scriptCallerBindingOwnerID = UUID()
    private weak var scriptCallerBoundWebView: WKWebView?
    private var documentCallbackGeneration: UInt64 = 0
    private var navigationPolicyGeneration: UInt64 = 0
    private var documentCallbackContextIsActive = false
    private let trustedUserActionAdmissions =
        WebViewTrustedUserActionAdmissionStore()
    // Existence of the displayed committed document is independent from its
    // temporarily suspended callback admission during provisional navigation.
    private var hasCommittedDocument = false
    private struct PendingStartupPreloadReconciliation {
        weak var webView: EnhancedWKWebView?
        let navigation: WKNavigation?
        let didFinish: Bool
        let expectedLoadGeneration: Int
    }
    private var pendingStartupPreloadReconciliation: PendingStartupPreloadReconciliation?
    private var pendingDocumentCallbackTasks = [UUID: WebViewPendingDocumentCallbackTask]()
    private var webViewBindingGeneration: UInt64 = 0
    private var paginationStateGeneration: UInt64 = 0
    private weak var registeredReturnWebView: EnhancedWKWebView?
    // A configured-pool replacement must not deallocate the pool that still owns
    // this mounted lease. Release the strong provenance only when the exact view
    // is returned or explicitly released.
    private var registeredReturnWebViewPool: WebViewPool?
    private var hasRegisteredReturnOwner = false
    var config: WebViewConfig
    var lifecycleConfig: WebViewLifecycleConfig = .default
    weak var webViewPool: WebViewPool?
    weak var lastUserScriptsContentController: WKUserContentController?
    var lastInstalledScriptsSignature: String?
    var compiledContentRules = [String: WKContentRuleList]()
    private var urlObservation: NSKeyValueObservation?
    private let urlPublicationReceiptSequencer = WebViewURLPublicationReceiptSequencer()
    private var latestURLPublicationReceiptSequence: UInt64 = 0
    private var estimatedProgressObservation: NSKeyValueObservation?
    private var isLoadingObservation: NSKeyValueObservation?
#if os(iOS)
    private var sampledPageTopColorObservation: WebViewStringKeyPathObserver<WKWebView, UIColor>?
#endif
    private var loadingProgressPublicationState = LoadingProgressPublicationState()
    private var lastProgressUpdateTime: CFTimeInterval = 0
    private var lastEmittedProgress: Double?
    private var pendingProgressUpdateTask: Task<Void, Never>?
    private var pendingPaginationApplyTask: Task<Void, Never>?
    private var pendingPaginationStateTask: Task<Void, Never>?
    private var pendingWebViewBindingTask: Task<Void, Never>?
    private var paginationApplyGeneration: UInt64 = 0
    private var pageStateExtractionGate = WebViewMutationGenerationGate()
    private weak var pendingWebViewBindingWebView: WKWebView?
    private weak var lastPaginationUpdateWebView: WKWebView?
    private var lastPaginationUpdateConfiguration: WebViewPaginationConfiguration?
    private var lastPaginationUpdateBoundsSize: CGSize?
    private let progressUpdateMinimumInterval: CFTimeInterval = 0.12
    private let progressUpdateMinimumDelta: Double = 0.01
#if os(iOS)
    private weak var webViewUnloadController: WebViewController?
    private var webViewUnloadControllerGeneration: UInt64?
    private var webViewUnloadGate = WebViewUnloadTransactionGate()
    private weak var snapshotHostController: WebViewController?
    weak var hostLayoutController: WebViewController?
    internal weak var scrollBottomObservedScrollView: UIScrollView?
    internal var navigationScrollSemanticsGeneration: UInt64 = 0
    internal var scrollCallbackGeneration: UInt64 = 0
    internal var scrollBottomContentSizeObservation: NSKeyValueObservation?
    internal var scrollBottomBoundsObservation: NSKeyValueObservation?
    internal var scrollBottomContentInsetObservation: NSKeyValueObservation?
    internal var lastPublishedScrollBottomState: Bool?
    /// Context and attempt identity travel together through layout completion.
    internal final class InitialScrollBottomPublication {
        enum RendererWaitState { case pending, completed, retired }

        let context: WebViewDocumentCallbackContext
        var rendererWaitState: RendererWaitState = .pending

        init(context: WebViewDocumentCallbackContext) {
            self.context = context
        }
    }
    internal var initialScrollBottomPublication: InitialScrollBottomPublication?
    private var awaitingSnapshotReload = false
    private var snapshotReloadCommitted = false
    private var snapshotReloadDocumentReady = false
    private var pendingSnapshotRestore = false
    weak var lastVisualConfigurationWebView: WKWebView?
    var lastVisualConfigurationColor: UIColor?
    var lastVisualConfigurationIsOpaque: Bool?
    var lastVisualConfigurationUsesSampledTopColor: Bool?
    var lastVisualConfigurationUsesReaderBackground: Bool?
    var lastVisualConfigurationDarkModeSetting: DarkModeSetting?
#elseif os(macOS)
    weak var hostNSView: WebViewHostNSView?
#endif
    
    // UIScrollViewDelegate
    internal enum NavigationScrollAxis: Equatable {
        case vertical
        case horizontal
    }
    internal var lastContentOffset: CGPoint = .zero
    internal var accumulatedScrollOffset: CGFloat = 0
    internal var navigationScrollAxis: NavigationScrollAxis = .vertical
    internal var horizontalForwardSign: CGFloat = 1
#if os(iOS)
    internal final class DeferredDownwardNavigationDrag {
        let startOffset: CGPoint
        let document: WebViewDocumentCallbackContext
        let navigation: WebViewNavigator.NavigationIntent
        var projectsShortOfBottom = false

        init(startOffset: CGPoint, document: WebViewDocumentCallbackContext, navigation: WebViewNavigator.NavigationIntent) {
            self.startOffset = startOffset
            self.document = document
            self.navigation = navigation
        }
    }
    internal var deferredDownwardNavigationDrag: DeferredDownwardNavigationDrag?
#endif
    public let paginationController = WebViewPaginationController()
    
    var onNavigationCommitted: ((WebViewState) -> Void)?
    var onNavigationFinished: ((WebViewState) -> Void)?
    var onNavigationFailed: ((WebViewState) -> Void)?
    var onNavigationFailedWithDisposition: ((WebViewState, WebViewNavigationFailureDisposition) -> Void)?
    var onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?
    var onURLChanged: ((WebViewState) -> Void)?
    var onNavigationAction: ((WKNavigationAction) async -> WKNavigationActionPolicy?)?
    var onScrollBottomStateChanged: (@MainActor (Bool) -> Void)?
    var shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)?
    var messageHandlers: WebViewMessageHandlers
    var messageHandlerNames: [String] {
        messageHandlers.handlers.keys.map { $0 }
    }
    var hideNavigationDueToScroll: Binding<Bool>
    internal var mirroredHideNavigationDueToScroll: Bool?
    internal var lastNativeHideNavigationSetAt: TimeInterval?
    internal var lastScrollHideNavigationMessageAt: TimeInterval?
    internal var currentHideNavigationDueToScroll: Bool {
        mirroredHideNavigationDueToScroll ?? hideNavigationDueToScroll.wrappedValue
    }
    internal func setHideNavigationDueToScroll(_ value: Bool, cause: String = "native") {
#if DEBUG
        let priorProbe = navigator.uiTestNavigationDragProbeText
        navigator.uiTestNavigationDragProbeText = "\(priorProbe);hideWrite=\(cause);value=\(value)"
#endif
        mirroredHideNavigationDueToScroll = value
        lastNativeHideNavigationSetAt = Date.timeIntervalSinceReferenceDate
        hideNavigationDueToScroll.wrappedValue = value
    }
    internal func syncHideNavigationDueToScrollFromHost(_ value: Bool) {
        if let mirroredHideNavigationDueToScroll,
           mirroredHideNavigationDueToScroll != value,
           let lastNativeHideNavigationSetAt,
           Date.timeIntervalSinceReferenceDate - lastNativeHideNavigationSetAt < 0.5 {
            return
        }
        mirroredHideNavigationDueToScroll = value
    }
    var textSelection: Binding<String?>

    @MainActor
    func registerReturnOwner(
        for webView: EnhancedWKWebView,
        pool: WebViewPool?
    ) {
        registeredReturnWebView = webView
        registeredReturnWebViewPool = pool
        hasRegisteredReturnOwner = true
    }

    @MainActor
    func returnPool(for webView: EnhancedWKWebView) -> WebViewPool? {
        if hasRegisteredReturnOwner {
            guard registeredReturnWebView === webView else { return nil }
            return registeredReturnWebViewPool
        }
        return webViewPool
    }

    @MainActor
    private func clearReturnOwner(for webView: EnhancedWKWebView) {
        guard hasRegisteredReturnOwner, registeredReturnWebView === webView else { return }
        registeredReturnWebView = nil
        registeredReturnWebViewPool = nil
        hasRegisteredReturnOwner = false
    }

    @MainActor
    func returnWebView(
        _ webView: EnhancedWKWebView,
        to expectedPool: WebViewPool,
        resetURL: URL?
    ) -> Bool {
        guard returnPool(for: webView) === expectedPool else { return false }
        clearReturnOwner(for: webView)
        expectedPool.enqueue(webView, resetURL: resetURL)
        return true
    }

    @MainActor
    func releaseUnpooledWebViewOwner(_ webView: EnhancedWKWebView) {
        clearReturnOwner(for: webView)
    }

#if os(iOS)
    private func logLookupPerf(_ message: @autoclosure () -> String) {
#if DEBUG
        let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
        print("# LOOKUPPERF", timestamp, message())
#endif
    }

    @MainActor
    func unloadWebViewIfNeeded(controller: WebViewController) {
        guard lifecycleConfig.autoUnloadOnDisappear else { return }
        guard !controller.isWebViewUnloaded else { return }

        let sourceWebView = controller.webView
        let controllerID = ObjectIdentifier(controller)
        let webViewID = ObjectIdentifier(sourceWebView)
        guard let pool = returnPool(for: sourceWebView) else { return }
        let poolID = ObjectIdentifier(pool)
        guard let unloadGeneration = webViewUnloadGate.begin(
            controllerID: controllerID,
            webViewID: webViewID,
            poolID: poolID
        ) else { return }
        webViewUnloadController = controller
        webViewUnloadControllerGeneration = unloadGeneration
        let snapshotCacheKey = lifecycleConfig.snapshotCacheKey
        let resetURL = lifecycleConfig.idleLoadURL

        Task { @MainActor [weak self, weak controller, weak pool, sourceWebView] in
            guard let self else { return }
            defer {
                _ = self.webViewUnloadGate.finish(
                    unloadGeneration,
                    controllerID: controllerID,
                    webViewID: webViewID,
                    poolID: poolID
                )
                if self.webViewUnloadControllerGeneration == unloadGeneration {
                    self.webViewUnloadController = nil
                    self.webViewUnloadControllerGeneration = nil
                }
            }
            guard let controller, let pool else { return }
            guard self.webViewUnloadGate.accepts(
                unloadGeneration,
                controllerID: controllerID,
                webViewID: webViewID,
                poolID: poolID
            ), controller.webView === sourceWebView,
               self.returnPool(for: sourceWebView) === pool,
               !controller.isWebViewUnloaded else {
                return
            }

            self.logLookupPerf("webview.unload.start url=\(sourceWebView.url?.absoluteString ?? "<nil>")")
            let metrics = controller.snapshotSizeMetrics(for: sourceWebView)
            self.logLookupPerf(
                "webview.unload.snapshot.prepare current=\(metrics.current) lastKnown=\(metrics.lastKnown) override=\(metrics.shouldOverride)"
            )
            let snapshot = await controller.captureSnapshot(
                of: sourceWebView,
                ownerMayRestore: { [weak self, weak controller, weak pool] in
                    guard let self, let controller, let pool else { return false }
                    return self.webViewUnloadGate.accepts(
                        unloadGeneration,
                        controllerID: controllerID,
                        webViewID: webViewID,
                        poolID: poolID
                    ) && controller.webView === sourceWebView
                        && self.returnPool(for: sourceWebView) === pool
                        && !controller.isWebViewUnloaded
                }
            )
            guard self.webViewUnloadGate.accepts(
                unloadGeneration,
                controllerID: controllerID,
                webViewID: webViewID,
                poolID: poolID
            ), controller.webView === sourceWebView,
               self.returnPool(for: sourceWebView) === pool,
               !controller.isWebViewUnloaded else {
                return
            }

            if let snapshot {
                let size = snapshot.size
                self.logLookupPerf("webview.unload.snapshot.captured size=\(size)")
                if size.width > 2, size.height > 2 {
                    controller.showSnapshotOverlay(snapshot, cacheKey: snapshotCacheKey)
                    self.logLookupPerf("webview.unload.snapshot.overlay.shown")
                    self.snapshotHostController = controller
                    if let snapshotCacheKey {
                        WebViewSnapshotCache.storeSnapshot(snapshot, height: size.height, for: snapshotCacheKey)
                        self.logLookupPerf(
                            "webview.unload.snapshot.cached widthBucket=\(snapshotCacheKey.widthBucket) htmlLength=\(snapshotCacheKey.htmlLength) height=\(size.height)"
                        )
                    }
                } else {
                    self.logLookupPerf("webview.unload.snapshot.skipped size=\(size)")
                }
            }
            self.tearDownBindingsForDetachedWebView(sourceWebView)
            controller.detachWebView()
            guard self.returnWebView(sourceWebView, to: pool, resetURL: resetURL) else {
                return
            }
            controller.isWebViewUnloaded = true
            self.logLookupPerf("webview.unload.enqueued")
        }
    }

    @MainActor
    func cancelPendingWebViewUnload() {
        webViewUnloadController?.cancelPendingSnapshotBoundsAdjustment()
        webViewUnloadController = nil
        webViewUnloadControllerGeneration = nil
        webViewUnloadGate.cancel()
    }

    @MainActor
    func prepareForReloadIfNeeded(controller: WebViewController) -> Bool {
        guard controller.isWebViewUnloaded else { return false }
        logLookupPerf("webview.reload.prepare")
        pendingSnapshotRestore = true
        snapshotReloadCommitted = false
        snapshotReloadDocumentReady = false
        applyCachedSnapshotIfAvailable(controller: controller)

        if controller.hasSnapshotOverlay {
            snapshotHostController = controller
            awaitingSnapshotReload = true
        } else {
            snapshotHostController = nil
            awaitingSnapshotReload = false
        }
        return true
    }

    @MainActor
    func mountedWebView(for controller: WebViewController) -> EnhancedWKWebView? {
        guard !controller.isWebViewUnloaded else { return nil }
        return controller.webView
    }

    @MainActor
    func discardSnapshotPresentation(for controller: WebViewController) {
        pendingSnapshotRestore = false
        awaitingSnapshotReload = false
        snapshotReloadCommitted = false
        snapshotReloadDocumentReady = false
        if snapshotHostController === controller {
            snapshotHostController = nil
        }
        controller.clearSnapshotOverlay()
    }

    @MainActor
    func discardSnapshotPresentationIfContentIdentityChanged(
        to snapshotCacheKey: WebViewSnapshotCacheKey?
    ) {
        guard lifecycleConfig.snapshotCacheKey != snapshotCacheKey,
              let snapshotHostController else {
            return
        }
        discardSnapshotPresentation(for: snapshotHostController)
    }

    @MainActor
    private func cancelSnapshotReload() {
        logLookupPerf("webview.reload.cancel")
        pendingSnapshotRestore = false
        awaitingSnapshotReload = false
        snapshotReloadCommitted = false
        snapshotReloadDocumentReady = false
        snapshotHostController?.clearSnapshotOverlay()
        snapshotHostController = nil
    }

    @MainActor
    private func maybeHideSnapshotOverlay() {
        guard awaitingSnapshotReload else { return }
        guard snapshotReloadCommitted, snapshotReloadDocumentReady else { return }
        logLookupPerf("webview.reload.snapshot.hide")
        snapshotHostController?.clearSnapshotOverlay()
        snapshotHostController = nil
        awaitingSnapshotReload = false
        snapshotReloadCommitted = false
        snapshotReloadDocumentReady = false
    }

    @MainActor
    func applyCachedSnapshotIfAvailable(controller: WebViewController) {
        guard pendingSnapshotRestore else { return }
        pendingSnapshotRestore = false

        // A freshly captured overlay is newer than any cache entry, but only for
        // the content identity it was captured from. A controller can remain
        // unloaded while SwiftUI changes the requested document/cache key.
        if controller.hasSnapshotOverlay {
            if controller.snapshotOverlayMatches(
                cacheKey: lifecycleConfig.snapshotCacheKey
            ) {
                snapshotHostController = controller
                awaitingSnapshotReload = true
                return
            }
            controller.clearSnapshotOverlay()
            if snapshotHostController === controller {
                snapshotHostController = nil
            }
        }

        guard let cacheKey = lifecycleConfig.snapshotCacheKey else { return }
        guard let entry = WebViewSnapshotCache.entry(for: cacheKey),
              let image = entry.image else { return }

        logLookupPerf(
            "webview.reload.snapshot.cacheHit widthBucket=\(cacheKey.widthBucket) htmlLength=\(cacheKey.htmlLength) height=\(entry.height.map { String(describing: $0) } ?? "nil")"
        )
        snapshotHostController = controller
        controller.showSnapshotOverlay(image, cacheKey: cacheKey)
        awaitingSnapshotReload = true
        snapshotReloadCommitted = false
        snapshotReloadDocumentReady = false
    }

    @MainActor
    func markSnapshotRestoreIfNeeded() {
        guard lifecycleConfig.autoUnloadOnDisappear else { return }
        pendingSnapshotRestore = true
    }
#endif
    
    init(
        webView: WebView,
        navigator: WebViewNavigator,
        scriptCaller: WebViewScriptCaller? = nil,
        config: WebViewConfig,
        messageHandlers: WebViewMessageHandlers,
        onNavigationCommitted: ((WebViewState) -> Void)?,
        onNavigationFinished: ((WebViewState) -> Void)?,
        onNavigationFailed: ((WebViewState) -> Void)?,
        onNavigationFailedWithDisposition: ((WebViewState, WebViewNavigationFailureDisposition) -> Void)?,
        onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?,
        onURLChanged: ((WebViewState) -> Void)? = nil,
        onNavigationAction: ((WKNavigationAction) async -> WKNavigationActionPolicy?)? = nil,
        onScrollBottomStateChanged: (@MainActor (Bool) -> Void)? = nil,
        shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)? = nil,
        hideNavigationDueToScroll: Binding<Bool>,
        textSelection: Binding<String?>
    ) {
        self.webView = webView
        self.navigator = navigator
        self.scriptCaller = scriptCaller
        self.config = config
        self.messageHandlers = messageHandlers
        self.onNavigationCommitted = onNavigationCommitted
        self.onNavigationFinished = onNavigationFinished
        self.onNavigationFailed = onNavigationFailed
        self.onNavigationFailedWithDisposition = onNavigationFailedWithDisposition
        self.onDocumentContextInvalidated = onDocumentContextInvalidated
        self.onURLChanged = onURLChanged
        self.onNavigationAction = onNavigationAction
        self.onScrollBottomStateChanged = onScrollBottomStateChanged
        self.shouldSuppressNativeDownwardNavigationHide = shouldSuppressNativeDownwardNavigationHide
        self.hideNavigationDueToScroll = hideNavigationDueToScroll
        self.mirroredHideNavigationDueToScroll = hideNavigationDueToScroll.wrappedValue
        self.textSelection = textSelection
        
        // TODO: Make about:blank history initialization optional via configuration.
        //        if  webView.state.backList.isEmpty && webView.state.forwardList.isEmpty && webView.state.pageURL.absoluteString == "about:blank" {
        //            Task { @MainActor in
        //                webView.action = .load(URLRequest(url: URL(string: "about:blank")!))
        //            }
        //        }
    }
    
    deinit {
        urlObservation?.invalidate()
    }

    @MainActor
    private func invalidatePageStateExtraction() {
        pageStateExtractionGate.invalidate()
    }

    @MainActor
    private func beginPageStateExtraction() -> UInt64 {
        pageStateExtractionGate.begin()
    }

    @MainActor
    private func isCurrentPageStateExtraction(
        _ generation: UInt64,
        from sourceWebView: WKWebView
    ) -> Bool {
        pageStateExtractionGate.accepts(generation)
            && ownsWebView(sourceWebView)
    }

    @MainActor
    private func ownsWebView(_ sourceWebView: WKWebView) -> Bool {
        navigator.ownsBoundWebView(sourceWebView)
    }

    @MainActor
    private func ownsOrIsBindingWebView(_ sourceWebView: WKWebView) -> Bool {
        ownsWebView(sourceWebView) || pendingWebViewBindingWebView === sourceWebView
    }

    @MainActor
    private var hasPendingWebViewReplacement: Bool {
        guard let pendingWebViewBindingWebView,
              let currentWebView = navigator.webView else {
            return false
        }
        return pendingWebViewBindingWebView !== currentWebView
    }

    @MainActor
    func captureDocumentCallbackContext(
        for sourceWebView: WKWebView
    ) -> WebViewDocumentCallbackContext? {
        guard documentCallbackContextIsActive,
              !hasPendingWebViewReplacement,
              ownsWebView(sourceWebView) else {
            return nil
        }
        return WebViewDocumentCallbackContext(
            webViewID: ObjectIdentifier(sourceWebView),
            generation: documentCallbackGeneration
        )
    }

    @MainActor
    func ownsDocumentCallbackContext(_ context: WebViewDocumentCallbackContext) -> Bool {
        guard documentCallbackContextIsActive,
              documentCallbackGeneration == context.generation,
              !hasPendingWebViewReplacement,
              let sourceWebView = navigator.webView else {
            return false
        }
        return ObjectIdentifier(sourceWebView) == context.webViewID
    }

    @MainActor
    private func invalidateDocumentCallbackContext() {
#if os(iOS)
        deferredDownwardNavigationDrag = nil
        navigationScrollSemanticsGeneration &+= 1
        if navigator.navigationScrollGesture?.coordinator === self {
            navigator.navigationScrollGesture = nil
        }
#endif
        navigationScrollAxis = .vertical
        horizontalForwardSign = 1
        urlPublicationReceiptSequencer.invalidate()
        scriptCaller?.invalidateJavaScriptBindingCommitFence(
            ownedBy: scriptCallerBindingOwnerID
        )
        documentCallbackGeneration &+= 1
        documentCallbackContextIsActive = false
        trustedUserActionAdmissions.invalidateAll()
        cancelPendingWebViewDocumentCallbackTasks(&pendingDocumentCallbackTasks)
    }

    @MainActor
    private func activateDocumentCallbackContext(for sourceWebView: WKWebView) {
        guard ownsWebView(sourceWebView) else { return }
        scriptCaller?.invalidateJavaScriptBindingCommitFence(
            ownedBy: scriptCallerBindingOwnerID
        )
        documentCallbackGeneration &+= 1
        documentCallbackContextIsActive = true
        urlPublicationReceiptSequencer.configure(webViewID: ObjectIdentifier(sourceWebView),
            binding: javaScriptBindingToken(for: sourceWebView), url: sourceWebView.url)
        trustedUserActionAdmissions.invalidateAll()
    }

    @MainActor
    private func scheduleDocumentMessageHandler(
        _ handler: @Sendable @escaping (WebViewMessage) async -> Void,
        message: WebViewMessage,
        context: WebViewDocumentCallbackContext,
        receiptEvidence: WebViewMessageReceiptEvidence,
        cancellationHandler: (@MainActor @Sendable (WebViewMessage) -> Void)?
    ) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            // Ensure the task is registered before it can finish and remove itself.
            await Task.yield()
            guard let self,
                  !Task.isCancelled,
                  self.ownsDocumentCallbackContext(context) else {
                self?.pendingDocumentCallbackTasks.removeValue(forKey: taskID)
                return
            }
            await WebViewMessageReceiptContext.$evidence.withValue(receiptEvidence) {
                await handler(message)
            }
            self.pendingDocumentCallbackTasks.removeValue(forKey: taskID)
        }
        pendingDocumentCallbackTasks[taskID] = WebViewPendingDocumentCallbackTask(
            task: task,
            cancellationHandler: cancellationHandler.map { handler in
                { @MainActor in handler(message) }
            }
        )
    }

    @MainActor
    private func publishNavigationFailure(
        _ state: WebViewState,
        disposition: WebViewNavigationFailureDisposition,
        isCurrent: @MainActor () -> Bool
    ) {
        guard isCurrent() else { return }
        onNavigationFailedWithDisposition?(state, disposition)
        guard isCurrent() else { return }
        onNavigationFailed?(state)
    }

    /// State Bindings and application callbacks may synchronously replace the
    /// source, document, or caller. Retain the native receipt's existing owner
    /// through those publication boundaries, including inactive error contexts.
    @MainActor
    internal func navigationCallbackFence(for sourceWebView: WKWebView) -> @MainActor () -> Bool {
        let generation = documentCallbackGeneration
        let binding = javaScriptBindingToken(for: sourceWebView)
        let callerGeneration = scriptCallerReplacementGeneration
        // This fence lives only inside one synchronous delegate callback.
        // Retain both participants until publication settles; ownership and
        // generation checks still reject reentrant replacement. There is no
        // stored closure/cycle, and no weak-storage load during native reentry.
        return {
            self.ownsWebView(sourceWebView)
                && self.documentCallbackGeneration == generation
                && self.scriptCallerReplacementGeneration == callerGeneration
                && self.javaScriptBindingToken(for: sourceWebView) == binding
        }
    }

    @MainActor
    internal func admitsScriptMessage(
        from sourceWebView: WKWebView?,
        userContentController: WKUserContentController
    ) -> Bool {
        guard let sourceWebView else { return false }
        return ownsWebView(sourceWebView)
            && sourceWebView.configuration.userContentController === userContentController
            && (sourceWebView as? EnhancedWKWebView)?.persistedMessageHandlerOwner === self
    }

    @MainActor
    internal func appliedContentRules(for sourceWebView: WKWebView) -> String? {
        guard let sourceWebView = sourceWebView as? EnhancedWKWebView else {
            return nil
        }
        return normalizedWebViewContentRules(
            sourceWebView.persistedAppliedContentRules
        )
    }

    @MainActor
    internal func needsContentRulesApplication(
        _ requestedContentRules: String?,
        for sourceWebView: WKWebView
    ) -> Bool {
        let normalizedRequestedContentRules = normalizedWebViewContentRules(
            requestedContentRules
        )
        if let sourceWebView = sourceWebView as? EnhancedWKWebView,
           let applicationOwner = sourceWebView.persistedContentRulesApplicationOwner {
            guard applicationOwner === self else { return true }
            if let pendingContentRules = sourceWebView.persistedPendingContentRules {
                return pendingContentRules != normalizedRequestedContentRules
            }
        }
        return appliedContentRules(for: sourceWebView)
            != normalizedRequestedContentRules
    }

    @MainActor
    internal func recordAppliedContentRules(
        _ contentRules: String?,
        for sourceWebView: WKWebView
    ) {
        guard let sourceWebView = sourceWebView as? EnhancedWKWebView else {
            return
        }
        sourceWebView.persistedAppliedContentRules = normalizedWebViewContentRules(
            contentRules
        )
    }

    @MainActor
    internal func applyConfiguredContentRulesIfNeeded(on sourceWebView: WKWebView) {
        guard needsContentRulesApplication(
            config.contentRules,
            for: sourceWebView
        ) else { return }
        webView.refreshContentRules(
            webView: sourceWebView,
            coordinator: self,
            contentRules: config.contentRules
        )
    }

    @MainActor
    internal func reconcileMessageHandlers(
        on sourceWebView: EnhancedWKWebView,
        requiredHandlers: Set<String>,
        environmentHandlerNames: OrderedSet<String>
    ) {
        let userContentController = sourceWebView.configuration.userContentController
        var registeredHandlers = sourceWebView.persistedMessageHandlerNames

        if sourceWebView.persistedMessageHandlerOwner !== self {
            for messageHandlerName in registeredHandlers {
                userContentController.removeScriptMessageHandler(forName: messageHandlerName)
                userContentController.removeScriptMessageHandler(
                    forName: messageHandlerName,
                    contentWorld: .page
                )
                userContentController.removeScriptMessageHandler(
                    forName: messageHandlerName,
                    contentWorld: WebViewTrustedUserActionBroker.world
                )
            }
            registeredHandlers.removeAll()
        } else if sourceWebView.persistedEnvironmentMessageHandlerNames == environmentHandlerNames,
                  registeredHandlers == requiredHandlers {
            return
        }

        for messageHandlerName in requiredHandlers.subtracting(registeredHandlers) {
            // A pooled WebView may still contain a handler installed by an older coordinator.
            userContentController.removeScriptMessageHandler(forName: messageHandlerName)
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: .page
            )
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: WebViewTrustedUserActionBroker.world
            )
            let contentWorld = messageHandlerName
                == WebViewTrustedUserActionBroker.handlerName
                ? WebViewTrustedUserActionBroker.world
                : .page
            userContentController.add(
                self,
                contentWorld: contentWorld,
                name: messageHandlerName
            )
        }

        for messageHandlerName in registeredHandlers.subtracting(requiredHandlers) {
            userContentController.removeScriptMessageHandler(forName: messageHandlerName)
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: .page
            )
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: WebViewTrustedUserActionBroker.world
            )
        }

        sourceWebView.persistedMessageHandlerNames = requiredHandlers
        sourceWebView.persistedEnvironmentMessageHandlerNames = environmentHandlerNames
        sourceWebView.persistedMessageHandlerOwner = self
    }

    @MainActor
    private func cancelPendingPaginationStateUpdate() {
        paginationStateGeneration &+= 1
        pendingPaginationStateTask?.cancel()
        pendingPaginationStateTask = nil
    }

    @MainActor
    private func cancelPendingWebViewBinding(ownedBy webView: WKWebView? = nil) {
        if let webView, pendingWebViewBindingWebView !== webView {
            return
        }
        let cancelledPendingWebView = pendingWebViewBindingWebView
        webViewBindingGeneration &+= 1
        pendingWebViewBindingTask?.cancel()
        pendingWebViewBindingTask = nil
        pendingWebViewBindingWebView = nil
        if let cancelledPendingWebView,
           navigator.webView !== cancelledPendingWebView {
            cancelContentRulesApplication(ownedBy: cancelledPendingWebView)
        }
    }

    @MainActor
    func beginContentRulesApplication(
        for webView: WKWebView,
        pendingContentRules: String? = nil
    ) -> UInt64? {
        guard ownsOrIsBindingWebView(webView),
              let webView = webView as? EnhancedWKWebView else {
            return nil
        }
        let normalizedPendingContentRules = normalizedWebViewContentRules(
            pendingContentRules
        )
        if let normalizedPendingContentRules,
           webView.persistedContentRulesApplicationOwner === self,
           webView.persistedPendingContentRules == normalizedPendingContentRules {
            return nil
        }
        webView.persistedContentRulesApplicationGeneration &+= 1
        webView.persistedContentRulesApplicationOwner = self
        webView.persistedPendingContentRules = normalizedPendingContentRules
        return webView.persistedContentRulesApplicationGeneration
    }

    @MainActor
    func acceptsContentRulesApplication(
        _ generation: UInt64,
        for webView: WKWebView
    ) -> Bool {
        guard ownsOrIsBindingWebView(webView),
              let webView = webView as? EnhancedWKWebView else {
            return false
        }
        return generation != 0
            && webView.persistedContentRulesApplicationOwner === self
            && webView.persistedContentRulesApplicationGeneration == generation
    }

    @MainActor
    func finishContentRulesApplication(
        _ generation: UInt64,
        for webView: WKWebView
    ) {
        guard acceptsContentRulesApplication(generation, for: webView),
              let webView = webView as? EnhancedWKWebView else {
            return
        }
        webView.persistedPendingContentRules = nil
        webView.persistedContentRulesApplicationOwner = nil
    }

    @MainActor
    private func invalidateContentRulesApplication(
        on webView: EnhancedWKWebView
    ) {
        webView.persistedContentRulesApplicationGeneration &+= 1
        webView.persistedPendingContentRules = nil
        webView.persistedContentRulesApplicationOwner = nil
    }

    @MainActor
    private func cancelContentRulesApplication(ownedBy webView: WKWebView?) {
        guard let webView = webView as? EnhancedWKWebView,
              webView.persistedContentRulesApplicationOwner === self else {
            return
        }
        invalidateContentRulesApplication(on: webView)
    }

    @MainActor
    private func invalidateForeignContentRulesApplication(
        on webView: WKWebView
    ) {
        guard let webView = webView as? EnhancedWKWebView,
              let owner = webView.persistedContentRulesApplicationOwner,
              owner !== self else {
            return
        }
        invalidateContentRulesApplication(on: webView)
    }

#if os(iOS)
    @MainActor
    internal func canPublishScrollBottomState(for webView: WKWebView) -> Bool {
        // Only a fresh host may publish before its first navigation callback.
        // A terminal or detached document must wait for a successor commit.
        guard hasCommittedDocument else { return documentCallbackGeneration == 0 }
        guard let context = captureDocumentCallbackContext(for: webView),
              let publication = initialScrollBottomPublication else { return false }
        return publication.context == context && publication.rendererWaitState == .completed
    }
#endif

    @MainActor
    private func invalidateWebViewObservations() {
        urlObservation?.invalidate()
        urlObservation = nil
        estimatedProgressObservation?.invalidate()
        estimatedProgressObservation = nil
        isLoadingObservation?.invalidate()
        isLoadingObservation = nil
#if os(iOS)
        sampledPageTopColorObservation?.invalidate()
        sampledPageTopColorObservation = nil
        scrollBottomContentSizeObservation?.invalidate()
        scrollBottomContentSizeObservation = nil
        scrollBottomBoundsObservation?.invalidate()
        scrollBottomBoundsObservation = nil
        scrollBottomContentInsetObservation?.invalidate()
        scrollBottomContentInsetObservation = nil
        scrollBottomObservedScrollView = nil
        lastPublishedScrollBottomState = nil
        initialScrollBottomPublication = nil
#endif
        pendingProgressUpdateTask?.cancel()
        pendingProgressUpdateTask = nil
        loadingProgressPublicationState.clear()
        pendingPaginationApplyTask?.cancel()
        pendingPaginationApplyTask = nil
        paginationApplyGeneration &+= 1
        lastPaginationUpdateWebView = nil
        lastPaginationUpdateConfiguration = nil
        lastPaginationUpdateBoundsSize = nil
        cancelPendingPaginationStateUpdate()
        lastEmittedProgress = nil
        lastProgressUpdateTime = 0
    }

    @MainActor
    private func clearScriptCallerBinding() {
        urlPublicationReceiptSequencer.invalidate()
        scriptCaller?.clearBinding(ownedBy: scriptCallerBindingOwnerID)
        scriptCallerBoundWebView = nil
    }

    @MainActor
    func updateScriptCaller(_ newScriptCaller: WebViewScriptCaller?) {
        guard scriptCaller !== newScriptCaller else { return }
        scriptCallerReplacementGeneration &+= 1
        clearScriptCallerBinding()
        scriptCaller = newScriptCaller
    }

    @MainActor
    func hasScriptCallerBinding(for webView: WKWebView) -> Bool {
        guard scriptCallerBoundWebView === webView else { return false }
        return scriptCaller?.isBindingOwned(by: scriptCallerBindingOwnerID) == true
    }

    /// Returns a receipt-time token only when the script message came from the
    /// exact WebView currently owned by this coordinator's caller binding.
    @MainActor
    func javaScriptBindingToken(
        for sourceWebView: WKWebView?
    ) -> WebViewScriptCaller.JavaScriptBindingToken? {
        guard let sourceWebView,
              scriptCallerBoundWebView === sourceWebView,
              let scriptCaller,
              scriptCaller.isBindingOwned(by: scriptCallerBindingOwnerID) else {
            return nil
        }
        return scriptCaller.currentJavaScriptBindingToken
    }

    @MainActor
    func installScriptCallerBinding(
        for webView: WKWebView,
        asyncCaller: @escaping WebViewScriptCaller.AsyncCaller,
        unsafeCaller: WebViewScriptCaller.UnsafeCaller?,
        snapshotCapture: WebViewScriptCaller.SnapshotCapture?,
        coordinateOriginInWindow: @escaping WebViewScriptCaller.CoordinateOriginInWindow = { nil }
    ) {
        guard let scriptCaller else { return }
        let fencedSnapshotCapture: WebViewScriptCaller.SnapshotCapture?
        if let snapshotCapture {
            fencedSnapshotCapture = { @MainActor [weak self, weak webView] request in
                try Task.checkCancellation()
                guard let self, let webView,
                      let context = self.captureDocumentCallbackContext(for: webView) else {
                    throw CancellationError()
                }
                let snapshot = try await snapshotCapture(request)
                try Task.checkCancellation()
                guard self.ownsDocumentCallbackContext(context) else {
                    throw CancellationError()
                }
                return snapshot
            }
        } else {
            fencedSnapshotCapture = nil
        }
        scriptCaller.installBinding(
            ownedBy: scriptCallerBindingOwnerID,
            asyncCaller: asyncCaller,
            unsafeCaller: unsafeCaller,
            snapshotCapture: fencedSnapshotCapture,
            coordinateOriginInWindow: coordinateOriginInWindow,
            documentGenerationProvider: { @MainActor [weak self] in
                self?.documentCallbackGeneration
            },
            httpCookieCapture: { @MainActor [weak self, weak webView] in
                try Task.checkCancellation()
                guard let self, let webView,
                      let context = self.captureDocumentCallbackContext(for: webView) else {
                    throw CancellationError()
                }
                let cookies = await withCheckedContinuation { continuation in
                    webView.configuration.websiteDataStore.httpCookieStore
                        .getAllCookies { continuation.resume(returning: $0) }
                }
                try Task.checkCancellation()
                guard self.ownsDocumentCallbackContext(context) else {
                    throw CancellationError()
                }
                return cookies
            },
            trustedUserActionAdmissionIssuer: {
                [weak self, weak webView] action, count, frameInfo in
                guard let self, let webView, let frameInfo,
                      self.messageHandlers
                        .trustedUserActionHandlerNames
                        .contains(action),
                      let context = self.captureDocumentCallbackContext(
                        for: webView
                      ) else {
                    return []
                }
                return self.trustedUserActionAdmissions.admitNativeBatch(
                    action: action,
                    count: count,
                    document: .init(
                        webViewID: context.webViewID,
                        generation: context.generation
                    ),
                    frameInfo: frameInfo
                )
            },
            trustedUserActionAdmissionRevoker: { [weak self] ids in
                self?.trustedUserActionAdmissions.revoke(ids)
            }
        )
        scriptCallerBoundWebView = webView
        urlPublicationReceiptSequencer.configure(webViewID: ObjectIdentifier(webView),
            binding: javaScriptBindingToken(for: webView), url: webView.url)
    }

    @MainActor
    func removeTrackedMessageHandlers(from webView: WKWebView) {
        guard let webView = webView as? EnhancedWKWebView,
              webView.persistedMessageHandlerOwner === self else { return }
        let userContentController = webView.configuration.userContentController
        for messageHandlerName in webView.persistedMessageHandlerNames {
            userContentController.removeScriptMessageHandler(forName: messageHandlerName)
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: .page
            )
            userContentController.removeScriptMessageHandler(
                forName: messageHandlerName,
                contentWorld: WebViewTrustedUserActionBroker.world
            )
        }
        webView.persistedMessageHandlerNames.removeAll()
        webView.persistedEnvironmentMessageHandlerNames = nil
        webView.persistedMessageHandlerOwner = nil
    }

    @MainActor
    private func removeWindowAttachmentCallbackIfOwned(from webView: WKWebView?) {
        guard let webView = webView as? EnhancedWKWebView,
              webView.persistedWindowAttachmentCallbackOwner === self else {
            return
        }
        webView.onDidMoveToWindow = nil
        webView.persistedWindowAttachmentCallbackOwner = nil
    }

    @MainActor
    private func installWindowAttachmentCallback(on webView: WKWebView) {
        guard let webView = webView as? EnhancedWKWebView else { return }
        webView.persistedWindowAttachmentCallbackOwner = self
        webView.onDidMoveToWindow = { [weak self, weak webView] _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self,
                      let webView,
                      webView.persistedWindowAttachmentCallbackOwner === self,
                      self.navigator.ownsBoundWebView(webView) else {
                    return
                }
                self.navigator.handleWindowAttachmentChanged(webView: webView)
            }
        }
    }

    @MainActor
    func tearDownBindingsForDetachedWebView(_ webView: WKWebView) {
        let ownsWebView = navigator.ownsBoundWebView(webView)
        let ownsPendingBinding = pendingWebViewBindingWebView === webView
        let ownsScriptBinding = scriptCallerBoundWebView === webView
        let userContentController = webView.configuration.userContentController
        let ownsMessageHandlers = (webView as? EnhancedWKWebView)?
            .persistedMessageHandlerOwner === self
        let ownsUserScripts = lastUserScriptsContentController === userContentController
        let ownsAttachmentCallback = (webView as? EnhancedWKWebView)?
            .persistedWindowAttachmentCallbackOwner === self

        if webView.navigationDelegate === self {
            webView.navigationDelegate = nil
        }
        if webView.uiDelegate === self {
            webView.uiDelegate = nil
        }
#if os(iOS)
        if webView.scrollView.delegate === self {
            webView.scrollView.delegate = nil
        }
#endif
        if ownsAttachmentCallback {
            removeWindowAttachmentCallbackIfOwned(from: webView)
        }
        if ownsMessageHandlers {
            removeTrackedMessageHandlers(from: webView)
        }
        if ownsUserScripts {
            lastUserScriptsContentController = nil
            lastInstalledScriptsSignature = nil
        }
        if ownsScriptBinding {
            clearScriptCallerBinding()
        }
        if ownsPendingBinding {
            cancelPendingWebViewBinding(ownedBy: webView)
        }
        cancelContentRulesApplication(ownedBy: webView)
        guard ownsWebView else { return }

        invalidatePageStateExtraction()
        invalidateDocumentCallbackContext()
        hasCommittedDocument = false
        scriptCaller?.removeAllMultiTargetFrames()
        onDocumentContextInvalidated?(self.webView.state, .webViewDetached)
        navigator.releaseWebViewIfOwned(webView, reason: "coordinatorDetached")
        invalidateWebViewObservations()
        schedulePaginationStateUpdate(paginationController.detach())
    }

    @MainActor
    @discardableResult
    func schedulePaginationStateUpdate(_ paginationState: WebViewPaginationState) -> UInt64 {
        cancelPendingPaginationStateUpdate()
        paginationStateGeneration &+= 1
        let generation = paginationStateGeneration
        pendingPaginationStateTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            _ = self.completeScheduledPaginationStateUpdate(
                paginationState,
                generation: generation
            )
        }
        return generation
    }

    @discardableResult
    func completeScheduledPaginationStateUpdate(
        _ paginationState: WebViewPaginationState,
        generation: UInt64
    ) -> Bool {
        guard generation == paginationStateGeneration else { return false }
        var newState = webView.state
        newState.paginationState = paginationState.applying(navigator.paginationStateEnrichment)
        if newState != webView.state {
            webView.state = newState
        }
        if generation == paginationStateGeneration {
            pendingPaginationStateTask = nil
        }
        return true
    }

    @MainActor
    @discardableResult
    func scheduleWebViewBinding(_ webView: WKWebView, paginationReason: String) -> UInt64 {
        cancelPendingWebViewBinding()
        webViewBindingGeneration &+= 1
        let generation = webViewBindingGeneration
        pendingWebViewBindingWebView = webView
        pendingWebViewBindingTask = Task { @MainActor [weak self, weak webView] in
            await Task.yield()
            guard let self, let webView, !Task.isCancelled else { return }
            _ = self.completeScheduledWebViewBinding(
                webView,
                generation: generation,
                paginationReason: paginationReason
            )
        }
        // An initial WebView has no committed owner yet, so it may be claimed
        // synchronously for the first configuration pass. Replacements stay
        // pending until the scheduled generation commits; otherwise a pending
        // WebView could receive messages or tear down the current WebView's
        // registrations before its binding has actually won ownership.
        if !ownsWebView(webView), navigator.webView == nil {
            setWebView(webView)
        }
        applyPaginationConfigurationIfNeeded(reason: paginationReason)
        return generation
    }

    @discardableResult
    func completeScheduledWebViewBinding(
        _ webView: WKWebView,
        generation: UInt64,
        paginationReason: String
    ) -> Bool {
        guard generation == webViewBindingGeneration,
              pendingWebViewBindingWebView === webView else {
            return false
        }
        if !ownsWebView(webView) {
            setWebView(webView)
        }
        applyPaginationConfigurationIfNeeded(reason: paginationReason)
        pendingWebViewBindingTask = nil
        pendingWebViewBindingWebView = nil
        return true
    }

    @MainActor
    func schedulePaginationConfigurationApply(reason: String, for webView: WKWebView) {
        let mountedHostIdentifier = paginationController.currentState().mountedHostIdentifier
        let targetHostIdentifier = WebViewPaginationController.hostIdentifier(for: webView)
        guard mountedHostIdentifier == targetHostIdentifier else { return }
        let boundsSize = webView.bounds.size
        guard lastPaginationUpdateWebView !== webView
                || lastPaginationUpdateConfiguration != config.paginationConfiguration
                || lastPaginationUpdateBoundsSize != boundsSize else {
            return
        }
        lastPaginationUpdateWebView = webView
        lastPaginationUpdateConfiguration = config.paginationConfiguration
        lastPaginationUpdateBoundsSize = boundsSize

        pendingPaginationApplyTask?.cancel()
        paginationApplyGeneration &+= 1
        let generation = paginationApplyGeneration
        pendingPaginationApplyTask = Task { @MainActor [weak self, weak webView] in
            await Task.yield()
            guard let self,
                  let webView,
                  !Task.isCancelled,
                  self.paginationApplyGeneration == generation else {
                return
            }
            let currentMountedHostIdentifier = self.paginationController.currentState().mountedHostIdentifier
            let currentTargetHostIdentifier = WebViewPaginationController.hostIdentifier(for: webView)
            guard currentMountedHostIdentifier == currentTargetHostIdentifier else {
                if self.paginationApplyGeneration == generation {
                    self.pendingPaginationApplyTask = nil
                }
                return
            }
            self.applyPaginationConfigurationIfNeeded(reason: reason)
            if self.paginationApplyGeneration == generation {
                self.pendingPaginationApplyTask = nil
            }
        }
    }

    @MainActor
    func setWebView(_ webView: WKWebView) {
        let previousWebView = navigator.webView
        invalidateForeignContentRulesApplication(on: webView)
        if previousWebView !== webView {
            if previousWebView != nil {
                invalidateDocumentCallbackContext()
                hasCommittedDocument = false
                scriptCaller?.removeAllMultiTargetFrames()
                onDocumentContextInvalidated?(self.webView.state, .webViewDetached)
            }
            _ = navigator.cancelContentRulesBypass(for: previousWebView)
#if os(iOS)
            cancelPendingWebViewUnload()
#endif
            invalidatePageStateExtraction()
            cancelContentRulesApplication(ownedBy: previousWebView)
            removeWindowAttachmentCallbackIfOwned(from: previousWebView)
        }
        if let pendingWebViewBindingWebView,
           pendingWebViewBindingWebView !== webView {
            cancelPendingWebViewBinding()
        }

        invalidateWebViewObservations()
        navigator.claimWebView(webView)
        installWindowAttachmentCallback(on: webView)
        schedulePaginationStateUpdate(paginationController.attach(webView: webView))
        navigator.handleWindowAttachmentChanged(webView: webView)

        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, change in
            guard let self,
                  let maybeNewURL = change.newValue,
                  let newURL = maybeNewURL else {
                return
            }
            let receipt = self.urlPublicationReceiptSequencer.observe(newURL, from: ObjectIdentifier(webView))
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                self.handleObservedURLChange(
                    newURL,
                    from: webView,
                    receiptSequence: receipt.sequence,
                    nativeTransition: receipt.intent
                )
            }
        }

        estimatedProgressObservation = webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] webView, change in
            guard let self else { return }
            guard change.newValue != nil else { return }
            Task { @MainActor [weak self, weak webView] in
                guard let self,
                      let webView,
                      self.ownsWebView(webView) else {
                    return
                }
                guard !self.navigator.hasPendingInternalReaderLoadBeforeProvisionalStart else { return }
                // KVO notifications can be queued behind a same-view retry.
                // Read the mounted WebView after the actor hop so an old
                // notification cannot publish its stale high-water sample.
                self.updateLoadingProgress(
                    isLoading: webView.isLoading,
                    estimatedProgress: webView.estimatedProgress
                )
            }
        }

        isLoadingObservation = webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] webView, change in
            guard let self else { return }
            guard change.newValue != nil else { return }
            Task { @MainActor [weak self, weak webView] in
                guard let self,
                      let webView,
                      self.ownsWebView(webView) else {
                    return
                }
                guard !self.navigator.hasPendingInternalReaderLoadBeforeProvisionalStart else { return }
                // Sample both properties together for the current navigation;
                // the captured KVO value may belong to a retired request.
                self.updateLoadingProgress(
                    isLoading: webView.isLoading,
                    estimatedProgress: webView.estimatedProgress
                )
            }
        }

#if os(iOS)
        if config.usesSampledPageTopColorForUnderPageBackground,
           manabiCanUseSampledPageTopColorBackground() {
            sampledPageTopColorObservation = WebViewStringKeyPathObserver(
                object: webView,
                keyPath: "_sampl\("edPageTopC")olor"
            ) { [weak self, weak webView] observedColor in
                Task { @MainActor [weak self, weak webView] in
                    guard let self,
                          let webView,
                          self.ownsWebView(webView) else {
                        return
                    }
                    if #available(iOS 15.0, *) {
                        self.applySampledPageTopColorChange(
                            webView: webView,
                            observedColor: observedColor
                        )
                    }
                }
            }
        }
        installScrollBottomStateObservations(for: webView.scrollView)
#endif
    }

#if os(iOS)
    @MainActor
    private func beginSampledPageTopColorNavigation(_ webView: WKWebView) {
        webView.applyUnderPageFallbackBackgroundColor(config: config)
    }

    @available(iOS 15.0, *)
    @MainActor
    private func applySampledPageTopColorChange(webView: WKWebView, observedColor: UIColor?) {
        guard observedColor != nil else {
            webView.applyUnderPageFallbackBackgroundColor(config: config)
            return
        }

        webView.applyUnderPageBackgroundColor(config: config, allowSampledPageTopColor: true)
        if let resolvedUnderPageColor = webView.resolvedUnderPageBackgroundColor(
            config: config,
            allowSampledPageTopColor: true
        ) {
            webView.scrollView.backgroundColor = resolvedUnderPageColor
        }
        webView.applyConfiguredBackgroundForReaderDocumentIfNeeded(
            config: config,
            reason: "sampledPageTopColor.changed"
        )
    }
#endif

    @MainActor
    func applyPaginationConfigurationIfNeeded(reason: String) {
        do {
            let paginationState = try paginationController.apply(config.paginationConfiguration, reason: reason)
            schedulePaginationStateUpdate(paginationState)
        } catch {
            webViewPaginationDebugLog(
                "apply.error",
                [
                    "reason": reason,
                    "error": error.localizedDescription,
                    "host": paginationController.currentState().mountedHostIdentifier ?? "nil"
                ]
            )
        }
    }

    internal nonisolated static func shouldPublishObservedURL(
        _ observedURL: URL?,
        currentWebViewURL: URL?,
        publishedURL: URL?,
        isProvisionallyNavigating: Bool = false,
        hasHistoryStateChange: Bool = false
    ) -> Bool {
        guard !isProvisionallyNavigating,
              let observedURL,
              observedURL == currentWebViewURL else {
            return false
        }
        return observedURL != publishedURL || hasHistoryStateChange
    }

    @MainActor
    internal func handleObservedURLChange(
        _ newURL: URL,
        from sourceWebView: WKWebView,
        receiptSequence: UInt64,
        forceHistoryStatePublication: Bool = false,
        nativeTransition: WebViewURLTransitionIntent? = nil
    ) {
        // A page-reported URL is only a notification hint. Check the native
        // source before it can advance or revoke transition provenance.
        guard ownsWebView(sourceWebView), sourceWebView.url == newURL else { return }
        let transition = nativeTransition
            ?? urlPublicationReceiptSequencer.observe(newURL, from: ObjectIdentifier(sourceWebView)).intent
        guard transition?.isCurrent != false else { return }
        let currentState = webView.state
        let transitionChanged = transition?.representsURLChange == true
            && transition?.id != currentState.urlTransitionIntent?.id
        let backList = sourceWebView.backForwardList.backList
        let forwardList = sourceWebView.backForwardList.forwardList
        let hasHistoryStateChange = forceHistoryStatePublication
            || currentState.canGoBack != sourceWebView.canGoBack
            || currentState.canGoForward != sourceWebView.canGoForward
            || currentState.backList != backList
            || currentState.forwardList != forwardList
            || transitionChanged
        guard ownsWebView(sourceWebView),
              receiptSequence > latestURLPublicationReceiptSequence,
              Self.shouldPublishObservedURL(
                  newURL,
                  currentWebViewURL: sourceWebView.url,
                  publishedURL: webView.state.pageURL,
                  isProvisionallyNavigating: webView.state.isProvisionallyNavigating,
                  hasHistoryStateChange: hasHistoryStateChange
              ) else {
            return
        }
        latestURLPublicationReceiptSequence = receiptSequence
        let resolvedIsLoading = currentState.isLoading || sourceWebView.isLoading
        guard currentState.pageURL != newURL
                || currentState.isLoading != resolvedIsLoading
                || currentState.canGoBack != sourceWebView.canGoBack
                || currentState.canGoForward != sourceWebView.canGoForward
                || currentState.backList != backList
                || currentState.forwardList != forwardList
                || forceHistoryStatePublication || transitionChanged else {
            return
        }

        if currentState.pageURL != newURL || transitionChanged || forceHistoryStatePublication {
            // A same-document history entry can replace metadata even when it
            // returns to the extraction's URL, or keeps that URL unchanged.
            // Retire the earlier snapshot at the accepted native publication;
            // URL equality alone cannot distinguish those successor states.
            invalidatePageStateExtraction()
        }
        _ = setLoading(
            resolvedIsLoading,
            pageURL: newURL,
            canGoBack: sourceWebView.canGoBack,
            canGoForward: sourceWebView.canGoForward,
            backList: backList,
            forwardList: forwardList,
            // Baseline/fragment-only publication updates browser chrome but
            // cannot manufacture a new native content selection handoff.
            urlTransitionIntent: transition?.representsURLChange == true ? transition : nil
        )
    }

    @MainActor
    func refreshPaginationReadback(reason: String) {
        do {
            let paginationState = try paginationController.refreshReadback(reason: reason)
            schedulePaginationStateUpdate(paginationState)
        } catch {
            webViewPaginationDebugLog(
                "readback.error",
                [
                    "reason": reason,
                    "error": error.localizedDescription,
                    "host": paginationController.currentState().mountedHostIdentifier ?? "nil"
                ]
            )
        }
    }

    @discardableResult func setLoading(
        _ isLoading: Bool,
        pageURL: URL? = nil,
        isProvisionallyNavigating: Bool? = nil,
        committedNavigationProgressID: UUID? = nil,
        canGoBack: Bool? = nil,
        canGoForward: Bool? = nil,
        backList: [WKBackForwardListItem]? = nil,
        forwardList: [WKBackForwardListItem]? = nil,
        urlTransitionIntent: WebViewURLTransitionIntent? = nil,
        error: Error? = nil
    ) -> WebViewState {
        let publicationSource = navigator.webView
        let publicationBinding = publicationSource.flatMap { javaScriptBindingToken(for: $0) }
        let publicationDocumentGeneration = documentCallbackGeneration
        let publicationCallerGeneration = scriptCallerReplacementGeneration
        var newState = webView.state
        newState.isLoading = isLoading
        newState.committedNavigationProgressID = committedNavigationProgressID
        var pageURLChanged = false
        if let pageURL {
            if pageURL != webView.state.pageURL {
                pageURLChanged = true
            }
            newState.pageURL = pageURL
        }
        if let isProvisionallyNavigating {
            newState.isProvisionallyNavigating = isProvisionallyNavigating
        }
        if let canGoBack {
            newState.canGoBack = canGoBack
        }
        if let canGoForward {
            newState.canGoForward = canGoForward
        }
        if let backList {
            newState.backList = backList
        }
        if let forwardList {
            newState.forwardList = forwardList
        }
        if let error {
            newState.error = error
        }
        if pageURLChanged {
            newState.mainFrameHTTPStatusCode = nil
        }
        let transitionChanged = urlTransitionIntent?.representsURLChange == true
            && newState.urlTransitionIntent?.id != urlTransitionIntent?.id
        if pageURLChanged || urlTransitionIntent != nil {
            newState.urlTransitionIntent = urlTransitionIntent
        }
        //        debugPrint("# new state:", newState, "old:", webView.state)
        webView.state = newState
        // A Binding setter can synchronously replace document ownership or state.
        guard navigator.webView === publicationSource,
              publicationSource.flatMap({ javaScriptBindingToken(for: $0) }) == publicationBinding,
              documentCallbackGeneration == publicationDocumentGeneration,
              scriptCallerReplacementGeneration == publicationCallerGeneration,
              webView.state == newState,
              urlTransitionIntent?.isCurrent != false else { return newState }

        if pageURLChanged || transitionChanged {
            onURLChanged?(newState)
        }

        guard navigator.webView === publicationSource,
              publicationSource.flatMap({ javaScriptBindingToken(for: $0) }) == publicationBinding,
              documentCallbackGeneration == publicationDocumentGeneration,
              scriptCallerReplacementGeneration == publicationCallerGeneration,
              webView.state == newState,
              urlTransitionIntent?.isCurrent != false else { return newState }
        updateLoadingProgress(isLoading: isLoading, estimatedProgress: navigator.webView?.estimatedProgress)

        return newState
    }

    @MainActor
    private func updateLoadingProgress(isLoading: Bool?, estimatedProgress: Double?) {
        let update = loadingProgressPublicationState.update(
            isLoading: isLoading,
            estimatedProgress: estimatedProgress
        )
        let progress = update.progress
        let now = CFAbsoluteTimeGetCurrent()

        let shouldEmitImmediately: Bool
        if progress == nil || lastEmittedProgress == nil {
            shouldEmitImmediately = true
        } else if let lastEmittedProgress, progress ?? 0 < lastEmittedProgress {
            shouldEmitImmediately = true
        } else if let lastEmittedProgress, abs((progress ?? 0) - lastEmittedProgress) >= progressUpdateMinimumDelta {
            shouldEmitImmediately = true
        } else {
            let elapsed = now - lastProgressUpdateTime
            shouldEmitImmediately = elapsed >= progressUpdateMinimumInterval
        }

        if shouldEmitImmediately {
            emitLoadingProgress(progress, now: now)
        } else {
            scheduleLoadingProgressUpdate(now: now, generation: update.generation)
        }
    }

    @MainActor
    private func scheduleLoadingProgressUpdate(now: CFTimeInterval, generation: UInt) {
        pendingProgressUpdateTask?.cancel()
        let elapsed = now - lastProgressUpdateTime
        let delay = max(0, progressUpdateMinimumInterval - elapsed)
        guard delay > 0 else {
            if case .publish(let progress) = loadingProgressPublicationState.resolve(generation: generation) {
                emitLoadingProgress(progress, now: CFAbsoluteTimeGetCurrent())
            }
            return
        }

        let progressID = navigator.issuedNavigationProgressID
        let callbackGeneration = documentCallbackGeneration
        pendingProgressUpdateTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self,
                  self.documentCallbackGeneration == callbackGeneration,
                  self.navigator.issuedNavigationProgressID == progressID,
                  !self.navigator.hasPendingInternalReaderLoadBeforeProvisionalStart else { return }
            switch self.loadingProgressPublicationState.resolve(generation: generation) {
            case .stale:
                return
            case .publish(let progress):
                self.emitLoadingProgress(progress, now: CFAbsoluteTimeGetCurrent())
            }
        }
    }

    @MainActor
    private func emitLoadingProgress(_ progress: Double?, now: CFTimeInterval) {
        pendingProgressUpdateTask?.cancel()
        pendingProgressUpdateTask = nil

        guard webView.state.loadingProgress != progress else { return }

        lastProgressUpdateTime = now
        lastEmittedProgress = progress

        var newState = webView.state
        newState.loadingProgress = progress
        webView.state = newState
    }

    @MainActor
    func forceClearLoadingIndicators(reason: String, pageURL: URL?) {
        let effectivePageURL = pageURL ?? navigator.webView?.url ?? webView.state.pageURL
        let hadLoadingState = webView.state.isLoading
            || webView.state.loadingProgress != nil
            || loadingProgressPublicationState.isLoading
        guard hadLoadingState else { return }

        pendingProgressUpdateTask?.cancel()
        pendingProgressUpdateTask = nil
        loadingProgressPublicationState.clear()
        lastEmittedProgress = nil

        var newState = webView.state
        newState.isLoading = false
        newState.isProvisionallyNavigating = false
        newState.loadingProgress = nil
        if newState.pageURL.absoluteString == "about:blank" {
            newState.pageURL = effectivePageURL
        }
        webView.state = newState
    }
}

extension WebViewCoordinator: WKScriptMessageHandler {
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let sourceWebView = message.webView,
              admitsScriptMessage(
                from: sourceWebView,
                userContentController: userContentController
              ) else { return }

        if message.name == WebViewTrustedUserActionBroker.handlerName {
            guard let body = message.body as? [String: Any],
                  let action = body["action"] as? String,
                  message.frameInfo.isMainFrame,
                  messageHandlers.trustedUserActionHandlerNames
                    .contains(action),
                  let context = captureDocumentCallbackContext(
                    for: sourceWebView
                  ) else {
                return
            }
            let scope = body["scope"] as? String
            _ = trustedUserActionAdmissions.admit(
                action: action,
                scope: scope,
                document: .init(
                    webViewID: context.webViewID,
                    generation: context.generation
                ),
                frameInfo: message.frameInfo
            )
            return
        }

        if message.name == "swiftUIWebViewBackgroundStatus", let hasBackground = message.body as? Bool {
            webView.drawsBackground = !hasBackground
            return
        }
        if message.name == "ebookSlideController" {
            guard message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any],
                  let enhancedWebView = sourceWebView as? EnhancedWKWebView else { return }
#if os(iOS)
            hostLayoutController?.handleEBookSlideControllerMessage(body, from: enhancedWebView)
#elseif os(macOS)
            hostNSView?.handleEBookSlideControllerMessage(body, from: enhancedWebView)
#endif
            return
        }
        if message.name == "swiftUIWebViewLocationChanged" {
            guard let urlString = message.body as? String,
                  let newURL = URL(string: urlString), newURL == sourceWebView.url else { return }
            let receipt = urlPublicationReceiptSequencer.observe(newURL, from: ObjectIdentifier(sourceWebView))
            handleObservedURLChange(
                newURL,
                from: sourceWebView,
                receiptSequence: receipt.sequence,
                forceHistoryStatePublication: true,
                nativeTransition: receipt.intent
            )
            return
        } else if message.name == "swiftUIWebViewImageUpdated" {
            guard let body = message.body as? [String: Any],
                  let imageURLRaw = body["imageURL"] as? String,
                  let urlRaw = body["url"] as? String,
                  let url = URL(string: urlRaw),
                  let imageURL = URL(string: imageURLRaw),
                  url == webView.state.pageURL else { return }
            var newState = webView.state
            newState.pageImageURL = imageURL
            webView.state = newState
        } else if message.name == "swiftUIWebViewPageIconUpdated" {
            guard let body = message.body as? [String: Any],
                  let imageURLRaw = body["pageIconURL"] as? String,
                  let urlRaw = body["url"] as? String,
                  let url = URL(string: urlRaw),
                  let imageURL = URL(string: imageURLRaw),
                  url == webView.state.pageURL else { return }
            var newState = webView.state
            newState.pageIconURL = imageURL
            webView.state = newState
        } else if message.name == "swiftUIWebViewUnhandledTap" {
            let hasActiveLookup = navigator.nativeLookupHitTesting.activeLookupElementID?() != nil
            let navigationPayload = message.body as? [String: Any]
            let requestedHideNavigation = navigationPayload?["hideNavigationDueToScroll"] as? Bool
            let isNavigationStateMessage = requestedHideNavigation != nil
#if os(iOS)
            if !isNavigationStateMessage,
               hostLayoutController?.shouldSuppressUnhandledTapForSlideInteraction == true {
                return
            }
            if requestedHideNavigation == true,
               navigationPayload?["reason"] as? String == "documentScrollDown",
               navigationPayload?["inputType"] as? String == "touch",
               shouldSuppressNativeDownwardNavigationHide?() == true {
                return
            }
#elseif os(macOS)
            if !isNavigationStateMessage,
               hostNSView?.shouldSuppressUnhandledTapForSlideInteraction == true {
                return
            }
#endif
            if isNavigationStateMessage {
                lastScrollHideNavigationMessageAt = Date.timeIntervalSinceReferenceDate
            }
            if let requestedHideNavigation,
               requestedHideNavigation == currentHideNavigationDueToScroll {
                return
            }
            if navigator.nativeLookupHitTesting.shouldSuppressUnhandledTapForNativeLookup, !isNavigationStateMessage {
                return
            }
            if !isNavigationStateMessage,
               let body = message.body as? [String: Any],
               let targetClosestSegment = body["targetClosestSegment"] as? String,
               !targetClosestSegment.isEmpty {
                return
            }
            if hasActiveLookup, !isNavigationStateMessage {
                navigator.nativeLookupHitTesting.closeActiveLookupFromBlankTap()
                return
            }
#if DEBUG
            let body = message.body as? [String: Any]
            let currentHideNavigation = currentHideNavigationDueToScroll
            debugPrint(
                "# TABBAR webUnhandledTapHideNav",
                "current=\(currentHideNavigation)",
                "next=\(!currentHideNavigation)",
                "frame=\(body?["frame"] ?? "nil")",
                "targetTag=\(body?["targetTag"] ?? "nil")",
                "targetClosestSegment=\(body?["targetClosestSegment"] ?? "nil")"
            )
#endif
            if let body = message.body as? [String: Any],
               let requestedHideNavigation = body["hideNavigationDueToScroll"] as? Bool {
                let reason = body["reason"] as? String ?? "unspecified"
                let inputType = body["inputType"] as? String ?? "unspecified"
                withAnimation(.easeOut(duration: 0.18)) {
                    setHideNavigationDueToScroll(requestedHideNavigation, cause: "message:\(reason):\(inputType)")
                }
            } else {
                if let lastScrollHideNavigationMessageAt,
                   Date.timeIntervalSinceReferenceDate - lastScrollHideNavigationMessageAt < 0.7 {
                    return
                }
                let nextHideNavigation = !currentHideNavigationDueToScroll
                withAnimation(.easeOut(duration: 0.18)) {
                    setHideNavigationDueToScroll(nextHideNavigation, cause: "blank-tap")
                }
            }
            return
        } else if message.name == "swiftUIWebViewTextSelection" {
            guard let body = message.body as? [String: String], let text = body["text"] else {
                return
            }
            textSelection.wrappedValue = text
        } else if message.name == "swiftUIWebViewPaginationReadback" {
            guard let body = message.body as? [String: Any] else { return }
            let refreshedState = try? paginationController.refreshReadback(reason: "runtime-pagination-readback")
            let spreadSequence = webViewPaginationSpreadSequence(from: body["spreadSequence"])
            let paginationState = paginationController.updateRuntimeSpreadSequence(
                spreadSequence,
                reason: "runtime-pagination-readback"
            ) ?? refreshedState
            if let paginationState {
                schedulePaginationStateUpdate(paginationState)
            }
            return
        }
        /* else if message.name == "swiftUIWebViewIsWarm" {
         if !webView.isWarm, let onWarm = webView.onWarm {
         Task { @MainActor in
         webView.isWarm = true
         await onWarm()
         }
         }
         return
         }*/
        
        // Keep handler ownership and raw native inputs from this receipt even
        // if an application provider synchronously reenters configuration.
        let receiptHandlers = messageHandlers
        let receiptName = message.name
        let receiptFrame = message.frameInfo
        let receiptBody = message.body
        guard let messageHandler = receiptHandlers.handlers[receiptName],
              let documentContext = captureDocumentCallbackContext(
                for: sourceWebView
              ) else {
            return
        }
        // Receipt order is native arrival order, independent of provider
        // reentry, trusted-action deferral, and eventual handler scheduling.
        // Consumers use this sequence to reject stale publications, so reserve
        // it before app callbacks can deliver a newer message synchronously.
        let receiptSequence = WebViewMessageReceiptSequencer.reserve()
        // Freeze native ownership before calling app providers: a provider can
        // reenter binding setup synchronously. Both delivery paths must retain
        // this exact token, not sample a replacement after evidence capture.
        let receiptBindingToken = javaScriptBindingToken(for: sourceWebView)
        let receiptNativeDocumentURL = sourceWebView.url
        // Reconcile native URL ownership before app evidence capture. KVO has
        // already recorded every observed transition before its actor hop; this
        // path also works when WebKit delivers the script callback first.
        let receiptTransition: WebViewURLTransitionIntent?
        if let nativeURL = receiptNativeDocumentURL {
            let receipt = urlPublicationReceiptSequencer.observe(nativeURL, from: ObjectIdentifier(sourceWebView))
            receiptTransition = receipt.intent?.javaScriptBindingToken == receiptBindingToken ? receipt.intent : nil
            handleObservedURLChange(nativeURL, from: sourceWebView,
                receiptSequence: receipt.sequence,
                nativeTransition: receiptTransition)
        } else {
            receiptTransition = nil
        }
        guard ownsDocumentCallbackContext(documentContext),
              javaScriptBindingToken(for: sourceWebView) == receiptBindingToken,
              receiptTransition?.isCurrent != false else { return }
        // Copy only a strict Boolean hint. The page cannot authorize a fresh
        // visit; it can report restoration before provider or scheduler waits.
        let reportsBFCacheRestoration: Bool
        if let body = receiptBody as? [String: Any],
           let value = body["isBFCacheRestore"] as? NSNumber,
           CFGetTypeID(value) == CFBooleanGetTypeID() {
            reportsBFCacheRestoration = value.boolValue
        } else {
            reportsBFCacheRestoration = false
        }
        // Capture application evidence at receipt, before either the broker's
        // deferred admission or the handler scheduler can suspend this event.
        let receiptEvidence = receiptHandlers.captureReceiptEvidence(.init(
            name: receiptName,
            mainDocumentURL: receiptFrame.request.mainDocumentURL,
            requestURL: receiptFrame.request.url,
            nativeDocumentURL: receiptNativeDocumentURL,
            javaScriptBindingToken: receiptBindingToken,
            reportsBFCacheRestoration: reportsBFCacheRestoration,
            isMainFrame: receiptFrame.isMainFrame,
            urlTransitionIntent: receiptTransition
        ))
        let acceptsTrustedUserAction = receiptHandlers
            .trustedUserActionHandlerNames.contains(receiptName)
        let trustedUserAction = acceptsTrustedUserAction
            ? trustedUserActionAdmissions.consume(
                action: receiptName,
                document: .init(
                    webViewID: documentContext.webViewID,
                    generation: documentContext.generation
                ),
                frameInfo: receiptFrame
            )
            : nil
        if acceptsTrustedUserAction, trustedUserAction == nil {
            // Isolated- and page-world script messages use independent WebKit
            // delivery queues. The page command can therefore arrive just
            // before the isolated-world activation that its capture listener
            // posted first. Give that broker receipt one main-actor turn to
            // land, then consume it against the same document and frame.
            let handlerName = receiptName
            let frameInfo = receiptFrame
            let body = receiptBody
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self,
                      self.ownsDocumentCallbackContext(documentContext) else {
                    return
                }
                let delayedTrustedUserAction = self
                    .trustedUserActionAdmissions.consume(
                        action: handlerName,
                        document: .init(
                            webViewID: documentContext.webViewID,
                            generation: documentContext.generation
                        ),
                        frameInfo: frameInfo
                    )
                guard delayedTrustedUserAction != nil
                    || !receiptHandlers
                        .requiredTrustedUserActionHandlerNames
                        .contains(handlerName) else {
                    return
                }
                let delayedMessage = WebViewMessage(
                    frameInfo: frameInfo,
                    uuid: UUID(),
                    name: handlerName,
                    body: body,
                    receiptSequence: receiptSequence,
                    javaScriptBindingToken: receiptBindingToken,
                    trustedUserAction: delayedTrustedUserAction
                )
                self.scheduleDocumentMessageHandler(
                    messageHandler,
                    message: delayedMessage,
                    context: documentContext,
                    receiptEvidence: receiptEvidence,
                    cancellationHandler:
                        receiptHandlers.cancellationHandlers[handlerName]
                )
            }
            return
        }
        guard trustedUserAction != nil
            || !receiptHandlers.requiredTrustedUserActionHandlerNames
                .contains(receiptName) else {
            return
        }
        let message = WebViewMessage(
            frameInfo: receiptFrame,
            uuid: UUID(),
            name: receiptName,
            body: receiptBody,
            receiptSequence: receiptSequence,
            javaScriptBindingToken: receiptBindingToken,
            trustedUserAction: trustedUserAction
        )
        //        debugPrint("# RECV:", receiptName, receiptFrame.isMainFrame, receiptFrame.request.url, receiptFrame.securityOrigin.description)
        scheduleDocumentMessageHandler(
            messageHandler,
            message: message,
            context: documentContext,
            receiptEvidence: receiptEvidence,
            cancellationHandler: receiptHandlers.cancellationHandlers[receiptName]
        )
    }
}

extension WebViewCoordinator: WKUIDelegate {
    /// Suppress `target=_blank` and load in same view
    /// See: https://nemecek.be/blog/1/how-to-open-target_blank-links-in-wkwebview-in-ios
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard ownsWebView(webView) else { return nil }
        if let frame = navigationAction.targetFrame,
           frame.isMainFrame {
            return nil
        }
        navigator.performUnkeyedNavigation(
            on: webView,
            reason: "targetBlankNavigation",
            destinationURL: navigationAction.request.url
        ) {
            webView.load(navigationAction.request)
        }
        return nil
    }
    
#if os(macOS)
    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let sanitizedFilename = (suggestedFilename as NSString).lastPathComponent
        let filename = sanitizedFilename.isEmpty ? "download" : sanitizedFilename
        return documentsDirectory.appendingPathComponent(filename, isDirectory: false)
    }
    
    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        guard ownsWebView(webView) else {
            completionHandler(nil)
            return
        }
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = parameters.allowsMultipleSelection
        openPanel.canChooseDirectories = parameters.allowsDirectories
        openPanel.canChooseFiles = true
        openPanel.resolvesAliases = true
        
        func handleResult(_ result: NSApplication.ModalResponse) {
            guard ownsWebView(webView), result == .OK else {
                completionHandler(nil)
                return
            }
            let selectedURLs = openPanel.urls
            completionHandler(selectedURLs.isEmpty ? nil : selectedURLs)
        }
        
        if let window = webView.window {
            openPanel.beginSheetModal(for: window, completionHandler: handleResult)
        } else { // web view is somehow not in a window? Fall back to begin
            openPanel.begin(completionHandler: handleResult)
        }
    }
#endif
}

extension WebViewCoordinator: WKNavigationDelegate {
    @MainActor
    private func beginContentRulesPolicy(
        for navigationAction: WKNavigationAction,
        on webView: WKWebView
    ) -> WebViewContentRulesBypassOwner? {
        if navigationAction.navigationType == .reload,
           let bypassOwner = navigator.consumeContentRulesBypass(for: webView) {
            self.webView.refreshContentRules(
                webView: webView,
                coordinator: self,
                contentRules: nil
            )
            return bypassOwner
        }
        _ = navigator.cancelContentRulesBypass(for: webView)
        applyConfiguredContentRulesIfNeeded(on: webView)
        return nil
    }

    @MainActor
    private func rejectContentRulesPolicy(
        ownedBy bypassOwner: WebViewContentRulesBypassOwner?,
        on webView: WKWebView
    ) {
        guard let bypassOwner,
              navigator.finishContentRulesBypass(bypassOwner),
              !navigator.peekContentRulesBypass(for: webView) else {
            return
        }
        applyConfiguredContentRulesIfNeeded(on: webView)
    }

    @MainActor
    private func restoreConfiguredContentRulesAfterBypassIfNeeded(
        on webView: WKWebView,
        navigation: WKNavigation?
    ) {
        guard navigator.finishContentRulesBypass(
            for: navigation,
            on: webView
        ) else { return }
        guard !navigator.peekContentRulesBypass(for: webView) else { return }
        applyConfiguredContentRulesIfNeeded(on: webView)
    }

    @MainActor
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let enhanced = webView as? EnhancedWKWebView,
           enhanced.recordStartupPreloadFinish(navigation) {
            return
        }
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
        if let enhanced = webView as? EnhancedWKWebView {
            flushPendingStartupPreloadReconciliationIfNeeded(
                inlineBeforeFinishFor: navigation,
                webView: enhanced
            )
        }
        let navigationDisposition = (webView as? EnhancedWKWebView)?
            .handleNavigationFinished(navigation) ?? .unknown
        if navigationDisposition == .stale {
            restoreConfiguredContentRulesAfterBypassIfNeeded(
                on: webView,
                navigation: navigation
            )
            return
        }
        navigator.observeFinishedNavigationProgress(navigation, in: webView)
#if os(iOS)
        if hostLayoutController?.webView === webView {
            hostLayoutController?.reapplyObscuredInsets(reason: "navigationFinish")
        }
#endif
        navigator.cancelReaderLoadHeartbeat(reason: "didFinishNavigation")
#if DEBUG
        debugPrint("# READER webView.nav.finish",
                   "url=\(webView.url?.absoluteString ?? "<nil>")",
                   "isLoading=\(webView.isLoading)")
#endif
        let finishNow = Date()
        readerLoadLog(
            "webView.nav.finish",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "elapsedSinceCommit": readerLoadElapsedString(since: navigator.readerLoadCommittedAt, now: finishNow),
                "elapsedSinceDataLoadIssued": readerLoadElapsedString(since: navigator.readerLoadIssuedAt, now: finishNow),
                "elapsedSinceDataLoadReturned": navigator.readerLoadDirectDataReturnedElapsedString(now: finishNow),
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt, now: finishNow),
                "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
        //                debugPrint("# didFinish nav", webView.url)
        let isCurrentCallback = navigationCallbackFence(for: webView)
        let newState = setLoading(
            false,
            pageURL: webView.url,
            isProvisionallyNavigating: false,
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            backList: webView.backForwardList.backList,
            forwardList: webView.backForwardList.forwardList)
        guard isCurrentCallback() else { return }
        // TODO: Move to an init postMessage callback
        /*
         if let url = webView.url, let scheme = url.scheme, scheme == "pdf" || scheme == "pdf-url", url.absoluteString.hasPrefix("\(url.scheme ?? "")://"), url.pathExtension.lowercased() == "pdf", let loaderURL = URL(string: "\(scheme)://\(url.absoluteString.dropFirst("\(url.scheme ?? "")://".count))") {
         // TODO: Escaping? Use async eval for passing object data.
         let jsString = "pdfjsLib.getDocument('\(loaderURL.absoluteString)').promise.then(doc => { PDFViewerApplication.load(doc); });"
         webView.evaluateJavaScript(jsString, completionHandler: nil)
         }
         */
        
        onNavigationFinished?(newState)
        guard isCurrentCallback() else { return }
#if os(iOS)
        // Commit can still expose predecessor geometry. Replay once the new
        // document has loaded and the consumer's finish callback has settled.
        publishInitialScrollBottomState(for: webView)
        guard isCurrentCallback() else { return }
        refreshNavigationScrollSemantics(webView.scrollView)
        guard isCurrentCallback() else { return }
#endif

        restoreConfiguredContentRulesAfterBypassIfNeeded(
            on: webView,
            navigation: navigation
        )

#if os(iOS)
        if #available(iOS 15.0, *) {
            webView.applyUnderPageFallbackBackgroundColor(config: config)
        }
        webView.applyConfiguredBackgroundForReaderDocumentIfNeeded(config: config, reason: "navigation.finish")
#endif

#if os(iOS)
        if awaitingSnapshotReload {
            snapshotReloadDocumentReady = true
            logLookupPerf("webview.reload.nav.finish")
            maybeHideSnapshotOverlay()
        }
#endif
        
        extractPageState(webView: webView)
        refreshPaginationReadback(reason: "navigation-finished")
    }
    
    private func extractPageState(webView: WKWebView) {
        let extractionGeneration = beginPageStateExtraction()

        // Same-document history changes do not retire the physical document.
        // Keep each evaluated snapshot tied to its native URL at delivery so
        // delayed HTML or summary results cannot overwrite the newer page.
        if self.webView.htmlInState {
            webView.evaluateJavaScript("({ html: document.documentElement.outerHTML.toString(), documentURL: document.URL.toString() })") { [weak self, weak webView] response, _ in
                guard let self,
                      let webView,
                      self.isCurrentPageStateExtraction(extractionGeneration, from: webView),
                      let snapshot = response as? [String: Any],
                      let html = snapshot["html"] as? String,
                      let documentURL = snapshot["documentURL"] as? String,
                      URL(string: documentURL) == webView.url else {
                    return
                }
                var newState = self.webView.state
                newState.pageHTML = html
                self.webView.state = newState
            }
        }

        webView.evaluateJavaScript(webViewReaderDocumentSummaryScript) { [weak self, weak webView] response, error in
            guard let self,
                  let webView,
                  self.isCurrentPageStateExtraction(extractionGeneration, from: webView),
                  error == nil,
                  let summary = response as? [String: Any],
                  let documentURL = summary["documentURL"] as? String,
                  let summaryURL = URL(string: documentURL),
                  summaryURL == webView.url else {
                return
            }
            let mapped = summary.reduce(into: [String: String]()) { partialResult, entry in
                partialResult[entry.key] = String(describing: entry.value)
            }
            let hasMeaningfulBodyContent = summary["hasMeaningfulBodyContent"] as? Bool ?? false
            var newState = self.webView.state
            if let title = summary["documentTitle"] as? String {
                newState.pageTitle = title
            }
            if newState.pageURL != summaryURL {
                let now = Date()
                readerLoadLog(
                    "webView.pageURLUpdatedFromDocument",
                    [
                        "documentURL": summaryURL.absoluteString,
                        "elapsedSinceCommit": readerLoadElapsedString(since: self.navigator.readerLoadCommittedAt, now: now),
                        "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: self.navigator.readerLoadRequestedAt, now: now),
                        "previousPageURL": newState.pageURL.absoluteString
                    ]
                )
                newState.pageURL = summaryURL
            }
            let hasExactReaderRenderOwner = (summary["readerRenderGeneration"] as? String)?.isEmpty == false
            if !hasExactReaderRenderOwner,
               summary["hasReaderRenderReady"] as? Bool == true {
                newState.hasReaderRenderReady = true
            }
            if newState != self.webView.state {
                self.webView.state = newState
            }
            if !hasMeaningfulBodyContent || (summary["hasReaderRenderReady"] as? Bool ?? false) {
                readerLoadLog("webView.documentSummary", mapped)
            }
        }
    }

    @MainActor
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if let enhanced = webView as? EnhancedWKWebView,
           enhanced.recordStartupPreloadFailure(navigation) {
            return
        }
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
        clearPendingStartupPreloadReconciliationIfNeeded(for: webView, navigation: navigation)
        let navigationDisposition = (webView as? EnhancedWKWebView)?
            .handleNavigationFailed(navigation) ?? .unknown
        if navigationDisposition == .stale {
            restoreConfiguredContentRulesAfterBypassIfNeeded(
                on: webView,
                navigation: navigation
            )
            return
        }
        navigator.observeFailedIssuedNavigation(navigation, in: webView)
        invalidatePageStateExtraction()
        navigator.clearActiveInternalReaderLoadSignal()
        navigator.cancelReaderLoadHeartbeat(reason: "didFailProvisionalNavigation")
        let preservesCommittedDocument = hasCommittedDocument
        if preservesCommittedDocument {
            activateDocumentCallbackContext(for: webView)
        } else {
            invalidateDocumentCallbackContext()
            scriptCaller?.removeAllMultiTargetFrames()
        }
        let isCurrentCallback = navigationCallbackFence(for: webView)
        let failedState = setLoading(
            false,
            pageURL: webView.url,
            isProvisionallyNavigating: false,
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            backList: webView.backForwardList.backList,
            forwardList: webView.backForwardList.forwardList,
            error: error
        )
        publishNavigationFailure(
            failedState,
            disposition: preservesCommittedDocument ? .preservedCommittedDocument : .terminal,
            isCurrent: isCurrentCallback
        )
        guard isCurrentCallback() else { return }
#if os(iOS)
        if preservesCommittedDocument {
            publishInitialScrollBottomState(for: webView)
            guard isCurrentCallback() else { return }
            refreshNavigationScrollSemantics(webView.scrollView)
            guard isCurrentCallback() else { return }
        }
#endif
        restoreConfiguredContentRulesAfterBypassIfNeeded(
            on: webView,
            navigation: navigation
        )
        let now = Date()
        readerLoadLog(
            "webView.nav.failProvisional",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt, now: now),
                "error": error.localizedDescription,
                "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
#if os(iOS)
        if awaitingSnapshotReload {
            cancelSnapshotReload()
        }
#endif
    }
    
    @MainActor
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let enhanced = webView as? EnhancedWKWebView,
           enhanced.recordStartupPreloadFailure(nil) {
            return
        }
        guard ownsWebView(webView) else { return }
        (webView as? EnhancedWKWebView)?.clearStartupPreload()
        clearPendingStartupPreloadReconciliationIfNeeded(for: webView)
        navigator.retireIssuedNavigationForTerminatedWebView(webView)
#if os(iOS)
        hostLayoutController?.invalidateEBookSlideController(reason: "webContentProcessTerminated")
#elseif os(macOS)
        hostNSView?.invalidateEBookSlideController(reason: "webContentProcessTerminated")
#endif
        invalidatePageStateExtraction()
        invalidateDocumentCallbackContext()
        hasCommittedDocument = false
        (webView as? EnhancedWKWebView)?.resetPooledContentNavigation()
        navigator.clearActiveInternalReaderLoadSignal()
        scriptCaller?.removeAllMultiTargetFrames()
        let isCurrentCallback = navigationCallbackFence(for: webView)
        let terminatedState = setLoading(false, isProvisionallyNavigating: false)
        guard isCurrentCallback() else { return }
        onDocumentContextInvalidated?(terminatedState, .webContentProcessTerminated)
        guard isCurrentCallback() else { return }
        if navigator.cancelContentRulesBypass(for: webView) {
            applyConfiguredContentRulesIfNeeded(on: webView)
        }
    }
    
    @MainActor
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if let enhanced = webView as? EnhancedWKWebView,
           enhanced.recordStartupPreloadFailure(navigation) {
            return
        }
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
        clearPendingStartupPreloadReconciliationIfNeeded(for: webView, navigation: navigation)
        let navigationDisposition = (webView as? EnhancedWKWebView)?
            .handleNavigationFailed(navigation) ?? .unknown
        if navigationDisposition == .stale {
            restoreConfiguredContentRulesAfterBypassIfNeeded(
                on: webView,
                navigation: navigation
            )
            return
        }
        invalidatePageStateExtraction()
        invalidateDocumentCallbackContext()
        hasCommittedDocument = false
        navigator.observeFailedIssuedNavigation(navigation, in: webView)
        navigator.clearActiveInternalReaderLoadSignal()
        navigator.cancelReaderLoadHeartbeat(reason: "didFailNavigation")
        scriptCaller?.removeAllMultiTargetFrames()
        let isCurrentCallback = navigationCallbackFence(for: webView)
        let newState = setLoading(false, isProvisionallyNavigating: false, error: error)
        guard isCurrentCallback() else { return }
        restoreConfiguredContentRulesAfterBypassIfNeeded(
            on: webView,
            navigation: navigation
        )
        let now = Date()
        readerLoadLog(
            "webView.nav.fail",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt, now: now),
                "error": error.localizedDescription,
                "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
        
        extractPageState(webView: webView)
        
        publishNavigationFailure(newState, disposition: .terminal, isCurrent: isCurrentCallback)
        guard isCurrentCallback() else { return }
#if os(iOS)
        if awaitingSnapshotReload {
            cancelSnapshotReload()
        }
#endif
    }

    @MainActor
    private func clearPendingStartupPreloadReconciliationIfNeeded(
        for webView: WKWebView,
        navigation: WKNavigation? = nil
    ) {
        guard let pending = pendingStartupPreloadReconciliation,
              pending.webView === webView,
              navigation == nil || pending.navigation == nil || pending.navigation === navigation else {
            return
        }
        pendingStartupPreloadReconciliation = nil
    }

    @MainActor
    func scheduleStartupPreloadReconciliation(
        webView: EnhancedWKWebView,
        navigation: WKNavigation?,
        didFinish: Bool,
        expectedLoadGeneration: Int
    ) {
        pendingStartupPreloadReconciliation = PendingStartupPreloadReconciliation(
            webView: webView,
            navigation: navigation,
            didFinish: didFinish,
            expectedLoadGeneration: expectedLoadGeneration
        )
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingStartupPreloadReconciliationIfNeeded()
        }
    }

    @MainActor
    private func flushPendingStartupPreloadReconciliationIfNeeded(
        inlineBeforeFinishFor finishedNavigation: WKNavigation? = nil,
        webView finishedWebView: EnhancedWKWebView? = nil
    ) {
        guard let pending = pendingStartupPreloadReconciliation else { return }
        if let finishedNavigation {
            guard pending.webView === finishedWebView else { return }
            guard let pendingNavigation = pending.navigation else {
                pendingStartupPreloadReconciliation = nil
                return
            }
            guard pendingNavigation === finishedNavigation else {
                return
            }
        }
        pendingStartupPreloadReconciliation = nil
        guard let webView = pending.webView,
              ownsWebView(webView),
              !hasCommittedDocument,
              navigator.pendingRequestLoadGeneration == pending.expectedLoadGeneration else {
            return
        }
#if DEBUG
        if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
            let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
            NSLog("%@", "[COLD-PERF] t=\(uptime) webview.startupPreload.reconcile finished=\(pending.didFinish)")
        }
#endif
        self.webView(webView, didCommit: pending.navigation)
        guard ownsWebView(webView),
              navigator.pendingRequestLoadGeneration == pending.expectedLoadGeneration else {
            return
        }
        if finishedNavigation == nil && pending.didFinish {
            self.webView(webView, didFinish: pending.navigation)
            guard ownsWebView(webView),
                  navigator.pendingRequestLoadGeneration == pending.expectedLoadGeneration else {
                return
            }
        }
        webView.evaluateJavaScript(
            "window.manabiRetryEbookViewerInitializedIfNeeded && window.manabiRetryEbookViewerInitializedIfNeeded()",
            completionHandler: nil
        )
    }

    @MainActor
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let enhanced = webView as? EnhancedWKWebView,
           enhanced.recordStartupPreloadCommit(navigation) {
            return
        }
        guard !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
        // A replacement binding remains pending until its first committed
        // document. The commit callback is that ownership boundary; claim it
        // before applying document-generation fencing so the outgoing view
        // cannot continue publishing while the replacement starts.
        if !ownsWebView(webView),
           pendingWebViewBindingWebView === webView {
            _ = completeScheduledWebViewBinding(
                webView,
                generation: webViewBindingGeneration,
                paginationReason: "navigation.commit"
            )
        }
        guard ownsWebView(webView) else { return }
        if let enhancedWebView = webView as? EnhancedWKWebView,
           enhancedWebView.admitNavigationCallback(navigation) == .stale {
            return
        }
        navigator.observeStartedIssuedNavigation(navigation, in: webView)
        navigator.observeStartedNavigationProgress(navigation, in: webView)
#if DEBUG
        navigator.recordUITestMainFrameCommit(
            progressID: navigator.progressIdentity(forCommittedNavigation: navigation, in: webView)
        )
#endif
        invalidatePageStateExtraction()
        invalidateDocumentCallbackContext()
        hasCommittedDocument = true
#if os(iOS)
        lastPublishedScrollBottomState = nil
#endif
        scriptCaller?.removeAllMultiTargetFrames()
        activateDocumentCallbackContext(for: webView)
#if os(iOS)
        if hostLayoutController?.webView === webView {
            hostLayoutController?.reapplyObscuredInsets(reason: "navigationCommit")
        }
#endif
#if DEBUG
        debugPrint("# READER webView.nav.commit",
                   "url=\(webView.url?.absoluteString ?? "<nil>")",
                   "isLoading=\(webView.isLoading)")
#endif
        let commitNow = Date()
        navigator.readerLoadCommittedAt = commitNow
        readerLoadLog(
            "webView.nav.commit",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "elapsedSinceDataLoadIssued": readerLoadElapsedString(since: navigator.readerLoadIssuedAt, now: commitNow),
                "elapsedSinceDataLoadReturned": navigator.readerLoadDirectDataReturnedElapsedString(now: commitNow),
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt, now: commitNow),
                "elapsedSinceProvisionalStart": readerLoadElapsedString(since: navigator.readerLoadProvisionalStartedAt, now: commitNow),
                "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
#if DEBUG
        if let currentURL = webView.url?.absoluteString {
            let correlationBaseline = navigator.readerLoadIssuedAt ?? navigator.readerLoadRequestedAt
            if let finishTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderFinishedAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: commitNow
            ) {
                readerLoadLog(
                    "webView.nav.commit.afterInternalSchemeFinish",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeFinish": String(format: "%.3fs", commitNow.timeIntervalSince(finishTimestamp)),
                        "elapsedSinceProvisionalStart": readerLoadElapsedString(since: navigator.readerLoadProvisionalStartedAt, now: commitNow),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let startTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderStartedAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: commitNow
            ) {
                readerLoadLog(
                    "webView.nav.commit.afterInternalSchemeStart",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeStart": String(format: "%.3fs", commitNow.timeIntervalSince(startTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let responseTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderResponseAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: commitNow
            ) {
                readerLoadLog(
                    "webView.nav.commit.afterInternalSchemeResponse",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeResponse": String(format: "%.3fs", commitNow.timeIntervalSince(responseTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let dataTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderDataAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: commitNow
            ) {
                readerLoadLog(
                    "webView.nav.commit.afterInternalSchemeData",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeData": String(format: "%.3fs", commitNow.timeIntervalSince(dataTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
        }
#endif
        let isCurrentCallback = navigationCallbackFence(for: webView)
        var newState = setLoading(
            true,
            pageURL: webView.url,
            isProvisionallyNavigating: false,
            committedNavigationProgressID: navigator.progressIdentity(
                forCommittedNavigation: navigation,
                in: webView
            )
        )
        guard isCurrentCallback() else { return }
        newState.pageImageURL = nil
        newState.pageIconURL = nil
        newState.pageTitle = nil
        newState.pageHTML = nil
        newState.hasReaderRenderReady = false
        newState.error = nil
        onDocumentContextInvalidated?(newState, .navigationCommitted)
        guard isCurrentCallback() else { return }
        onNavigationCommitted?(newState)
        guard isCurrentCallback() else { return }
#if os(iOS)
        webView.applyUnderPageFallbackBackgroundColor(config: config)
        webView.applyConfiguredBackgroundForReaderDocumentIfNeeded(config: config, reason: "navigation.commit")
#endif
#if os(iOS)
        if awaitingSnapshotReload {
            snapshotReloadCommitted = true
            logLookupPerf("webview.reload.nav.commit")
        }
#endif
        refreshPaginationReadback(reason: "navigation-committed")
    }
    
    @MainActor
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
        if let enhancedWebView = webView as? EnhancedWKWebView,
           enhancedWebView.handleProvisionalNavigationStarted(navigation) == .stale {
            return
        }
        navigator.observeStartedIssuedNavigation(navigation, in: webView)
        navigator.observeStartedNavigationProgress(navigation, in: webView)
#if DEBUG
        navigator.recordUITestMainFrameStart(
            progressID: navigator.progressIdentity(forCommittedNavigation: navigation, in: webView)
        )
#endif
        invalidatePageStateExtraction()
        invalidateDocumentCallbackContext()
        navigator.nativeLookupHitTesting.removeAllTargets()
#if os(iOS)
        if hostLayoutController?.webView === webView {
            hostLayoutController?.reapplyObscuredInsets(reason: "navigationStart")
        }
#endif
#if DEBUG
        debugPrint("# READER webView.nav.start",
                   "url=\(webView.url?.absoluteString ?? "<nil>")",
                   "isLoading=\(webView.isLoading)")
#endif
        let provisionalNow = Date()
        navigator.readerLoadProvisionalStartedAt = provisionalNow
        navigator.cancelPreProvisionalWarningTask()
        navigator.syncActiveInternalReaderLoaderSignal()
        navigator.cancelReaderLoadHeartbeat(reason: "didStartProvisionalNavigation")
        readerLoadLog(
            "webView.nav.provisionalStart",
            [
                "currentURL": webView.url?.absoluteString ?? "nil",
                "elapsedSinceDataLoadIssued": readerLoadElapsedString(since: navigator.readerLoadIssuedAt, now: provisionalNow),
                "elapsedSinceDataLoadReturned": navigator.readerLoadDirectDataReturnedElapsedString(now: provisionalNow),
                "elapsedSinceIssued": readerLoadElapsedString(since: navigator.readerLoadIssuedAt, now: provisionalNow),
                "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt, now: provisionalNow),
                "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
            ]
        )
        let isCurrentCallback = navigationCallbackFence(for: webView)
        var newState = self.webView.state
        newState.mainFrameHTTPStatusCode = nil
        self.webView.state = newState
        guard isCurrentCallback() else { return }
#if DEBUG
        debugPrint(
            "# 404 webView.nav.statusReset",
            "url=\(webView.url?.absoluteString ?? "<nil>")"
        )
#endif
#if DEBUG
        if let currentURL = webView.url?.absoluteString {
            let correlationBaseline = navigator.readerLoadIssuedAt ?? navigator.readerLoadRequestedAt
            if let startTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderStartedAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: provisionalNow
            ) {
                readerLoadLog(
                    "webView.nav.provisionalStart.afterInternalSchemeStart",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeStart": String(format: "%.3fs", provisionalNow.timeIntervalSince(startTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            } else {
                readerLoadLog(
                    "webView.nav.provisionalStart.beforeInternalSchemeStart",
                    [
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let responseTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderResponseAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: provisionalNow
            ) {
                readerLoadLog(
                    "webView.nav.provisionalStart.afterInternalSchemeResponse",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeResponse": String(format: "%.3fs", provisionalNow.timeIntervalSince(responseTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let dataTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderDataAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: provisionalNow
            ) {
                readerLoadLog(
                    "webView.nav.provisionalStart.afterInternalSchemeData",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeData": String(format: "%.3fs", provisionalNow.timeIntervalSince(dataTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
            if let finishTimestamp = readerLoadCorrelationTimestamp(
                forKey: internalReaderLoaderFinishedAtKeyPrefix + currentURL,
                baseline: correlationBaseline,
                now: provisionalNow
            ) {
                readerLoadLog(
                    "webView.nav.provisionalStart.afterInternalSchemeFinish",
                    [
                        "currentURL": currentURL,
                        "elapsedSinceInternalSchemeFinish": String(format: "%.3fs", provisionalNow.timeIntervalSince(finishTimestamp)),
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
        }
        if let issuedAt = navigator.readerLoadIssuedAt {
            let issueGap = provisionalNow.timeIntervalSince(issuedAt)
            if issueGap >= readerLoadIssueGapWarningThreshold {
                readerLoadLog(
                    "webView.nav.issueGap",
                    [
                        "currentURL": webView.url?.absoluteString ?? "nil",
                        "elapsedSinceIssued": String(format: "%.3fs", issueGap),
                        "estimatedProgress": String(format: "%.3f", webView.estimatedProgress),
                        "hasSuperview": "\(webView.superview != nil)",
                        "hasWindow": "\(webView.window != nil)",
                        "isLoading": "\(webView.isLoading)",
                        "pendingRequestURL": navigator.pendingRequest?.url?.absoluteString ?? "nil",
                        "requestURL": navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                    ]
                )
            }
        }
#endif
        if navigator.consumePendingRequest(startedBy: navigation) {
            if swiftUIWebViewDebugBuildEnabled
                && (swiftUIWebViewPageTurnDiagnosticsEnabled || !navigator.shouldLoadFallbackOnAttach) {
                debugPrint(
                    "# READER navigator.pendingRequest.clearedOnStart",
                    [
                        "navigatorID": navigator.debugIdentifier ?? "nil",
                        "navigatorObjectID": navigator.debugObjectID,
                        "url": webView.url?.absoluteString ?? "nil"
                    ] as [String : Any]
                )
            }
        }
#if os(iOS)
        beginSampledPageTopColorNavigation(webView)
        pendingSnapshotRestore = false
#endif
        _ = setLoading(
            true,
            isProvisionallyNavigating: true,
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            backList: webView.backForwardList.backList,
            forwardList: webView.backForwardList.forwardList)
        guard isCurrentCallback() else { return }
        navigator.observeStartedNavigationProgress(navigation, in: webView)
    }
    
    @MainActor
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard ownsWebView(webView) else { return (.cancel, preferences) }
#if DEBUG
        debugPrint("# READER webView.nav.decide",
                   "request=\(navigationAction.request.url?.absoluteString ?? "<nil>")",
                   "mainFrame=\(navigationAction.targetFrame?.isMainFrame ?? false)")
#endif
        let isMainDocumentNavigation = navigationAction.targetFrame?.isMainFrame == true
        let requestedURL = navigationAction.request.url
        let loaderRequestedURL = navigator.readerLoadRequestedURL
        let isLateCanonicalRedirect = isMainDocumentNavigation
            && navigationAction.navigationType == .other
            && requestedURL.map { canonicalContentURLForReaderLoader(loaderRequestedURL) == $0 } == true
        if isMainDocumentNavigation && !isLateCanonicalRedirect {
            // Observe native main-frame navigation before an app policy callback
            // can suspend. This also acknowledges our own issued request; a
            // dispatch receipt is checked synchronously before that later policy.
            navigator.beginNavigationIntent(preservingPreparedDataProgress: true)
            navigationPolicyGeneration &+= 1
        }
        let policyGeneration = navigationPolicyGeneration
        let policyDocumentGeneration = documentCallbackGeneration
        let contentRulesBypassOwner = isMainDocumentNavigation
            ? beginContentRulesPolicy(for: navigationAction, on: webView)
            : nil
        let isInternalReaderLoaderNavigation = isMainDocumentNavigation
            && canonicalContentURLForReaderLoader(navigationAction.request.url) != nil
        let activeInternalReaderLoadID = isInternalReaderLoaderNavigation
            ? navigator.activeInternalReaderLoadSignalID
            : nil
        // A malformed loader request has no trustworthy article identity.
        // Reject it before app callbacks can explicitly allow navigation.
        if isMainDocumentNavigation,
           isInternalReaderLoaderURL(navigationAction.request.url),
           !isInternalReaderLoaderNavigation {
            navigator.clearActiveInternalReaderLoadSignal()
            rejectContentRulesPolicy(
                ownedBy: contentRulesBypassOwner,
                on: webView
            )
            return (.cancel, preferences)
        }
        if isLateCanonicalRedirect, let requestedURL, let loaderRequestedURL {
            readerLoadLog(
                "webView.nav.cancelLateCanonicalRedirect",
                [
                    "canonicalURL": requestedURL.absoluteString,
                    "loaderURL": loaderRequestedURL.absoluteString,
                    "elapsedSinceNavigatorLoad": readerLoadElapsedString(since: navigator.readerLoadRequestedAt),
                    "navigationType": "\(navigationAction.navigationType.rawValue)"
                ]
            )
            navigator.clearActiveInternalReaderLoadSignal()
            rejectContentRulesPolicy(
                ownedBy: contentRulesBypassOwner,
                on: webView
            )
            return (.cancel, preferences)
        }
        func installMainDocumentScripts() -> URL? {
            let documentURL = navigationAction.request.mainDocumentURL ?? navigationAction.request.url
            let effectiveURL = canonicalContentURLForReaderLoader(documentURL) ?? documentURL
            self.webView.updateUserScripts(
                webView: webView,
                coordinator: self,
                forDomain: effectiveURL,
                config: config
            )
            return effectiveURL
        }

        if let onNavigationAction {
            let decision = await onNavigationAction(navigationAction)
            // An app callback can suspend while a newer main-document policy
            // starts on this same WebView. Neither an older document nor one of
            // its subframes still owns loading state, reader-load signals, or
            // per-site scripts. Subframes do not advance the generation.
            // Document retirement also revokes suspended policy work, including
            // termination or a detach/rebind of the very same WebView without
            // another navigation-policy receipt.
            guard ownsWebView(webView),
                  navigationPolicyGeneration == policyGeneration,
                  documentCallbackGeneration == policyDocumentGeneration else {
                if isMainDocumentNavigation {
                    if ownsWebView(webView) {
                        rejectContentRulesPolicy(
                            ownedBy: contentRulesBypassOwner,
                            on: webView
                        )
                    } else if let contentRulesBypassOwner {
                        _ = navigator.finishContentRulesBypass(contentRulesBypassOwner)
                    }
                }
                if isInternalReaderLoaderNavigation {
                    navigator.clearActiveInternalReaderLoadSignal(matching: activeInternalReaderLoadID)
                }
                return (.cancel, preferences)
            }
            if let decision {
                if isMainDocumentNavigation, decision != .allow {
                    rejectContentRulesPolicy(
                        ownedBy: contentRulesBypassOwner,
                        on: webView
                    )
                }
                if isInternalReaderLoaderNavigation, decision != .allow {
                    navigator.clearActiveInternalReaderLoadSignal(matching: activeInternalReaderLoadID)
                }
                // Explicit approval still needs the destination's document-start
                // scripts. Reader loaders must first pass the source-host policy below.
                if decision != .allow || !isInternalReaderLoaderNavigation {
                    if isMainDocumentNavigation, decision == .allow {
                        _ = installMainDocumentScripts()
                    }
                    return (decision, preferences)
                }
            }
        }
        // The readable document keeps its internal origin. Apply host policy
        // to the actual article so the loader's generic "local" host cannot
        // bypass a blocked site or suppress its configured scripts.
        let canonicalRequestedURL = canonicalContentURLForReaderLoader(navigationAction.request.url)
            ?? navigationAction.request.url
        if let host = canonicalRequestedURL?.host, let blockedHosts = self.webView.blockedHosts {
            if blockedHosts.contains(where: { host.contains($0) }) {
                if isInternalReaderLoaderNavigation {
                    navigator.clearActiveInternalReaderLoadSignal(matching: activeInternalReaderLoadID)
                }
                if isMainDocumentNavigation {
                    rejectContentRulesPolicy(
                        ownedBy: contentRulesBypassOwner,
                        on: webView
                    )
                }
                setLoading(false, isProvisionallyNavigating: false)
                return (.cancel, preferences)
            }
        }
        
        // ePub loader
        // TODO: Instead, issue a redirect from file:// to epub:// likewise for pdf to reuse code here.
        
        if isMainDocumentNavigation {
            let effectiveMainDocumentURL = installMainDocumentScripts()

            // Keep the currently committed document's frame registry until a
            // replacement actually commits. A provisional navigation can fail
            // while the old document remains mounted and authoritative.
            if !isInternalReaderLoaderNavigation {
                var newState = self.webView.state
                newState.pageURL = effectiveMainDocumentURL ?? newState.pageURL
                newState.pageTitle = nil
                newState.isProvisionallyNavigating = false
                newState.pageImageURL = nil
                newState.pageIconURL = nil
                newState.pageHTML = nil
                newState.hasReaderRenderReady = false
                newState.error = nil
                self.webView.state = newState
            }
        }
        
        return (.allow, preferences)
    }
    
    @MainActor
    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard ownsWebView(webView) else { return .cancel }
        if let response = navigationResponse.response as? HTTPURLResponse {
#if DEBUG
            debugPrint(
                "# READER webView.nav.response",
                "url=\(response.url?.absoluteString ?? "<nil>")",
                "mimeType=\(response.mimeType ?? "<nil>")",
                "status=\(response.statusCode)",
                "expectedLength=\(response.expectedContentLength)"
            )
#endif
            if navigationResponse.isForMainFrame {
                var newState = self.webView.state
                newState.mainFrameHTTPStatusCode = response.statusCode
                self.webView.state = newState
#if DEBUG
                debugPrint(
                    "# 404 webView.nav.mainFrameResponse",
                    "url=\(response.url?.absoluteString ?? "<nil>")",
                    "status=\(response.statusCode)",
                    "isHTTPError=\(response.statusCode >= 400)"
                )
#endif
            }
        }
        return .allow
    }
}

