#if DEBUG && os(iOS)
import UIKit
import MetalKit

/// An on-demand, transparent surface above the same static or live under-sheet.
/// No recognizer, timer, navigation callback or independent progress state.
@MainActor
final class EBookCurlSurface: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private let renderer: CurlRenderer
    private let paper: SIMD4<Float>
    private let startY: CGFloat
    private let page: MTLTexture
    var currentY: CGFloat

    init?(bounds: CGRect, image: UIImage, paper color: UIColor, startY: CGFloat) {
        guard let renderer = CurlRenderer(), let pixels = image.cgImage,
              let page = try? MTKTextureLoader(device: renderer.device).newTexture(
                cgImage: pixels, options: [.SRGB: false]
              ) else { return nil }
        self.renderer = renderer
        self.page = page
        self.startY = startY
        currentY = startY
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, alpha: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &alpha)
        paper = SIMD4(Float(r), Float(g), Float(b), Float(0.2126 * r + 0.7152 * g + 0.0722 * b))
        super.init(frame: bounds)
        isUserInteractionEnabled = false
        isOpaque = false
        isHidden = true
        metal.device = renderer.device
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = false
        metal.colorspace = pixels.colorSpace
        metal.drawableSize = CGSize(width: page.width, height: page.height)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func draw(amount: Double, rtl: Bool) -> Bool {
        let fold = CurlFold(size: bounds.size, amount: amount, startY: startY, currentY: currentY)
        let frame = CurlRenderer.Frame(
            geometry: SIMD4(fold.normal.x, fold.normal.y, fold.tangent, fold.radius),
            viewport: SIMD4(Float(bounds.width), Float(bounds.height), rtl ? -1 : 1, Float(bounds.width) / Float(page.width)),
            paper: paper
        )
        metal.presentsWithTransaction = isHidden
        guard let drawable = metal.nextDrawable(),
              let buffer = renderer.encode(page: page, frame: frame, target: drawable.texture) else { return false }
        if isHidden {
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
