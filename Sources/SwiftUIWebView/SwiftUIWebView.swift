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

public struct WebView {
    private let config: WebViewConfig
    var navigator: WebViewNavigator
    @Binding var state: WebViewState
    var scriptCaller: WebViewScriptCaller?
    let blockedHosts: Set<String>?
    let htmlInState: Bool
    let lifecycleConfig: WebViewLifecycleConfig
    let schemeHandlers: [(WKURLSchemeHandler, String)]
    let onNavigationCommitted: ((WebViewState) -> Void)?
    let onNavigationFinished: ((WebViewState) -> Void)?
    let onNavigationFailed: ((WebViewState) -> Void)?
    let onNavigationFailedWithDisposition: ((WebViewState, WebViewNavigationFailureDisposition) -> Void)?
    let onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?
    let onMainFrameDocument: WebViewMainFrameHandler?
    let onURLChanged: ((WebViewState) -> Void)?
    let onNavigationAction: ((WKNavigationAction) async -> WKNavigationActionPolicy?)?
    let onScrollBottomStateChanged: (@MainActor (Bool) -> Void)?
    let shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)?
    let buildMenu: BuildMenuType?
    @Binding var hideNavigationDueToScroll: Bool
    @Binding var textSelection: String?
    let obscuredInsets: EdgeInsets
    let containerCornerRadii: EBookSlideCornerRadii?
    var bounces = true
    let websiteDataStore: WKWebsiteDataStore?
    let webViewPool: WebViewPool?
    let webViewPrewarmer: WebViewPrewarmer?
    let poolContentID: WebViewPoolContentID?
    //    let onWarm: (() async -> Void)?
    
    @Environment(\.webViewMessageHandlers) internal var webViewMessageHandlers
    
    //    @State var isWarm = false
    @State var drawsBackground = false
    @State private var lastInstalledScripts = [WebViewUserScript]()
    
    public init(config: WebViewConfig = .default,
                navigator: WebViewNavigator,
                state: Binding<WebViewState>,
                scriptCaller: WebViewScriptCaller? = nil,
                blockedHosts: Set<String>? = nil,
                htmlInState: Bool = false,
                obscuredInsets: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
                containerCornerRadii: EBookSlideCornerRadii? = nil,
                bounces: Bool = true,
                //                onWarm: (() async -> Void)? = nil,
                schemeHandlers: [(WKURLSchemeHandler, String)] = [],
                onNavigationCommitted: ((WebViewState) -> Void)? = nil,
                onNavigationFinished: ((WebViewState) -> Void)? = nil,
                onNavigationFailed: ((WebViewState) -> Void)? = nil,
                onNavigationFailedWithDisposition: ((WebViewState, WebViewNavigationFailureDisposition) -> Void)? = nil,
                onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)? = nil,
                onMainFrameDocument: WebViewMainFrameHandler? = nil,
                onURLChanged: ((WebViewState) -> Void)? = nil,
                onNavigationAction: ((WKNavigationAction) async -> WKNavigationActionPolicy?)? = nil,
                onScrollBottomStateChanged: (@MainActor (Bool) -> Void)? = nil,
                shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)? = nil,
                buildMenu: BuildMenuType? = nil,
                hideNavigationDueToScroll: Binding<Bool> = .constant(false),
                textSelection: Binding<String?>? = nil,
                websiteDataStore: WKWebsiteDataStore? = nil,
                webViewPool: WebViewPool? = nil,
                webViewPrewarmer: WebViewPrewarmer? = nil,
                poolContentID: WebViewPoolContentID? = nil,
                lifecycleConfig: WebViewLifecycleConfig? = nil
    ) {
        self.config = config
        _state = state
        self.navigator = navigator
        self.scriptCaller = scriptCaller
        self.blockedHosts = blockedHosts
        self.htmlInState = htmlInState
        self.obscuredInsets = obscuredInsets
        self.containerCornerRadii = containerCornerRadii
        self.bounces = bounces
        //        self.onWarm = onWarm
        self.schemeHandlers = schemeHandlers
        self.onNavigationCommitted = onNavigationCommitted
        self.onNavigationFinished = onNavigationFinished
        self.onNavigationFailed = onNavigationFailed
        self.onNavigationFailedWithDisposition = onNavigationFailedWithDisposition
        self.onDocumentContextInvalidated = onDocumentContextInvalidated
        self.onMainFrameDocument = onMainFrameDocument
        self.onURLChanged = onURLChanged
        self.onNavigationAction = onNavigationAction
        self.onScrollBottomStateChanged = onScrollBottomStateChanged
        self.shouldSuppressNativeDownwardNavigationHide = shouldSuppressNativeDownwardNavigationHide
        self.buildMenu = buildMenu
        _hideNavigationDueToScroll = hideNavigationDueToScroll
        _textSelection = textSelection ?? .constant(nil)
        self.websiteDataStore = websiteDataStore
        self.webViewPool = webViewPool
        self.webViewPrewarmer = webViewPrewarmer
        self.poolContentID = poolContentID
        self.lifecycleConfig = lifecycleConfig ?? .default
    }
    
    @MainActor
    public func makeCoordinator() -> WebViewCoordinator {
        makeCoordinator(messageHandlers: webViewMessageHandlers)
    }

    @MainActor
    func makeCoordinatorForTesting(
        messageHandlers: WebViewMessageHandlers = .init()
    ) -> WebViewCoordinator {
        makeCoordinator(messageHandlers: messageHandlers)
    }

    @MainActor
    private func makeCoordinator(
        messageHandlers: WebViewMessageHandlers
    ) -> WebViewCoordinator {
        let coordinator = WebViewCoordinator(
            webView: self,
            navigator: navigator,
            scriptCaller: scriptCaller,
            config: config,
            messageHandlers: messageHandlers,
            onNavigationCommitted: onNavigationCommitted,
            onNavigationFinished: onNavigationFinished,
            onNavigationFailed: onNavigationFailed,
            onNavigationFailedWithDisposition: onNavigationFailedWithDisposition,
            onDocumentContextInvalidated: onDocumentContextInvalidated,
            onURLChanged: onURLChanged,
            onNavigationAction: onNavigationAction,
            onScrollBottomStateChanged: onScrollBottomStateChanged,
            shouldSuppressNativeDownwardNavigationHide: shouldSuppressNativeDownwardNavigationHide,
            hideNavigationDueToScroll: $hideNavigationDueToScroll,
            textSelection: $textSelection
        )
        coordinator.webViewPool = resolvedWebViewPool
        coordinator.lifecycleConfig = lifecycleConfig
        // A navigator may be configured directly by library clients (and by
        // pooled-reader owners) before the SwiftUI wrapper is constructed.
        // The wrapper's optional lifecycle configuration should supply an
        // idle URL when one was explicitly provided, but the default nil
        // value must not erase an existing navigator-owned fallback URL.
        if lifecycleConfig.idleLoadURL != nil {
            coordinator.navigator.attachFallbackURL = lifecycleConfig.idleLoadURL
        }
        coordinator.navigator.forceClearLoadingIndicatorsHandler = { [weak coordinator] reason, pageURL in
            coordinator?.forceClearLoadingIndicators(reason: reason, pageURL: pageURL)
        }
        return coordinator
    }

    @MainActor
    func resolvedUserScriptDomain(for webView: WKWebView) -> URL? {
        let effectiveCurrentURL: URL? = {
            guard let url = webView.url, url.absoluteString != "about:blank" else { return nil }
            return url
        }()
        let rawURL: URL?
        if let effectiveCurrentURL {
            rawURL = effectiveCurrentURL
        } else if let preloadURL = (webView as? EnhancedWKWebView)?.startupPreload?.url {
            rawURL = preloadURL
        } else if let pendingURL = navigator.pendingRequest?.url {
            rawURL = pendingURL
        } else if let lastRequestURL = navigator.lastLoadedRequest?.url {
            rawURL = lastRequestURL
        } else if let pendingHTMLBaseURL = navigator.pendingHTML?.baseURL {
            rawURL = pendingHTMLBaseURL
        } else if let lastHTMLBaseURL = navigator.lastLoadedHTML?.baseURL {
            rawURL = lastHTMLBaseURL
        } else if let pendingDataBaseURL = navigator.pendingDataLoad?.baseURL {
            rawURL = pendingDataBaseURL
        } else if let lastDataBaseURL = navigator.lastLoadedDataLoad?.baseURL {
            rawURL = lastDataBaseURL
        } else {
            rawURL = state.pageURL.absoluteString == "about:blank" ? nil : state.pageURL
        }
        return canonicalContentURLForReaderLoader(rawURL) ?? rawURL
    }
}

#if os(iOS)
extension WebView: UIViewControllerRepresentable {
    @MainActor
    private func makeWebView(
        config: WebViewConfig,
        coordinator: WebViewCoordinator
    ) -> EnhancedWKWebView {
        let createWebView = makeDetachedWebViewFactory(config: config)
        let web: EnhancedWKWebView
        if let resolvedWebViewPool {
            resolvedWebViewPool.setCreationClosureIfNeeded(createWebView)
            web = resolvedWebViewPool.dequeue(
                preferredContentID: poolContentID,
                createIfNeeded: createWebView
            )
        } else {
            web = createWebView()
        }
        
        web.buildMenu = buildMenu
        
        web.scrollView.delegate = coordinator
        coordinator.registerReturnOwner(for: web, pool: resolvedWebViewPool)
        
        return web
    }

    @MainActor
    private func configureWebView(
        _ webView: EnhancedWKWebView,
        controller: WebViewController,
        context: Context
    ) {
        if webView.navigationDelegate !== context.coordinator {
            webView.navigationDelegate = context.coordinator
        }
        context.coordinator.scheduleWebViewBinding(webView, paginationReason: "configure-webview")
        let resolvedContentRules = navigator.peekContentRulesBypass(for: webView) ? nil : config.contentRules
        if context.coordinator.lastUserScriptsContentController !== webView.configuration.userContentController {
            context.coordinator.lastUserScriptsContentController = webView.configuration.userContentController
            context.coordinator.lastInstalledScriptsSignature = webView.persistedUserScriptsSignature
        }
        applyCommonConfiguration(
            webView: webView,
            context: context,
            resolvedContentRules: resolvedContentRules
        )
        webView.allowsLinkPreview = true
        webView.uiDelegate = context.coordinator
        webView.scrollView.delegate = context.coordinator
        webView.buildMenu = buildMenu
        let nativeLookupHitTestingEnabled = config.nativeLookupHitTestingEnabled
        navigator.nativeLookupHitTesting.isEnabled = nativeLookupHitTestingEnabled
        webView.scrollView.contentInsetAdjustmentBehavior = config.adjustsScrollViewContentInsetsForSafeArea ? .always : .never
        webView.scrollView.isScrollEnabled = config.isScrollEnabled
#if os(iOS)
        webView.hidesTopScrollEdgeEffect = config.hidesTopScrollEdgeEffect
        applyTopScrollEdgeEffectHidden(config.hidesTopScrollEdgeEffect, to: webView)
#endif
        webView.isOpaque = config.isOpaque
        if #available(iOS 14.0, *) {
            let resolvedBackgroundColor: UIColor = config.usesSampledPageTopColorForUnderPageBackground
                && !manabiCanUseSampledPageTopColorBackground()
                ? (config.isOpaque ? .systemBackground : .clear)
                : UIColor(config.backgroundColor)
            webView.backgroundColor = resolvedBackgroundColor
        } else {
            webView.backgroundColor = .clear
        }
        if #available(iOS 14.0, *) {
            if let resolvedUnderPageColor = webView.resolvedUnderPageBackgroundColor(
                config: config,
                allowSampledPageTopColor: false
            ) {
                webView.scrollView.backgroundColor = resolvedUnderPageColor
            }
        } else {
            webView.scrollView.backgroundColor = .clear
        }
        webView.scrollView.isOpaque = config.isOpaque
        if #available(iOS 15.0, *) {
            webView.applyUnderPageBackgroundColor(config: config, allowSampledPageTopColor: false)
        }
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }

        updateUserScripts(
            webView: webView,
            coordinator: context.coordinator,
            forDomain: resolvedUserScriptDomain(for: webView),
            config: config
        )
        bindScriptCallerIfNeeded(to: webView, context: context)
        context.coordinator.textSelection = $textSelection
        controller.layoutCoordinator = context.coordinator
        context.coordinator.hostLayoutController = controller
        controller.configureWebTextSelectionScrollSuppression(
            isScrollEnabled: config.isScrollEnabled,
            isPaginated: config.paginationConfiguration.mode.isPaginated,
            reason: "configureWebView"
        )
        controller.setNativeLookupHitTestStore(navigator.nativeLookupHitTesting)
        controller.setSlideNavigator(navigator)
        controller.setNativeLookupHitTestingEnabled(
            nativeLookupHitTestingEnabled,
            reason: "configureWebView"
        )
        controller.setSlideContainerCornerRadii(containerCornerRadii)
        refreshDarkModeSetting(webView: webView)
        controller.syncSlideOverlayAppearance(from: webView)
        applyVisualConfiguration(
            webView: webView,
            containerView: controller.view,
            coordinator: context.coordinator
        )
    }

    @MainActor
    private func bindScriptCallerIfNeeded(
        to webView: EnhancedWKWebView,
        context: Context
    ) {
        context.coordinator.updateScriptCaller(scriptCaller)
        guard !context.coordinator.hasScriptCallerBinding(for: webView) else { return }
        context.coordinator.installScriptCallerBinding(
            for: webView,
            asyncCaller: { @MainActor [weak webView] js, args, frame, world in
                guard let webView else {
                    throw ScriptCallerError.evaluationTimedOut
                }
                let resolvedWorld = world ?? .page
                if let args {
                    let value = try await webView.callAsyncJavaScriptUsingCompletionHandler(
                        js,
                        arguments: args,
                        in: frame,
                        contentWorld: resolvedWorld
                    )
                    return WebViewScriptCaller.JavaScriptEvaluationResult(value)
                } else {
                    let result = try await webView.callAsyncJavaScriptUsingCompletionHandler(
                        js,
                        in: frame,
                        contentWorld: resolvedWorld
                    )
                    return WebViewScriptCaller.JavaScriptEvaluationResult(result)
                }
            },
            unsafeCaller: nil,
            snapshotCapture: makeWebViewSnapshotCapture(for: webView),
            coordinateOriginInWindow: { @MainActor [weak webView] in
                webView.flatMap(webViewCoordinateOriginInWindow)
            }
        )
    }
    
    @MainActor
    private func installLifecycleCallbacks(
        on controller: WebViewController,
        context: Context
    ) {
        controller.onViewDidAppear = { [weak coordinator = context.coordinator, weak controller] in
            guard let coordinator, let controller else { return }
            coordinator.cancelPendingWebViewUnload()
            #if DEBUG && os(iOS)
            let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
            print("# LOOKUPPERF", timestamp, "webview.viewDidAppear url=\(controller.webView.url?.absoluteString ?? "<nil>")")
#endif
            if coordinator.prepareForReloadIfNeeded(controller: controller) {
                coordinator.navigator.prepareForReloadAfterReattach()
                let newWebView = makeWebView(config: config, coordinator: coordinator)
                coordinator.navigator.logCompetingOperationIfNeeded(
                    "replaceWebView",
                    metadata: [
                        "newWebViewID": readerLoadObjectIDString(newWebView),
                        "oldWebViewID": readerLoadObjectIDString(controller.webView)
                    ]
                )
                controller.replaceWebView(newWebView)
                configureWebView(newWebView, controller: controller, context: context)
            }
        }
        controller.onViewWillDisappear = { [weak controller] in
            guard let controller else { return }
#if DEBUG && os(iOS)
            let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
            print("# LOOKUPPERF", timestamp, "webview.viewWillDisappear url=\(controller.webView.url?.absoluteString ?? "<nil>")")
#endif
        }
        controller.onWillAttachToParent = { [weak coordinator = context.coordinator] in
            coordinator?.cancelPendingWebViewUnload()
        }
        controller.onDidDetachFromParent = { [weak coordinator = context.coordinator, weak controller] in
            guard let coordinator, let controller else { return }
            guard coordinator.lifecycleConfig.unloadOnlyWhenRemovedFromHierarchy else { return }
            coordinator.unloadWebViewIfNeeded(controller: controller)
        }
        controller.onViewDidDisappear = { [weak coordinator = context.coordinator, weak controller] in
            guard let coordinator, let controller else { return }
#if DEBUG && os(iOS)
            let timestamp = String(format: "%.3f", Date().timeIntervalSince1970)
            print("# LOOKUPPERF", timestamp, "webview.viewDidDisappear url=\(controller.webView.url?.absoluteString ?? "<nil>")")
#endif
            guard !coordinator.lifecycleConfig.unloadOnlyWhenRemovedFromHierarchy else { return }
            coordinator.unloadWebViewIfNeeded(controller: controller)
        }
    }

    @MainActor
    public func makeUIViewController(context: Context) -> WebViewController {
        // See: https://stackoverflow.com/questions/25200116/how-to-show-the-inspector-within-your-wkwebview-based-desktop-app
        //        preferences.setValue(true, forKey: "developerExtrasEnabled")

        let webView = makeWebView(config: config, coordinator: context.coordinator)
        let controller = WebViewController(webView: webView)
        configureWebView(webView, controller: controller, context: context)
        context.coordinator.markSnapshotRestoreIfNeeded()
        context.coordinator.applyCachedSnapshotIfAvailable(controller: controller)
        installLifecycleCallbacks(on: controller, context: context)
        return controller
    }
    
    @MainActor
    public func updateUIViewController(_ controller: WebViewController, context: Context) {
        updateCoordinatorBindings(context: context)
        installLifecycleCallbacks(on: controller, context: context)

        let nativeLookupHitTestingEnabled = config.nativeLookupHitTestingEnabled
        navigator.nativeLookupHitTesting.isEnabled = nativeLookupHitTestingEnabled
        if let resolvedWebViewPool {
            resolvedWebViewPool.attachWarmShelfIfNeeded(to: controller.view.window)
        }
        context.coordinator.applyCachedSnapshotIfAvailable(controller: controller)
        guard let mountedWebView = context.coordinator.mountedWebView(for: controller) else { return }

        controller.setNativeLookupHitTestStore(navigator.nativeLookupHitTesting)
        controller.setSlideNavigator(navigator)
        controller.setNativeLookupHitTestingEnabled(
            nativeLookupHitTestingEnabled,
            reason: "updateUIViewController"
        )
        controller.setSlideContainerCornerRadii(containerCornerRadii)
        controller.syncSlideOverlayAppearance(from: mountedWebView)
#if DEBUG
        let requestedAt = context.coordinator.navigator.readerLoadRequestedAt
        let provisionalStartedAt = context.coordinator.navigator.readerLoadProvisionalStartedAt
        let committedAt = context.coordinator.navigator.readerLoadCommittedAt
        let requestedBeforeProvisional = requestedAt != nil && provisionalStartedAt == nil
        let requestedAfterProvisionalBeforeCommit = requestedAt != nil && provisionalStartedAt != nil && committedAt == nil
        if readerLoadVerboseUIViewControllerLoggingEnabled && (requestedBeforeProvisional || requestedAfterProvisionalBeforeCommit) {
            readerLoadLog(
                "webView.host.updateUIViewController",
                [
                    "currentURL": mountedWebView.url?.absoluteString ?? "nil",
                    "elapsedSinceIssued": readerLoadElapsedString(since: context.coordinator.navigator.readerLoadIssuedAt),
                    "elapsedSinceRequested": readerLoadElapsedString(since: context.coordinator.navigator.readerLoadRequestedAt),
                    "hasSuperview": "\(mountedWebView.superview != nil)",
                    "hasWindow": "\(mountedWebView.window != nil)",
                    "sceneState": readerLoadSceneStateString(for: mountedWebView),
                    "webViewID": readerLoadObjectIDString(mountedWebView)
                ]
            )
        }
        if let requestedAt, requestedBeforeProvisional {
            let waitElapsed = Date().timeIntervalSince(requestedAt)
            if waitElapsed >= readerLoadIssueGapWarningThreshold,
               !context.coordinator.navigator.didLogHostPreProvisionalForCurrentRequest {
                context.coordinator.navigator.didLogHostPreProvisionalForCurrentRequest = true
                let correlationBaseline = context.coordinator.navigator.readerLoadIssuedAt ?? context.coordinator.navigator.readerLoadRequestedAt
                let requestURLString = context.coordinator.navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                let internalSchemeStartGap = context.coordinator.navigator.readerLoadRequestedURL.flatMap { requestedURL in
                    readerLoadCorrelationTimestamp(
                        forKey: internalReaderLoaderStartedAtKeyPrefix + requestedURL.absoluteString,
                        baseline: correlationBaseline,
                        now: Date()
                    )
                }.map { String(format: "%.3fs", Date().timeIntervalSince($0)) } ?? "nil"
                readerLoadLog(
                    "webView.host.loaderPhase.preProvisional",
                    [
                        "elapsedSinceRequested": String(format: "%.3fs", waitElapsed),
                        "estimatedProgress": String(format: "%.3f", mountedWebView.estimatedProgress),
                        "hasSuperview": "\(mountedWebView.superview != nil)",
                        "hasWindow": "\(mountedWebView.window != nil)",
                        "internalSchemeStartGap": internalSchemeStartGap,
                        "isLoading": "\(mountedWebView.isLoading)",
                        "requestURL": requestURLString,
                        "sceneState": readerLoadSceneStateString(for: mountedWebView),
                        "webViewID": readerLoadObjectIDString(mountedWebView)
                    ]
                )
            }
        }
        if let provisionalStartedAt, requestedAfterProvisionalBeforeCommit {
            let waitElapsed = Date().timeIntervalSince(provisionalStartedAt)
            if waitElapsed >= readerLoadCommitGapWarningThreshold {
                let correlationBaseline = context.coordinator.navigator.readerLoadIssuedAt ?? context.coordinator.navigator.readerLoadRequestedAt
                let requestURLString = context.coordinator.navigator.readerLoadRequestedURL?.absoluteString ?? "nil"
                let internalSchemeResponseGap = context.coordinator.navigator.readerLoadRequestedURL.flatMap { requestedURL in
                    readerLoadCorrelationTimestamp(
                        forKey: internalReaderLoaderResponseAtKeyPrefix + requestedURL.absoluteString,
                        baseline: correlationBaseline,
                        now: Date()
                    )
                }.map { String(format: "%.3fs", Date().timeIntervalSince($0)) } ?? "nil"
                let internalSchemeDataGap = context.coordinator.navigator.readerLoadRequestedURL.flatMap { requestedURL in
                    readerLoadCorrelationTimestamp(
                        forKey: internalReaderLoaderDataAtKeyPrefix + requestedURL.absoluteString,
                        baseline: correlationBaseline,
                        now: Date()
                    )
                }.map { String(format: "%.3fs", Date().timeIntervalSince($0)) } ?? "nil"
                let internalSchemeFinishGap = context.coordinator.navigator.readerLoadRequestedURL.flatMap { requestedURL in
                    readerLoadCorrelationTimestamp(
                        forKey: internalReaderLoaderFinishedAtKeyPrefix + requestedURL.absoluteString,
                        baseline: correlationBaseline,
                        now: Date()
                    )
                }.map { String(format: "%.3fs", Date().timeIntervalSince($0)) } ?? "nil"
                readerLoadLog(
                    "webView.host.loaderPhase.postProvisionalPreCommit",
                    [
                        "currentURL": mountedWebView.url?.absoluteString ?? "nil",
                        "elapsedSinceProvisionalStart": String(format: "%.3fs", waitElapsed),
                        "estimatedProgress": String(format: "%.3f", mountedWebView.estimatedProgress),
                        "hasSuperview": "\(mountedWebView.superview != nil)",
                        "hasWindow": "\(mountedWebView.window != nil)",
                        "internalSchemeDataGap": internalSchemeDataGap,
                        "internalSchemeFinishGap": internalSchemeFinishGap,
                        "internalSchemeResponseGap": internalSchemeResponseGap,
                        "isLoading": "\(mountedWebView.isLoading)",
                        "requestURL": requestURLString,
                        "sceneState": readerLoadSceneStateString(for: mountedWebView),
                        "webViewID": readerLoadObjectIDString(mountedWebView)
                    ]
                )
            }
        }
#endif
        updateCoordinatorBindings(context: context)
        bindScriptCallerIfNeeded(to: controller.webView, context: context)

        let resolvedContentRules = navigator.peekContentRulesBypass(for: controller.webView) ? nil : config.contentRules
        applyCommonConfiguration(
            webView: mountedWebView,
            context: context,
            resolvedContentRules: resolvedContentRules
        )

        refreshDarkModeSetting(webView: mountedWebView)
        controller.syncSlideOverlayAppearance(from: mountedWebView)

        updateUserScripts(
            webView: controller.webView,
            coordinator: context.coordinator,
            forDomain: resolvedUserScriptDomain(for: mountedWebView),
            config: config
        )
        //        controller.webView.setValue(drawsBackground, forKey: "drawsBackground")


        mountedWebView.buildMenu = buildMenu
        if mountedWebView.scrollView.bounces != bounces {
            mountedWebView.scrollView.bounces = bounces
        }
        if mountedWebView.scrollView.alwaysBounceVertical != bounces {
            mountedWebView.scrollView.alwaysBounceVertical = bounces
        }
        let contentInsetAdjustmentBehavior: UIScrollView.ContentInsetAdjustmentBehavior =
            config.adjustsScrollViewContentInsetsForSafeArea ? .always : .never
        if mountedWebView.scrollView.contentInsetAdjustmentBehavior != contentInsetAdjustmentBehavior {
            mountedWebView.scrollView.contentInsetAdjustmentBehavior = contentInsetAdjustmentBehavior
        }
        controller.configureWebTextSelectionScrollSuppression(
            isScrollEnabled: config.isScrollEnabled,
            isPaginated: config.paginationConfiguration.mode.isPaginated,
            reason: "updateUIViewController"
        )
#if os(iOS)
        if mountedWebView.hidesTopScrollEdgeEffect != config.hidesTopScrollEdgeEffect {
            mountedWebView.hidesTopScrollEdgeEffect = config.hidesTopScrollEdgeEffect
            applyTopScrollEdgeEffectHidden(config.hidesTopScrollEdgeEffect, to: mountedWebView)
        }
#endif
        applyVisualConfiguration(
            webView: mountedWebView,
            containerView: controller.view,
            coordinator: context.coordinator
        )
        controller.configureHostLayout(
            obscuredInsets: UIEdgeInsets(top: obscuredInsets.top, left: obscuredInsets.leading,
                bottom: obscuredInsets.bottom, right: obscuredInsets.trailing),
            pageURL: state.pageURL
        )
    }
    
    public static func dismantleUIViewController(_ controller: WebViewController, coordinator: WebViewCoordinator) {
        controller.clearSnapshotOverlay()
        coordinator.cancelPendingWebViewUnload()
        let wasAlreadyUnloaded = controller.isWebViewUnloaded
        controller.terminalizeLifecycleOwnership()
        guard !wasAlreadyUnloaded else { return }

        let webView = controller.webView
        coordinator.tearDownBindingsForDetachedWebView(webView)
        if let pool = coordinator.returnPool(for: webView) {
            controller.detachWebView()
            guard coordinator.returnWebView(
                webView,
                to: pool,
                resetURL: coordinator.lifecycleConfig.idleLoadURL
            ) else {
                assertionFailure("WebView dismantle lost its exact pool return owner")
                return
            }
        } else {
            coordinator.releaseUnpooledWebViewOwner(webView)
            controller.view.subviews.forEach { $0.removeFromSuperview() }
        }
    }
}
#endif

#if os(macOS)
private final class NativeLookupHitTestOverlayNSView: NSView {
    private enum PressedSegmentStyle {
        static let pressedStrokeAlpha: CGFloat = 0.8
        static let strokeWidth: CGFloat = 1
        static let cornerRadius: CGFloat = 5
        static let inset: CGFloat = 0.5
        static let lookupAttachmentTopExpansion: CGFloat = 0
    }

    weak var store: WebViewNativeLookupHitTestStore?
    private let pressedSegmentLayer = CAShapeLayer()
    private var clearPressedSegmentWorkItem: DispatchWorkItem?
    private var pressedSegmentElementID: String?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        pressedSegmentLayer.fillColor = NSColor.clear.cgColor
        pressedSegmentLayer.lineWidth = PressedSegmentStyle.strokeWidth
        pressedSegmentLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(PressedSegmentStyle.pressedStrokeAlpha).cgColor
        pressedSegmentLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(pressedSegmentLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        pressedSegmentLayer.frame = bounds
    }

    func showPressedTarget(_ target: WebViewNativeLookupHitTarget) {
        clearPressedSegmentWorkItem?.cancel()
        clearPressedSegmentWorkItem = nil
        pressedSegmentElementID = target.elementID
        let path = CGMutablePath()
        for rect in target.projectedRectsForCurrentHitTestOverlay {
            let visualRect = Self.pressVisualRect(for: rect)
            let strokeRect = visualRect.insetBy(dx: PressedSegmentStyle.inset, dy: PressedSegmentStyle.inset)
            let radius = min(PressedSegmentStyle.cornerRadius, strokeRect.width / 2, strokeRect.height / 2)
            path.addRoundedRect(in: strokeRect, cornerWidth: radius, cornerHeight: radius)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pressedSegmentLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(PressedSegmentStyle.pressedStrokeAlpha).cgColor
        pressedSegmentLayer.path = path
        pressedSegmentLayer.opacity = 1
        CATransaction.commit()
    }

    private static func pressVisualRect(for rect: CGRect) -> CGRect {
        var visualRect = rect
        visualRect.origin.y -= PressedSegmentStyle.lookupAttachmentTopExpansion
        visualRect.size.height += PressedSegmentStyle.lookupAttachmentTopExpansion
        return visualRect
    }

    func clearPressedTarget() {
        clearPressedSegmentWorkItem?.cancel()
        clearPressedSegmentWorkItem = nil
        clearPressedTargetImmediately()
    }

    func clearPressedTarget(after delay: TimeInterval) {
        clearPressedSegmentWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.clearPressedTargetImmediately()
        }
        clearPressedSegmentWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func clearPressedTarget(matching elementID: String?) {
        guard elementID == nil || pressedSegmentElementID == elementID else { return }
        clearPressedTarget()
    }

    private func clearPressedTargetImmediately() {
        pressedSegmentElementID = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pressedSegmentLayer.path = nil
        pressedSegmentLayer.opacity = 0
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Stay transparent to AppKit hit-testing so drags, right-clicks, and
        // scroll-wheel events flow straight to WKWebView (matching iOS).
        nil
    }
}

private final class NativeLookupHitTestClickGestureRecognizer: NSClickGestureRecognizer {
    private static let segmentClickPressedHandoffDuration: TimeInterval = 0.16

    weak var store: WebViewNativeLookupHitTestStore?
    weak var coordinateView: NativeLookupHitTestOverlayNSView?
    private weak var interactionStore: WebViewNativeLookupHitTestStore?
    private weak var pressedOverlay: NativeLookupHitTestOverlayNSView?
    private var interactionTarget: WebViewNativeLookupHitTarget?
    private var interactionLookupID: UUID?
    private var mouseDownWasActiveTarget = false

    override func mouseDown(with event: NSEvent) {
        finishInteraction(clearPressedTarget: true)
        guard let targetView = coordinateView ?? view,
              let store,
              store.isEnabled else {
            state = .failed
            return
        }
        let point = targetView.convert(event.locationInWindow, from: nil)
        let coordinateViewWindowOrigin = viewCoordinateOriginInWindow(targetView)
        guard let target = store.hitTarget(
            at: point,
            in: targetView.bounds.size,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ) else {
            state = .failed
            return
        }
        interactionStore = store
        interactionTarget = target
        interactionLookupID = store.captureActiveLookupInteractionID()
        pressedOverlay = coordinateView ?? (view as? NativeLookupHitTestOverlayNSView)
        mouseDownWasActiveTarget = store.matchesActiveLookupTarget(target)
        store.beginNativeTouchStream(on: target)
        if store.showsPressedTargetOverlay {
            pressedOverlay?.showPressedTarget(target)
        } else {
            pressedOverlay?.clearPressedTarget()
        }
        super.mouseDown(with: event)
    }

    @MainActor
    @discardableResult
    func completeRecognizedClick(in coordinateView: NSView) -> Bool {
        guard state == .ended,
              let interactionStore,
              store === interactionStore,
              let target = interactionTarget,
              interactionStore.isCapturedNativeTouchCurrent(
                target,
                lookupInteractionID: interactionLookupID
              ) else {
            finishInteraction(clearPressedTarget: true)
            return false
        }

        let didComplete: Bool
        if mouseDownWasActiveTarget {
            interactionStore.dismissActiveLookupFromActiveTargetTap(target)
            didComplete = true
        } else {
            let point = location(in: coordinateView)
            let coordinateViewWindowOrigin = viewCoordinateOriginInWindow(coordinateView)
            didComplete = interactionStore.handleTap(
                on: target,
                at: point,
                in: coordinateView.bounds.size,
                coordinateViewWindowOrigin: coordinateViewWindowOrigin
            )
        }

        if didComplete, !mouseDownWasActiveTarget {
            pressedOverlay?.clearPressedTarget(after: Self.segmentClickPressedHandoffDuration)
        } else {
            pressedOverlay?.clearPressedTarget()
        }
        finishInteraction(clearPressedTarget: false)
        return didComplete
    }

    private func finishInteraction(clearPressedTarget: Bool) {
        interactionStore?.finishNativeTouchStream(reason: "macClickInteractionFinished")
        if clearPressedTarget {
            pressedOverlay?.clearPressedTarget()
        }
        interactionStore = nil
        interactionTarget = nil
        interactionLookupID = nil
        mouseDownWasActiveTarget = false
        pressedOverlay = nil
    }

    @MainActor
    func cancelForExternalInteraction(reason _: String) {
        finishInteraction(clearPressedTarget: true)
        if state == .possible {
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        finishInteraction(clearPressedTarget: true)
    }
}

public final class WebViewHostNSView: NSView, EBookNativeSlideHost {
    let webView: EnhancedWKWebView
    private let slideTransitionOverlayView = SlideTransitionOverlayNSView()
    private var ebookSlideCoordinator: EBookNativeSlideCoordinator?
    private let nativeLookupHitTestOverlayView = NativeLookupHitTestOverlayNSView()
    private lazy var nativeLookupHitTestGestureRecognizer = NativeLookupHitTestClickGestureRecognizer(
        target: self,
        action: #selector(handleNativeLookupHitTestClick(_:))
    )
    private weak var nativeLookupHitTestStore: WebViewNativeLookupHitTestStore?
    private var lastKnownWebViewSize: CGSize = .zero
    private var lastKnownBackingScale: CGFloat = 0
    var isWebViewUnloaded = false
    var hasSnapshotOverlay: Bool { false }

    public override var isFlipped: Bool { true }

    init(webView: EnhancedWKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        attachWebView()
        installNativeLookupHitTestGestureRecognizer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        guard !isWebViewUnloaded else { return }
        let size = webView.bounds.size
        if size.width > 1, size.height > 1 {
            let previousSize = lastKnownWebViewSize
            lastKnownWebViewSize = size
            if previousSize.width > 1, previousSize.height > 1,
               abs(size.width - previousSize.width) > 0.5 || abs(size.height - previousSize.height) > 0.5 {
                ebookSlideCoordinator?.handleViewportResize(newSize: size)
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            lastKnownBackingScale = window.backingScaleFactor
            ebookSlideCoordinator?.handleViewDidAppear()
        } else {
            ebookSlideCoordinator?.handleViewDidDisappear()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window else { return }
        let scale = window.backingScaleFactor
        if lastKnownBackingScale > 0, abs(scale - lastKnownBackingScale) > 0.01 {
            lastKnownBackingScale = scale
            ebookSlideCoordinator?.handleBackingScaleChanged()
        } else {
            lastKnownBackingScale = scale
        }
    }

    @MainActor
    private func ensureSlideCoordinator() -> EBookNativeSlideCoordinator {
        if let existing = ebookSlideCoordinator {
            return existing
        }
        let coordinator = EBookNativeSlideCoordinator(
            host: self,
            overlayView: slideTransitionOverlayView
        )
        ebookSlideCoordinator = coordinator
        return coordinator
    }

    @MainActor
    func handleEBookSlideControllerMessage(_ body: [String: Any], from sourceWebView: EnhancedWKWebView) {
        guard !isWebViewUnloaded, sourceWebView === webView else { return }
        ensureSlideCoordinator().handleMessage(body, webView: sourceWebView)
    }

    @MainActor
    func invalidateEBookSlideController(reason: String) {
        ebookSlideCoordinator?.resetForWebViewChange(reason: reason)
    }

    @MainActor
    var isNativeLookupPresentedForSlide: Bool {
        nativeLookupHitTestStore?.hasActiveLookupForInteraction == true
    }

    @MainActor
    var shouldSuppressSlidePageTurnForLookup: Bool {
        nativeLookupHitTestStore?.isLookupDismissalPaginationSuppressed == true
            || isNativeLookupPresentedForSlide
    }

    @MainActor
    var shouldSuppressSideButtonPageTurnForLookup: Bool {
        nativeLookupHitTestStore?.shouldSuppressSideButtonPageTurnForNativeLookup == true
            || isNativeLookupPresentedForSlide
    }

    @MainActor
    var shouldSuppressUnhandledTapForSlideInteraction: Bool {
        ebookSlideCoordinator?.shouldSuppressUnhandledTap == true
    }

    @MainActor
    func cancelNativeLookupForSlidePageTurn() {
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(reason: "slidePageTurn")
    }

    @MainActor
    func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink? {
        guard slideTransitionOverlayView.window != nil || window != nil else { return nil }
        return slideTransitionOverlayView.displayLink(target: target, selector: selector)
    }

    @MainActor
    func teardownSlideCoordinator() {
        isWebViewUnloaded = true
        ebookSlideCoordinator?.teardown()
        ebookSlideCoordinator = nil
    }

    @MainActor
    func teardownNativeLookupHitTest() {
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(
            reason: "nativeLookup.dismantleNSView"
        )
        nativeLookupHitTestGestureRecognizer.store = nil
        nativeLookupHitTestGestureRecognizer.coordinateView = nil
        if nativeLookupHitTestGestureRecognizer.view === webView {
            webView.removeGestureRecognizer(nativeLookupHitTestGestureRecognizer)
        }
        nativeLookupHitTestStore?.onPressedTargetHandoffCompleted = nil
        nativeLookupHitTestStore?.onExternalTouchInteractionCancelled = nil
        nativeLookupHitTestStore?.onLookupDismissedForPaginationSuppression = nil
        nativeLookupHitTestStore?.onWebTextSelectionActiveChanged = nil
        nativeLookupHitTestOverlayView.store = nil
        nativeLookupHitTestStore = nil
    }

    @MainActor
    func setNativeLookupHitTestStore(_ store: WebViewNativeLookupHitTestStore) {
        guard nativeLookupHitTestStore !== store else { return }
        if let previousStore = nativeLookupHitTestStore {
            nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(
                reason: "nativeLookup.storeReplacement"
            )
            guard nativeLookupHitTestStore === previousStore else { return }
            previousStore.onPressedTargetHandoffCompleted = nil
            previousStore.onExternalTouchInteractionCancelled = nil
            previousStore.onLookupDismissedForPaginationSuppression = nil
            previousStore.onWebTextSelectionActiveChanged = nil
        }
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestStore = store
        nativeLookupHitTestOverlayView.store = store
        nativeLookupHitTestGestureRecognizer.store = store
        store.onPressedTargetHandoffCompleted = { [weak self, weak store] elementID in
            guard let self, nativeLookupHitTestStore === store else { return }
            nativeLookupHitTestOverlayView.clearPressedTarget(matching: elementID)
        }
        store.onExternalTouchInteractionCancelled = { [weak self, weak store] reason in
            guard let self, nativeLookupHitTestStore === store else { return }
            nativeLookupHitTestOverlayView.clearPressedTarget()
            nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(reason: reason)
        }
        store.onLookupDismissedForPaginationSuppression = { [weak self, weak store] in
            guard let self, self.nativeLookupHitTestStore === store, !self.isWebViewUnloaded else { return }
            self.webView.evaluateJavaScript(
                WebViewNativeLookupHitTestStore.lookupDismissalPaginationSuppressionJS,
                completionHandler: nil
            )
        }
    }

    private func attachWebView() {
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: webView.topAnchor),
            leftAnchor.constraint(equalTo: webView.leftAnchor),
            bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            rightAnchor.constraint(equalTo: webView.rightAnchor)
        ])
        slideTransitionOverlayView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(slideTransitionOverlayView)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: slideTransitionOverlayView.topAnchor),
            leftAnchor.constraint(equalTo: slideTransitionOverlayView.leftAnchor),
            bottomAnchor.constraint(equalTo: slideTransitionOverlayView.bottomAnchor),
            rightAnchor.constraint(equalTo: slideTransitionOverlayView.rightAnchor)
        ])
        nativeLookupHitTestOverlayView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nativeLookupHitTestOverlayView)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: nativeLookupHitTestOverlayView.topAnchor),
            leftAnchor.constraint(equalTo: nativeLookupHitTestOverlayView.leftAnchor),
            bottomAnchor.constraint(equalTo: nativeLookupHitTestOverlayView.bottomAnchor),
            rightAnchor.constraint(equalTo: nativeLookupHitTestOverlayView.rightAnchor)
        ])
    }

    private func installNativeLookupHitTestGestureRecognizer() {
        nativeLookupHitTestGestureRecognizer.numberOfClicksRequired = 1
        nativeLookupHitTestGestureRecognizer.delaysPrimaryMouseButtonEvents = false
        nativeLookupHitTestGestureRecognizer.coordinateView = nativeLookupHitTestOverlayView
        webView.addGestureRecognizer(nativeLookupHitTestGestureRecognizer)
    }

    @objc private func handleNativeLookupHitTestClick(_ recognizer: NativeLookupHitTestClickGestureRecognizer) {
        _ = recognizer.completeRecognizedClick(in: nativeLookupHitTestOverlayView)
    }
}

extension WebView: NSViewRepresentable {
    @MainActor
    public func makeNSView(context: Context) -> WebViewHostNSView {
        let createWebView = makeDetachedWebViewFactory(
            config: config,
            drawsBackground: drawsBackground
        )
        if let resolvedWebViewPool {
            resolvedWebViewPool.setCreationClosureIfNeeded(createWebView)
        }

        let webView: EnhancedWKWebView
        if let resolvedWebViewPool {
            webView = resolvedWebViewPool.dequeue(
                preferredContentID: poolContentID,
                createIfNeeded: createWebView
            )
        } else {
            webView = createWebView()
        }
        context.coordinator.registerReturnOwner(for: webView, pool: resolvedWebViewPool)

        let resolvedContentRules = navigator.peekContentRulesBypass(for: webView) ? nil : config.contentRules
        applyCommonConfiguration(
            webView: webView,
            context: context,
            resolvedContentRules: resolvedContentRules
        )
        // Binding a fresh navigator can synchronously flush a queued HTML/data
        // navigation. Install scripts and their caller before that first load.
        bindScriptCallerIfNeeded(to: webView, context: context)
        installInitialMacUserScriptsAndBind(on: webView, coordinator: context.coordinator)
        let resolvedDrawsBackground = config.isOpaque ? drawsBackground : false
        webView.setValue(resolvedDrawsBackground, forKey: "drawsBackground")
        if #available(macOS 11.0, *) {
            webView.layer?.backgroundColor = NSColor(config.backgroundColor).cgColor
        } else {
            webView.layer?.backgroundColor = NSColor.clear.cgColor
        }
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        
        refreshDarkModeSetting(webView: webView)

        let hostView = WebViewHostNSView(webView: webView)
        context.coordinator.hostNSView = hostView
        navigator.nativeLookupHitTesting.isEnabled = config.nativeLookupHitTestingEnabled
        hostView.setNativeLookupHitTestStore(navigator.nativeLookupHitTesting)
        return hostView
    }

    @MainActor
    func installInitialMacUserScriptsAndBind(
        on webView: EnhancedWKWebView,
        coordinator: WebViewCoordinator
    ) {
        installInitialMacUserScripts(on: webView, coordinator: coordinator)
        coordinator.scheduleWebViewBinding(webView, paginationReason: "make-nsview")
    }

    @MainActor
    func installInitialMacUserScripts(
        on webView: EnhancedWKWebView,
        coordinator: WebViewCoordinator
    ) {
        if coordinator.lastUserScriptsContentController !== webView.configuration.userContentController {
            coordinator.lastUserScriptsContentController = webView.configuration.userContentController
            coordinator.lastInstalledScriptsSignature = webView.persistedUserScriptsSignature
        }
        updateUserScripts(
            webView: webView,
            coordinator: coordinator,
            forDomain: resolvedUserScriptDomain(for: webView),
            config: config
        )
    }

    @MainActor
    private func bindScriptCallerIfNeeded(
        to webView: EnhancedWKWebView,
        context: Context
    ) {
        context.coordinator.updateScriptCaller(scriptCaller)
        guard !context.coordinator.hasScriptCallerBinding(for: webView) else { return }
        context.coordinator.installScriptCallerBinding(
            for: webView,
            asyncCaller: { @MainActor [weak webView] (
                js: String,
                args,
                frame: WKFrameInfo?,
                world: WKContentWorld?
            ) async throws -> WebViewScriptCaller.JavaScriptEvaluationResult in
                guard let webView else {
                    throw ScriptCallerError.evaluationTimedOut
                }
                let resolvedWorld = world ?? .page
#if DEBUG
                let jsPrefix = js.prefix(120)
                let frameURL = frame?.request.url?.absoluteString ?? "nil"
                let isMainFrame = frame?.isMainFrame ?? true
                let currentURL = webView.url?.absoluteString ?? "nil"
                let startedAt = Date()
                print("# READER scriptCaller.call.start",
                      "url=\(currentURL)",
                      "frameURL=\(frameURL)",
                      "isMainFrame=\(isMainFrame)",
                      "world=\(String(describing: resolvedWorld.name))",
                      "args=\(args?.count ?? 0)",
                      "jsPrefix=\(jsPrefix)")
#endif
                do {
                    let value: Any?
                    if let args {
                        value = try await webView.callAsyncJavaScriptUsingCompletionHandler(
                            js,
                            arguments: args,
                            in: frame,
                            contentWorld: resolvedWorld
                        )
                    } else {
                        value = try await webView.callAsyncJavaScriptUsingCompletionHandler(
                            js,
                            in: frame,
                            contentWorld: resolvedWorld
                        )
                    }
#if DEBUG
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let typeDescription = value.map { String(describing: type(of: $0)) } ?? "nil"
                    let stringLength = (value as? String)?.count
                    print("# READER scriptCaller.call.finish",
                          "url=\(currentURL)",
                          "frameURL=\(frameURL)",
                          "isMainFrame=\(isMainFrame)",
                          "world=\(String(describing: resolvedWorld.name))",
                          "jsPrefix=\(jsPrefix)",
                          "type=\(typeDescription)",
                          "stringLength=\(stringLength.map(String.init) ?? "nil")",
                          String(format: "elapsed=%.3fs", elapsed))
#endif
                    return WebViewScriptCaller.JavaScriptEvaluationResult(value)
                } catch {
#if DEBUG
                    let elapsed = Date().timeIntervalSince(startedAt)
                    print("# READER scriptCaller.call.error",
                          "url=\(currentURL)",
                          "frameURL=\(frameURL)",
                          "isMainFrame=\(isMainFrame)",
                          "world=\(String(describing: resolvedWorld.name))",
                          "jsPrefix=\(jsPrefix)",
                          "error=\(error)",
                          String(format: "elapsed=%.3fs", elapsed))
#endif
                    throw error
                }
            },
            unsafeCaller: { @MainActor [weak webView] (
                js: String,
                frame: WKFrameInfo?,
                world: WKContentWorld?
            ) in
                guard let webView else { return }
                let resolvedWorld = world ?? .page
                webView.__evaluateJavaScript(
                    js,
                    inFrame: frame,
                    in: resolvedWorld,
                    completionHandler: nil
                )
            },
            snapshotCapture: makeWebViewSnapshotCapture(for: webView),
            coordinateOriginInWindow: { @MainActor [weak webView] in
                webView.flatMap(webViewCoordinateOriginInWindow)
            }
        )
    }

    @MainActor
    public func updateNSView(_ uiView: WebViewHostNSView, context: Context) {
        updateCoordinatorBindings(context: context)
        context.coordinator.hostNSView = uiView

        navigator.nativeLookupHitTesting.isEnabled = config.nativeLookupHitTestingEnabled
        uiView.setNativeLookupHitTestStore(navigator.nativeLookupHitTesting)
        let webView = uiView.webView

        bindScriptCallerIfNeeded(to: webView, context: context)

        let resolvedContentRules = navigator.peekContentRulesBypass(for: webView) ? nil : config.contentRules
        applyCommonConfiguration(
            webView: webView,
            context: context,
            resolvedContentRules: resolvedContentRules
        )

        updateUserScripts(
            webView: webView,
            coordinator: context.coordinator,
            forDomain: resolvedUserScriptDomain(for: webView),
            config: config
        )
        // Can't disable on macOS.
        //        uiView.scrollView.bounces = bounces
        //        uiView.scrollView.alwaysBounceVertical = bounces
        
        refreshDarkModeSetting(webView: webView)

        let resolvedDrawsBackground = config.isOpaque ? drawsBackground : false
        if (webView.value(forKey: "drawsBackground") as? Bool) != resolvedDrawsBackground {
            webView.setValue(resolvedDrawsBackground, forKey: "drawsBackground")
        }
        if #available(macOS 11.0, *) {
            let backgroundColor = NSColor(config.backgroundColor).cgColor
            if webView.layer?.backgroundColor != backgroundColor {
                webView.layer?.backgroundColor = backgroundColor
            }
        } else {
            let backgroundColor = NSColor.clear.cgColor
            if webView.layer?.backgroundColor != backgroundColor {
                webView.layer?.backgroundColor = backgroundColor
            }
        }
    }
    
    public static func dismantleNSView(_ nsView: WebViewHostNSView, coordinator: WebViewCoordinator) {
        nsView.teardownSlideCoordinator()
        nsView.teardownNativeLookupHitTest()
        if coordinator.hostNSView === nsView {
            coordinator.hostNSView = nil
        }
        let webView = nsView.webView
        coordinator.tearDownBindingsForDetachedWebView(webView)
        if let pool = coordinator.returnPool(for: webView) {
            webView.removeFromSuperview()
            guard coordinator.returnWebView(webView, to: pool, resetURL: nil) else {
                assertionFailure("WebView dismantle lost its exact pool return owner")
                return
            }
        } else {
            coordinator.releaseUnpooledWebViewOwner(webView)
            webView.removeFromSuperview()
        }
    }
}
#endif

extension WebView {
    /// Returns a pool-safe factory that captures only WebKit creation inputs.
    ///
    /// The pool can outlive the SwiftUI `WebView` value that installed it. Capturing
    /// that value here would also capture its navigator, bindings, callbacks, and
    /// `WebViewPrewarmer`, creating a retain cycle through the prewarmer's pool.
    @MainActor
    internal func makeDetachedWebViewFactory(
        config: WebViewConfig,
        drawsBackground: Bool = false
    ) -> () -> EnhancedWKWebView {
        let applicationNameForUserAgent = userAgent
        let resolvedWebsiteDataStore = websiteDataStore ?? WKWebsiteDataStore.default()
        let resolvedSchemeHandlers = schemeHandlers
#if os(macOS)
        let resolvedDrawsBackground = config.isOpaque ? drawsBackground : false
#endif

        return {
            let preferences = WKWebpagePreferences()
            preferences.allowsContentJavaScript = config.javaScriptEnabled

            let configuration = WKWebViewConfiguration()
            configuration.applicationNameForUserAgent = applicationNameForUserAgent
            configuration.defaultWebpagePreferences = preferences
            configuration.websiteDataStore = resolvedWebsiteDataStore
            configuration.processPool = webViewProcessPool
            configuration.mediaTypesRequiringUserActionForPlayback =
                config.mediaTypesRequiringUserActionForPlayback

#if os(iOS)
            if config.usesSampledPageTopColorForUnderPageBackground,
               manabiCanUseSampledPageTopColorBackground() {
                configuration.enableManabiPageTopColorSampling()
            }
            configuration.allowsInlineMediaPlayback = config.allowsInlineMediaPlayback
            configuration.dataDetectorTypes = config.dataDetectorsEnabled ? [.all] : []
#elseif os(macOS)
            configuration.setValue(resolvedDrawsBackground, forKey: "drawsBackground")
#endif

            for (urlSchemeHandler, urlScheme) in resolvedSchemeHandlers {
                configuration.setURLSchemeHandler(urlSchemeHandler, forURLScheme: urlScheme)
            }

            let webView = EnhancedWKWebView(frame: .zero, configuration: configuration)
            Self.applyDarkModeSetting(config.darkModeSetting, to: webView)
#if os(iOS)
            webView.isOpaque = config.isOpaque
            if #available(iOS 14.0, *) {
                let resolvedBackgroundColor: UIColor = config.usesSampledPageTopColorForUnderPageBackground
                    && !manabiCanUseSampledPageTopColorBackground()
                    ? (config.isOpaque ? .systemBackground : .clear)
                    : UIColor(config.backgroundColor)
                webView.backgroundColor = resolvedBackgroundColor
                if let resolvedUnderPageColor = webView.resolvedUnderPageBackgroundColor(
                    config: config,
                    allowSampledPageTopColor: false
                ) {
                    webView.scrollView.backgroundColor = resolvedUnderPageColor
                }
            } else {
                webView.backgroundColor = config.isOpaque ? .systemBackground : .clear
                webView.scrollView.backgroundColor = config.isOpaque ? .systemBackground : .clear
            }
            webView.scrollView.isOpaque = config.isOpaque
            webView.hidesTopScrollEdgeEffect = config.hidesTopScrollEdgeEffect
            applyTopScrollEdgeEffectHidden(config.hidesTopScrollEdgeEffect, to: webView)
            if #available(iOS 15.0, *) {
                webView.applyUnderPageBackgroundColor(
                    config: config,
                    allowSampledPageTopColor: false
                )
            }
#endif
            return webView
        }
    }

    private var resolvedWebViewPool: WebViewPool? {
        webViewPrewarmer?.pool ?? webViewPool
    }

    var userAgent: String {
        //        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"
        return "Version/18.4 Safari/605.1.15"
    }
    
    @MainActor
    func applyCommonConfiguration(
        webView: WKWebView,
        context: Context,
        resolvedContentRules: String?
    ) {
        refreshMessageHandlers(webView: webView, context: context)
        if context.coordinator.needsContentRulesApplication(
            resolvedContentRules,
            for: webView
        ) {
            refreshContentRules(
                webView: webView,
                coordinator: context.coordinator,
                contentRules: resolvedContentRules
            )
        }
        if webView.navigationDelegate !== context.coordinator {
            webView.navigationDelegate = context.coordinator
            if (webView.window != nil && webView.superview != nil)
                || ((webView as? EnhancedWKWebView)?.startupPreload != nil) {
                context.coordinator.navigator.handleWindowAttachmentChanged(webView: webView)
            }
        }
        if webView.uiDelegate !== context.coordinator {
            webView.uiDelegate = context.coordinator
        }
        if webView.pageZoom != config.pageZoom {
            webView.pageZoom = config.pageZoom
        }
        if webView.allowsBackForwardNavigationGestures != config.allowsBackForwardNavigationGestures {
            webView.allowsBackForwardNavigationGestures = config.allowsBackForwardNavigationGestures
        }
        context.coordinator.schedulePaginationConfigurationApply(reason: "apply-common-configuration", for: webView)
    }

    @MainActor
    func updateCoordinatorBindings(context: Context) {
        context.coordinator.config = config
        context.coordinator.messageHandlers = webViewMessageHandlers
        context.coordinator.onNavigationCommitted = onNavigationCommitted
        context.coordinator.onNavigationFinished = onNavigationFinished
        context.coordinator.onNavigationFailed = onNavigationFailed
        context.coordinator.onNavigationFailedWithDisposition = onNavigationFailedWithDisposition
        context.coordinator.onDocumentContextInvalidated = onDocumentContextInvalidated
        context.coordinator.onMainFrameDocument = onMainFrameDocument
        context.coordinator.onURLChanged = onURLChanged
        context.coordinator.onNavigationAction = onNavigationAction
        context.coordinator.onScrollBottomStateChanged = onScrollBottomStateChanged
        context.coordinator.shouldSuppressNativeDownwardNavigationHide = shouldSuppressNativeDownwardNavigationHide
#if os(iOS)
        if let webView = context.coordinator.navigator.webView {
            context.coordinator.installScrollBottomStateObservations(for: webView.scrollView)
        }
#endif
#if os(iOS)
        let unloadOwnershipChanged = context.coordinator.lifecycleConfig != lifecycleConfig
        if unloadOwnershipChanged || !lifecycleConfig.autoUnloadOnDisappear {
            context.coordinator.cancelPendingWebViewUnload()
        }
        context.coordinator.discardSnapshotPresentationIfContentIdentityChanged(
            to: lifecycleConfig.snapshotCacheKey
        )
#endif
        context.coordinator.webViewPool = resolvedWebViewPool
        context.coordinator.lifecycleConfig = lifecycleConfig
        if lifecycleConfig.idleLoadURL != nil {
            context.coordinator.navigator.attachFallbackURL = lifecycleConfig.idleLoadURL
        }
        context.coordinator.navigator.forceClearLoadingIndicatorsHandler = { [weak coordinator = context.coordinator] reason, pageURL in
            coordinator?.forceClearLoadingIndicators(reason: reason, pageURL: pageURL)
        }
        context.coordinator.hideNavigationDueToScroll = $hideNavigationDueToScroll
        context.coordinator.syncHideNavigationDueToScrollFromHost(hideNavigationDueToScroll)
        context.coordinator.textSelection = $textSelection
    }

    @MainActor
    func refreshDarkModeSetting(webView: WKWebView) {
        Self.applyDarkModeSetting(config.darkModeSetting, to: webView)
    }

    @MainActor
    private static func applyDarkModeSetting(_ setting: DarkModeSetting, to webView: WKWebView) {
#if os(iOS)
        let desiredStyle: UIUserInterfaceStyle
        switch setting {
        case .system:
            desiredStyle = .unspecified
        case .darkModeOverride:
            desiredStyle = .dark
        case .alwaysLightMode:
            desiredStyle = .light
        }
        if webView.overrideUserInterfaceStyle != desiredStyle {
            webView.overrideUserInterfaceStyle = desiredStyle
        }
#elseif os(macOS)
        let desiredAppearanceName: NSAppearance.Name?
        switch setting {
        case .system:
            desiredAppearanceName = nil
        case .darkModeOverride:
            desiredAppearanceName = .darkAqua
        case .alwaysLightMode:
            desiredAppearanceName = .aqua
        }
        if webView.appearance?.name != desiredAppearanceName {
            webView.appearance = desiredAppearanceName.flatMap(NSAppearance.init(named:))
        }
#endif
    }

    #if os(iOS)
    @MainActor
    func applyVisualConfiguration(
        webView: WKWebView,
        containerView: UIView?,
        coordinator: WebViewCoordinator
    ) {
        let configuredColor = UIColor(config.backgroundColor)
        guard coordinator.lastVisualConfigurationWebView !== webView
                || coordinator.lastVisualConfigurationColor?.isEqual(configuredColor) != true
                || coordinator.lastVisualConfigurationIsOpaque != config.isOpaque
                || coordinator.lastVisualConfigurationUsesSampledTopColor
                    != config.usesSampledPageTopColorForUnderPageBackground
                || coordinator.lastVisualConfigurationUsesReaderBackground
                    != config.usesConfiguredBackgroundForReaderDocuments
                || coordinator.lastVisualConfigurationDarkModeSetting
                    != config.darkModeSetting else {
            return
        }
        coordinator.lastVisualConfigurationWebView = webView
        coordinator.lastVisualConfigurationColor = configuredColor
        coordinator.lastVisualConfigurationIsOpaque = config.isOpaque
        coordinator.lastVisualConfigurationUsesSampledTopColor =
            config.usesSampledPageTopColorForUnderPageBackground
        coordinator.lastVisualConfigurationUsesReaderBackground =
            config.usesConfiguredBackgroundForReaderDocuments
        coordinator.lastVisualConfigurationDarkModeSetting = config.darkModeSetting
        webView.isOpaque = config.isOpaque
        webView.scrollView.isOpaque = config.isOpaque

        if #available(iOS 14.0, *) {
            let resolvedColor: UIColor = config.usesSampledPageTopColorForUnderPageBackground
                && !manabiCanUseSampledPageTopColorBackground()
                ? (config.isOpaque ? .systemBackground : .clear)
                : configuredColor
            webView.backgroundColor = resolvedColor
            if let resolvedUnderPageColor = webView.resolvedUnderPageBackgroundColor(
                config: config,
                allowSampledPageTopColor: false
            ) {
                webView.scrollView.backgroundColor = resolvedUnderPageColor
            }
            containerView?.backgroundColor = config.isOpaque ? nil : resolvedColor
            webView.applyConfiguredBackgroundForReaderDocumentIfNeeded(config: config, reason: "visual.apply")
        } else {
            let resolvedColor: UIColor = config.isOpaque ? .systemBackground : .clear
            webView.backgroundColor = resolvedColor
            webView.scrollView.backgroundColor = resolvedColor
            containerView?.backgroundColor = config.isOpaque ? nil : resolvedColor
        }

        if #available(iOS 15.0, *) {
            webView.applyUnderPageBackgroundColor(config: config, allowSampledPageTopColor: false)
        }
    }
    #endif
    
    @MainActor
    func refreshContentRules(
        webView sourceWebView: WKWebView,
        coordinator: WebViewCoordinator,
        contentRules requestedContentRules: String?
    ) {
        let contentRules = normalizedWebViewContentRules(requestedContentRules)
        let appliedContentRules = coordinator.appliedContentRules(for: sourceWebView)
        let cachedRuleList = contentRules.flatMap { coordinator.compiledContentRules[$0] }
        let pendingContentRules: String? = if contentRules != nil,
                                              contentRules != appliedContentRules,
                                              cachedRuleList == nil {
            contentRules
        } else {
            nil
        }
        guard let applicationGeneration = coordinator.beginContentRulesApplication(
            for: sourceWebView,
            pendingContentRules: pendingContentRules
        ) else { return }

        // A changed pending request still needs to supersede its old owner, but
        // reverting to the already-installed rules requires no WebKit mutation.
        if appliedContentRules == contentRules {
            coordinator.finishContentRulesApplication(
                applicationGeneration,
                for: sourceWebView
            )
            return
        }

        let userContentController = sourceWebView.configuration.userContentController

        // Keep the currently installed policy active until the uncached
        // replacement has compiled successfully. A failed or superseded compile
        // must not create a content-blocking gap.
        if let contentRules, cachedRuleList == nil {
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "ContentBlockingRules",
                encodedContentRuleList: contentRules
            ) { [weak coordinator, weak sourceWebView, weak userContentController] ruleList, error in
                Task { @MainActor in
                    guard let coordinator,
                          let sourceWebView,
                          coordinator.acceptsContentRulesApplication(
                            applicationGeneration,
                            for: sourceWebView
                          ) else {
                        return
                    }
                    defer {
                        coordinator.finishContentRulesApplication(
                            applicationGeneration,
                            for: sourceWebView
                        )
                    }
                    guard let userContentController,
                          sourceWebView.configuration.userContentController === userContentController else {
                        return
                    }
                    guard let ruleList else {
                        if let error {
#if DEBUG
                            print("# contentRules.compile error", error)
#endif
                        }
                        return
                    }
                    userContentController.removeAllContentRuleLists()
                    userContentController.add(ruleList)
                    coordinator.compiledContentRules[contentRules] = ruleList
                    coordinator.recordAppliedContentRules(contentRules, for: sourceWebView)
                }
            }
            return
        }

        userContentController.removeAllContentRuleLists()
        coordinator.recordAppliedContentRules(nil, for: sourceWebView)

        if let contentRules, let cachedRuleList {
            guard coordinator.acceptsContentRulesApplication(
                applicationGeneration,
                for: sourceWebView
            ) else { return }
            userContentController.add(cachedRuleList)
            coordinator.recordAppliedContentRules(contentRules, for: sourceWebView)
        }
        coordinator.finishContentRulesApplication(
            applicationGeneration,
            for: sourceWebView
        )
    }

    /// Refreshes the WKScriptMessageHandlers for the WebView.
    /// - Note: `systemMessageHandlers` are constant and never change.
    ///         Only the environment's handler names are dynamic.
    /// - Performance: This function avoids unnecessary Set creation or handler updates if nothing changed.
    @MainActor
    func refreshMessageHandlers(webView sourceWebView: WKWebView, context: Context) {
        guard let sourceWebView = sourceWebView as? EnhancedWKWebView else { return }
        let environmentHandlerNames = webViewMessageHandlers.handlers.keys
        context.coordinator.reconcileMessageHandlers(
            on: sourceWebView,
            requiredHandlers: Set(Self.systemMessageHandlers).union(environmentHandlerNames),
            environmentHandlerNames: environmentHandlerNames
        )
    }

    @MainActor
    func updateUserScripts(webView sourceWebView: WKWebView, coordinator: WebViewCoordinator, forDomain domain: URL?, config: WebViewConfig) {
        let userContentController = sourceWebView.configuration.userContentController
        let candidates = config.userScriptsProvider?(domain) ?? config.userScripts
        let scripts = candidates.filter { $0.applies(to: domain) }
        let allScripts = Self.systemScripts + scripts
        let installedScriptsSignature = allScripts
            .map(\.configurationSignatureComponent)
            .joined(separator: "||")

        let enhancedWebView = sourceWebView as? EnhancedWKWebView
        if (coordinator.lastUserScriptsContentController === userContentController
                && coordinator.lastInstalledScriptsSignature == installedScriptsSignature)
            || (coordinator.lastUserScriptsContentController == nil
                && enhancedWebView?.persistedUserScriptsSignature == installedScriptsSignature) {
            coordinator.lastUserScriptsContentController = userContentController
            coordinator.lastInstalledScriptsSignature = installedScriptsSignature
            enhancedWebView?.persistedUserScriptsSignature = installedScriptsSignature
            return
        }

        if allScripts.isEmpty && !userContentController.userScripts.isEmpty {
            userContentController.removeAllUserScripts()
            coordinator.lastUserScriptsContentController = userContentController
            coordinator.lastInstalledScriptsSignature = nil
            (sourceWebView as? EnhancedWKWebView)?.persistedUserScriptsSignature = nil
            return
        }
        
        // WKUserScript exposes its configured content world only through its
        // initializer. The persisted signature above is therefore the sole
        // exact comparison. If it differs, replace the complete owned set.
        if coordinator.lastInstalledScriptsSignature != installedScriptsSignature
            || coordinator.lastUserScriptsContentController !== userContentController {
            userContentController.removeAllUserScripts()
            for var script in allScripts {
                userContentController.addUserScript(script.webKitUserScript)
            }
        }
        coordinator.lastUserScriptsContentController = userContentController
        if coordinator.lastInstalledScriptsSignature != installedScriptsSignature {
#if DEBUG
            debugPrint("# READER userScripts.applied", "count=\(allScripts.count)", "pageURL=\(domain?.absoluteString ?? "<nil>")")
#endif
            coordinator.lastInstalledScriptsSignature = installedScriptsSignature
        }
        (sourceWebView as? EnhancedWKWebView)?.persistedUserScriptsSignature = installedScriptsSignature
    }

    @MainActor
    public static func installStartupUserScripts(
        _ userScripts: [WebViewUserScript],
        forDomain domain: URL?,
        on webView: EnhancedWKWebView
    ) {
        let userContentController = webView.configuration.userContentController
        var scripts = userScripts.filter { $0.applies(to: domain) }
        let allScripts = systemScripts + scripts
        let installedScriptsSignature = allScripts
            .map(\.configurationSignatureComponent)
            .joined(separator: "||")
        userContentController.removeAllUserScripts()
        for var script in allScripts {
            userContentController.addUserScript(script.webKitUserScript)
        }
        webView.persistedUserScriptsSignature = installedScriptsSignature
    }

    @MainActor static let systemScripts = [
        WebViewTrustedUserActionBroker.userScript,
        WebViewBackgroundStatusUserScript().userScript,
        LocationChangeUserScript().userScript,
        ImageChangeUserScript().userScript,
        ReaderBootstrapPingUserScript().userScript,
        PageIconChangeUserScript().userScript,
        TextSelectionUserScript().userScript,
    ]
    
    static let systemMessageHandlers: [String] = {
        var handlers = [
            WebViewTrustedUserActionBroker.handlerName,
            "swiftUIWebViewBackgroundStatus",
            "swiftUIWebViewLocationChanged",
            "swiftUIWebViewImageUpdated",
            "swiftUIWebViewPageIconUpdated",
            "swiftUIWebViewPaginationReadback",
            "swiftUIWebViewTextSelection",
            "readerBootstrapPing",
            "readerDocState",
            "swiftUIWebViewUnhandledTap",
            "ebookSlideController",
        ]
        return handlers
    }()
}

//// https://adam.garrett-harris.com/2021-08-21-providing-access-to-directories-in-ios-with-bookmarks/
//struct FileBookmarks {
//    static func
//    func startAccessingFileURL() -> URL? {
//        guard let fileURL = url.isFileURL ? url : url.fileURLFromCustomSchemeLoaderURL else { return nil }
//
//        if let fileURLBookmarkData = fileURLBookmarkData {
//            var isStale = false
//            let resolvedURL = try? URL(
//                resolvingBookmarkData: fileURLBookmarkData,
//                bookmarkDataIsStale: &isStale)
//
//            if let resolvedURL = resolvedURL, !isStale {
//                return resolvedURL
//            }
//        }
//
//        // Start accessing a security-scoped resource.
//        guard fileURL.startAccessingSecurityScopedResource() else {
//            // Handle the failure here.
//            return nil
//        }
//
//        // Make sure you release the security-scoped resource when you finish.
//        defer { fileURL.stopAccessingSecurityScopedResource() }
//
//        var err: NSError? = nil
//        var failed = true
//        NSFileCoordinator().coordinate(readingItemAt: fileURL, options: .withoutChanges, error: &err, byAccessor: { (newURL: URL) -> Void in
//            do {
//                let bookmarkData = try fileURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
//                safeWrite(self) { _, bookmark in
//                    bookmark.fileURLBookmarkData = bookmarkData
//                }
//                failed = false
//            } catch let error {
//                print("\(error)")
//            }
//        })
//        if failed {
//            print("Failed to access file URL \(fileURL)")
//        }
//        return fileURL
//    }
//}

/*
 struct WebViewTest: View {
 @State private var action = WebViewAction.idle
 @State private var state = WebViewState.empty
 
 private var userScripts: [WKUserScript] = []
 @State private var address = "https://www.google.com"
 
 var body: some View {
 VStack {
 titleView
 navigationToolbar
 errorView
 Divider()
 WebView(action: $action,
 state: $state,
 blockedHosts: Set(["apple.com"]),
 htmlInState: true)
 Text(state.pageHTML ?? "")
 .lineLimit(nil)
 Spacer()
 }
 }
 
 private var titleView: some View {
 Text(String(format: "%@ - %@", state.pageTitle ?? "Load a page", state.pageURL.absoluteString))
 .font(.system(size: 24))
 }
 
 private var navigationToolbar: some View {
 HStack(spacing: 10) {
 Button("Test HTML") {
 action = .loadHTML("<html><body><b>Hello World!</b></body></html>")
 }
 TextField("Address", text: $address)
 if state.isLoading {
 if #available(iOS 14, macOS 11, *) {
 ProgressView()
 .progressViewStyle(CircularProgressViewStyle())
 } else {
 Text("Loading")
 }
 }
 Spacer()
 Button("Go") {
 if let url = URL(string: address) {
 action = .load(URLRequest(url: url))
 }
 }
 Button(action: {
 action = .reload
 }) {
 if #available(iOS 14, macOS 11, *) {
 Image(systemName: "arrow.counterclockwise")
 .imageScale(.large)
 } else {
 Text("Reload")
 }
 }
 if state.canGoBack {
 Button(action: {
 action = .goBack
 }) {
 if #available(iOS 14, macOS 11, *) {
 Image(systemName: "chevron.left")
 .imageScale(.large)
 } else {
 Text("<")
 }
 }
 }
 if state.canGoForward {
 Button(action: {
 action = .goForward
 }) {
 if #available(iOS 14, macOS 11, *) {
 Image(systemName: "chevron.right")
 .imageScale(.large)
 } else {
 Text(">")
 }
 }
 }
 }.padding()
 }
 
 private var errorView: some View {
 Group {
 if let error = state.error {
 Text(error.localizedDescription)
 .foregroundColor(.red)
 }
 }
 }
 }
 
 struct WebView_Previews: PreviewProvider {
 static var previews: some View {
 WebViewTest()
 }
 }
 */
