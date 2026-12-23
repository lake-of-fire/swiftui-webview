#if os(iOS)
import CoreFoundation
import QuartzCore
import SwiftUI
import UIKit

internal extension UIColor {
    static func manabiSlideColor(fromCSS raw: String?) -> UIColor? {
        guard let rgba = EBookSlideGeometry.parseCSSColor(raw) else { return nil }
        return manabiSlideColor(from: rgba)
    }

    static func manabiSlideColor(from rgba: EBookSlideRGBA) -> UIColor {
        if rgba.isDisplayP3 {
            return UIColor(displayP3Red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
        }
        return UIColor(red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
    }

    func manabiResolvedOpaqueSlideRGBA(traitCollection: UITraitCollection) -> EBookSlideRGBA? {
        let resolved = resolvedColor(with: traitCollection)
        if let components = resolved.cgColor.components,
           resolved.cgColor.colorSpace?.name == CGColorSpace.displayP3,
           components.count >= 4 {
            let alpha = Double(components[3])
            guard alpha > 0.01 else { return nil }
            return EBookSlideRGBA(
                r: Double(components[0]),
                g: Double(components[1]),
                b: Double(components[2]),
                a: 1,
                isDisplayP3: true
            )
        }
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            guard a > 0.01 else { return nil }
            return EBookSlideRGBA(r: Double(r), g: Double(g), b: Double(b), a: 1)
        }
        var white: CGFloat = 0
        if resolved.getWhite(&white, alpha: &a) {
            guard a > 0.01 else { return nil }
            let w = Double(white)
            return EBookSlideRGBA(r: w, g: w, b: w, a: 1)
        }
        return nil
    }

    func manabiResolvedPaperLuma(traitCollection: UITraitCollection) -> Double {
        let resolved = resolvedColor(with: traitCollection)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
        }
        var white: CGFloat = 0
        if resolved.getWhite(&white, alpha: &a) {
            return Double(white)
        }
        return 1.0
    }

    func manabiIsNearBlackPaper(traitCollection: UITraitCollection) -> Bool {
        EBookSlideGeometry.isNearBlackPaper(luma: manabiResolvedPaperLuma(traitCollection: traitCollection))
    }
}

@MainActor
internal final class SlideSheetLayerView: UIView {
    let paperView = UIView()
    let imageView = UIImageView()
    let loadingSpinnerView = UIActivityIndicatorView(style: .medium)
    let topPrimaryLabel = UILabel()
    let topSecondaryLabel = UILabel()
    let bottomPercentLabel = UILabel()
    let markReadContainerView = UIView()
    // Use the live SwiftUI face here too. Approximating a large glass
    // button with a UIKit lens changed both scale and tint at handoff.
    private(set) var markReadHost: UIHostingController<SlideMarkReadRoot>?
    var markReadFace: EBookMarkReadFace? { markReadHost?.rootView.face }
    let liftView = UIView()
    let shadeView = UIView()
    private var fallbackSnapshotView: UIView?
    var attachedFallbackSnapshot: UIView? {
        guard fallbackSnapshotView?.superview === self else { return nil }
        return fallbackSnapshotView
    }
    var hasStaticSnapshot: Bool { imageView.image != nil || attachedFallbackSnapshot != nil }
    // Mirrors LakeKit's DelayedAppearanceViewModifier default delay (0.4s).
    static let defaultLoadingSpinnerDelay: TimeInterval = 0.4
    private(set) var loadingSpinnerPendingSince: CFTimeInterval?
    private var loadingSpinnerTimer: DispatchWorkItem?
    var isLoadingSpinnerVisible: Bool { !loadingSpinnerView.isHidden && loadingSpinnerView.alpha > 0.001 }
    var hasPendingOrVisibleLoadingSpinner: Bool { loadingSpinnerPendingSince != nil || isLoadingSpinnerVisible }
    private var appliedCornerRadii: EBookSlideCornerRadii = .zero
    private(set) var appliedLabels: EBookSlideSheetLabels?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = true
        clipsToBounds = false
        layer.allowsGroupOpacity = false
        paperView.isUserInteractionEnabled = false
        paperView.isOpaque = true
        imageView.isUserInteractionEnabled = false
        imageView.isOpaque = true
        imageView.contentMode = .scaleToFill

        loadingSpinnerView.hidesWhenStopped = true
        loadingSpinnerView.color = UIColor(red: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0, alpha: 1)
        loadingSpinnerView.isUserInteractionEnabled = false
        loadingSpinnerView.alpha = 0
        loadingSpinnerView.isHidden = true

        for label in [topPrimaryLabel, topSecondaryLabel] {
            label.isUserInteractionEnabled = false
            label.font = .systemFont(ofSize: 10, weight: .semibold)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.numberOfLines = 1
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.isHidden = true
        }
        bottomPercentLabel.isUserInteractionEnabled = false
        bottomPercentLabel.font = .systemFont(ofSize: 10, weight: .medium)
        bottomPercentLabel.textColor = .secondaryLabel
        bottomPercentLabel.textAlignment = .center
        bottomPercentLabel.numberOfLines = 1
        bottomPercentLabel.adjustsFontSizeToFitWidth = true
        bottomPercentLabel.minimumScaleFactor = 0.8
        bottomPercentLabel.isHidden = true

        markReadContainerView.isUserInteractionEnabled = false
        markReadContainerView.isHidden = true
        markReadContainerView.layer.allowsGroupOpacity = false
        markReadContainerView.accessibilityElementsHidden = true

        liftView.isUserInteractionEnabled = false
        liftView.backgroundColor = .white
        liftView.alpha = 0
        liftView.isHidden = true
        shadeView.isUserInteractionEnabled = false
        shadeView.backgroundColor = .black
        shadeView.alpha = 0
        shadeView.isHidden = true
        addSubview(paperView)
        addSubview(imageView)
        addSubview(loadingSpinnerView)
        addSubview(topPrimaryLabel)
        addSubview(topSecondaryLabel)
        addSubview(bottomPercentLabel)
        addSubview(liftView)
        addSubview(shadeView)
        // Paper lighting must never change the read indicator's green.
        addSubview(markReadContainerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        paperView.frame = bounds
        imageView.frame = bounds
        loadingSpinnerView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        attachedFallbackSnapshot?.frame = bounds
        layoutChromeLabels()
        liftView.frame = bounds
        shadeView.frame = bounds
    }

    private func layoutChromeLabels() {
        guard let labels = appliedLabels, !labels.isEmpty else { return }
        let topWidth = max(0, min(320, bounds.width - 48))
        let topX = (bounds.width - topWidth) * 0.5
        let lineHeight: CGFloat = 12
        var nextY = labels.topInset
        if !labels.topPrimaryText.isEmpty {
            let target = CGRect(x: topX, y: nextY, width: topWidth, height: lineHeight)
            if topPrimaryLabel.frame != target { topPrimaryLabel.frame = target }
            nextY += lineHeight
        }
        if !labels.topSecondaryText.isEmpty {
            let target = CGRect(x: topX, y: nextY, width: topWidth, height: lineHeight)
            if topSecondaryLabel.frame != target { topSecondaryLabel.frame = target }
        }
        if !labels.bottomPercentText.isEmpty {
            let percentWidth: CGFloat = 60
            let percentHeight: CGFloat = 12
            let percentX = (bounds.width - percentWidth) * 0.5
            let percentY = bounds.height - labels.bottomPadding - percentHeight
            let target = CGRect(x: percentX, y: percentY, width: percentWidth, height: percentHeight)
            if bottomPercentLabel.frame != target { bottomPercentLabel.frame = target }
        }
        if labels.showsMarkReadButton {
            let size = EBookMarkReadFace.controlSize
            let target = CGRect(
                x: bounds.midX - size / 2, y: bounds.height - labels.markReadBottomPadding - size,
                width: size, height: size
            )
            if markReadContainerView.frame != target { markReadContainerView.frame = target }
            if let hostView = markReadHost?.view, hostView.frame != markReadContainerView.bounds {
                hostView.frame = markReadContainerView.bounds
            }
        }
    }

    func applyLabels(_ labels: EBookSlideSheetLabels?) {
        let normalized = (labels?.isEmpty == false) ? labels : nil
        guard appliedLabels != normalized else { return }
        appliedLabels = normalized
        if let normalized {
            if topPrimaryLabel.text != normalized.topPrimaryText {
                topPrimaryLabel.text = normalized.topPrimaryText
            }
            let hidePrimary = normalized.topPrimaryText.isEmpty
            if topPrimaryLabel.isHidden != hidePrimary { topPrimaryLabel.isHidden = hidePrimary }
            if topSecondaryLabel.text != normalized.topSecondaryText {
                topSecondaryLabel.text = normalized.topSecondaryText
            }
            let hideSecondary = normalized.topSecondaryText.isEmpty
            if topSecondaryLabel.isHidden != hideSecondary { topSecondaryLabel.isHidden = hideSecondary }
            if bottomPercentLabel.text != normalized.bottomPercentText {
                bottomPercentLabel.text = normalized.bottomPercentText
            }
            let hidePercent = normalized.bottomPercentText.isEmpty
            if bottomPercentLabel.isHidden != hidePercent { bottomPercentLabel.isHidden = hidePercent }
            let hideMarkRead = !normalized.showsMarkReadButton
            if markReadContainerView.isHidden != hideMarkRead {
                markReadContainerView.isHidden = hideMarkRead
            }
            if normalized.showsMarkReadButton {
                let face = EBookMarkReadFace(
                    state: normalized.markReadState, navigationHidden: normalized.markReadNavHidden
                )
                let root = SlideMarkReadRoot(face: face)
                if let markReadHost {
                    let current = markReadHost.rootView.face
                    if current.state != face.state || current.navigationHidden != face.navigationHidden {
                        markReadHost.rootView = root
                    }
                } else {
                    let host = UIHostingController(rootView: root)
                    // Even this small host can inherit part of the home-indicator
                    // inset, shifting the face off the live button's center.
                    if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
                    host.view.backgroundColor = .clear
                    host.view.isUserInteractionEnabled = false
                    markReadContainerView.addSubview(host.view)
                    markReadHost = host
                }
                let style: UIUserInterfaceStyle = normalized.isDarkMode ? .dark : .light
                if markReadHost?.overrideUserInterfaceStyle != style {
                    markReadHost?.overrideUserInterfaceStyle = style
                }
            }
            layoutChromeLabels()
        } else {
            topPrimaryLabel.text = nil
            topPrimaryLabel.isHidden = true
            topSecondaryLabel.text = nil
            topSecondaryLabel.isHidden = true
            bottomPercentLabel.text = nil
            bottomPercentLabel.isHidden = true
            markReadContainerView.isHidden = true
        }
    }

    func applyCornerRadii(_ radii: EBookSlideCornerRadii) {
        guard appliedCornerRadii != radii else { return }
        appliedCornerRadii = radii
        if #available(iOS 26.0, *) {
            if radii.isZero {
                cornerConfiguration = .corners(radius: .fixed(0))
                clipsToBounds = false
                isOpaque = true
            } else {
                cornerConfiguration = .corners(
                    topLeftRadius: .fixed(Double(radii.topLeft)),
                    topRightRadius: .fixed(Double(radii.topRight)),
                    bottomLeftRadius: .fixed(Double(radii.bottomLeft)),
                    bottomRightRadius: .fixed(Double(radii.bottomRight))
                )
                clipsToBounds = true
                isOpaque = false
            }
        }
    }

    func configure(
        image: UIImage?,
        fallbackView: UIView? = nil,
        paperColor: UIColor,
        liftAlpha: CGFloat = 0,
        shadeAlpha: CGFloat = 0,
        showsDelayedLoadingSpinner: Bool = false,
        loadingSpinnerDelay: TimeInterval = SlideSheetLayerView.defaultLoadingSpinnerDelay,
        loadingSpinnerStartedAt: CFTimeInterval? = nil
    ) {
        clearFallbackSnapshot()
        paperView.isHidden = false
        paperView.backgroundColor = paperColor
        if let image {
            imageView.image = image
            imageView.isHidden = false
        } else {
            imageView.image = nil
            imageView.isHidden = true
            if let fallbackView {
                fallbackView.isUserInteractionEnabled = false
                fallbackView.frame = bounds
                insertSubview(fallbackView, belowSubview: loadingSpinnerView)
                fallbackSnapshotView = fallbackView
            }
        }
        configureLoadingSpinner(
            active: showsDelayedLoadingSpinner && !hasStaticSnapshot,
            delay: loadingSpinnerDelay,
            startedAt: loadingSpinnerStartedAt
        )
        setOverlayAlphas(lift: liftAlpha, shade: shadeAlpha)
    }

    func configureLoadingSpinner(
        active: Bool,
        delay: TimeInterval = SlideSheetLayerView.defaultLoadingSpinnerDelay,
        startedAt: CFTimeInterval? = nil
    ) {
        loadingSpinnerTimer?.cancel()
        loadingSpinnerTimer = nil
        guard active, !hasStaticSnapshot, !paperView.isHidden else {
            loadingSpinnerPendingSince = nil
            loadingSpinnerView.layer.removeAllAnimations()
            loadingSpinnerView.stopAnimating()
            loadingSpinnerView.alpha = 0
            loadingSpinnerView.isHidden = true
            return
        }
        let now = CACurrentMediaTime()
        let effectiveStart = startedAt ?? now
        loadingSpinnerPendingSince = effectiveStart
        loadingSpinnerView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        let clampedDelay = max(0, delay)
        let elapsed = max(0, now - effectiveStart)
        let remaining = clampedDelay - elapsed
        if remaining <= 0.001 {
            loadingSpinnerView.layer.removeAllAnimations()
            loadingSpinnerView.isHidden = false
            loadingSpinnerView.startAnimating()
            loadingSpinnerView.alpha = 1
            return
        }
        loadingSpinnerView.layer.removeAllAnimations()
        loadingSpinnerView.stopAnimating()
        loadingSpinnerView.alpha = 0
        loadingSpinnerView.isHidden = true
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.loadingSpinnerPendingSince == effectiveStart,
                      !self.hasStaticSnapshot,
                      !self.paperView.isHidden else {
                    return
                }
                self.loadingSpinnerTimer = nil
                self.loadingSpinnerView.center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
                self.loadingSpinnerView.isHidden = false
                self.loadingSpinnerView.alpha = 0
                self.loadingSpinnerView.startAnimating()
                UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                    self.loadingSpinnerView.alpha = 1
                }
            }
        }
        loadingSpinnerTimer = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: workItem)
    }

    func setOverlayAlphas(lift: CGFloat, shade: CGFloat) {
        let hideLift = lift <= 0.0001
        if liftView.isHidden != hideLift {
            liftView.isHidden = hideLift
        }
        if !hideLift {
            liftView.alpha = lift
        } else if liftView.alpha != 0 {
            liftView.alpha = 0
        }
        let hideShade = shade <= 0.0001
        if shadeView.isHidden != hideShade {
            shadeView.isHidden = hideShade
        }
        if !hideShade {
            shadeView.alpha = shade
        } else if shadeView.alpha != 0 {
            shadeView.alpha = 0
        }
    }

    private func clearFallbackSnapshot() {
        // A retry can move the restored cover to the other sheet before this sheet is configured.
        attachedFallbackSnapshot?.removeFromSuperview()
        fallbackSnapshotView = nil
    }

    func updateImage(_ image: UIImage) {
        clearFallbackSnapshot()
        paperView.isHidden = false
        imageView.image = image
        imageView.isHidden = false
        configureLoadingSpinner(active: false)
    }

    func setTransparentForLiveWebView(_ transparent: Bool) {
        paperView.isHidden = transparent
        if transparent {
            clearFallbackSnapshot()
            imageView.image = nil
            imageView.isHidden = true
            configureLoadingSpinner(active: false)
        }
    }
}

internal extension EBookSlideCornerRadii {
    @MainActor
    static func effective(
        for view: UIView,
        explicit: EBookSlideCornerRadii? = nil
    ) -> EBookSlideCornerRadii {
        if let explicit {
            return explicit
        }
        if #available(iOS 26.0, *) {
            return EBookSlideCornerRadii(
                topLeft: view.effectiveRadius(corner: .topLeft),
                topRight: view.effectiveRadius(corner: .topRight),
                bottomLeft: view.effectiveRadius(corner: .bottomLeft),
                bottomRight: view.effectiveRadius(corner: .bottomRight)
            )
        }
        return .zero
    }
}

// The endcap is a live HTML surface outside the publication. Render the moving
// chapter sheet with the same corner radii, edge shadow, and chrome as normal
// page slides when a verified snapshot is available, falling back cleanly to
// transparent chrome-only mode over the live WebView otherwise.
@MainActor
final class EBookEndcapChromeView: UIView {
    private struct MovePose {
        let chapterX: CGFloat
        let endcapX: CGFloat
        let shade: CGFloat
        let progress: Double?
        let direction: Int
        let reading: EBookSlideReadingDirection?
    }

    let chapter = SlideSheetLayerView()
    let endcap = SlideSheetLayerView()
    let edgeShadowView = SlideEdgeShadowView()
    internal let exposed = UIView()
    let hasOpaqueChapterSheet: Bool
    private let isNearBlackPaper: Bool
    private var explicitCornerRadii: EBookSlideCornerRadii?
    private(set) var resolvedSheetCornerRadii: EBookSlideCornerRadii = .zero
    private var lastMovePose: MovePose?

    init(
        frame: CGRect,
        labels: EBookSlideSheetLabels,
        chapterImage: UIImage? = nil,
        chapterFallbackView: UIView? = nil,
        paperColor: UIColor = .white,
        isNearBlackPaper: Bool = false,
        explicitCornerRadii: EBookSlideCornerRadii? = nil
    ) {
        self.hasOpaqueChapterSheet = chapterImage != nil || chapterFallbackView != nil
        self.isNearBlackPaper = isNearBlackPaper
        self.explicitCornerRadii = explicitCornerRadii
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipsToBounds = true
        layer.allowsGroupOpacity = false
        if #available(iOS 26.0, *) {
            cornerConfiguration = .corners(radius: .containerConcentric())
        }
        exposed.clipsToBounds = true
        exposed.isUserInteractionEnabled = false
        exposed.isHidden = true
        exposed.frame = hasOpaqueChapterSheet ? bounds : .zero
        addSubview(exposed)
        exposed.addSubview(endcap)
        addSubview(edgeShadowView)
        addSubview(chapter)

        endcap.isOpaque = false
        endcap.setTransparentForLiveWebView(true)
        endcap.frame = bounds
        endcap.applyLabels(.init(bottomPercentText: labels.bottomPercentText, bottomPadding: labels.bottomPadding))

        chapter.bounds = CGRect(origin: .zero, size: bounds.size)
        chapter.center = CGPoint(x: bounds.midX, y: bounds.midY)
        edgeShadowView.bounds = CGRect(origin: .zero, size: bounds.size)
        edgeShadowView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        edgeShadowView.hideForRest()

        if hasOpaqueChapterSheet {
            chapter.configure(
                image: chapterImage,
                fallbackView: chapterFallbackView,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: 0
            )
        } else {
            chapter.isOpaque = false
            chapter.setTransparentForLiveWebView(true)
        }
        chapter.applyLabels(labels)
        refreshCornerRadii()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setExplicitCornerRadii(_ radii: EBookSlideCornerRadii?) {
        guard explicitCornerRadii != radii else { return }
        explicitCornerRadii = radii
        refreshCornerRadii()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshCornerRadii()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let targetBounds = CGRect(origin: .zero, size: bounds.size)
        let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if chapter.bounds != targetBounds { chapter.bounds = targetBounds }
        if chapter.center != targetCenter { chapter.center = targetCenter }
        if edgeShadowView.bounds != targetBounds { edgeShadowView.bounds = targetBounds }
        if edgeShadowView.center != targetCenter { edgeShadowView.center = targetCenter }
        refreshCornerRadii()
        if let pose = lastMovePose {
            applyMovePose(pose)
        } else {
            let targetExposed = hasOpaqueChapterSheet ? targetBounds : .zero
            if exposed.frame != targetExposed { exposed.frame = targetExposed }
            if endcap.frame != targetBounds { endcap.frame = targetBounds }
        }
    }

    private func refreshCornerRadii() {
        let radii = EBookSlideCornerRadii.effective(for: self, explicit: explicitCornerRadii)
        resolvedSheetCornerRadii = radii
        if hasOpaqueChapterSheet {
            chapter.applyCornerRadii(radii)
            edgeShadowView.applyCornerRadii(radii)
        }
    }

    func move(
        chapterX: CGFloat,
        endcapX: CGFloat,
        shade: CGFloat,
        progress: Double? = nil,
        direction: Int = 1,
        reading: EBookSlideReadingDirection? = nil
    ) {
        let pose = MovePose(
            chapterX: chapterX,
            endcapX: endcapX,
            shade: shade,
            progress: progress,
            direction: direction,
            reading: reading
        )
        lastMovePose = pose
        applyMovePose(pose)
    }

    private func applyMovePose(_ pose: MovePose) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let chapterTransform = CGAffineTransform(translationX: pose.chapterX, y: 0)
        if chapter.transform != chapterTransform {
            chapter.transform = chapterTransform
        }
        let absChapterX = abs(pose.chapterX)
        let hasRevealedEndcap = absChapterX > 0.001
        if exposed.isHidden == hasRevealedEndcap {
            exposed.isHidden = !hasRevealedEndcap
        }
        if hasOpaqueChapterSheet {
            // The opaque rounded chapter sheet naturally occludes the endcap
            // along its continuous corner curves; avoid hard vertical clipping
            // that could truncate the endcap label inside a 55pt corner cutout.
            if exposed.frame != bounds { exposed.frame = bounds }
            let targetEndcapFrame = CGRect(x: pose.endcapX, y: 0, width: bounds.width, height: bounds.height)
            if endcap.frame != targetEndcapFrame { endcap.frame = targetEndcapFrame }
        } else {
            // Clip the lower percentage to the uncovered part of the endcap so it
            // never bleeds through a transparent chapter sheet.
            let exposedFrame = CGRect(
                x: pose.chapterX > 0 ? 0 : bounds.width + pose.chapterX,
                y: 0,
                width: absChapterX,
                height: bounds.height
            )
            if exposed.frame != exposedFrame { exposed.frame = exposedFrame }
            let targetEndcapFrame = CGRect(
                x: pose.endcapX - exposedFrame.minX,
                y: 0,
                width: bounds.width,
                height: bounds.height
            )
            if endcap.frame != targetEndcapFrame { endcap.frame = targetEndcapFrame }
        }
        endcap.alpha = 1 - min(1, max(0, pose.shade))

        if hasOpaqueChapterSheet {
            let width = max(1, bounds.width)
            let resolvedProgress: Double = {
                if let progress = pose.progress, progress.isFinite {
                    return min(1, max(0, progress))
                }
                let ratio = min(1, max(0, Double(absChapterX / width)))
                return pose.direction < 0 ? (1 - ratio) : ratio
            }()
            let resolvedReading = pose.reading ?? (pose.chapterX >= 0 ? .rtl : .ltr)
            let slidePose = EBookSlideGeometry.slideGeometry(
                value: resolvedProgress,
                turn: pose.direction,
                reading: resolvedReading,
                width: width
            )
            edgeShadowView.applyPose(
                slidePose,
                turn: pose.direction,
                reading: resolvedReading,
                width: width,
                translationX: pose.chapterX,
                isNearBlackPaper: isNearBlackPaper
            )
        } else {
            edgeShadowView.hideForRest()
        }
    }
}

@MainActor
internal final class SlideEdgeShadowView: UIView {
    private static let dropShadowRadius: CGFloat = 11
    private static let dropShadowHorizontalOffset: CGFloat = 4
    private static let dropShadowOpacity: Float = 0.24
    internal static let standardEdgeOutlineColor = UIColor(white: 0.5, alpha: 0.22)
    internal static let nearBlackEdgeOutlineColor = UIColor(white: 0.5, alpha: 0.26)

    internal let hairlineLayer = CAShapeLayer()
    private var currentIsLeftSide: Bool?
    private var currentIsNearBlackPaper: Bool = false
    private var currentOpacityFactor: Float = 1.0
    private var appliedCornerRadii: EBookSlideCornerRadii = .zero
    private var lastPathBounds: CGRect = .zero

    private var resolvedDisplayScale: CGFloat {
        let scale = window?.screen.scale ?? traitCollection.displayScale
        if scale.isFinite, scale >= 1 {
            return scale
        }
        return max(1, UIScreen.main.scale)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = false
        layer.masksToBounds = false
        layer.allowsGroupOpacity = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = Self.dropShadowRadius

        hairlineLayer.fillColor = nil
        hairlineLayer.strokeColor = Self.standardEdgeOutlineColor.cgColor
        hairlineLayer.allowsGroupOpacity = false
        hairlineLayer.isHidden = false
        updateHairlineScale()
        layer.addSublayer(hairlineLayer)

        setSide(isLeftSide: false, isNearBlackPaper: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateHairlineScale()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.displayScale != traitCollection.displayScale {
            updateHairlineScale()
        }
    }

    private func updateHairlineScale() {
        let scale = resolvedDisplayScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hairlineLayer.contentsScale = scale
        // Centered stroke along the exact sheet perimeter: overSheetView occludes
        // the inner half, leaving exactly 1 physical pixel (1 / scale pt) outside the edge.
        hairlineLayer.lineWidth = 2.0 / scale
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if lastPathBounds != bounds {
            rebuildShadowPath()
        }
    }

    func applyCornerRadii(_ radii: EBookSlideCornerRadii) {
        guard appliedCornerRadii != radii || lastPathBounds != bounds else { return }
        appliedCornerRadii = radii
        rebuildShadowPath()
    }

    func setSide(isLeftSide: Bool, isNearBlackPaper: Bool? = nil) {
        let nearBlack = isNearBlackPaper ?? currentIsNearBlackPaper
        guard currentIsLeftSide != isLeftSide || currentIsNearBlackPaper != nearBlack else { return }
        currentIsLeftSide = isLeftSide
        currentIsNearBlackPaper = nearBlack
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Always show the 1px faint gray contour outline along the moving page edge during slides.
        hairlineLayer.isHidden = false
        hairlineLayer.strokeColor = (nearBlack ? Self.nearBlackEdgeOutlineColor : Self.standardEdgeOutlineColor).cgColor
        if nearBlack {
            layer.shadowOpacity = 0
        } else {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowRadius = Self.dropShadowRadius
            layer.shadowOffset = CGSize(
                width: isLeftSide ? -Self.dropShadowHorizontalOffset : Self.dropShadowHorizontalOffset,
                height: 0
            )
            layer.shadowOpacity = Self.dropShadowOpacity * currentOpacityFactor
        }
        CATransaction.commit()
    }

    /// Fades shadow and hairline directly on their individual layers instead of
    /// changing `view.alpha` to a fractional value, which avoids CoreAnimation
    /// allocating a full-screen offscreen group-opacity render pass during the
    /// final 0.90 -> 1.00 spring tail.
    func setOpacityFactor(_ factor: Float) {
        let clamped = factor.isFinite ? max(0, min(1, factor)) : 0
        guard clamped != currentOpacityFactor,
              (clamped == 0 || clamped == 1 || abs(currentOpacityFactor - clamped) > 0.0005) else { return }
        currentOpacityFactor = clamped
        layer.shadowOpacity = currentIsNearBlackPaper ? 0 : (Self.dropShadowOpacity * clamped)
        hairlineLayer.opacity = clamped
    }

    func applyPose(
        _ pose: EBookSlidePose,
        turn: Int,
        reading: EBookSlideReadingDirection,
        width: CGFloat,
        translationX: CGFloat? = nil,
        isNearBlackPaper: Bool? = nil
    ) {
        let metrics = EBookSlideGeometry.edgeShadowMetrics(
            pose: pose,
            turn: turn,
            reading: reading,
            width: width
        )
        guard metrics.visible, metrics.opacity > 0.001 else {
            hideForRest()
            return
        }
        if isHidden { isHidden = false }
        setSide(isLeftSide: metrics.isLeftSide, isNearBlackPaper: isNearBlackPaper)
        let x = translationX ?? (turn > 0 ? pose.currentX : pose.neighborX)
        let targetTransform = CGAffineTransform(translationX: x, y: 0)
        if transform != targetTransform {
            transform = targetTransform
        }
        if alpha != 1 { alpha = 1 }
        setOpacityFactor(metrics.opacity)
    }

    func hideForRest() {
        setOpacityFactor(0)
        if alpha != 0 { alpha = 0 }
        if !isHidden { isHidden = true }
    }

    private func rebuildShadowPath() {
        lastPathBounds = bounds
        guard bounds.width > 0, bounds.height > 0 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.shadowPath = nil
            hairlineLayer.path = nil
            CATransaction.commit()
            return
        }
        let path = Self.makeContinuousRoundedRectPath(in: bounds, radii: appliedCornerRadii)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowPath = path
        hairlineLayer.frame = bounds
        hairlineLayer.path = path
        CATransaction.commit()
    }

    internal static func makeContinuousRoundedRectPath(
        in rect: CGRect,
        radii: EBookSlideCornerRadii
    ) -> CGPath {
        if radii.isZero {
            return CGPath(rect: rect, transform: nil)
        }
        let maxR = min(rect.width, rect.height) * 0.5
        let tl = min(maxR, radii.topLeft)
        let tr = min(maxR, radii.topRight)
        let bl = min(maxR, radii.bottomLeft)
        let br = min(maxR, radii.bottomRight)
        if abs(tl - tr) < 0.01 && abs(tl - bl) < 0.01 && abs(tl - br) < 0.01 {
            // UIBezierPath(roundedRect:cornerRadius:) natively emits Apple's continuous squircle curve
            // and enables CoreAnimation's analytical rounded-rect shadow fast path.
            return UIBezierPath(roundedRect: rect, cornerRadius: tl).cgPath
        }
        if #available(iOS 16.0, *) {
            // Exact Apple continuous-corner squircle perimeter for asymmetric corner radii,
            // matching UIView.cornerConfiguration on iOS 26+ without receding inward at the corner.
            return UnevenRoundedRectangle(
                topLeadingRadius: tl,
                bottomLeadingRadius: bl,
                bottomTrailingRadius: br,
                topTrailingRadius: tr,
                style: .continuous
            )
            .path(in: rect)
            .cgPath
        }
        // Pre-iOS 16 fallback for asymmetric corner radii using exact circular corner arcs.
        let path = CGMutablePath()
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY
        let kappa: CGFloat = 0.5522847498

        let topLeftExtent = min(rect.width * 0.5, rect.height * 0.5, tl)
        let topRightExtent = min(rect.width * 0.5, rect.height * 0.5, tr)
        let bottomRightExtent = min(rect.width * 0.5, rect.height * 0.5, br)
        let bottomLeftExtent = min(rect.width * 0.5, rect.height * 0.5, bl)

        path.move(to: CGPoint(x: minX + topLeftExtent, y: minY))
        path.addLine(to: CGPoint(x: maxX - topRightExtent, y: minY))
        if topRightExtent > 0 {
            let c = topRightExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: maxX, y: minY + topRightExtent),
                control1: CGPoint(x: maxX - c, y: minY),
                control2: CGPoint(x: maxX, y: minY + c)
            )
        }
        path.addLine(to: CGPoint(x: maxX, y: maxY - bottomRightExtent))
        if bottomRightExtent > 0 {
            let c = bottomRightExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: maxX - bottomRightExtent, y: maxY),
                control1: CGPoint(x: maxX, y: maxY - c),
                control2: CGPoint(x: maxX - c, y: maxY)
            )
        }
        path.addLine(to: CGPoint(x: minX + bottomLeftExtent, y: maxY))
        if bottomLeftExtent > 0 {
            let c = bottomLeftExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: minX, y: maxY - bottomLeftExtent),
                control1: CGPoint(x: minX + c, y: maxY),
                control2: CGPoint(x: minX, y: maxY - c)
            )
        }
        path.addLine(to: CGPoint(x: minX, y: minY + topLeftExtent))
        if topLeftExtent > 0 {
            let c = topLeftExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: minX + topLeftExtent, y: minY),
                control1: CGPoint(x: minX, y: minY + c),
                control2: CGPoint(x: minX + c, y: minY)
            )
        }
        path.closeSubpath()
        return path
    }
}

@MainActor
internal final class SlideTransitionOverlayView: UIView, EBookSlideOverlayControlling {
    let curtainImageView = UIImageView()
    let underSheetView = SlideSheetLayerView()
    let overSheetView = SlideSheetLayerView()
    let edgeShadowView = SlideEdgeShadowView()
    internal var spinnerAppearanceDelay: TimeInterval = SlideSheetLayerView.defaultLoadingSpinnerDelay

    weak var curlTouch: PassiveSlideTouchTrackerGestureRecognizer?
    private(set) var curlSurface: EBookCurlSurface?
    // Keep endpoints too. A finger can reverse from a fully turned page.
    // Without a surface, this is a slide fallback waiting for usable bounds.
    private var curlPose: (progress: Double, direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind)?
    private(set) var curlRenderer: CurlRenderer?
    var curlEnabled = EBookPageCurlPreference.isEnabled {
        didSet {
            if !curlEnabled { stopCurlRendering() }
        }
    }

    // Reduce Motion can change during a drag. Keep the user's Page Turn choice.
    func stopCurlRendering() {
        fallBackToSlide()
        curlRenderer = nil
    }

    func releaseCurlResourcesIfIdle() {
        curlRenderer?.textures.discard()
        if curlSurface == nil {
            curlRenderer = nil
        }
    }

    func prepareCurlRenderer() -> CurlRenderer? {
        guard curlEnabled, !UIAccessibility.isReduceMotionEnabled else { return nil }
        if curlRenderer == nil { curlRenderer = CurlRenderer() }
        return curlRenderer
    }

    private func endCurl() {
        curlSurface?.removeFromSuperview()
        curlSurface = nil
        curlPose = nil
    }

    private func fallBackToSlide() {
        let pose = curlPose
        endCurl()
        guard let pose else { return }
        overSheetView.isHidden = false
        underSheetView.isHidden = false
        guard bounds.width > 1, bounds.height > 1 else {
            curlPose = pose
            return
        }
        updatePose(progress: pose.progress, direction: pose.direction, reading: pose.reading, kind: pose.kind)
    }

    // A fenced replacement can arrive with the finger stationary. Repaint
    // the displayed pose even if there is no subsequent gesture sample.
    private func refreshCurl(replacing image: UIImage? = nil) {
        guard let curlSurface else { return }
        if let image, !curlSurface.replacePage(image) {
            fallBackToSlide()
            return
        }
        if let pose = curlPose {
            updatePose(progress: pose.progress, direction: pose.direction, reading: pose.reading, kind: pose.kind)
        }
    }

    private func applyCurl(progress: Double, direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind) -> Bool {
        guard let curlSurface else { return false }
        let amount = direction > 0 ? progress : 1 - progress
        if amount > 0 && amount < 1 {
            guard curlSurface.draw(amount: amount, rtl: reading == .rtl, incoming: direction < 0) else {
                endCurl()
                overSheetView.isHidden = false
                underSheetView.isHidden = false
                return false
            }
        } else {
            curlSurface.isHidden = true
        }
        curlPose = (progress, direction, reading, kind)
        overSheetView.isHidden = amount > 0
        underSheetView.isHidden = amount <= 0
        return true
    }

    private weak var lastDestinationSheet: SlideSheetLayerView?
    private var slideLayersActive = false
    private weak var liveUnderSheetWebView: EnhancedWKWebView?
    private var originalLiveSublayerTransform = CATransform3DIdentity
    private var currentPaperLiftMax: Double = 0
    private var explicitContainerCornerRadii: EBookSlideCornerRadii?
    private(set) var resolvedSheetCornerRadii: EBookSlideCornerRadii = .zero
    var onResolvedCornerRadiiChange: ((EBookSlideCornerRadii) -> Void)?

    internal var explicitCornerRadiiForEndcap: EBookSlideCornerRadii? {
        if let explicitContainerCornerRadii {
            return explicitContainerCornerRadii
        }
        return resolvedSheetCornerRadii.isZero ? nil : resolvedSheetCornerRadii
    }

    var curtainImage: UIImage? { curtainImageView.image }
    var isCurtainHidden: Bool { curtainImageView.isHidden }

    func setExplicitContainerCornerRadii(_ radii: EBookSlideCornerRadii?) {
        guard explicitContainerCornerRadii != radii else { return }
        explicitContainerCornerRadii = radii
        refreshSheetCornerRadii(force: true)
    }

    private func computeEffectiveCornerRadii() -> EBookSlideCornerRadii {
        EBookSlideCornerRadii.effective(for: self, explicit: explicitContainerCornerRadii)
    }

    private var lastCornerRadiiFrame: CGRect = .zero
    private weak var lastCornerRadiiWindow: UIWindow?

    private func refreshSheetCornerRadii(force: Bool = false) {
        if !force, lastCornerRadiiFrame == frame, lastCornerRadiiWindow === window {
            return
        }
        lastCornerRadiiFrame = frame
        lastCornerRadiiWindow = window
        let radii = computeEffectiveCornerRadii()
        let changed = resolvedSheetCornerRadii != radii
        resolvedSheetCornerRadii = radii
        underSheetView.applyCornerRadii(radii)
        overSheetView.applyCornerRadii(radii)
        edgeShadowView.applyCornerRadii(radii)
        if changed {
            layoutEdgeShadowBounds()
            onResolvedCornerRadiiChange?(radii)
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        if newSuperview == nil { restoreLiveUnderSheet() }
        super.willMove(toSuperview: newSuperview)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshSheetCornerRadii(force: true)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refreshSheetCornerRadii(force: true)
    }

    private func layoutEdgeShadowBounds() {
        let targetBounds = CGRect(origin: .zero, size: bounds.size)
        let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if edgeShadowView.bounds != targetBounds {
            edgeShadowView.bounds = targetBounds
        }
        if edgeShadowView.center != targetCenter {
            edgeShadowView.center = targetCenter
        }
        edgeShadowView.applyCornerRadii(resolvedSheetCornerRadii)
    }

    func restoreCurtainOverSlideLayers() {
        guard curtainImageView.image != nil else { return }
        curtainImageView.isHidden = false
        bringSubviewToFront(curtainImageView)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        backgroundColor = .clear
        isHidden = true
        layer.allowsGroupOpacity = false
        if #available(iOS 26.0, *) {
            cornerConfiguration = .corners(radius: .containerConcentric())
        }

        underSheetView.isHidden = true
        overSheetView.isHidden = true
        edgeShadowView.alpha = 0
        edgeShadowView.isHidden = true

        curtainImageView.isUserInteractionEnabled = false
        curtainImageView.contentMode = .scaleToFill
        curtainImageView.isHidden = true

        // Z-order: underSheetView < edgeShadowView < overSheetView < curtainImageView
        // Placing edgeShadowView directly behind overSheetView lets its rounded shadowPath
        // wrap seamlessly around overSheetView's continuous corner curves while overSheetView
        // cleanly occludes the interior.
        addSubview(underSheetView)
        addSubview(edgeShadowView)
        addSubview(overSheetView)
        addSubview(curtainImageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        curtainImageView.frame = bounds
        underSheetView.bounds = CGRect(origin: .zero, size: bounds.size)
        underSheetView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        overSheetView.bounds = CGRect(origin: .zero, size: bounds.size)
        overSheetView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        refreshSheetCornerRadii(force: true)
        layoutEdgeShadowBounds()
        if let curlSurface, curlSurface.frame != bounds {
            if bounds.width <= 1 || bounds.height <= 1 {
                fallBackToSlide()
            } else {
                curlSurface.frame = bounds
                overSheetView.layoutIfNeeded()
                curlSurface.updateLabels(from: overSheetView)
                refreshCurl()
            }
        } else if curlSurface == nil, let pose = curlPose {
            updatePose(progress: pose.progress, direction: pose.direction, reading: pose.reading, kind: pose.kind)
        }
    }

    func showCurtain(_ image: UIImage) {
        curtainImageView.frame = bounds
        curtainImageView.image = image
        curtainImageView.isHidden = false
        isHidden = false
        bringSubviewToFront(curtainImageView)
    }

    func hideCurtain() {
        curtainImageView.isHidden = true
        curtainImageView.image = nil
        if !slideLayersActive {
            isHidden = true
        }
    }

    func beginSlide(
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        currentImage: UIImage?,
        currentFallbackView: AnyObject? = nil,
        neighborImage: UIImage?,
        paperColor rgba: EBookSlideRGBA,
        paperLiftMax: Double,
        isNearBlackPaper: Bool
    ) {
        let carriedCurrentSpinnerStart: CFTimeInterval? = slideLayersActive
            ? lastDestinationSheet?.loadingSpinnerPendingSince
            : nil
        clearCachedSettle()
        let paperColor = UIColor.manabiSlideColor(from: rgba)
        let fallbackUIView = currentFallbackView as? UIView
        currentPaperLiftMax = paperLiftMax
        slideLayersActive = true
        restoreLiveUnderSheet()
        isHidden = false
        curtainImageView.isHidden = true
        endCurl()

        // Ensure z-order: underSheetView < edgeShadowView < overSheetView < curtainImageView
        // Only mutate subview order when needed to avoid invalidating CoreAnimation layer trees on every swipe.
        if subviews.count != 4
            || subviews[0] !== underSheetView
            || subviews[1] !== edgeShadowView
            || subviews[2] !== overSheetView
            || subviews[3] !== curtainImageView {
            bringSubviewToFront(underSheetView)
            bringSubviewToFront(edgeShadowView)
            bringSubviewToFront(overSheetView)
            bringSubviewToFront(curtainImageView)
        }

        underSheetView.isHidden = false
        overSheetView.isHidden = false
        edgeShadowView.isHidden = (kind == .rubberBand)
        edgeShadowView.alpha = 0
        edgeShadowView.setOpacityFactor(1)
        edgeShadowView.setSide(
            isLeftSide: reading == .rtl,
            isNearBlackPaper: isNearBlackPaper
        )
        let needsBoundsLayout = underSheetView.bounds.size != bounds.size
            || overSheetView.bounds.size != bounds.size
            || edgeShadowView.bounds.size != bounds.size
        refreshSheetCornerRadii()
        layoutEdgeShadowBounds()

        let effectiveNeighborImage: UIImage? = (kind == .sameSection) ? neighborImage : nil
        let showCurrentSpinner = currentImage == nil && fallbackUIView == nil
        let showNeighborSpinner = kind != .rubberBand && effectiveNeighborImage == nil
        let delay = spinnerAppearanceDelay
        if kind == .rubberBand {
            lastDestinationSheet = nil
            underSheetView.configure(image: nil, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
            overSheetView.configure(
                image: currentImage,
                fallbackView: fallbackUIView,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: 0,
                showsDelayedLoadingSpinner: showCurrentSpinner,
                loadingSpinnerDelay: delay,
                loadingSpinnerStartedAt: carriedCurrentSpinnerStart
            )
        } else if direction > 0 {
            lastDestinationSheet = underSheetView
            overSheetView.configure(
                image: currentImage,
                fallbackView: fallbackUIView,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: 0,
                showsDelayedLoadingSpinner: showCurrentSpinner,
                loadingSpinnerDelay: delay,
                loadingSpinnerStartedAt: carriedCurrentSpinnerStart
            )
            underSheetView.configure(
                image: effectiveNeighborImage,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: CGFloat(EBookSlideGeometry.underShadeMax),
                showsDelayedLoadingSpinner: showNeighborSpinner,
                loadingSpinnerDelay: delay
            )
        } else {
            lastDestinationSheet = overSheetView
            underSheetView.configure(
                image: currentImage,
                fallbackView: fallbackUIView,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: 0,
                showsDelayedLoadingSpinner: showCurrentSpinner,
                loadingSpinnerDelay: delay,
                loadingSpinnerStartedAt: carriedCurrentSpinnerStart
            )
            overSheetView.configure(
                image: effectiveNeighborImage,
                paperColor: paperColor,
                liftAlpha: 0,
                shadeAlpha: 0,
                showsDelayedLoadingSpinner: showNeighborSpinner,
                loadingSpinnerDelay: delay
            )
        }
        if needsBoundsLayout {
            setNeedsLayout()
            layoutIfNeeded()
        }
        if kind != .rubberBand, let image = overSheetView.imageView.image,
           let renderer = prepareCurlRenderer() {
            let touch = curlTouch
            let active = touch?.hasActiveTouch == true
            let ended = active ? nil : touch?.recentEndedTouch()
            let y = active ? touch?.startY : ended?.startY
            if let surface = EBookCurlSurface(bounds: bounds, renderer: renderer, image: image,
                                              paper: rgba, startY: y ?? bounds.height * 0.5) {
                if let touch, active {
                    touch.curlTarget = surface
                    surface.currentY = touch.latestY
                } else if let ended {
                    surface.currentY = ended.endY
                }
                overSheetView.transform = .identity
                underSheetView.transform = .identity
                overSheetView.setOverlayAlphas(lift: 0, shade: 0)
                underSheetView.setOverlayAlphas(lift: 0, shade: 0)
                edgeShadowView.isHidden = true
                insertSubview(surface, aboveSubview: overSheetView)
                curlSurface = surface
            }
        }
    }

    func setChromeLabels(
        current: EBookSlideSheetLabels?,
        neighbor: EBookSlideSheetLabels?,
        direction: Int,
        kind: EBookSlideKind
    ) {
        if kind == .rubberBand {
            overSheetView.applyLabels(current)
            underSheetView.applyLabels(nil)
        } else if direction > 0 {
            overSheetView.applyLabels(current)
            underSheetView.applyLabels(neighbor)
        } else {
            underSheetView.applyLabels(current)
            overSheetView.applyLabels(neighbor)
        }
        curlSurface?.updateLabels(from: overSheetView)
        refreshCurl()
    }

    func updateNeighborChromeLabels(
        _ neighbor: EBookSlideSheetLabels?,
        direction: Int
    ) {
        guard slideLayersActive else { return }
        if direction > 0 {
            underSheetView.applyLabels(neighbor)
        } else {
            overSheetView.applyLabels(neighbor)
            curlSurface?.updateLabels(from: overSheetView)
            refreshCurl()
        }
    }

    func retireMarkReadUndoAppearance() {
        guard slideLayersActive else { return }
        for sheet in [overSheetView, underSheetView] {
            guard var labels = sheet.appliedLabels, labels.markReadCanUnmark else { continue }
            labels.retireMarkReadUndo()
            sheet.applyLabels(labels)
        }
        curlSurface?.updateLabels(from: overSheetView)
        refreshCurl()
    }

    // The compositor can move a frozen page against another snapshot or
    // the opaque chapter loading card while WebKit lays out the destination.
    private var settlingLayers: [(CALayer, String)] = []
    internal func animateCachedSettle(
        start: Double, velocity: Double?, durationMs: Double, beginTime: CFTimeInterval,
        direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind
    ) -> Bool {
        let source = direction > 0 ? overSheetView : underSheetView
        let destination = direction > 0 ? underSheetView : overSheetView
        guard let window, bounds.width > 0, slideLayersActive,
              liveUnderSheetWebView == nil,
              durationMs > 0, start < 1 else { return false }
        switch kind {
        case .sameSection:
            guard (source.hasStaticSnapshot || !source.paperView.isHidden),
                  (destination.hasStaticSnapshot || !destination.paperView.isHidden) else { return false }
        case .crossChapter:
            guard (source.hasStaticSnapshot || !source.paperView.isHidden),
                  destination.hasPendingOrVisibleLoadingSpinner,
                  !destination.paperView.isHidden else { return false }
        case .rubberBand:
            return false
        }
        guard curlSurface == nil else { return false }
        let count = max(2, Int(ceil(durationMs * 0.12)))
        let poses = (0...count).map { index in
            let progress = EBookSlideGeometry.settleProgress(
                t: Double(index) / Double(count), start: start, end: 1, velocity: velocity, duration: durationMs
            )
            return EBookSlideGeometry.slideGeometry(
                value: progress, turn: direction, reading: reading, width: bounds.width, paperLiftMax: currentPaperLiftMax
            )
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // Make both sheets and the edge visible even for a turn starting at zero.
        updatePose(progress: max(start, 0.001), direction: direction, reading: reading, kind: kind)
        let fps = Float(window.screen.maximumFramesPerSecond)
        let frameRate = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        func animate(_ layer: CALayer, _ key: String, _ values: [Double]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.preferredFrameRateRange = frameRate
            animation.duration = durationMs / 1000
            animation.beginTime = layer.convertTime(beginTime, from: nil)
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "reader.card.\(key)")
            settlingLayers.append((layer, key))
        }
        let forward = direction > 0
        let top = poses.map { Double(forward ? $0.currentX : $0.neighborX) }
        animate(overSheetView.layer, "transform.translation.x", top)
        animate(edgeShadowView.layer, "transform.translation.x", top)
        animate(underSheetView.layer, "transform.translation.x", poses.map { Double(forward ? $0.neighborX : $0.currentX) })
        let lift = (forward ? overSheetView : underSheetView).liftView
        if currentPaperLiftMax > 0 {
            lift.isHidden = false
            animate(lift.layer, "opacity", poses.map { $0.currentLift })
        }
        underSheetView.shadeView.isHidden = false
        animate(underSheetView.shadeView.layer, "opacity", poses.map { forward ? $0.neighborShade : $0.currentShade })
        let fades = poses.map { Double(EBookSlideGeometry.edgeShadowMetrics(
            pose: $0, turn: direction, reading: reading, width: bounds.width
        ).opacity) }
        edgeShadowView.setOpacityFactor(1)
        let peak = Double(edgeShadowView.layer.shadowOpacity)
        if peak > 0 {
            animate(edgeShadowView.layer, "shadowOpacity", fades.map { $0 * peak })
        }
        animate(edgeShadowView.hairlineLayer, "opacity", fades)
        return true
    }

    private func clearCachedSettle() {
        for (layer, key) in settlingLayers {
            layer.removeAnimation(forKey: "reader.card.\(key)")
        }
        settlingLayers.removeAll(keepingCapacity: true)
    }

    func updatePose(
        progress: Double,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind
    ) {
        let width = bounds.width
        if curlSurface != nil || curlPose != nil {
            guard width > 1, bounds.height > 1 else {
                curlPose = (progress, direction, reading, kind)
                // UIKit can restore the same bounds before the next layout pass.
                if curlSurface != nil { fallBackToSlide() }
                return
            }
            if curlSurface == nil { curlPose = nil }
        }
        guard width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if applyCurl(progress: progress, direction: direction, reading: reading, kind: kind) {
            CATransaction.commit()
            return
        }
        if kind == .rubberBand {
            let offsetX = EBookSlideGeometry.edgeRubberBandOffset(
                value: progress,
                turn: direction,
                reading: reading,
                width: width
            )
            overSheetView.transform = CGAffineTransform(translationX: offsetX, y: 0)
            underSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
            edgeShadowView.hideForRest()
        } else {
            let pose = EBookSlideGeometry.slideGeometry(
                value: progress,
                turn: direction,
                reading: reading,
                width: width,
                paperLiftMax: currentPaperLiftMax
            )
            if direction > 0 {
                overSheetView.transform = CGAffineTransform(translationX: pose.currentX, y: 0)
                underSheetView.transform = CGAffineTransform(translationX: pose.neighborX, y: 0)
                offsetLiveUnderSheet(by: pose.neighborX)
                overSheetView.setOverlayAlphas(lift: CGFloat(pose.currentLift), shade: CGFloat(pose.currentShade))
                underSheetView.setOverlayAlphas(lift: CGFloat(pose.neighborLift), shade: CGFloat(pose.neighborShade))
                let shouldHideUnder = pose.progress <= 0
                if underSheetView.isHidden != shouldHideUnder {
                    underSheetView.isHidden = shouldHideUnder
                }
            } else {
                underSheetView.transform = CGAffineTransform(translationX: pose.currentX, y: 0)
                overSheetView.transform = CGAffineTransform(translationX: pose.neighborX, y: 0)
                underSheetView.setOverlayAlphas(lift: CGFloat(pose.currentLift), shade: CGFloat(pose.currentShade))
                overSheetView.setOverlayAlphas(lift: CGFloat(pose.neighborLift), shade: CGFloat(pose.neighborShade))
                let shouldHideOver = pose.progress <= 0
                if overSheetView.isHidden != shouldHideOver {
                    overSheetView.isHidden = shouldHideOver
                }
            }
            edgeShadowView.applyPose(pose, turn: direction, reading: reading, width: width)
        }
        CATransaction.commit()
    }

    func updateNeighborImage(_ image: UIImage, direction: Int) {
        guard slideLayersActive else { return }
        if direction > 0 {
            restoreLiveUnderSheet()
            underSheetView.updateImage(image)
        } else {
            overSheetView.updateImage(image)
            refreshCurl(replacing: image)
        }
    }

    func revealLiveWebViewUnderneath(_ webView: EnhancedWKWebView, direction: Int) {
        guard slideLayersActive, direction > 0 else { return }
        if liveUnderSheetWebView !== webView {
            restoreLiveUnderSheet()
            liveUnderSheetWebView = webView
            originalLiveSublayerTransform = webView.layer.sublayerTransform
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        offsetLiveUnderSheet(by: underSheetView.transform.tx)
        underSheetView.setTransparentForLiveWebView(true)
        CATransaction.commit()
    }

    private func offsetLiveUnderSheet(by offset: CGFloat) {
        // Move the page and its native labels together while keeping the
        // WebView frame and the gesture's coordinate space stable.
        guard let layer = liveUnderSheetWebView?.layer else { return }
        var transform = originalLiveSublayerTransform
        transform.m41 += offset
        if !CATransform3DEqualToTransform(layer.sublayerTransform, transform) {
            layer.sublayerTransform = transform
        }
    }

    private func restoreLiveUnderSheet() {
        guard liveUnderSheetWebView != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        offsetLiveUnderSheet(by: 0)
        liveUnderSheetWebView = nil
        CATransaction.commit()
    }

    func snapshotForChainedSlide(of webView: EnhancedWKWebView) -> UIView? {
        guard liveUnderSheetWebView === webView else {
            return webView.snapshotView(afterScreenUpdates: false)
        }
        // Parallax belongs to the WKWebView's sublayer transform, outside
        // the scroll view's own viewport. Snapshot that viewport directly so
        // the last rendered frame is centered without a render-server flush.
        restoreLiveUnderSheet()
        let snapshot = webView.scrollView.snapshotView(afterScreenUpdates: false)
        if snapshot == nil {
            // The coordinator may decline to chain without a source image.
            revealLiveWebViewUnderneath(webView, direction: 1)
        }
        return snapshot
    }

    func fallbackSnapshotForLockedCover(direction: Int) -> UIView? {
        let sheet = direction > 0 ? underSheetView : overSheetView
        guard slideLayersActive, !isHidden, !sheet.isHidden else { return nil }
        return sheet.attachedFallbackSnapshot
    }

    func lockCommittedCover(direction: Int) {
        clearCachedSettle()
        endCurl()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeShadowView.hideForRest()
        offsetLiveUnderSheet(by: 0)
        if direction > 0 {
            overSheetView.configureLoadingSpinner(active: false)
            overSheetView.isHidden = true
            overSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
            underSheetView.isHidden = false
            underSheetView.transform = .identity
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
        } else {
            underSheetView.configureLoadingSpinner(active: false)
            underSheetView.isHidden = true
            underSheetView.transform = .identity
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
            overSheetView.isHidden = false
            overSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
        }
        CATransaction.commit()
    }

    func hideSlideLayers() {
        clearCachedSettle()
        endCurl()
        slideLayersActive = false
        lastDestinationSheet = nil
        restoreLiveUnderSheet()
        currentPaperLiftMax = 0
        underSheetView.isHidden = true
        underSheetView.transform = .identity
        underSheetView.applyLabels(nil)
        underSheetView.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0)
        overSheetView.isHidden = true
        overSheetView.transform = .identity
        overSheetView.applyLabels(nil)
        overSheetView.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0)
        edgeShadowView.hideForRest()
        if curtainImageView.isHidden {
            isHidden = true
        }
    }

    func resetAndHide() {
        curtainImageView.isHidden = true
        curtainImageView.image = nil
        hideSlideLayers()
        isHidden = true
    }
}
#endif
