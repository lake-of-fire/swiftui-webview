import SwiftUI
#if os(iOS)
import UIKit
#endif

public struct EBookMarkReadFaceAppearance: Equatable {
    public static let percentLabelColor = Color.secondary

    public let usesNativeGlassVisibleStyle: Bool
    public let showsCustomDropShadow: Bool
    public let unreadCheckmarkColor: Color

    public static func resolve(
        supportsLiquidGlass: Bool,
        isRead: Bool,
        isPressed: Bool,
        isNavigationHidden: Bool
    ) -> Self {
        let usesMarkedReadAppearance = isRead || isPressed
        let usesNativeGlassVisibleStyle = supportsLiquidGlass
            && !isRead
            && !isNavigationHidden
        let showsCustomDropShadow = !usesMarkedReadAppearance
            && !supportsLiquidGlass
        return Self(
            usesNativeGlassVisibleStyle: usesNativeGlassVisibleStyle,
            showsCustomDropShadow: showsCustomDropShadow,
            unreadCheckmarkColor: isNavigationHidden ? percentLabelColor : .primary
        )
    }
}

/// Normalize renderer samples once. Progress may publish Read before the
/// command reply has established whether the new mark can be undone.
public enum EBookMarkReadState: Equatable, Sendable {
    case unread, marking, undoable, undoing, read

    public init(isRead: Bool, canUnmark: Bool, commandPending: Bool) {
        if commandPending {
            self = isRead && canUnmark ? .undoing : .marking
        } else if isRead {
            self = canUnmark ? .undoable : .read
        } else {
            self = .unread
        }
    }

    public var canUnmark: Bool { self == .undoable || self == .undoing }
    public var isRead: Bool { self == .read || canUnmark }
    public var isPending: Bool { self == .marking || self == .undoing }
    public var acceptsTap: Bool { self == .unread || self == .undoable }
}

#if os(iOS)
@MainActor
public struct EBookMarkReadFace: View {
    public nonisolated static let controlSize: CGFloat = 43
    let state: EBookMarkReadState
    public var isRead: Bool { state.isRead }
    public var canUnmark: Bool { state.canUnmark }
    public let navigationHidden: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(isRead: Bool, canUnmark: Bool = false, navigationHidden: Bool, isCommandPending: Bool = false) {
        self.init(state: EBookMarkReadState(isRead: isRead, canUnmark: canUnmark, commandPending: isCommandPending),
                  navigationHidden: navigationHidden)
    }

    init(state: EBookMarkReadState, navigationHidden: Bool) {
        self.state = state
        self.navigationHidden = navigationHidden
    }

    fileprivate var isCompactRead: Bool {
        state == .read
    }

    var renderedNavigationHidden: Bool {
        // Navigation scales only the unread affordance. Pending and
        // reversible actions must keep the same footprint across a card handoff.
        navigationHidden && state == .unread
    }

    // Pending feedback is visual only. The read bit and Undo eligibility
    // continue to describe the last committed state.
    var showsGreenCheck: Bool { state == .marking || state == .undoable || state == .read }

    var readFillOpacity: Double {
        switch state {
        case .unread: return 0
        case .marking: return 0.90
        case .undoing: return 0.20
        case .undoable, .read: return 1
        }
    }

    public var diameter: CGFloat {
        if isCompactRead { return Self.controlSize - 20 }
        return renderedNavigationHidden ? Self.controlSize - 6 : Self.controlSize
    }

    public var body: some View {
        let appearance = EBookMarkReadFaceAppearance.resolve(
            supportsLiquidGlass: {
                if #available(iOS 26, *) { return true }
                return false
            }(),
            isRead: showsGreenCheck, isPressed: false, isNavigationHidden: renderedNavigationHidden
        )
        let readColor = Color(red: 0.188, green: 0.553, blue: 0.376)
        ZStack {
            if #available(iOS 26, *) {
                Color.clear
                    .glassEffect(.regular, in: Circle())
                    .opacity(showsGreenCheck ? 0 : 1)
            } else {
                Circle()
                    .stroke(
                        Color.white.opacity(!showsGreenCheck && colorScheme == .dark
                            ? (renderedNavigationHidden ? 0.15 : 0.075) : 0),
                        lineWidth: 1
                    )
            }

            Circle().fill(readColor).opacity(readFillOpacity)
            Image(systemName: "checkmark")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(appearance.unreadCheckmarkColor)
                .opacity(showsGreenCheck ? 0 : 1)
            Image(systemName: "checkmark")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .opacity(showsGreenCheck ? 1 : 0)
        }
        .frame(width: Self.controlSize, height: Self.controlSize)
        .shadow(
            color: .black.opacity(appearance.showsCustomDropShadow ? (renderedNavigationHidden ? 0.109 : 0.141) : 0),
            radius: appearance.showsCustomDropShadow ? (renderedNavigationHidden ? 4.6 : 8.8) : 0,
            y: appearance.showsCustomDropShadow ? (renderedNavigationHidden ? 2.55 : 3.3) : 0
        )
        .scaleEffect(diameter / Self.controlSize)
        .frame(width: Self.controlSize, height: Self.controlSize)
    }
}

@MainActor
private struct EBookMarkReadControlHostRoot: View {
    let isRead: Bool
    let canUnmark: Bool
    let navigationHidden: Bool
    let isCommandPending: Bool
    let animatesNavigationTransition: Bool
    let animatesReadTransition: Bool
    let navigationTransitionDuration: Double

    var face: EBookMarkReadFace {
        EBookMarkReadFace(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: navigationHidden,
            isCommandPending: isCommandPending
        )
    }

    // A card handoff replaces the whole face, even when navigation
    // visibility happens to stay the same across the two pages.
    var stateAnimation: Animation? {
        animatesReadTransition ? .easeOut(duration: 0.20) : nil
    }

    var body: some View {
        let control = face
        control
            .animation(stateAnimation, value: control.state)
            .animation(
                animatesNavigationTransition
                    ? .easeOut(duration: navigationTransitionDuration)
                    : nil,
                value: control.renderedNavigationHidden
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
    }
}

@MainActor
public final class EBookMarkReadControlView: UIControl {
    public static let minimumHitDiameter: CGFloat = 44

    private let host: UIHostingController<EBookMarkReadControlHostRoot>
    private var currentRoot: EBookMarkReadControlHostRoot
    private var onTap: (() -> Void)?
    var captureActivation: (@MainActor (TimeInterval) -> (@MainActor () -> Bool)?)?
    private var touchActivation: (@MainActor () -> Bool)?
    private var hasTrackedTouch = false

#if DEBUG
    // UI tests cannot poll AX between adjacent SwiftUI publications. Keep
    // only changes to this mounted control, excluding updates under a card.
    private let recordsFaces = ProcessInfo.processInfo.environment["MANABI_UI_TEST_RECORD_PAGE_FACES"] == "1"
    private var exposedFaces: [String] = []
#endif

    var animatesReadTransitionForTesting: Bool { currentRoot.stateAnimation != nil }

    internal var renderedNavigationHiddenForTesting: Bool {
        currentRoot.face.renderedNavigationHidden
    }

    public override init(frame: CGRect) {
        let initialRoot = EBookMarkReadControlHostRoot(
            isRead: false,
            canUnmark: false,
            navigationHidden: false,
            isCommandPending: false,
            animatesNavigationTransition: false,
            animatesReadTransition: false,
            navigationTransitionDuration: 0.30
        )
        self.currentRoot = initialRoot
        let host = UIHostingController(rootView: initialRoot)
        if #available(iOS 16.4, *) {
            host.safeAreaRegions = []
        }
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.clipsToBounds = false
        self.host = host
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        accessibilityIdentifier = "ReaderEBook.PageRead"
        isAccessibilityElement = true
        accessibilityTraits = [.button]
        addSubview(host.view)
        addTarget(self, action: #selector(clearTouch), for: [.touchCancel, .touchUpOutside])
        addTarget(self, action: #selector(handleTouchUpInside), for: .touchUpInside)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if host.view.frame != bounds {
            host.view.frame = bounds
        }
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return false }
        let radius = max(bounds.width, bounds.height, Self.minimumHitDiameter) * 0.5
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // UIControl.hitTest returns nil when isEnabled == false, which would let
        // taps on a visible busy/non-undoable Mark Read button pass through to
        // WKWebView and toggle navigation chrome. Keep absorbing hits while visible.
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else {
            return nil
        }
        return self
    }

    private var canActivate: Bool {
        isEnabled && isUserInteractionEnabled && !isHidden && alpha > 0.01
    }

    private func captureCurrentActivation(
        startedAt uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (@MainActor () -> Bool)? {
        if let captureActivation { return captureActivation(uptime) }
        guard let onTap else { return nil }
        return {
            onTap()
            return true
        }
    }

    public override func accessibilityActivate() -> Bool {
        guard canActivate else { return false }
        return captureCurrentActivation()?() == true
    }

    public override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        admitTouch(startedAt: touch.timestamp)
    }

    @discardableResult
    func admitTouch(startedAt uptime: TimeInterval) -> Bool {
        hasTrackedTouch = true
        touchActivation = captureCurrentActivation(startedAt: uptime)
        return touchActivation != nil
    }

    @objc private func clearTouch() {
        touchActivation = nil
    }

    @objc private func handleTouchUpInside() {
        // Preserve direct sendActions(for:) for legacy clients. A tracked
        // touch uses only its down-time activation, even after a view update.
        let activation = !hasTrackedTouch && captureActivation == nil ? captureCurrentActivation() : touchActivation
        clearTouch()
        guard canActivate else { return }
        _ = activation?()
    }

    fileprivate func retire() {
        clearTouch()
        captureActivation = nil
        onTap = nil
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    func update(
        isRead: Bool,
        canUnmark: Bool,
        navigationHidden: Bool,
        isCommandPending: Bool,
        animatesNavigationTransition: Bool,
        navigationTransitionDuration: Double,
        isEnabled: Bool,
        absorbsTouches: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        isDarkMode: Bool,
        onTap: @escaping () -> Void
    ) {
        self.onTap = onTap
        if self.isEnabled != isEnabled {
            self.isEnabled = isEnabled
        }
        if isUserInteractionEnabled != absorbsTouches {
            isUserInteractionEnabled = absorbsTouches
        }
        if isAccessibilityElement != absorbsTouches {
            isAccessibilityElement = absorbsTouches
        }
        let targetTraits: UIAccessibilityTraits = isEnabled ? [.button] : [.button, .notEnabled]
        if accessibilityTraits != targetTraits {
            accessibilityTraits = targetTraits
        }
        if self.accessibilityLabel != accessibilityLabel {
            self.accessibilityLabel = accessibilityLabel
        }
        let style: UIUserInterfaceStyle = isDarkMode ? .dark : .light
        if host.overrideUserInterfaceStyle != style {
            host.overrideUserInterfaceStyle = style
        }
        let nextRoot = EBookMarkReadControlHostRoot(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: navigationHidden,
            isCommandPending: isCommandPending,
            animatesNavigationTransition: animatesNavigationTransition,
            // SwiftUI can deliver the new page and uncover the live control
            // in one update. Suppress that edge as well as the covered frames.
            animatesReadTransition: animatesNavigationTransition && currentRoot.animatesNavigationTransition,
            navigationTransitionDuration: navigationTransitionDuration
        )
        if currentRoot.isRead != nextRoot.isRead
            || currentRoot.canUnmark != nextRoot.canUnmark
            || currentRoot.navigationHidden != nextRoot.navigationHidden
            || currentRoot.isCommandPending != nextRoot.isCommandPending
            || currentRoot.animatesNavigationTransition != nextRoot.animatesNavigationTransition
            || currentRoot.navigationTransitionDuration != nextRoot.navigationTransitionDuration {
            currentRoot = nextRoot
            host.rootView = nextRoot
        }
        var value = accessibilityValue
#if DEBUG
        if recordsFaces {
            let face = currentRoot.face
            let sample = absorbsTouches ? "\(face.state)@\(Int(face.diameter))" : "covered"
            if exposedFaces.last != sample {
                if exposedFaces.count == 48 { exposedFaces.removeFirst() }
                exposedFaces.append(sample)
            }
            value += ";faces=" + exposedFaces.joined(separator: ",")
        }
#endif
        if self.accessibilityValue != value {
            self.accessibilityValue = value
        }
    }
}

/// Real UIKit `UIControl` hosting `EBookMarkReadFace` so touches over `WKWebView`
/// hit-test deterministically on iOS 26 Liquid Glass and are recognized as a
/// `UIControl` by window-level bottom safe-area tap probes.
@MainActor
public struct EBookMarkReadControl: UIViewRepresentable {
    public let isRead: Bool
    public let canUnmark: Bool
    public let navigationHidden: Bool
    public let isCommandPending: Bool
    public let animatesNavigationTransition: Bool
    public let navigationTransitionDuration: Double
    public let isEnabled: Bool
    public let absorbsTouches: Bool
    public let accessibilityLabelText: String
    public let accessibilityValueText: String
    private let captureActivation: (@MainActor (TimeInterval) -> (@MainActor () -> Bool)?)?
    public let action: () -> Void

    public init(
        isRead: Bool,
        canUnmark: Bool = false,
        navigationHidden: Bool,
        isCommandPending: Bool = false,
        animatesNavigationTransition: Bool = true,
        navigationTransitionDuration: Double = 0.30,
        isEnabled: Bool,
        absorbsTouches: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        captureActivation: (@MainActor (TimeInterval) -> (@MainActor () -> Bool)?)? = nil,
        action: @escaping () -> Void = {}
    ) {
        self.isRead = isRead
        self.canUnmark = isRead && canUnmark
        self.navigationHidden = navigationHidden
        self.isCommandPending = isCommandPending
        self.animatesNavigationTransition = animatesNavigationTransition
        self.navigationTransitionDuration = navigationTransitionDuration
        self.isEnabled = isEnabled
        self.absorbsTouches = absorbsTouches
        self.accessibilityLabelText = accessibilityLabel
        self.accessibilityValueText = accessibilityValue
        self.captureActivation = captureActivation
        self.action = action
    }

    public func makeUIView(context: Context) -> EBookMarkReadControlView {
        let control = EBookMarkReadControlView(
            frame: CGRect(x: 0, y: 0, width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
        )
        updateUIView(control, context: context)
        return control
    }

    public func updateUIView(_ uiView: EBookMarkReadControlView, context: Context) {
        uiView.captureActivation = captureActivation
        uiView.update(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: navigationHidden,
            isCommandPending: isCommandPending,
            animatesNavigationTransition: animatesNavigationTransition,
            navigationTransitionDuration: navigationTransitionDuration,
            isEnabled: isEnabled,
            absorbsTouches: absorbsTouches,
            accessibilityLabel: accessibilityLabelText,
            accessibilityValue: accessibilityValueText,
            isDarkMode: context.environment.colorScheme == .dark,
            onTap: action
        )
    }

    public static func dismantleUIView(_ uiView: EBookMarkReadControlView, coordinator: ()) {
        uiView.retire()
    }

    @available(iOS 16.0, *)
    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: EBookMarkReadControlView,
        context: Context
    ) -> CGSize? {
        CGSize(width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
    }
}

// A slide sheet positions its control in physical coordinates. Keep the
// hosting root edge-to-edge on iOS 15/16.0–16.3 as well, where the controller
// cannot opt out of receiving the window's safe area.
@MainActor
struct SlideMarkReadRoot: View {
    let face: EBookMarkReadFace

    var body: some View {
        face.frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
    }
}
#endif
