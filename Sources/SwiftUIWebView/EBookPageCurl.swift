#if os(iOS)
import UIKit
import MetalKit
import OSLog

public enum EBookPageCurlPreference {
    public static let key = "ebookPageCurlEnabled"
    public static let legacyKey = "debug.ebookPageCurl"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: key) != nil {
            return defaults.bool(forKey: key)
        }
        return defaults.bool(forKey: legacyKey)
    }

    public static var isEnabled: Bool {
        isEnabled(in: .standard)
    }

    public static func migrateLegacyPreferenceIfNeeded(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: legacyKey) != nil else { return }
        if defaults.object(forKey: key) == nil {
            defaults.set(defaults.bool(forKey: legacyKey), forKey: key)
        }
        defaults.removeObject(forKey: legacyKey)
    }
}

enum CurlMetrics {
    static let log = OSLog(subsystem: "io.manabi.reader", category: "PageCurl")
}

// The top sheet is always bound on the reading side. A previous-page turn
// unrolls the incoming sheet over the current one, reversing the same curve.
struct CurlFold {
    let normal: SIMD2<Float>
    let tangent: Float
    let radius: Float

    init(size: CGSize, amount: Double, startY: CGFloat, currentY: CGFloat, incoming: Bool = false) {
        let width = max(1, Float(size.width)), height = max(1, Float(size.height))
        let t = Float(min(1, max(0, amount)))
        let grab = min(1, max(-1, 2 * Float(startY) / height - 1))
        let steering = Float(startY - currentY) / height
        let lift = sin(Float.pi * t)
        // Limit the corner lead on tall/narrow windows and flatten at the
        // spine. The extreme point is the grabbed corner, not the page centre.
        // An incoming sheet unfolds from the opposite edge. Reverse the
        // corner bias only. The reflected free edge moves against the normal.
        let corner = incoming ? -grab : grab
        let slope = min(0.52, max(-0.52, 0.38 * corner + 0.85 * steering))
            * min(1, 1.6 * width / height) * min(1, lift * 4) * (1 - t)
        let n = SIMD2<Float>(1, slope) / sqrt(1 + slope * slope)
        normal = n
        radius = max(0.01, width * (0.086 - 0.024 * abs(grab)) * min(1, lift * 2.8))
        let farCorner = width * n.x + height * max(0, n.y)
        let span = width * n.x + height * abs(n.y)
        // Beyond the half cylinder the sheet doubles back. Accounting for
        // the arc length pins its loose edge to the drag before it accelerates
        // offscreen near completion.
        tangent = farCorner - 0.5 * (span * t * (1 + t * t) + Float.pi * radius)
    }
}

// A texture is usable only for the exact UIImage accepted by the slide ring.
// An evicted upload cannot publish into a replacement, even for the same page.
@MainActor
final class CurlTextures {
    // The loader has finished writing before its callback. We only sample
    // this texture after the handoff, and never expose a writable alias.
    private struct Upload: @unchecked Sendable {
        let texture: MTLTexture?
    }

    private struct Slot {
        let image: UIImage
        let entryID: UInt64
        let request = UUID()
        var texture: MTLTexture?

        // Some Metal implementations report zero or less than one RGBA8
        // image. Keep the same reservation before and after the upload.
        var byteCost: Int {
            guard let pixels = image.cgImage else { return 0 }
            return max(pixels.width * pixels.height * 4, texture?.allocatedSize ?? 0)
        }
    }
    private var slots: [Slot] = []
    private var uploading = false
    private let loader: MTKTextureLoader
    fileprivate var onFirstReady: ((MTLTexture) -> Void)?
    static let byteBudget = 64 * 1024 * 1024
    private let budget: Int
    var count: Int { slots.count }
    var bytes: Int { slots.reduce(0) { $0 + ($1.texture == nil ? 0 : $1.byteCost) } }

    init(device: MTLDevice, budget: Int? = nil) {
        loader = MTKTextureLoader(device: device)
        self.budget = budget ?? Self.byteBudget
    }

    func discard(_ ids: [UInt64]? = nil) {
        if let ids { slots.removeAll { ids.contains($0.entryID) } }
        else { slots.removeAll() }
    }

    func texture(for image: UIImage) -> MTLTexture? {
        slots.first { $0.image === image }?.texture
    }

    // Reconcile the entire window before uploading. Sliding back one page
    // should retain both shared textures, regardless of their insertion order.
    func prepareWindow(_ pages: [(image: UIImage, entryID: UInt64)]) {
        let previous = slots
        slots = pages.prefix(3).compactMap { page in
            guard page.image.cgImage != nil else { return nil }
            return previous.first { $0.entryID == page.entryID && $0.image === page.image }
                ?? Slot(image: page.image, entryID: page.entryID)
        }
        trimToBudget()
        uploadNext()
    }

    private func trimToBudget() {
        var remaining = budget
        for (index, slot) in slots.enumerated() {
            let cost = slot.byteCost
            if cost > remaining {
                slots.removeSubrange(index...)
                return
            }
            remaining -= cost
        }
    }

    // At most one upload is outstanding even across repeated generation
    // changes. An evicted request can finish but cannot publish its result.
    private func uploadNext() {
        guard !uploading, let next = slots.first(where: { $0.texture == nil }),
              let cgImage = next.image.cgImage else { return }
        uploading = true
        let request = next.request
        let id = OSSignpostID(log: CurlMetrics.log)
        os_signpost(.begin, log: CurlMetrics.log, name: "Texture upload", signpostID: id)
        loader.newTexture(cgImage: cgImage, options: [.SRGB: false]) { [weak self] texture, _ in
            let upload = Upload(texture: texture)
            os_signpost(.end, log: CurlMetrics.log, name: "Texture upload", signpostID: id)
            Task { @MainActor in
                guard let self else { return }
                self.uploading = false
                defer { self.uploadNext() }
                guard let slot = self.slots.firstIndex(where: { $0.request == request }) else { return }
                guard let texture = upload.texture else {
                    self.slots.remove(at: slot)
                    return
                }
                self.slots[slot].texture = texture
                self.trimToBudget()
                if self.slots.indices.contains(slot) {
                    self.onFirstReady?(texture)
                    self.onFirstReady = nil
                }
                os_signpost(.event, log: CurlMetrics.log, name: "Resident texture bytes", "%d", self.bytes)
            }
        }
    }

    // A just-promoted or freshly enabled page can predate texture preparation.
    // Never wait for WebKit or capture the live hierarchy on this path.
    func load(_ image: UIImage) -> MTLTexture? {
        if let prepared = texture(for: image) { return prepared }
        guard let cgImage = image.cgImage else { return nil }
        return try? loader.newTexture(cgImage: cgImage, options: [.SRGB: false])
    }
}

@MainActor
final class CurlRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let textures: CurlTextures
    static let sharedPipeline: MTLRenderPipelineState? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        do {
            let library = try device.makeLibrary(source: shader, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "curlVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "curlFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            Logger(subsystem: "io.manabi.reader", category: "PageCurl").error("Pipeline failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }()

    init?() {
        guard let pipeline = Self.sharedPipeline, let queue = pipeline.device.makeCommandQueue() else { return nil }
        self.pipeline = pipeline
        device = pipeline.device
        self.queue = queue
        textures = CurlTextures(device: pipeline.device)
        textures.onFirstReady = { [weak self] page in
            self?.warmPipeline(with: page)
        }
    }

    // Creating the pipeline alone leaves the driver's first submission on
    // the drag path. Submit one offscreen pixel with the first idle upload.
    // The command owns its resources until completion and never presents.
    private func warmPipeline(with page: MTLTexture) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
        )
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        guard let target = device.makeTexture(descriptor: descriptor) else { return }
        let pose = Frame(geometry: SIMD4(1, 0, 0.45, 0.1), viewport: SIMD4(1, 1, 1, 1),
                         paper: SIMD4(repeating: 1), chrome: .zero)
        encode(page: page, labels: nil, frame: pose, target: target)?.commit()
    }

    struct Frame {
        var geometry: SIMD4<Float>
        var viewport: SIMD4<Float>
        var paper: SIMD4<Float>
        var chrome: SIMD4<Float>
        var channels = SIMD2<UInt32>.zero
    }

    // UIKit may encode achromatic artwork as luminance or luminance/alpha.
    // Metal samples those textures as R or RG, with missing RGB channels zero.
    private static func channelCount(_ texture: MTLTexture) -> UInt32 {
        switch texture.pixelFormat {
        case .r8Unorm, .r16Unorm, .r16Float, .r32Float: return 1
        case .rg8Unorm, .rg16Unorm, .rg16Float, .rg32Float: return 2
        default: return 4
        }
    }

    func encode(page: MTLTexture, labels: MTLTexture?, frame: Frame, target: MTLTexture) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uniforms = frame
        uniforms.channels = SIMD2(Self.channelCount(page), labels.map(Self.channelCount) ?? 4)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(page, index: 0)
        encoder.setFragmentTexture(labels ?? page, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Frame>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return buffer
    }

    // Inverse-map a half cylinder and the two tangent planes. Test the back
    // first at each pixel. The curved silhouette and the four free edges have
    // independent coverage, so corner grabs can uncover the page below.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Frame { float4 geometry, viewport, paper, chrome; uint2 channels; };

    vertex float4 curlVertex(uint i [[vertex_id]]) {
        return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0.0, 1.0);
    }

    float edgeDistance(float2 point, float2 size) {
        float2 d = min(point, size - point);
        return min(d.x, d.y);
    }

    float4 rgba(float4 sampleColor, uint channels) {
        if (channels == 1) return float4(sampleColor.rrr, 1.0);
        if (channels == 2) return float4(sampleColor.rrr, sampleColor.g);
        return sampleColor;
    }

    float3 ink(float2 p, constant Frame &u, texture2d<float> page, texture2d<float> labels) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        if (u.viewport.z < 0) p.x = u.viewport.x - p.x;
        float4 c = rgba(page.sample(s, p / u.viewport.xy), u.channels.x);
        float3 color = c.rgb + (1.0 - c.a) * u.paper.rgb;
        if (u.chrome.w > 0) {
            float2 labelUV = float2((p.x - u.chrome.x) / u.chrome.y, p.y / u.chrome.w);
            if (p.y >= u.chrome.z) labelUV.y = (p.y - u.chrome.z) / u.chrome.w + 0.5;
            if (labelUV.x >= 0 && labelUV.x <= 1 && labelUV.y >= 0 && labelUV.y < 1 &&
                (p.y < u.chrome.w * 0.5 || p.y >= u.chrome.z)) {
                float4 l = rgba(labels.sample(s, labelUV), u.channels.y);
                color = l.rgb + color * (1.0 - l.a);
            }
        }
        return color;
    }

    fragment float4 curlFragment(float4 position [[position]], constant Frame &u [[buffer(0)]],
                                 texture2d<float> page [[texture(0)]], texture2d<float> labels [[texture(1)]]) {
        float2 size = u.viewport.xy;
        float px = u.viewport.w;
        // WebKit rounds each snapshot dimension independently. Map both
        // axes back to points so the bottom margin stays aligned.
        float2 p = position.xy * (size / float2(page.get_width(), page.get_height()));
        if (u.viewport.z < 0) p.x = size.x - p.x;
        float2 n = u.geometry.xy;
        float r = u.geometry.w;
        float d = dot(p, n) - u.geometry.z;
        float light = u.paper.w;
        float shadow = (0.20 + 0.22 * light) * exp(-max(0.0, d - r) / (0.85 * r + px));
        float4 below = float4(0, 0, 0, shadow);
        if (d >= r + px) return below;
        float arc = asin(clamp(d / r, 0.0, 1.0));
        float2 back = p + n * (r * (M_PI_F - arc) - d - min(0.0, d));
        float2 front = p + n * (r * arc - max(0.0, d));
        float backEdge = edgeDistance(back, size);
        float edge = smoothstep(-px * 0.5, px * 0.5, r - d);
        float backCoverage = smoothstep(-px * 0.5, px * 0.5, backEdge);
        float frontCoverage = smoothstep(-px * 0.5, px * 0.5, edgeDistance(front, size));
        float3 face = ink(front, u, page, labels);
        float bend = 1.0 - cos(arc);
        float cast = exp(min(0.0, backEdge) / (r * 0.66 + px));
        face *= 1.0 - 0.23 * bend - (0.12 + light * 0.17) * cast;
        float3 bleed = mix(u.paper.rgb, ink(back, u, page, labels), 0.085 + 0.075 * light);
        float3 reverse = bleed * (0.975 - 0.29 * bend) + (0.019 + light * 0.08) * sin(2.0 * arc);
        // A shadow alone cannot separate two black sheets. Give the reverse
        // face a low reflected light and pick out the free edge in pixels.
        float dark = 1.0 - smoothstep(0.015, 0.23, light);
        float rim = 1.0 - smoothstep(0.0, 1.5 * px, backEdge);
        reverse += dark * (0.038 + 0.035 * sin(2.0 * arc) + 0.028 * bend + 0.075 * rim);
        float4 sheet = mix(mix(below, float4(face, 1), frontCoverage), float4(reverse, 1), backCoverage);
        return mix(below, sheet, edge);
    }
    """
}
#endif
