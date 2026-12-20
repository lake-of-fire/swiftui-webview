#if os(macOS)
import AppKit
import QuartzCore

internal extension NSColor {
    static func manabiSlideColor(fromCSS raw: String?) -> NSColor? {
        guard let rgba = EBookSlideGeometry.parseCSSColor(raw) else { return nil }
        return manabiSlideColor(from: rgba)
    }

    static func manabiSlideColor(from rgba: EBookSlideRGBA) -> NSColor {
        if rgba.isDisplayP3 {
            return NSColor(displayP3Red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
        }
        return NSColor(srgbRed: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
    }

    func manabiResolvedPaperLuma(appearance: NSAppearance?) -> Double {
        var resolved = self
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = self.usingColorSpace(.sRGB) ?? self
            }
        } else {
            resolved = self.usingColorSpace(.sRGB) ?? self
        }
        if let srgb = resolved.usingColorSpace(.sRGB) {
            return 0.2126 * Double(srgb.redComponent) + 0.7152 * Double(srgb.greenComponent) + 0.0722 * Double(srgb.blueComponent)
        }
        return 1.0
    }
}

private func makeSlideLayerDisabledActions() -> [String: CAAction] {
    [
        "position": NSNull(),
        "bounds": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "backgroundColor": NSNull(),
        "colors": NSNull(),
        "locations": NSNull(),
    ]
}

internal final class SlideSheetCALayer: CALayer {
    let paperLayer = CALayer()
    let imageLayer = CALayer()
    let liftLayer = CALayer()
    let shadeLayer = CALayer()

    override init() {
        super.init()
        let disabled = makeSlideLayerDisabledActions()
        actions = disabled
        masksToBounds = false

        paperLayer.actions = disabled
        imageLayer.actions = disabled
        imageLayer.contentsGravity = .resize
        liftLayer.actions = disabled
        liftLayer.backgroundColor = NSColor.white.cgColor
        liftLayer.opacity = 0
        shadeLayer.actions = disabled
        shadeLayer.backgroundColor = NSColor.black.cgColor
        shadeLayer.opacity = 0

        addSublayer(paperLayer)
        addSublayer(imageLayer)
        addSublayer(liftLayer)
        addSublayer(shadeLayer)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func layoutSublayers(to size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        bounds = rect
        position = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        paperLayer.frame = rect
        imageLayer.frame = rect
        liftLayer.frame = rect
        shadeLayer.frame = rect
    }

    func configure(
        image: NSImage?,
        paperColor: NSColor,
        liftAlpha: Float = 0,
        shadeAlpha: Float = 0,
        backingScale: CGFloat
    ) {
        paperLayer.backgroundColor = paperColor.cgColor
        if let image {
            let scale = image.recommendedLayerContentsScale(backingScale)
            imageLayer.contentsScale = scale
            imageLayer.contents = image.layerContents(forContentsScale: scale)
            imageLayer.isHidden = false
        } else {
            imageLayer.contents = nil
            imageLayer.isHidden = true
        }
        liftLayer.opacity = liftAlpha
        shadeLayer.opacity = shadeAlpha
    }

    func updateImage(_ image: NSImage, backingScale: CGFloat) {
        let scale = image.recommendedLayerContentsScale(backingScale)
        imageLayer.contentsScale = scale
        imageLayer.contents = image.layerContents(forContentsScale: scale)
        imageLayer.isHidden = false
    }
}

internal final class SlideEdgeShadowCALayer: CAGradientLayer {
    internal let hairlineLayer = CALayer()
    private var currentIsLeftSide: Bool?
    private var currentIsNearBlackPaper: Bool = false

    override init() {
        super.init()
        let disabled = makeSlideLayerDisabledActions()
        actions = disabled
        startPoint = CGPoint(x: 0, y: 0.5)
        endPoint = CGPoint(x: 1, y: 0.5)
        hairlineLayer.actions = disabled
        addSublayer(hairlineLayer)
        setSide(isLeftSide: false, isNearBlackPaper: false)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        let scale = max(1, contentsScale)
        let hairlineWidth = 1.0 / scale
        hairlineLayer.contentsScale = scale
        let isLeft = currentIsLeftSide ?? false
        hairlineLayer.frame = CGRect(
            x: isLeft ? max(0, bounds.width - hairlineWidth) : 0,
            y: 0,
            width: hairlineWidth,
            height: bounds.height
        )
    }

    func setSide(isLeftSide: Bool, isNearBlackPaper: Bool? = nil) {
        let nearBlack = isNearBlackPaper ?? currentIsNearBlackPaper
        guard currentIsLeftSide != isLeftSide || currentIsNearBlackPaper != nearBlack else { return }
        currentIsLeftSide = isLeftSide
        currentIsNearBlackPaper = nearBlack
        hairlineLayer.backgroundColor = NSColor(white: 0.5, alpha: nearBlack ? 0.26 : 0.22).cgColor
        let strong: CGColor
        let mid: CGColor
        let clear = NSColor.clear.cgColor
        let leftLocations: [NSNumber]
        let rightLocations: [NSNumber]
        if nearBlack {
            strong = NSColor.white.withAlphaComponent(0.045).cgColor
            mid = NSColor.clear.cgColor
            leftLocations = [0.0, 0.94, 1.0]
            rightLocations = [0.0, 0.06, 1.0]
        } else {
            strong = NSColor.black.withAlphaComponent(0.16).cgColor
            mid = NSColor.black.withAlphaComponent(0.05).cgColor
            leftLocations = [0.0, 0.55, 1.0]
            rightLocations = [0.0, 0.45, 1.0]
        }
        if isLeftSide {
            colors = [clear, mid, strong]
            locations = leftLocations
        } else {
            colors = [strong, mid, clear]
            locations = rightLocations
        }
        layoutSublayers()
    }
}

@MainActor
internal final class SlideTransitionOverlayNSView: NSView, EBookSlideOverlayControlling {
    let underSheetLayer = SlideSheetCALayer()
    let overSheetLayer = SlideSheetCALayer()
    let edgeShadowLayer = SlideEdgeShadowCALayer()
    let curtainLayer = CALayer()
    let spinnerView = NSProgressIndicator()

    private var currentCurtainImage: NSImage?
    private var spinnerFollowsOverSheet: Bool?
    private var slideLayersActive = false
    private var currentPaperLiftMax: Double = 0
    private var underTranslateX: CGFloat = 0
    private var overTranslateX: CGFloat = 0
    private var shadowTranslateX: CGFloat = 0

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var curtainImage: NSImage? { currentCurtainImage }
    var isCurtainHidden: Bool { curtainLayer.isHidden }

    private var effectiveBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let rootLayer = layer ?? CALayer()
        if layer == nil {
            layer = rootLayer
        }
        let disabled = makeSlideLayerDisabledActions()
        rootLayer.masksToBounds = true
        rootLayer.actions = disabled
        isHidden = true

        underSheetLayer.isHidden = true
        underSheetLayer.zPosition = 10
        overSheetLayer.isHidden = true
        overSheetLayer.zPosition = 30
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        edgeShadowLayer.zPosition = 40

        curtainLayer.actions = disabled
        curtainLayer.contentsGravity = .resize
        curtainLayer.isHidden = true
        curtainLayer.zPosition = 50

        spinnerView.wantsLayer = true
        spinnerView.style = .spinning
        spinnerView.controlSize = .small
        spinnerView.isDisplayedWhenStopped = false
        spinnerView.isHidden = true
        spinnerView.layer?.zPosition = 15

        // Fixed z-order: underSheetLayer < overSheetLayer < edgeShadowLayer < curtainLayer
        rootLayer.addSublayer(underSheetLayer)
        rootLayer.addSublayer(overSheetLayer)
        rootLayer.addSublayer(edgeShadowLayer)
        rootLayer.addSublayer(curtainLayer)
        addSubview(spinnerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        edgeShadowLayer.contentsScale = scale
        edgeShadowLayer.layoutSublayers()
        if let image = currentCurtainImage {
            let cs = image.recommendedLayerContentsScale(scale)
            curtainLayer.contentsScale = cs
            curtainLayer.contents = image.layerContents(forContentsScale: cs)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutSlideLayers()
    }

    private func layoutSlideLayers() {
        let size = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.frame = CGRect(origin: .zero, size: size)
        underSheetLayer.transform = CATransform3DIdentity
        underSheetLayer.layoutSublayers(to: size)
        overSheetLayer.transform = CATransform3DIdentity
        overSheetLayer.layoutSublayers(to: size)
        edgeShadowLayer.transform = CATransform3DIdentity
        edgeShadowLayer.bounds = CGRect(x: 0, y: 0, width: EBookSlideGeometry.edgeShadowWidth, height: size.height)
        edgeShadowLayer.position = CGPoint(x: EBookSlideGeometry.edgeShadowWidth * 0.5, y: size.height * 0.5)
        edgeShadowLayer.layoutSublayers()
        if slideLayersActive {
            underSheetLayer.transform = CATransform3DMakeTranslation(underTranslateX, 0, 0)
            overSheetLayer.transform = CATransform3DMakeTranslation(overTranslateX, 0, 0)
            edgeShadowLayer.transform = CATransform3DMakeTranslation(shadowTranslateX, 0, 0)
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    private func positionSpinnerIfActive() {
        guard let followsOver = spinnerFollowsOverSheet else { return }
        let sheetX = followsOver ? overTranslateX : underTranslateX
        let spinnerSize = CGSize(width: 20, height: 20)
        spinnerView.frame = CGRect(
            x: sheetX + (bounds.width - spinnerSize.width) * 0.5,
            y: (bounds.height - spinnerSize.height) * 0.5,
            width: spinnerSize.width,
            height: spinnerSize.height
        )
    }

    func showCurtain(_ image: NSImage) {
        currentCurtainImage = image
        let scale = effectiveBackingScale
        let cs = image.recommendedLayerContentsScale(scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.frame = bounds
        curtainLayer.contentsScale = cs
        curtainLayer.contents = image.layerContents(forContentsScale: cs)
        curtainLayer.isHidden = false
        CATransaction.commit()
        isHidden = false
    }

    func hideCurtain() {
        currentCurtainImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        curtainLayer.contents = nil
        CATransaction.commit()
        if !slideLayersActive {
            isHidden = true
        }
    }

    func restoreCurtainOverSlideLayers() {
        guard currentCurtainImage != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = false
        CATransaction.commit()
        isHidden = false
    }

    func beginSlide(
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        currentImage: NSImage?,
        currentFallbackView _: AnyObject? = nil,
        neighborImage: NSImage?,
        paperColor rgba: EBookSlideRGBA,
        paperLiftMax: Double,
        isNearBlackPaper: Bool
    ) {
        let paperColor = NSColor.manabiSlideColor(from: rgba)
        let scale = effectiveBackingScale
        currentPaperLiftMax = paperLiftMax
        slideLayersActive = true
        underTranslateX = 0
        overTranslateX = 0
        shadowTranslateX = 0
        spinnerFollowsOverSheet = nil
        spinnerView.stopAnimation(nil)
        spinnerView.isHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        underSheetLayer.isHidden = false
        overSheetLayer.isHidden = false
        edgeShadowLayer.isHidden = (kind == .rubberBand)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.contentsScale = scale
        edgeShadowLayer.setSide(
            isLeftSide: reading == .rtl,
            isNearBlackPaper: isNearBlackPaper
        )
        edgeShadowLayer.layoutSublayers()

        let effectiveNeighborImage: NSImage? = (kind == .sameSection) ? neighborImage : nil
        if kind == .rubberBand {
            underSheetLayer.configure(image: nil, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            overSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        } else if direction > 0 {
            overSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            underSheetLayer.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: Float(EBookSlideGeometry.underShadeMax), backingScale: scale)
            if kind == .crossChapter {
                spinnerFollowsOverSheet = false
            }
        } else {
            underSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            overSheetLayer.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            if kind == .crossChapter {
                spinnerFollowsOverSheet = true
            }
        }
        CATransaction.commit()

        isHidden = false
        layoutSlideLayers()
        if let followsOver = spinnerFollowsOverSheet {
            spinnerView.appearance = NSAppearance(named: (isNearBlackPaper || rgba.luma < 0.35) ? .darkAqua : .aqua)
            spinnerView.layer?.zPosition = followsOver ? 35 : 15
            spinnerView.isHidden = false
            spinnerView.startAnimation(nil)
        }
    }

    func updatePose(
        progress: Double,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind
    ) {
        let width = bounds.width
        guard width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if kind == .rubberBand {
            let offsetX = EBookSlideGeometry.edgeRubberBandOffset(
                value: progress,
                turn: direction,
                reading: reading,
                width: width
            )
            overTranslateX = offsetX
            underTranslateX = 0
            overSheetLayer.transform = CATransform3DMakeTranslation(offsetX, 0, 0)
            underSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            underSheetLayer.liftLayer.opacity = 0
            overSheetLayer.shadeLayer.opacity = 0
            underSheetLayer.shadeLayer.opacity = 0
            edgeShadowLayer.opacity = 0
        } else {
            let pose = EBookSlideGeometry.slideGeometry(
                value: progress,
                turn: direction,
                reading: reading,
                width: width,
                paperLiftMax: currentPaperLiftMax
            )
            if direction > 0 {
                overTranslateX = pose.currentX
                underTranslateX = pose.neighborX
                overSheetLayer.transform = CATransform3DMakeTranslation(pose.currentX, 0, 0)
                underSheetLayer.transform = CATransform3DMakeTranslation(pose.neighborX, 0, 0)
                overSheetLayer.liftLayer.opacity = Float(pose.currentLift)
                underSheetLayer.liftLayer.opacity = Float(pose.neighborLift)
                overSheetLayer.shadeLayer.opacity = Float(pose.currentShade)
                underSheetLayer.shadeLayer.opacity = Float(pose.neighborShade)
                let shouldHideUnder = pose.progress <= 0
                if underSheetLayer.isHidden != shouldHideUnder {
                    underSheetLayer.isHidden = shouldHideUnder
                }
            } else {
                underTranslateX = pose.currentX
                overTranslateX = pose.neighborX
                underSheetLayer.transform = CATransform3DMakeTranslation(pose.currentX, 0, 0)
                overSheetLayer.transform = CATransform3DMakeTranslation(pose.neighborX, 0, 0)
                underSheetLayer.liftLayer.opacity = Float(pose.currentLift)
                overSheetLayer.liftLayer.opacity = Float(pose.neighborLift)
                underSheetLayer.shadeLayer.opacity = Float(pose.currentShade)
                overSheetLayer.shadeLayer.opacity = Float(pose.neighborShade)
                let shouldHideOver = pose.progress <= 0
                if overSheetLayer.isHidden != shouldHideOver {
                    overSheetLayer.isHidden = shouldHideOver
                }
            }
            let shadow = EBookSlideGeometry.edgeShadowMetrics(
                pose: pose,
                turn: direction,
                reading: reading,
                width: width
            )
            if shadow.visible {
                if edgeShadowLayer.isHidden {
                    edgeShadowLayer.isHidden = false
                }
                edgeShadowLayer.setSide(isLeftSide: shadow.isLeftSide)
                shadowTranslateX = shadow.x
                edgeShadowLayer.transform = CATransform3DMakeTranslation(shadow.x, 0, 0)
                edgeShadowLayer.opacity = shadow.opacity
            } else {
                if edgeShadowLayer.opacity != 0 {
                    edgeShadowLayer.opacity = 0
                }
                if !edgeShadowLayer.isHidden {
                    edgeShadowLayer.isHidden = true
                }
            }
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    func updateNeighborImage(_ image: NSImage, direction: Int) {
        guard slideLayersActive else { return }
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if direction > 0 {
            underSheetLayer.updateImage(image, backingScale: scale)
        } else {
            overSheetLayer.updateImage(image, backingScale: scale)
        }
        CATransaction.commit()
    }

    func lockCommittedCover(direction: Int) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        overTranslateX = 0
        underTranslateX = 0
        shadowTranslateX = 0
        if direction > 0 {
            overSheetLayer.isHidden = true
            overSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            underSheetLayer.isHidden = false
            underSheetLayer.transform = CATransform3DIdentity
            underSheetLayer.liftLayer.opacity = 0
            underSheetLayer.shadeLayer.opacity = 0
        } else {
            underSheetLayer.isHidden = true
            underSheetLayer.transform = CATransform3DIdentity
            underSheetLayer.liftLayer.opacity = 0
            overSheetLayer.isHidden = false
            overSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            overSheetLayer.shadeLayer.opacity = 0
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    func hideSlideLayers() {
        slideLayersActive = false
        currentPaperLiftMax = 0
        underTranslateX = 0
        overTranslateX = 0
        shadowTranslateX = 0
        spinnerFollowsOverSheet = nil
        spinnerView.stopAnimation(nil)
        spinnerView.isHidden = true
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underSheetLayer.isHidden = true
        underSheetLayer.transform = CATransform3DIdentity
        underSheetLayer.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        overSheetLayer.isHidden = true
        overSheetLayer.transform = CATransform3DIdentity
        overSheetLayer.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        CATransaction.commit()
        if curtainLayer.isHidden {
            isHidden = true
        }
    }

    func resetAndHide() {
        currentCurtainImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        curtainLayer.contents = nil
        CATransaction.commit()
        hideSlideLayers()
        isHidden = true
    }
}
#endif
