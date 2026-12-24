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
internal typealias WebViewSnapshotPlatformImage = UIImage
#elseif os(macOS)
import AppKit
internal typealias WebViewSnapshotPlatformImage = NSImage
#endif

#if os(iOS)
func applyTopScrollEdgeEffectHidden(_ isHidden: Bool, in view: UIView) {
    if #available(iOS 26.0, *), let scrollView = view as? UIScrollView {
        scrollView.topEdgeEffect.isHidden = isHidden
    }
    view.subviews.forEach { applyTopScrollEdgeEffectHidden(isHidden, in: $0) }
}

func applyTopScrollEdgeEffectHidden(_ isHidden: Bool, to webView: WKWebView) {
    applyTopScrollEdgeEffectHidden(isHidden, in: webView)
    var ancestor = webView.superview
    while let view = ancestor {
        if #available(iOS 26.0, *), let scrollView = view as? UIScrollView {
            scrollView.topEdgeEffect.isHidden = isHidden
        }
        ancestor = view.superview
    }
}
#endif

public enum WebViewDocumentContextInvalidationReason: String, Sendable {
    case navigationCommitted
    case webContentProcessTerminated
    case webViewDetached
}

public enum WebViewNavigationFailureDisposition: String, Equatable, Sendable {
    /// No previously committed document remains authoritative for callbacks.
    case terminal
    /// A provisional replacement failed before commit, so the previously
    /// committed document remains mounted and authoritative.
    case preservedCommittedDocument
}

let swiftUIWebViewDebugBuildEnabled: Bool = {
#if DEBUG
    true
#else
    false
#endif
}()

let swiftUIWebViewPageTurnDiagnosticsEnabled: Bool = {
#if DEBUG
    let environment = ProcessInfo.processInfo.environment
    return environment["MANABI_PAGE_TURN_INTERACTION_DIAGNOSTIC"] == "1"
        || environment["MANABI_PAGE_TURN_IDENTITY_DIAGNOSTIC"] == "1"
#else
    return false
#endif
}()

@inline(__always)
func readerLoadElapsedString(since start: Date?, now: Date = Date()) -> String {
    guard let start else { return "nil" }
    return String(format: "%.3fs", now.timeIntervalSince(start))
}

@inline(__always)
func readerLoadLog(
    _ stage: String,
    _ metadata: @autoclosure () -> [String: String] = [:]
) {
#if DEBUG
    let payload = metadata()
        .sorted { $0.key < $1.key }
        .map { "\($0.key)=\($0.value)" }
        .joined(separator: " ")
    if payload.isEmpty {
        Swift.debugPrint("# READERLOAD stage=\(stage)")
    } else {
        Swift.debugPrint("# READERLOAD stage=\(stage) \(payload)")
    }
#endif
}

let readerLoadStaleLoadingStateThreshold: Double = 0.050
let readerLoadVerboseUIViewControllerLoggingEnabled: Bool = {
#if DEBUG
    ProcessInfo.processInfo.environment["MANABI_READERLOAD_VERBOSE_UIVIEWCONTROLLER"] == "1"
#else
    false
#endif
}()

let readerLoadUITestTraceEnabled: Bool = {
#if DEBUG
    ProcessInfo.processInfo.arguments.contains("--reader-load-trace")
#else
    false
#endif
}()

/// Tracks reader loads between issuance and WebKit's provisional-navigation callback.
///
/// `ReaderContent` uses this narrow signal to ignore transient `about:blank` loads
/// without coupling content loading to a particular navigator instance.
@MainActor
public final class WebViewReaderLoadActivity {
    public static let shared = WebViewReaderLoadActivity()

    private final class WeakOwner {
        weak var value: AnyObject?

        init(_ value: AnyObject) {
            self.value = value
        }
    }

    private var pendingLoadOwners = [UUID: WeakOwner]()

    public var hasPendingPreProvisionalLoad: Bool {
        pendingLoadOwners = pendingLoadOwners.filter { $0.value.value != nil }
        return !pendingLoadOwners.isEmpty
    }

    func begin(_ id: UUID, owner: AnyObject) {
        pendingLoadOwners[id] = WeakOwner(owner)
    }

    func end(_ id: UUID) {
        pendingLoadOwners.removeValue(forKey: id)
    }
}

#if DEBUG
let readerLoadIssueGapWarningThreshold: TimeInterval = 0.750
let readerLoadCommitGapWarningThreshold: TimeInterval = 0.750
let internalReaderLoaderStartedAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.startedAt."
let internalReaderLoaderResponseAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.responseAt."
let internalReaderLoaderDataAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.dataAt."
let internalReaderLoaderFinishedAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.finishedAt."
let activeInternalReaderLoaderTraceIDKey = "SwiftUIWebView.activeInternalReaderLoader.traceID"
let activeInternalReaderLoaderURLKey = "SwiftUIWebView.activeInternalReaderLoader.url"
let readerLoadPreProvisionalWarningThreshold: TimeInterval = 2.0
private let readerLoadCorrelationMaxAge: TimeInterval = 30

@inline(__always)
func readerLoadCorrelationTimestamp(
    forKey key: String,
    baseline: Date?,
    now: Date
) -> Date? {
    let timestamp = UserDefaults.standard.double(forKey: key)
    guard timestamp > 0 else { return nil }
    let resolved = Date(timeIntervalSince1970: timestamp)
    if let baseline, resolved.timeIntervalSince(baseline) < -0.050 {
        return nil
    }
    guard now.timeIntervalSince(resolved) <= readerLoadCorrelationMaxAge else {
        return nil
    }
    return resolved
}

@inline(__always)
func clearReaderLoaderCorrelationTimestamps(for urlString: String) {
    let defaults = UserDefaults.standard
    defaults.removeObject(forKey: internalReaderLoaderStartedAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderResponseAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderDataAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderFinishedAtKeyPrefix + urlString)
}
#endif

@inline(__always)
@MainActor
func beginPooledContentUnkeyedNavigation(
    _ webView: WKWebView,
    navigation: WKNavigation? = nil
) {
    (webView as? EnhancedWKWebView)?.beginUnkeyedNavigation(
        navigation: navigation
    )
}

func readerLoadSceneStateString(for webView: WKWebView?) -> String {
    #if os(iOS)
    guard let scene = webView?.window?.windowScene else { return "nil" }
    switch scene.activationState {
    case .unattached:
        return "unattached"
    case .foregroundActive:
        return "foregroundActive"
    case .foregroundInactive:
        return "foregroundInactive"
    case .background:
        return "background"
    @unknown default:
        return "unknown"
    }
    #else
    return "unsupported"
    #endif
}

@inline(__always)
func canonicalContentURLForReaderLoader(_ url: URL?) -> URL? {
    guard let url, isInternalReaderLoaderURL(url) else { return nil }
    func supportedTarget(_ candidate: URL) -> Bool {
        guard let scheme = candidate.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https":
            return candidate.host?.isEmpty == false
        case "reader-file":
            guard let parts = URLComponents(url: candidate, resolvingAgainstBaseURL: false) else { return false }
            return parts.host?.lowercased() == "file"
                && parts.user == nil && parts.password == nil && parts.port == nil
                && (parts.percentEncodedPath.hasPrefix("/load/local/")
                    || parts.percentEncodedPath.hasPrefix("/load/icloud/"))
        case "ebook", "ebook-url", "epub", "pdf", "pdf-url":
            return true
        case "internal", "about":
            if isInternalReaderLoaderURL(candidate) { return true }
            guard let parts = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  let items = parts.queryItems, items.count == 1,
                  items[0].name == "key", items[0].value?.isEmpty == false else { return false }
            return scheme == "about" ? parts.path == "snippet"
                : parts.host?.lowercased() == "local" && parts.path == "/snippet"
        default:
            return false
        }
    }
    var source = url
    var visited = Set<URL>()
    while isInternalReaderLoaderURL(source) {
        guard visited.insert(source).inserted,
              let parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              let items = parts.queryItems, items.count == 1,
              items[0].name == "reader-url", let value = items[0].value, !value.isEmpty else { return nil }
        let candidate: URL?
        if let parsed = URL(string: value), parsed.scheme != nil {
            candidate = parsed
        } else {
            candidate = value.removingPercentEncoding.flatMap { URL(string: $0) }
        }
        guard let candidate, supportedTarget(candidate) else { return nil }
        if let fragment = parts.percentEncodedFragment {
            var content = URLComponents(url: candidate, resolvingAgainstBaseURL: false)
            content?.percentEncodedFragment = fragment
            guard let resolved = content?.url else { return nil }
            source = resolved
        } else {
            source = candidate
        }
    }
    return supportedTarget(source) ? source : nil
}

@inline(__always)
func isInternalReaderLoaderURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.scheme?.lowercased() == "internal"
        && url.host?.lowercased() == "local"
        && url.path == "/load/reader"
}

@inline(__always)
func shouldResetThroughAboutBlankBeforeInternalReaderLoad(
    currentURL: URL?,
    requestURL: URL?
) -> Bool {
    guard isInternalReaderLoaderURL(requestURL),
          let currentURL else {
        return false
    }
    if currentURL.absoluteString == "about:blank" || isInternalReaderLoaderURL(currentURL) {
        return false
    }
    guard let scheme = currentURL.scheme?.lowercased() else {
        return false
    }
    return !["http", "https", "about"].contains(scheme)
}

@inline(__always)
func readerLoadObjectIDString(_ value: AnyObject?) -> String {
    guard let value else { return "nil" }
    return String(describing: ObjectIdentifier(value))
}

@MainActor public let webViewProcessPool = WKProcessPool()

@globalActor
public actor WebViewActor {
    public static let shared = WebViewActor()
}

public struct WebViewMessageHandlersKey: EnvironmentKey {
    public static let defaultValue: WebViewMessageHandlers = .init()
}

public extension EnvironmentValues {
    var webViewMessageHandlers: WebViewMessageHandlers {
        get { self[WebViewMessageHandlersKey.self] }
        set { self[WebViewMessageHandlersKey.self] = newValue }
    }
}

public struct WebViewMessageHandlers: Sendable {
    /// Named app providers owned by this handler collection, never a global
    /// owner registration. Composition collisions permanently withdraw evidence.
    public let receiptEvidenceProviders: [String: WebViewMessageReceiptCapture.Provider]
    public let handlers: OrderedDictionary<String, @Sendable (WebViewMessage) async -> Void>
    public let cancellationHandlers: OrderedDictionary<
        String,
        @MainActor @Sendable (WebViewMessage) -> Void
    >
    /// Handler names that may receive isolated-world user-activation evidence.
    public let trustedUserActionHandlerNames: Set<String>
    /// Handler names that must never dispatch without that evidence.
    public let requiredTrustedUserActionHandlerNames: Set<String>
    
    public init(
        _ handlers: OrderedDictionary<String, @Sendable (WebViewMessage) async -> Void> = [:],
        cancellationHandlers: OrderedDictionary<
            String,
            @MainActor @Sendable (WebViewMessage) -> Void
        > = [:],
        trustedUserActionHandlerNames: Set<String> = [],
        requiredTrustedUserActionHandlerNames: Set<String> = [],
        receiptEvidenceProviders: [String: WebViewMessageReceiptCapture.Provider] = [:]
    ) {
        self.receiptEvidenceProviders = receiptEvidenceProviders
        self.handlers = handlers
        self.cancellationHandlers = cancellationHandlers
        self.trustedUserActionHandlerNames = trustedUserActionHandlerNames
            .union(requiredTrustedUserActionHandlerNames)
        self.requiredTrustedUserActionHandlerNames =
            requiredTrustedUserActionHandlerNames
    }
    
    public init(
        _ pairs: [(String, @Sendable (WebViewMessage) async -> Void)],
        cancellationHandlers: OrderedDictionary<
            String,
            @MainActor @Sendable (WebViewMessage) -> Void
        > = [:],
        trustedUserActionHandlerNames: Set<String> = [],
        requiredTrustedUserActionHandlerNames: Set<String> = [],
        receiptEvidenceProviders: [String: WebViewMessageReceiptCapture.Provider] = [:]
    ) {
        self.init(
            OrderedDictionary(uniqueKeysWithValues: pairs),
            cancellationHandlers: cancellationHandlers,
            trustedUserActionHandlerNames: trustedUserActionHandlerNames,
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames,
            receiptEvidenceProviders: receiptEvidenceProviders
        )
    }

    @MainActor
    public func captureReceiptEvidence(_ receipt: WebViewMessageReceipt) -> WebViewMessageReceiptEvidence {
        WebViewMessageReceiptCapture.capture(receipt, scopedProviders: receiptEvidenceProviders)
    }

    static func runComposedHandlers<Message: Sendable>(
        first: @Sendable (Message) async -> Void,
        second: @Sendable (Message) async -> Void,
        message: Message
    ) async {
        await first(message)
        guard !Task.isCancelled else { return }
        await second(message)
    }
    
    public func composing(_ other: WebViewMessageHandlers) -> WebViewMessageHandlers {
        var merged = handlers
        for (k, h) in other.handlers {
            if let existing = merged[k] {
                merged[k] = { @Sendable message in
                    await Self.runComposedHandlers(
                        first: existing,
                        second: h,
                        message: message
                    )
                }
            } else {
                merged[k] = h
            }
        }
        var mergedCancellationHandlers = cancellationHandlers
        for (name, handler) in other.cancellationHandlers {
            if let existing = mergedCancellationHandlers[name] {
                mergedCancellationHandlers[name] = { @MainActor message in
                    existing(message)
                    handler(message)
                }
            } else {
                mergedCancellationHandlers[name] = handler
            }
        }
        return WebViewMessageHandlers(
            merged,
            cancellationHandlers: mergedCancellationHandlers,
            trustedUserActionHandlerNames:
                trustedUserActionHandlerNames
                    .union(other.trustedUserActionHandlerNames),
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames
                    .union(other.requiredTrustedUserActionHandlerNames),
            receiptEvidenceProviders: receiptEvidenceProviders.merging(other.receiptEvidenceProviders) {
                _, _ in { _ in nil }
            }
        )
    }
    
    public static func + (lhs: WebViewMessageHandlers, rhs: WebViewMessageHandlers) -> WebViewMessageHandlers {
        lhs.composing(rhs)
    }
    
    public func updating(_ name: String, handler: @Sendable @escaping (WebViewMessage) async -> Void) -> WebViewMessageHandlers {
        var copy = handlers
        copy[name] = handler
        return WebViewMessageHandlers(
            copy,
            cancellationHandlers: cancellationHandlers,
            trustedUserActionHandlerNames: trustedUserActionHandlerNames,
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames,
            receiptEvidenceProviders: receiptEvidenceProviders
        )
    }

    public func updatingCancellationHandler(
        _ name: String,
        handler: @MainActor @Sendable @escaping (WebViewMessage) -> Void
    ) -> WebViewMessageHandlers {
        var copy = cancellationHandlers
        copy[name] = handler
        return WebViewMessageHandlers(
            handlers,
            cancellationHandlers: copy,
            trustedUserActionHandlerNames: trustedUserActionHandlerNames,
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames,
            receiptEvidenceProviders: receiptEvidenceProviders
        )
    }

    /// Requires an isolated-world, one-shot user activation before dispatching
    /// this page-world handler.
    public func requiringTrustedUserAction(
        _ name: String
    ) -> WebViewMessageHandlers {
        WebViewMessageHandlers(
            handlers,
            cancellationHandlers: cancellationHandlers,
            trustedUserActionHandlerNames:
                trustedUserActionHandlerNames.union([name]),
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames.union([name]),
            receiptEvidenceProviders: receiptEvidenceProviders
        )
    }

    /// Attaches user-activation evidence when present while allowing the
    /// handler to decide whether a particular payload requires it.
    public func acceptingTrustedUserAction(
        _ name: String
    ) -> WebViewMessageHandlers {
        WebViewMessageHandlers(
            handlers,
            cancellationHandlers: cancellationHandlers,
            trustedUserActionHandlerNames:
                trustedUserActionHandlerNames.union([name]),
            requiredTrustedUserActionHandlerNames:
                requiredTrustedUserActionHandlerNames,
            receiptEvidenceProviders: receiptEvidenceProviders
        )
    }
}

struct WebViewPendingDocumentCallbackTask {
    let task: Task<Void, Never>
    let cancellationHandler: (@MainActor @Sendable () -> Void)?
}

struct WebViewDocumentCallbackContext: Equatable {
    let webViewID: ObjectIdentifier
    let generation: UInt64
}

@MainActor
func cancelPendingWebViewDocumentCallbackTasks(
    _ pendingTasks: inout [UUID: WebViewPendingDocumentCallbackTask]
) {
    let tasks = Array(pendingTasks.values)
    pendingTasks.removeAll()
    for pendingTask in tasks {
        pendingTask.task.cancel()
        pendingTask.cancellationHandler?()
    }
}

#if os(iOS)
public typealias BuildMenuType = (UIMenuBuilder) -> Void
#elseif os(macOS)
public typealias BuildMenuType = (Any) -> Void
#endif

public enum WebViewPaginationMode: Int, CaseIterable, Sendable {
    case unpaginated = 0
    case leftToRight = 1
    case rightToLeft = 2
    case topToBottom = 3
    case bottomToTop = 4

    public var usesViewHeightAsPageLength: Bool {
        switch self {
        case .leftToRight, .rightToLeft, .unpaginated:
            true
        case .topToBottom, .bottomToTop:
            false
        }
    }

    public var isPaginated: Bool {
        self != .unpaginated
    }
}

public struct WebViewPaginationConfiguration: Equatable, Sendable {
    public static let disabled = WebViewPaginationConfiguration(mode: .unpaginated)

    public let mode: WebViewPaginationMode
    public let storedPageLength: CGFloat
    public let effectivePageLength: CGFloat
    public let gapBetweenPages: CGFloat
    public let behavesLikeColumns: Bool
    public let layoutSize: CGSize

    public init(
        mode: WebViewPaginationMode,
        storedPageLength: CGFloat = 0,
        effectivePageLength: CGFloat = 0,
        gapBetweenPages: CGFloat = 0,
        behavesLikeColumns: Bool = true,
        layoutSize: CGSize = .zero
    ) {
        self.mode = mode
        self.storedPageLength = storedPageLength
        self.effectivePageLength = effectivePageLength
        self.gapBetweenPages = gapBetweenPages
        self.behavesLikeColumns = behavesLikeColumns
        self.layoutSize = layoutSize
    }

    public var usesViewLength: Bool {
        storedPageLength == 0
    }

    public func resolvingEffectivePageLength(using fallbackLayoutSize: CGSize) -> WebViewPaginationConfiguration {
        let resolvedLayoutSize = resolvedLayoutSize(using: fallbackLayoutSize)
        let resolvedEffectivePageLength: CGFloat
        if !mode.isPaginated {
            resolvedEffectivePageLength = 0
        } else if storedPageLength == 0 {
            resolvedEffectivePageLength = mode.usesViewHeightAsPageLength
                ? resolvedLayoutSize.height
                : resolvedLayoutSize.width
        } else {
            resolvedEffectivePageLength = storedPageLength
        }
        return WebViewPaginationConfiguration(
            mode: mode,
            storedPageLength: mode.isPaginated ? storedPageLength : 0,
            effectivePageLength: resolvedEffectivePageLength,
            gapBetweenPages: mode.isPaginated ? gapBetweenPages : 0,
            behavesLikeColumns: mode.isPaginated ? behavesLikeColumns : true,
            layoutSize: resolvedLayoutSize
        )
    }

    public func structuralIdentity(using fallbackLayoutSize: CGSize) -> WebViewPaginationStructuralIdentity {
        let resolved = resolvingEffectivePageLength(using: fallbackLayoutSize)
        return WebViewPaginationStructuralIdentity(
            mode: resolved.mode,
            storedPageLength: resolved.storedPageLength,
            gapBetweenPages: resolved.gapBetweenPages,
            behavesLikeColumns: resolved.behavesLikeColumns,
            layoutSize: resolved.layoutSize
        )
    }

    public var dictionaryRepresentation: [String: String] {
        [
            "mode": "\(mode.rawValue)",
            "storedPageLength": "\(storedPageLength)",
            "effectivePageLength": "\(effectivePageLength)",
            "gapBetweenPages": "\(gapBetweenPages)",
            "behavesLikeColumns": "\(behavesLikeColumns)",
            "layoutWidth": "\(layoutSize.width)",
            "layoutHeight": "\(layoutSize.height)",
            "usesViewLength": "\(usesViewLength)"
        ]
    }

    private func resolvedLayoutSize(using fallbackLayoutSize: CGSize) -> CGSize {
        let candidate = layoutSize == .zero ? fallbackLayoutSize : layoutSize
        return CGSize(width: max(0, candidate.width), height: max(0, candidate.height))
    }
}

public struct WebViewPaginationStructuralIdentity: Equatable, Sendable {
    public let mode: WebViewPaginationMode
    public let storedPageLength: CGFloat
    public let gapBetweenPages: CGFloat
    public let behavesLikeColumns: Bool
    public let layoutSize: CGSize
}

public enum WebViewPaginationVisibleUnitKind: String, Codable, Equatable, Sendable {
    case singlePage
    case pageSpread
    case paginatedRowSet
}

public enum WebViewPaginationVisibleUnitAxis: String, Codable, Equatable, Sendable {
    case horizontal
    case vertical
}

public enum WebViewPaginationSpreadSlotKind: String, Codable, Equatable, Sendable {
    case blank
    case page
}

public struct WebViewPaginationSpreadSlot: Codable, Equatable, Sendable {
    public let kind: WebViewPaginationSpreadSlotKind
    public let pageIndex: Int?

    public init(kind: WebViewPaginationSpreadSlotKind, pageIndex: Int? = nil) {
        self.kind = kind
        self.pageIndex = pageIndex
    }
}

public struct WebViewPaginationSpread: Codable, Equatable, Sendable {
    public let index: Int?
    public let slots: [WebViewPaginationSpreadSlot]

    public init(index: Int?, slots: [WebViewPaginationSpreadSlot]) {
        self.index = index
        self.slots = slots
    }

    public var pageIndices: [Int] {
        slots.compactMap(\.pageIndex)
    }

    public var dictionaryRepresentation: [String: String] {
        [
            "spreadIndex": index.map(String.init) ?? "nil",
            "spreadSlots": slots
                .map { slot in
                    "\(slot.kind.rawValue):\(slot.pageIndex.map(String.init) ?? "nil")"
                }
                .joined(separator: ",")
        ]
    }
}

public struct WebViewPaginationSpreadSequence: Codable, Equatable, Sendable {
    public let spreads: [WebViewPaginationSpread]
    public let currentIndex: Int?

    public init(spreads: [WebViewPaginationSpread], currentIndex: Int?) {
        self.spreads = spreads
        self.currentIndex = currentIndex
    }

    public var currentSpread: WebViewPaginationSpread? {
        guard let currentIndex, spreads.indices.contains(currentIndex) else { return nil }
        return spreads[currentIndex]
    }

    public var dictionaryRepresentation: [String: String] {
        [
            "spreadSequenceCount": String(spreads.count),
            "spreadSequenceCurrentIndex": currentIndex.map(String.init) ?? "nil",
        ]
    }
}

func webViewPaginationSpreadSlot(from value: Any?) -> WebViewPaginationSpreadSlot? {
    guard let dictionary = value as? [String: Any] else { return nil }
    if let blank = dictionary["blank"] as? Bool, blank {
        return WebViewPaginationSpreadSlot(kind: .blank)
    }
    guard let pageIndex = dictionary["pageIndex"] as? Int else { return nil }
    return WebViewPaginationSpreadSlot(kind: .page, pageIndex: pageIndex)
}

func webViewPaginationSpread(from value: Any?) -> WebViewPaginationSpread? {
    guard let dictionary = value as? [String: Any] else { return nil }
    let leadingSlot = webViewPaginationSpreadSlot(from: dictionary["leadingSlot"])
    let trailingSlot = webViewPaginationSpreadSlot(from: dictionary["trailingSlot"])
    let slots: [WebViewPaginationSpreadSlot] = [leadingSlot, trailingSlot].compactMap { $0 }
    guard !slots.isEmpty else { return nil }
    return WebViewPaginationSpread(index: dictionary["index"] as? Int, slots: slots)
}

func webViewPaginationSpreadSequence(from value: Any?) -> WebViewPaginationSpreadSequence? {
    guard let dictionary = value as? [String: Any] else { return nil }
    guard let spreadValues = dictionary["spreads"] as? [Any] else { return nil }
    let spreads = spreadValues.compactMap(webViewPaginationSpread(from:))
    guard !spreads.isEmpty else { return nil }
    return WebViewPaginationSpreadSequence(
        spreads: spreads,
        currentIndex: dictionary["currentIndex"] as? Int
    )
}

func webViewPaginationDestinationAvailability(
    spread: WebViewPaginationSpread?,
    pageCount: Int?
) -> String? {
    guard let spread else { return nil }
    if spread.slots.count >= 2 {
        let leadingBlank = spread.slots.first?.kind == .blank
        let trailingBlank = spread.slots.last?.kind == .blank
        switch (leadingBlank, trailingBlank) {
        case (true, false):
            return "first"
        case (false, true):
            return "second"
        default:
            break
        }
    }

    let pageIndices = spread.pageIndices
    if pageIndices.count > 1 {
        return "both"
    }
    guard let pageIndex = pageIndices.first else { return "unavailable" }
    if pageIndex == 0 {
        return "first"
    }
    if let pageCount, pageIndex == max(0, pageCount - 1) {
        return "second"
    }
    return "both"
}

func webViewPaginationPageOffsetRange(
    visiblePageIndices: [Int]?
) -> WebViewPaginationPageOffsetRange? {
    guard let visiblePageIndices,
          let lowerBound = visiblePageIndices.min(),
          let upperBound = visiblePageIndices.max() else {
        return nil
    }
    return WebViewPaginationPageOffsetRange(lowerBound: lowerBound, upperBound: upperBound)
}

func webViewPaginationCurrentContentLocation(
    spread: WebViewPaginationSpread?,
    visiblePageIndices: [Int]?
) -> WebViewPaginationCurrentContentLocation? {
    guard let visiblePageIndices, !visiblePageIndices.isEmpty else { return nil }
    if visiblePageIndices.count > 1 {
        return .center
    }
    if spread?.slots.first?.kind == .blank {
        return .trailing
    }
    return .leading
}

func webViewPaginationVisibleUnit(
    spreadSequence: WebViewPaginationSpreadSequence?
) -> WebViewPaginationVisibleUnit? {
    guard let spreadSequence,
          let currentIndex = spreadSequence.currentIndex,
          spreadSequence.spreads.indices.contains(currentIndex) else {
        return nil
    }
    let currentSpread = spreadSequence.spreads[currentIndex]
    let pageIndices = currentSpread.pageIndices
    guard !pageIndices.isEmpty else { return nil }
    let hasLeadingSingleton = currentSpread.slots.first?.kind == .blank
    let hasTrailingSingleton = currentSpread.slots.last?.kind == .blank
    let visiblePageCount = pageIndices.count
    let kind: WebViewPaginationVisibleUnitKind = visiblePageCount > 1 ? .pageSpread : .singlePage
    let spreadPagesAllowedForViewport = spreadSequence.spreads.contains { spread in
        let visiblePageIndices = spread.pageIndices
        if visiblePageIndices.count > 1 {
            return true
        }
        return visiblePageIndices.count == 1 && spread.slots.contains(where: { $0.kind == .blank })
    }
    return WebViewPaginationVisibleUnit(
        kind: kind,
        axis: .horizontal,
        visiblePageCount: visiblePageCount,
        primarySpacing: 0,
        chromeGutterWidth: 0,
        currentUnitIndex: currentIndex,
        leadingPageIndex: pageIndices.first,
        trailingPageIndex: pageIndices.last,
        hasLeadingSingleton: hasLeadingSingleton,
        hasTrailingSingleton: hasTrailingSingleton,
        spreadPagesAllowedForViewport: spreadPagesAllowedForViewport
    )
}

public struct WebViewPaginationVisibleUnit: Codable, Equatable, Sendable {
    public let kind: WebViewPaginationVisibleUnitKind
    public let axis: WebViewPaginationVisibleUnitAxis
    public let visiblePageCount: Int
    public let primarySpacing: CGFloat
    public let chromeGutterWidth: CGFloat
    public let currentUnitIndex: Int?
    public let leadingPageIndex: Int?
    public let trailingPageIndex: Int?
    public let hasLeadingSingleton: Bool
    public let hasTrailingSingleton: Bool
    public let spreadPagesAllowedForViewport: Bool

    public init(
        kind: WebViewPaginationVisibleUnitKind,
        axis: WebViewPaginationVisibleUnitAxis,
        visiblePageCount: Int,
        primarySpacing: CGFloat = 0,
        chromeGutterWidth: CGFloat? = nil,
        currentUnitIndex: Int?,
        leadingPageIndex: Int?,
        trailingPageIndex: Int?,
        hasLeadingSingleton: Bool,
        hasTrailingSingleton: Bool,
        spreadPagesAllowedForViewport: Bool
    ) {
        self.kind = kind
        self.axis = axis
        self.visiblePageCount = visiblePageCount
        self.primarySpacing = primarySpacing
        self.chromeGutterWidth = chromeGutterWidth ?? primarySpacing
        self.currentUnitIndex = currentUnitIndex
        self.leadingPageIndex = leadingPageIndex
        self.trailingPageIndex = trailingPageIndex
        self.hasLeadingSingleton = hasLeadingSingleton
        self.hasTrailingSingleton = hasTrailingSingleton
        self.spreadPagesAllowedForViewport = spreadPagesAllowedForViewport
    }

    public static let singlePage = WebViewPaginationVisibleUnit(
        kind: .singlePage,
        axis: .horizontal,
        visiblePageCount: 1,
        primarySpacing: 0,
        chromeGutterWidth: 0,
        currentUnitIndex: nil,
        leadingPageIndex: nil,
        trailingPageIndex: nil,
        hasLeadingSingleton: false,
        hasTrailingSingleton: false,
        spreadPagesAllowedForViewport: false
    )

    public var dictionaryRepresentation: [String: String] {
        [
            "visibleUnitKind": kind.rawValue,
            "visibleUnitAxis": axis.rawValue,
            "visiblePageCount": "\(visiblePageCount)",
            "primarySpacing": "\(primarySpacing)",
            "chromeGutterWidth": "\(chromeGutterWidth)",
            "currentUnitIndex": currentUnitIndex.map(String.init) ?? "nil",
            "leadingPageIndex": leadingPageIndex.map(String.init) ?? "nil",
            "trailingPageIndex": trailingPageIndex.map(String.init) ?? "nil",
            "hasLeadingSingleton": "\(hasLeadingSingleton)",
            "hasTrailingSingleton": "\(hasTrailingSingleton)",
            "spreadPagesAllowedForViewport": "\(spreadPagesAllowedForViewport)"
        ]
    }
}

public enum WebViewPaginationPageLabelDisplayMode: String, Codable, Equatable, Sendable {
    case singleLabel
    case multipleLabels
}

public enum WebViewPageNavigationStyle: String, Codable, Equatable, Sendable {
    case paged
    case verticalScroll
    case horizontalScroll
}

public enum WebViewPaginationPageNumberMode: String, Codable, Equatable, Sendable {
    case digitalBook
    case printEdition
}

public enum WebViewPaginationPublicationSource: String, Codable, Equatable, Sendable {
    case cache
    case template
    case pagination
}

public enum WebViewPaginationContentHostState: String, Codable, Equatable, Sendable {
    case initial
    case waitingOnContentView
    case preparingContentView
    case placeholderViewAvailable
    case contentViewAvailable
    case preparingForReuse
}

public enum WebViewPaginationPreloadStrategy: String, Codable, Equatable, Sendable {
    case conservative
    case standard
    case aggressive
}

public enum WebViewPaginationCurrentContentLocation: String, Codable, Equatable, Sendable {
    case center
    case leading
    case trailing
}

public enum WebViewPaginationRequestedLocationKind: String, Codable, Equatable, Sendable {
    case anchor
    case cfi
    case progress
    case rect
    case pageNumber
    case href
    case history
}

public struct WebViewPaginationRequestedLocation: Codable, Equatable, Sendable {
    public let kind: WebViewPaginationRequestedLocationKind
    public let value: String
    public let surroundingContext: String?
    public let rectX: Double?
    public let rectY: Double?
    public let rectWidth: Double?
    public let rectHeight: Double?
    public let isRequestedPageChange: Bool

    public init(
        kind: WebViewPaginationRequestedLocationKind,
        value: String,
        surroundingContext: String? = nil,
        rectX: Double? = nil,
        rectY: Double? = nil,
        rectWidth: Double? = nil,
        rectHeight: Double? = nil,
        isRequestedPageChange: Bool = false
    ) {
        self.kind = kind
        self.value = value
        self.surroundingContext = surroundingContext
        self.rectX = rectX
        self.rectY = rectY
        self.rectWidth = rectWidth
        self.rectHeight = rectHeight
        self.isRequestedPageChange = isRequestedPageChange
    }
}

public struct WebViewPaginationPageOffsetRange: Codable, Equatable, Sendable {
    public let lowerBound: Int
    public let upperBound: Int

    public init(lowerBound: Int, upperBound: Int) {
        self.lowerBound = lowerBound
        self.upperBound = upperBound
    }
}

public struct WebViewPaginationPageLabelPolicy: Codable, Equatable, Sendable {
    public let displayMode: WebViewPaginationPageLabelDisplayMode
    public let usesPhysicalPageLabels: Bool
    public let allowsMultipleLabelsInMultiUnitLayout: Bool

    public init(
        displayMode: WebViewPaginationPageLabelDisplayMode,
        usesPhysicalPageLabels: Bool,
        allowsMultipleLabelsInMultiUnitLayout: Bool = false
    ) {
        self.displayMode = displayMode
        self.usesPhysicalPageLabels = usesPhysicalPageLabels
        self.allowsMultipleLabelsInMultiUnitLayout = allowsMultipleLabelsInMultiUnitLayout
    }

    public static let singleLabel = WebViewPaginationPageLabelPolicy(
        displayMode: .singleLabel,
        usesPhysicalPageLabels: false,
        allowsMultipleLabelsInMultiUnitLayout: false
    )

    public var dictionaryRepresentation: [String: String] {
        [
            "pageLabelDisplayMode": displayMode.rawValue,
            "usesPhysicalPageLabels": "\(usesPhysicalPageLabels)",
            "allowsMultipleLabelsInMultiUnitLayout": "\(allowsMultipleLabelsInMultiUnitLayout)"
        ]
    }
}

public struct WebViewPaginationStateEnrichment: Codable, Equatable, Sendable {
    public let visibleUnit: WebViewPaginationVisibleUnit?
    public let pageLabelPolicy: WebViewPaginationPageLabelPolicy?
    public let currentPageDisplayLabel: String?
    public let currentPhysicalPageLabel: String?
    public let pageNavigationStyle: WebViewPageNavigationStyle?
    public let allowsMultipleColumns: Bool?
    public let pageNumberMode: WebViewPaginationPageNumberMode?
    public let paginationComplete: Bool?
    public let configurationKey: String?
    public let publicationSource: WebViewPaginationPublicationSource?
    public let contentHostState: WebViewPaginationContentHostState?
    public let preloadStrategy: WebViewPaginationPreloadStrategy?
    public let currentContentLocation: WebViewPaginationCurrentContentLocation?
    public let requestedLocation: WebViewPaginationRequestedLocation?
    public let pageOffsetsDisplayed: [Int]?
    public let pageOffsetRange: WebViewPaginationPageOffsetRange?
    public let currentPageIndex: Int?
    public let visiblePageIndices: [Int]?
    public let canMoveForward: Bool?
    public let canMoveBackward: Bool?
    public let forwardDestinationAvailability: String?
    public let backwardDestinationAvailability: String?
    public let currentSpread: WebViewPaginationSpread?
    public let destinationSpread: WebViewPaginationSpread?
    public let spreadSequence: WebViewPaginationSpreadSequence?

    public init(
        visibleUnit: WebViewPaginationVisibleUnit? = nil,
        pageLabelPolicy: WebViewPaginationPageLabelPolicy? = nil,
        currentPageDisplayLabel: String? = nil,
        currentPhysicalPageLabel: String? = nil,
        pageNavigationStyle: WebViewPageNavigationStyle? = nil,
        allowsMultipleColumns: Bool? = nil,
        pageNumberMode: WebViewPaginationPageNumberMode? = nil,
        paginationComplete: Bool? = nil,
        configurationKey: String? = nil,
        publicationSource: WebViewPaginationPublicationSource? = nil,
        contentHostState: WebViewPaginationContentHostState? = nil,
        preloadStrategy: WebViewPaginationPreloadStrategy? = nil,
        currentContentLocation: WebViewPaginationCurrentContentLocation? = nil,
        requestedLocation: WebViewPaginationRequestedLocation? = nil,
        pageOffsetsDisplayed: [Int]? = nil,
        pageOffsetRange: WebViewPaginationPageOffsetRange? = nil,
        currentPageIndex: Int? = nil,
        visiblePageIndices: [Int]? = nil,
        canMoveForward: Bool? = nil,
        canMoveBackward: Bool? = nil,
        forwardDestinationAvailability: String? = nil,
        backwardDestinationAvailability: String? = nil,
        currentSpread: WebViewPaginationSpread? = nil,
        destinationSpread: WebViewPaginationSpread? = nil,
        spreadSequence: WebViewPaginationSpreadSequence? = nil
    ) {
        self.visibleUnit = visibleUnit
        self.pageLabelPolicy = pageLabelPolicy
        self.currentPageDisplayLabel = currentPageDisplayLabel
        self.currentPhysicalPageLabel = currentPhysicalPageLabel
        self.pageNavigationStyle = pageNavigationStyle
        self.allowsMultipleColumns = allowsMultipleColumns
        self.pageNumberMode = pageNumberMode
        self.paginationComplete = paginationComplete
        self.configurationKey = configurationKey
        self.publicationSource = publicationSource
        self.contentHostState = contentHostState
        self.preloadStrategy = preloadStrategy
        self.currentContentLocation = currentContentLocation
        self.requestedLocation = requestedLocation
        self.pageOffsetsDisplayed = pageOffsetsDisplayed
        self.pageOffsetRange = pageOffsetRange
        self.currentPageIndex = currentPageIndex
        self.visiblePageIndices = visiblePageIndices
        self.canMoveForward = canMoveForward
        self.canMoveBackward = canMoveBackward
        self.forwardDestinationAvailability = forwardDestinationAvailability
        self.backwardDestinationAvailability = backwardDestinationAvailability
        self.currentSpread = currentSpread
        self.destinationSpread = destinationSpread
        self.spreadSequence = spreadSequence
    }
}

public struct WebViewPaginationState: Equatable, Sendable {
    public let desiredConfiguration: WebViewPaginationConfiguration
    public let appliedConfiguration: WebViewPaginationConfiguration?
    public let pageCount: Int?
    public let visibleUnit: WebViewPaginationVisibleUnit?
    public let pageLabelPolicy: WebViewPaginationPageLabelPolicy?
    public let currentPageDisplayLabel: String?
    public let currentPhysicalPageLabel: String?
    public let pageNavigationStyle: WebViewPageNavigationStyle?
    public let allowsMultipleColumns: Bool?
    public let pageNumberMode: WebViewPaginationPageNumberMode?
    public let paginationComplete: Bool?
    public let configurationKey: String?
    public let publicationSource: WebViewPaginationPublicationSource?
    public let contentHostState: WebViewPaginationContentHostState?
    public let preloadStrategy: WebViewPaginationPreloadStrategy?
    public let currentContentLocation: WebViewPaginationCurrentContentLocation?
    public let requestedLocation: WebViewPaginationRequestedLocation?
    public let pageOffsetsDisplayed: [Int]?
    public let pageOffsetRange: WebViewPaginationPageOffsetRange?
    public let currentPageIndex: Int?
    public let visiblePageIndices: [Int]?
    public let canMoveForward: Bool?
    public let canMoveBackward: Bool?
    public let forwardDestinationAvailability: String?
    public let backwardDestinationAvailability: String?
    public let currentSpread: WebViewPaginationSpread?
    public let destinationSpread: WebViewPaginationSpread?
    public let spreadSequence: WebViewPaginationSpreadSequence?
    public let mountedHostIdentifier: String?
    public let appliedHostIdentifier: String?
    public let isAppliedToMountedHost: Bool
    public let usedViewLengthInference: Bool
    public let lastApplyReason: String?
    public let lastUpdatedAt: Date?

    public init(
        desiredConfiguration: WebViewPaginationConfiguration,
        appliedConfiguration: WebViewPaginationConfiguration?,
        pageCount: Int?,
        visibleUnit: WebViewPaginationVisibleUnit? = nil,
        pageLabelPolicy: WebViewPaginationPageLabelPolicy? = nil,
        currentPageDisplayLabel: String? = nil,
        currentPhysicalPageLabel: String? = nil,
        pageNavigationStyle: WebViewPageNavigationStyle? = nil,
        allowsMultipleColumns: Bool? = nil,
        pageNumberMode: WebViewPaginationPageNumberMode? = nil,
        paginationComplete: Bool? = nil,
        configurationKey: String? = nil,
        publicationSource: WebViewPaginationPublicationSource? = nil,
        contentHostState: WebViewPaginationContentHostState? = nil,
        preloadStrategy: WebViewPaginationPreloadStrategy? = nil,
        currentContentLocation: WebViewPaginationCurrentContentLocation? = nil,
        requestedLocation: WebViewPaginationRequestedLocation? = nil,
        pageOffsetsDisplayed: [Int]? = nil,
        pageOffsetRange: WebViewPaginationPageOffsetRange? = nil,
        currentPageIndex: Int? = nil,
        visiblePageIndices: [Int]? = nil,
        canMoveForward: Bool? = nil,
        canMoveBackward: Bool? = nil,
        forwardDestinationAvailability: String? = nil,
        backwardDestinationAvailability: String? = nil,
        currentSpread: WebViewPaginationSpread? = nil,
        destinationSpread: WebViewPaginationSpread? = nil,
        spreadSequence: WebViewPaginationSpreadSequence? = nil,
        mountedHostIdentifier: String?,
        appliedHostIdentifier: String?,
        isAppliedToMountedHost: Bool,
        usedViewLengthInference: Bool,
        lastApplyReason: String?,
        lastUpdatedAt: Date?
    ) {
        self.desiredConfiguration = desiredConfiguration
        self.appliedConfiguration = appliedConfiguration
        self.pageCount = pageCount
        self.visibleUnit = visibleUnit
        self.pageLabelPolicy = pageLabelPolicy
        self.currentPageDisplayLabel = currentPageDisplayLabel
        self.currentPhysicalPageLabel = currentPhysicalPageLabel
        self.pageNavigationStyle = pageNavigationStyle
        self.allowsMultipleColumns = allowsMultipleColumns
        self.pageNumberMode = pageNumberMode
        self.paginationComplete = paginationComplete
        self.configurationKey = configurationKey
        self.publicationSource = publicationSource
        self.contentHostState = contentHostState
        self.preloadStrategy = preloadStrategy
        self.currentContentLocation = currentContentLocation
        self.requestedLocation = requestedLocation
        self.pageOffsetsDisplayed = pageOffsetsDisplayed
        self.pageOffsetRange = pageOffsetRange
        self.currentPageIndex = currentPageIndex
        self.visiblePageIndices = visiblePageIndices
        self.canMoveForward = canMoveForward
        self.canMoveBackward = canMoveBackward
        self.forwardDestinationAvailability = forwardDestinationAvailability
        self.backwardDestinationAvailability = backwardDestinationAvailability
        self.currentSpread = currentSpread
        self.destinationSpread = destinationSpread
        self.spreadSequence = spreadSequence
        self.mountedHostIdentifier = mountedHostIdentifier
        self.appliedHostIdentifier = appliedHostIdentifier
        self.isAppliedToMountedHost = isAppliedToMountedHost
        self.usedViewLengthInference = usedViewLengthInference
        self.lastApplyReason = lastApplyReason
        self.lastUpdatedAt = lastUpdatedAt
    }

    public var dictionaryRepresentation: [String: String] {
        var values = desiredConfiguration.dictionaryRepresentation
        values["pageCount"] = pageCount.map(String.init) ?? "nil"
        values.merge(visibleUnit?.dictionaryRepresentation ?? [:], uniquingKeysWith: { _, rhs in rhs })
        values.merge(pageLabelPolicy?.dictionaryRepresentation ?? [:], uniquingKeysWith: { _, rhs in rhs })
        values["currentPageDisplayLabel"] = currentPageDisplayLabel ?? "nil"
        values["currentPhysicalPageLabel"] = currentPhysicalPageLabel ?? "nil"
        values["pageNavigationStyle"] = pageNavigationStyle?.rawValue ?? "nil"
        values["allowsMultipleColumns"] = allowsMultipleColumns.map(String.init) ?? "nil"
        values["pageNumberMode"] = pageNumberMode?.rawValue ?? "nil"
        values["paginationComplete"] = paginationComplete.map(String.init) ?? "nil"
        values["configurationKey"] = configurationKey ?? "nil"
        values["publicationSource"] = publicationSource?.rawValue ?? "nil"
        values["contentHostState"] = contentHostState?.rawValue ?? "nil"
        values["preloadStrategy"] = preloadStrategy?.rawValue ?? "nil"
        values["currentContentLocation"] = currentContentLocation?.rawValue ?? "nil"
        values["requestedLocationKind"] = requestedLocation?.kind.rawValue ?? "nil"
        values["requestedLocationValue"] = requestedLocation?.value ?? "nil"
        values["pageOffsetsDisplayed"] = pageOffsetsDisplayed?.map(String.init).joined(separator: ",") ?? "nil"
        if let pageOffsetRange {
            values["pageOffsetRange"] = "\(pageOffsetRange.lowerBound)...\(pageOffsetRange.upperBound)"
        } else {
            values["pageOffsetRange"] = "nil"
        }
        values["currentPageIndex"] = currentPageIndex.map(String.init) ?? "nil"
        values["visiblePageIndices"] = visiblePageIndices?.map(String.init).joined(separator: ",") ?? "nil"
        values["canMoveForward"] = canMoveForward.map(String.init) ?? "nil"
        values["canMoveBackward"] = canMoveBackward.map(String.init) ?? "nil"
        values["forwardDestinationAvailability"] = forwardDestinationAvailability ?? "nil"
        values["backwardDestinationAvailability"] = backwardDestinationAvailability ?? "nil"
        values.merge(currentSpread?.dictionaryRepresentation ?? [:], uniquingKeysWith: { _, rhs in rhs })
        if let destinationSpread {
            values["destinationSpreadIndex"] = destinationSpread.index.map(String.init) ?? "nil"
            values["destinationSpreadSlots"] = destinationSpread.slots
                .map { "\($0.kind.rawValue):\($0.pageIndex.map(String.init) ?? "nil")" }
                .joined(separator: ",")
        } else {
            values["destinationSpreadIndex"] = "nil"
            values["destinationSpreadSlots"] = "nil"
        }
        values.merge(spreadSequence?.dictionaryRepresentation ?? [:], uniquingKeysWith: { _, rhs in rhs })
        values["mountedHostIdentifier"] = mountedHostIdentifier ?? "nil"
        values["appliedHostIdentifier"] = appliedHostIdentifier ?? "nil"
        values["isAppliedToMountedHost"] = "\(isAppliedToMountedHost)"
        values["lastApplyReason"] = lastApplyReason ?? "nil"
        values["lastUpdatedAt"] = lastUpdatedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
        return values
    }

    public static func == (lhs: WebViewPaginationState, rhs: WebViewPaginationState) -> Bool {
        lhs.desiredConfiguration == rhs.desiredConfiguration
        && lhs.appliedConfiguration == rhs.appliedConfiguration
        && lhs.pageCount == rhs.pageCount
        && lhs.visibleUnit == rhs.visibleUnit
        && lhs.pageLabelPolicy == rhs.pageLabelPolicy
        && lhs.currentPageDisplayLabel == rhs.currentPageDisplayLabel
        && lhs.currentPhysicalPageLabel == rhs.currentPhysicalPageLabel
        && lhs.pageNavigationStyle == rhs.pageNavigationStyle
        && lhs.allowsMultipleColumns == rhs.allowsMultipleColumns
        && lhs.pageNumberMode == rhs.pageNumberMode
        && lhs.paginationComplete == rhs.paginationComplete
        && lhs.configurationKey == rhs.configurationKey
        && lhs.publicationSource == rhs.publicationSource
        && lhs.contentHostState == rhs.contentHostState
        && lhs.preloadStrategy == rhs.preloadStrategy
        && lhs.currentContentLocation == rhs.currentContentLocation
        && lhs.requestedLocation == rhs.requestedLocation
        && lhs.pageOffsetsDisplayed == rhs.pageOffsetsDisplayed
        && lhs.pageOffsetRange == rhs.pageOffsetRange
        && lhs.currentPageIndex == rhs.currentPageIndex
        && lhs.visiblePageIndices == rhs.visiblePageIndices
        && lhs.canMoveForward == rhs.canMoveForward
        && lhs.canMoveBackward == rhs.canMoveBackward
        && lhs.forwardDestinationAvailability == rhs.forwardDestinationAvailability
        && lhs.backwardDestinationAvailability == rhs.backwardDestinationAvailability
        && lhs.currentSpread == rhs.currentSpread
        && lhs.destinationSpread == rhs.destinationSpread
        && lhs.spreadSequence == rhs.spreadSequence
        && lhs.mountedHostIdentifier == rhs.mountedHostIdentifier
        && lhs.appliedHostIdentifier == rhs.appliedHostIdentifier
        && lhs.isAppliedToMountedHost == rhs.isAppliedToMountedHost
        && lhs.usedViewLengthInference == rhs.usedViewLengthInference
        && lhs.lastApplyReason == rhs.lastApplyReason
    }

    public func applying(_ enrichment: WebViewPaginationStateEnrichment?) -> WebViewPaginationState {
        guard let enrichment else { return self }
        return WebViewPaginationState(
            desiredConfiguration: desiredConfiguration,
            appliedConfiguration: appliedConfiguration,
            pageCount: pageCount,
            visibleUnit: enrichment.visibleUnit ?? visibleUnit,
            pageLabelPolicy: enrichment.pageLabelPolicy ?? pageLabelPolicy,
            currentPageDisplayLabel: enrichment.currentPageDisplayLabel ?? currentPageDisplayLabel,
            currentPhysicalPageLabel: enrichment.currentPhysicalPageLabel ?? currentPhysicalPageLabel,
            pageNavigationStyle: enrichment.pageNavigationStyle ?? pageNavigationStyle,
            allowsMultipleColumns: enrichment.allowsMultipleColumns ?? allowsMultipleColumns,
            pageNumberMode: enrichment.pageNumberMode ?? pageNumberMode,
            paginationComplete: enrichment.paginationComplete ?? paginationComplete,
            configurationKey: enrichment.configurationKey ?? configurationKey,
            publicationSource: enrichment.publicationSource ?? publicationSource,
            contentHostState: enrichment.contentHostState ?? contentHostState,
            preloadStrategy: enrichment.preloadStrategy ?? preloadStrategy,
            currentContentLocation: enrichment.currentContentLocation ?? currentContentLocation,
            requestedLocation: enrichment.requestedLocation ?? requestedLocation,
            pageOffsetsDisplayed: enrichment.pageOffsetsDisplayed ?? pageOffsetsDisplayed,
            pageOffsetRange: enrichment.pageOffsetRange ?? pageOffsetRange,
            currentPageIndex: enrichment.currentPageIndex ?? currentPageIndex,
            visiblePageIndices: enrichment.visiblePageIndices ?? visiblePageIndices,
            canMoveForward: enrichment.canMoveForward ?? canMoveForward,
            canMoveBackward: enrichment.canMoveBackward ?? canMoveBackward,
            forwardDestinationAvailability: enrichment.forwardDestinationAvailability ?? forwardDestinationAvailability,
            backwardDestinationAvailability: enrichment.backwardDestinationAvailability ?? backwardDestinationAvailability,
            currentSpread: enrichment.currentSpread ?? currentSpread,
            destinationSpread: enrichment.destinationSpread ?? destinationSpread,
            spreadSequence: enrichment.spreadSequence ?? spreadSequence,
            mountedHostIdentifier: mountedHostIdentifier,
            appliedHostIdentifier: appliedHostIdentifier,
            isAppliedToMountedHost: isAppliedToMountedHost,
            usedViewLengthInference: usedViewLengthInference,
            lastApplyReason: lastApplyReason,
            lastUpdatedAt: lastUpdatedAt
        )
    }
}

public enum WebViewPaginationError: Error, LocalizedError {
    case missingSelector(String)

    public var errorDescription: String? {
        switch self {
        case .missingSelector(let selectorName):
            "Missing WKWebView pagination selector: \(selectorName)"
        }
    }
}

@inline(__always)
func webViewPaginationDebugLog(
    _ stage: String,
    _ metadata: @autoclosure () -> [String: Any] = [:]
) {
    #if DEBUG
    guard ProcessInfo.processInfo.environment["MANABI_WEBVIEW_PAGINATION_DEBUG"] == "1" else { return }
    var payload = metadata()
    payload["stage"] = stage
    Swift.debugPrint("# WEBVIEWPAGINATION", payload)
    #endif
}

public struct WebViewState: Equatable, Sendable {
    public internal(set) var isLoading: Bool
    public internal(set) var isProvisionallyNavigating: Bool
    public internal(set) var loadingProgress: Double?
    public internal(set) var pageURL: URL
    public internal(set) var pageTitle: String?
    public internal(set) var pageImageURL: URL?
    public internal(set) var pageIconURL: URL?
    public internal(set) var pageHTML: String?
    public internal(set) var hasReaderRenderReady: Bool
    public internal(set) var mainFrameHTTPStatusCode: Int?
    public internal(set) var error: Error?
    public internal(set) var canGoBack: Bool
    public internal(set) var canGoForward: Bool
    public internal(set) var backList: [WKBackForwardListItem]
    public internal(set) var forwardList: [WKBackForwardListItem]
    public internal(set) var paginationState: WebViewPaginationState?
    public internal(set) var urlTransitionIntent: WebViewURLTransitionIntent? = nil
    /// Exact issued progress identity attached only to a full native commit.
    /// Same-document and KVO publications leave this nil.
    public internal(set) var committedNavigationProgressID: UUID?

    public mutating func markReaderRenderReady() {
        hasReaderRenderReady = true
    }
    
    public static let empty = WebViewState(
        isLoading: false,
        isProvisionallyNavigating: false,
        loadingProgress: nil,
        pageURL: URL(string: "about:blank")!,
        pageTitle: nil,
        pageImageURL: nil,
        pageIconURL: nil,
        pageHTML: nil,
        hasReaderRenderReady: false,
        mainFrameHTTPStatusCode: nil,
        error: nil,
        canGoBack: false,
        canGoForward: false,
        backList: [],
        forwardList: [],
        paginationState: nil,
        committedNavigationProgressID: nil)
    
    public static func == (lhs: WebViewState, rhs: WebViewState) -> Bool {
        lhs.isLoading == rhs.isLoading
        && lhs.isProvisionallyNavigating == rhs.isProvisionallyNavigating
        && lhs.loadingProgress == rhs.loadingProgress
        && lhs.pageURL == rhs.pageURL
        && lhs.pageTitle == rhs.pageTitle
        && lhs.pageImageURL == rhs.pageImageURL
        && lhs.pageIconURL == rhs.pageIconURL
        && lhs.pageHTML == rhs.pageHTML
        && lhs.hasReaderRenderReady == rhs.hasReaderRenderReady
        && lhs.mainFrameHTTPStatusCode == rhs.mainFrameHTTPStatusCode
        && lhs.error?.localizedDescription == rhs.error?.localizedDescription
        && lhs.canGoBack == rhs.canGoBack
        && lhs.canGoForward == rhs.canGoForward
        && lhs.backList == rhs.backList
        && lhs.forwardList == rhs.forwardList
        && lhs.paginationState == rhs.paginationState
        && lhs.urlTransitionIntent?.id == rhs.urlTransitionIntent?.id
        && lhs.committedNavigationProgressID == rhs.committedNavigationProgressID
    }
}

@MainActor
enum WebViewMessageReceiptSequencer {
    private static var nextSequence: UInt64 = 0

    static func reserve() -> UInt64 {
        nextSequence &+= 1
        return nextSequence
    }
}

public struct WebViewMessage: Equatable, @unchecked Sendable {
    public let frameInfo: WKFrameInfo
    let uuid: UUID
    public let name: String
    public let body: Any
    public let receiptSequence: UInt64?
    public let javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken?
    public let trustedUserAction: WebViewTrustedUserAction?
    public let isMainFrame: Bool
    public let requestURL: URL?
    public let mainDocumentURL: URL?

    @MainActor
    public init(
        frameInfo: WKFrameInfo,
        uuid: UUID,
        name: String,
        body: Any,
        receiptSequence: UInt64? = nil,
        javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil,
        trustedUserAction: WebViewTrustedUserAction? = nil
    ) {
        self.frameInfo = frameInfo
        self.uuid = uuid
        self.name = name
        self.body = body
        self.receiptSequence = receiptSequence
        self.javaScriptBindingToken = javaScriptBindingToken
        self.trustedUserAction = trustedUserAction
        self.isMainFrame = frameInfo.isMainFrame
        self.requestURL = frameInfo.request.url
        self.mainDocumentURL = frameInfo.request.mainDocumentURL
    }
    
    public static func == (lhs: WebViewMessage, rhs: WebViewMessage) -> Bool {
        lhs.uuid == rhs.uuid
        && lhs.name == rhs.name && lhs.frameInfo == rhs.frameInfo
    }
}

public struct WebViewNativeLookupHitTarget {
    public let elementID: String
    public let rects: [CGRect]
    public let coordinateOriginInWindow: CGPoint?
    public let lookupPayload: [String: Any]?
    public let frameInfo: WKFrameInfo?
    public let documentURL: URL?
    public let nativeLookupFrameKey: String?
    /// Opaque identity of the exact target publication currently stored by the hit-test store.
    public let nativeLookupPublicationID: UUID?
    public let javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken?
    public let debugUsedInflatedHitRect: Bool?
    public let debugHitRects: [CGRect]
    public let debugDistance: CGFloat?
    public let debugCenterDistance: CGFloat?
    public let debugHitTestPoint: CGPoint?
    public let debugHitTestRebaseX: CGFloat?
    public let debugHitTestRebaseY: CGFloat?

    public init(
        elementID: String,
        rects: [CGRect],
        coordinateOriginInWindow: CGPoint? = nil,
        lookupPayload: [String: Any]? = nil,
        frameInfo: WKFrameInfo? = nil,
        documentURL: URL? = nil,
        nativeLookupFrameKey: String? = nil,
        nativeLookupPublicationID: UUID? = nil,
        javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil,
        debugUsedInflatedHitRect: Bool? = nil,
        debugHitRects: [CGRect] = [],
        debugDistance: CGFloat? = nil,
        debugCenterDistance: CGFloat? = nil,
        debugHitTestPoint: CGPoint? = nil,
        debugHitTestRebaseX: CGFloat? = nil,
        debugHitTestRebaseY: CGFloat? = nil
    ) {
        self.elementID = elementID
        self.rects = rects
        self.coordinateOriginInWindow = coordinateOriginInWindow
        self.lookupPayload = lookupPayload
        self.frameInfo = frameInfo
        self.documentURL = documentURL
        self.nativeLookupFrameKey = nativeLookupFrameKey
        self.nativeLookupPublicationID = nativeLookupPublicationID
        self.javaScriptBindingToken = javaScriptBindingToken
        self.debugUsedInflatedHitRect = debugUsedInflatedHitRect
        self.debugHitRects = debugHitRects
        self.debugDistance = debugDistance
        self.debugCenterDistance = debugCenterDistance
        self.debugHitTestPoint = debugHitTestPoint
        self.debugHitTestRebaseX = debugHitTestRebaseX
        self.debugHitTestRebaseY = debugHitTestRebaseY
    }

    public var projectedRectsForCurrentHitTestOverlay: [CGRect] {
        projectedRectsForCurrentHitTestOverlay(topExpansion: 0)
    }

    public func projectedRectsForCurrentHitTestOverlay(topExpansion: CGFloat) -> [CGRect] {
        let rebaseX = debugHitTestRebaseX ?? 0
        let rebaseY = debugHitTestRebaseY ?? 0
        return rects
            .filter { !$0.isNull && !$0.isEmpty }
            .map { rect in
                var projectedRect = rect.offsetBy(dx: -rebaseX, dy: -rebaseY)
                projectedRect.origin.y -= topExpansion
                projectedRect.size.height += topExpansion
                return projectedRect
            }
    }

    func withNativeLookupPublicationID(_ publicationID: UUID) -> Self {
        Self(
            elementID: elementID,
            rects: rects,
            coordinateOriginInWindow: coordinateOriginInWindow,
            lookupPayload: lookupPayload,
            frameInfo: frameInfo,
            documentURL: documentURL,
            nativeLookupFrameKey: nativeLookupFrameKey,
            nativeLookupPublicationID: publicationID,
            javaScriptBindingToken: javaScriptBindingToken,
            debugUsedInflatedHitRect: debugUsedInflatedHitRect,
            debugHitRects: debugHitRects,
            debugDistance: debugDistance,
            debugCenterDistance: debugCenterDistance,
            debugHitTestPoint: debugHitTestPoint,
            debugHitTestRebaseX: debugHitTestRebaseX,
            debugHitTestRebaseY: debugHitTestRebaseY
        )
    }
}

public struct WebViewNativeLookupHit {
    public let elementID: String
    public let point: CGPoint
    public let rects: [CGRect]
    public let coordinateOriginInWindow: CGPoint?
    public let lookupPayload: [String: Any]?
    public let debugUsedInflatedHitRect: Bool?
    public let debugHitRects: [CGRect]
    public let debugDistance: CGFloat?
    public let debugCenterDistance: CGFloat?
    public let debugHitTestPoint: CGPoint?
    public let debugHitTestRebaseX: CGFloat?
    public let debugHitTestRebaseY: CGFloat?
    public let frameInfo: WKFrameInfo?
    public let documentURL: URL?
    public let nativeLookupFrameKey: String?
    /// Opaque identity of the exact target publication that produced this hit.
    public let nativeLookupPublicationID: UUID?
    public let javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken?

    public init(
        elementID: String,
        point: CGPoint,
        rects: [CGRect] = [],
        coordinateOriginInWindow: CGPoint? = nil,
        lookupPayload: [String: Any]? = nil,
        debugUsedInflatedHitRect: Bool? = nil,
        debugHitRects: [CGRect] = [],
        debugDistance: CGFloat? = nil,
        debugCenterDistance: CGFloat? = nil,
        debugHitTestPoint: CGPoint? = nil,
        debugHitTestRebaseX: CGFloat? = nil,
        debugHitTestRebaseY: CGFloat? = nil,
        frameInfo: WKFrameInfo? = nil,
        documentURL: URL? = nil,
        nativeLookupFrameKey: String? = nil,
        nativeLookupPublicationID: UUID? = nil,
        javaScriptBindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil
    ) {
        self.elementID = elementID
        self.point = point
        self.rects = rects
        self.coordinateOriginInWindow = coordinateOriginInWindow
        self.lookupPayload = lookupPayload
        self.debugUsedInflatedHitRect = debugUsedInflatedHitRect
        self.debugHitRects = debugHitRects
        self.debugDistance = debugDistance
        self.debugCenterDistance = debugCenterDistance
        self.debugHitTestPoint = debugHitTestPoint
        self.debugHitTestRebaseX = debugHitTestRebaseX
        self.debugHitTestRebaseY = debugHitTestRebaseY
        self.frameInfo = frameInfo
        self.documentURL = documentURL
        self.nativeLookupFrameKey = nativeLookupFrameKey
        self.nativeLookupPublicationID = nativeLookupPublicationID
        self.javaScriptBindingToken = javaScriptBindingToken
    }
}

public final class WebViewNativeLookupHitTestStore {
    private struct Entry {
        let id: UUID
        let target: WebViewNativeLookupHitTarget
        let rects: [CGRect]
        let hitRects: [CGRect]
        let publicationSequence: UInt64?
    }

    private struct Candidate {
        let target: WebViewNativeLookupHitTarget
        let rect: CGRect
        let hitRect: CGRect
        let hitTestPoint: CGPoint
        let hitTestRebaseX: CGFloat
        let hitTestRebaseY: CGFloat
        let distance: CGFloat
        let centerDistance: CGFloat
        let area: CGFloat
        let index: Int
    }

    private let hitSlop: CGFloat
    private var entries: [Entry] = []
    private var nativeTouchElementID: String?
    private var nativeTouchEntryID: UUID?
    private var suppressUnhandledTapUntil: TimeInterval = 0
    private var suppressSidePaginationUntil: TimeInterval = 0
    private var webTextSelectionActive = false
    private var webTextSelectionTextLength = 0
    private var webTextSelectionUpdatedAt: TimeInterval?
    public var onTargetsChanged: (() -> Void)?
    public var onOverlaySegmentHitObserved: ((WebViewNativeLookupHitTarget, CGPoint, CGSize) -> Void)?
    public var onOverlayPointHitTested: ((CGPoint, CGSize, WebViewNativeLookupHitTarget?) -> Void)?
    public var onTouchStartHitTested: ((CGPoint, CGSize, WebViewNativeLookupHitTarget?) -> Void)?
    public var onNativeTouchStreamFinished: ((String) -> Void)?
    public var onCaptureModeChanged: ((Bool) -> Void)?
    public var onWebTextSelectionActiveChanged: ((Bool) -> Void)?
#if DEBUG
    private var targetRevision: UInt64 = 0
    private var targetChangeObservers: [UUID: () -> Void] = [:]
    private var uiTestTargetPublicationProbeTextStorage = "none"
#endif
    public var onHit: ((WebViewNativeLookupHit) -> Void)?
    public var onActiveTargetTouchDown: (@MainActor (WebViewNativeLookupHitTarget) -> Void)?
    public var onTouchDownHitCancelled: (@MainActor (WebViewNativeLookupHitTarget) -> Void)?
    public var onPressedTargetHandoffCompleted: (@MainActor (String?) -> Void)?
    public var onActiveLookupBlankTap: (@MainActor () -> Void)?
    public var onExternalTouchInteractionCancelled: (@MainActor (String) -> Void)?
    public var onSegmentSwipe: (@MainActor (CGFloat, CGFloat) -> Void)?
    public var activeLookupElementID: (@MainActor () -> String?)?
    public var isLookupPresented: (@MainActor () -> Bool)?
    public var onLookupDismissedForPaginationSuppression: (@MainActor () -> Void)?
    public var activeLookupInteractionID: (@MainActor () -> UUID?)?
    public var activeLookupTargetMatches: (@MainActor (WebViewNativeLookupHitTarget) -> Bool)?
    public var activeElementID: String?
    public var showsPressedTargetOverlay = false
    @available(*, deprecated, message: "Page-turn lifetime is owned by reader navigation tokens and request identities.")
    public var preservesActiveLookupDuringPageTurn = false
    /// Compatibility notification only; native capture routing is fixed by the host.
    public var capturesSegmentTouchesInOverlay = false {
        didSet {
            if oldValue != capturesSegmentTouchesInOverlay {
                onCaptureModeChanged?(capturesSegmentTouchesInOverlay)
            }
        }
    }
    public var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                removeAllTargets()
            }
        }
    }
    public var targetCount: Int { entries.count }
    public var activeNativeTouchElementID: String? { nativeTouchElementID }
    public var shouldSuppressUnhandledTapForNativeLookup: Bool {
        nativeTouchElementID != nil || Date().timeIntervalSinceReferenceDate < suppressUnhandledTapUntil
    }

    @MainActor
    public var hasActiveLookupForInteraction: Bool {
        isLookupPresented?() ?? (activeLookupElementID?() != nil)
    }

    @MainActor
    public var shouldSuppressSideButtonPageTurnForNativeLookup: Bool {
        hasActiveLookupForInteraction
            || shouldSuppressUnhandledTapForNativeLookup
            || Date().timeIntervalSinceReferenceDate < suppressSidePaginationUntil
    }

    public var webTextSelectionDiagnostics: [String: Any] {
        [
            "webTextSelectionActive": webTextSelectionActive,
            "webTextSelectionTextLength": webTextSelectionTextLength,
            "webTextSelectionAgeMs": webTextSelectionUpdatedAt.map {
                (Date().timeIntervalSinceReferenceDate - $0) * 1_000
            } as Any,
        ]
    }
    public var shouldSuppressScrollForWebTextSelection: Bool { webTextSelectionActive }
    public func consumeUnhandledTapSuppressionForNativeLookup() -> Bool {
        if nativeTouchElementID != nil { return true }
        let suppress = Date().timeIntervalSinceReferenceDate < suppressUnhandledTapUntil
        suppressUnhandledTapUntil = 0
        return suppress
    }

    public var hasActiveWebTextSelection: Bool { webTextSelectionActive }
    public var shouldPassThroughForWebTextSelection: Bool { webTextSelectionActive }

    public init(hitSlop: CGFloat = 8) {
        self.hitSlop = hitSlop
    }

    public func updateTargets(
        _ targets: [WebViewNativeLookupHitTarget],
        viewportSize _: CGSize? = nil,
        viewportOrigin _: CGPoint = .zero,
        publicationSequence: UInt64? = nil
    ) {
        guard isEnabled else {
            let hadTargets = !entries.isEmpty
            entries.removeAll()
            reconcileActiveNativeTouchPublication()
            if hadTargets {
                targetsDidChange()
            }
            return
        }
        entries = makeEntries(
            for: targets,
            publicationSequence: publicationSequence
        )
        reconcileActiveNativeTouchPublication()
        targetsDidChange()
    }

    public func updateTargets(
        _ targets: [WebViewNativeLookupHitTarget],
        replacingNativeLookupFrameKey frameKey: String,
        publicationSequence: UInt64? = nil
    ) {
        guard isEnabled else {
            let hadTargets = !entries.isEmpty
            entries.removeAll()
            reconcileActiveNativeTouchPublication()
            if hadTargets {
                targetsDidChange()
            }
            return
        }
        let replacementEntries = makeEntries(
            for: targets,
            publicationSequence: publicationSequence
        )
        entries.removeAll { $0.target.nativeLookupFrameKey == frameKey }
        entries.append(contentsOf: replacementEntries)
        reconcileActiveNativeTouchPublication()
        targetsDidChange()
    }

    /// Removes only publications that were present no later than an out-of-order
    /// invalidation receipt. Newer child-frame publications remain hit-testable.
    @discardableResult
    public func removeTargets(publishedAtOrBefore sequence: UInt64) -> Int {
        let previousCount = entries.count
        entries.removeAll { entry in
            guard let publicationSequence = entry.publicationSequence else {
                return true
            }
            return publicationSequence <= sequence
        }
        let removedCount = previousCount - entries.count
        if removedCount > 0 {
            reconcileActiveNativeTouchPublication()
            targetsDidChange()
        }
        return removedCount
    }

    private func makeEntries(
        for targets: [WebViewNativeLookupHitTarget],
        publicationSequence: UInt64?
    ) -> [Entry] {
        targets.compactMap { target in
            let rects = target.rects
                .filter { !$0.isNull && !$0.isEmpty }
            let hitRects = rects.map { $0.insetBy(dx: -hitSlop, dy: -hitSlop) }
            guard !hitRects.isEmpty else { return nil }
            let publicationID = UUID()
            return Entry(
                id: publicationID,
                target: target.withNativeLookupPublicationID(publicationID),
                rects: rects,
                hitRects: hitRects,
                publicationSequence: publicationSequence
            )
        }
    }

    public func removeAllTargets() {
        let hadTargets = !entries.isEmpty
        entries.removeAll()
        nativeTouchElementID = nil
        nativeTouchEntryID = nil
        suppressUnhandledTapUntil = 0
        updateWebTextSelection(active: false, textLength: 0, source: "removeAllTargets")
        if hadTargets {
            targetsDidChange()
        }
    }

    private func targetsDidChange() {
        onTargetsChanged?()
#if DEBUG
        targetRevision &+= 1
        for observer in Array(targetChangeObservers.values) {
            observer()
        }
#endif
    }

#if DEBUG
    @discardableResult
    public func addTargetsChangedObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        targetChangeObservers[id] = observer
        return id
    }

    public func removeTargetsChangedObserver(_ id: UUID) {
        targetChangeObservers[id] = nil
    }

    public var uiTestTargetProbeText: String {
        let payloadTargets = entries.compactMap { entry -> String? in
            guard let payload = entry.target.lookupPayload else { return nil }
            return payload["surface"] as? String
        }
        return [
            "revision=\(targetRevision)",
            "targetCount=\(entries.count)",
            "lookupPayloadCount=\(payloadTargets.count)",
            "surfaces=\(payloadTargets.prefix(8).joined(separator: "|"))",
        ].joined(separator: ";")
    }

    /// Last target publication admitted by the reader. Its value is formatted by
    /// the reader and is exposed only through the existing DEBUG UI-test probe.
    public var uiTestTargetPublicationProbeText: String {
        uiTestTargetPublicationProbeTextStorage
    }

    public func recordUITestTargetPublicationProbeText(_ text: String) {
        uiTestTargetPublicationProbeTextStorage = String(text.prefix(512))
    }

    @discardableResult
    public func handleUITestTapOnFirstLookupTarget() -> Bool {
        guard let entry = entries.first,
              let rect = entry.rects.first else {
            return false
        }
        return handleTap(
            on: entry.target,
            at: CGPoint(x: rect.midX, y: rect.midY)
        )
    }

    @discardableResult
    public func handleUITestTapOnLastLookupTarget() -> Bool {
        guard let entry = entries.last,
              let rect = entry.rects.first else {
            return false
        }
        return handleTap(
            on: entry.target,
            at: CGPoint(x: rect.midX, y: rect.midY)
        )
    }

    @discardableResult
    public func handleUITestTapOnLookupTarget(
        differentFrom elementID: String?
    ) -> Bool {
        guard let entry = entries.first(where: { $0.target.elementID != elementID }),
              let rect = entry.rects.first else {
            return false
        }
        return handleTap(
            on: entry.target,
            at: CGPoint(x: rect.midX, y: rect.midY)
        )
    }
#endif

    @MainActor
    public func matchesActiveLookupTarget(_ target: WebViewNativeLookupHitTarget) -> Bool {
        if let activeLookupTargetMatches {
            return activeLookupTargetMatches(target)
        }
        return activeLookupElementID?() == target.elementID
            || activeElementID == target.elementID
    }

    @MainActor
    func captureActiveLookupInteractionID() -> UUID? {
        activeLookupInteractionID?()
    }

    @MainActor
    func isActiveLookupInteractionCurrent(_ capturedID: UUID?) -> Bool {
        activeLookupInteractionID?() == capturedID
    }

    @MainActor
    public func suppressPaginationAfterLookupDismissal(duration: TimeInterval = 0.7) {
        let now = Date().timeIntervalSinceReferenceDate
        suppressSidePaginationUntil = max(suppressSidePaginationUntil, now + duration)
        suppressUnhandledTapUntil = max(suppressUnhandledTapUntil, now + min(duration, 0.5))
        onLookupDismissedForPaginationSuppression?()
    }

    @MainActor
    public func dismissActiveLookupFromActiveTargetTap(_ target: WebViewNativeLookupHitTarget) {
        suppressPaginationAfterLookupDismissal()
        onActiveTargetTouchDown?(target)
    }

    @MainActor
    public func closeActiveLookupFromBlankTap() {
        guard !webTextSelectionActive else { return }
        suppressPaginationAfterLookupDismissal()
        onActiveLookupBlankTap?()
    }

    @MainActor
    @discardableResult
    public func closeActiveLookupFromBlankTapIfNeeded() -> Bool {
        guard hasActiveLookupForInteraction,
              !shouldPassThroughForWebTextSelection else {
            return false
        }
        closeActiveLookupFromBlankTap()
        return true
    }

    public func updateWebTextSelection(active: Bool) {
        updateWebTextSelection(active: active, textLength: 0, source: "compatibility")
    }

    public func updateWebTextSelection(active: Bool, textLength: Int, source: String) {
        let wasActive = webTextSelectionActive
        webTextSelectionActive = active
        webTextSelectionTextLength = textLength
        webTextSelectionUpdatedAt = Date().timeIntervalSinceReferenceDate
        if active != wasActive {
            onWebTextSelectionActiveChanged?(active)
        }
    }

    @MainActor
    public func cancelActiveTouchInteraction(reason: String) {
        onExternalTouchInteractionCancelled?(reason)
    }

    @MainActor
    public func dispatchSegmentSwipe(dx: CGFloat, dy: CGFloat) {
        onSegmentSwipe?(dx, dy)
    }

    @MainActor
    public func completePressedTargetHandoff(elementID: String?) {
        onPressedTargetHandoffCompleted?(elementID)
    }

    public func beginNativeTouchStream(on target: WebViewNativeLookupHitTarget) {
        nativeTouchElementID = target.elementID
        if let publicationID = target.nativeLookupPublicationID {
            nativeTouchEntryID = isPublicationCurrent(publicationID) ? publicationID : nil
        } else {
            // Compatibility for callers that construct targets themselves. A target
            // emitted by this store always carries its exact publication identity.
            nativeTouchEntryID = entries.first(where: { entry in
                entry.target.elementID == target.elementID
                    && entry.target.nativeLookupFrameKey == target.nativeLookupFrameKey
                    && entry.target.documentURL == target.documentURL
                    && entry.target.rects == target.rects
                    && entry.target.coordinateOriginInWindow == target.coordinateOriginInWindow
            })?.id
        }
        suppressUnhandledTapUntil = Date().timeIntervalSinceReferenceDate + 0.5
    }

    public func isPublicationCurrent(_ publicationID: UUID?) -> Bool {
        guard let publicationID else { return false }
        return entries.contains { $0.id == publicationID }
    }

    var isActiveNativeTouchPublicationCurrent: Bool {
        guard let nativeTouchEntryID else { return false }
        return entries.contains { $0.id == nativeTouchEntryID }
    }

    @MainActor
    func isCapturedNativeTouchCurrent(
        _ target: WebViewNativeLookupHitTarget,
        lookupInteractionID: UUID?
    ) -> Bool {
        guard isEnabled,
              isActiveLookupInteractionCurrent(lookupInteractionID),
              let publicationID = target.nativeLookupPublicationID,
              publicationID == nativeTouchEntryID else {
            return false
        }
        return isPublicationCurrent(publicationID)
    }

    private func reconcileActiveNativeTouchPublication() {
        guard let nativeTouchEntryID,
              !entries.contains(where: { $0.id == nativeTouchEntryID }) else {
            return
        }
        self.nativeTouchEntryID = nil
    }

    public func finishNativeTouchStream(reason: String, suppressUnhandledTap: Bool = true) {
        if nativeTouchElementID != nil {
            suppressUnhandledTapUntil = suppressUnhandledTap
                ? Date().timeIntervalSinceReferenceDate + 0.5 : 0
        } else if !suppressUnhandledTap {
            suppressUnhandledTapUntil = 0
        }
        nativeTouchElementID = nil
        nativeTouchEntryID = nil
        onNativeTouchStreamFinished?(reason)
    }

    public func endNativeTouchStream(reason: String, suppressUnhandledTap: Bool = true) {
        finishNativeTouchStream(reason: reason, suppressUnhandledTap: suppressUnhandledTap)
    }

    public func hitTarget(
        at point: CGPoint,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> WebViewNativeLookupHitTarget? {
        exactHitTarget(
            at: point,
            in: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        )
    }

    public func exactHitTarget(
        at point: CGPoint,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> WebViewNativeLookupHitTarget? {
        guard isEnabled else { return nil }
        return bestCandidate(
            at: point,
            usingInflatedRects: false,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ).map {
            target(for: $0, usedInflatedHitRect: false)
        }
    }

    /// Resolves an exact component rectangle first, then permits the configured hit slop.
    ///
    /// Ordinary lookup interaction must use ``hitTarget(at:in:coordinateViewWindowMinY:coordinateViewWindowOrigin:)``
    /// so a wrapped segment cannot claim blank space between its line fragments.
    public func expandedHitTarget(
        at point: CGPoint,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> WebViewNativeLookupHitTarget? {
        guard isEnabled else { return nil }
        if let exactTarget = exactHitTarget(
            at: point,
            in: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ) {
            return exactTarget
        }
        return bestCandidate(
            at: point,
            usingInflatedRects: true,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ).map {
            target(for: $0, usedInflatedHitRect: true)
        }
    }

    private func rebasedHitTestPoint(
        _ point: CGPoint,
        containerSize: CGSize?,
        coordinateViewWindowMinY: CGFloat?,
        coordinateViewWindowOrigin: CGPoint?,
        targetCoordinateOriginInWindow: CGPoint?
    ) -> (point: CGPoint, rebaseX: CGFloat, rebaseY: CGFloat) {
        if let containerSize,
           containerSize.width <= 1 || containerSize.height <= 1 {
            return (point, 0, 0)
        }
        guard let targetCoordinateOriginInWindow else {
            return (point, 0, 0)
        }

        let rebaseX: CGFloat
        if let coordinateViewWindowOrigin,
           coordinateViewWindowOrigin.x.isFinite,
           targetCoordinateOriginInWindow.x.isFinite {
            rebaseX = coordinateViewWindowOrigin.x - targetCoordinateOriginInWindow.x
        } else {
            rebaseX = 0
        }

        let rebaseY: CGFloat
        if let coordinateViewWindowOrigin,
           coordinateViewWindowOrigin.y.isFinite,
           targetCoordinateOriginInWindow.y.isFinite {
            rebaseY = coordinateViewWindowOrigin.y - targetCoordinateOriginInWindow.y
        } else if let coordinateViewWindowMinY,
                  coordinateViewWindowMinY.isFinite,
                  targetCoordinateOriginInWindow.y.isFinite {
            rebaseY = coordinateViewWindowMinY - targetCoordinateOriginInWindow.y
        } else {
            rebaseY = 0
        }

        return (
            CGPoint(x: point.x + rebaseX, y: point.y + rebaseY),
            rebaseX,
            rebaseY
        )
    }

    private func bestCandidate(
        at point: CGPoint,
        usingInflatedRects: Bool,
        containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> Candidate? {
        var best: Candidate?
        for (index, entry) in entries.enumerated() {
            let rebased = rebasedHitTestPoint(
                point,
                containerSize: containerSize,
                coordinateViewWindowMinY: coordinateViewWindowMinY,
                coordinateViewWindowOrigin: coordinateViewWindowOrigin,
                targetCoordinateOriginInWindow: entry.target.coordinateOriginInWindow
            )
            let searchRects = usingInflatedRects ? entry.hitRects : entry.rects
            guard searchRects.contains(where: { $0.contains(rebased.point) }) else { continue }
            guard let candidate = bestRectCandidate(
                for: entry,
                point: rebased.point,
                rebaseX: rebased.rebaseX,
                rebaseY: rebased.rebaseY,
                usingInflatedRects: usingInflatedRects,
                index: index
            ) else { continue }
            if isBetter(candidate, than: best) {
                best = candidate
            }
        }
        return best
    }

    private func bestRectCandidate(
        for entry: Entry,
        point: CGPoint,
        rebaseX: CGFloat,
        rebaseY: CGFloat,
        usingInflatedRects: Bool,
        index: Int
    ) -> Candidate? {
        let searchRects = usingInflatedRects ? entry.hitRects : entry.rects
        return searchRects
            .enumerated()
            .filter { _, hitRect in hitRect.contains(point) }
            .map { rectIndex, hitRect in
                let rect = entry.rects[rectIndex]
                return Candidate(
                    target: entry.target,
                    rect: rect,
                    hitRect: hitRect,
                    hitTestPoint: point,
                    hitTestRebaseX: rebaseX,
                    hitTestRebaseY: rebaseY,
                    distance: distance(from: point, to: hitRect),
                    centerDistance: hypot(point.x - hitRect.midX, point.y - hitRect.midY),
                    area: hitRect.width * hitRect.height,
                    index: index
                )
            }
            .min { lhs, rhs in isBetter(lhs, than: rhs) }
    }

    private func isBetter(_ candidate: Candidate, than other: Candidate?) -> Bool {
        guard let other else { return true }
        if candidate.distance != other.distance {
            return candidate.distance < other.distance
        }
        if candidate.centerDistance != other.centerDistance {
            return candidate.centerDistance < other.centerDistance
        }
        if candidate.area != other.area {
            return candidate.area < other.area
        }
        return candidate.index < other.index
    }

    private func target(for candidate: Candidate, usedInflatedHitRect: Bool) -> WebViewNativeLookupHitTarget {
        WebViewNativeLookupHitTarget(
            elementID: candidate.target.elementID,
            rects: candidate.target.rects,
            coordinateOriginInWindow: candidate.target.coordinateOriginInWindow,
            lookupPayload: candidate.target.lookupPayload,
            frameInfo: candidate.target.frameInfo,
            documentURL: candidate.target.documentURL,
            nativeLookupFrameKey: candidate.target.nativeLookupFrameKey,
            nativeLookupPublicationID: candidate.target.nativeLookupPublicationID,
            javaScriptBindingToken: candidate.target.javaScriptBindingToken,
            debugUsedInflatedHitRect: usedInflatedHitRect,
            debugHitRects: [candidate.hitRect],
            debugDistance: candidate.distance,
            debugCenterDistance: candidate.centerDistance,
            debugHitTestPoint: candidate.hitTestPoint,
            debugHitTestRebaseX: candidate.hitTestRebaseX,
            debugHitTestRebaseY: candidate.hitTestRebaseY
        )
    }

    private func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }
        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }
        if dx == 0 {
            return dy
        }
        if dy == 0 {
            return dx
        }
        return hypot(dx, dy)
    }

    public func containsTarget(at point: CGPoint, in containerSize: CGSize? = nil) -> Bool {
        hitTarget(at: point, in: containerSize) != nil
    }

    public func containsExactTarget(at point: CGPoint, in containerSize: CGSize? = nil) -> Bool {
        exactHitTarget(at: point, in: containerSize) != nil
    }

    public func containsClaimableTarget(at point: CGPoint, in containerSize: CGSize? = nil) -> Bool {
        hitTarget(at: point, in: containerSize) != nil
    }

    public func containsExpandedTarget(at point: CGPoint, in containerSize: CGSize? = nil) -> Bool {
        expandedHitTarget(at: point, in: containerSize) != nil
    }

    public func diagnostics(
        at point: CGPoint,
        limit: Int = 5,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> [[String: Any]] {
        guard isEnabled else {
            return [
                [
                    "mode": "disabled",
                    "candidates": []
                ]
            ]
        }
        let exact = diagnosticCandidates(
            at: point,
            usingInflatedRects: false,
            limit: limit,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        )
        let inflated = diagnosticCandidates(
            at: point,
            usingInflatedRects: true,
            limit: limit,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        )
        return [
            [
                "mode": "exact",
                "candidates": exact
            ],
            [
                "mode": "inflated",
                "candidates": inflated
            ]
        ]
    }

    private func diagnosticCandidates(
        at point: CGPoint,
        usingInflatedRects: Bool,
        limit: Int,
        containerSize: CGSize?,
        coordinateViewWindowMinY: CGFloat?,
        coordinateViewWindowOrigin: CGPoint?
    ) -> [[String: Any]] {
        var candidates: [(candidate: Candidate, hitRect: CGRect)] = []
        for (entryIndex, entry) in entries.enumerated() {
            let rebased = rebasedHitTestPoint(
                point,
                containerSize: containerSize,
                coordinateViewWindowMinY: coordinateViewWindowMinY,
                coordinateViewWindowOrigin: coordinateViewWindowOrigin,
                targetCoordinateOriginInWindow: entry.target.coordinateOriginInWindow
            )
            let searchRects = usingInflatedRects ? entry.hitRects : entry.rects
            for (rectIndex, hitRect) in searchRects.enumerated() {
                let rect = entry.rects[rectIndex]
                let candidate = Candidate(
                    target: entry.target,
                    rect: rect,
                    hitRect: hitRect,
                    hitTestPoint: rebased.point,
                    hitTestRebaseX: rebased.rebaseX,
                    hitTestRebaseY: rebased.rebaseY,
                    distance: distance(from: rebased.point, to: hitRect),
                    centerDistance: hypot(rebased.point.x - hitRect.midX, rebased.point.y - hitRect.midY),
                    area: hitRect.width * hitRect.height,
                    index: entryIndex
                )
                candidates.append((candidate, hitRect))
            }
        }
        candidates.sort { lhs, rhs in isBetter(lhs.candidate, than: rhs.candidate) }
        return candidates.prefix(limit).map { item in
            let candidate = item.candidate
            let hitRect = item.hitRect
            return [
                "elementID": candidate.target.elementID,
                "contains": hitRect.contains(candidate.hitTestPoint),
                "distance": candidate.distance,
                "centerDistance": candidate.centerDistance,
                "hitTestX": candidate.hitTestPoint.x,
                "hitTestY": candidate.hitTestPoint.y,
                "hitTestRebaseX": candidate.hitTestRebaseX,
                "hitTestRebaseY": candidate.hitTestRebaseY,
                "rect": Self.debugRectStrings([candidate.rect]).first ?? "",
                "hitRect": Self.debugRectStrings([candidate.hitRect]).first ?? "",
            ] as [String : Any]
        }
    }

    public func handleTap(
        at point: CGPoint,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> Bool {
        guard isEnabled, !webTextSelectionActive else { return false }
        guard let candidate = bestCandidate(
            at: point,
            usingInflatedRects: false,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin
        ) else {
#if DEBUG
            debugPrint(
                "POPOVER nativeHitTargets.tapMiss",
                [
                    "point": Self.debugPointString(point),
                    "containerSize": containerSize.map(Self.debugSizeString) as Any,
                    "entryCount": entries.count,
                    "nearest": diagnostics(
                        at: point,
                        limit: 3,
                        in: containerSize,
                        coordinateViewWindowMinY: coordinateViewWindowMinY,
                        coordinateViewWindowOrigin: coordinateViewWindowOrigin
                    ),
                ] as [String : Any]
            )
#endif
            return false
        }
#if DEBUG
        debugPrint(
            "POPOVER nativeHitTargets.tapHit",
            [
                "point": Self.debugPointString(point),
                "containerSize": containerSize.map(Self.debugSizeString) as Any,
                "elementID": candidate.target.elementID,
                "usedInflatedRects": false,
                "distance": candidate.distance,
                "centerDistance": candidate.centerDistance,
                "rects": Self.debugRectStrings([candidate.rect]),
                "hitRects": Self.debugRectStrings([candidate.hitRect]),
            ] as [String : Any]
        )
#endif
        let target = target(for: candidate, usedInflatedHitRect: false)
        onHit?(WebViewNativeLookupHit(
            elementID: target.elementID,
            point: point,
            rects: target.rects,
            coordinateOriginInWindow: target.coordinateOriginInWindow,
            lookupPayload: target.lookupPayload,
            debugUsedInflatedHitRect: target.debugUsedInflatedHitRect,
            debugHitRects: target.debugHitRects,
            debugDistance: target.debugDistance,
            debugCenterDistance: target.debugCenterDistance,
            debugHitTestPoint: target.debugHitTestPoint,
            debugHitTestRebaseX: target.debugHitTestRebaseX,
            debugHitTestRebaseY: target.debugHitTestRebaseY,
            frameInfo: target.frameInfo,
            documentURL: target.documentURL,
            nativeLookupFrameKey: target.nativeLookupFrameKey,
            nativeLookupPublicationID: target.nativeLookupPublicationID,
            javaScriptBindingToken: target.javaScriptBindingToken
        ))
        return true
    }

    public func handleTap(
        on target: WebViewNativeLookupHitTarget,
        at point: CGPoint,
        in containerSize: CGSize? = nil,
        coordinateViewWindowMinY: CGFloat? = nil,
        coordinateViewWindowOrigin: CGPoint? = nil
    ) -> Bool {
        guard isEnabled, !webTextSelectionActive else { return false }
        if let publicationID = target.nativeLookupPublicationID,
           !isPublicationCurrent(publicationID) {
            return false
        }
        let rebased = rebasedHitTestPoint(
            point,
            containerSize: containerSize,
            coordinateViewWindowMinY: coordinateViewWindowMinY,
            coordinateViewWindowOrigin: coordinateViewWindowOrigin,
            targetCoordinateOriginInWindow: target.coordinateOriginInWindow
        )
#if DEBUG
        debugPrint(
            "POPOVER nativeHitTargets.tapHit",
            [
                "point": Self.debugPointString(point),
                "containerSize": containerSize.map(Self.debugSizeString) as Any,
                "elementID": target.elementID,
                "usedInflatedRects": false,
                "source": "capturedStartTarget",
                "rects": Self.debugRectStrings(target.rects.prefix(4)),
                "hitRects": Self.debugRectStrings(target.debugHitRects.prefix(4)),
                "targetUsedInflatedHitRect": target.debugUsedInflatedHitRect as Any,
                "targetDistance": target.debugDistance as Any,
                "targetCenterDistance": target.debugCenterDistance as Any,
            ] as [String : Any]
        )
#endif
        onHit?(WebViewNativeLookupHit(
            elementID: target.elementID,
            point: point,
            rects: target.rects,
            coordinateOriginInWindow: target.coordinateOriginInWindow,
            lookupPayload: target.lookupPayload,
            debugUsedInflatedHitRect: target.debugUsedInflatedHitRect,
            debugHitRects: target.debugHitRects,
            debugDistance: target.debugDistance,
            debugCenterDistance: target.debugCenterDistance,
            debugHitTestPoint: rebased.point,
            debugHitTestRebaseX: rebased.rebaseX,
            debugHitTestRebaseY: rebased.rebaseY,
            frameInfo: target.frameInfo,
            documentURL: target.documentURL,
            nativeLookupFrameKey: target.nativeLookupFrameKey,
            nativeLookupPublicationID: target.nativeLookupPublicationID,
            javaScriptBindingToken: target.javaScriptBindingToken
        ))
        return true
    }

    static func debugPointString(_ point: CGPoint) -> String {
        "{\(point.x), \(point.y)}"
    }

    static func debugSizeString(_ size: CGSize) -> String {
        "{\(size.width), \(size.height)}"
    }

    static func debugRectStrings<S: Sequence>(_ rects: S) -> [String] where S.Element == CGRect {
        rects.map { "{{\($0.origin.x), \($0.origin.y)}, {\($0.width), \($0.height)}}" }
    }
}

public struct WebViewUserScript: Equatable, Hashable, Sendable {
    public let source: String
    public let injectionTime: WKUserScriptInjectionTime
    public let isForMainFrameOnly: Bool
    public let world: WKContentWorld?
    public let allowedDomains: Set<String>
    public let allowedSchemes: Set<String>
    public let excludedSchemes: Set<String>
    public let configurationSignatureComponent: String
    
    @MainActor
    public lazy var webKitUserScript: WKUserScript = {
        return WKUserScript(
            source: source,
            injectionTime: injectionTime,
            forMainFrameOnly: isForMainFrameOnly,
            in: world ?? .page
        )
    }()

    public func applies(to url: URL?) -> Bool {
        if !allowedDomains.isEmpty {
            guard let host = url?.domainURL.host, allowedDomains.contains(host) else {
                return false
            }
        }
        let scheme = url?.scheme?.lowercased()
        if !allowedSchemes.isEmpty {
            guard let scheme, allowedSchemes.contains(scheme) else {
                return false
            }
        }
        if !excludedSchemes.isEmpty, let scheme, excludedSchemes.contains(scheme) {
            return false
        }
        return true
    }
    
    public static func == (lhs: WebViewUserScript, rhs: WebViewUserScript) -> Bool {
        lhs.source == rhs.source
        && lhs.injectionTime == rhs.injectionTime
        && lhs.isForMainFrameOnly == rhs.isForMainFrameOnly
        && lhs.world == rhs.world
        && lhs.allowedDomains == rhs.allowedDomains
        && lhs.allowedSchemes == rhs.allowedSchemes
        && lhs.excludedSchemes == rhs.excludedSchemes
    }
    
    public init(
        source: String,
        injectionTime: WKUserScriptInjectionTime,
        forMainFrameOnly: Bool,
        in world: WKContentWorld? = nil,
        allowedDomains: Set<String> = Set(),
        allowedSchemes: Set<String> = Set(),
        excludedSchemes: Set<String> = Set()
    ) {
        let normalizedAllowedSchemes = Set(allowedSchemes.map { $0.lowercased() })
        let normalizedExcludedSchemes = Set(excludedSchemes.map { $0.lowercased() })
        self.source = source
        self.injectionTime = injectionTime
        self.isForMainFrameOnly = forMainFrameOnly
        self.world = world
        self.allowedDomains = allowedDomains
        self.allowedSchemes = normalizedAllowedSchemes
        self.excludedSchemes = normalizedExcludedSchemes
        self.configurationSignatureComponent = [
            "\(source.hashValue)",
            "\(injectionTime.rawValue)",
            "\(forMainFrameOnly)",
            "\(world.map { String(describing: $0) } ?? "nil")",
            allowedDomains.sorted().joined(separator: ","),
            normalizedAllowedSchemes.sorted().joined(separator: ","),
            normalizedExcludedSchemes.sorted().joined(separator: ","),
        ].joined(separator: "|")
    }
    
    public func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(injectionTime)
        hasher.combine(isForMainFrameOnly)
        hasher.combine(world)
        hasher.combine(allowedDomains)
        hasher.combine(allowedSchemes)
        hasher.combine(excludedSchemes)
    }
}

public enum DarkModeSetting: String, CaseIterable, Identifiable, Sendable {
    case system
    case darkModeOverride
    case alwaysLightMode
    
    public var id: String { self.rawValue }
    
    public var title: String {
        switch self {
        case .system:
            return "Use System Setting"
        case .darkModeOverride:
            return "Always Dark Mode"
        case .alwaysLightMode:
            return "Always Light Mode"
        }
    }
}

@MainActor
public final class WebViewPaginationController {
    private weak var webView: WKWebView?
    private(set) public var desiredConfiguration: WebViewPaginationConfiguration = .disabled
    private(set) public var lastAppliedConfiguration: WebViewPaginationConfiguration?
    private(set) public var lastAppliedIdentity: WebViewPaginationStructuralIdentity?
    private(set) public var lastAppliedHostIdentifier: String?
    private(set) public var lastPageCount: Int?
    private(set) public var lastRuntimeSpreadSequence: WebViewPaginationSpreadSequence?
    private(set) public var lastApplyReason: String?
    private(set) public var lastUpdatedAt: Date?

    public init() {}

    public func attach(webView: WKWebView) -> WebViewPaginationState {
        self.webView = webView
        return currentState(reason: "attach")
    }

    public func detach() -> WebViewPaginationState {
        webView = nil
        lastRuntimeSpreadSequence = nil
        return currentState(reason: "detach")
    }

    public func apply(
        _ configuration: WebViewPaginationConfiguration,
        reason: String
    ) throws -> WebViewPaginationState {
        desiredConfiguration = configuration
        lastApplyReason = reason
        lastUpdatedAt = Date()

        guard let webView else {
            return currentState(reason: reason)
        }

        let hostIdentifier = Self.hostIdentifier(for: webView)
        let resolved = configuration.resolvingEffectivePageLength(using: webView.bounds.size)
        let identity = resolved.structuralIdentity(using: webView.bounds.size)
        let shouldApply = identity != lastAppliedIdentity || hostIdentifier != lastAppliedHostIdentifier
        if shouldApply {
            try applySelectors(resolved, to: webView)
            lastAppliedConfiguration = resolved
            lastAppliedIdentity = identity
            lastAppliedHostIdentifier = hostIdentifier
            webViewPaginationDebugLog(
                "apply",
                [
                    "host": hostIdentifier,
                    "reason": reason,
                    "mode": resolved.mode.rawValue,
                    "storedPageLength": resolved.storedPageLength,
                    "effectivePageLength": resolved.effectivePageLength,
                    "gapBetweenPages": resolved.gapBetweenPages,
                    "behavesLikeColumns": resolved.behavesLikeColumns,
                    "layoutSize": "\(resolved.layoutSize.width)x\(resolved.layoutSize.height)"
                ]
            )
        } else {
            webViewPaginationDebugLog(
                "apply.skipped",
                [
                    "host": hostIdentifier,
                    "reason": reason,
                    "mode": resolved.mode.rawValue
                ]
            )
        }
        lastPageCount = try queryPageCount(on: webView)
        return currentState(reason: reason)
    }

    public func refreshReadback(reason: String) throws -> WebViewPaginationState {
        lastApplyReason = reason
        lastUpdatedAt = Date()
        if let webView {
            lastPageCount = try queryPageCount(on: webView)
        } else {
            lastPageCount = nil
        }
        return currentState(reason: reason)
    }

    public func currentState(reason: String? = nil) -> WebViewPaginationState {
        let mountedHostIdentifier = webView.map(Self.hostIdentifier(for:))
        let configurationKey = Self.configurationKey(
            desiredConfiguration: desiredConfiguration,
            appliedConfiguration: lastAppliedConfiguration
        )
        let effectiveConfiguration = lastAppliedConfiguration ?? desiredConfiguration
        let runtimeCurrentSpread = lastRuntimeSpreadSequence?.currentSpread
        let runtimeVisibleUnit = webViewPaginationVisibleUnit(
            spreadSequence: lastRuntimeSpreadSequence
        )
        let runtimeVisiblePageIndices = runtimeCurrentSpread?.pageIndices
        let runtimeCurrentPageIndex = runtimeVisiblePageIndices?.first
        let runtimeForwardSpread: WebViewPaginationSpread? = {
            guard let sequence = lastRuntimeSpreadSequence,
                  let currentIndex = sequence.currentIndex else { return nil }
            let nextIndex = currentIndex + 1
            guard sequence.spreads.indices.contains(nextIndex) else { return nil }
            return sequence.spreads[nextIndex]
        }()
        let runtimeBackwardSpread: WebViewPaginationSpread? = {
            guard let sequence = lastRuntimeSpreadSequence,
                  let currentIndex = sequence.currentIndex else { return nil }
            let previousIndex = currentIndex - 1
            guard sequence.spreads.indices.contains(previousIndex) else { return nil }
            return sequence.spreads[previousIndex]
        }()
        let runtimeCanMoveBackward: Bool? = {
            guard let sequence = lastRuntimeSpreadSequence,
                  let currentIndex = sequence.currentIndex else { return nil }
            return currentIndex > 0
        }()
        let runtimeCanMoveForward: Bool? = {
            guard let sequence = lastRuntimeSpreadSequence,
                  let currentIndex = sequence.currentIndex else { return nil }
            return currentIndex + 1 < sequence.spreads.count
        }()
        let runtimePageOffsetRange = webViewPaginationPageOffsetRange(
            visiblePageIndices: runtimeVisiblePageIndices
        )
        let runtimeCurrentContentLocation = webViewPaginationCurrentContentLocation(
            spread: runtimeCurrentSpread,
            visiblePageIndices: runtimeVisiblePageIndices
        )
        let runtimeForwardDestinationAvailability = webViewPaginationDestinationAvailability(
            spread: runtimeForwardSpread,
            pageCount: lastPageCount
        )
        let runtimeBackwardDestinationAvailability = webViewPaginationDestinationAvailability(
            spread: runtimeBackwardSpread,
            pageCount: lastPageCount
        )
        let runtimeDestinationSpread: WebViewPaginationSpread? = {
            switch (runtimeBackwardSpread, runtimeForwardSpread) {
            case (nil, let forward?):
                return forward
            case (let backward?, nil):
                return backward
            default:
                return nil
            }
        }()
        return WebViewPaginationState(
            desiredConfiguration: desiredConfiguration,
            appliedConfiguration: lastAppliedConfiguration,
            pageCount: lastPageCount,
            visibleUnit: runtimeVisibleUnit,
            currentPageDisplayLabel: nil,
            currentPhysicalPageLabel: nil,
            pageNavigationStyle: effectiveConfiguration.mode.isPaginated ? .paged : nil,
            allowsMultipleColumns: effectiveConfiguration.mode.isPaginated ? effectiveConfiguration.behavesLikeColumns : nil,
            pageNumberMode: nil,
            paginationComplete: lastAppliedConfiguration != nil && lastPageCount != nil,
            configurationKey: configurationKey,
            publicationSource: lastAppliedConfiguration == nil ? nil : .pagination,
            contentHostState: nil,
            currentContentLocation: runtimeCurrentContentLocation,
            requestedLocation: nil,
            pageOffsetsDisplayed: runtimeVisiblePageIndices,
            pageOffsetRange: runtimePageOffsetRange,
            currentPageIndex: runtimeCurrentPageIndex,
            visiblePageIndices: runtimeVisiblePageIndices,
            canMoveForward: runtimeCanMoveForward,
            canMoveBackward: runtimeCanMoveBackward,
            forwardDestinationAvailability: runtimeForwardDestinationAvailability,
            backwardDestinationAvailability: runtimeBackwardDestinationAvailability,
            currentSpread: runtimeCurrentSpread,
            destinationSpread: runtimeDestinationSpread,
            spreadSequence: lastRuntimeSpreadSequence,
            mountedHostIdentifier: mountedHostIdentifier,
            appliedHostIdentifier: lastAppliedHostIdentifier,
            isAppliedToMountedHost: mountedHostIdentifier != nil && mountedHostIdentifier == lastAppliedHostIdentifier,
            usedViewLengthInference: (lastAppliedConfiguration ?? desiredConfiguration).usesViewLength,
            lastApplyReason: reason ?? lastApplyReason,
            lastUpdatedAt: lastUpdatedAt
        )
    }

    @discardableResult
    public func updateRuntimeSpreadSequence(
        _ spreadSequence: WebViewPaginationSpreadSequence?,
        reason: String
    ) -> WebViewPaginationState? {
        guard lastRuntimeSpreadSequence != spreadSequence else { return nil }
        lastRuntimeSpreadSequence = spreadSequence
        lastApplyReason = reason
        lastUpdatedAt = Date()
        return currentState(reason: reason)
    }

    private static func configurationKey(
        desiredConfiguration: WebViewPaginationConfiguration,
        appliedConfiguration: WebViewPaginationConfiguration?
    ) -> String {
        let resolved = (appliedConfiguration ?? desiredConfiguration).dictionaryRepresentation
        return resolved
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "|")
    }

    public static func hostIdentifier(for webView: WKWebView) -> String {
        String(describing: ObjectIdentifier(webView))
    }

    private func applySelectors(_ configuration: WebViewPaginationConfiguration, to webView: WKWebView) throws {
        try setInt(configuration.mode.rawValue, selectorName: PrivatePaginationSelector.setPaginationMode.name, on: webView)
        try setBool(configuration.behavesLikeColumns, selectorName: PrivatePaginationSelector.setPaginationBehavesLikeColumns.name, on: webView)
        try setDouble(configuration.storedPageLength, selectorName: PrivatePaginationSelector.setPageLength.name, on: webView)
        try setDouble(configuration.gapBetweenPages, selectorName: PrivatePaginationSelector.setGapBetweenPages.name, on: webView)
    }

    private func queryPageCount(on webView: WKWebView) throws -> Int {
        let selectorName = PrivatePaginationSelector.pageCount.name
        let selector = Selector(selectorName)
        guard webView.responds(to: selector) else {
            throw WebViewPaginationError.missingSelector(selectorName)
        }
        typealias Function = @convention(c) (AnyObject, Selector) -> Int
        let implementation = webView.method(for: selector)
        let function = unsafeBitCast(implementation, to: Function.self)
        return function(webView, selector)
    }

    private func setInt(_ value: Int, selectorName: String, on webView: WKWebView) throws {
        let selector = Selector(selectorName)
        guard webView.responds(to: selector) else {
            throw WebViewPaginationError.missingSelector(selectorName)
        }
        typealias Function = @convention(c) (AnyObject, Selector, Int) -> Void
        let implementation = webView.method(for: selector)
        let function = unsafeBitCast(implementation, to: Function.self)
        function(webView, selector, value)
    }

    private func setBool(_ value: Bool, selectorName: String, on webView: WKWebView) throws {
        let selector = Selector(selectorName)
        guard webView.responds(to: selector) else {
            throw WebViewPaginationError.missingSelector(selectorName)
        }
        typealias Function = @convention(c) (AnyObject, Selector, Bool) -> Void
        let implementation = webView.method(for: selector)
        let function = unsafeBitCast(implementation, to: Function.self)
        function(webView, selector, value)
    }

    private func setDouble(_ value: CGFloat, selectorName: String, on webView: WKWebView) throws {
        let selector = Selector(selectorName)
        guard webView.responds(to: selector) else {
            throw WebViewPaginationError.missingSelector(selectorName)
        }
        typealias Function = @convention(c) (AnyObject, Selector, Double) -> Void
        let implementation = webView.method(for: selector)
        let function = unsafeBitCast(implementation, to: Function.self)
        function(webView, selector, Double(value))
    }

    private enum PrivatePaginationSelector {
        case setPaginationMode
        case setPaginationBehavesLikeColumns
        case setPageLength
        case setGapBetweenPages
        case pageCount

        var name: String {
            switch self {
            case .setPaginationMode:
                return Self.decode([
                    95, 115, 101, 116, 80, 97, 103, 105, 110, 97, 116, 105, 111, 110, 77, 111, 100, 101, 58
                ])
            case .setPaginationBehavesLikeColumns:
                return Self.decode([
                    95, 115, 101, 116, 80, 97, 103, 105, 110, 97, 116, 105, 111, 110, 66, 101, 104, 97, 118, 101,
                    115, 76, 105, 107, 101, 67, 111, 108, 117, 109, 110, 115, 58
                ])
            case .setPageLength:
                return Self.decode([
                    95, 115, 101, 116, 80, 97, 103, 101, 76, 101, 110, 103, 116, 104, 58
                ])
            case .setGapBetweenPages:
                return Self.decode([
                    95, 115, 101, 116, 71, 97, 112, 66, 101, 116, 119, 101, 101, 110, 80, 97, 103, 101, 115, 58
                ])
            case .pageCount:
                return Self.decode([
                    95, 112, 97, 103, 101, 67, 111, 117, 110, 116
                ])
            }
        }

        private static func decode(_ codeUnits: [UInt8]) -> String {
            String(decoding: codeUnits, as: UTF8.self)
        }
    }
}

internal struct WebViewMutationGenerationGate {
    private(set) var generation: UInt64 = 0

    mutating func begin() -> UInt64 {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func accepts(_ generation: UInt64) -> Bool {
        self.generation == generation
    }
}

internal struct WebViewUnloadTransactionGate {
    private var generation: UInt64 = 0
    private var activeControllerID: ObjectIdentifier?
    private var activeWebViewID: ObjectIdentifier?
    private var activePoolID: ObjectIdentifier?

    mutating func begin(
        controllerID: ObjectIdentifier,
        webViewID: ObjectIdentifier,
        poolID: ObjectIdentifier
    ) -> UInt64? {
        guard activeControllerID == nil,
              activeWebViewID == nil,
              activePoolID == nil else {
            return nil
        }
        generation &+= 1
        activeControllerID = controllerID
        activeWebViewID = webViewID
        activePoolID = poolID
        return generation
    }

    mutating func cancel() {
        generation &+= 1
        activeControllerID = nil
        activeWebViewID = nil
        activePoolID = nil
    }

    func accepts(
        _ generation: UInt64,
        controllerID: ObjectIdentifier,
        webViewID: ObjectIdentifier,
        poolID: ObjectIdentifier
    ) -> Bool {
        self.generation == generation
            && activeControllerID == controllerID
            && activeWebViewID == webViewID
            && activePoolID == poolID
    }

    mutating func finish(
        _ generation: UInt64,
        controllerID: ObjectIdentifier,
        webViewID: ObjectIdentifier,
        poolID: ObjectIdentifier
    ) -> Bool {
        guard accepts(
            generation,
            controllerID: controllerID,
            webViewID: webViewID,
            poolID: poolID
        ) else { return false }
        activeControllerID = nil
        activeWebViewID = nil
        activePoolID = nil
        return true
    }
}

internal func normalizedWebViewContentRules(_ contentRules: String?) -> String? {
    guard let normalized = contentRules?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !normalized.isEmpty else {
        return nil
    }
    return normalized
}

internal struct WebViewContentRulesBypassOwner: Hashable {
    let webViewID: ObjectIdentifier
    let navigationID: ObjectIdentifier
}

internal struct WebViewContentRulesBypassGate {
    private var pendingOwners: [WebViewContentRulesBypassOwner] = []
    private var activeOwners: Set<WebViewContentRulesBypassOwner> = []

    func isBypassing(webViewID: ObjectIdentifier) -> Bool {
        activeOwners.contains(where: { $0.webViewID == webViewID })
            || pendingOwners.contains(where: { $0.webViewID == webViewID })
    }

    mutating func register(_ owner: WebViewContentRulesBypassOwner) {
        pendingOwners.append(owner)
    }

    mutating func consumeNext(
        webViewID: ObjectIdentifier
    ) -> WebViewContentRulesBypassOwner? {
        guard let index = pendingOwners.firstIndex(where: { $0.webViewID == webViewID }) else {
            return nil
        }
        let owner = pendingOwners.remove(at: index)
        activeOwners.insert(owner)
        return owner
    }

    @discardableResult
    mutating func finish(_ owner: WebViewContentRulesBypassOwner) -> Bool {
        if activeOwners.remove(owner) != nil {
            return true
        }
        guard let index = pendingOwners.firstIndex(of: owner) else {
            return false
        }
        pendingOwners.remove(at: index)
        return true
    }

    @discardableResult
    mutating func cancelAll(webViewID: ObjectIdentifier) -> Bool {
        let pendingCount = pendingOwners.count
        let activeCount = activeOwners.count
        pendingOwners.removeAll(where: { $0.webViewID == webViewID })
        activeOwners = Set(activeOwners.filter { $0.webViewID != webViewID })
        return pendingOwners.count != pendingCount || activeOwners.count != activeCount
    }
}

internal let webViewReaderDocumentSummaryScript = """
(function() {
    const body = document.body;
    const html = document.documentElement;
    const bodyStyle = body ? window.getComputedStyle(body) : null;
    const bodyText = (body?.innerText || "").trim();
    const bodyHTML = body?.innerHTML || "";
    return {
        documentURL: document.URL.toString(),
        documentTitle: document.title || "",
        readerRenderGeneration:
            html?.dataset?.mnbReaderRenderGeneration
            ?? body?.dataset?.mnbReaderRenderGeneration
            ?? null,
        readyState: document.readyState,
        bodyChildElementCount: body?.childElementCount || 0,
        bodyTextLength: bodyText.length,
        bodyHTMLLength: bodyHTML.length,
        hasReaderRenderReady:
            (html?.dataset?.mnbReaderRenderReady === '1' || body?.dataset?.mnbReaderRenderReady === '1')
            && !!document.getElementById("reader-content")
            && (html?.dataset?.mnbFontPending ?? null) !== '1'
            && bodyStyle?.visibility !== 'hidden'
            && bodyStyle?.display !== 'none'
            && Number.parseFloat(bodyStyle?.opacity || "1") > 0.01,
        hasMeaningfulBodyContent: bodyText.length > 0 || bodyHTML.replace(/\\s+/g, "").length > 0,
        titleLength: (document.title || "").length
    };
})();
"""

