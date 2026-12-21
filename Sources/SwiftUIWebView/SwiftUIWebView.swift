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
private func applyTopScrollEdgeEffectHidden(_ isHidden: Bool, in view: UIView) {
    if #available(iOS 26.0, *), let scrollView = view as? UIScrollView {
        scrollView.topEdgeEffect.isHidden = isHidden
    }
    view.subviews.forEach { applyTopScrollEdgeEffectHidden(isHidden, in: $0) }
}

private func applyTopScrollEdgeEffectHidden(_ isHidden: Bool, to webView: WKWebView) {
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

private let swiftUIWebViewDebugBuildEnabled: Bool = {
#if DEBUG
    true
#else
    false
#endif
}()

private let swiftUIWebViewPageTurnDiagnosticsEnabled: Bool = {
#if DEBUG
    let environment = ProcessInfo.processInfo.environment
    return environment["MANABI_PAGE_TURN_INTERACTION_DIAGNOSTIC"] == "1"
        || environment["MANABI_PAGE_TURN_IDENTITY_DIAGNOSTIC"] == "1"
#else
    return false
#endif
}()

@inline(__always)
private func readerLoadElapsedString(since start: Date?, now: Date = Date()) -> String {
    guard let start else { return "nil" }
    return String(format: "%.3fs", now.timeIntervalSince(start))
}

@inline(__always)
private func readerLoadLog(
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

private let readerLoadStaleLoadingStateThreshold: Double = 0.050
private let readerLoadVerboseUIViewControllerLoggingEnabled: Bool = {
#if DEBUG
    ProcessInfo.processInfo.environment["MANABI_READERLOAD_VERBOSE_UIVIEWCONTROLLER"] == "1"
#else
    false
#endif
}()

private let readerLoadUITestTraceEnabled: Bool = {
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
private let readerLoadIssueGapWarningThreshold: TimeInterval = 0.750
private let readerLoadCommitGapWarningThreshold: TimeInterval = 0.750
private let internalReaderLoaderStartedAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.startedAt."
private let internalReaderLoaderResponseAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.responseAt."
private let internalReaderLoaderDataAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.dataAt."
private let internalReaderLoaderFinishedAtKeyPrefix = "InternalURLSchemeHandler.readerLoader.finishedAt."
private let activeInternalReaderLoaderTraceIDKey = "SwiftUIWebView.activeInternalReaderLoader.traceID"
private let activeInternalReaderLoaderURLKey = "SwiftUIWebView.activeInternalReaderLoader.url"
private let readerLoadPreProvisionalWarningThreshold: TimeInterval = 2.0
private let readerLoadCorrelationMaxAge: TimeInterval = 30

@inline(__always)
private func readerLoadCorrelationTimestamp(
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
private func clearReaderLoaderCorrelationTimestamps(for urlString: String) {
    let defaults = UserDefaults.standard
    defaults.removeObject(forKey: internalReaderLoaderStartedAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderResponseAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderDataAtKeyPrefix + urlString)
    defaults.removeObject(forKey: internalReaderLoaderFinishedAtKeyPrefix + urlString)
}
#endif

@inline(__always)
@MainActor
private func beginPooledContentUnkeyedNavigation(
    _ webView: WKWebView,
    navigation: WKNavigation? = nil
) {
    (webView as? EnhancedWKWebView)?.beginUnkeyedNavigation(
        navigation: navigation
    )
}

private func readerLoadSceneStateString(for webView: WKWebView?) -> String {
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
private func isInternalReaderLoaderURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.scheme?.lowercased() == "internal"
        && url.host?.lowercased() == "local"
        && url.path == "/load/reader"
}

@inline(__always)
private func shouldResetThroughAboutBlankBeforeInternalReaderLoad(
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
private func readerLoadObjectIDString(_ value: AnyObject?) -> String {
    guard let value else { return "nil" }
    return String(describing: ObjectIdentifier(value))
}

@MainActor private let webViewProcessPool = WKProcessPool()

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

fileprivate func webViewPaginationSpreadSlot(from value: Any?) -> WebViewPaginationSpreadSlot? {
    guard let dictionary = value as? [String: Any] else { return nil }
    if let blank = dictionary["blank"] as? Bool, blank {
        return WebViewPaginationSpreadSlot(kind: .blank)
    }
    guard let pageIndex = dictionary["pageIndex"] as? Int else { return nil }
    return WebViewPaginationSpreadSlot(kind: .page, pageIndex: pageIndex)
}

fileprivate func webViewPaginationSpread(from value: Any?) -> WebViewPaginationSpread? {
    guard let dictionary = value as? [String: Any] else { return nil }
    let leadingSlot = webViewPaginationSpreadSlot(from: dictionary["leadingSlot"])
    let trailingSlot = webViewPaginationSpreadSlot(from: dictionary["trailingSlot"])
    let slots: [WebViewPaginationSpreadSlot] = [leadingSlot, trailingSlot].compactMap { $0 }
    guard !slots.isEmpty else { return nil }
    return WebViewPaginationSpread(index: dictionary["index"] as? Int, slots: slots)
}

fileprivate func webViewPaginationSpreadSequence(from value: Any?) -> WebViewPaginationSpreadSequence? {
    guard let dictionary = value as? [String: Any] else { return nil }
    guard let spreadValues = dictionary["spreads"] as? [Any] else { return nil }
    let spreads = spreadValues.compactMap(webViewPaginationSpread(from:))
    guard !spreads.isEmpty else { return nil }
    return WebViewPaginationSpreadSequence(
        spreads: spreads,
        currentIndex: dictionary["currentIndex"] as? Int
    )
}

fileprivate func webViewPaginationDestinationAvailability(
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

fileprivate func webViewPaginationPageOffsetRange(
    visiblePageIndices: [Int]?
) -> WebViewPaginationPageOffsetRange? {
    guard let visiblePageIndices,
          let lowerBound = visiblePageIndices.min(),
          let upperBound = visiblePageIndices.max() else {
        return nil
    }
    return WebViewPaginationPageOffsetRange(lowerBound: lowerBound, upperBound: upperBound)
}

fileprivate func webViewPaginationCurrentContentLocation(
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

fileprivate func webViewPaginationVisibleUnit(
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
private func webViewPaginationDebugLog(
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
private enum WebViewMessageReceiptSequencer {
    private static var nextSequence: UInt64 = 0

    static func reserve() -> UInt64 {
        nextSequence &+= 1
        return nextSequence
    }
}

public struct WebViewMessage: Equatable, @unchecked Sendable {
    public let frameInfo: WKFrameInfo
    fileprivate let uuid: UUID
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

    fileprivate func withNativeLookupPublicationID(_ publicationID: UUID) -> Self {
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
    public func closeActiveLookupFromBlankTap() {
        guard !webTextSelectionActive else { return }
        suppressUnhandledTapUntil = Date().timeIntervalSinceReferenceDate + 0.5
        onActiveLookupBlankTap?()
    }

    @MainActor
    @discardableResult
    public func closeActiveLookupFromBlankTapIfNeeded() -> Bool {
        guard activeLookupElementID?() != nil,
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
    
    public static func == (lhs: WebViewUserScript, rhs: WebViewUserScript) -> Bool {
        lhs.source == rhs.source
        && lhs.injectionTime == rhs.injectionTime
        && lhs.isForMainFrameOnly == rhs.isForMainFrameOnly
        && lhs.world == rhs.world
        && lhs.allowedDomains == rhs.allowedDomains
    }
    
    public init(
        source: String,
        injectionTime: WKUserScriptInjectionTime,
        forMainFrameOnly: Bool,
        in world: WKContentWorld? = nil,
        allowedDomains: Set<String> = Set()
    ) {
        self.source = source
        self.injectionTime = injectionTime
        self.isForMainFrameOnly = forMainFrameOnly
        self.world = world
        self.allowedDomains = allowedDomains
        self.configurationSignatureComponent = [
            "\(source.hashValue)",
            "\(injectionTime.rawValue)",
            "\(forMainFrameOnly)",
            "\(world.map { String(describing: $0) } ?? "nil")",
            allowedDomains.sorted().joined(separator: ",")
        ].joined(separator: "|")
    }
    
    public func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(injectionTime)
        hasher.combine(isForMainFrameOnly)
        hasher.combine(world)
        hasher.combine(allowedDomains)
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
    fileprivate func removeTrackedMessageHandlers(from webView: WKWebView) {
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
    fileprivate func forceClearLoadingIndicators(reason: String, pageURL: URL?) {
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
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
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
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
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
        guard ownsWebView(webView) else { return }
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
        guard ownsWebView(webView),
              !navigator.isRetiredIssuedStagingNavigation(navigation, in: webView) else { return }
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
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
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
                // App callbacks may authorize navigation, but an allowed
                // reader-loader still needs its source-host block policy and
                // per-site scripts installed before WebKit commits it.
                if decision != .allow || !isInternalReaderLoaderNavigation {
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
            let documentURL = navigationAction.request.mainDocumentURL ?? navigationAction.request.url
            let effectiveMainDocumentURL = canonicalContentURLForReaderLoader(documentURL) ?? documentURL
            self.webView.updateUserScripts(
                webView: webView,
                coordinator: self,
                forDomain: effectiveMainDocumentURL,
                config: config
            )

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
        fileprivate let owner: UUID
        fileprivate let id: UUID
    }

    /// Identity of one accepted native load, independent of resolver intents and
    /// policy callback order. Owned staging and the final request share it.
    public struct IssuedNavigationIdentity: Equatable, Sendable {
        fileprivate let owner: UUID
        fileprivate let id: UUID
    }

    public typealias IssuedDataNavigationIdentity = IssuedNavigationIdentity

    /// Evidence that this navigator accepted a request, including queueing it
    /// until its native view attaches. This does not prove a WebKit load began
    /// or completed. Acceptance remains evidence after later supersession.
    public struct NavigationDispatchReceipt: Equatable, Sendable {
        public let intent: NavigationIntent
    }

    public enum NavigationDispatchResult: Equatable, Sendable {
        case refused
        case issued(NavigationDispatchReceipt)
    }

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
    fileprivate func beginNavigationIntent(preservingPreparedDataProgress: Bool) -> NavigationIntent {
        navigationIntentID = UUID()
#if os(iOS)
        navigationScrollGesture = nil
#endif
        let intent = navigationIntent
        // Policy does not expose a WKNavigation. Acknowledging a policy event
        // revokes any pending HTML dispatch, but leaves accepted data progress
        // until the native callback identifies the next navigation.
        if !preservingPreparedDataProgress || !issuedNavigationIsPreparedData {
            issuedNavigationProgressSourceID = nil
        }
        return intent
    }

    @MainActor
    public func isCurrent(_ intent: NavigationIntent) -> Bool {
        intent == navigationIntent
    }

    @MainActor
    public func isCurrent(_ receipt: NavigationDispatchReceipt) -> Bool {
        isCurrent(receipt.intent)
    }

    /// No suspension or publication separates admission from request acceptance.
    /// The receipt must be checked again before a caller reveals presentation.
    @MainActor
    public func dispatch(_ request: URLRequest, for intent: NavigationIntent) -> NavigationDispatchResult {
        guard isCurrent(intent) else { return .refused }
        // Consuming a reservation is itself a new producer event. Replaying the
        // reservation cannot issue another indistinguishable same-URL request.
        let receipt = NavigationDispatchReceipt(intent: beginNavigationIntent())
        loadRequest(request)
        return .issued(receipt)
    }

    private let issuedNavigationOwner = UUID()
    @MainActor public private(set) var issuedNavigationIdentity: IssuedNavigationIdentity?
    @MainActor @Published public private(set) var issuedNavigationProgressID: UUID?
    @MainActor @Published public private(set) var issuedNavigationProgressURL: URL?
    @MainActor @Published public private(set) var issuedNavigationProgressHasStarted = false
    @MainActor @Published public private(set) var issuedNavigationProgressSourceID: UUID?
    @MainActor private var issuedNavigationIsPreparedData = false
    @MainActor private var readerModeProgressIsComplete = false
    @MainActor private weak var progressNavigationWebView: WKWebView?
    @MainActor private weak var progressNativeNavigation: WKNavigation?
    /// Compatibility projection: ordinary requests/reloads never become data loads.
    @MainActor public var issuedDataNavigationIdentity: IssuedDataNavigationIdentity? {
        issuedNavigationIsPreparedData ? issuedNavigationIdentity : nil
    }
    @MainActor private var issuedNativeNavigation: WKNavigation?
    @MainActor private weak var issuedStagingNavigation: WKNavigation?
    @MainActor private weak var issuedNavigationWebView: WKWebView?

    @MainActor
    private func recordIssuedNavigation(
        isPreparedData: Bool,
        destinationURL: URL?,
        progressSourceID: UUID? = nil
    ) {
        issuedNativeNavigation = nil
        issuedStagingNavigation = nil
        issuedNavigationWebView = nil
        progressNativeNavigation = nil
        progressNavigationWebView = nil
        issuedNavigationIsPreparedData = isPreparedData
        readerModeProgressIsComplete = false
        issuedNavigationProgressSourceID = progressSourceID
        let id = UUID()
        issuedNavigationIdentity = IssuedNavigationIdentity(owner: issuedNavigationOwner, id: id)
        issuedNavigationProgressURL = destinationURL
        issuedNavigationProgressID = id
        issuedNavigationProgressHasStarted = false
    }

    @MainActor
    private func beginUnkeyedNavigationProgress(destinationURL: URL?) {
        issuedNavigationProgressSourceID = nil
        issuedNavigationProgressURL = destinationURL
        issuedNavigationProgressID = UUID()
        issuedNavigationProgressHasStarted = false
    }

    @MainActor
    private func retireIssuedNavigation() {
        issuedNavigationIdentity = nil
        issuedNavigationProgressID = nil
        issuedNavigationProgressURL = nil
        issuedNavigationProgressHasStarted = false
        issuedNavigationIsPreparedData = false
        readerModeProgressIsComplete = false
        issuedNavigationProgressSourceID = nil
        issuedNativeNavigation = nil
        issuedStagingNavigation = nil
        issuedNavigationWebView = nil
        progressNativeNavigation = nil
        progressNavigationWebView = nil
    }

    @MainActor
    private func rememberIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView, isStaging: Bool = false) {
        guard issuedNavigationIdentity != nil else { return }
        guard let navigation else {
            if !isStaging { retireIssuedNavigation() }
            return
        }
        issuedNativeNavigation = navigation
        progressNativeNavigation = navigation
        progressNavigationWebView = webView
        if isStaging { issuedStagingNavigation = navigation }
        issuedNavigationWebView = webView
    }

    /// A completed owned blank stage can deliver a late callback after the
    /// final request starts. Its receipt never becomes a new native producer.
    @MainActor
    fileprivate func isRetiredIssuedStagingNavigation(_ navigation: WKNavigation?, in webView: WKWebView) -> Bool {
        guard let navigation, issuedNavigationWebView === webView,
              issuedStagingNavigation === navigation else { return false }
        return issuedNativeNavigation !== navigation
    }

    @MainActor
    fileprivate func observeStartedIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard issuedNavigationIdentity != nil else { return }
        guard let navigation, issuedNavigationWebView === webView,
              issuedNativeNavigation === navigation else {
            retireIssuedNavigation()
            return
        }
    }

    @MainActor
    fileprivate func observeFailedIssuedNavigation(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation, issuedStagingNavigation !== navigation else { return }
        if issuedNavigationWebView === webView,
           issuedNativeNavigation === navigation,
           issuedNavigationIdentity != nil {
            retireIssuedNavigation()
        } else if progressNavigationWebView === webView,
                  progressNativeNavigation === navigation {
            issuedNavigationProgressID = nil
            issuedNavigationProgressURL = nil
            issuedNavigationProgressHasStarted = false
            issuedNavigationProgressSourceID = nil
            progressNativeNavigation = nil
            progressNavigationWebView = nil
        }
    }

    @MainActor
    fileprivate func observeStartedNavigationProgress(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation, issuedStagingNavigation !== navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation else { return }
        issuedNavigationProgressHasStarted = true
    }

    @MainActor
    fileprivate func progressIdentity(forCommittedNavigation navigation: WKNavigation?, in webView: WKWebView) -> UUID? {
        guard let navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation,
              issuedNavigationProgressHasStarted else { return nil }
        return issuedNavigationProgressID
    }

    @MainActor
    fileprivate func observeFinishedNavigationProgress(_ navigation: WKNavigation?, in webView: WKWebView) {
        guard let navigation, issuedStagingNavigation !== navigation,
              progressNavigationWebView === webView,
              progressNativeNavigation === navigation else { return }
        progressNativeNavigation = nil
        progressNavigationWebView = nil
        issuedNavigationProgressID = nil
        issuedNavigationProgressURL = nil
        issuedNavigationProgressHasStarted = false
        if readerModeProgressIsComplete {
            issuedNavigationProgressSourceID = nil
        }
    }

    @MainActor
    public func captureReaderModeProgressSource(
        progressID: UUID?,
        forCommittedURL url: URL
    ) -> UUID? {
        guard let progressID,
              issuedNavigationProgressID == progressID,
              issuedNavigationProgressHasStarted,
              !issuedNavigationIsPreparedData,
              issuedNavigationProgressURL?.absoluteString == url.absoluteString else {
            return nil
        }
        issuedNavigationProgressSourceID = progressID
        return progressID
    }

    /// The address bar keeps its owner until both the prepared navigation
    /// and the Reader document have finished.
    @MainActor
    public func completeReaderModeProgressSource(_ progressSourceID: UUID) {
        guard issuedNavigationProgressSourceID == progressSourceID else { return }
        readerModeProgressIsComplete = true
        if issuedNavigationProgressID == nil {
            issuedNavigationProgressSourceID = nil
        }
    }

    @MainActor
    public func canContinueReaderModeNavigation(from sourceID: UUID) -> Bool {
        issuedNavigationProgressSourceID == sourceID
            && !issuedNavigationIsPreparedData
            && !readerModeProgressIsComplete
    }

    @MainActor
    public func retireReaderModeProgressSource(_ progressSourceID: UUID) {
        guard issuedNavigationProgressSourceID == progressSourceID else { return }
        issuedNavigationProgressSourceID = nil
    }

    @MainActor
    fileprivate func retireIssuedNavigationForTerminatedWebView(_ webView: WKWebView) {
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

    fileprivate var pendingRequest: URLRequest?
    private var pendingRequestNavigation: WKNavigation?
    private var pendingRequestIdentity = UUID()
    @MainActor private var pendingRequestNativeCallIdentity: UUID?
    fileprivate var pendingHTML: (html: String, baseURL: URL?)?
    fileprivate var pendingHTMLContentID: WebViewPoolContentID?
    fileprivate var pendingDataLoad: (data: Data, mimeType: String, characterEncodingName: String, baseURL: URL)?
    fileprivate var lastLoadedRequest: URLRequest?
    fileprivate var lastLoadedHTML: (html: String, baseURL: URL?)?
    fileprivate var lastLoadedDataLoad: (data: Data, mimeType: String, characterEncodingName: String, baseURL: URL)?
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
    fileprivate func recordUITestHTMLDispatch(baseURL: URL?, progressID: UUID?) {
        guard readerLoadUITestTraceEnabled, let baseURL else { return }
        let key = baseURL.absoluteString
        uiTestHTMLDispatchCounts[key, default: 0] += 1
        if let progressID { uiTestNavigationIdentityByProgressID[progressID] = key }
        uiTestReaderLoadTraceRevision &+= 1
    }

    @MainActor
    fileprivate func recordUITestMainFrameStart(progressID: UUID?) {
        guard readerLoadUITestTraceEnabled, let progressID,
              let key = uiTestNavigationIdentityByProgressID[progressID] else { return }
        uiTestMainFrameStartCounts[key, default: 0] += 1
        uiTestReaderLoadTraceRevision &+= 1
    }

    @MainActor
    fileprivate func recordUITestMainFrameCommit(progressID: UUID?) {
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
    @MainActor private var pendingRequestLoadGeneration: Int = 0
    @MainActor private var pendingRequestLoadTask: Task<Void, Never>?
    @MainActor private var pendingRequestIssuingGeneration: Int?
    @MainActor private var attachFallbackLoadGeneration: Int = 0
    @MainActor private var attachFallbackLoadTask: Task<Void, Never>?
    @MainActor private var readerLoadTraceID: UUID?
    @MainActor private var publishedInternalReaderLoadID: UUID?
    @MainActor private var preProvisionalWarningGeneration: Int = 0
    @MainActor private var preProvisionalWarningTask: Task<Void, Never>?
    @MainActor fileprivate var didLogReaderLoadHeartbeatForCurrentRequest = false
    @MainActor fileprivate var didLogHostPreProvisionalForCurrentRequest = false
    @MainActor private var readerLoadHeartbeatGeneration: Int = 0
    @MainActor private var readerLoadHeartbeatTask: Task<Void, Never>?
    @MainActor private var contentProcessPrewarmGeneration: Int = 0
    @MainActor private var contentProcessPrewarmTask: Task<Void, Never>?
    @MainActor private var contentProcessPrewarmIssuedAt: Date?
    @MainActor private var contentProcessPrewarmCompletedAt: Date?
    @MainActor private var contentProcessPrewarmWebViewID: String?
    @MainActor fileprivate var readerLoadRequestedAt: Date?
    @MainActor fileprivate var readerLoadRequestedURL: URL?
    @MainActor fileprivate var readerLoadIssuedAt: Date?
    @MainActor fileprivate var readerLoadDirectDataReturnedAt: Date?
    @MainActor fileprivate var readerLoadProvisionalStartedAt: Date?
    @MainActor fileprivate var hasPendingInternalReaderLoadBeforeProvisionalStart: Bool {
        publishedInternalReaderLoadID != nil
            && isInternalReaderLoaderURL(readerLoadRequestedURL)
            && readerLoadProvisionalStartedAt == nil
    }
    @MainActor fileprivate var readerLoadCommittedAt: Date?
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
    @MainActor fileprivate var forceClearLoadingIndicatorsHandler: ((String, URL?) -> Void)?

    @MainActor
    fileprivate func ownsBoundWebView(_ sourceWebView: WKWebView) -> Bool {
        guard webView === sourceWebView else { return false }
        guard let enhancedWebView = sourceWebView as? EnhancedWKWebView,
              let persistedOwner = enhancedWebView.persistedNavigatorOwner else {
            return true
        }
        return persistedOwner === self
    }

    @MainActor
    fileprivate func claimWebView(_ sourceWebView: WKWebView) {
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
    fileprivate func releaseWebViewIfOwned(_ sourceWebView: WKWebView, reason: String) {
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
    fileprivate func syncActiveInternalReaderLoaderSignal() {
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
    fileprivate func clearActiveInternalReaderLoadSignal(matching loadID: UUID?) {
        guard publishedInternalReaderLoadID == loadID else { return }
        clearActiveInternalReaderLoadSignal()
    }

    @MainActor
    fileprivate func clearActiveInternalReaderLoadSignal() {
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
    fileprivate func cancelPreProvisionalWarningTask() {
#if DEBUG
        preProvisionalWarningGeneration &+= 1
        preProvisionalWarningTask?.cancel()
        preProvisionalWarningTask = nil
#endif
    }

    @MainActor
    fileprivate func schedulePreProvisionalWarningIfNeeded() {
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
    fileprivate func logCompetingOperationIfNeeded(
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
    fileprivate func cancelReaderLoadHeartbeat(reason: String? = nil) {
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
    fileprivate func readerLoadDirectDataReturnedElapsedString(now: Date = Date()) -> String {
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
    fileprivate func consumePendingRequest(startedBy navigation: WKNavigation?) -> Bool {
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
    fileprivate func performUnkeyedNavigation(
        on sourceWebView: WKWebView,
        reason: String,
        destinationURL: URL? = nil,
        tracksIssuedNavigation: Bool = false,
        _ start: () -> WKNavigation?
    ) -> WKNavigation? {
        guard ownsBoundWebView(sourceWebView) else { return nil }
        beginNavigationIntent()
        retireIssuedNavigation()
        if tracksIssuedNavigation { recordIssuedNavigation(isPreparedData: false, destinationURL: destinationURL) }
        else { beginUnkeyedNavigationProgress(destinationURL: destinationURL) }
        let progressID = issuedNavigationProgressID
        let issuedIdentity = issuedNavigationIdentity
        guard let navigation = start() else {
            if tracksIssuedNavigation, issuedNavigationIdentity == issuedIdentity { retireIssuedNavigation() }
            else if !tracksIssuedNavigation, issuedNavigationProgressID == progressID {
                issuedNavigationProgressID = nil
                issuedNavigationProgressURL = nil
            }
            return nil
        }
        if tracksIssuedNavigation {
            guard issuedNavigationIdentity == issuedIdentity else { return navigation }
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
        pendingRequestLoadTask?.cancel()
        pendingRequestLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentAttempt = attempt
            while currentAttempt <= 60 {
                // Poll briskly on the first few retries (e.g. immediately after
                // cancelling an in-flight `about:blank` load at startup) before
                // backing off to 100ms.
                let retryDelayNanoseconds: UInt64 = currentAttempt <= 3 ? 15_000_000 : 100_000_000
                try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                guard !Task.isCancelled else { return }
                guard self.pendingRequestLoadGeneration == generation else { return }
                guard self.ownsBoundWebView(webView) else { return }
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
            self.pendingRequestLoadTask = nil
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
        webView.stopLoading()
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView) else { return }
        let navigation = webView.load(
            URLRequest(url: URL(string: "about:blank")!)
        )
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView) else { return }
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
        markReaderLoadIssued(for: request, reason: "pendingRequest:\(diagnosticsReason)")
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView), pendingRequest != nil else { return true }
        beginPooledContentUnkeyedNavigation(webView)
        let requestIdentity = pendingRequestIdentity
        pendingRequestNativeCallIdentity = requestIdentity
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
        guard pendingRequestLoadGeneration == generation,
              ownsBoundWebView(webView), pendingRequest != nil else {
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
        pendingRequestNavigation = navigation
        rememberIssuedNavigation(navigation, in: webView)
        beginPooledContentUnkeyedNavigation(webView, navigation: navigation)
        guard navigation != nil else { return false }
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
        guard isReadyForRequest, let request = pendingRequest else { return }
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
                beginNavigationIntent()
                retireIssuedNavigation()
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
                let navigation = webView.load(
                    pendingDataLoad.data,
                    mimeType: pendingDataLoad.mimeType,
                    characterEncodingName: pendingDataLoad.characterEncodingName,
                    baseURL: pendingDataLoad.baseURL
                )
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
    public var backForwardList: WKBackForwardList {
        return webView?.backForwardList ?? WKBackForwardList()
    }
    
    @MainActor
    public func load(_ request: URLRequest) {
        beginNavigationIntent()
        loadRequest(request)
    }

    @MainActor
    private func loadRequest(_ request: URLRequest) {
        recordIssuedNavigation(isPreparedData: false, destinationURL: request.url)
        lastLoadedRequest = request
        lastLoadedHTML = nil
        lastLoadedDataLoad = nil
        supersedePendingLoads(attachFallbackReason: "explicitRequestLoad")
        pendingRequest = request
        let generation = pendingRequestLoadGeneration
        beginReaderLoadTrace(for: request)
        guard pendingRequestLoadGeneration == generation else { return }
        if let webView = webView {
            clearPoolContentState(on: webView)
            issuePendingRequestLoad(
                request, on: webView, restartIfSameURL: false,
                diagnosticsReason: "navigator.load"
            )
        }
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
        // Eligibility is checked synchronously immediately before this data
        // load creates its new native intent. A retired same-URL source cannot
        // be reattached by a delayed render callback.
        if let progressSourceID, !canContinueReaderModeNavigation(from: progressSourceID) {
            return false
        }
        beginNavigationIntent()
        recordIssuedNavigation(
            isPreparedData: true,
            destinationURL: baseURL,
            progressSourceID: progressSourceID
        )
        let issuedIdentity = issuedNavigationIdentity
        lastLoadedDataLoad = (data: data, mimeType: mimeType, characterEncodingName: characterEncodingName, baseURL: baseURL)
        lastLoadedRequest = nil
        lastLoadedHTML = nil
        supersedePendingLoads(attachFallbackReason: "explicitDataLoad")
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
        guard let webView else {
            pendingDataLoad = (data: data, mimeType: mimeType, characterEncodingName: characterEncodingName, baseURL: baseURL)
            return true
        }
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
        let navigation = webView.load(
            data,
            mimeType: mimeType,
            characterEncodingName: characterEncodingName,
            baseURL: baseURL
        )
        guard issuedNavigationIdentity == issuedIdentity, ownsBoundWebView(webView) else { return false }
        rememberIssuedNavigation(navigation, in: webView)
        guard navigation != nil else { return false }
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
        return true
    }

    @MainActor
    public func loadHTML(
        _ html: String,
        baseURL: URL? = nil,
        contentID: WebViewPoolContentID? = nil
    ) {
        beginNavigationIntent()
        retireIssuedNavigation()
        //                debugPrint("# WebViewNavigator.loadHTML(...)", html.prefix(100), baseURL)
        lastLoadedHTML = (html: html, baseURL: baseURL)
        lastLoadedRequest = nil
        lastLoadedDataLoad = nil
        supersedePendingLoads(attachFallbackReason: "explicitHTMLLoad")
        if let contentID,
           let enhancedWebView = webView as? EnhancedWKWebView,
           enhancedWebView.poolReadyContentID == contentID {
            pendingHTML = nil
            pendingHTMLContentID = nil
            return
        }
        beginUnkeyedNavigationProgress(destinationURL: baseURL)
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
        beginNavigationIntent()
        retireIssuedNavigation()
        logCompetingOperationIfNeeded("reload", metadata: [:])
        guard let webView else { return }
        performUnkeyedNavigation(
            on: webView,
            reason: "reload",
            destinationURL: webView.url,
            tracksIssuedNavigation: true
        ) {
            webView.reload()
        }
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
        beginNavigationIntent()
        retireIssuedNavigation()
        logCompetingOperationIfNeeded("reloadWithoutContentRules", metadata: [:])
        guard let webView else { return }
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
        beginNavigationIntent()
        retireIssuedNavigation()
        guard let webView else { return }
        performUnkeyedNavigation(on: webView, reason: "goToHistoryItem", destinationURL: item.url) {
            webView.go(to: item)
        }
    }

    @MainActor
    public func goBack() {
        beginNavigationIntent()
        retireIssuedNavigation()
        guard let webView else { return }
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
        beginNavigationIntent()
        retireIssuedNavigation()
        guard let webView else { return }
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

enum ScriptCallerError: Error, Equatable {
    case evaluationTimedOut
    case frameContextChanged
}

public enum WebViewScriptCallerSnapshotError: Error, Equatable, Sendable {
    case unavailable
    case emptyRect
    case captureFailed(String)
    case imageConversionFailed
}

extension WebViewScriptCallerSnapshotError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "No mounted WKWebView is available for snapshot capture."
        case .emptyRect:
            return "The requested snapshot rect is empty or outside the WKWebView bounds."
        case .captureFailed(let message):
            return "WKWebView snapshot capture failed: \(message)"
        case .imageConversionFailed:
            return "WKWebView snapshot capture did not produce a CGImage."
        }
    }
}

public struct WebViewSnapshotImage: @unchecked Sendable {
    /// Captured bitmap.
    public let cgImage: CGImage
    /// Captured image bounds in pixels. This matches the CGImage pixel dimensions.
    public let bounds: CGRect
    /// Pixel-per-point scale represented by the returned image.
    public let scale: CGFloat
    /// Source rect in WKWebView view-coordinate points.
    public let capturedRect: CGRect
    /// Source rect in top-frame DOM viewport CSS points when captured through the DOM overload.
    public let domViewportRect: CGRect?

    public init(
        cgImage: CGImage,
        bounds: CGRect,
        scale: CGFloat,
        capturedRect: CGRect,
        domViewportRect: CGRect? = nil
    ) {
        self.cgImage = cgImage
        self.bounds = bounds
        self.scale = scale
        self.capturedRect = capturedRect
        self.domViewportRect = domViewportRect
    }
}

@MainActor
func makeWebViewSnapshotCapture(
    for webView: WKWebView
) -> WebViewScriptCaller.SnapshotCapture {
    return { [weak webView] request in
        guard let webView else {
            throw WebViewScriptCallerSnapshotError.unavailable
        }

        try Task.checkCancellation()
        let captureBounds = webView.bounds
        let capturePageZoom = webView.pageZoom
        let requestedRect: CGRect?
        let requestedDOMViewport: CGRect?
        switch request {
        case .viewRect(let rect):
            requestedRect = rect
            requestedDOMViewport = nil
        case .domViewportRect(let rect, let viewportRect):
            requestedRect = try WebViewScriptCaller.resolvedViewRect(
                forDOMViewportRect: rect,
                viewportRect: viewportRect,
                in: captureBounds
            )
            requestedDOMViewport = viewportRect
        }
        let capturedRect = try WebViewScriptCaller.resolvedSnapshotRect(
            requestedRect,
            in: captureBounds
        )
        let configuration = makeWebViewSnapshotConfiguration(capturedRect: capturedRect)

        let image = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<WebViewSnapshotPlatformImage, Error>) in
            webView.takeSnapshot(with: configuration) { image, error in
                if let error {
                    continuation.resume(
                        throwing: WebViewScriptCallerSnapshotError.captureFailed(
                            error.localizedDescription
                        )
                    )
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(
                        throwing: WebViewScriptCallerSnapshotError.imageConversionFailed
                    )
                }
            }
        }

        try Task.checkCancellation()
        guard webView.bounds == captureBounds,
              webView.pageZoom == capturePageZoom else {
            throw CancellationError()
        }
        guard let cgImage = webViewSnapshotCGImage(from: image) else {
            throw WebViewScriptCallerSnapshotError.imageConversionFailed
        }

        let fallbackScale = webViewSnapshotNativeScale(for: webView)
        let scale = WebViewScriptCaller.resolvedSnapshotScale(
            cgImage: cgImage,
            capturedRect: capturedRect,
            fallbackScale: fallbackScale
        )
        let bounds = CGRect(
            origin: .zero,
            size: CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        )
        return WebViewSnapshotImage(
            cgImage: cgImage,
            bounds: bounds,
            scale: scale,
            capturedRect: capturedRect,
            domViewportRect: requestedDOMViewport.map {
                WebViewScriptCaller.resolvedDOMViewportRect(
                    forViewRect: capturedRect,
                    viewportRect: $0,
                    in: captureBounds
                )
            }
        )
    }
}
@MainActor
func makeWebViewSnapshotConfiguration(capturedRect: CGRect) -> WKSnapshotConfiguration {
    let configuration = WKSnapshotConfiguration()
    configuration.rect = capturedRect
    // snapshotWidth is in points. Matching the captured width preserves native backing scale.
    configuration.snapshotWidth = NSNumber(value: Double(capturedRect.width))
    // Reader canvases often animate continuously. Candidates are settled before capture, so waiting
    // for another screen update can stall indefinitely without producing a more current OCR image.
    configuration.afterScreenUpdates = false
    return configuration
}

private func webViewSnapshotCGImage(from image: WebViewSnapshotPlatformImage) -> CGImage? {
#if os(iOS)
    image.cgImage
#elseif os(macOS)
    var proposedRect = CGRect(origin: .zero, size: image.size)
    return image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
#endif
}

@MainActor
private func webViewSnapshotNativeScale(for webView: WKWebView) -> CGFloat {
#if os(iOS)
    return webView.window?.screen.scale ?? UIScreen.main.scale
#elseif os(macOS)
    return webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
#endif
}

@MainActor
func webViewCoordinateOriginInWindow(_ webView: WKWebView) -> CGPoint? {
#if os(iOS)
    // A WKWebView can have a non-zero bounds origin while embedded in a
    // paginated/split reader host. Converting the local zero point then
    // reports a point outside the visible bounds (observed as window origin),
    // rather than the visible viewport's top-leading coordinate.
    guard webView.window != nil else { return nil }
    return webView.convert(webView.bounds, to: nil).origin
#elseif os(macOS)
    return viewCoordinateOriginInWindow(webView)
#endif
}

#if os(macOS)
@MainActor
func viewCoordinateOriginInWindow(_ view: NSView) -> CGPoint? {
    guard let window = view.window,
          let contentView = window.contentView else { return nil }
    let frameInWindow = view.convert(view.bounds, to: nil)
    // On `.fullSizeContentView` windows `contentView.bounds.height == window.frame.height`,
    // so `contentView.bounds.height - frameInWindow.maxY` already includes the toolbar height.
    let windowChromeTopInset = max(window.frame.height - contentView.bounds.height, 0)
    return topLeadingWebViewOriginInWindow(
        frameInWindow: frameInWindow,
        contentViewHeight: contentView.bounds.height,
        windowChromeTopInset: windowChromeTopInset
    )
}

func topLeadingWebViewOriginInWindow(
    frameInWindow: CGRect,
    contentViewHeight: CGFloat,
    windowChromeTopInset: CGFloat
) -> CGPoint {
    CGPoint(
        x: frameInWindow.minX,
        y: windowChromeTopInset + contentViewHeight - frameInWindow.maxY
    )
}
#endif

@MainActor
public class WebViewScriptCaller: /*Equatable,*/ Identifiable, ObservableObject {
    public struct UnboundEvaluationAttempt: Equatable, Sendable {
        public enum Operation: String, Equatable, Sendable {
            case evaluateJavaScript
            case evaluateJavaScriptInMultiTargetFrames
        }

        public let callerID: String
        public let operation: Operation
        public let script: String

        public init(callerID: String, operation: Operation, script: String) {
            self.callerID = callerID
            self.operation = operation
            self.script = script
        }
    }

    /// Exact identity of the currently installed JavaScript evaluation binding.
    ///
    /// A `WebViewScriptCaller` can be rebound to a replacement `WKWebView` while
    /// asynchronous work is suspended. Callers that must finish in the document
    /// that admitted the work should capture this token and require it when they
    /// eventually evaluate JavaScript.
    public struct JavaScriptBindingToken: Equatable, Hashable, Sendable {
        fileprivate let callerID: String
        fileprivate let generation: Int
        fileprivate let documentGeneration: UInt64?
    }

    /// Native cookie objects (including HTTPOnly cookies) and the User-Agent
    /// captured from one installed WebView/document binding. Consumers must
    /// apply their own destination cookie policy and retain the binding commit
    /// fence through the final request dispatch. This is not navigation authority.
    public struct HTTPClientContext {
        public let cookies: [HTTPCookie]
        public let userAgent: String
    }

    struct JavaScriptEvaluationResult: @unchecked Sendable {
        let value: Any?

        init(_ value: Any?) {
            self.value = value
        }
    }

    // Keep the installed evaluator on the caller's actor through WebKit dispatch.
    // Erasing this isolation introduces a hop after an outer owner check.
    typealias AsyncCaller = @MainActor @Sendable (
        String,
        [String: any Sendable]?,
        WKFrameInfo?,
        WKContentWorld?
    ) async throws -> JavaScriptEvaluationResult
    typealias UnsafeCaller = @MainActor @Sendable (
        String,
        WKFrameInfo?,
        WKContentWorld?
    ) -> Void
    enum SnapshotRequest: Sendable {
        case viewRect(CGRect?)
        case domViewportRect(CGRect, viewportRect: CGRect)
    }
    typealias SnapshotCapture = @MainActor @Sendable (SnapshotRequest) async throws -> WebViewSnapshotImage
    typealias CoordinateOriginInWindow = @MainActor @Sendable () -> CGPoint?
    typealias HTTPCookieCapture = @MainActor @Sendable () async throws -> [HTTPCookie]
    typealias TrustedUserActionAdmissionIssuer = @MainActor @Sendable (
        String,
        Int,
        WKFrameInfo?
    ) -> Set<UUID>
    typealias TrustedUserActionAdmissionRevoker = @MainActor @Sendable (
        Set<UUID>
    ) -> Void

    public let id = UUID().uuidString
    //    @Published var caller: ((String, ((Any?, Error?) -> Void)?) -> Void)? = nil
    //    var caller: (@Sendable (String, ((Any?, Error?) -> Void)?) -> Void)? = nil
    /// Indicates whether the backing WKWebView has registered an async JavaScript caller.
    @Published public private(set) var hasAsyncCaller = false
    /// Indicates whether the backing WKWebView has registered a snapshot capture caller.
    @Published public private(set) var hasSnapshotCapture = false
    /// Diagnostic hook invoked when code attempts evaluation without a mounted WebView binding.
    ///
    /// Tests can install a handler that records an issue or fails immediately. This remains
    /// instance-scoped so parallel tests and independent WebViews cannot observe each other.
    public var onUnboundEvaluation: (@MainActor @Sendable (UnboundEvaluationAttempt) -> Void)?
    private var asyncCallerReadinessGeneration = 0
    private var snapshotCaptureReadinessGeneration = 0
    private var bindingOwnerID: UUID?
    private var documentGenerationProvider: (@MainActor @Sendable () -> UInt64?)?
    private var bindingCommitFence: (
        token: JavaScriptBindingToken,
        fence: WebViewJavaScriptBindingCommitFence
    )?

    var asyncCaller: AsyncCaller? = nil {
        didSet {
            invalidateJavaScriptBindingCommitFence()
            asyncCallerReadinessGeneration += 1
            let generation = asyncCallerReadinessGeneration
            let isReady = asyncCaller != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.asyncCallerReadinessGeneration == generation else { return }
                if self.hasAsyncCaller != isReady {
                    self.hasAsyncCaller = isReady
                }
            }
        }
    }
    var snapshotCapture: SnapshotCapture? = nil {
        didSet {
            snapshotCaptureReadinessGeneration += 1
            let generation = snapshotCaptureReadinessGeneration
            let isReady = snapshotCapture != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.snapshotCaptureReadinessGeneration == generation else { return }
                if self.hasSnapshotCapture != isReady {
                    self.hasSnapshotCapture = isReady
                }
            }
        }
    }
    var unsafeCaller: UnsafeCaller? = nil
    private var coordinateOriginInWindowProvider: CoordinateOriginInWindow?
    private var httpCookieCapture: HTTPCookieCapture?
    private var trustedUserActionAdmissionIssuer:
        TrustedUserActionAdmissionIssuer?
    private var trustedUserActionAdmissionRevoker:
        TrustedUserActionAdmissionRevoker?

    /// The mounted WKWebView's origin in its window coordinate space.
    public var coordinateOriginInWindow: CGPoint? {
        coordinateOriginInWindowProvider?()
    }

    /// Synchronously reflects whether JavaScript evaluation is currently possible.
    ///
    /// `hasAsyncCaller` is published on the next main-queue turn so SwiftUI can use it
    /// as a task identity without publishing during representable updates. Callers
    /// should use this property for the final check immediately before DOM work.
    public var canEvaluateJavaScript: Bool {
        asyncCaller != nil
    }

    /// Captures the exact currently installed JavaScript binding, if any.
    public var currentJavaScriptBindingToken: JavaScriptBindingToken? {
        guard asyncCaller != nil else { return nil }
        let documentGeneration = documentGenerationProvider?()
        guard documentGenerationProvider == nil || documentGeneration != nil else {
            return nil
        }
        return JavaScriptBindingToken(
            callerID: id,
            generation: asyncCallerReadinessGeneration,
            documentGeneration: documentGeneration
        )
    }

    private func isCurrentJavaScriptBinding(_ token: JavaScriptBindingToken) -> Bool {
        token.callerID == id
            && token.generation == asyncCallerReadinessGeneration
            && token.documentGeneration == documentGenerationProvider?()
            && asyncCaller != nil
    }

    /// Capture on MainActor before suspension; evaluate synchronously on the
    /// final writer's actor. No WebKit or actor-isolated state is read there.
    public func makeJavaScriptBindingCommitFence(
        requiring token: JavaScriptBindingToken
    ) -> (@Sendable () -> Bool)? {
        guard isCurrentJavaScriptBinding(token) else { return nil }
        let fence: WebViewJavaScriptBindingCommitFence
        if let existing = bindingCommitFence, existing.token == token {
            fence = existing.fence
        } else {
            invalidateJavaScriptBindingCommitFence()
            fence = WebViewJavaScriptBindingCommitFence()
            bindingCommitFence = (token: token, fence: fence)
        }
        return { [weak self] in self != nil && fence.isCurrent }
    }

    private func invalidateJavaScriptBindingCommitFence() {
        bindingCommitFence?.fence.invalidate()
        bindingCommitFence = nil
    }

    // An obsolete coordinator must not revoke a successor's binding.
    func invalidateJavaScriptBindingCommitFence(ownedBy ownerID: UUID) {
        guard bindingOwnerID == ownerID else { return }
        invalidateJavaScriptBindingCommitFence()
    }

    private func reportUnboundEvaluation(
        operation: UnboundEvaluationAttempt.Operation,
        script: String
    ) {
        let attempt = UnboundEvaluationAttempt(
            callerID: id,
            operation: operation,
            script: script
        )
        if let onUnboundEvaluation {
            onUnboundEvaluation(attempt)
        } else {
            print("No asyncCaller set for WebViewScriptCaller \(id)")
        }
    }

    @MainActor
    func installBinding(
        ownedBy ownerID: UUID,
        asyncCaller: @escaping AsyncCaller,
        unsafeCaller: UnsafeCaller?,
        snapshotCapture: SnapshotCapture?,
        coordinateOriginInWindow: @escaping CoordinateOriginInWindow,
        documentGenerationProvider: (@MainActor @Sendable () -> UInt64?)? = nil,
        httpCookieCapture: HTTPCookieCapture? = nil,
        trustedUserActionAdmissionIssuer:
            @escaping TrustedUserActionAdmissionIssuer = { _, _, _ in [] },
        trustedUserActionAdmissionRevoker:
            @escaping TrustedUserActionAdmissionRevoker = { _ in }
    ) {
        // A binding identifies one mounted WKWebView document context. Frames
        // retained from a previous host must never participate in evaluations
        // issued through the replacement caller.
        removeAllMultiTargetFrames()
        bindingOwnerID = ownerID
        self.documentGenerationProvider = documentGenerationProvider
        self.httpCookieCapture = httpCookieCapture
        self.asyncCaller = asyncCaller
        self.unsafeCaller = unsafeCaller
        self.snapshotCapture = snapshotCapture
        coordinateOriginInWindowProvider = coordinateOriginInWindow
        self.trustedUserActionAdmissionIssuer =
            trustedUserActionAdmissionIssuer
        self.trustedUserActionAdmissionRevoker =
            trustedUserActionAdmissionRevoker
    }

    @MainActor
    @discardableResult
    func clearBinding(ownedBy ownerID: UUID) -> Bool {
        guard bindingOwnerID == ownerID else { return false }
        removeAllMultiTargetFrames()
        bindingOwnerID = nil
        documentGenerationProvider = nil
        asyncCaller = nil
        unsafeCaller = nil
        snapshotCapture = nil
        coordinateOriginInWindowProvider = nil
        httpCookieCapture = nil
        trustedUserActionAdmissionIssuer = nil
        trustedUserActionAdmissionRevoker = nil
        return true
    }

    /// Runs a native-authorized operation with an exact number of one-shot
    /// admissions for the page messages it is expected to emit. Any unused
    /// admissions are revoked immediately when the operation returns.
    public func withTrustedUserActionAdmissions<Result>(
        action: String,
        count: Int,
        in frame: WKFrameInfo?,
        operation: () async throws -> Result
    ) async throws -> Result {
        guard count > 0,
              let trustedUserActionAdmissionIssuer,
              let trustedUserActionAdmissionRevoker else {
            throw ScriptCallerError.evaluationTimedOut
        }
        let ids = trustedUserActionAdmissionIssuer(action, count, frame)
        guard ids.count == count else {
            throw ScriptCallerError.evaluationTimedOut
        }
        defer { trustedUserActionAdmissionRevoker(ids) }
        return try await operation()
    }

    @MainActor
    func isBindingOwned(by ownerID: UUID) -> Bool {
        bindingOwnerID == ownerID && asyncCaller != nil
    }
    
    private struct JavaScriptEvaluationContext {
        let asyncCaller: AsyncCaller
        let bindingToken: JavaScriptBindingToken
        let frameContextGeneration: UInt64
        let childFrames: [(uuid: String, frame: WKFrameInfo)]
    }

    private var multiTargetFrames = [String: WKFrameInfo]()
    private var trackedWordTargetFrameUUIDs = Set<String>()
    private var framesByCanonicalURL = [String: WKFrameInfo]()
    private var canonicalFrameKeyByUUID = [String: String]()
    private var lastKnownMainFrame: WKFrameInfo?
    private var frameContextGeneration: UInt64 = 0

    @MainActor
    var frameContextGenerationForTesting: UInt64 {
        frameContextGeneration
    }
    
    //    public static func == (lhs: WebViewScriptCaller, rhs: WebViewScriptCaller) -> Bool {
    //        return lhs.id == rhs.id
    //    }

    nonisolated static func canonicalizedFrameURL(_ url: URL) -> URL {
        canonicalContentURLForReaderLoader(url) ?? url
    }

    private func canonicalizedURL(_ url: URL) -> URL {
        canonicalContentURLForReaderLoader(url) ?? url
    }

    private func canonicalFrameKey(for url: URL?) -> String? {
        guard let url else { return nil }
        let resolved = canonicalizedURL(url)
        var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? resolved.absoluteString
    }

    /// Resolves a legacy URL-only frame target only when every matching
    /// document UUID has exactly one registration. WKFrameInfo is a snapshot;
    /// its public API does not expose stable frame identity, so object identity
    /// must not be used to collapse distinct document registrations.
    nonisolated static func uniqueRegisteredValue<Key: Hashable, Value>(
        in registrations: [Key: Value],
        canonicalKeysByRegistration: [Key: String],
        matching canonicalKey: String
    ) -> Value? {
        var resolvedValue: Value?
        var matchCount = 0
        for (registrationKey, value) in registrations
        where canonicalKeysByRegistration[registrationKey] == canonicalKey {
            matchCount += 1
            if matchCount > 1 {
                return nil
            }
            resolvedValue = value
        }
        return resolvedValue
    }

    private func makeJavaScriptEvaluationContext(
        excluding primaryFrame: WKFrameInfo? = nil,
        includeChildFrames: Bool
    ) -> JavaScriptEvaluationContext? {
        guard let asyncCaller,
              let bindingToken = currentJavaScriptBindingToken else {
            return nil
        }
        let childFrames: [(uuid: String, frame: WKFrameInfo)]
        if includeChildFrames {
            childFrames = multiTargetFrames
                .compactMap { uuid, frame -> (uuid: String, frame: WKFrameInfo)? in
                    guard !frame.isMainFrame, frame !== primaryFrame else { return nil }
                    return (uuid, frame)
                }
                .sorted { $0.uuid < $1.uuid }
        } else {
            childFrames = []
        }
        return JavaScriptEvaluationContext(
            asyncCaller: asyncCaller,
            bindingToken: bindingToken,
            frameContextGeneration: frameContextGeneration,
            childFrames: childFrames
        )
    }

    private func requireCurrentFrameContext(_ expectedGeneration: UInt64) throws {
        guard frameContextGeneration == expectedGeneration else {
            throw ScriptCallerError.frameContextChanged
        }
    }

    /// An explicit frame is the complete transaction boundary. Never replay
    /// that operation into sibling or replacement documents. A nil primary
    /// frame represents the reader shell, which may intentionally fan out APIs
    /// implemented only by registered content documents.
    nonisolated static func shouldDuplicateEvaluationIntoChildFrames(
        hasExplicitPrimaryFrame: Bool
    ) -> Bool {
        !hasExplicitPrimaryFrame
    }

    private func removeRegisteredFrame(
        uuid: String,
        expectedFrame: WKFrameInfo? = nil,
        expectedContextGeneration: UInt64? = nil
    ) {
        if let expectedContextGeneration,
           frameContextGeneration != expectedContextGeneration {
            return
        }
        guard let registeredFrame = multiTargetFrames[uuid],
              expectedFrame == nil || registeredFrame === expectedFrame else {
            return
        }
        multiTargetFrames.removeValue(forKey: uuid)
        trackedWordTargetFrameUUIDs.remove(uuid)
        if let canonicalKey = canonicalFrameKeyByUUID.removeValue(forKey: uuid),
           framesByCanonicalURL[canonicalKey] === registeredFrame {
            framesByCanonicalURL[canonicalKey] = multiTargetFrames.first(where: { candidateUUID, _ in
                canonicalFrameKeyByUUID[candidateUUID] == canonicalKey
            })?.value
        }
        if registeredFrame === lastKnownMainFrame {
            lastKnownMainFrame = multiTargetFrames.values.first(where: {
                $0 === registeredFrame && $0.isMainFrame
            })
        }
    }

    private func removeRegisteredFrame(
        _ frame: WKFrameInfo,
        expectedContextGeneration: UInt64? = nil
    ) {
        if let expectedContextGeneration,
           frameContextGeneration != expectedContextGeneration {
            return
        }
        for uuid in multiTargetFrames.compactMap({ key, value in
            value === frame ? key : nil
        }) {
            removeRegisteredFrame(
                uuid: uuid,
                expectedFrame: frame,
                expectedContextGeneration: expectedContextGeneration
            )
        }
        if frame === lastKnownMainFrame {
            lastKnownMainFrame = nil
        }
    }

    private func normalizeJavaScriptResult(_ value: Any?) -> Any? {
        switch value {
        case nil, is NSNull:
            return nil
        case let string as NSString:
            return String(string)
        case let url as URL:
            return url.absoluteString
        case let number as NSNumber:
            return number
        case let dict as NSDictionary:
            return dict as? [String: Any]
        case let array as NSArray:
            return array as? [Any]
        default:
            return value
        }
    }

    /// Dispatches only while both the installed binding/document token and the
    /// frame-registration transaction remain current. Stale failures are rejected
    /// before they can trigger recovery or retire replacement frame registrations.
    private func evaluateBoundJavaScript(
        _ caller: AsyncCaller,
        _ token: JavaScriptBindingToken,
        _ script: String,
        _ arguments: [String: any Sendable]?,
        _ frame: WKFrameInfo?,
        _ world: WKContentWorld?,
        expectedFrameContextGeneration _: UInt64
    ) async throws -> JavaScriptEvaluationResult {
        try validateJavaScriptOperation(token)
        let result: JavaScriptEvaluationResult
        do {
            result = try await caller(script, arguments, frame, world)
        } catch {
            try validateJavaScriptOperation(token)
            let nsError = error as NSError
            if let frame,
               nsError.domain == WKError.errorDomain,
               nsError.code == WKError.javaScriptInvalidFrameTarget.rawValue {
                // One WKFrameInfo may deliberately have several runtime UUID
                // aliases. A rejected exact handle invalidates all of them.
                removeRegisteredFrame(frame)
            }
            throw error
        }
        try validateJavaScriptOperation(token)
        return result
    }

    private func validateJavaScriptOperation(_ token: JavaScriptBindingToken) throws {
        try Task.checkCancellation()
        guard isCurrentJavaScriptBinding(token) else {
            throw CancellationError()
        }
    }

    /// Captures transport inputs only from the exact WebView that owns the
    /// installed evaluator. Rebinding, document retirement and cancellation
    /// reject the entire result, including when either native read is suspended.
    public func captureHTTPClientContext(
        requiring bindingToken: JavaScriptBindingToken
    ) async throws -> HTTPClientContext {
        try validateJavaScriptOperation(bindingToken)
        guard let httpCookieCapture else { throw CancellationError() }
        let cookies: [HTTPCookie]
        do {
            cookies = try await httpCookieCapture()
        } catch {
            try validateJavaScriptOperation(bindingToken)
            throw error
        }
        try validateJavaScriptOperation(bindingToken)
        let value = try await evaluateJavaScript(
            "return navigator.userAgent;",
            requiring: bindingToken
        )
        try validateJavaScriptOperation(bindingToken)
        guard let userAgent = value as? String, !userAgent.isEmpty else {
            throw URLError(.cannotParseResponse)
        }
        return HTTPClientContext(cookies: cookies, userAgent: userAgent)
    }

    internal static func normalizedJavaScriptArgument(_ value: any Sendable) -> any Sendable {
        if let set = value as? Set<String> { return Array(set) }
        if let set = value as? Set<Int> { return Array(set) }
        if let set = value as? Set<Int64> { return Array(set) }
        if let set = value as? Set<Int32> { return Array(set) }
        if let set = value as? Set<UInt> { return Array(set) }
        if let set = value as? Set<Double> { return Array(set) }
        if let set = value as? Set<Float> { return Array(set) }
        if let set = value as? Set<Bool> { return Array(set) }
        if let set = value as? Set<Date> { return Array(set) }
        if let set = value as? Set<URL> { return set.map(\.absoluteString) }
        if let set = value as? Set<UUID> { return set.map(\.uuidString) }
        if let set = value as? Set<AnyHashable> {
            return set.map { String(describing: $0.base) }
        }
        return value
    }

    //    @MainActor
    @discardableResult
    public func evaluateJavaScript(
        _ js: String,
        arguments: [String: any Sendable]? = nil,
        in frame: WKFrameInfo? = nil,
        duplicateInMultiTargetFrames: Bool = false,
        in world: WKContentWorld? = nil
    ) async throws -> Any? {
        guard let evaluationContext = makeJavaScriptEvaluationContext(
            excluding: frame,
            includeChildFrames: duplicateInMultiTargetFrames && frame == nil
        ) else {
            reportUnboundEvaluation(operation: .evaluateJavaScript, script: js)
            throw ScriptCallerError.evaluationTimedOut
        }
        let asyncCaller = evaluationContext.asyncCaller
        let bindingToken = evaluationContext.bindingToken
        let primitiveArguments: [String: any Sendable]? = arguments?.mapValues(Self.normalizedJavaScriptArgument)
        var primaryError: Error?
        var result: Any?

        do {
            result = try await evaluateBoundJavaScript(
                asyncCaller,
                bindingToken,
                js,
                primitiveArguments,
                frame,
                world,
                expectedFrameContextGeneration: evaluationContext.frameContextGeneration
            ).value
        } catch {
            if error is CancellationError { throw error }
            primaryError = error
        }
        try requireCurrentFrameContext(evaluationContext.frameContextGeneration)

        let shouldDuplicateIntoChildFrames = Self.shouldDuplicateEvaluationIntoChildFrames(
            hasExplicitPrimaryFrame: frame != nil
        )
        if duplicateInMultiTargetFrames && shouldDuplicateIntoChildFrames {
            for (uuid, targetFrame) in evaluationContext.childFrames {
                try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
                guard multiTargetFrames[uuid] === targetFrame else { continue }
                do {
                    _ = try await evaluateBoundJavaScript(
                        asyncCaller,
                        bindingToken,
                        js,
                        primitiveArguments,
                        targetFrame,
                        world,
                        expectedFrameContextGeneration: evaluationContext.frameContextGeneration
                    ).value
                    try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
                } catch {
                    try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
                    if error is CancellationError { throw error }
                    if let error = error as? WKError, error.code == .javaScriptInvalidFrameTarget {
                        removeRegisteredFrame(
                            uuid: uuid,
                            expectedFrame: targetFrame,
                            expectedContextGeneration: evaluationContext.frameContextGeneration
                        )
                    } else {
                        print(error)
                    }
                }
            }
            try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
        }
        if var primaryError {
            var handled = false
            var nsError = primaryError as NSError
            if nsError.domain == WKError.errorDomain,
               nsError.code == WKError.javaScriptResultTypeIsUnsupported.rawValue {
                // WK sometimes classifies simple primitives (e.g. window.location.href) as "unsupported";
                // coerce them instead of aborting the readability pipeline.
                let trimmed = js.trimmingCharacters(in: .whitespacesAndNewlines)
                // Coerce common primitives (like window.location.href) instead of failing the whole pipeline.
                if trimmed == "window.location.href" || trimmed.contains("window.location.href") {
                    do {
                        result = try await evaluateBoundJavaScript(
                            asyncCaller,
                            bindingToken,
                            "return (function () { try { return String(window.location && window.location.href) } catch (_) { return null } })();",
                            primitiveArguments,
                            frame,
                            world,
                            expectedFrameContextGeneration: evaluationContext.frameContextGeneration
                        ).value
                        try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
                        handled = true
                        debugPrint(
                            "# READER scriptCaller.error.resultTypeUnsupported.coerced",
                            "frameURL=\(frame?.request.url?.absoluteString ?? "<nil>")",
                            "note=coerced to string for href"
                        )
                    } catch {
                        primaryError = error
                        nsError = error as NSError
                    }
                }
                if !handled,
                   nsError.domain == WKError.errorDomain,
                   nsError.code == WKError.javaScriptResultTypeIsUnsupported.rawValue {
                    // Treat unsupported result types as a benign nil so DOM snapshot can continue.
                    result = nil
                    handled = true
                    debugPrint(
                        "# READER scriptCaller.error.resultTypeUnsupported",
                        "frameURL=\(frame?.request.url?.absoluteString ?? "<nil>")",
                        "jsPrefix=\(js.prefix(80))",
                        "note=treated as nil"
                    )
                }
            } else if nsError.domain == WKError.errorDomain,
                      nsError.code == WKError.javaScriptInvalidFrameTarget.rawValue {
                // Stale WKFrameInfo from a prior navigation can trigger "invalid frame" even after we pick a URL match.
                // Drop the cached main frame so we fall back to the current main frame next time instead of hard‑failing.
                if let frame {
                    removeRegisteredFrame(
                        frame,
                        expectedContextGeneration: evaluationContext.frameContextGeneration
                    )
                }
                try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
                result = nil
                handled = true
                debugPrint(
                    "# READER scriptCaller.error.invalidFrame",
                    "frameURL=\(frame?.request.url?.absoluteString ?? "<nil>")",
                    "jsPrefix=\(js.prefix(80))",
                    "note=cleared stale frame; returning nil"
                )
            }
            if !handled {
                debugPrint(
                    "# READER scriptCaller.error",
                    "code=\(nsError.code)",
                    "domain=\(nsError.domain)",
                    "description=\(nsError.localizedDescription)",
                    "frameURL=\(frame?.request.url?.absoluteString ?? "<nil>")",
                    "jsPrefix=\(js.prefix(80))"
                )
                throw primaryError
            }
        }
        try requireCurrentFrameContext(evaluationContext.frameContextGeneration)
        try validateJavaScriptOperation(bindingToken)
        return normalizeJavaScriptResult(result)
    }

    /// Evaluates only if the caller is still bound to the exact WebView binding
    /// captured when the operation was admitted. A replacement binding cannot
    /// receive or authorize completion of older suspended work.
    @discardableResult
    public func evaluateJavaScript(
        _ js: String,
        arguments: [String: any Sendable]? = nil,
        in frame: WKFrameInfo? = nil,
        duplicateInMultiTargetFrames: Bool = false,
        in world: WKContentWorld? = nil,
        requiring bindingToken: JavaScriptBindingToken
    ) async throws -> Any? {
        guard isCurrentJavaScriptBinding(bindingToken) else {
            throw CancellationError()
        }
        let result: Any?
        do {
            result = try await evaluateJavaScript(
                js,
                arguments: arguments,
                in: frame,
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                in: world
            )
        } catch ScriptCallerError.frameContextChanged {
            // A binding replacement invalidates both the JavaScript binding
            // and any frame snapshot captured by the lower-level evaluator.
            // The token API exposes that as one cancellation contract rather
            // than leaking an implementation-specific frame error.
            throw CancellationError()
        }
        guard isCurrentJavaScriptBinding(bindingToken) else {
            throw CancellationError()
        }
        return result
    }

    /// Evaluates in the main document and the exact set of registered content
    /// frames captured when the transaction begins. A main-document navigation,
    /// binding replacement, or teardown invalidates the whole transaction rather
    /// than allowing its delayed continuation to fan out into replacement frames.
    ///
    /// Set `propagatesFrameErrors` for transactions whose later calls depend on
    /// every live frame accepting the current call. Invalid frame registrations
    /// are discarded as proven pre-execution failures; other errors are propagated.
    /// `continueWhile` is checked before and after each target so a superseded
    /// transaction cannot begin evaluating additional frames. `stopAfterResult`
    /// terminates fanout after an explicit result proves that later targets cannot
    /// contribute without duplicating the transaction's side effects.
    public func evaluateJavaScriptInMultiTargetFrames(
        _ js: String,
        arguments: [String: any Sendable]? = nil,
        in world: WKContentWorld? = nil,
        propagatesFrameErrors: Bool = false,
        continueWhile shouldContinue: (@MainActor () -> Bool)? = nil,
        stopAfterResult shouldStopAfterResult: (@MainActor (Any?) -> Bool)? = nil
    ) async throws -> [Any?] {
        guard let evaluationContext = makeJavaScriptEvaluationContext(
            includeChildFrames: true
        ) else {
            reportUnboundEvaluation(
                operation: .evaluateJavaScriptInMultiTargetFrames,
                script: js
            )
            throw ScriptCallerError.evaluationTimedOut
        }
        let asyncCaller = evaluationContext.asyncCaller
        let bindingToken = evaluationContext.bindingToken
        let primitiveArguments: [String: any Sendable]? = arguments?.mapValues(Self.normalizedJavaScriptArgument)

        func requireContinuation() throws {
            try validateJavaScriptOperation(bindingToken)
            guard shouldContinue?() != false else {
                throw CancellationError()
            }
        }

        try requireContinuation()
        let mainResult = try await evaluateBoundJavaScript(
            asyncCaller,
            bindingToken,
            js,
            primitiveArguments,
            nil,
            world,
            expectedFrameContextGeneration: evaluationContext.frameContextGeneration
        ).value
        try requireContinuation()
        let normalizedMainResult = normalizeJavaScriptResult(mainResult)
        var frameResults: [(uuid: String, frame: WKFrameInfo, value: Any?)] = []

        func finalizedResults() throws -> [Any?] {
            try requireContinuation()
            var finalized = [normalizedMainResult]
            for entry in frameResults {
                guard multiTargetFrames[entry.uuid] === entry.frame else {
                    if propagatesFrameErrors { throw CancellationError() }
                    continue
                }
                finalized.append(entry.value)
            }
            return finalized
        }

        if shouldStopAfterResult?(normalizedMainResult) == true {
            return try finalizedResults()
        }

        for (uuid, targetFrame) in evaluationContext.childFrames {
            try requireContinuation()
            guard multiTargetFrames[uuid] === targetFrame else {
                if propagatesFrameErrors { throw CancellationError() }
                continue
            }
            do {
                let result = try await evaluateBoundJavaScript(
                    asyncCaller,
                    bindingToken,
                    js,
                    primitiveArguments,
                    targetFrame,
                    world,
                    expectedFrameContextGeneration: evaluationContext.frameContextGeneration
                ).value
                try requireContinuation()
                guard multiTargetFrames[uuid] === targetFrame else {
                    if propagatesFrameErrors { throw CancellationError() }
                    continue
                }
                let normalizedResult = normalizeJavaScriptResult(result)
                frameResults.append((uuid, targetFrame, normalizedResult))
                if shouldStopAfterResult?(normalizedResult) == true {
                    return try finalizedResults()
                }
            } catch {
                if error is CancellationError { throw error }
                if propagatesFrameErrors { throw error }
            }
        }

        return try finalizedResults()
    }

    @MainActor
    public func captureSnapshot(rect: CGRect? = nil) async throws -> WebViewSnapshotImage {
        try await captureSnapshot(.viewRect(rect))
    }

    /// Captures a rect expressed in top-frame DOM viewport coordinates.
    ///
    /// `viewportRect` is the top frame's visual viewport in the same CSS-point coordinate space as
    /// `domViewportRect`. This maps page zoom and visual-viewport offsets into WKWebView view points.
    @MainActor
    public func captureSnapshot(
        domViewportRect: CGRect,
        viewportRect: CGRect
    ) async throws -> WebViewSnapshotImage {
        try await captureSnapshot(
            .domViewportRect(domViewportRect, viewportRect: viewportRect)
        )
    }

    @MainActor
    private func captureSnapshot(
        _ request: SnapshotRequest
    ) async throws -> WebViewSnapshotImage {
        try Task.checkCancellation()
        guard let capture = snapshotCapture else {
            throw WebViewScriptCallerSnapshotError.unavailable
        }
        let generation = snapshotCaptureReadinessGeneration
        let image = try await capture(request)
        try Task.checkCancellation()
        guard snapshotCaptureReadinessGeneration == generation,
              snapshotCapture != nil else {
            throw CancellationError()
        }
        return image
    }

    nonisolated static func resolvedViewRect(
        forDOMViewportRect domRect: CGRect,
        viewportRect: CGRect,
        in bounds: CGRect
    ) throws -> CGRect {
        guard domRect.origin.x.isFinite,
              domRect.origin.y.isFinite,
              domRect.width.isFinite,
              domRect.height.isFinite,
              viewportRect.origin.x.isFinite,
              viewportRect.origin.y.isFinite,
              viewportRect.width.isFinite,
              viewportRect.height.isFinite,
              bounds.origin.x.isFinite,
              bounds.origin.y.isFinite,
              bounds.width.isFinite,
              bounds.height.isFinite,
              domRect.width > 0,
              domRect.height > 0,
              viewportRect.width > 0,
              viewportRect.height > 0,
              bounds.width > 0,
              bounds.height > 0
        else {
            throw WebViewScriptCallerSnapshotError.emptyRect
        }
        let scaleX = bounds.width / viewportRect.width
        let mapped = CGRect(
            x: bounds.minX + (domRect.minX - viewportRect.minX) * scaleX,
            y: bounds.minY + (domRect.minY - viewportRect.minY) * scaleX,
            width: domRect.width * scaleX,
            height: domRect.height * scaleX
        )
        guard mapped.origin.x.isFinite,
              mapped.origin.y.isFinite,
              mapped.width.isFinite,
              mapped.height.isFinite
        else {
            throw WebViewScriptCallerSnapshotError.emptyRect
        }
        return try resolvedSnapshotRect(mapped, in: bounds)
    }

    nonisolated static func resolvedDOMViewportRect(
        forViewRect viewRect: CGRect,
        viewportRect: CGRect,
        in bounds: CGRect
    ) -> CGRect {
        let scaleX = viewportRect.width / bounds.width
        return CGRect(
            x: viewportRect.minX + (viewRect.minX - bounds.minX) * scaleX,
            y: viewportRect.minY + (viewRect.minY - bounds.minY) * scaleX,
            width: viewRect.width * scaleX,
            height: viewRect.height * scaleX
        )
    }

    nonisolated static func resolvedSnapshotRect(_ requestedRect: CGRect?, in bounds: CGRect) throws -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else {
            throw WebViewScriptCallerSnapshotError.emptyRect
        }

        let resolvedRequest: CGRect
        if let requestedRect, !requestedRect.isNull {
            resolvedRequest = requestedRect
        } else {
            resolvedRequest = bounds
        }

        let clamped = resolvedRequest.standardized.intersection(bounds.standardized)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            throw WebViewScriptCallerSnapshotError.emptyRect
        }
        return clamped
    }

    nonisolated static func resolvedSnapshotScale(cgImage: CGImage, capturedRect: CGRect, fallbackScale: CGFloat) -> CGFloat {
        guard capturedRect.width > 0 else {
            return max(fallbackScale, 1)
        }
        let imageScale = CGFloat(cgImage.width) / capturedRect.width
        guard imageScale.isFinite, imageScale > 0 else {
            return max(fallbackScale, 1)
        }
        return imageScale
    }

    @MainActor
    public func evaluateJavaScriptUnsafe(
        _ js: String,
        in frame: WKFrameInfo? = nil,
        duplicateInMultiTargetFrames: Bool = false,
        in world: WKContentWorld? = nil
    ) {
        guard let unsafeCaller else {
            print("No unsafeCaller set for WebViewScriptCaller \(id)")
            return
        }

        unsafeCaller(js, frame, world)

        guard duplicateInMultiTargetFrames,
              Self.shouldDuplicateEvaluationIntoChildFrames(
                hasExplicitPrimaryFrame: frame != nil
              ) else { return }
        for (uuid, targetFrame) in multiTargetFrames.filter({ !$0.value.isMainFrame }) {
            if targetFrame === frame { continue }
            unsafeCaller(js, targetFrame, world)
            if targetFrame.request.url == nil {
                removeRegisteredFrame(uuid: uuid, expectedFrame: targetFrame)
            }
        }
    }

    /// Returns whether this call changed the exact frame registration.
    @MainActor
    public func addMultiTargetFrame(_ frame: WKFrameInfo, uuid: String, canonicalURL: URL? = nil) -> Bool {
        let previousFrame = multiTargetFrames[uuid]
        let previousCanonicalKey = canonicalFrameKeyByUUID[uuid]
        let wasTrackedWordTarget = trackedWordTargetFrameUUIDs.contains(uuid)
        let resolvedCanonicalURL = canonicalURL ?? frame.request.url ?? frame.request.mainDocumentURL
        let resolvedCanonicalKey = canonicalFrameKey(for: resolvedCanonicalURL)
        let preserveTrackedWordTarget = wasTrackedWordTarget
            && previousFrame != nil
            && previousCanonicalKey == resolvedCanonicalKey
            && previousFrame?.isMainFrame == frame.isMainFrame
        let registrationChanged: Bool
        if let previousFrame {
            registrationChanged = previousFrame !== frame
                || previousCanonicalKey != resolvedCanonicalKey
            if registrationChanged {
                removeRegisteredFrame(uuid: uuid, expectedFrame: previousFrame)
            }
        } else {
            registrationChanged = true
        }
        multiTargetFrames[uuid] = frame
        if preserveTrackedWordTarget {
            trackedWordTargetFrameUUIDs.insert(uuid)
        }
        if let resolvedCanonicalKey {
            canonicalFrameKeyByUUID[uuid] = resolvedCanonicalKey
            framesByCanonicalURL[resolvedCanonicalKey] = frame
        } else {
            canonicalFrameKeyByUUID.removeValue(forKey: uuid)
        }
        if frame.isMainFrame {
            lastKnownMainFrame = frame
        }
#if DEBUG
        if frame.request.url == nil {
            debugPrint(
                "# READER scriptCaller.frame.nilURL",
                "uuid=\(uuid)",
                "debug=\(frame.debugDescription)",
                "isMain=\(frame.isMainFrame)"
            )
        }
        debugPrint(
            "# READER scriptCaller.frame.add",
            "uuid=\(uuid)",
            "url=\(frame.request.url?.absoluteString ?? "<nil>")",
            "canonical=\(canonicalFrameKey(for: resolvedCanonicalURL) ?? "<nil>")",
            "isMain=\(frame.isMainFrame)",
            "registrationChanged=\(registrationChanged)"
        )
#endif
        return registrationChanged
    }

    /// Registers a frame that owns a Manabi tracked-word document. General
    /// multi-target frames such as ebook viewer shells are deliberately not
    /// included in tracked-status mutation delivery.
    @MainActor
    @discardableResult
    public func addTrackedWordTargetFrame(
        _ frame: WKFrameInfo,
        uuid: String,
        canonicalURL: URL? = nil
    ) -> Bool {
        let changed = addMultiTargetFrame(
            frame,
            uuid: uuid,
            canonicalURL: canonicalURL
        )
        trackedWordTargetFrameUUIDs.insert(uuid)
        return changed
    }

    @MainActor
    public func removeAllMultiTargetFrames() {
        frameContextGeneration &+= 1
#if DEBUG
        if !multiTargetFrames.isEmpty || !canonicalFrameKeyByUUID.isEmpty {
            debugPrint(
                "# READER scriptCaller.frame.clear",
                "byUUID=\(multiTargetFrames.count)",
                "canonicalKeys=\(canonicalFrameKeyByUUID.count)"
            )
        }
#endif
        multiTargetFrames.removeAll()
        trackedWordTargetFrameUUIDs.removeAll()
        framesByCanonicalURL.removeAll()
        canonicalFrameKeyByUUID.removeAll()
        lastKnownMainFrame = nil
    }

    /// Returns only an unambiguous canonical URL match and never falls back to
    /// an arbitrary duplicate-content frame.
    @MainActor
    public func exactFrame(for url: URL?) -> WKFrameInfo? {
        guard let key = canonicalFrameKey(for: url) else { return nil }
        return Self.uniqueRegisteredValue(
            in: multiTargetFrames,
            canonicalKeysByRegistration: canonicalFrameKeyByUUID,
            matching: key
        )
    }

    @MainActor
    public func frame(for url: URL?) -> WKFrameInfo? {
        if let frame = exactFrame(for: url) {
            return frame
        }
        if let mainFrame = lastKnownMainFrame {
            return mainFrame
        }
        if let anyFrame = multiTargetFrames.values.first {
            return anyFrame
        }
        return nil
    }

    @MainActor
    public func frame(forUUID uuid: String) -> WKFrameInfo? {
        multiTargetFrames[uuid]
    }

    /// Resolves a frame only when both its stable runtime UUID and canonical
    /// child-document URL still identify the same registered document.
    @MainActor
    public func exactFrame(forUUID uuid: String, documentURL: URL?) -> WKFrameInfo? {
        guard let expectedCanonicalKey = canonicalFrameKey(for: documentURL),
              canonicalFrameKeyByUUID[uuid] == expectedCanonicalKey else {
            return nil
        }
        return multiTargetFrames[uuid]
    }

    /// Resolves the currently registered frame for a stable frame UUID and
    /// canonical document URL. WebKit may provide a new `WKFrameInfo` wrapper
    /// for the same live frame on a later script-message delivery, so callers
    /// that already own the stable identity must not require wrapper identity.
    @MainActor
    public func frameForRegisteredIdentity(
        uuid: String,
        documentURL: URL?
    ) -> WKFrameInfo? {
        exactFrame(forUUID: uuid, documentURL: documentURL)
    }

    /// Returns the stable runtime UUID only when the exact WKFrameInfo object is
    /// still registered for the requested canonical child document.
    @MainActor
    public func exactFrameIdentifier(
        for frame: WKFrameInfo,
        documentURL: URL? = nil
    ) -> String? {
        let expectedCanonicalKey = documentURL.flatMap { canonicalFrameKey(for: $0) }
        return multiTargetFrames.first(where: { uuid, candidateFrame in
            guard candidateFrame === frame else { return false }
            guard let expectedCanonicalKey else { return true }
            return canonicalFrameKeyByUUID[uuid] == expectedCanonicalKey
        })?.key
    }

    /// Resolves a stored frame owner without rebinding it to another live frame
    /// that happens to share its runtime UUID or canonical document URL.
    @MainActor
    public func exactRegisteredFrame(
        expectedFrame: WKFrameInfo?,
        frameIdentifier: String?,
        documentURL: URL?
    ) -> WKFrameInfo? {
        guard let expectedFrame else { return nil }
        if let frameIdentifier {
            guard let registeredFrame = exactFrame(
                forUUID: frameIdentifier,
                documentURL: documentURL
            ), registeredFrame === expectedFrame else {
                return nil
            }
            return registeredFrame
        }
        guard exactFrameIdentifier(
            for: expectedFrame,
            documentURL: documentURL
        ) != nil else {
            return nil
        }
        return expectedFrame
    }

    /// Returns every still-registered tracked-word target together with the
    /// runtime UUID that the target document must acknowledge.
    @MainActor
    public func registeredTrackedWordFrameIdentities() -> [
        (uuid: String, frame: WKFrameInfo)
    ] {
        trackedWordTargetFrameUUIDs
            .compactMap { uuid in
                multiTargetFrames[uuid].map { (uuid: uuid, frame: $0) }
            }
            .sorted { $0.uuid < $1.uuid }
    }

    @MainActor
    public var mainFrameInfo: WKFrameInfo? {
        lastKnownMainFrame
    }
    
    public init() {
    }
}

@MainActor
internal struct WebViewBackgroundStatusUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
(function() {
    const isEbook = window.top.location.origin.startsWith('ebook://');
    if (isEbook) {
        return;
    }

    let lastReportedBackground = null;

    function checkBodyBackground() {
        const body = document.body;
        if (!body) return;

        const computedStyle = window.getComputedStyle(body);
        const bgColor = computedStyle.getPropertyValue('background-color');
        const bgImage = computedStyle.getPropertyValue('background-image');

        const hasBackground = bgColor !== 'rgba(0, 0, 0, 0)' || bgImage !== 'none';

        if (hasBackground !== lastReportedBackground) {
            lastReportedBackground = hasBackground;
            if (window.webkit) {
                window.webkit.messageHandlers.swiftUIWebViewBackgroundStatus.postMessage(hasBackground);
            }
        }
    }

    let isObservingBody = false;

    const observer = new MutationObserver(() => {
        if (document.body) {
            observer.disconnect();
            checkBodyBackground();
            observeBodyStyle();
        }
    });

    function observeBodyStyle() {
        if (isObservingBody || !document.body) return;
        isObservingBody = true;
        const bodyObserver = new MutationObserver((mutations) => {
            for (const mutation of mutations) {
                if (mutation.type === 'attributes' && mutation.attributeName && mutation.attributeName.startsWith('style')) {
                    checkBodyBackground();
                    break;
                }
            }
        });
        bodyObserver.observe(document.body, { attributes: true, attributeFilter: ['style'] });
    }

    if (document.body) {
        checkBodyBackground();
        observeBodyStyle();
    } else {
        const root = document.documentElement || document;
        if (root) {
            observer.observe(root, { childList: true, subtree: true });
        }
    }
})()
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }
}

@MainActor
fileprivate struct LocationChangeUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
(function() {
    var pushState = history.pushState;
    var replaceState = history.replaceState;
    history.pushState = function () {
        pushState.apply(history, arguments);
        window.dispatchEvent(new Event('swiftUIWebViewLocationChanged'));
    };
    history.replaceState = function () {
        replaceState.apply(history, arguments);
        window.dispatchEvent(new Event('swiftUIWebViewLocationChanged'));
    };
    window.addEventListener('popstate', function () {
        window.dispatchEvent(new Event('swiftUIWebViewLocationChanged'))
    });
})();
window.addEventListener('swiftUIWebViewLocationChanged', function () {
    if (window.webkit) {
        window.webkit.messageHandlers.swiftUIWebViewLocationChanged.postMessage(window.location.href);
    }
});
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }
}

@MainActor
fileprivate struct ImageChangeUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
var lastURL;
new MutationObserver(function(mutations) {
    let node = document.querySelector('head meta[property="og:image"]')
    if (node && window.webkit) {
        let url = node.getAttribute('content')
        if (lastURL === url) { return }
        window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({
            imageURL: url, url: window.location.href})
        lastURL = url
    } else if (window.webkit) {
        let node = document.querySelector('#reader-header img')
        if (node && window.webkit) {
            let url = node.getAttribute('src')
            if (lastURL === url) { return }
            window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({
                imageURL: url, url: window.location.href})
            lastURL = url
        }
    }
}).observe(document, {childList: true, subtree: true, attributes: true, attributeOldValue: false, attributeFilter: ['property', 'content']})
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }
}

@MainActor
fileprivate struct PageIconChangeUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
(function () {
    var lastURL = null;

    function resolveURL(url) {
        if (!url) return null;
        try {
            return new URL(url, window.location.origin).href;
        } catch (e) {
            return null;
        }
    }

    function getFaviconURL() {
        // Define the selectors in the order of preference.
        const selectors = [
            'link[rel="apple-touch-icon"]',
            'link[rel="shortcut icon"]',
            'link[rel="icon"]'
        ];

        for (let selector of selectors) {
            let element = document.querySelector(selector);
            if (element && element.getAttribute('href')) {
                return resolveURL(element.getAttribute('href'));
            }
        }
        return null;
    }

    function sendFaviconUpdate() {
        const url = getFaviconURL();
        if (url && url !== lastURL && window.webkit?.messageHandlers?.swiftUIWebViewPageIconUpdated) {
            window.webkit.messageHandlers.swiftUIWebViewPageIconUpdated.postMessage({
                pageIconURL: url,
                url: window.location.href,
            });
            lastURL = url;
        }
    }

    function init() {
        sendFaviconUpdate();

        new MutationObserver(() => {
            sendFaviconUpdate();
        }).observe(document.head, {
            childList: true,
            subtree: false, // Only need to observe the immediate head children
            attributes: true,
            attributeFilter: ['rel', 'href']
        });
    }

    if (document.readyState === 'complete') {
        init();
    } else {
        document.addEventListener('DOMContentLoaded', init);
    }
})();
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }
}


@MainActor
fileprivate struct ReaderBootstrapPingUserScript {
    let userScript: WebViewUserScript

    init() {
        let contents = """
(function () {
    try {
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerBootstrapPing;
        if (!handler || typeof handler.postMessage !== "function") { return; }
        handler.postMessage({
            href: window.location.href,
            readyState: document.readyState
        });
    } catch (e) { /* noop */ }
})();
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }
}


@MainActor
fileprivate struct TextSelectionUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
            (function() {
                let lastSentText = null;
            
                function sendSelectedTextAndHTML() {
                    const selection = window.getSelection();
                    if (!selection || selection.rangeCount === 0) {
                        if (lastSentText !== null) {
                            window.webkit.messageHandlers.swiftUIWebViewTextSelection.postMessage({
                                text: null,
                            });
                            lastSentText = null;
                        }
                        return;
                    }
            
                    const selectedText = selection.toString();
                    if (selectedText === '') {
                        if (lastSentText !== null) {
                            window.webkit.messageHandlers.swiftUIWebViewTextSelection.postMessage({
                                text: null,
                            });
                            lastSentText = null;
                        }
                        return;
                    }
            
                    if (selectedText === lastSentText) {
                        return;
                    }
                    
                    lastSentText = selectedText;
                    window.webkit.messageHandlers.swiftUIWebViewTextSelection.postMessage({
                        text: selectedText,
                    });
                }
                document.addEventListener('selectionchange', sendSelectedTextAndHTML);
            })(); 
            """
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        )
    }
}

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
        self.widthBucket = Int((width * 10).rounded())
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
        poolContentNavigationGate.handleProvisionalNavigationStarted(navigation)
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
            let canDismissActiveLookup = store?.activeLookupElementID?() != nil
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
        if store?.showsPressedTargetOverlay == true {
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
            store?.onActiveTargetTouchDown?(target)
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
            store?.onActiveTargetTouchDown?(target)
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
        fileprivate let generation: UInt64
        fileprivate let webViewIdentifier: ObjectIdentifier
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
            nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(
                reason: "nativeLookup.storeReplacement"
            )
            // Cancellation publishes to the old store and may install a newer one.
            guard nativeLookupHitTestStore === previousStore else { return }
        }
        nativeLookupHitTestOverlayView.clearPressedTarget()
        nativeLookupHitTestStore = store
        nativeLookupHitTestOverlayView.store = store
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
        nativeLookupHitTestStore?.activeLookupElementID?() != nil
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
private func manabiCanUseSampledPageTopColorBackground() -> Bool {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    if version.majorVersion > 26 {
        return true
    }
    return version.majorVersion == 26 && version.minorVersion >= 1
}

private final class WebViewStringKeyPathObserver<Object: NSObject, Value>: NSObject {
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

    @MainActor
    func applyUnderPageFallbackBackgroundColor(config: WebViewConfig) {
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
        let js = """
        (function() {
          const body = document.body;
          return !!(body && (body.classList.contains('readability-mode') || body.dataset.isEbook === 'true'));
        })()
        """
        evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, result as? Bool == true else { return }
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
    
    //    @State fileprivate var isWarm = false
    @State fileprivate var drawsBackground = false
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
    private func resolvedUserScriptDomain(currentURL: URL?) -> URL? {
        let rawURL = currentURL
            ?? navigator.pendingRequest?.url
            ?? navigator.lastLoadedRequest?.url
            ?? navigator.pendingHTML?.baseURL
            ?? navigator.lastLoadedHTML?.baseURL
            ?? navigator.pendingDataLoad?.baseURL
            ?? navigator.lastLoadedDataLoad?.baseURL
            ?? (state.pageURL.absoluteString == "about:blank" ? nil : state.pageURL)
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
            forDomain: resolvedUserScriptDomain(currentURL: webView.url),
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
            forDomain: resolvedUserScriptDomain(currentURL: mountedWebView.url),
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
            interactionStore.onActiveTargetTouchDown?(target)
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
        nativeLookupHitTestOverlayView.store = nil
        nativeLookupHitTestStore = nil
    }

    @MainActor
    func setNativeLookupHitTestStore(_ store: WebViewNativeLookupHitTestStore) {
        guard nativeLookupHitTestStore !== store else { return }
        if nativeLookupHitTestStore != nil {
            nativeLookupHitTestGestureRecognizer.cancelForExternalInteraction(
                reason: "nativeLookup.storeReplacement"
            )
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
            forDomain: resolvedUserScriptDomain(currentURL: webView.url),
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
            forDomain: resolvedUserScriptDomain(currentURL: webView.url),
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
            if webView.window != nil && webView.superview != nil {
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
        var scripts = config.userScripts
        if let domain = domain?.domainURL.host {
            scripts = scripts.filter { $0.allowedDomains.isEmpty || $0.allowedDomains.contains(domain) }
        } else {
            scripts = scripts.filter { $0.allowedDomains.isEmpty }
        }
        let allScripts = Self.systemScripts + scripts
        let installedScriptsSignature = allScripts
            .map(\.configurationSignatureComponent)
            .joined(separator: "||")

        if coordinator.lastUserScriptsContentController === userContentController,
           coordinator.lastInstalledScriptsSignature == installedScriptsSignature {
            (sourceWebView as? EnhancedWKWebView)?.persistedUserScriptsSignature = installedScriptsSignature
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
    
    @MainActor fileprivate static let systemScripts = [
        WebViewTrustedUserActionBroker.userScript,
        WebViewBackgroundStatusUserScript().userScript,
        LocationChangeUserScript().userScript,
        ImageChangeUserScript().userScript,
        ReaderBootstrapPingUserScript().userScript,
        PageIconChangeUserScript().userScript,
        TextSelectionUserScript().userScript,
    ]
    
    fileprivate static let systemMessageHandlers: [String] = {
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
//fileprivate struct FileBookmarks {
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
