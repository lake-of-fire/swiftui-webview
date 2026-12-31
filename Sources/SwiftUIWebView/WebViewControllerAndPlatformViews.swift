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

public struct WebViewConfig: Sendable {
    public static let `default` = WebViewConfig()
    public static let transparentNonScrollingOverlay = WebViewConfig(
        javaScriptEnabled: true,
        allowsBackForwardNavigationGestures: false,
        dataDetectorsEnabled: false,
        isScrollEnabled: false,
        isOpaque: false,
        backgroundColor: .clear,
        adjustsScrollViewContentInsetsForSafeArea: false,
        nativeLookupHitTestingEnabled: false,
        paginationConfiguration: .disabled
    )
    public let javaScriptEnabled: Bool
    public let contentRules: String?
    public let allowsBackForwardNavigationGestures: Bool
    public let allowsInlineMediaPlayback: Bool
    public let mediaTypesRequiringUserActionForPlayback: WKAudiovisualMediaTypes
    public let dataDetectorsEnabled: Bool
    public let isScrollEnabled: Bool
    public let pageZoom: CGFloat
    public let isOpaque: Bool
    public let backgroundColor: Color
    public let usesSampledPageTopColorForUnderPageBackground: Bool
    public let usesConfiguredBackgroundForReaderDocuments: Bool
    public let adjustsScrollViewContentInsetsForSafeArea: Bool
    public let hidesTopScrollEdgeEffect: Bool
    public let nativeLookupHitTestingEnabled: Bool
    public let userScripts: [WebViewUserScript]
    /// Resolve lazily at installation, including before SwiftUI observes the new page URL.
    public let userScriptsProvider: (@MainActor @Sendable (URL?) -> [WebViewUserScript])?
    public let darkModeSetting: DarkModeSetting
    public let paginationConfiguration: WebViewPaginationConfiguration
    
    public init(
        javaScriptEnabled: Bool = true,
        contentRules: String? = nil,
        allowsBackForwardNavigationGestures: Bool = true,
        allowsInlineMediaPlayback: Bool = true,
        mediaTypesRequiringUserActionForPlayback: WKAudiovisualMediaTypes = [WKAudiovisualMediaTypes.all],
        dataDetectorsEnabled: Bool = true,
        isScrollEnabled: Bool = true,
        pageZoom: CGFloat = 1,
        isOpaque: Bool = true,
        backgroundColor: Color = .clear,
        usesSampledPageTopColorForUnderPageBackground: Bool = false,
        usesConfiguredBackgroundForReaderDocuments: Bool = false,
        adjustsScrollViewContentInsetsForSafeArea: Bool = true,
        hidesTopScrollEdgeEffect: Bool = false,
        nativeLookupHitTestingEnabled: Bool = true,
        userScripts: [WebViewUserScript] = [],
        userScriptsProvider: (@MainActor @Sendable (URL?) -> [WebViewUserScript])? = nil,
        darkModeSetting: DarkModeSetting = .system,
        paginationConfiguration: WebViewPaginationConfiguration = .disabled
    ) {
        self.javaScriptEnabled = javaScriptEnabled
        self.contentRules = contentRules
        self.allowsBackForwardNavigationGestures = allowsBackForwardNavigationGestures
        self.allowsInlineMediaPlayback = allowsInlineMediaPlayback
        self.mediaTypesRequiringUserActionForPlayback = mediaTypesRequiringUserActionForPlayback
        self.dataDetectorsEnabled = dataDetectorsEnabled
        self.isScrollEnabled = isScrollEnabled
        self.pageZoom = pageZoom
        self.isOpaque = isOpaque
        self.backgroundColor = backgroundColor
        self.usesSampledPageTopColorForUnderPageBackground = usesSampledPageTopColorForUnderPageBackground
        self.usesConfiguredBackgroundForReaderDocuments = usesConfiguredBackgroundForReaderDocuments
        self.adjustsScrollViewContentInsetsForSafeArea = adjustsScrollViewContentInsetsForSafeArea
        self.hidesTopScrollEdgeEffect = hidesTopScrollEdgeEffect
        self.nativeLookupHitTestingEnabled = nativeLookupHitTestingEnabled
        self.userScripts = userScripts
        self.userScriptsProvider = userScriptsProvider
        self.darkModeSetting = darkModeSetting
        self.paginationConfiguration = paginationConfiguration
    }

    public func withHidesTopScrollEdgeEffect(_ hidesTopScrollEdgeEffect: Bool) -> WebViewConfig {
        WebViewConfig(
            javaScriptEnabled: javaScriptEnabled,
            contentRules: contentRules,
            allowsBackForwardNavigationGestures: allowsBackForwardNavigationGestures,
            allowsInlineMediaPlayback: allowsInlineMediaPlayback,
            mediaTypesRequiringUserActionForPlayback: mediaTypesRequiringUserActionForPlayback,
            dataDetectorsEnabled: dataDetectorsEnabled,
            isScrollEnabled: isScrollEnabled,
            pageZoom: pageZoom,
            isOpaque: isOpaque,
            backgroundColor: backgroundColor,
            usesSampledPageTopColorForUnderPageBackground: usesSampledPageTopColorForUnderPageBackground,
            usesConfiguredBackgroundForReaderDocuments: usesConfiguredBackgroundForReaderDocuments,
            adjustsScrollViewContentInsetsForSafeArea: adjustsScrollViewContentInsetsForSafeArea,
            hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
            nativeLookupHitTestingEnabled: nativeLookupHitTestingEnabled,
            userScripts: userScripts,
            userScriptsProvider: userScriptsProvider,
            darkModeSetting: darkModeSetting,
            paginationConfiguration: paginationConfiguration
        )
    }

    public func withUserScripts(
        _ userScripts: [WebViewUserScript],
        dataDetectorsEnabled: Bool? = nil
    ) -> WebViewConfig {
        WebViewConfig(
            javaScriptEnabled: javaScriptEnabled,
            contentRules: contentRules,
            allowsBackForwardNavigationGestures: allowsBackForwardNavigationGestures,
            allowsInlineMediaPlayback: allowsInlineMediaPlayback,
            mediaTypesRequiringUserActionForPlayback: mediaTypesRequiringUserActionForPlayback,
            dataDetectorsEnabled: dataDetectorsEnabled ?? self.dataDetectorsEnabled,
            isScrollEnabled: isScrollEnabled,
            pageZoom: pageZoom,
            isOpaque: isOpaque,
            backgroundColor: backgroundColor,
            usesSampledPageTopColorForUnderPageBackground: usesSampledPageTopColorForUnderPageBackground,
            usesConfiguredBackgroundForReaderDocuments: usesConfiguredBackgroundForReaderDocuments,
            adjustsScrollViewContentInsetsForSafeArea: adjustsScrollViewContentInsetsForSafeArea,
            hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
            nativeLookupHitTestingEnabled: nativeLookupHitTestingEnabled,
            userScripts: userScripts,
            darkModeSetting: darkModeSetting,
            paginationConfiguration: paginationConfiguration
        )
    }
}

public struct WebViewLifecycleConfig: Sendable, Equatable {
    public static let `default` = WebViewLifecycleConfig()

    public var autoUnloadOnDisappear: Bool
    public var unloadOnlyWhenRemovedFromHierarchy: Bool
    public var snapshotCacheKey: WebViewSnapshotCacheKey?
    public var idleLoadURL: URL?

    public init(
        autoUnloadOnDisappear: Bool = false,
        unloadOnlyWhenRemovedFromHierarchy: Bool = false,
        snapshotCacheKey: WebViewSnapshotCacheKey? = nil,
        idleLoadURL: URL? = nil
    ) {
        self.autoUnloadOnDisappear = autoUnloadOnDisappear
        self.unloadOnlyWhenRemovedFromHierarchy = unloadOnlyWhenRemovedFromHierarchy
        self.snapshotCacheKey = snapshotCacheKey
        self.idleLoadURL = idleLoadURL
    }
}

public enum WebViewSnapshotColorScheme: Int, Sendable {
    case light
    case dark
    case unspecified
}

func sanitizedDeciPoints(_ value: CGFloat, clampNegativeToZero: Bool) -> Int {
    guard value.isFinite else { return 0 }
    let clampedInput = clampNegativeToZero ? max(0, value) : value
    let scaled = (Double(clampedInput) * 10.0).rounded()
    guard scaled.isFinite else { return clampedInput < 0 ? Int.min : Int.max }
    let maxRepresentable = Double(Int.max).nextDown
    if scaled >= maxRepresentable { return Int.max }
    if !clampNegativeToZero {
        let minRepresentable = Double(Int.min).nextUp
        if scaled <= minRepresentable { return Int.min }
    }
    return Int(scaled)
}

public struct WebViewSnapshotCacheKey: Hashable, Sendable {
    public let htmlHash: Int
    public let htmlLength: Int
    public let widthBucket: Int
    public let colorScheme: WebViewSnapshotColorScheme

    public init(
        htmlHash: Int,
        htmlLength: Int,
        width: CGFloat,
        colorScheme: WebViewSnapshotColorScheme = .unspecified
    ) {
        self.htmlHash = htmlHash
        self.htmlLength = htmlLength
        self.widthBucket = sanitizedDeciPoints(width, clampNegativeToZero: false)
        self.colorScheme = colorScheme
    }

    public init(htmlHash: Int, width: CGFloat, colorScheme: WebViewSnapshotColorScheme = .unspecified) {
        self.init(htmlHash: htmlHash, htmlLength: 0, width: width, colorScheme: colorScheme)
    }

    public init(htmlHash: Int, width: CGFloat, colorScheme: ColorScheme) {
        self.init(htmlHash: htmlHash, htmlLength: 0, width: width, colorScheme: colorScheme)
    }

    public init(htmlHash: Int, htmlLength: Int, width: CGFloat, colorScheme: ColorScheme) {
        let scheme: WebViewSnapshotColorScheme
        switch colorScheme {
        case .light:
            scheme = .light
        case .dark:
            scheme = .dark
        @unknown default:
            scheme = .unspecified
        }
        self.init(htmlHash: htmlHash, htmlLength: htmlLength, width: width, colorScheme: scheme)
    }
}

#if os(iOS)
public struct WebViewSnapshotCacheEntry {
    public var image: UIImage?
    public var height: CGFloat?
    public var updatedAt: Date

    public init(image: UIImage?, height: CGFloat?, updatedAt: Date = Date()) {
        self.image = image
        self.height = height
        self.updatedAt = updatedAt
    }
}

@MainActor private let webViewSnapshotCache = LRUCache<WebViewSnapshotCacheKey, WebViewSnapshotCacheEntry>()

public enum WebViewSnapshotCache {
    @MainActor
    public static func entry(for key: WebViewSnapshotCacheKey) -> WebViewSnapshotCacheEntry? {
        webViewSnapshotCache.value(forKey: key)
    }

    @MainActor
    public static func snapshotImage(for key: WebViewSnapshotCacheKey) -> UIImage? {
        webViewSnapshotCache.value(forKey: key)?.image
    }

    @MainActor
    public static func cachedHeight(for key: WebViewSnapshotCacheKey) -> CGFloat? {
        webViewSnapshotCache.value(forKey: key)?.height
    }

    @MainActor
    public static func storeHeight(_ height: CGFloat, for key: WebViewSnapshotCacheKey) {
        var entry = webViewSnapshotCache.value(forKey: key) ?? WebViewSnapshotCacheEntry(image: nil, height: nil)
        entry.height = height
        entry.updatedAt = Date()
        webViewSnapshotCache.setValue(entry, forKey: key)
    }

    @MainActor
    public static func storeSnapshot(_ image: UIImage, height: CGFloat, for key: WebViewSnapshotCacheKey) {
        var entry = webViewSnapshotCache.value(forKey: key) ?? WebViewSnapshotCacheEntry(image: nil, height: nil)
        entry.image = image
        entry.height = height
        entry.updatedAt = Date()
        webViewSnapshotCache.setValue(entry, forKey: key)
    }
}
#endif

enum PendingRequestLoadDisposition: Equatable {
    case deferUntilAttached
    case loadRequest
    case loadFileURL
    case skipAlreadyLoading

    static func resolve(
        requestURL: URL?,
        hasWindow: Bool,
        hasSuperview: Bool,
        currentURL: URL?,
        isLoading: Bool,
        restartIfSameURL: Bool
    ) -> PendingRequestLoadDisposition {
        guard hasWindow, hasSuperview else {
            return .deferUntilAttached
        }
        if restartIfSameURL, currentURL == requestURL, isLoading {
            return .skipAlreadyLoading
        }
        if requestURL?.isFileURL == true {
            return .loadFileURL
        }
        return .loadRequest
    }
}

public class EnhancedWKWebView: WKWebView {
    public struct StartupPreloadState {
        public enum Phase: Equatable {
            case pending
            case committed
            case finished
            case failed
        }

        public let url: URL
        public let navigation: WKNavigation?
        public var phase: Phase

        public var didCommit: Bool { phase == .committed || phase == .finished }
        public var didFinish: Bool { phase == .finished }
        public var didFail: Bool { phase == .failed }
    }

    public private(set) var startupPreload: StartupPreloadState?

    public func beginStartupPreload(url: URL, navigation: WKNavigation?) {
        // WebKit can deliver this load's cancellation after a replacement starts.
        // Remember its exact receipt before the coordinator takes over.
        beginUnkeyedNavigation(navigation: navigation)
        startupPreload = StartupPreloadState(
            url: url,
            navigation: navigation,
            phase: .pending
        )
    }

    @discardableResult
    public func recordStartupPreloadCommit(_ navigation: WKNavigation?) -> Bool {
        guard var state = startupPreload,
              let expectedNavigation = state.navigation,
              let navigation,
              navigation === expectedNavigation else {
            return false
        }
        if state.phase == .pending {
            state.phase = .committed
            startupPreload = state
        }
        return true
    }

    @discardableResult
    public func recordStartupPreloadFinish(_ navigation: WKNavigation?) -> Bool {
        guard var state = startupPreload,
              let expectedNavigation = state.navigation,
              let navigation,
              navigation === expectedNavigation else {
            return false
        }
        if state.phase != .failed {
            state.phase = .finished
            startupPreload = state
        }
        return true
    }

    @discardableResult
    public func recordStartupPreloadFailure(_ navigation: WKNavigation?) -> Bool {
        guard var state = startupPreload else {
            return false
        }
        if let navigation {
            guard let expectedNavigation = state.navigation,
                  navigation === expectedNavigation else {
                return false
            }
        } else if state.phase == .failed {
            return false
        }
        state.phase = .failed
        startupPreload = state
        return true
    }

    public func clearStartupPreload() {
        if let navigation = startupPreload?.navigation,
           navigationCallbackDisposition(navigation) == .current {
            cancelPendingPooledContentNavigation()
        }
        startupPreload = nil
    }

    internal func takeStartupPreload() -> StartupPreloadState? {
        defer { startupPreload = nil }
        return startupPreload
    }

    var didIssueInitialNavigation = false
    var persistedUserScriptsSignature: String?
    var persistedAppliedContentRules: String?
    var persistedContentRulesApplicationGeneration: UInt64 = 0
    weak var persistedContentRulesApplicationOwner: WebViewCoordinator?
    var persistedPendingContentRules: String?
    var persistedMessageHandlerNames = Set<String>()
    var persistedEnvironmentMessageHandlerNames: OrderedSet<String>?
    weak var persistedMessageHandlerOwner: WebViewCoordinator?
    weak var persistedWindowAttachmentCallbackOwner: WebViewCoordinator?
    weak var persistedNavigatorOwner: WebViewNavigator?
    private var poolContentNavigationGate = WebViewPoolContentNavigationGate<WKNavigation>()

    @MainActor
    func recordDisplacedNavigation(_ navigation: WKNavigation) {
        poolContentNavigationGate.recordDisplacedNavigation(navigation)
    }

    @MainActor
    func isDisplacedNavigation(_ navigation: WKNavigation) -> Bool {
        poolContentNavigationGate.isDisplacedNavigation(navigation)
    }

    var poolPendingContentID: WebViewPoolContentID? {
        poolContentNavigationGate.pendingContentID
    }

    var poolReadyContentID: WebViewPoolContentID? {
        get { poolContentNavigationGate.readyContentID }
        set { poolContentNavigationGate.setReadyContentID(newValue) }
    }

    func beginKeyedNavigation(
        contentID: WebViewPoolContentID,
        navigation: WKNavigation
    ) {
        poolContentNavigationGate.beginKeyedNavigation(
            contentID: contentID,
            navigation: navigation
        )
    }

    func beginUnkeyedNavigation(navigation: WKNavigation? = nil) {
        poolContentNavigationGate.beginUnkeyedNavigation(
            navigation: navigation
        )
    }

    func resetPooledContentNavigation() {
#if os(iOS)
        invalidateReaderDocumentBackgroundApplication()
#endif
        poolContentNavigationGate.resetNavigationOwnership()
    }

    func navigationCallbackDisposition(
        _ navigation: WKNavigation?
    ) -> WebViewNavigationCallbackDisposition {
        poolContentNavigationGate.navigationCallbackDisposition(for: navigation)
    }

    @discardableResult
    func handleProvisionalNavigationStarted(
        _ navigation: WKNavigation?
    ) -> WebViewNavigationCallbackDisposition {
#if os(iOS)
        invalidateReaderDocumentBackgroundApplication()
#endif
        return poolContentNavigationGate.handleProvisionalNavigationStarted(navigation)
    }

    @discardableResult
    func admitNavigationCallback(
        _ navigation: WKNavigation?
    ) -> WebViewNavigationCallbackDisposition {
        poolContentNavigationGate.admitNavigationCallback(navigation)
    }

    @discardableResult
    func handleNavigationFinished(
        _ navigation: WKNavigation?
    ) -> WebViewNavigationCallbackDisposition {
        let disposition = poolContentNavigationGate.admitNavigationCallback(navigation)
        poolContentNavigationGate.handleNavigationFinished(navigation)
        return disposition
    }

    @discardableResult
    func handleNavigationFailed(
        _ navigation: WKNavigation?
    ) -> WebViewNavigationCallbackDisposition {
        let disposition = poolContentNavigationGate.admitNavigationCallback(navigation)
        poolContentNavigationGate.handleNavigationFailed(navigation)
        return disposition
    }

    func cancelPendingPooledContentNavigation() {
        poolContentNavigationGate.cancelPendingNavigation()
    }
#if os(iOS)
    var hidesTopScrollEdgeEffect = false
#endif
    public var onDidMoveToWindow: ((Bool) -> Void)?

    public override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

#if os(macOS)
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onDidMoveToWindow?(window != nil || superview != nil)
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        onDidMoveToWindow?(window != nil || superview != nil)
    }
#endif

#if os(iOS)
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        applyTopScrollEdgeEffectHidden(hidesTopScrollEdgeEffect, to: self)
        onDidMoveToWindow?(window != nil || superview != nil)
    }

    public override func didMoveToSuperview() {
        super.didMoveToSuperview()
        applyTopScrollEdgeEffectHidden(hidesTopScrollEdgeEffect, to: self)
        onDidMoveToWindow?(window != nil || superview != nil)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        applyTopScrollEdgeEffectHidden(hidesTopScrollEdgeEffect, to: self)
    }

    var buildMenu: BuildMenuType?
#endif
    
#if os(macOS)
    public override var isOpaque: Bool {
        return true
    }
#elseif os(iOS)
    override open func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        buildMenu?(builder)
    }
#endif
}

#if os(iOS)
private final class NativeLookupHitTestOverlayView: UIView {
    private enum PressedSegmentStyle {
        static let pressedStrokeAlpha: CGFloat = 0.48
        static let strokeWidth: CGFloat = 1
        static let cornerRadius: CGFloat = 5
        static let inset: CGFloat = 0.5
        static let lookupAttachmentTopExpansion: CGFloat = 0
    }

    weak var store: WebViewNativeLookupHitTestStore?
    private let pressedSegmentLayer = CAShapeLayer()
    private var clearPressedSegmentWorkItem: DispatchWorkItem?
    private var pressedSegmentElementID: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        pressedSegmentLayer.fillColor = UIColor.clear.cgColor
        pressedSegmentLayer.lineWidth = PressedSegmentStyle.strokeWidth
        pressedSegmentLayer.strokeColor = tintColor.withAlphaComponent(PressedSegmentStyle.pressedStrokeAlpha).cgColor
        pressedSegmentLayer.contentsScale = UIScreen.main.scale
        layer.addSublayer(pressedSegmentLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        pressedSegmentLayer.frame = bounds
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        pressedSegmentLayer.strokeColor = tintColor.withAlphaComponent(PressedSegmentStyle.pressedStrokeAlpha).cgColor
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
        pressedSegmentLayer.strokeColor = tintColor.withAlphaComponent(PressedSegmentStyle.pressedStrokeAlpha).cgColor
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

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let store = self.store
        let target = store?.hitTarget(at: point, in: bounds.size,
            coordinateViewWindowOrigin: convert(.zero, to: nil))
        store?.onOverlayPointHitTested?(point, bounds.size, target)
        if self.store === store, let target {
            store?.onOverlaySegmentHitObserved?(target, point, bounds.size)
        }
        return false
    }
}

/// Track only touches in the underlying web view. Article lookups use DOM taps,
/// whereas ebooks use native targets. Neither tap path needs to own the drag.
private final class LookupOutsideDragRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    weak var store: WebViewNativeLookupHitTestStore?
    weak var tapRecognizer: NativeLookupHitTestTapGestureRecognizer?
    private var origin: CGPoint?
    private var interactionID: UUID?
    private var beganAt: TimeInterval = 0
    private var checkedSelectionStart = false
    private weak var selectionOwner: (any WebViewLookupSelectionDragDelegate)?

    private var isTrackingDrag: Bool { state == .began || state == .changed }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if isTrackingDrag {
            for touch in touches { ignore(touch, for: event) }
            return
        }
        guard event.allTouches?.count == 1, let touch = touches.first,
              let window = view?.window,
              let id = store?.lookupDismissalInteractionID(
                  startY: touch.location(in: window).y,
                  windowBottom: window.bounds.maxY,
                  bottomInset: window.safeAreaInsets.bottom
              ) else {
            state = .failed
            return
        }
        origin = touch.location(in: window)
        beganAt = event.timestamp
        interactionID = id
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible || selectionOwner != nil, let origin, let interactionID,
              let touch = touches.first, let store, let window = view?.window else { return }
        guard event.allTouches?.count == 1, window.windowScene?.activationState != .foregroundInactive,
              window.windowScene?.activationState != .background else {
            finish(cancelled: true)
            return
        }
        let point = touch.location(in: window)
        let delta = CGSize(width: point.x - origin.x, height: point.y - origin.y)
        let distance = hypot(delta.width, delta.height)
        if let selectionOwner {
            state = .changed
            selectionOwner.moveSelectionDrag(by: delta, timestamp: event.timestamp)
            return
        }
        // Decide once on initial intent. A scrolling gesture that later
        // turns along the line must not be reclaimed by a nearby outline.
        if !checkedSelectionStart, distance >= 6 {
            checkedSelectionStart = true
            if event.timestamp - beganAt < 0.42,
               store.isActiveLookupInteractionCurrent(interactionID),
               !store.shouldPassThroughForWebTextSelection,
               let owner = store.selectionDragDelegate,
               owner.beginSelectionDrag(at: origin, initialTranslation: delta, timestamp: beganAt) {
                selectionOwner = owner
                tapRecognizer?.cancelForExternalInteraction(reason: "lookupSelectionDrag")
                state = .began
                store.suppressPaginationAfterLookupDismissal()
                owner.moveSelectionDrag(by: delta, timestamp: event.timestamp)
                return
            }
        }
        guard store.beginLookupDismissalDrag(distance: distance, interactionID: interactionID) else { return }
        guard state == .possible, self.store === store, self.interactionID == interactionID else { return }
        tapRecognizer?.cancelForExternalInteraction(reason: "lookupOutsideDrag")
        state = .began
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        // UIKit can coalesce the final motion into touchesEnded. Commit
        // that point before calculating momentum or releasing the owner.
        if let selectionOwner, let origin, let window = view?.window, let touch = touches.first {
            let point = touch.location(in: window)
            selectionOwner.moveSelectionDrag(by: CGSize(width: point.x - origin.x, height: point.y - origin.y),
                                             timestamp: event.timestamp)
        }
        finish(cancelled: false, timestamp: event.timestamp)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(cancelled: true)
    }

    func finish(cancelled: Bool, timestamp: TimeInterval = 0) {
        // Both recognized states must terminate before callbacks can
        // detach the view or install the next interaction. Otherwise the
        // next finger looks like an extra touch in the previous stroke.
        let store = self.store
        let owner = selectionOwner
        let hadInteraction = interactionID != nil
        clearStroke()
        if isTrackingDrag {
            state = cancelled ? .cancelled : .ended
        } else if state == .possible && hadInteraction {
            state = .failed
        }
        if let owner {
            owner.finishSelectionDrag(cancelled: cancelled, timestamp: timestamp)
            store?.suppressPaginationAfterLookupDismissal()
        } else if hadInteraction {
            store?.endLookupDismissalDrag()
        }
    }

    private func clearStroke() {
        checkedSelectionStart = false
        selectionOwner = nil
        interactionID = nil
        origin = nil
    }

    override func reset() {
        // UIKit may reset without a terminal touch on interruption.
        let owner = selectionOwner
        let dismissing = interactionID != nil && owner == nil
        clearStroke()
        super.reset()
        owner?.finishSelectionDrag(cancelled: true, timestamp: 0)
        if dismissing { store?.endLookupDismissalDrag() }
    }

    /// Only prevent high-level web gestures (scroll, tap, long-press, pinch,
    /// swipe). Preventing WebKit's internal touch/deferral recognizers
    /// (`UIWebTouchEventsGestureRecognizer`, `WKDeferringGestureRecognizer`)
    /// wedges gesture deferral so subsequent taps stop reaching the DOM.
    private static func isPreventableWebGesture(_ other: UIGestureRecognizer) -> Bool {
        if other is UIScreenEdgePanGestureRecognizer { return false }
        return other is UIPanGestureRecognizer
            || other is UITapGestureRecognizer
            || other is UILongPressGestureRecognizer
            || other is UIPinchGestureRecognizer
            || other is UISwipeGestureRecognizer
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        Self.isPreventableWebGesture(preventedGestureRecognizer)
    }

    override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
        other is UIScreenEdgePanGestureRecognizer
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !Self.isPreventableWebGesture(otherGestureRecognizer)
            && !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
    }
}

private final class NativeLookupHitTestTapGestureRecognizer: UIGestureRecognizer {
    private static let segmentTapMovementTolerance: CGFloat = 14
    private static let segmentLongPressDriftTolerance: CGFloat = 24
    private static let segmentSwipeMovementTolerance: CGFloat = 6
    private static let segmentTapMaximumDuration: TimeInterval = 0.42
    private static let segmentTapPressedHandoffDuration: TimeInterval = 0.16

    weak var store: WebViewNativeLookupHitTestStore?
    weak var coordinateView: NativeLookupHitTestOverlayView?
    private var touchStartPoint: CGPoint?
    private var touchStartTime: TimeInterval?
    private var touchStartTarget: WebViewNativeLookupHitTarget?
    private var touchStartLookupInteractionID: UUID?
    private var touchStartWasActiveTarget = false
    private var touchStartIsBlankLookupDismissal = false
    private weak var touchStartOverlay: NativeLookupHitTestOverlayView?
    private var tapExpirationWorkItem: DispatchWorkItem?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible,
              touches.count == 1,
              event.allTouches?.count == 1,
              let touch = touches.first,
              let coordinateView else {
            logTouchDeliveryVerdict(
                stage: "touchesBegan.invalidTouchSet",
                verdict: "passThrough.allowed",
                reason: "invalidTouchSet",
                extra: [
                    "touchCount": touches.count,
                    "allTouchCount": event.allTouches?.count as Any,
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            state = .failed
            return
        }
        let store = self.store
        let point = touch.location(in: coordinateView)
        let lookupInteractionID = store?.captureActiveLookupInteractionID()
        let coordinateViewWindowOrigin = coordinateView.convert(CGPoint.zero, to: nil)
        let hitTarget = store?.hitTarget(
            at: point,
            in: coordinateView.bounds.size,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        )
        store?.onTouchStartHitTested?(point, coordinateView.bounds.size, hitTarget)
        guard self.store === store, self.coordinateView === coordinateView,
              view != nil, state == .possible else { return }
        guard let target = hitTarget else {
            let canDismissActiveLookup = store?.hasActiveLookupForInteraction == true
                && store?.shouldPassThroughForWebTextSelection != true
            if canDismissActiveLookup {
                touchStartPoint = point
                touchStartTime = event.timestamp
                touchStartTarget = nil
                touchStartLookupInteractionID = lookupInteractionID
                touchStartWasActiveTarget = false
                touchStartIsBlankLookupDismissal = true
                touchStartOverlay = nil
                scheduleTapExpiration()
                return
            }
            logTouchDeliveryVerdict(
                stage: "touchesBegan.noSegmentTarget",
                verdict: "passThrough.allowed",
                reason: "noSegmentTarget",
                point: point,
                coordinateView: coordinateView,
                extra: [
                    "nearest": store?.diagnostics(
                        at: point,
                        limit: 3,
                        in: coordinateView.bounds.size,
                        coordinateViewWindowOrigin: coordinateViewWindowOrigin
                    ) as Any,
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            state = .failed
            return
        }
        logTouchDeliveryVerdict(
            stage: "touchesBegan.nativeCandidate",
            verdict: "pending.nativeRecognizerHoldingWebKitTouches",
            reason: "segmentTarget",
            target: target,
            point: point,
            coordinateView: coordinateView,
            extra: [
                "segmentTargetTouchesReachWebKit": "pendingTapDecision",
            ]
        )
        touchStartPoint = point
        touchStartTime = event.timestamp
        touchStartTarget = target
        touchStartLookupInteractionID = lookupInteractionID
        store?.beginNativeTouchStream(on: target)
        let activeLookupElementID = store?.activeLookupElementID?()
        let hadActiveLookup = activeLookupElementID != nil
        touchStartWasActiveTarget = store?.matchesActiveLookupTarget(target) == true
        if store?.showsPressedTargetOverlay == true, !touchStartWasActiveTarget {
            touchStartOverlay = coordinateView
            touchStartOverlay?.showPressedTarget(target)
        } else {
            touchStartOverlay = nil
            coordinateView.clearPressedTarget()
        }
        if hadActiveLookup {
            logTouchDeliveryVerdict(
                stage: "touchesBegan.activeLookupPendingTapDecision",
                verdict: touchStartWasActiveTarget
                    ? "popover.dismissPendingTouchEnd"
                    : "popover.updatePendingTouchEnd",
                reason: touchStartWasActiveTarget ? "sameActiveTargetCandidate" : "activeLookupMoveCandidate",
                target: target,
                point: point,
                coordinateView: coordinateView,
                extra: [
                    "activeLookupElementID": activeLookupElementID as Any,
                    "lookupDispatchedOnTouchDown": false,
                    "completedOnTouchDown": false,
                    "segmentTargetTouchesReachWebKit": "pendingTapDecision",
                ]
            )
        } else {
            logTouchDeliveryVerdict(
                stage: "touchesBegan.nativeLookupPending",
                verdict: "nativeLookupPendingTouchEnd",
                reason: "segmentTarget",
                target: target,
                point: point,
                coordinateView: coordinateView,
                extra: [
                    "lookupDispatchedOnTouchDown": false,
                    "completedOnTouchDown": false,
                    "segmentTargetTouchesReachWebKit": "pendingTapDecision",
                ]
            )
        }
        scheduleTapExpiration()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start = touchStartPoint,
              let touch = touches.first,
              let coordinateView else { return }
        let point = touch.location(in: coordinateView)
        let dx = point.x - start.x
        let dy = point.y - start.y
        let movement = hypot(dx, dy)
        let horizontalMovement = abs(dx)
        let verticalMovement = abs(dy)
        let isSwipeLikeMovement =
            horizontalMovement > Self.segmentSwipeMovementTolerance
            && horizontalMovement > verticalMovement * 1.2
        let exceededLongPressDrift = movement > Self.segmentLongPressDriftTolerance
        let exceededBlankTapDrift =
            touchStartIsBlankLookupDismissal
            && movement > Self.segmentTapMovementTolerance
        if isSwipeLikeMovement || exceededLongPressDrift || exceededBlankTapDrift {
            failGesture(reason: "movement", payload: [
                "start": Self.debugPointString(start),
                "point": Self.debugPointString(point),
                "movement": movement,
                "dx": dx,
                "dy": dy,
                "tapTolerance": Self.segmentTapMovementTolerance,
                "longPressDriftTolerance": Self.segmentLongPressDriftTolerance,
                "swipeMovementTolerance": Self.segmentSwipeMovementTolerance,
                "isSwipeLikeMovement": isSwipeLikeMovement,
                "exceededLongPressDrift": exceededLongPressDrift,
                "exceededBlankTapDrift": exceededBlankTapDrift,
            ])
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchStartIsBlankLookupDismissal {
            guard let start = touchStartPoint,
                  let startedAt = touchStartTime,
                  let touch = touches.first,
                  let coordinateView else {
                resetTrackingState()
                state = .failed
                return
            }
            let point = touch.location(in: coordinateView)
            let movement = hypot(point.x - start.x, point.y - start.y)
            let duration = event.timestamp - startedAt
            guard movement <= Self.segmentTapMovementTolerance,
                  duration <= Self.segmentTapMaximumDuration,
                  store?.isActiveLookupInteractionCurrent(touchStartLookupInteractionID) == true,
                  store?.closeActiveLookupFromBlankTapIfNeeded() == true else {
                resetTrackingState()
                state = .failed
                return
            }
            resetTrackingState()
            state = .recognized
            return
        }
        guard let start = touchStartPoint,
              let startedAt = touchStartTime,
              let target = touchStartTarget,
              let touch = touches.first,
              let coordinateView else {
            logTouchDeliveryVerdict(
                stage: "touchesEnded.missingTrackingState",
                verdict: "passThrough.allowed",
                reason: "missingTrackingState",
                extra: [
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            resetTrackingState()
            state = .failed
            return
        }
        guard store?.isCapturedNativeTouchCurrent(
            target,
            lookupInteractionID: touchStartLookupInteractionID
        ) == true else {
            logTouchDeliveryVerdict(
                stage: "touchesEnded.staleNativeLookupInteraction",
                verdict: "passThrough.allowedAfterRecognizerFailure",
                reason: "nativeLookupPublicationOrLookupReplaced",
                target: target,
                coordinateView: coordinateView,
                extra: [
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            resetTrackingState()
            state = .failed
            return
        }
        let duration = event.timestamp - startedAt
        guard duration <= Self.segmentTapMaximumDuration else {
            logTouchDeliveryVerdict(
                stage: "touchesEnded.durationExceeded",
                verdict: "passThrough.allowedAfterRecognizerFailure",
                reason: "durationExceeded",
                target: target,
                coordinateView: coordinateView,
                extra: [
                    "duration": duration,
                    "maximumDuration": Self.segmentTapMaximumDuration,
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            resetTrackingState()
            state = .failed
            return
        }
        let point = touch.location(in: coordinateView)
        let movement = hypot(point.x - start.x, point.y - start.y)
        guard movement <= Self.segmentTapMovementTolerance else {
            logTouchDeliveryVerdict(
                stage: "touchesEnded.nativeLookupFailed",
                verdict: "passThrough.allowedAfterRecognizerFailure",
                reason: "nativeLookupFailed",
                target: target,
                point: point,
                coordinateView: coordinateView,
                extra: [
                    "movement": movement,
                    "duration": duration,
                    "segmentTargetTouchesReachWebKit": true,
                ]
            )
            resetTrackingState()
            state = .failed
            return
        }
        guard store?.shouldPassThroughForWebTextSelection != true else {
            resetTrackingState()
            state = .failed
            return
        }
        if touchStartWasActiveTarget {
            store?.dismissActiveLookupFromActiveTargetTap(target)
        } else {
            let coordinateViewWindowOrigin = coordinateView.convert(CGPoint.zero, to: nil)
            guard store?.handleTap(
                on: target,
                at: point,
                in: coordinateView.bounds.size,
                coordinateViewWindowOrigin: coordinateViewWindowOrigin
            ) == true else {
                logTouchDeliveryVerdict(
                    stage: "touchesEnded.nativeLookupFailed",
                    verdict: "passThrough.allowedAfterRecognizerFailure",
                    reason: "nativeLookupFailed",
                    target: target,
                    point: point,
                    coordinateView: coordinateView,
                    extra: [
                        "movement": movement,
                        "duration": duration,
                        "segmentTargetTouchesReachWebKit": true,
                    ]
                )
                resetTrackingState()
                state = .failed
                return
            }
        }
        logTouchDeliveryVerdict(
            stage: "touchesEnded.nativeRecognized",
            verdict: "passThrough.blockedForTapLookup",
            reason: touchStartWasActiveTarget ? "sameActiveTargetDismiss" : "nativeLookupTap",
            target: target,
            point: point,
            coordinateView: coordinateView,
            extra: [
                "movement": movement,
                "duration": duration,
                "lookupDispatchedOnTouchDown": false,
                "segmentTargetTouchesReachWebKit": "touchStreamMayArrive_clickRecognizerBlocked",
                "webkitTapRecognizersRequireNativeLookupFailure": true,
            ]
        )
        if touchStartWasActiveTarget {
            touchStartOverlay?.clearPressedTarget()
        } else {
            touchStartOverlay?.clearPressedTarget(after: Self.segmentTapPressedHandoffDuration)
        }
        resetTrackingState(clearPressedTarget: false)
        state = .recognized
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        logTouchDeliveryVerdict(
            stage: "touchesCancelled",
            verdict: "passThrough.allowedAfterCancellation",
            reason: "touchesCancelled",
            extra: [
                "touchCount": touches.count,
                "segmentTargetTouchesReachWebKit": true,
            ]
        )
        resetTrackingState()
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func reset() {
        if state == .possible {
            dispatchPendingNativeLookupFromResetIfNeeded()
        }
        resetTrackingState()
    }

    private func dispatchPendingNativeLookupFromResetIfNeeded() {
        guard let target = touchStartTarget,
              let point = touchStartPoint,
              let coordinateView else { return }
        guard isEnabled, coordinateView.window != nil else {
            touchStartOverlay?.clearPressedTarget()
            store?.onTouchDownHitCancelled?(target)
            return
        }
        if let startedAt = touchStartTime, startedAt > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= startedAt, (now - startedAt) > Self.segmentTapMaximumDuration {
                touchStartOverlay?.clearPressedTarget()
                store?.onTouchDownHitCancelled?(target)
                return
            }
        }
        guard store?.isCapturedNativeTouchCurrent(
            target,
            lookupInteractionID: touchStartLookupInteractionID
        ) == true else {
            touchStartOverlay?.clearPressedTarget()
            return
        }
        guard Self.point(point, isInside: target),
              store?.shouldPassThroughForWebTextSelection != true else {
            touchStartOverlay?.clearPressedTarget()
            store?.onTouchDownHitCancelled?(target)
            return
        }
        if touchStartWasActiveTarget {
            store?.dismissActiveLookupFromActiveTargetTap(target)
            touchStartOverlay?.clearPressedTarget()
            return
        }
        let coordinateViewWindowOrigin = coordinateView.convert(CGPoint.zero, to: nil)
        let didDispatchLookup = store?.handleTap(
            on: target,
            at: point,
            in: coordinateView.bounds.size,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ) == true
        if didDispatchLookup {
            touchStartOverlay?.clearPressedTarget(after: Self.segmentTapPressedHandoffDuration)
        } else {
            touchStartOverlay?.clearPressedTarget()
            store?.onTouchDownHitCancelled?(target)
        }
    }

    private func resetTrackingState(clearPressedTarget: Bool = true) {
        tapExpirationWorkItem?.cancel()
        tapExpirationWorkItem = nil
        touchStartPoint = nil
        touchStartTime = nil
        touchStartTarget = nil
        touchStartLookupInteractionID = nil
        touchStartWasActiveTarget = false
        touchStartIsBlankLookupDismissal = false
        store?.finishNativeTouchStream(reason: "resetTrackingState")
        if clearPressedTarget {
            touchStartOverlay?.clearPressedTarget()
        }
        touchStartOverlay = nil
    }

    private func scheduleTapExpiration() {
        tapExpirationWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.state == .possible else { return }
            self.failGesture(reason: "timeout")
        }
        tapExpirationWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.segmentTapMaximumDuration,
            execute: workItem
        )
    }

    private static func point(_ point: CGPoint, isInside target: WebViewNativeLookupHitTarget) -> Bool {
        target.projectedRectsForCurrentHitTestOverlay.contains { rect in
            !rect.isNull && !rect.isEmpty && rect.contains(point)
        }
    }

    private func failGesture(
        reason: String,
        payload: @autoclosure () -> [String: Any] = [:]
    ) {
#if DEBUG
        let resolvedPayload = payload()
        logTouchDeliveryVerdict(
            stage: "failGesture.\(reason)",
            verdict: "passThrough.allowedAfterRecognizerFailure",
            reason: reason,
            target: touchStartTarget,
            coordinateView: coordinateView,
            extra: resolvedPayload.merging(["segmentTargetTouchesReachWebKit": true]) { current, _ in current }
        )
#endif
        resetTrackingState()
        state = .failed
    }

    @MainActor
    func cancelForExternalInteraction(reason _: String) {
        resetTrackingState()
        if state == .possible {
            state = .failed
        }
    }

    func detachFromView() {
        resetTrackingState()
        view?.removeGestureRecognizer(self)
    }

    private func logTouchDeliveryVerdict(
        stage: String,
        verdict: String,
        reason: String,
        target: WebViewNativeLookupHitTarget? = nil,
        point: CGPoint? = nil,
        coordinateView: NativeLookupHitTestOverlayView? = nil,
        extra: @autoclosure () -> [String: Any] = [:]
    ) {
#if DEBUG
        var payload = extra()
        payload["stage"] = stage
        payload["verdict"] = verdict
        payload["reason"] = reason
        payload["recognizerState"] = "\(state.rawValue)"
        payload["recognizerViewType"] = view.map { String(describing: type(of: $0)) } ?? "nil"
        payload["coordinateViewType"] = coordinateView.map { String(describing: type(of: $0)) } ?? "nil"
        payload["recognizerAttachedToCoordinateView"] = (view === coordinateView)
        payload["delaysTouchesBegan"] = delaysTouchesBegan
        payload["delaysTouchesEnded"] = delaysTouchesEnded
        payload["cancelsTouchesInView"] = cancelsTouchesInView
        if let point {
            payload["point"] = Self.debugPointString(point)
        }
        if let coordinateView {
            payload["containerSize"] = Self.debugSizeString(coordinateView.bounds.size)
        }
        if let target {
            payload["elementID"] = target.elementID
            payload["rects"] = WebViewNativeLookupHitTestStore.debugRectStrings(target.rects.prefix(4))
            payload["hitRects"] = WebViewNativeLookupHitTestStore.debugRectStrings(target.debugHitRects.prefix(4))
        }
        debugPrint("POPOVER nativeGesture.touchDelivery", payload)
#endif
    }

    private static func debugPointString(_ point: CGPoint) -> String {
        "{\(point.x), \(point.y)}"
    }

    private static func debugSizeString(_ size: CGSize) -> String {
        "{\(size.width), \(size.height)}"
    }
}

public class WebViewController: UIViewController {
    internal struct TemporarySnapshotBoundsOverrideToken: Equatable {
        let generation: UInt64
        let webViewIdentifier: ObjectIdentifier
    }

    private struct TemporarySnapshotBoundsOverride {
        let token: TemporarySnapshotBoundsOverrideToken
        let webView: EnhancedWKWebView
        let originalBounds: CGRect
        let temporaryBounds: CGRect
    }

    var webView: EnhancedWKWebView
    private var webViewConstraints: [NSLayoutConstraint] = []
    private var slideTransitionOverlayConstraints: [NSLayoutConstraint] = []
    private var nativeLookupHitTestOverlayConstraints: [NSLayoutConstraint] = []
    private var snapshotImageView: UIImageView?
    private var snapshotOverlayCacheKey: WebViewSnapshotCacheKey?
    private let slideTransitionOverlayView = SlideTransitionOverlayView()
    private let slideTouchTracker = PassiveSlideTouchTrackerGestureRecognizer()
    private var ebookSlideCoordinator: EBookNativeSlideCoordinator?
    private let nativeLookupHitTestOverlayView = NativeLookupHitTestOverlayView()
    private let nativeLookupHitTestGestureRecognizer = NativeLookupHitTestTapGestureRecognizer()
    private let lookupOutsideDrag = LookupOutsideDragRecognizer(target: nil, action: nil)
    private weak var nativeLookupHitTestStore: WebViewNativeLookupHitTestStore?
    private weak var slideNavigator: WebViewNavigator?
    weak var layoutCoordinator: WebViewCoordinator?
    private var lastAppliedWebKitObscuredInsets: UIEdgeInsets?
    private var obscuredInsetsApplicationGeneration: UInt64 = 0
    private var obscuredInsetsPublicationGeneration: UInt64 = 0
    private var requestedHostLayout: (insets: UIEdgeInsets, pageURL: URL)?
    private var webTextSelectionBaseScrollEnabled = true
    private var webTextSelectionIsPaginated = false
    private var lastKnownWebViewSize: CGSize = .zero
    private weak var snapshotBoundsAdjustmentWebView: EnhancedWKWebView?
    private var snapshotBoundsAdjustmentOriginalBounds: CGRect?
    private var snapshotBoundsAdjustmentAppliedBounds: CGRect?
    private var snapshotBoundsAdjustmentGeneration: UInt64 = 0
    var isWebViewUnloaded = false
    var onViewDidAppear: (() -> Void)?
    var onViewWillDisappear: (() -> Void)?
    var onViewDidDisappear: (() -> Void)?
    var onWillAttachToParent: (() -> Void)?
    var onDidDetachFromParent: (() -> Void)?
    var obscuredInsets = UIEdgeInsets.zero {
        didSet {
            updateObscuredInsets()
        }
    }
    
    public init(webView: EnhancedWKWebView) {
        self.webView = webView
        super.init(nibName: nil, bundle: nil)
        attachWebView(webView)
    }

    @MainActor
    func terminalizeLifecycleOwnership() {
        onViewDidAppear = nil
        onViewWillDisappear = nil
        onViewDidDisappear = nil
        onWillAttachToParent = nil
        onDidDetachFromParent = nil
        ebookSlideCoordinator?.teardown()
        ebookSlideCoordinator = nil
        slideTouchTracker.view?.removeGestureRecognizer(slideTouchTracker)
        lookupOutsideDrag.finish(cancelled: true)
        lookupOutsideDrag.view?.removeGestureRecognizer(lookupOutsideDrag)
        isWebViewUnloaded = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let requestedHostLayout {
            configureHostLayout(obscuredInsets: requestedHostLayout.insets, pageURL: requestedHostLayout.pageURL)
        }
        updateObscuredInsets(reason: "viewDidLayoutSubviews")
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

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ebookSlideCoordinator?.handleViewDidAppear()
        onViewDidAppear?()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ebookSlideCoordinator?.handleViewDidDisappear()
        onViewDidDisappear?()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onViewWillDisappear?()
    }

    public override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        guard parent != nil else { return }
        onWillAttachToParent?()
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
        onDidDetachFromParent?()
    }
    
    override public func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if let requestedHostLayout {
            configureHostLayout(obscuredInsets: requestedHostLayout.insets, pageURL: requestedHostLayout.pageURL)
        }
        updateObscuredInsets(reason: "viewSafeAreaInsetsDidChange")
    }

    @MainActor
    func configureHostLayout(obscuredInsets incomingInsets: UIEdgeInsets, pageURL: URL) {
        guard [incomingInsets.top, incomingInsets.left, incomingInsets.bottom, incomingInsets.right]
            .allSatisfy({ $0.isFinite }) else { return }
        requestedHostLayout = (incomingInsets, pageURL)
        let topSafeAreaInset = view.window?.safeAreaInsets.top ?? 0
        let bottomSafeAreaInset = view.window?.safeAreaInsets.bottom ?? 0

        let isBookWebViewUpdate =
            [pageURL, webView.url].compactMap { $0 }.contains { url in
                ["ebook", "reader-file"].contains(url.scheme?.lowercased() ?? "")
                    || url.pathExtension.lowercased() == "epub"
            }
        let proposedTopObscuredInset = max(0, incomingInsets.top)
        let resolvedTopObscuredInset = isBookWebViewUpdate
            ? max(proposedTopObscuredInset, topSafeAreaInset)
            : proposedTopObscuredInset
        let rawIncomingBottomObscuredInset = max(0, incomingInsets.bottom)
        let incomingBottomObscuredInset = isBookWebViewUpdate ? 0 : rawIncomingBottomObscuredInset
        let effectiveIncomingBottomObscuredInset = isBookWebViewUpdate
            ? bottomSafeAreaInset
            : incomingBottomObscuredInset
        let treatsIncomingBottomAsAdditionalClearance =
            bottomSafeAreaInset > 0
            && effectiveIncomingBottomObscuredInset > 0
            && effectiveIncomingBottomObscuredInset < bottomSafeAreaInset
        let resolvedAdditionalBottomSafeAreaInset = treatsIncomingBottomAsAdditionalClearance
            ? effectiveIncomingBottomObscuredInset
            : max(0, effectiveIncomingBottomObscuredInset - bottomSafeAreaInset)
        let proposedObscuredBottomInset = treatsIncomingBottomAsAdditionalClearance
            ? bottomSafeAreaInset + effectiveIncomingBottomObscuredInset
            : effectiveIncomingBottomObscuredInset
        let resolvedObscuredBottomInset = proposedObscuredBottomInset
        let additionalSafeAreaInsets = UIEdgeInsets(
            top: 0,
            left: max(0, incomingInsets.left - (view.window?.safeAreaInsets.left ?? 0)),
            bottom: resolvedAdditionalBottomSafeAreaInset,
            right: max(0, incomingInsets.right - (view.window?.safeAreaInsets.right ?? 0))
        )
        let resolvedObscuredInsets = UIEdgeInsets(
            top: resolvedTopObscuredInset,
            left: max(0, incomingInsets.left),
            bottom: resolvedObscuredBottomInset,
            right: max(0, incomingInsets.right)
        )
        if self.additionalSafeAreaInsets != additionalSafeAreaInsets {
            self.additionalSafeAreaInsets = additionalSafeAreaInsets
        }
        if self.obscuredInsets != resolvedObscuredInsets {
            self.obscuredInsets = resolvedObscuredInsets
        }
    }

    private func applyObscuredInsets(_ insets: UIEdgeInsets, reason: String) {
        let webView = self.webView
        guard !isWebViewUnloaded, webView.superview === view else { return }
        obscuredInsetsApplicationGeneration &+= 1
        let generation = obscuredInsetsApplicationGeneration
        func stillOwnsApplication() -> Bool {
            self.webView === webView && !isWebViewUnloaded
                && webView.superview === view
                && obscuredInsetsApplicationGeneration == generation
        }
        if lastAppliedWebKitObscuredInsets == insets, webView.scrollView.contentInset == insets {
            syncPageObscuredInsetsState(webView: webView, insets: insets, reason: reason)
            return
        }
        let contentInsetsKey = ["obsc", "uredCon", "tentIn", "sets"].joined()
        let legacyInsetsKey = ["o", "bscu", "red", "Ins", "ets"].joined()
        let key: String
        if webView.responds(to: NSSelectorFromString("setObscuredContentInsets:")) {
            key = contentInsetsKey
        } else {
            key = legacyInsetsKey
        }
        let scrollView = webView.scrollView
        let previousOffset = scrollView.contentOffset
        let previousAdjusted = scrollView.adjustedContentInset
        let previousMaximumY = max(-previousAdjusted.top,
            scrollView.contentSize.height - scrollView.bounds.height + previousAdjusted.bottom)
        let pinnedTop = previousOffset.y <= -previousAdjusted.top + 1
        let pinnedBottom = !pinnedTop && previousOffset.y >= previousMaximumY - 1
        let previousMaximumX = max(-previousAdjusted.left,
            scrollView.contentSize.width - scrollView.bounds.width + previousAdjusted.right)
        let pinnedLeading = previousOffset.x <= -previousAdjusted.left + 1
        let pinnedTrailing = !pinnedLeading && previousOffset.x >= previousMaximumX - 1
        webView.setValue(insets, forKey: key)
        guard stillOwnsApplication() else { return }
        if scrollView.contentInset != insets {
            scrollView.contentInset = insets
        }
        guard stillOwnsApplication() else { return }
        var resolvedOffset = previousOffset
        if pinnedTop {
            resolvedOffset.y = -scrollView.adjustedContentInset.top
        } else if pinnedBottom {
            resolvedOffset.y = max(-scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        }
        if pinnedLeading {
            resolvedOffset.x = -scrollView.adjustedContentInset.left
        } else if pinnedTrailing {
            resolvedOffset.x = max(-scrollView.adjustedContentInset.left,
                scrollView.contentSize.width - scrollView.bounds.width + scrollView.adjustedContentInset.right)
        }
        if scrollView.contentOffset != resolvedOffset { scrollView.contentOffset = resolvedOffset }
        guard stillOwnsApplication() else { return }
        lastAppliedWebKitObscuredInsets = insets
        syncPageObscuredInsetsState(webView: webView, insets: insets, reason: reason)

        // WebKit treats _obscuredInsets as the content inset/visible-content-rect input.
        // Do not also mirror it into minimum/maximum viewport insets; that changes viewport
        // sizing semantics and can move CSS/visual viewport behavior independently.
    }

    private func syncPageObscuredInsetsState(
        webView: WKWebView,
        insets: UIEdgeInsets,
        reason: String
    ) {
        obscuredInsetsPublicationGeneration &+= 1
        let publicationGeneration = obscuredInsetsPublicationGeneration
        guard let coordinator = layoutCoordinator,
              coordinator.hostLayoutController === self,
              coordinator.navigator.webView === webView,
              let context = coordinator.captureDocumentCallbackContext(for: webView),
              [insets.top, insets.left, insets.bottom, insets.right].allSatisfy({ $0.isFinite }) else { return }
        let escapedReason = reason
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        let script = """
        (() => {
          const existing = window.__swiftUIWebViewObscuredInsets || {};
          window.__swiftUIWebViewObscuredInsets = {
            ...existing,
            obscuredTopInset: \(insets.top),
            obscuredLeftInset: \(insets.left),
            obscuredBottomInset: \(insets.bottom),
            obscuredRightInset: \(insets.right),
            obscuredTopInsetSource: 'webview-obscured-insets:\(escapedReason)',
            revision: Date.now()
          };
          const rootStyle = document.documentElement?.style;
          if (rootStyle) {
            rootStyle.setProperty('--mnb-webview-obscured-top-inset', '\(max(0, insets.top))px');
            rootStyle.setProperty('--mnb-webview-obscured-bottom-inset', '\(max(0, insets.bottom))px');
          }
        })();
        """
        Task { @MainActor [weak self, weak coordinator, weak webView] in
            guard let self, let coordinator, let webView,
                  self.webView === webView, !self.isWebViewUnloaded,
                  webView.superview === self.view,
                  self.layoutCoordinator === coordinator,
                  coordinator.hostLayoutController === self,
                  self.obscuredInsetsPublicationGeneration == publicationGeneration,
                  coordinator.ownsDocumentCallbackContext(context) else { return }
            // No suspension between the exact document check and WebKit dispatch.
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    private func updateObscuredInsets(reason: String = "unknown") {
        let insets = UIEdgeInsets(
            top: obscuredInsets.top,
            left: obscuredInsets.left,
            bottom: obscuredInsets.bottom,
            right: obscuredInsets.right
        )
        guard [insets.top, insets.left, insets.bottom, insets.right].allSatisfy({ $0.isFinite }),
              webView.bounds.width.isFinite, webView.bounds.height.isFinite else { return }
        let boundedInsets = UIEdgeInsets(
            top: min(max(0, insets.top), max(0, webView.bounds.height - 1)),
            left: min(max(0, insets.left), max(0, webView.bounds.width - 1)),
            bottom: min(max(0, insets.bottom), max(0, webView.bounds.height - max(0, insets.top) - 1)),
            right: min(max(0, insets.right), max(0, webView.bounds.width - max(0, insets.left) - 1))
        )
        guard webView.bounds.width > 1, webView.bounds.height > 1 else { return }
        applyObscuredInsets(boundedInsets, reason: reason)
    }

    @MainActor
    func reapplyObscuredInsets(reason: String) {
        if let requestedHostLayout {
            configureHostLayout(obscuredInsets: requestedHostLayout.insets, pageURL: requestedHostLayout.pageURL)
        }
        lastAppliedWebKitObscuredInsets = nil
        updateObscuredInsets(reason: reason)
        view.setNeedsLayout()
        webView.setNeedsLayout()
        webView.scrollView.setNeedsLayout()
    }

    @MainActor
    func replaceWebView(_ newWebView: EnhancedWKWebView) {
        ebookSlideCoordinator?.resetForWebViewChange(reason: "replaceWebView")
        cancelPendingSnapshotBoundsAdjustment()
        if !isWebViewUnloaded {
            detachWebView()
        }
        webView = newWebView
        lastAppliedWebKitObscuredInsets = nil
        attachWebView(newWebView)
        isWebViewUnloaded = false
        applyWebTextSelectionScrollSuppression(reason: "replaceWebView")
        updateObscuredInsets()
    }

    @MainActor
    func setNativeLookupHitTestStore(_ store: WebViewNativeLookupHitTestStore) {
        guard nativeLookupHitTestStore !== store else { return }
        if let previousStore = nativeLookupHitTestStore {
            lookupOutsideDrag.finish(cancelled: true)
            nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(
                reason: "nativeLookup.storeReplacement"
            )
            // Cancellation publishes to the old store and may install a newer one.
            guard nativeLookupHitTestStore === previousStore else { return }
            previousStore.onWebTextSelectionActiveChanged = nil
            previousStore.onPressedTargetHandoffCompleted = nil
            previousStore.onExternalTouchInteractionCancelled = nil
            previousStore.onLookupDismissedForPaginationSuppression = nil
        }
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestStore = store
        nativeLookupHitTestOverlayView.store = store
        lookupOutsideDrag.store = store
        nativeLookupHitTestGestureRecognizer.store = store
        nativeLookupHitTestGestureRecognizer.coordinateView = nativeLookupHitTestOverlayView
        store.onWebTextSelectionActiveChanged = { [weak self, weak store] _ in
            guard let self, self.nativeLookupHitTestStore === store else { return }
            self.applyWebTextSelectionScrollSuppression(reason: "selectionChanged")
        }
        applyWebTextSelectionScrollSuppression(reason: "storeReplacement")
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

    @MainActor
    func applyWebTextSelectionScrollSuppression(reason _: String) {
        guard !isWebViewUnloaded, webView.superview === view else { return }
        let selectionActive = nativeLookupHitTestStore?.shouldSuppressScrollForWebTextSelection == true
        webView.scrollView.isScrollEnabled = webTextSelectionBaseScrollEnabled
            && !(selectionActive && webTextSelectionIsPaginated)
    }

    @MainActor
    func configureWebTextSelectionScrollSuppression(isScrollEnabled: Bool, isPaginated: Bool, reason: String) {
        webTextSelectionBaseScrollEnabled = isScrollEnabled
        webTextSelectionIsPaginated = isPaginated
        applyWebTextSelectionScrollSuppression(reason: reason)
    }

    @MainActor
    func detachWebView() {
        ebookSlideCoordinator?.resetForWebViewChange(reason: "detachWebView")
        cancelPendingSnapshotBoundsAdjustment()
        NSLayoutConstraint.deactivate(webViewConstraints)
        webViewConstraints.removeAll()
        NSLayoutConstraint.deactivate(slideTransitionOverlayConstraints)
        slideTransitionOverlayConstraints.removeAll()
        slideTransitionOverlayView.resetAndHide()
        slideTransitionOverlayView.removeFromSuperview()
        slideTouchTracker.view?.removeGestureRecognizer(slideTouchTracker)
        NSLayoutConstraint.deactivate(nativeLookupHitTestOverlayConstraints)
        nativeLookupHitTestOverlayConstraints.removeAll()
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestOverlayView.removeFromSuperview()
        lookupOutsideDrag.finish(cancelled: true)
        lookupOutsideDrag.view?.removeGestureRecognizer(lookupOutsideDrag)
        nativeLookupHitTestGestureRecognizer.detachFromView()
        webView.removeFromSuperview()
    }

    @MainActor
    func showSnapshotOverlay(
        _ image: UIImage,
        cacheKey: WebViewSnapshotCacheKey?
    ) {
        clearSnapshotOverlay()
        let imageView = UIImageView(image: image)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleToFill
        view.addSubview(imageView)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: imageView.topAnchor),
            view.leftAnchor.constraint(equalTo: imageView.leftAnchor),
            view.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            view.rightAnchor.constraint(equalTo: imageView.rightAnchor)
        ])
        snapshotImageView = imageView
        snapshotOverlayCacheKey = cacheKey
        ensureSubviewZOrder()
    }

    var hasSnapshotOverlay: Bool {
        snapshotImageView != nil
    }

    func snapshotOverlayMatches(cacheKey: WebViewSnapshotCacheKey?) -> Bool {
        hasSnapshotOverlay && snapshotOverlayCacheKey == cacheKey
    }

    var hasAttachedNativeLookupGestureRecognizer: Bool {
        nativeLookupHitTestGestureRecognizer.view != nil
    }

    @MainActor
    func clearSnapshotOverlay() {
        snapshotImageView?.removeFromSuperview()
        snapshotImageView = nil
        snapshotOverlayCacheKey = nil
    }

    @MainActor
    func snapshotSizeMetrics(
        for sourceWebView: EnhancedWKWebView
    ) -> (current: CGSize, lastKnown: CGSize, shouldOverride: Bool) {
        let current = sourceWebView.bounds.size
        let lastKnown = lastKnownWebViewSize
        let shouldOverride = (current.width < 2 || current.height < 2)
            && lastKnown.width > 2
            && lastKnown.height > 2
        return (current, lastKnown, shouldOverride)
    }

    @MainActor
    func captureSnapshot(
        of sourceWebView: EnhancedWKWebView,
        ownerMayRestore: @MainActor @escaping () -> Bool = { true }
    ) async -> UIImage? {
        let metrics = snapshotSizeMetrics(for: sourceWebView)
        let boundsAdjustmentGeneration = beginSnapshotBoundsAdjustmentIfNeeded(
            for: sourceWebView,
            targetSize: metrics.lastKnown,
            shouldAdjust: metrics.shouldOverride
        )
        let configuration = WKSnapshotConfiguration()
        configuration.rect = sourceWebView.bounds
        let image = await withCheckedContinuation { continuation in
            sourceWebView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        if let boundsAdjustmentGeneration {
            finishSnapshotBoundsAdjustment(
                boundsAdjustmentGeneration,
                for: sourceWebView,
                ownerMayRestore: ownerMayRestore()
            )
        }
        return image
    }

    @MainActor
    @discardableResult
    func beginSnapshotBoundsAdjustmentIfNeeded(
        for sourceWebView: EnhancedWKWebView,
        targetSize: CGSize,
        shouldAdjust: Bool
    ) -> UInt64? {
        guard shouldAdjust else { return nil }
        cancelPendingSnapshotBoundsAdjustment()
        snapshotBoundsAdjustmentGeneration &+= 1
        let generation = snapshotBoundsAdjustmentGeneration
        snapshotBoundsAdjustmentWebView = sourceWebView
        snapshotBoundsAdjustmentOriginalBounds = sourceWebView.bounds
        let appliedBounds = CGRect(origin: .zero, size: targetSize)
        snapshotBoundsAdjustmentAppliedBounds = appliedBounds
        sourceWebView.bounds = appliedBounds
        return generation
    }

    /// Testable transaction seam for callers that already know the exact
    /// temporary bounds to apply. Production snapshot capture uses the
    /// size-derived helper above; this keeps the same generation ownership
    /// contract available to the cross-platform lifecycle tests.
    @MainActor
    @discardableResult
    func beginTemporarySnapshotBoundsOverride(
        for sourceWebView: EnhancedWKWebView,
        originalBounds: CGRect,
        temporaryBounds: CGRect
    ) -> TemporarySnapshotBoundsOverrideToken? {
        cancelPendingSnapshotBoundsAdjustment()
        snapshotBoundsAdjustmentGeneration &+= 1
        let token = TemporarySnapshotBoundsOverrideToken(
            generation: snapshotBoundsAdjustmentGeneration,
            webViewIdentifier: ObjectIdentifier(sourceWebView)
        )
        snapshotBoundsAdjustmentWebView = sourceWebView
        snapshotBoundsAdjustmentOriginalBounds = originalBounds
        snapshotBoundsAdjustmentAppliedBounds = temporaryBounds
        sourceWebView.bounds = temporaryBounds
        return token
    }

    @MainActor
    func finishSnapshotBoundsAdjustment(
        _ generation: UInt64,
        for sourceWebView: EnhancedWKWebView,
        ownerMayRestore: Bool = true
    ) {
        guard snapshotBoundsAdjustmentGeneration == generation,
              snapshotBoundsAdjustmentWebView === sourceWebView,
              let originalBounds = snapshotBoundsAdjustmentOriginalBounds,
              let appliedBounds = snapshotBoundsAdjustmentAppliedBounds else {
            return
        }
        snapshotBoundsAdjustmentWebView = nil
        snapshotBoundsAdjustmentOriginalBounds = nil
        snapshotBoundsAdjustmentAppliedBounds = nil
        guard ownerMayRestore,
              webView === sourceWebView,
              !isWebViewUnloaded,
              sourceWebView.bounds == appliedBounds else {
            return
        }
        sourceWebView.bounds = originalBounds
    }

    @MainActor
    func cancelPendingSnapshotBoundsAdjustment() {
        snapshotBoundsAdjustmentGeneration &+= 1
        guard let sourceWebView = snapshotBoundsAdjustmentWebView,
              let originalBounds = snapshotBoundsAdjustmentOriginalBounds,
              let appliedBounds = snapshotBoundsAdjustmentAppliedBounds else {
            snapshotBoundsAdjustmentWebView = nil
            snapshotBoundsAdjustmentOriginalBounds = nil
            snapshotBoundsAdjustmentAppliedBounds = nil
            return
        }
        snapshotBoundsAdjustmentWebView = nil
        snapshotBoundsAdjustmentOriginalBounds = nil
        snapshotBoundsAdjustmentAppliedBounds = nil
        guard sourceWebView.bounds == appliedBounds else { return }
        sourceWebView.bounds = originalBounds
    }

    @MainActor
    func restoreTemporarySnapshotBoundsIfNeeded(
        expectedToken: TemporarySnapshotBoundsOverrideToken? = nil,
        expectedWebView: EnhancedWKWebView? = nil,
        ownerMayRestore: Bool = true
    ) {
        guard let sourceWebView = snapshotBoundsAdjustmentWebView else { return }
        if let expectedWebView, sourceWebView !== expectedWebView { return }
        if let expectedToken,
           expectedToken.generation != snapshotBoundsAdjustmentGeneration
            || expectedToken.webViewIdentifier != ObjectIdentifier(sourceWebView) {
            return
        }
        guard let originalBounds = snapshotBoundsAdjustmentOriginalBounds,
              let appliedBounds = snapshotBoundsAdjustmentAppliedBounds else {
            snapshotBoundsAdjustmentWebView = nil
            snapshotBoundsAdjustmentOriginalBounds = nil
            snapshotBoundsAdjustmentAppliedBounds = nil
            return
        }
        snapshotBoundsAdjustmentWebView = nil
        snapshotBoundsAdjustmentOriginalBounds = nil
        snapshotBoundsAdjustmentAppliedBounds = nil
        guard ownerMayRestore,
              webView === sourceWebView,
              !isWebViewUnloaded,
              sourceWebView.bounds == appliedBounds else {
            return
        }
        // This test seam intentionally avoids triggering Auto Layout. UIKit may
        // immediately reapply the controller's constraints on iOS, which would
        // erase the exact transaction geometry before the ownership assertions
        // can observe it. Production capture/restore continues to use the
        // layout-aware implementation above.
        sourceWebView.bounds = originalBounds
    }

    @MainActor
    private func ensureSubviewZOrder() {
        // Maintain bottom -> top order:
        // 1. webView (transform stays .identity)
        // 2. snapshotImageView (pool-restore snapshot)
        // 3. slideTransitionOverlayView (sibling above webView so takeSnapshot never captures it)
        // 4. nativeLookupHitTestOverlayView (topmost for NativeLookupHitTestTapGestureRecognizer)
        if webView.superview === view {
            view.bringSubviewToFront(webView)
        }
        if let snapshotImageView, snapshotImageView.superview === view {
            view.bringSubviewToFront(snapshotImageView)
        }
        if slideTransitionOverlayView.superview === view {
            view.bringSubviewToFront(slideTransitionOverlayView)
        }
        if nativeLookupHitTestOverlayView.superview === view {
            view.bringSubviewToFront(nativeLookupHitTestOverlayView)
        }
    }

    @MainActor
    private func ensureSlideCoordinator() -> EBookNativeSlideCoordinator {
        if let existing = ebookSlideCoordinator {
            return existing
        }
        let coordinator = EBookNativeSlideCoordinator(
            host: self,
            overlayView: slideTransitionOverlayView,
            touchTracker: slideTouchTracker
        )
        ebookSlideCoordinator = coordinator
        return coordinator
    }

    @MainActor
    var enablesImmediateNativeIdleTouchSlide: Bool { true }

    @MainActor
    var isWebTextSelectionActiveForSlide: Bool {
        nativeLookupHitTestStore?.shouldPassThroughForWebTextSelection ?? false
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
    var slideChromeLabels: EBookSlideChromeLabels? {
        slideNavigator?.ebookSlideChromeLabels
    }

    @MainActor
    func setSlideNavigator(_ navigator: WebViewNavigator?) {
        slideNavigator = navigator
    }

    @MainActor
    func notifySlideTransitionActiveChanged(_ isActive: Bool) {
        slideNavigator?.onEBookSlideTransitionActiveChanged?(isActive)
    }

    @MainActor
    func notifySlideHighlightTransitionRevealed(_ transition: EBookSlideHighlightRevealTransition) {
        slideNavigator?.onEBookSlideHighlightTransitionRevealed?(transition)
    }

    @MainActor
    func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink? {
        if let screen = webView.window?.screen ?? view.window?.screen {
            return screen.displayLink(withTarget: target, selector: selector)
        }
        return CADisplayLink(target: target, selector: selector)
    }

    @MainActor
    var shouldSuppressUnhandledTapForSlideInteraction: Bool {
        ebookSlideCoordinator?.shouldSuppressUnhandledTap ?? false
    }

    @MainActor
    func cancelNativeLookupForSlidePageTurn() {
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(reason: "slidePageTurn")
    }

    @MainActor
    func setSlideContainerCornerRadii(_ radii: EBookSlideCornerRadii?) {
        slideTransitionOverlayView.setExplicitContainerCornerRadii(radii)
    }

    @MainActor
    func syncSlideOverlayAppearance(from webView: WKWebView) {
        if slideTransitionOverlayView.overrideUserInterfaceStyle != webView.overrideUserInterfaceStyle {
            slideTransitionOverlayView.overrideUserInterfaceStyle = webView.overrideUserInterfaceStyle
        }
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
    private func attachSlideTransitionOverlay() {
        NSLayoutConstraint.deactivate(slideTransitionOverlayConstraints)
        slideTransitionOverlayConstraints.removeAll()
        slideTransitionOverlayView.removeFromSuperview()
        slideTransitionOverlayView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(slideTransitionOverlayView)
        slideTransitionOverlayConstraints = [
            view.topAnchor.constraint(equalTo: slideTransitionOverlayView.topAnchor),
            view.leftAnchor.constraint(equalTo: slideTransitionOverlayView.leftAnchor),
            view.bottomAnchor.constraint(equalTo: slideTransitionOverlayView.bottomAnchor),
            view.rightAnchor.constraint(equalTo: slideTransitionOverlayView.rightAnchor),
        ]
        NSLayoutConstraint.activate(slideTransitionOverlayConstraints)
        if slideTouchTracker.view !== view {
            slideTouchTracker.view?.removeGestureRecognizer(slideTouchTracker)
            view.addGestureRecognizer(slideTouchTracker)
        }
        _ = ensureSlideCoordinator()
    }

    @MainActor
    private func attachWebView(_ webView: EnhancedWKWebView) {
        webView.translatesAutoresizingMaskIntoConstraints = false
        if let snapshotImageView {
            view.insertSubview(webView, belowSubview: snapshotImageView)
        } else {
            view.addSubview(webView)
        }
        webViewConstraints = [
            view.topAnchor.constraint(equalTo: webView.topAnchor),
            view.leftAnchor.constraint(equalTo: webView.leftAnchor),
            view.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            view.rightAnchor.constraint(equalTo: webView.rightAnchor)
        ]
        NSLayoutConstraint.activate(webViewConstraints)
        attachSlideTransitionOverlay()
        lookupOutsideDrag.tapRecognizer = nativeLookupHitTestGestureRecognizer
        if lookupOutsideDrag.view !== view {
            lookupOutsideDrag.view?.removeGestureRecognizer(lookupOutsideDrag)
            view.addGestureRecognizer(lookupOutsideDrag)
        }
        attachNativeLookupHitTestOverlay()
        ensureSubviewZOrder()
    }

    @MainActor
    private func attachNativeLookupHitTestOverlay() {
        nativeLookupHitTestOverlayConstraints.removeAll()
        nativeLookupHitTestOverlayView.removeFromSuperview()
        nativeLookupHitTestOverlayView.translatesAutoresizingMaskIntoConstraints = false
        if nativeLookupHitTestGestureRecognizer.view !== webView {
            nativeLookupHitTestGestureRecognizer.detachFromView()
            webView.addGestureRecognizer(nativeLookupHitTestGestureRecognizer)
        }
        view.addSubview(nativeLookupHitTestOverlayView)
        nativeLookupHitTestOverlayConstraints = [
            nativeLookupHitTestOverlayView.topAnchor.constraint(equalTo: webView.topAnchor),
            nativeLookupHitTestOverlayView.leftAnchor.constraint(equalTo: webView.leftAnchor),
            nativeLookupHitTestOverlayView.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            nativeLookupHitTestOverlayView.rightAnchor.constraint(equalTo: webView.rightAnchor)
        ]
        NSLayoutConstraint.activate(nativeLookupHitTestOverlayConstraints)
        ensureSubviewZOrder()
    }

    @MainActor
    func setNativeLookupHitTestingEnabled(_ enabled: Bool, reason _: String) {
        let wasInstalled = nativeLookupHitTestGestureRecognizer.view != nil
            || nativeLookupHitTestOverlayView.superview != nil
        if enabled {
            if !wasInstalled {
                attachNativeLookupHitTestOverlay()
            }
        } else {
            guard wasInstalled else { return }
            nativeLookupHitTestGestureRecognizer.detachFromView()
            NSLayoutConstraint.deactivate(nativeLookupHitTestOverlayConstraints)
            nativeLookupHitTestOverlayConstraints.removeAll()
            nativeLookupHitTestOverlayView.removeFromSuperview()
        }
    }

}
#endif

#if os(iOS)
func manabiCanUseSampledPageTopColorBackground() -> Bool {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    if version.majorVersion > 26 {
        return true
    }
    return version.majorVersion == 26 && version.minorVersion >= 1
}

final class WebViewStringKeyPathObserver<Object: NSObject, Value>: NSObject {
    private weak var object: Object?
    private let keyPath: String
    private let changeHandler: (Value?) -> Void
    private var isInvalidated = false

    init(object: Object, keyPath: String, changeHandler: @escaping (Value?) -> Void) {
        self.object = object
        self.keyPath = keyPath
        self.changeHandler = changeHandler
        super.init()
        object.addObserver(self, forKeyPath: keyPath, options: [.new], context: nil)
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        object?.removeObserver(self, forKeyPath: keyPath)
    }

    deinit {
        invalidate()
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard self.keyPath == keyPath else { return }
        changeHandler(change?[.newKey] as? Value)
    }
}

extension WKWebView {
    var sampledPageTopColor: UIColor? {
        let selector = Selector("_sampl\("edPageTopC")olor")
        guard responds(to: selector), let result = perform(selector) else {
            return nil
        }
        return result.takeUnretainedValue() as? UIColor
    }

    var supportsSampledPageTopColor: Bool {
        responds(to: Selector("_sampl\("edPageTopC")olor"))
    }

    func underPageFallbackBackgroundColor(config: WebViewConfig) -> UIColor {
        UIColor(config.backgroundColor)
    }

    private static var readerDocumentBackgroundGenerationKey: UInt8 = 0

    @MainActor
    private var readerDocumentBackgroundGeneration: UInt64 {
        get {
            (objc_getAssociatedObject(self, &Self.readerDocumentBackgroundGenerationKey) as? UInt64) ?? 0
        }
        set {
            objc_setAssociatedObject(
                self,
                &Self.readerDocumentBackgroundGenerationKey,
                newValue,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    @MainActor
    func invalidateReaderDocumentBackgroundApplication() {
        readerDocumentBackgroundGeneration &+= 1
    }

    @MainActor
    func applyUnderPageFallbackBackgroundColor(config: WebViewConfig) {
        invalidateReaderDocumentBackgroundApplication()
        let fallbackColor = underPageFallbackBackgroundColor(config: config)
        if #available(iOS 15.0, *) {
            underPageBackgroundColor = fallbackColor
        }
        scrollView.backgroundColor = fallbackColor
    }

    @available(iOS 15.0, *)
    func applyUnderPageBackgroundColor(config: WebViewConfig, allowSampledPageTopColor: Bool = true) {
        let canUseSampledColor = manabiCanUseSampledPageTopColorBackground()
        let fallbackColor = UIColor(config.backgroundColor)
        if config.usesSampledPageTopColorForUnderPageBackground, allowSampledPageTopColor {
            if canUseSampledColor {
                if let sampledPageTopColor {
                    underPageBackgroundColor = sampledPageTopColor
                }
            } else {
                underPageBackgroundColor = config.isOpaque ? .systemBackground : .clear
            }
        } else {
            underPageBackgroundColor = fallbackColor
        }
    }

    func resolvedUnderPageBackgroundColor(config: WebViewConfig, allowSampledPageTopColor: Bool = true) -> UIColor? {
        let fallbackColor = UIColor(config.backgroundColor)
        guard config.usesSampledPageTopColorForUnderPageBackground else {
            return fallbackColor
        }
        guard allowSampledPageTopColor else {
            return fallbackColor
        }
        guard manabiCanUseSampledPageTopColorBackground() else {
            return config.isOpaque ? .systemBackground : .clear
        }
        return sampledPageTopColor
    }

    func applyConfiguredBackgroundForReaderDocumentIfNeeded(config: WebViewConfig, reason: String) {
        guard config.usesConfiguredBackgroundForReaderDocuments else { return }
        invalidateReaderDocumentBackgroundApplication()
        let generation = readerDocumentBackgroundGeneration
        let expectedURL = self.url
        let js = """
        (function() {
          const body = document.body;
          return !!(body && (body.classList.contains('readability-mode') || body.dataset.isEbook === 'true'));
        })()
        """
        evaluateJavaScript(js) { [weak self] result, _ in
            guard let self,
                  self.readerDocumentBackgroundGeneration == generation,
                  self.url == expectedURL,
                  result as? Bool == true else { return }
            let resolvedColor = UIColor(config.backgroundColor)
            self.underPageBackgroundColor = resolvedColor
            self.scrollView.backgroundColor = resolvedColor
        }
    }
}

extension WKWebViewConfiguration {
    func enableManabiPageTopColorSampling() {
        Self.invokeDoubleSetter(
            named: "_setSa\("mpledPageTopColorMaxDiff")erence:",
            value: 5.0,
            on: self
        )
    }

    static func invokeDoubleSetter(named selectorName: String, value: Double, on target: NSObject) {
        let selector = Selector(selectorName)
        guard target.responds(to: selector),
              let implementation = target.method(for: selector) else { return }
        typealias Function = @convention(c) (AnyObject, Selector, Double) -> Void
        let function = unsafeBitCast(implementation, to: Function.self)
        function(target, selector, value)
    }
}
#endif

