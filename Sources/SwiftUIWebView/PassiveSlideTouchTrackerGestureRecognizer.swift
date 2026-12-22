#if os(iOS)
import CoreFoundation
import QuartzCore
import UIKit
import WebKit

@MainActor
final class PassiveSlideTouchTrackerGestureRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    struct RawSample {
        let x: CGFloat
        let timeMs: Double
    }

    struct EndedTouchSnapshot {
        let startX: CGFloat
        let endX: CGFloat
        let startY: CGFloat
        let endY: CGFloat
        let maxAbsDeltaX: CGFloat
        let maxAbsDeltaY: CGFloat
        let startUptime: CFTimeInterval
        let startEpochMs: Double
        let recordedAtUptime: CFTimeInterval
        let endTimeMs: Double
        let samples: [RawSample]
        let cancelled: Bool
        let rejectedAsVerticalOrDelayed: Bool
        let horizontalClaimDirection: Int?
        var hadTouchTargetResolution: Bool
        var eligibleTargetEpochMs: Double?
        var consumedForBegin: Bool = false
        var touchTargetInvalidated: Bool = false
    }

    static let maxTouchClaimDelaySeconds: CFTimeInterval = 0.45
    static let touchTargetEarlyEpochToleranceMs: Double = 20
    static let touchTargetEpochToleranceMs: Double = 80
    static let lateTouchTargetWindowSeconds: CFTimeInterval = 0.35

    private var trackedTouchID: ObjectIdentifier?
#if DEBUG
    // Bind vertical samples to the accepted contact. A later gesture must
    // never steer the outgoing turn while its spring is still settling.
    weak var curlTarget: EBookCurlSurface?
#endif
    private var suppressUntilAllTouchesEnd = false
    private(set) var startX: CGFloat = 0
    private(set) var latestX: CGFloat = 0
    private(set) var startY: CGFloat = 0
    private(set) var latestY: CGFloat = 0
    private(set) var maxAbsDeltaX: CGFloat = 0
    private(set) var maxAbsDeltaY: CGFloat = 0
    private(set) var startTimeMs: Double = 0
    private(set) var touchStartUptime: CFTimeInterval = 0
    private(set) var touchStartEpochMs: Double = 0
    private(set) var touchRejectedAsVerticalOrDelayed = false
    private var horizontalClaimDirection: Int?
    private struct TouchTarget {
        let startEpochMs: Double
        let allowLeft: Bool
        let allowRight: Bool
    }

    private var touchTarget: TouchTarget?
    private var touchTargetInvalidated = false
    private(set) var activeTouchMissedShiftedSublayer = false
    private(set) var samples: [RawSample] = []
    private(set) var lastEndedTouch: EndedTouchSnapshot?

    var hasActiveTouch: Bool { trackedTouchID != nil }

    // The recognizer lives on the shared container, but only the WebView's
    // sublayers move. Resolve the current surface for each new contact.
    var webContentView: (@MainActor () -> WKWebView?)?
    var onTouchesBegan: (@MainActor () -> Void)?
    var onTouchMoved: (@MainActor (_ x: CGFloat, _ timeMs: Double) -> Void)?
    var onTouchEnded: (@MainActor (_ x: CGFloat, _ timeMs: Double, _ cancelled: Bool) -> Void)?
    var onMultiTouch: (@MainActor () -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    private func recordSample(x: CGFloat, timeMs: Double) {
        samples.append(RawSample(x: x, timeMs: timeMs))
        let cutoff = timeMs - EBookSlideGeometry.flickSampleWindowMs
        while samples.count > 2, samples[0].timeMs < cutoff {
            samples.removeFirst()
        }
    }

    // UIKit can reset (and discard a tap or consumed flick) before WebKit
    // delivers its target. Keep start identities separate from replayable data.
    private struct ContactStart {
        let epochMs: Double
        let x: CGFloat
        let y: CGFloat
        var reportedEpochMs: Double?

        @MainActor
        func matches(_ epoch: Double, x: Double, y: Double) -> Bool {
            guard epochMs > 0, abs(x - Double(self.x)) <= 8, abs(y - Double(self.y)) <= 8 else { return false }
            // Revocations and duplicates carry exactly the original DOM timestamp.
            if let reportedEpochMs { return epoch == reportedEpochMs }
            let delta = epoch - epochMs
            return delta >= -PassiveSlideTouchTrackerGestureRecognizer.touchTargetEarlyEpochToleranceMs
                && delta <= PassiveSlideTouchTrackerGestureRecognizer.touchTargetEpochToleranceMs
        }
    }
    // Only the newest contact and the last ended flick are actionable.
    // Older starts can still make a delayed target ambiguous.
    private var contactStarts: [ContactStart] = []

    private enum TargetContact { case active(Int), ended(Int) }

    private func targetContact(startEpochMs: Double, x: Double, y: Double) -> TargetContact? {
        var match: Int?
        for index in contactStarts.indices where contactStarts[index].matches(startEpochMs, x: x, y: y) {
            guard match == nil else { return nil }
            match = index
        }
        guard let match else { return nil }
        if match == contactStarts.count - 1 { return hasActiveTouch ? .active(match) : .ended(match) }
        guard match == contactStarts.count - 2, hasActiveTouch,
              touchTarget == nil, !touchTargetInvalidated else { return nil }
        return .ended(match)
    }

    // WebKit and UIKit report the same touch through independent event queues.
    // Match the physical start rather than the time the script message arrived.
    func updateTouchTarget(startEpochMs: Double, x: Double, y: Double, allowLeft: Bool, allowRight: Bool) -> Bool {
        guard !touchTargetInvalidated,
              case let .active(index)? = targetContact(startEpochMs: startEpochMs, x: x, y: y) else { return false }
        contactStarts[index].reportedEpochMs = startEpochMs
        guard allowLeft || allowRight else {
            if touchTarget == nil || touchTarget?.startEpochMs == startEpochMs { invalidateTouchTarget() }
            return false
        }
        guard touchTarget == nil else { return false }
        touchTarget = TouchTarget(startEpochMs: startEpochMs, allowLeft: allowLeft, allowRight: allowRight)
        return true
    }

    // Fast flicks can finish in UIKit before WebKit's async pointerdown
    // touchTarget script message arrives. Match the just-ended touch at most
    // once within a tight recency window while preserving every spatial,
    // direction-latch, and epoch guard.
    func matchEndedTouchTarget(
        startEpochMs: Double,
        x: Double,
        y: Double,
        allowLeft: Bool,
        allowRight: Bool,
        nowUptime: CFTimeInterval = CACurrentMediaTime()
    ) -> EndedTouchSnapshot? {
        guard case let .ended(index)? = targetContact(startEpochMs: startEpochMs, x: x, y: y),
              let snapshot = lastEndedTouch,
              snapshot.startEpochMs == contactStarts[index].epochMs,
              !snapshot.cancelled,
              !snapshot.rejectedAsVerticalOrDelayed,
              !snapshot.consumedForBegin,
              !snapshot.hadTouchTargetResolution,
              !snapshot.touchTargetInvalidated,
              nowUptime - snapshot.recordedAtUptime <= Self.lateTouchTargetWindowSeconds else { return nil }
        contactStarts[index].reportedEpochMs = startEpochMs
        guard allowLeft || allowRight else {
            lastEndedTouch?.touchTargetInvalidated = true
            return nil
        }
        let dx = snapshot.endX - snapshot.startX
        guard abs(dx) >= 12, abs(dx) > abs(snapshot.endY - snapshot.startY),
              snapshot.horizontalClaimDirection == (dx < 0 ? -1 : 1) else {
            lastEndedTouch?.hadTouchTargetResolution = true
            return nil
        }
        guard dx < 0 ? allowLeft : allowRight else {
            lastEndedTouch?.touchTargetInvalidated = true
            return nil
        }
        lastEndedTouch?.hadTouchTargetResolution = true
        lastEndedTouch?.eligibleTargetEpochMs = startEpochMs
        return snapshot
    }

    func invalidateTouchTarget() {
        touchTarget = nil
        touchTargetInvalidated = true
        activeTouchMissedShiftedSublayer = false
        lastEndedTouch?.touchTargetInvalidated = true
    }

    // While a live-underneath forward slide shifts WebKit's sublayers via
    // `layer.sublayerTransform`, a finger touching the exposed edge strip misses
    // WKContentView hit-testing so WebKit never emits `pointerdown`. Authorize
    // that off-sublayer contact for chained slide drags while preserving all
    // horizontal-latch, multi-touch, lookup, and selection guards.
    func authorizeOffscreenShiftedSublayerTouchForChaining() {
        guard hasActiveTouch, activeTouchMissedShiftedSublayer,
              !touchTargetInvalidated, touchTarget == nil,
              touchStartEpochMs > 0 else { return }
        if !contactStarts.isEmpty {
            contactStarts[contactStarts.count - 1].reportedEpochMs = touchStartEpochMs
        }
        touchTarget = TouchTarget(
            startEpochMs: touchStartEpochMs,
            allowLeft: true,
            allowRight: true
        )
    }

    func eligibleTouchStartEpochMs(for dx: CGFloat) -> Double? {
        // A horizontal start can drift into a scroll while WebKit resolves
        // the target. Check direction again only when claiming the contact.
        guard let touchTarget, abs(dx) > abs(latestY - startY), !touchRejectedAsVerticalOrDelayed,
              horizontalClaimDirection == (dx < 0 ? -1 : 1),
              dx < 0 ? touchTarget.allowLeft : touchTarget.allowRight else { return nil }
        return touchTarget.startEpochMs
    }

    internal func evaluateHorizontalClaimLatch(dx: CGFloat, dy: CGFloat, nowUptime: CFTimeInterval) {
        guard !touchRejectedAsVerticalOrDelayed, horizontalClaimDirection == nil else { return }
        let elapsed = nowUptime - touchStartUptime
        if elapsed > Self.maxTouchClaimDelaySeconds {
            touchRejectedAsVerticalOrDelayed = true
            return
        }
        guard hypot(dx, dy) >= EBookSlideGeometry.horizontalDragClaimThreshold else { return }
        if abs(dy) >= abs(dx) {
            touchRejectedAsVerticalOrDelayed = true
        } else {
            horizontalClaimDirection = dx < 0 ? -1 : 1
        }
    }

    private func beginTrackedTouch(
        id: ObjectIdentifier,
        x: CGFloat,
        y: CGFloat,
        domX: CGFloat? = nil,
        domY: CGFloat? = nil,
        missedShiftedSublayer: Bool = false,
        timeMs: Double,
        startUptime: CFTimeInterval,
        startEpochMs: Double
    ) {
        trackedTouchID = id
#if DEBUG
        curlTarget = nil
#endif
        startX = x
        latestX = x
        startY = y
        latestY = y
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
        startTimeMs = timeMs
        touchStartUptime = startUptime
        touchStartEpochMs = startEpochMs
        touchRejectedAsVerticalOrDelayed = false
        horizontalClaimDirection = nil
        touchTarget = nil
        touchTargetInvalidated = false
        activeTouchMissedShiftedSublayer = missedShiftedSublayer
        // Two ±80 ms windows can overlap across several rapid contacts.
        // Keep identities that could match either actionable contact.
        if let previous = contactStarts.last {
            let span = 2 * Self.touchTargetEpochToleranceMs
            contactStarts.removeAll {
                abs($0.epochMs - previous.epochMs) > span && abs($0.epochMs - startEpochMs) > span
            }
        }
        contactStarts.append(ContactStart(epochMs: startEpochMs, x: domX ?? x, y: domY ?? y))
        samples = [RawSample(x: x, timeMs: timeMs)]
        onTouchesBegan?()
    }

    private func updateTrackedTouch(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval
    ) {
        latestX = x
        latestY = y
        maxAbsDeltaX = max(maxAbsDeltaX, abs(x - startX))
        maxAbsDeltaY = max(maxAbsDeltaY, abs(y - startY))
        evaluateHorizontalClaimLatch(dx: x - startX, dy: y - startY, nowUptime: nowUptime)
        recordSample(x: x, timeMs: timeMs)
#if DEBUG
        curlTarget?.currentY = y
#endif
        onTouchMoved?(x, timeMs)
    }

    private func finishTrackedTouch(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval,
        cancelled: Bool
    ) {
        defer {
            touchStartUptime = 0
            touchStartEpochMs = 0
            touchRejectedAsVerticalOrDelayed = false
            horizontalClaimDirection = nil
            touchTarget = nil
            touchTargetInvalidated = true
            activeTouchMissedShiftedSublayer = false
        }
        latestX = x
        latestY = y
        maxAbsDeltaX = max(maxAbsDeltaX, abs(x - startX))
        maxAbsDeltaY = max(maxAbsDeltaY, abs(y - startY))
        evaluateHorizontalClaimLatch(dx: x - startX, dy: y - startY, nowUptime: nowUptime)
        if let last = samples.last, abs(x - last.x) > 1.5 {
            recordSample(x: x, timeMs: timeMs)
        }
        lastEndedTouch = EndedTouchSnapshot(
            startX: startX,
            endX: x,
            startY: startY,
            endY: y,
            maxAbsDeltaX: maxAbsDeltaX,
            maxAbsDeltaY: maxAbsDeltaY,
            startUptime: touchStartUptime,
            startEpochMs: touchStartEpochMs,
            recordedAtUptime: CACurrentMediaTime(),
            endTimeMs: timeMs,
            samples: samples,
            cancelled: cancelled,
            rejectedAsVerticalOrDelayed: touchRejectedAsVerticalOrDelayed,
            horizontalClaimDirection: horizontalClaimDirection,
            hadTouchTargetResolution: touchTarget != nil || touchTargetInvalidated,
            eligibleTargetEpochMs: eligibleTouchStartEpochMs(for: x - startX),
            touchTargetInvalidated: cancelled || touchTargetInvalidated
        )
        trackedTouchID = nil
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
#if DEBUG
        curlTarget?.currentY = y
        curlTarget = nil
#endif
        onTouchEnded?(x, timeMs, cancelled)
    }

    private func domContactGeometry(
        for location: CGPoint,
        in view: UIView
    ) -> (domX: CGFloat, domY: CGFloat, missedShiftedSublayer: Bool) {
        let webView = webContentView?()
        let surface: UIView = webView ?? view
        let point = surface.convert(location, from: view)
        let offsetX = surface.layer.sublayerTransform.m41
        let offsetY = surface.layer.sublayerTransform.m42
        let hasSublayerShift = abs(offsetX) > 0.5 || abs(offsetY) > 0.5
        let domX = point.x - offsetX
        let domY = point.y - offsetY
        let missed = hasSublayerShift && surface.bounds.contains(point)
            && !surface.bounds.contains(CGPoint(x: domX, y: domY))
        // WebKit reports the touch in the page viewport. The fixed EPUB
        // shell sits at the scroll view's inset content origin. Capture it
        // at finger-down, before a chrome change or a peek can move it.
        // Keep hit testing and the physical drag samples in view points.
        let origin = webView?.scrollView.contentOffset ?? .zero
        return (domX + origin.x, domY + origin.y, missed)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let activeCount = event.allTouches?.filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        }.count ?? touches.count
        if activeCount > 1 {
            trackedTouchID = nil
            suppressUntilAllTouchesEnd = true
            maxAbsDeltaX = 0
            maxAbsDeltaY = 0
            touchStartUptime = 0
            touchStartEpochMs = 0
            touchRejectedAsVerticalOrDelayed = false
            horizontalClaimDirection = nil
            invalidateTouchTarget()
            lastEndedTouch = nil
            samples.removeAll()
            onMultiTouch?()
            return
        }
        if activeCount == 1 && touches.count == 1 {
            suppressUntilAllTouchesEnd = false
        }
        guard !suppressUntilAllTouchesEnd, trackedTouchID == nil, let touch = touches.first, let view else { return }
        let location = touch.location(in: view)
        let domGeometry = domContactGeometry(for: location, in: view)
        beginTrackedTouch(
            id: ObjectIdentifier(touch),
            x: location.x,
            y: location.y,
            domX: domGeometry.domX,
            domY: domGeometry.domY,
            missedShiftedSublayer: domGeometry.missedShiftedSublayer,
            timeMs: touch.timestamp * 1000.0,
            startUptime: touch.timestamp,
            startEpochMs: Date().timeIntervalSince1970 * 1000.0
                + (touch.timestamp - CACurrentMediaTime()) * 1000.0
        )
    }

    private func adoptSingleRemainingTouchIfNeeded(from event: UIEvent) {
        let remaining = event.allTouches?.filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        } ?? []
        if remaining.isEmpty {
            suppressUntilAllTouchesEnd = false
            return
        }
        guard !suppressUntilAllTouchesEnd, trackedTouchID == nil, let view else { return }
        guard remaining.count == 1, let touch = remaining.first else { return }
        let location = touch.location(in: view)
        let domGeometry = domContactGeometry(for: location, in: view)
        beginTrackedTouch(
            id: ObjectIdentifier(touch),
            x: location.x,
            y: location.y,
            domX: domGeometry.domX,
            domY: domGeometry.domY,
            missedShiftedSublayer: domGeometry.missedShiftedSublayer,
            timeMs: touch.timestamp * 1000.0,
            startUptime: touch.timestamp,
            startEpochMs: 0
        )
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if trackedTouchID == nil {
            adoptSingleRemainingTouchIfNeeded(from: event)
        }
        guard let trackedTouchID, let view,
              let touch = touches.first(where: { ObjectIdentifier($0) == trackedTouchID }) else { return }
        let location = touch.location(in: view)
        updateTrackedTouch(
            x: location.x,
            y: location.y,
            timeMs: event.timestamp * 1000.0,
            nowUptime: event.timestamp
        )
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finishTouch(touches, event: event, cancelled: false)
        adoptSingleRemainingTouchIfNeeded(from: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finishTouch(touches, event: event, cancelled: true)
        adoptSingleRemainingTouchIfNeeded(from: event)
    }

    override func reset() {
        super.reset()
        let hadActiveTouch = trackedTouchID != nil
        let lastX = latestX
        trackedTouchID = nil
        suppressUntilAllTouchesEnd = false
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
        touchStartUptime = 0
        touchStartEpochMs = 0
        touchRejectedAsVerticalOrDelayed = false
        horizontalClaimDirection = nil
        // UIKit resets a passive recognizer after touchesEnded, often before WebKit
        // delivers pointerdown. Keep only an unresolved flick for the bounded,
        // one-shot target match. An interrupted touch must never be replayed.
        touchTarget = nil
        touchTargetInvalidated = true
        activeTouchMissedShiftedSublayer = false
        if hadActiveTouch || lastEndedTouch?.horizontalClaimDirection == nil
            || lastEndedTouch?.touchTargetInvalidated == true
            || (lastEndedTouch?.consumedForBegin == true && lastEndedTouch?.hadTouchTargetResolution == true) {
            lastEndedTouch = nil
        }
        samples.removeAll()
        if hadActiveTouch {
            onTouchEnded?(lastX, CACurrentMediaTime() * 1000.0, true)
        }
    }

    private func finishTouch(_ touches: Set<UITouch>, event: UIEvent, cancelled: Bool) {
        guard let trackedTouchID,
              let touch = touches.first(where: { ObjectIdentifier($0) == trackedTouchID }) else { return }
        let timeMs = event.timestamp * 1000.0
        guard let view else {
            self.trackedTouchID = nil
            self.maxAbsDeltaX = 0
            self.maxAbsDeltaY = 0
            self.touchStartUptime = 0
            self.touchStartEpochMs = 0
            self.touchRejectedAsVerticalOrDelayed = false
            self.horizontalClaimDirection = nil
            invalidateTouchTarget()
            onTouchEnded?(latestX, timeMs, true)
            return
        }
        let location = touch.location(in: view)
        finishTrackedTouch(
            x: location.x,
            y: location.y,
            timeMs: timeMs,
            nowUptime: event.timestamp,
            cancelled: cancelled
        )
    }

#if DEBUG
    internal func beginSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        startUptime: CFTimeInterval = CACurrentMediaTime(),
        startEpochMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) {
        suppressUntilAllTouchesEnd = false
        let domGeometry = view.map { domContactGeometry(for: CGPoint(x: x, y: y), in: $0) }
        beginTrackedTouch(
            id: ObjectIdentifier(self),
            x: x,
            y: y,
            domX: domGeometry?.domX,
            domY: domGeometry?.domY,
            missedShiftedSublayer: domGeometry?.missedShiftedSublayer ?? false,
            timeMs: timeMs,
            startUptime: startUptime,
            startEpochMs: startEpochMs
        )
    }

    internal func moveSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval = CACurrentMediaTime()
    ) {
        guard trackedTouchID != nil else { return }
        updateTrackedTouch(x: x, y: y, timeMs: timeMs, nowUptime: nowUptime)
    }

    internal func endSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval = CACurrentMediaTime(),
        cancelled: Bool = false
    ) {
        guard trackedTouchID != nil else { return }
        finishTrackedTouch(
            x: x,
            y: y,
            timeMs: timeMs,
            nowUptime: nowUptime,
            cancelled: cancelled
        )
    }
#endif

    func recentEndedTouch(
        withinMs maxAgeMs: Double = 250,
        minimumHorizontalTravel: CGFloat = 4.0,
        includeConsumed: Bool = false
    ) -> EndedTouchSnapshot? {
        guard !hasActiveTouch, let snapshot = lastEndedTouch,
              !snapshot.cancelled,
              !snapshot.rejectedAsVerticalOrDelayed,
              !snapshot.touchTargetInvalidated,
              (includeConsumed || !snapshot.consumedForBegin),
              snapshot.maxAbsDeltaX >= minimumHorizontalTravel else { return nil }
        let nowMs = CACurrentMediaTime() * 1000.0
        guard abs(nowMs - snapshot.endTimeMs) <= maxAgeMs else { return nil }
        return snapshot
    }

    func consumeEndedTouch() {
        lastEndedTouch?.consumedForBegin = true
    }

    func clearEndedTouch() {
        contactStarts.removeAll()
        lastEndedTouch = nil
    }
}
#endif
