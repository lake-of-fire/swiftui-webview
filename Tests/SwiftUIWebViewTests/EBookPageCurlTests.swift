#if os(iOS)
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

    func testIncomingCornerAndVerticalSteering() {
        let size = CGSize(width: 390, height: 844)
        for incoming in [false, true] {
            func fold(_ y: CGFloat, _ current: CGFloat) -> CurlFold {
                CurlFold(size: size, amount: 0.5, startY: y, currentY: current, incoming: incoming)
            }
            // Intersect the cylindrical silhouette with each horizontal edge.
            // The incoming material occupies the other side of the silhouette.
            func topLead(_ f: CurlFold) -> Float {
                let top = (f.tangent + f.radius) / f.normal.x
                let bottom = (f.tangent + f.radius - 844 * f.normal.y) / f.normal.x
                return incoming ? top - bottom : bottom - top
            }
            XCTAssertGreaterThan(topLead(fold(12, 12)), 0)
            XCTAssertLessThan(topLead(fold(832, 832)), 0)
            // Project a material point beyond the cylinder onto the back plane.
            // Horizontal mirroring for RTL leaves its vertical coordinate intact.
            func projectedY(_ f: CurlFold) -> Float {
                let distance = 390 * f.normal.x + 422 * f.normal.y - f.tangent
                XCTAssertGreaterThan(distance, Float.pi * f.radius)
                return 422 - (2 * distance - Float.pi * f.radius) * f.normal.y
            }
            XCTAssertGreaterThan(projectedY(fold(422, 512)), 422)
            XCTAssertLessThan(projectedY(fold(422, 332)), 422)
        }
    }

    @MainActor
    func testTextureEvictionAndLateUploadAfterPurge() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let cache = CurlTextures(device: device)
        let images = (0..<5).map { PageCurlFixtures.page(dark: false, index: $0 % 2) }
        cache.prepareWindow([4, 3, 2, 1, 0].map { (images[$0], UInt64($0)) })
        XCTAssertEqual(cache.count, 3)
        cache.discard([3])
        XCTAssertEqual(cache.count, 2)
        cache.discard()
        cache.prepareWindow([(images[4], 5)])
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
    func testReversalRetainsOverlappingTexturesAndPrioritizesCurrentPage() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let images = (0...3).map { PageCurlFixtures.page(dark: true, index: $0) }
        let cache = CurlTextures(device: device)
        cache.prepareWindow([2, 1, 3].map { (images[$0], UInt64($0)) })
        for _ in 0..<100 where cache.texture(for: images[3]) == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let one = try XCTUnwrap(cache.texture(for: images[1]))
        let two = try XCTUnwrap(cache.texture(for: images[2]))
        cache.prepareWindow([1, 0, 2].map { (images[$0], UInt64($0)) })
        XCTAssertTrue(cache.texture(for: images[1]) === one)
        XCTAssertTrue(cache.texture(for: images[2]) === two)
        XCTAssertNil(cache.texture(for: images[3]))
        let pixels = try XCTUnwrap(images[1].cgImage)
        let rgbaBytes = pixels.width * pixels.height * 4
        let tooSmall = CurlTextures(device: device, budget: rgbaBytes - 1)
        tooSmall.prepareWindow([(images[1], 1)])
        XCTAssertEqual(tooSmall.count, 0)

        let onePageBudget = max(rgbaBytes, one.allocatedSize)
        let constrained = CurlTextures(device: device, budget: onePageBudget)
        constrained.prepareWindow([(images[1], 1), (images[0], 0)])
        for _ in 0..<100 where constrained.texture(for: images[1]) == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(constrained.texture(for: images[1]))
        XCTAssertEqual(constrained.count, 1)
        XCTAssertGreaterThanOrEqual(constrained.bytes, rgbaBytes)
        XCTAssertLessThanOrEqual(constrained.bytes, onePageBudget)
    }

#if DEBUG
    // The touch tracker's synthetic input hooks only exist in debug builds.
    @MainActor
    func testStationaryBackwardCurlRedrawsOnlyWhileVisible() throws {
        guard MTLCreateSystemDefaultDevice() != nil, !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Interactive Metal curl unavailable")
        }
        let current = PageCurlFixtures.page(dark: true, index: 1)
        let neighbor = PageCurlFixtures.page(dark: true, index: 0)
        let overlay = SlideTransitionOverlayView(frame: CGRect(origin: .zero, size: current.size))
        let tracker = PassiveSlideTouchTrackerGestureRecognizer()
        overlay.curlTouch = tracker
        tracker.beginSyntheticTouchForTesting(x: 200, y: 30, timeMs: 0)
        tracker.moveSyntheticTouchForTesting(x: 150, y: 48, timeMs: 20)
        overlay.curlEnabled = true
        overlay.beginSlide(direction: -1, reading: .rtl, kind: .sameSection, currentImage: current,
                           neighborImage: neighbor, paperColor: EBookSlideRGBA(r: 0.08, g: 0.1, b: 0.14),
                           paperLiftMax: 0, isNearBlackPaper: true)
        let surface = try XCTUnwrap(overlay.curlSurface)
        XCTAssertEqual(surface.currentY, 48)
        var submissions = 0
        surface.observeSubmission = { _, _ in submissions += 1 }
        overlay.updatePose(progress: 0.42, direction: -1, reading: .rtl, kind: .sameSection)
        XCTAssertTrue((surface.layer as? CAMetalLayer)?.presentsWithTransaction == true)
        XCTAssertEqual(submissions, 1)
        overlay.updateNeighborImage(PageCurlFixtures.page(dark: false, index: 0), direction: -1)
        XCTAssertEqual(submissions, 2)
        overlay.updateNeighborChromeLabels(nil, direction: -1)
        XCTAssertEqual(submissions, 3)
        tracker.endSyntheticTouchForTesting(x: 100, y: 70, timeMs: 50)
        XCTAssertEqual(surface.currentY, 70)
        tracker.beginSyntheticTouchForTesting(x: 210, y: 280, timeMs: 60)
        tracker.moveSyntheticTouchForTesting(x: 190, y: 292, timeMs: 70)
        overlay.updatePose(progress: 0, direction: -1, reading: .rtl, kind: .sameSection)
        XCTAssertEqual(surface.currentY, 70)
        overlay.updateNeighborImage(neighbor, direction: -1)
        XCTAssertEqual(submissions, 3)
        XCTAssertTrue(surface.isHidden)
        XCTAssertFalse(overlay.underSheetView.isHidden)
    }
#endif

    @MainActor
    func testCurlFallbackRestoresBothSheetsForReversalAndResize() throws {
        guard MTLCreateSystemDefaultDevice() != nil, !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Interactive Metal curl unavailable")
        }
        let current = PageCurlFixtures.page(dark: false, index: 0)
        let neighbor = PageCurlFixtures.page(dark: false, index: 1)
        let frame = CGRect(origin: .zero, size: current.size)
        let overlay = SlideTransitionOverlayView(frame: frame)
        let slide = SlideTransitionOverlayView(frame: frame)
        slide.curlEnabled = false

        for direction in [1, -1] {
            let reading: EBookSlideReadingDirection = direction > 0 ? .ltr : .rtl
            func begin() throws {
                overlay.curlEnabled = true
                for view in [overlay, slide] {
                    view.beginSlide(direction: direction, reading: reading, kind: .sameSection,
                                    currentImage: current, neighborImage: neighbor,
                                    paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1),
                                    paperLiftMax: 0.04, isNearBlackPaper: false)
                }
                _ = try XCTUnwrap(overlay.curlSurface)
            }
            func move(_ progress: Double) {
                overlay.updatePose(progress: progress, direction: direction, reading: reading, kind: .sameSection)
            }
            func checkSlide(_ progress: Double, line: UInt = #line) {
                slide.updatePose(progress: progress, direction: direction, reading: reading, kind: .sameSection)
                XCTAssertNil(overlay.curlSurface, line: line)
                for (actual, expected) in [(overlay.overSheetView, slide.overSheetView),
                                           (overlay.underSheetView, slide.underSheetView)] {
                    XCTAssertEqual(actual.isHidden, expected.isHidden, line: line)
                    XCTAssertEqual(actual.transform, expected.transform, line: line)
                }
            }

            try begin()
            move(1)
            overlay.curlEnabled = false
            checkSlide(1)
            move(0.5)
            checkSlide(0.5)
            move(0)
            checkSlide(0)

            try begin()
            move(1)
            overlay.frame.size.height = 0
            overlay.layoutSubviews()
            XCTAssertNil(overlay.curlSurface)
            move(0.4)
            overlay.frame = frame
            overlay.layoutSubviews()
            checkSlide(0.4)

            // The two frame changes can be coalesced into a single layout.
            try begin()
            move(1)
            overlay.frame.size.height = 0
            move(0.4)
            overlay.frame = frame
            overlay.layoutSubviews()
            checkSlide(0.4)

            try begin()
            move(0.35)
            XCTAssertNotNil(overlay.curlSurface)
            overlay.stopCurlRendering()
            XCTAssertTrue(overlay.curlEnabled)
            XCTAssertNil(overlay.curlRenderer)
            checkSlide(0.35)
        }
    }

    @MainActor
    func testReverseFaceKeepsBlackPaperVisibleAndTintedPaperWarmInBothDirections() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let renderer = try XCTUnwrap(CurlRenderer())
        let width = 160, height = 100
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        for rtl in [false, true] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
                ctx.cgContext.setFillColor(UIColor.black.cgColor)
                ctx.cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
                // A single off-centre white mark must bleed through on the reflected side.
                ctx.cgContext.setFillColor(UIColor.white.cgColor)
                ctx.cgContext.fill(CGRect(x: rtl ? 24 : 130, y: 0, width: 6, height: height))
            }
            let page = try XCTUnwrap(renderer.textures.load(image))
            for dark in [true, false] {
                let frame = CurlRenderer.Frame(
                    geometry: SIMD4(1, 0, 90, 12), viewport: SIMD4(160, 100, rtl ? -1 : 1, 1),
                    paper: dark ? .zero : SIMD4(0.9, 0.73, 0.45, 0.75), chrome: .zero
                )
                let command = try XCTUnwrap(renderer.encode(page: page, labels: nil, frame: frame, target: target))
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                func pixel(_ x: Int) -> SIMD4<UInt8> {
                    var bgra = SIMD4<UInt8>.zero
                    target.getBytes(&bgra, bytesPerRow: 4,
                                    from: MTLRegionMake2D(rtl ? width - 1 - x : x, 50, 1, 1), mipmapLevel: 0)
                    return bgra
                }
                // On the flat back, source x = 2 * tangent + pi * radius - screen x.
                let back = pixel(72)
                let mark = pixel(85)
                let evidence = XCTAttachment(string: """
                Image bits per pixel \(image.cgImage?.bitsPerPixel ?? 0), Metal format \(page.pixelFormat.rawValue)
                BGRA back \(back), reflected mark \(mark), free edge \(pixel(58))
                """)
                evidence.name = "Reverse ink, rtl \(rtl), dark \(dark)"
                evidence.lifetime = .keepAlways
                add(evidence)
                XCTAssertEqual(back.w, 255)
                XCTAssertGreaterThan(mark.y, back.y)
                XCTAssertLessThan(pixel(140).w, 16)
                if dark {
                    XCTAssertGreaterThan(back.y, pixel(10).y)
                    XCTAssertGreaterThan(pixel(58).y, back.y)
                    XCTAssertLessThan(mark.y, 50)
                    XCTAssertEqual(mark.x, mark.y)
                    XCTAssertEqual(mark.y, mark.z)
                } else {
                    XCTAssertGreaterThan(back.z, back.y)
                    XCTAssertGreaterThan(back.y, back.x)
                }
            }
        }
    }

    @MainActor
    func testMetalCurlReferenceFrames() throws {
        try render(samples: PageCurlFixtures.samples, recordMotion: false)
    }

    /// Offline visual comparison. Both pages use the same touch trajectory
    /// and the real spring, including reversal, cancellation, and a fast fling.
    @MainActor
    func testCaptureCurlMotion() throws {
        let fps = 60.0
        var samples = [(progress: Double, grabY: Double)]()
        for (amount, goal, speed, y) in [(0.25, 0.0, -0.0006, 0.1), (0.58, 1.0, 0.0017, 0.9)] {
            let duration = EBookSlideGeometry.settleDurationMs(start: amount, end: goal, velocity: speed)
            for i in 0..<48 {
                let t = Double(i) / 48
                let progress = amount * (goal == 0 ? sin(t * 2.1) / sin(2.1) : t * t * (2 - t))
                samples.append((progress, y))
            }
            for i in 0...Int(ceil(duration * fps / 1000)) {
                let t = Double(i) * 1000 / (fps * duration)
                samples.append((EBookSlideGeometry.settleProgress(t: t, start: amount, end: goal,
                                                                   velocity: speed, duration: duration), y))
            }
        }
        try render(samples: samples, recordMotion: true)
    }

    @MainActor
    private func render(samples: [(progress: Double, grabY: Double)], recordMotion: Bool) throws {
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
            for sample in samples {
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
                if !recordMotion { frames.append(data) }
            }
            if recordMotion {
                var stream = Data()
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let rasterizer = UIGraphicsImageRenderer(size: size, format: format)
                for (sample, image) in zip(samples, images) {
                    try autoreleasepool {
                        let composite = rasterizer.image { _ in
                            destination.draw(at: .zero)
                            if sample.progress <= 0 { original.draw(at: .zero) }
                            else if sample.progress < 1 { image.draw(at: .zero) }
                        }
                        stream.append(try XCTUnwrap(composite.pngData()))
                    }
                }
                let movie = XCTAttachment(data: stream, uniformTypeIdentifier: "public.data")
                movie.name = dark ? "curl-vertical.pngstream" : "curl-horizontal.pngstream"
                movie.lifetime = .keepAlways
                add(movie)
                continue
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

    @MainActor
    func testCurlSurfaceGuardsZeroHeightDrawAndTracksOverlayLayoutResizes() throws {
        guard let renderer = CurlRenderer() else {
            throw XCTSkip("Metal is unavailable in this environment")
        }
        let image = PageCurlFixtures.page(dark: false, index: 0)
        let paper = EBookSlideRGBA(r: 0.98, g: 0.95, b: 0.87)

        // Surface refuses zero-height draw after a post-init degenerate resize.
        let surface = try XCTUnwrap(EBookCurlSurface(
            bounds: CGRect(x: 0, y: 0, width: 320, height: 480),
            renderer: renderer,
            image: image,
            paper: paper,
            startY: 240
        ))
        surface.frame = CGRect(x: 0, y: 0, width: 320, height: 0)
        XCTAssertFalse(surface.draw(amount: 0.4, rtl: false))
        surface.frame = CGRect(x: 0, y: 0, width: 0, height: 480)
        XCTAssertFalse(surface.draw(amount: 0.4, rtl: false))

        // CurlFold stays finite even if given zero dimensions directly.
        let zeroFold = CurlFold(size: .zero, amount: 0.5, startY: 0, currentY: 0)
        XCTAssertTrue(zeroFold.normal.x.isFinite && zeroFold.normal.y.isFinite)
        XCTAssertTrue(zeroFold.tangent.isFinite && zeroFold.radius.isFinite)

        // Overlay layoutSubviews resizes curlSurface on bounds change and ends curl on collapse.
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        overlay.curlEnabled = true
        overlay.beginSlide(
            direction: 1,
            reading: .ltr,
            kind: .sameSection,
            currentImage: image,
            neighborImage: image,
            paperColor: paper,
            paperLiftMax: 0.04,
            isNearBlackPaper: false
        )
        if UIAccessibility.isReduceMotionEnabled {
            XCTAssertNil(overlay.curlSurface)
            XCTAssertNil(overlay.curlRenderer)
            return
        }
        let attachedSurface = try XCTUnwrap(overlay.curlSurface)
        XCTAssertEqual(attachedSurface.frame, overlay.bounds)

        overlay.frame = CGRect(x: 0, y: 0, width: 420, height: 700)
        overlay.layoutSubviews()
        XCTAssertEqual(overlay.curlSurface?.frame, CGRect(x: 0, y: 0, width: 420, height: 700))

        overlay.frame = CGRect(x: 0, y: 0, width: 420, height: 0)
        overlay.layoutSubviews()
        XCTAssertNil(overlay.curlSurface, "Collapsing overlay height must end the active curl surface")
    }

    // Copy the control from each submission before presentation recycles the drawable.
    // The page fixture has no green here. Measure the fill, allowing for different
    // display scales, antialiasing and SF Symbol versions.
    @MainActor
    private func markReadCoverage(
        on surface: EBookCurlSurface, control: CGRect, during draw: () -> Void
    ) throws -> [Double] {
        let layer = try XCTUnwrap(surface.layer as? CAMetalLayer)
        guard !control.isEmpty, surface.bounds.contains(control) else {
            XCTFail("Mark Read must lie inside the curl surface")
            return []
        }
        layer.framebufferOnly = false
        let size = surface.bounds.size
        var captures = [(MTLCommandBuffer, MTLTexture)]()
        surface.observeSubmission = { drawable, command in
            let source = drawable.texture
            let region = control.applying(CGAffineTransform(
                scaleX: CGFloat(source.width) / size.width, y: CGFloat(source.height) / size.height
            )).integral
            let width = Int(region.width), height = Int(region.height)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            descriptor.storageMode = .shared
            guard let copy = source.device.makeTexture(descriptor: descriptor),
                  let blit = command.makeBlitCommandEncoder() else { return XCTFail("Could not capture curl artwork") }
            blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOriginMake(Int(region.minX), Int(region.minY), 0),
                      sourceSize: MTLSizeMake(width, height, 1), to: copy,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOriginMake(0, 0, 0))
            blit.endEncoding()
            captures.append((command, copy))
        }
        draw()
        surface.observeSubmission = nil
        return captures.map { command, texture in
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, command.error?.localizedDescription ?? "")
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: texture.width * texture.height)
            pixels.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                                 from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            }
            let green = pixels.filter { Int($0.y) > Int(max($0.x, $0.z)) + 16 }
            return Double(green.count) / Double(pixels.count)
        }
    }

    @MainActor
    func testShortWindowCurlKeepsChromeAndRetiresUndoOnTheCorrectSheet() throws {
        guard MTLCreateSystemDefaultDevice() != nil, !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Interactive Metal curl unavailable")
        }
        let image = PageCurlFixtures.page(dark: false, index: 0)
        let overlay = SlideTransitionOverlayView(frame: CGRect(x: 0, y: 0, width: 360, height: 160))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: overlay.frame)
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(overlay)
        window.isHidden = false
        defer { window.isHidden = true }
        overlay.curlEnabled = true
        let undo = EBookSlideSheetLabels(
            topPrimaryText: "Chapter 1", bottomPercentText: "45%", showsMarkReadButton: true,
            markReadIsRead: true, markReadCanUnmark: true, markReadNavHidden: true
        )
        let next = EBookSlideSheetLabels(showsMarkReadButton: true)
        for direction in [1, -1] {
            let reading: EBookSlideReadingDirection = direction > 0 ? .ltr : .rtl
            overlay.beginSlide(direction: direction, reading: reading, kind: .sameSection,
                               currentImage: image, neighborImage: image,
                               paperColor: EBookSlideRGBA(r: 1, g: 1, b: 1), paperLiftMax: 0, isNearBlackPaper: false)
            overlay.setChromeLabels(current: direction > 0 ? undo : next, neighbor: direction > 0 ? next : undo,
                                    direction: direction, kind: .sameSection)
            let surface = try XCTUnwrap(overlay.curlSurface)
            XCTAssertTrue(surface.hasRenderedLabels)
            XCTAssertEqual(overlay.overSheetView.markReadFace?.state, .undoable)
            let coverage = try markReadCoverage(on: surface, control: overlay.overSheetView.markReadContainerView.frame) {
                // Keep the control on the flat front of the sheet for both turn directions.
                overlay.updatePose(progress: direction > 0 ? 0.15 : 0.85, direction: direction,
                                   reading: reading, kind: .sameSection)
                overlay.retireMarkReadUndoAppearance()
            }
            XCTAssertEqual(coverage.count, 2)
            let before = try XCTUnwrap(coverage.first), after = try XCTUnwrap(coverage.last)
            XCTAssertGreaterThan(after, 0.08, "The compact Read check must still be visible")
            XCTAssertGreaterThan(before, after * 1.5, "Retiring Undo must shrink the rendered green disc")
            XCTAssertEqual(overlay.overSheetView.markReadFace?.state, .read)
            XCTAssertEqual(overlay.underSheetView.markReadFace?.state, .unread)
            XCTAssertTrue(surface.hasRenderedLabels)
            overlay.lockCommittedCover(direction: direction)
            XCTAssertNil(overlay.curlSurface)
            XCTAssertNil(surface.superview)
            let cover = direction > 0 ? overlay.underSheetView : overlay.overSheetView
            XCTAssertFalse(cover.isHidden)
            XCTAssertEqual(cover.appliedLabels?.topPrimaryText, direction > 0 ? "" : "Chapter 1")
            XCTAssertEqual(cover.markReadFace?.state, direction > 0 ? .unread : .read)
        }
        overlay.hideSlideLayers()
        XCTAssertNil(overlay.underSheetView.appliedLabels)
        XCTAssertNil(overlay.overSheetView.appliedLabels)
    }

    @MainActor
    func testReversedCurlCannotSurviveChapterFallbackOrTerminalBounce() throws {
        guard MTLCreateSystemDefaultDevice() != nil, !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Interactive Metal curl unavailable")
        }
        let image = PageCurlFixtures.page(dark: true, index: 0)
        let overlay = SlideTransitionOverlayView(frame: CGRect(origin: .zero, size: image.size))
        overlay.curlEnabled = true
        func begin(_ direction: Int, _ kind: EBookSlideKind) {
            overlay.beginSlide(direction: direction, reading: .rtl, kind: kind, currentImage: image,
                               neighborImage: image, paperColor: EBookSlideRGBA(r: 0, g: 0, b: 0),
                               paperLiftMax: 0, isNearBlackPaper: true)
        }
        begin(1, .sameSection)
        let surface = try XCTUnwrap(overlay.curlSurface)
        for progress in [0.6, 0.2, 0] {
            overlay.updatePose(progress: progress, direction: 1, reading: .rtl, kind: .sameSection)
        }
        XCTAssertTrue(surface.isHidden)
        XCTAssertFalse(overlay.overSheetView.isHidden)
        begin(-1, .crossChapter)
        XCTAssertNil(surface.superview)
        XCTAssertNil(overlay.curlSurface)
        XCTAssertNil(overlay.overSheetView.imageView.image)
        begin(1, .rubberBand)
        XCTAssertNil(overlay.curlSurface)
        XCTAssertFalse(overlay.overSheetView.isHidden)
        XCTAssertTrue(overlay.overSheetView.imageView.image === image)
    }

    @MainActor
    func testUpdateLabelsRetriesAfterTransientDegenerateLayout() throws {
        guard let renderer = CurlRenderer() else {
            throw XCTSkip("Metal is unavailable in this environment")
        }
        let frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        let image = PageCurlFixtures.page(dark: false, index: 0)
        let paper = EBookSlideRGBA(r: 0.98, g: 0.95, b: 0.87)
        let surface = try XCTUnwrap(EBookCurlSurface(
            bounds: frame,
            renderer: renderer,
            image: image,
            paper: paper,
            startY: 240
        ))
        let sheet = SlideSheetLayerView(frame: frame)
        let sheetLabels = EBookSlideSheetLabels(
            topPrimaryText: "Chapter 1",
            bottomPercentText: "42%",
            topInset: 16,
            bottomPadding: 24
        )
        sheet.applyLabels(sheetLabels)

        // Simulate transient degenerate label geometry before layout settles;
        // updateLabels must fail without caching the signature.
        sheet.bottomPercentLabel.frame = .zero
        surface.updateLabels(from: sheet)
        XCTAssertFalse(surface.hasRenderedLabels)

        // Once layout settles with the exact same appliedLabels and bounds,
        // the retry must render and cache the label texture.
        sheet.layoutSubviews()
        surface.updateLabels(from: sheet)
        XCTAssertTrue(surface.hasRenderedLabels)

        // Clearing labels must release the texture cleanly.
        sheet.applyLabels(nil)
        surface.updateLabels(from: sheet)
        XCTAssertFalse(surface.hasRenderedLabels)
    }
}
#endif
