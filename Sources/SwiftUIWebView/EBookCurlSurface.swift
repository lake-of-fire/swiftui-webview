#if DEBUG && os(iOS)
import UIKit
import Metal
import OSLog

/// An on-demand, transparent surface above the same static or live under-sheet.
/// No recognizer, timer, navigation callback or independent progress state.
@MainActor
final class EBookCurlSurface: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private let renderer: CurlRenderer
    private let paper: SIMD4<Float>
    private let startY: CGFloat
    private var page: MTLTexture
    private var labels: MTLTexture?
    private var labelBounds = SIMD4<Float>.zero
    private var previousTime: CFTimeInterval = 0
    var currentY: CGFloat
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
        labels = nil
        labelBounds = .zero
        let top = [sheet.topPrimaryLabel, sheet.topSecondaryLabel].filter { !$0.isHidden }
        let bottom = [sheet.bottomPercentLabel, sheet.markReadContainerView].filter { !$0.isHidden }
        let views: [UIView] = top + bottom
        guard !views.isEmpty else { return }
        let width = min(bounds.width, ceil(views.map { $0.bounds.width }.max() ?? 0) + 2)
        let x = (bounds.width - width) * 0.5
        let height = ceil(max(top.map { $0.frame.maxY }.max() ?? 0,
                              bottom.map { bounds.height - $0.frame.minY }.max() ?? 0)) + 1
        guard width > 0, height * 2 <= bounds.height else { return }
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: 2 * height)).image { context in
            for view in views {
                let shift = view.frame.midY > bounds.midY ? bounds.height - 2 * height : 0
                context.cgContext.saveGState()
                context.cgContext.translateBy(x: view.frame.minX - x, y: view.frame.minY - shift)
                view.layer.render(in: context.cgContext)
                context.cgContext.restoreGState()
            }
        }
        labels = renderer.textures.load(image)
        if labels != nil { labelBounds = SIMD4(Float(x), Float(width), Float(bounds.height - height), Float(height * 2)) }
    }

    func draw(amount: Double, rtl: Bool, incoming: Bool = false) -> Bool {
        let firstRequest = previousTime == 0 ? CACurrentMediaTime() : nil
        let fold = CurlFold(size: bounds.size, amount: amount, startY: startY, currentY: currentY, incoming: incoming)
        let frame = CurlRenderer.Frame(
            geometry: SIMD4(fold.normal.x, fold.normal.y, fold.tangent, fold.radius),
            viewport: SIMD4(Float(bounds.width), Float(bounds.height), rtl ? -1 : 1, Float(bounds.width) / Float(page.width)),
            paper: paper, chrome: labelBounds
        )
        // The first visible drawable must join the transaction that hides the
        // static UIKit sheet. Later frames can present independently.
        let revealing = isHidden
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
        if let requested = firstRequest {
#if targetEnvironment(simulator)
            buffer.addCompletedHandler { _ in
                os_signpost(.event, log: CurlMetrics.log, name: "First GPU completion (simulator)", "%.2f ms", (CACurrentMediaTime() - requested) * 1000)
            }
#else
            drawable.addPresentedHandler { drawable in
                guard drawable.presentedTime >= requested else {
                    os_signpost(.event, log: CurlMetrics.log, name: "First drawable dropped")
                    return
                }
                os_signpost(.event, log: CurlMetrics.log, name: "First frame", "%.2f ms", (drawable.presentedTime - requested) * 1000)
            }
#endif
        }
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
