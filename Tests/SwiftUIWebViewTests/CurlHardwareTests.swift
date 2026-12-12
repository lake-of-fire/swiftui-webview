#if DEBUG && os(iOS) && !targetEnvironment(simulator)
import Metal
import UIKit
import XCTest
@testable import SwiftUIWebView

/// A single short sweep at native resolution. This isolates the curl pass
/// from WebKit capture, durable navigation and the reader's other UI.
@MainActor
private final class CurlPresentationProbe: NSObject {
    let surface: EBookCurlSurface
    var firstRequest: CFTimeInterval?
    var firstSubmissionMS: Double?
    var firstReturnMS: Double?
    var firstTargetMS: Double?
    var firstGPUCompletionMS: Double?
    var presentations: [(submission: Int, timestamp: CFTimeInterval)] = []
    var gpuTimes: [Double] = []
    var submitted = 0
    var finished = false
    var missed = 0

    init(surface: EBookCurlSurface) {
        self.surface = surface
        super.init()
        surface.observeSubmission = { [weak self] drawable, command in
            guard let self, let start = self.firstRequest else { return }
            if self.submitted == 0 {
                self.firstSubmissionMS = (CACurrentMediaTime() - start) * 1000
            }
            self.submitted += 1
            let index = self.submitted
            drawable.addPresentedHandler { [weak self] drawable in
                let timestamp = drawable.presentedTime
                guard timestamp > 0 else { return }
                Task { @MainActor [weak self] in self?.presentations.append((index, timestamp)) }
            }
            command.addCompletedHandler { [weak self] command in
                let ms = (command.gpuEndTime - command.gpuStartTime) * 1000
                let elapsed = (command.gpuEndTime - start) * 1000
                Task { @MainActor [weak self] in
                    self?.gpuTimes.append(ms)
                    if index == 1 { self?.firstGPUCompletionMS = elapsed }
                }
            }
        }
    }

    @objc func tick(_ link: CADisplayLink) {
        let start = CACurrentMediaTime()
        if firstRequest == nil {
            firstRequest = start
            firstTargetMS = (link.targetTimestamp - start) * 1000
        }
        let seconds = start - (firstRequest ?? start)
        if seconds >= 1.25 {
            link.invalidate()
            finished = true
            return
        }
        let progress = 0.06 + 0.87 * (0.5 - 0.5 * cos(seconds * 2 * .pi / 1.25))
        guard surface.draw(amount: progress, rtl: true) else {
            missed += 1
            return
        }
        if firstReturnMS == nil, let firstRequest {
            firstReturnMS = (CACurrentMediaTime() - firstRequest) * 1000
        }
    }
}

final class CurlHardwareTests: XCTestCase {
    @MainActor
    func testOnePreparedTurn() async throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: { $0.isKeyWindow }))
        let host = try XCTUnwrap(window.rootViewController?.view)
        let screen = try XCTUnwrap(window.windowScene?.screen)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = screen.scale
        let bitmap = UIGraphicsImageRenderer(size: host.bounds.size, format: format)
        let pages = (0...1).map { i in
            let source = PageCurlFixtures.page(dark: true, index: i)
            return bitmap.image { _ in source.draw(in: host.bounds) }
        }
        let renderer = try XCTUnwrap(CurlRenderer())
        let start = CACurrentMediaTime()
        renderer.textures.prepareWindow([(image: pages[0], entryID: 1)])
        for _ in 0..<200 where renderer.textures.texture(for: pages[0]) == nil {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let uploadMS = (CACurrentMediaTime() - start) * 1000
        let page = try XCTUnwrap(renderer.textures.texture(for: pages[0]))
        let under = UIImageView(image: pages[1])
        under.frame = host.bounds
        let surface = try XCTUnwrap(EBookCurlSurface(
            bounds: host.bounds, renderer: renderer, image: pages[0],
            paper: EBookSlideRGBA(r: 0.08, g: 0.10, b: 0.14), startY: host.bounds.height * 0.91
        ))
        surface.currentY = host.bounds.height * 0.74
        host.addSubview(under)
        host.addSubview(surface)
        let probe = CurlPresentationProbe(surface: surface)
        let link = CADisplayLink(target: probe, selector: #selector(CurlPresentationProbe.tick(_:)))
        defer {
            link.invalidate()
            surface.removeFromSuperview()
            under.removeFromSuperview()
        }
        let hz = Float(screen.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        for _ in 0..<200 where !probe.finished { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(probe.finished)
        let presented = probe.presentations.sorted { $0.timestamp < $1.timestamp }
        let firstVisible = try XCTUnwrap(presented.first)
        let times = presented.map { $0.timestamp }
        let first = firstVisible.timestamp
        let last = try XCTUnwrap(times.last)
        let requested = try XCTUnwrap(probe.firstRequest)
        let acquired = try XCTUnwrap(probe.firstSubmissionMS)
        let returned = try XCTUnwrap(probe.firstReturnMS)
        let target = try XCTUnwrap(probe.firstTargetMS)
        let gpuCompletion = try XCTUnwrap(probe.firstGPUCompletionMS)
        let intervals: [Double] = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        let gpu = probe.gpuTimes.sorted()
        XCTAssertGreaterThan(times.count, 2)
        guard last > first, !intervals.isEmpty, !gpu.isEmpty else { return XCTFail("Missing presentation data") }
        let evidence = """
        \(page.width)x\(page.height), screen \(hz) Hz, low power \(ProcessInfo.processInfo.isLowPowerModeEnabled)
        Submitted \(probe.submitted), presented \(times.count), drawable misses \(probe.missed)
        Presented FPS \(Double(times.count - 1) / (last - first))
        Presentation interval ms, median \(intervals[intervals.count/2]), p95 \(intervals[intervals.count*95/100]), worst \(intervals[intervals.count-1])
        First draw ms, through drawable and encode \(acquired), through schedule and present call \(returned)
        First target ms \(target), first GPU completion ms \(gpuCompletion), first visible submission \(firstVisible.submission)
        GPU ms, median \(gpu[gpu.count/2]), p95 \(gpu[gpu.count*95/100])
        Initial upload incl polling ms \(uploadMS), prepared first request to presentation ms \((first-requested)*1000)
        Texture allocation bytes \(renderer.textures.bytes)
        """
        let result = XCTAttachment(string: evidence)
        result.name = "Prepared curl on device"
        result.lifetime = .keepAlways
        add(result)
    }
}
#endif
