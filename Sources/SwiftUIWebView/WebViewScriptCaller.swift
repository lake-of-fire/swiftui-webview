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
        let callerID: String
        let generation: Int
        let documentGeneration: UInt64?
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
                } else if isReady {
                    // A replacement can bind before the previous clear publishes.
                    // Recompute document-bound tasks without emitting a false readiness transition.
                    self.objectWillChange.send()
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
struct LocationChangeUserScript {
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
struct ImageChangeUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
(function() {
    var lastURL = null;

    function resolveURL(rawURL) {
        if (!rawURL) return null;
        try {
            return new URL(rawURL, document.baseURI).href;
        } catch (e) {
            return null;
        }
    }

    function postImageURL(rawURL) {
        if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.swiftUIWebViewImageUpdated) {
            return;
        }
        var url = resolveURL(rawURL);
        if (!url || lastURL === url) { return; }
        window.webkit.messageHandlers.swiftUIWebViewImageUpdated.postMessage({
            imageURL: url, url: window.location.href
        });
        lastURL = url;
    }

    new MutationObserver(function() {
        var ogNode = document.querySelector('head meta[property="og:image"]');
        if (ogNode) {
            postImageURL(ogNode.getAttribute('content'));
            return;
        }
        var headerImg = document.querySelector('#reader-header img');
        if (headerImg) {
            postImageURL(headerImg.getAttribute('src'));
        }
    }).observe(document, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeOldValue: false,
        attributeFilter: ['property', 'content', 'src']
    });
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
struct PageIconChangeUserScript {
    let userScript: WebViewUserScript
    
    init() {
        let contents = """
(function () {
    var lastURL = null;

    function resolveURL(url) {
        if (!url) return null;
        try {
            return new URL(url, document.baseURI).href;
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

        if (document.head) {
            new MutationObserver(() => {
                sendFaviconUpdate();
            }).observe(document.head, {
                childList: true,
                subtree: false, // Only need to observe the immediate head children
                attributes: true,
                attributeFilter: ['rel', 'href']
            });
        }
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
struct ReaderBootstrapPingUserScript {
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
struct TextSelectionUserScript {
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

