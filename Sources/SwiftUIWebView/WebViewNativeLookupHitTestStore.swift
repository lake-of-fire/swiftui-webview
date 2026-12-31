import CoreGraphics
import Foundation
import WebKit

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

/// Coordinates are in the web view's window. The original owner keeps
/// receiving the stroke even when a lookup changes under the finger.
@MainActor
public protocol WebViewLookupSelectionDragDelegate: AnyObject {
    func stopSelectionMomentum()
    func beginSelectionDrag(at origin: CGPoint, initialTranslation: CGSize, timestamp: TimeInterval) -> Bool
    func moveSelectionDrag(by translation: CGSize, timestamp: TimeInterval)
    func finishSelectionDrag(cancelled: Bool, timestamp: TimeInterval)
}

public final class WebViewNativeLookupHitTestStore {
    @MainActor public weak var selectionDragDelegate: (any WebViewLookupSelectionDragDelegate)?
    public static let lookupDismissalPaginationSuppressionJS = """
        if (typeof globalThis.manabiSuppressLookupPagination === 'function') {
            globalThis.manabiSuppressLookupPagination(700);
        } else {
            globalThis.__manabiSuppressSidePaginationUntilMs = Math.max(
                typeof globalThis.__manabiSuppressSidePaginationUntilMs === 'number'
                    ? globalThis.__manabiSuppressSidePaginationUntilMs
                    : 0,
                Date.now() + 700
            );
        }
        """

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
    private var pendingBlankTapDeadline: TimeInterval = 0
    private var suppressSidePaginationUntil: TimeInterval = 0
    private var dismissingLookupDrag = false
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
        nativeTouchElementID != nil
            || Date().timeIntervalSinceReferenceDate < max(suppressUnhandledTapUntil, pendingBlankTapDeadline)
    }

    @MainActor
    public var hasActiveLookupForInteraction: Bool {
        isLookupPresented?() ?? (activeLookupElementID?() != nil)
    }

    @MainActor
    public var isLookupDismissalPaginationSuppressed: Bool {
        dismissingLookupDrag || hasActiveLookupForInteraction
            || Date().timeIntervalSinceReferenceDate < suppressSidePaginationUntil
    }

    @MainActor
    public var shouldSuppressSideButtonPageTurnForNativeLookup: Bool {
        dismissingLookupDrag || hasActiveLookupForInteraction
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
        let suppress = shouldSuppressUnhandledTapForNativeLookup
        pendingBlankTapDeadline = 0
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

    public func resetTransientSuppression() {
        dismissingLookupDrag = false
        suppressUnhandledTapUntil = 0
        pendingBlankTapDeadline = 0
        suppressSidePaginationUntil = 0
    }

    public func removeAllTargets() {
        let hadTargets = !entries.isEmpty
        entries.removeAll()
        nativeTouchElementID = nil
        nativeTouchEntryID = nil
        resetTransientSuppression()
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
    public func suppressPaginationAfterLookupDismissal(
        duration: TimeInterval = 0.7,
        notifyJS: Bool = true
    ) {
        let now = Date().timeIntervalSinceReferenceDate
        suppressSidePaginationUntil = max(suppressSidePaginationUntil, now + duration)
        suppressUnhandledTapUntil = max(suppressUnhandledTapUntil, now + min(duration, 0.5))
        if notifyJS {
            onLookupDismissedForPaginationSuppression?()
        }
    }

    /// The home indicator owns swipes beginning in the bottom safe area. Decide
    /// at touch-down, before UIKit can cancel the app's touches for a system gesture.
    @MainActor
    func lookupDismissalInteractionID(startY: CGFloat, windowBottom: CGFloat, bottomInset: CGFloat) -> UUID? {
        guard startY < windowBottom - max(0, bottomInset),
              hasActiveLookupForInteraction, !shouldPassThroughForWebTextSelection else { return nil }
        // Freeze the destination before a queued coast step can change the
        // generation between the next finger-down and the accepted tap.
        selectionDragDelegate?.stopSelectionMomentum()
        return captureActiveLookupInteractionID()
    }

    // A drag owns the entire touch, even if the user pauses beyond the tap cooldown.
    @MainActor
    func beginLookupDismissalDrag(distance: CGFloat, interactionID: UUID) -> Bool {
        guard distance >= 6, !dismissingLookupDrag,
              hasActiveLookupForInteraction, !shouldPassThroughForWebTextSelection,
              isActiveLookupInteractionCurrent(interactionID) else { return false }
        dismissingLookupDrag = true
        closeActiveLookupFromBlankTap()
        return true
    }

    @MainActor
    func endLookupDismissalDrag() {
        guard dismissingLookupDrag else { return }
        dismissingLookupDrag = false
        suppressPaginationAfterLookupDismissal()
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
        // The recognizer and WebKit can both deliver this tap. Arm before
        // dismissal, which can synchronously clear the active lookup.
        pendingBlankTapDeadline = Date().timeIntervalSinceReferenceDate + 0.5
        closeActiveLookupFromBlankTap()
        return true
    }

    @MainActor
    func handleUnhandledWebTap() -> Bool {
        // A replacement lookup may already be active by the time WebKit
        // reports the tap that dismissed its predecessor.
        let pairedDismissal = Date().timeIntervalSinceReferenceDate < pendingBlankTapDeadline
        pendingBlankTapDeadline = 0
        if pairedDismissal || nativeTouchElementID != nil { return true }
        if hasActiveLookupForInteraction {
            closeActiveLookupFromBlankTap()
            return true
        }
        // A native segment stream can produce several callbacks.
        return shouldSuppressUnhandledTapForNativeLookup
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

    /// Find the nearest ink on either side of a gap or fragment edge in
    /// one pass. Return points just inside the actual fragments so callers
    /// can apply their normal exact-hit, frame and viewport checks.
    public func lookupRailNeighbors(
        at point: CGPoint, vertical: Bool, maximumGap: CGFloat,
        in containerSize: CGSize, coordinateViewWindowOrigin: CGPoint
    ) -> (before: CGPoint?, after: CGPoint?) {
        guard isEnabled, maximumGap.isFinite, maximumGap >= 0 else { return (nil, nil) }
        var before: CGPoint?, after: CGPoint?
        var backward = maximumGap, forward = maximumGap
        func shifted(_ distance: CGFloat) -> CGPoint {
            vertical ? CGPoint(x: point.x, y: point.y + distance)
                     : CGPoint(x: point.x + distance, y: point.y)
        }
        for entry in entries {
            let local = rebasedHitTestPoint(
                point, containerSize: containerSize, coordinateViewWindowMinY: nil,
                coordinateViewWindowOrigin: coordinateViewWindowOrigin,
                targetCoordinateOriginInWindow: entry.target.coordinateOriginInWindow
            ).point
            let along = vertical ? local.y : local.x
            for rect in entry.rects {
                guard vertical ? (local.x >= rect.minX && local.x < rect.maxX)
                               : (local.y >= rect.minY && local.y < rect.maxY) else { continue }
                let end = vertical ? rect.maxY : rect.maxX
                let start = vertical ? rect.minY : rect.minX
                // Some adjoining glyphs overlap by a fraction of a point.
                // Use only the portion extending past the queried edge.
                let left = min(along, end)
                let right = max(along, start)
                if start < left, along - left <= backward {
                    backward = along - left
                    before = shifted(-backward - min(0.125, (left - start) / 2))
                }
                if right < end, right - along <= forward {
                    forward = right - along
                    after = shifted(forward + min(0.125, (end - right) / 2))
                }
            }
        }
        return (before, after)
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

