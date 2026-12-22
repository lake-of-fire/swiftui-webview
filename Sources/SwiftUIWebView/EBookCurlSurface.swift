#if os(iOS)
import UIKit
import Metal
import OSLog

/// An on-demand, transparent surface above the same static or live under-sheet.
/// No recognizer, timer, navigation callback or independent progress state.
@MainActor
final class EBookCurlSurface: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private struct RenderedLabelsSignature: Equatable {
        let labels: EBookSlideSheetLabels?
        let boundsSize: CGSize
        let scale: CGFloat
        let userInterfaceStyle: UIUserInterfaceStyle
    }

    private let renderer: CurlRenderer
    private let paper: SIMD4<Float>
    private let startY: CGFloat
    private var page: MTLTexture
    private var labels: MTLTexture?
    private var labelBounds = SIMD4<Float>.zero
    private var lastRenderedLabelsSignature: RenderedLabelsSignature?
    private var previousTime: CFTimeInterval = 0
#if !targetEnvironment(simulator)
    private var pendingReveal: CFTimeInterval?
#endif
    var currentY: CGFloat
    var hasRenderedLabels: Bool { labels != nil }
    // Tests can observe actual submissions without running another render loop.
    var observeSubmission: ((CAMetalDrawable, MTLCommandBuffer) -> Void)?

    init?(bounds: CGRect, renderer: CurlRenderer, image: UIImage, paper: EBookSlideRGBA, startY: CGFloat) {
        guard bounds.width > 1, bounds.height > 1, let page = renderer.textures.load(image) else { return nil }
        self.renderer = renderer
        self.page = page
        self.paper = SIMD4(Float(paper.r), Float(paper.g), Float(paper.b), Float(paper.luma))
        self.startY = startY
        currentY = startY
        super.init(frame: bounds)
        isUserInteractionEnabled = false
        isOpaque = false
        isHidden = true
        metal.device = renderer.device
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = false
        metal.colorspace = CGColorSpace(name: paper.isDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
        metal.drawableSize = CGSize(width: page.width, height: page.height)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func replacePage(_ image: UIImage) -> Bool {
        guard let updated = renderer.textures.load(image) else { return false }
        page = updated
        metal.drawableSize = CGSize(width: page.width, height: page.height)
        return true
    }

    // Pack only the page-owned labels into two short strips. Never capture
    // the reader root, a lookup popover, the WKWebView or its backing layer.
    func updateLabels(from sheet: SlideSheetLayerView) {
        let top = [sheet.topPrimaryLabel, sheet.topSecondaryLabel].filter { !$0.isHidden }
        let bottom = [sheet.bottomPercentLabel, sheet.markReadContainerView].filter { !$0.isHidden }
        let views: [UIView] = top + bottom
        let signature = RenderedLabelsSignature(
            labels: sheet.appliedLabels,
            boundsSize: bounds.size,
            scale: window?.screen.scale ?? traitCollection.displayScale,
            userInterfaceStyle: traitCollection.userInterfaceStyle
        )
        let canCache = sheet.appliedLabels != nil || views.isEmpty
        if canCache, lastRenderedLabelsSignature == signature {
            return
        }
        lastRenderedLabelsSignature = nil
        labels = nil
        labelBounds = .zero
        guard !views.isEmpty else {
            lastRenderedLabelsSignature = canCache ? signature : nil
            return
        }
        guard bounds.width > 0, bounds.height > 0,
              views.allSatisfy({ !$0.bounds.isEmpty }) else { return }
        // The slide face is hosted SwiftUI. Resolve a changed Mark/Undo state
        // before freezing it, even if the stationary sheet has no layout pass due.
        if !sheet.markReadContainerView.isHidden {
            sheet.markReadHost?.view.layoutIfNeeded()
        }
        let width = min(bounds.width, ceil(views.map { $0.bounds.width }.max() ?? 0) + 2)
        let x = (bounds.width - width) * 0.5
        let stripHeight = ceil(max(top.map { $0.frame.maxY }.max() ?? 0,
                              bottom.map { bounds.height - $0.frame.minY }.max() ?? 0)) + 1
        // In a short landscape or split window, the strips can overlap.
        // Packing the entire height makes the shader’s two halves contiguous.
        let height = min(stripHeight, bounds.height / 2)
        guard width > 0, height > 0 else { return }
        let format = UIGraphicsImageRendererFormat()
        if signature.scale > 0 { format.scale = signature.scale }
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: 2 * height), format: format).image { context in
            for view in views {
                let shift = view.frame.midY > bounds.midY ? bounds.height - 2 * height : 0
                context.cgContext.saveGState()
                context.cgContext.translateBy(x: view.frame.minX - x, y: view.frame.minY - shift)
                context.cgContext.setAlpha(view.alpha)
                view.layer.render(in: context.cgContext)
                context.cgContext.restoreGState()
            }
        }
        labels = renderer.textures.load(image)
        if labels != nil {
            labelBounds = SIMD4(Float(x), Float(width), Float(bounds.height - height), Float(height * 2))
            lastRenderedLabelsSignature = canCache ? signature : nil
        }
    }

    func draw(amount: Double, rtl: Bool, incoming: Bool = false) -> Bool {
        guard bounds.width > 1, bounds.height > 1 else { return false }
        let firstRequest = isHidden ? CACurrentMediaTime() : nil
        let fold = CurlFold(size: bounds.size, amount: amount, startY: startY, currentY: currentY, incoming: incoming)
        let frame = CurlRenderer.Frame(
            geometry: SIMD4(fold.normal.x, fold.normal.y, fold.tangent, fold.radius),
            viewport: SIMD4(Float(bounds.width), Float(bounds.height), rtl ? -1 : 1, Float(bounds.width) / Float(page.width)),
            paper: paper, chrome: labelBounds
        )
        // Keep the UIKit handoff ordered. Switching to asynchronous presentation
        // before the first drawable is visible lets a later submission overtake it.
#if targetEnvironment(simulator)
        let revealing = isHidden
#else
        if let firstRequest { pendingReveal = firstRequest }
        let revealing = isHidden || (window != nil && pendingReveal != nil)
#endif
        if metal.presentsWithTransaction != revealing {
            metal.presentsWithTransaction = revealing
        }
        guard let drawable = metal.nextDrawable(),
              let buffer = renderer.encode(page: page, labels: labels, frame: frame, target: drawable.texture) else { return false }
        let now = CACurrentMediaTime()
        if previousTime > 0 {
            os_signpost(.event, log: CurlMetrics.log, name: "Frame interval", "%.2f ms", (now - previousTime) * 1000)
        }
        previousTime = now
#if targetEnvironment(simulator)
        if let requested = firstRequest {
            buffer.addCompletedHandler { _ in
                os_signpost(.event, log: CurlMetrics.log, name: "First GPU completion (simulator)", "%.2f ms", (CACurrentMediaTime() - requested) * 1000)
            }
        }
#else
        if let requested = pendingReveal {
            drawable.addPresentedHandler { [weak self] drawable in
                let presented = drawable.presentedTime
                guard presented >= requested else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.pendingReveal == requested else { return }
                    self.pendingReveal = nil
                    os_signpost(.event, log: CurlMetrics.log, name: "First frame", "%.2f ms", (presented - requested) * 1000)
                }
            }
        }
#endif
        observeSubmission?(drawable, buffer)
        if revealing {
            buffer.commit()
            buffer.waitUntilScheduled()
            drawable.present()
        } else {
            buffer.present(drawable)
            buffer.commit()
        }
        isHidden = false
        return true
    }
}
#endif
