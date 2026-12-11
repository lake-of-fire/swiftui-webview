#if DEBUG && os(iOS)
import Metal
import UIKit
import XCTest
@testable import SwiftUIWebView

final class EBookPageCurlTests: XCTestCase {
    func testCornerSteeringAndReversal() {
        let size = CGSize(width: 390, height: 844)
        func fold(_ y: CGFloat, _ current: CGFloat, _ amount: Double = 0.45) -> CurlFold {
            CurlFold(size: size, amount: amount, startY: y, currentY: current)
        }
        let top = fold(12, 12), bottom = fold(832, 832), middle = fold(422, 422)
        XCTAssertLessThan(top.normal.y, 0)
        XCTAssertEqual(top.normal.y, -bottom.normal.y, accuracy: 0.0001)
        XCTAssertEqual(middle.normal.y, 0)
        XCTAssertLessThan(top.radius, middle.radius)
        XCTAssertNotEqual(top.normal.y, fold(12, 86).normal.y)
        XCTAssertGreaterThan(fold(12, 12, 0.2).tangent, top.tangent)
        XCTAssertEqual(fold(12, 12).tangent, top.tangent)
    }

    @MainActor
    func testTextureEvictionAndLateUploadAfterPurge() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let cache = CurlTextures(device: device)
        let images = (0..<5).map { PageCurlFixtures.page(dark: false, index: $0 % 2) }
        for (index, image) in images.enumerated() { cache.prepare(image, entryID: UInt64(index)) }
        XCTAssertEqual(cache.count, 3)
        cache.discard([3])
        XCTAssertEqual(cache.count, 2)
        cache.discard()
        cache.prepare(images[4], entryID: 5)
        for _ in 0..<100 where cache.texture(for: images[4]) == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cache.count, 1)
        XCTAssertNotNil(cache.texture(for: images[4]))
        XCTAssertNil(cache.texture(for: images[3]))
        XCTAssertNil(cache.texture(for: images[0]))
        XCTAssertLessThanOrEqual(cache.bytes, CurlTextures.byteBudget)
    }

    @MainActor
    func testMetalCurlReferenceFrames() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let renderer = try XCTUnwrap(CurlRenderer())
        for dark in [false, true] {
            let original = PageCurlFixtures.page(dark: dark, index: 0)
            let destination = PageCurlFixtures.page(dark: dark, index: 1)
            let page = try XCTUnwrap(renderer.textures.load(original))
            let size = original.size
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: page.width, height: page.height, mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            let target = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
            var images = [UIImage]()
            var frames = [Data]()
            for sample in PageCurlFixtures.samples {
                let y = sample.grabY * size.height
                let fold = CurlFold(size: size, amount: sample.progress, startY: y, currentY: y)
                let frame = CurlRenderer.Frame(
                    geometry: SIMD4(fold.normal.x, fold.normal.y, fold.tangent, fold.radius),
                    viewport: SIMD4(Float(size.width), Float(size.height), dark ? -1 : 1, 1),
                    paper: dark ? SIMD4(0.08, 0.10, 0.14, 0.10) : SIMD4(0.98, 0.95, 0.87, 0.95),
                    chrome: .zero
                )
                let buffer = try XCTUnwrap(renderer.encode(page: page, labels: nil, frame: frame, target: target))
                buffer.commit()
                buffer.waitUntilCompleted()
                XCTAssertEqual(buffer.status, .completed, buffer.error?.localizedDescription ?? "")
                var data = Data(count: target.width * target.height * 4)
                data.withUnsafeMutableBytes {
                    target.getBytes($0.baseAddress!, bytesPerRow: target.width * 4,
                                    from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
                }
                let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
                let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
                let cg = try XCTUnwrap(CGImage(width: target.width, height: target.height, bitsPerComponent: 8,
                    bitsPerPixel: 32, bytesPerRow: target.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: bitmap, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
                images.append(UIImage(cgImage: cg))
                frames.append(data)
            }
            XCTAssertTrue(frames.first == frames.last)
            XCTAssertTrue(frames[1] != frames[2] && frames[2] != frames[3])
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let strip = UIGraphicsImageRenderer(size: CGSize(width: size.width * CGFloat(images.count), height: size.height),
                                               format: format).image { _ in
                for (index, image) in images.enumerated() {
                    let point = CGPoint(x: size.width * CGFloat(index), y: 0)
                    destination.draw(at: point)
                    image.draw(at: point)
                }
            }
            let attachment = XCTAttachment(image: strip)
            attachment.name = dark ? "Metal-vertical-rtl" : "Metal-illustrated-ltr"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif
