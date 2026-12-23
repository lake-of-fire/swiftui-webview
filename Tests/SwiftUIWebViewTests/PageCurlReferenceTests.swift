#if os(iOS)
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import UIKit
import XCTest
@testable import SwiftUIWebView

/// Page-owned content only. All three renderers can consume these same small,
/// deliberately asymmetric sheets so a flipped front or back is easy to spot.
@MainActor
enum PageCurlFixtures {
    static let samples: [(progress: Double, grabY: Double)] = [
        (0.18, 0.1), (0.48, 0.1), (0.48, 0.5), (0.48, 0.9), (0.84, 0.9), (0.18, 0.1)
    ]

    static func paper(dark: Bool) -> UIColor {
        dark ? UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1)
             : UIColor(red: 0.98, green: 0.95, blue: 0.87, alpha: 1)
    }

    static func page(dark: Bool, index: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 240, height: 360)
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            context.setFillColor(paper(dark: dark).cgColor)
            context.fill(CGRect(origin: .zero, size: size))
            let ink = dark ? UIColor(white: 0.89, alpha: 1) : UIColor(white: 0.16, alpha: 1)
            func text(_ string: String, _ x: Int, _ y: Int, _ points: CGFloat) {
                (string as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                    .font: UIFont.systemFont(ofSize: points), .foregroundColor: ink
                ])
            }
            text(dark ? "星空の下で" : "AT THE WATER’S EDGE", 18, 12, 10)
            text(String(index + 1), 114, 334, 11)
            if dark {
                let lines = index.isMultiple(of: 2)
                    ? ["空を見上げると", "星がひとつ", "またひとつ", "海の上に灯った"]
                    : ["夜の波を渡って", "小さな船が", "港の灯りに", "近づいてゆく"]
                for (column, line) in lines.enumerated() {
                    let x = 186 - column * 44
                    if column == 1 {
                        context.setFillColor(UIColor.systemTeal.withAlphaComponent(0.3).cgColor)
                        context.fill(CGRect(x: x, y: 58, width: 22, height: 48))
                        text(index.isMultiple(of: 2) ? "ほ" : "ち", x + 22, 57, 8)
                        text(index.isMultiple(of: 2) ? "し" : "い", x + 22, 67, 8)
                    }
                    for (row, glyph) in line.enumerated() {
                        text(String(glyph), x, 57 + 25 * row, 20)
                    }
                }
            } else {
                let even = index.isMultiple(of: 2)
                text(even ? "The last ferry" : "Morning tide", 18, 50, 23)
                context.setFillColor((even ? UIColor.systemIndigo : UIColor.systemTeal).cgColor)
                context.fill(CGRect(x: 18, y: 98, width: 204, height: 108))
                context.setFillColor(UIColor.systemYellow.cgColor)
                context.fillEllipse(in: CGRect(x: even ? 155 : 52, y: 116, width: 40, height: 40))
                context.setFillColor(UIColor(white: 0, alpha: 0.3).cgColor)
                context.fill(CGRect(x: 18, y: 177, width: 204, height: 29))
                text(even ? "A single light crossed the" : "At dawn, the gulls came", 18, 226, 15)
                text(even ? "bay as evening fell." : "back to the harbour.", 18, 249, 15)
            }
        }
    }
}

@MainActor
private final class CurlReferenceDataSource: NSObject, UIPageViewControllerDataSource {
    let pages: [UIViewController]

    init(dark: Bool) {
        pages = (0..<4).map { index in
            let page = UIViewController()
            // UIKit addresses physical neighbours. The Japanese fixture starts
            // on the right and advances toward the left.
            let readingIndex = dark ? 3 - index : index
            page.view = UIImageView(image: PageCurlFixtures.page(dark: dark, index: readingIndex))
            return page
        }
    }

    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let index = pages.firstIndex(of: viewController), index > 0 else { return nil }
        return pages[index - 1]
    }

    func pageViewController(_ pageViewController: UIPageViewController,
                            viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let index = pages.firstIndex(of: viewController), index + 1 < pages.count else { return nil }
        return pages[index + 1]
    }
}

final class PageCurlReferenceTests: XCTestCase {
    /// UIKit exposes its recognizers and completion delegate, but no API to
    /// scrub a curl to an arbitrary sample. Exercise the real setup separately.
    @MainActor
    func testUIKitCurlSinglePagesAndDoubleSidedSpread() throws {
        for spine in [UIPageViewController.SpineLocation.min, .max, .mid] {
            let rtl = spine == .max
            let spread = spine == .mid
            let source = CurlReferenceDataSource(dark: rtl)
            let pager = UIPageViewController(
                transitionStyle: .pageCurl, navigationOrientation: .horizontal,
                options: [.spineLocation: NSNumber(value: spine.rawValue)]
            )
            pager.isDoubleSided = spread
            pager.dataSource = source
            let host = UIView(frame: CGRect(x: 0, y: 0, width: spread ? 480 : 240, height: 360))
            pager.view.frame = host.bounds
            host.addSubview(pager.view)
            let first = rtl ? 3 : 0
            let direction: UIPageViewController.NavigationDirection = rtl ? .reverse : .forward
            pager.setViewControllers(spread ? Array(source.pages.prefix(2)) : [source.pages[first]],
                                     direction: direction, animated: false)
            host.layoutIfNeeded()
            XCTAssertEqual(pager.spineLocation, spine)
            XCTAssertEqual(pager.isDoubleSided, spread)
            XCTAssertEqual(pager.viewControllers?.count, spread ? 2 : 1)
            XCTAssertTrue(pager.viewControllers?.first === source.pages[first])
            let gestures = pager.gestureRecognizers
            XCTAssertFalse(gestures.isEmpty)
            gestures.forEach { host.addGestureRecognizer($0) }
            XCTAssertTrue(gestures.allSatisfy { $0.view === host })
            let next = rtl
                ? source.pageViewController(pager, viewControllerBefore: source.pages[first])
                : source.pageViewController(pager, viewControllerAfter: source.pages[spread ? 1 : first])
            let nextPage = try XCTUnwrap(next)
            pager.setViewControllers(spread ? [nextPage, source.pages[3]] : [nextPage],
                                     direction: direction, animated: false)
            XCTAssertTrue(pager.viewControllers?.first === nextPage)
            XCTAssertNil(source.pageViewController(pager, viewControllerBefore: source.pages[0]))
            XCTAssertNil(source.pageViewController(pager, viewControllerAfter: source.pages[3]))
        }
    }

    @MainActor
    func testCoreImageCurlReferenceFramesOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let gradient = CIFilter.radialGradient()
        gradient.center = CGPoint(x: 28, y: 42)
        gradient.radius0 = 3
        gradient.radius1 = 42
        gradient.color0 = CIColor(red: 1, green: 1, blue: 1)
        gradient.color1 = CIColor(red: 0.25, green: 0.25, blue: 0.25)
        let shading = try XCTUnwrap(gradient.outputImage).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        for dark in [false, true] {
            let front = try XCTUnwrap(CIImage(image: PageCurlFixtures.page(dark: dark, index: 0)))
            let target = try XCTUnwrap(CIImage(image: PageCurlFixtures.page(dark: dark, index: 1)))
            let bounds = front.extent
            let tint = PageCurlFixtures.paper(dark: dark).withAlphaComponent(dark ? 0.95 : 0.87)
            let back = CIImage(color: CIColor(color: tint)).cropped(to: bounds).composited(over: front)
            let width = Int(bounds.width), height = Int(bounds.height)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .shared
            for shadows in [false, true] {
                var frames: [Data] = []
                var strip = CIImage.empty()
                for sample in PageCurlFixtures.samples {
                    let angle = Float((sample.grabY - 0.5) * 1.2) + (dark ? Float.pi : 0)
                    let radius = Float(bounds.width) * (0.07 + 0.05 * sin(Float(sample.progress) * .pi))
                    let output: CIImage?
                    if shadows {
                        let filter = CIFilter.pageCurlWithShadowTransition()
                        filter.inputImage = front
                        filter.targetImage = target
                        filter.backsideImage = back
                        filter.extent = bounds
                        filter.shadowExtent = bounds
                        filter.shadowAmount = dark ? 0.25 : 0.5
                        filter.shadowSize = 0.4
                        filter.time = Float(sample.progress)
                        filter.angle = angle
                        filter.radius = radius
                        output = filter.outputImage
                    } else {
                        let filter = CIFilter.pageCurlTransition()
                        filter.inputImage = front
                        filter.targetImage = target
                        filter.backsideImage = back
                        filter.shadingImage = shading
                        filter.extent = bounds
                        filter.time = Float(sample.progress)
                        filter.angle = angle
                        filter.radius = radius
                        output = filter.outputImage
                    }
                    let image = try XCTUnwrap(output).cropped(to: bounds)
                    let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
                    let buffer = try XCTUnwrap(queue.makeCommandBuffer())
                    context.render(image, to: texture, commandBuffer: buffer, bounds: bounds, colorSpace: colorSpace)
                    buffer.commit()
                    // Read back only in this offline test, never in the display loop.
                    buffer.waitUntilCompleted()
                    XCTAssertEqual(buffer.status, .completed, buffer.error?.localizedDescription ?? "")
                    var bytes = Data(count: width * height * 4)
                    bytes.withUnsafeMutableBytes { raw in
                        texture.getBytes(raw.baseAddress!, bytesPerRow: width * 4,
                                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                    }
                    let frame = try XCTUnwrap(CIImage(mtlTexture: texture, options: [.colorSpace: colorSpace]))
                    strip = frame.transformed(by: CGAffineTransform(translationX: CGFloat(frames.count) * bounds.width,
                                                                     y: 0)).composited(over: strip)
                    frames.append(bytes)
                }
                XCTAssertTrue(frames[0] == frames[5], "A reversed drag must return to its original pose")
                XCTAssertTrue(frames[0] != frames[1], "Moving the finger must change the fold")
                XCTAssertTrue(frames[1] != frames[3], "Top and bottom grabs must differ at equal progress")
                let result = try XCTUnwrap(context.createCGImage(strip, from: strip.extent))
                let attachment = XCTAttachment(image: UIImage(cgImage: result))
                attachment.name = "\(shadows ? "CIPageCurlWithShadow" : "CIPageCurl")-\(dark ? "vertical-rtl" : "illustrated-ltr")"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    func testPageCurlPreferenceFallsBackToLegacyKeyAndPrefersNewKey() throws {
        let suiteName = "PageCurlPreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(EBookPageCurlPreference.isEnabled(in: defaults))

        defaults.set(true, forKey: EBookPageCurlPreference.legacyKey)
        XCTAssertTrue(EBookPageCurlPreference.isEnabled(in: defaults))

        defaults.set(false, forKey: EBookPageCurlPreference.key)
        XCTAssertFalse(EBookPageCurlPreference.isEnabled(in: defaults))

        defaults.set(true, forKey: EBookPageCurlPreference.key)
        XCTAssertTrue(EBookPageCurlPreference.isEnabled(in: defaults))
    }

    func testPageCurlPreferenceMigratesLegacyKeyOnceAndPreservesExplicitNewKey() throws {
        let suiteName = "PageCurlPreferenceMigrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        EBookPageCurlPreference.migrateLegacyPreferenceIfNeeded(in: defaults)
        XCTAssertNil(defaults.object(forKey: EBookPageCurlPreference.key))
        XCTAssertNil(defaults.object(forKey: EBookPageCurlPreference.legacyKey))

        defaults.set(true, forKey: EBookPageCurlPreference.legacyKey)
        EBookPageCurlPreference.migrateLegacyPreferenceIfNeeded(in: defaults)
        XCTAssertEqual(defaults.object(forKey: EBookPageCurlPreference.key) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: EBookPageCurlPreference.legacyKey))

        defaults.removeObject(forKey: EBookPageCurlPreference.key)
        defaults.set(false, forKey: EBookPageCurlPreference.legacyKey)
        EBookPageCurlPreference.migrateLegacyPreferenceIfNeeded(in: defaults)
        XCTAssertEqual(defaults.object(forKey: EBookPageCurlPreference.key) as? Bool, false)
        XCTAssertNil(defaults.object(forKey: EBookPageCurlPreference.legacyKey))

        defaults.set(true, forKey: EBookPageCurlPreference.legacyKey)
        EBookPageCurlPreference.migrateLegacyPreferenceIfNeeded(in: defaults)
        XCTAssertEqual(defaults.object(forKey: EBookPageCurlPreference.key) as? Bool, false)
        XCTAssertNil(defaults.object(forKey: EBookPageCurlPreference.legacyKey))
    }

    @MainActor
    func testOverlayTogglingCurlDisabledAndReleaseIfIdleCleanUpResources() {
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 240, height: 360))
        overlay.curlEnabled = true
        let image = PageCurlFixtures.page(dark: false, index: 0)
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: image,
            neighborImage: PageCurlFixtures.page(dark: false, index: 1),
            paperColor: .init(r: 1, g: 1, b: 1, a: 1, isDisplayP3: false),
            paperLiftMax: 0,
            isNearBlackPaper: false
        )
        overlay.updatePose(progress: 0.35, direction: 1, reading: .ltr, kind: .sameSection)

        if !UIAccessibility.isReduceMotionEnabled && MTLCreateSystemDefaultDevice() != nil {
            XCTAssertNotNil(overlay.curlRenderer)
            XCTAssertNotNil(overlay.curlSurface)
        }

        overlay.curlEnabled = false
        XCTAssertNil(overlay.curlSurface)
        XCTAssertNil(overlay.curlRenderer)
        XCTAssertFalse(overlay.overSheetView.isHidden)
        XCTAssertFalse(overlay.underSheetView.isHidden)
        XCTAssertNotEqual(overlay.overSheetView.transform.tx, 0)

        overlay.curlEnabled = true
        _ = overlay.prepareCurlRenderer()
        if !UIAccessibility.isReduceMotionEnabled && MTLCreateSystemDefaultDevice() != nil {
            XCTAssertNotNil(overlay.curlRenderer)
        }
        overlay.releaseCurlResourcesIfIdle()
        XCTAssertNil(overlay.curlRenderer)
    }

    @MainActor
    func testCurlSurfaceUsesSnapshotImageColorSpaceAndUpdatesOnReplacePage() throws {
        guard MTLCreateSystemDefaultDevice() != nil,
              let renderer = CurlRenderer(),
              let p3Space = CGColorSpace(name: CGColorSpace.displayP3),
              let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw XCTSkip("Metal or RGB color spaces unavailable")
        }

        func solidImage(colorSpace: CGColorSpace) throws -> UIImage {
            let color = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: [0.95, 0.9, 0.8, 1]))
            let context = try XCTUnwrap(CGContext(
                data: nil,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 32,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            return UIImage(cgImage: try XCTUnwrap(context.makeImage()))
        }

        let p3Image = try solidImage(colorSpace: p3Space)
        let srgbImage = try solidImage(colorSpace: srgbSpace)
        let surface = try XCTUnwrap(EBookCurlSurface(
            bounds: CGRect(x: 0, y: 0, width: 200, height: 300),
            renderer: renderer,
            image: p3Image,
            paper: .init(r: 1, g: 1, b: 1, a: 1, isDisplayP3: false),
            startY: 150
        ))
        let metalLayer = try XCTUnwrap(surface.layer as? CAMetalLayer)
        XCTAssertEqual(metalLayer.colorspace?.name, CGColorSpace.displayP3)

        XCTAssertTrue(surface.replacePage(srgbImage))
        XCTAssertEqual(metalLayer.colorspace?.name, CGColorSpace.sRGB)
    }
}
#endif
