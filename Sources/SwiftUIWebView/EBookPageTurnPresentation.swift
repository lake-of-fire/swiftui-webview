import WebKit
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

public enum EBookPageTurnStyle: String {
    case instant, slide
    public static let storageKey = "ebookPageTurnStyle"

    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .slide
    }
}

/// UIKit delivers some taps after a slide has already settled. Compare
/// the original touch timestamp so a fresh tap needs no cooldown.
struct EBookPageTurnTouchGate {
    private var active = false
    private var settledAt: TimeInterval?

    mutating func begin() { active = true }

    mutating func end(at uptime: TimeInterval) {
        guard active else { return }
        active = false
        settledAt = uptime
    }

    func allows(startedAt uptime: TimeInterval) -> Bool {
        !active && uptime.isFinite && (settledAt.map { uptime > $0 } ?? true)
    }
}

/// Foliate commits on release. Until then the real destination is unavailable.
/// Apply parallax only to the committed view, without changing its model layer.
enum EBookPageTurnMotion {
    static func incomingTranslation(offset: CGFloat, target: CGFloat, width: CGFloat) -> CGFloat {
        (offset - target) * width * 0.35
    }

    static func translation(from: CGFloat, to: CGFloat, duration: TimeInterval) -> CABasicAnimation {
        let motion = CABasicAnimation(keyPath: "transform.translation.x")
        motion.fromValue = from
        motion.toValue = to
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, 1, 2.0 / 3, 1)
        return motion
    }
}

@MainActor
struct EBookPageTurnSurface {
    private weak var window: NSObject?
    let size: CGSize

    init?(_ view: WKWebView) {
        guard let window = view.window else { return nil }
        self.window = window
        size = view.bounds.size
    }

    func matches(_ view: WKWebView) -> Bool {
        guard let window else { return false }
        return view.window === window && view.bounds.size == size
    }
}

/// One outgoing sheet, scoped to the presenting WebView's committed document.
/// The live destination stays in WebKit. This layer cannot navigate, intercept
/// hits, capture other windows or publish preview progress and lookup targets.
@MainActor
final class EBookPageTurnPresentation: NSObject {
    private(set) var touchGate = EBookPageTurnTouchGate()

    @objc private func applicationHidden(_ notification: Notification) {
        // Foliate owns the navigation. Discard only the outgoing raster,
        // including any capture that might complete after foregrounding.
        retire()
    }

    @MainActor
    private final class Turn {
        let id: String
        let surface: EBookPageTurnSurface
        var size: CGSize { surface.size }
        let grabY: CGFloat
        var y: CGFloat
        var displacement: CGFloat = 0
        var released = false
        var settling = false
#if os(iOS)
        weak var incomingLayer: CALayer?
        let incomingKey = "manabi.ebook.incoming." + UUID().uuidString
#endif
        let clip = CALayer()
        let paper = CALayer()
        let sheet = CALayer()
#if DEBUG && os(iOS)
        var curl: EBookCurlSurface?
#endif
        init(id: String, surface: EBookPageTurnSurface, y: CGFloat) {
            self.id = id
            self.surface = surface
            grabY = y
            self.y = y
        }
    }

    private weak var host: WKWebView?
    private var active: Turn?
    private var deadline: Task<Void, Never>?
    private var animation: Task<Void, Never>?

    func retireIfSurfaceChanged(in view: WKWebView) {
        guard let active, host === view, !active.surface.matches(view) else { return }
        retire()
    }

    func retire() {
        if active != nil {
            NotificationCenter.default.removeObserver(self)
            touchGate.end(at: ProcessInfo.processInfo.systemUptime)
        }
        deadline?.cancel()
        deadline = nil
        animation?.cancel()
        animation = nil
#if os(iOS)
        if let turn = active { turn.incomingLayer?.removeAnimation(forKey: turn.incomingKey) }
#endif
        active?.clip.removeFromSuperlayer()
        active = nil
        host = nil
    }

    func receive(_ body: [String: Any], in view: WKWebView) {
        guard let phase = body["phase"] as? String,
              let id = body["id"] as? String, !id.isEmpty, id.utf8.count <= 64,
              let x = body["displacement"] as? Double, x.isFinite,
              let y = body["y"] as? Double, y.isFinite else { return }
        let fingerY = CGFloat(max(0, min(1, y))) * view.bounds.height
        if phase == "begin" {
            retire()
            guard EBookPageTurnStyle.current() == .slide, let surface = EBookPageTurnSurface(view),
                  view.bounds.width > 1, view.bounds.height > 1 else { return }
#if os(iOS)
            guard !UIAccessibility.isReduceMotionEnabled,
                  view.window?.windowScene?.activationState != .background else { return }
#else
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  !NSApplication.shared.isHidden, view.window?.isMiniaturized == false else { return }
#endif
            let turn = Turn(id: id, surface: surface, y: fingerY)
            host = view
            active = turn
            touchGate.begin()
#if os(iOS)
            if let scene = view.window?.windowScene {
                NotificationCenter.default.addObserver(self, selector: #selector(applicationHidden(_:)),
                    name: UIScene.didEnterBackgroundNotification, object: scene)
            } else {
                NotificationCenter.default.addObserver(self, selector: #selector(applicationHidden(_:)),
                    name: UIApplication.didEnterBackgroundNotification, object: nil)
            }
#else
            NotificationCenter.default.addObserver(self, selector: #selector(applicationHidden(_:)),
                name: NSApplication.didHideNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(applicationHidden(_:)),
                name: NSWindow.didMiniaturizeNotification, object: view.window)
#endif
            expire(turn)
            capture(turn, in: view)
            return
        }
        guard let turn = active, host === view, turn.id == id else { return }
        if phase == "retire" || !turn.surface.matches(view) {
            retire()
            return
        }
        guard !turn.settling else { return }
        switch phase {
        case "drag", "release":
            guard !turn.released else { return }
            turn.released = phase == "release"
            turn.y = fingerY
            turn.displacement = CGFloat(max(-1, min(1, x)))
            draw(turn, offset: turn.displacement)
            if turn.released { expire(turn) }
        case "commit" where turn.released:
            settle(turn, commit: true)
        case "cancel":
            settle(turn, commit: false)
        default: break
        }
    }

    private func expire(_ turn: Turn) {
        deadline?.cancel()
        let limit: UInt64 = turn.released ? 1_500_000_000 : 10_000_000_000
        deadline = Task { @MainActor [weak self, weak turn] in
            try? await Task.sleep(nanoseconds: limit)
            guard !Task.isCancelled, let self, let turn, self.active === turn else { return }
            self.retire()
        }
    }

    private func capture(_ turn: Turn, in view: WKWebView) {
        let config = WKSnapshotConfiguration()
        config.rect = view.bounds
        config.afterScreenUpdates = false
        // Never retain an unbounded desktop raster for a transient animation.
        let scale = min(1, 1440 / max(view.bounds.width, view.bounds.height))
        config.snapshotWidth = NSNumber(value: Double(view.bounds.width * scale))
        view.takeSnapshot(with: config) { [weak self, weak view, weak turn] image, _ in
            guard let self, let turn, self.active === turn, !turn.settling,
                  let view, self.host === view, turn.surface.matches(view), let image else { return }
#if os(iOS)
            let parent = view.layer
            let paperColor = view.underPageBackgroundColor ?? UIColor.systemBackground
            guard let pixels = image.cgImage else { return }
#else
            guard let parent = view.layer,
                  let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let paperColor = view.underPageBackgroundColor ?? NSColor.textBackgroundColor
#endif
            let bounds = CGRect(origin: .zero, size: turn.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            turn.clip.frame = view.bounds
            turn.clip.masksToBounds = true
            turn.paper.frame = bounds
            turn.paper.backgroundColor = paperColor.cgColor
            turn.clip.addSublayer(turn.paper)
            turn.sheet.frame = bounds
            turn.sheet.backgroundColor = paperColor.cgColor
            turn.sheet.contents = pixels
            turn.sheet.shadowOpacity = 0.28
            turn.sheet.shadowRadius = 10
            turn.sheet.shadowPath = CGPath(rect: bounds, transform: nil)
            turn.clip.addSublayer(turn.sheet)
#if DEBUG && os(iOS)
            if EBookPageCurlPreference.isEnabled,
               !UIAccessibility.isReduceMotionEnabled,
               let paper = paperColor.manabiResolvedOpaqueSlideRGBA(traitCollection: view.traitCollection),
               let renderer = CurlRenderer(),
               let curl = EBookCurlSurface(bounds: bounds, renderer: renderer, image: image,
                                           paper: paper, startY: turn.grabY) {
                turn.curl = curl
                turn.clip.addSublayer(curl.layer)
            }
#endif
            parent.addSublayer(turn.clip)
            self.draw(turn, offset: turn.displacement)
        }
    }

    private func draw(_ turn: Turn, offset: CGFloat) {
        guard turn.clip.superlayer != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
#if DEBUG && os(iOS)
        if let curl = turn.curl {
            curl.currentY = turn.y
            if curl.draw(amount: Double(abs(offset)), rtl: offset > 0) {
                turn.sheet.isHidden = true
                return
            }
            curl.layer.removeFromSuperlayer()
            turn.curl = nil
            turn.sheet.isHidden = false
        }
#endif
        turn.sheet.setAffineTransform(CGAffineTransform(translationX: offset * turn.size.width, y: 0))
    }

    private func settle(_ turn: Turn, commit: Bool) {
        // A late capture might already show the destination. Never install
        // it above a finished turn, even when the next turn uses the same URL.
        guard turn.clip.superlayer != nil else { retire(); return }
        turn.settling = true
        if commit { turn.paper.removeFromSuperlayer() }
        let origin = turn.displacement
        let target: CGFloat = commit ? (origin < 0 ? -1 : 1) : 0
        let duration = 0.10 + 0.16 * Double(abs(target - origin))
#if os(iOS)
        if commit, !turn.sheet.isHidden, let incoming = host?.scrollView.layer {
            // Run both layers on the same compositor clock. The scroll view
            // is a sibling of the clip, so the two motions do not compound.
            let width = turn.size.width
            let arrival = EBookPageTurnMotion.translation(
                from: EBookPageTurnMotion.incomingTranslation(offset: origin, target: target, width: width),
                to: 0, duration: duration)
            arrival.isAdditive = true
            let departure = EBookPageTurnMotion.translation(
                from: origin * width, to: target * width, duration: duration)
            turn.incomingLayer = incoming
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self, weak turn] in
                Task { @MainActor in
                    guard let self, let turn, self.active === turn else { return }
                    self.retire()
                }
            }
            turn.sheet.setAffineTransform(CGAffineTransform(translationX: target * width, y: 0))
            turn.sheet.add(departure, forKey: "manabi.ebook.departure")
            incoming.add(arrival, forKey: turn.incomingKey)
            CATransaction.commit()
            return
        }
#endif
        let start = CACurrentMediaTime()
        animation = Task { @MainActor [weak self, weak turn] in
            while !Task.isCancelled {
                guard let self, let turn, self.active === turn else { return }
                guard let host = self.host, turn.surface.matches(host) else {
                    self.retire()
                    return
                }
                let t = min(1, (CACurrentMediaTime() - start) / duration)
                let remaining = CGFloat((1 - t) * (1 - t) * (1 - t))
                self.draw(turn, offset: target + (origin - target) * remaining)
                if t >= 1 { self.retire(); return }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
    }
}
