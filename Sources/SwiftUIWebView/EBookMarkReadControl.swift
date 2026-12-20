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

#if os(iOS)
@MainActor
public struct EBookMarkReadFace: View {
    public nonisolated static let controlSize: CGFloat = 43
    public let isRead: Bool
    public let canUnmark: Bool
    public let navigationHidden: Bool
    @Environment(\.colorScheme) private var colorScheme

    let isCommandPending: Bool

    public init(isRead: Bool, canUnmark: Bool = false, navigationHidden: Bool, isCommandPending: Bool = false) {
        self.isCommandPending = isCommandPending
        self.isRead = isRead
        self.canUnmark = isRead && canUnmark
        self.navigationHidden = navigationHidden
    }

    public var diameter: CGFloat {
        // A native progress update may paint Read before the Mark reply
        // confirms Undo. Keep the size without granting the action early.
        if isRead { return canUnmark || isCommandPending ? Self.controlSize : Self.controlSize - 20 }
        return navigationHidden ? Self.controlSize - 6 : Self.controlSize
    }

    public var body: some View {
        let appearance = EBookMarkReadFaceAppearance.resolve(
            supportsLiquidGlass: {
                if #available(iOS 26, *) { return true }
                return false
            }(),
            isRead: isRead, isPressed: false, isNavigationHidden: navigationHidden
        )
        let icon = Image(systemName: "checkmark")
            .font(.system(size: 21, weight: isRead ? .semibold : .medium))
            .foregroundStyle(isRead ? Color.white : appearance.unreadCheckmarkColor)
            .frame(width: Self.controlSize, height: Self.controlSize)
        Group {
            if #available(iOS 26, *), !isRead {
                icon.glassEffect(.regular, in: Circle())
            } else {
                icon.background {
                    Circle()
                        .fill(isRead ? Color(red: 0.188, green: 0.553, blue: 0.376) : Color.clear)
                        .overlay {
                            Circle().stroke(Color.white.opacity(!isRead && colorScheme == .dark
                                ? (navigationHidden ? 0.15 : 0.075) : 0), lineWidth: 1)
                        }
                }
                .shadow(
                    color: .black.opacity(appearance.showsCustomDropShadow ? (navigationHidden ? 0.109 : 0.141) : 0),
                    radius: appearance.showsCustomDropShadow ? (navigationHidden ? 4.6 : 8.8) : 0,
                    y: appearance.showsCustomDropShadow ? (navigationHidden ? 2.55 : 3.3) : 0
                )
            }
        }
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
    let navigationTransitionDuration: Double

    var body: some View {
        let effectiveNavigationHidden = isRead ? false : navigationHidden
        EBookMarkReadFace(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: effectiveNavigationHidden,
            isCommandPending: isCommandPending
        )
        .animation(.default, value: isCommandPending)
        .animation(
            animatesNavigationTransition
                ? .easeOut(duration: navigationTransitionDuration)
                : nil,
            value: effectiveNavigationHidden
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

    internal var renderedNavigationHiddenForTesting: Bool {
        currentRoot.isRead ? false : currentRoot.navigationHidden
    }

    public override init(frame: CGRect) {
        let initialRoot = EBookMarkReadControlHostRoot(
            isRead: false,
            canUnmark: false,
            navigationHidden: false,
            isCommandPending: false,
            animatesNavigationTransition: false,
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
        isAccessibilityElement = true
        accessibilityTraits = [.button]
        addSubview(host.view)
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

    public override func accessibilityActivate() -> Bool {
        guard isEnabled, isUserInteractionEnabled else { return false }
        onTap?()
        return true
    }

    @objc private func handleTouchUpInside() {
        guard isEnabled else { return }
        onTap?()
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
        let targetTraits: UIAccessibilityTraits = isEnabled ? [.button] : [.button, .notEnabled]
        if accessibilityTraits != targetTraits {
            accessibilityTraits = targetTraits
        }
        if self.accessibilityLabel != accessibilityLabel {
            self.accessibilityLabel = accessibilityLabel
        }
        if self.accessibilityValue != accessibilityValue {
            self.accessibilityValue = accessibilityValue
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
        action: @escaping () -> Void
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
