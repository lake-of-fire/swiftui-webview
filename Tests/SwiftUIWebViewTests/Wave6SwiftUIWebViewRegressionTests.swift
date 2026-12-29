import Foundation
import XCTest
@testable import SwiftUIWebView

final class Wave6SwiftUIWebViewRegressionTests: XCTestCase {
    func testEBookSlideRGBAClampsNonFiniteChannelsToZero() {
        let color = EBookSlideRGBA(r: .nan, g: .infinity, b: -.infinity, a: .nan)
        XCTAssertEqual(color.r, 0)
        XCTAssertEqual(color.g, 0)
        XCTAssertEqual(color.b, 0)
        XCTAssertEqual(color.a, 0)

        let clamped = EBookSlideRGBA(r: -0.5, g: 1.5, b: 0.25, a: 2.0)
        XCTAssertEqual(clamped.r, 0)
        XCTAssertEqual(clamped.g, 1)
        XCTAssertEqual(clamped.b, 0.25, accuracy: 1e-12)
        XCTAssertEqual(clamped.a, 1)
    }

    func testParseCSSColorRejectsInvalidHexSyntax() {
        let invalid = [
            "#12z", "#0x1234", "# fff", "#12345z",
            "#", "#12", "#12345", "#1234567", "#123456789", "#-123"
        ]
        for raw in invalid {
            XCTAssertNil(EBookSlideGeometry.parseCSSColor(raw), "Expected nil for \(raw)")
        }

        let shortRGB = EBookSlideGeometry.parseCSSColor("#f0a")
        XCTAssertEqual(shortRGB?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGB?.g ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGB?.b ?? -1, 10.0 / 15.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGB?.a ?? -1, 1.0, accuracy: 1e-6)

        let shortRGBA = EBookSlideGeometry.parseCSSColor("#f0a8")
        XCTAssertEqual(shortRGBA?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGBA?.g ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGBA?.b ?? -1, 10.0 / 15.0, accuracy: 1e-6)
        XCTAssertEqual(shortRGBA?.a ?? -1, 1.0, accuracy: 1e-6)

        let hex6 = EBookSlideGeometry.parseCSSColor("#12ab34")
        XCTAssertEqual(hex6?.r ?? -1, Double(0x12) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex6?.g ?? -1, Double(0xab) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex6?.b ?? -1, Double(0x34) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex6?.a ?? -1, 1.0, accuracy: 1e-6)

        let hex8 = EBookSlideGeometry.parseCSSColor("#12ab34ff")
        XCTAssertEqual(hex8?.r ?? -1, Double(0x12) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex8?.g ?? -1, Double(0xab) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex8?.b ?? -1, Double(0x34) / 255.0, accuracy: 1e-6)
        XCTAssertEqual(hex8?.a ?? -1, 1.0, accuracy: 1e-6)

        XCTAssertNil(EBookSlideGeometry.parseCSSColor("#00000000"))
    }

    func testParseCSSColorRejectsNonFiniteChannelsInvalidAlphaAndTrailingJunk() {
        let invalid = [
            "rgb(nan, 0, 0)",
            "rgb(inf, 0, 0)",
            "rgb(255, -inf, 0)",
            "rgb(nan%, 0%, 0%)",
            "rgba(255, 0, 0, garbage)",
            "rgba(255, 0, 0, bad%)",
            "rgba(255, 0, 0, nan)",
            "rgba(255, 0, 0, inf)",
            "rgb(255, 0, 0) extra",
            "rgb(255, 0, 0) + rgb(0, 255, 0)",
            "rgb(255, 0, 0, 1, 2)",
            "rgb((255), 0, 0)",
            "color(srgb nan 0 0)",
            "color(srgb 1 0 0 / garbage)",
            "color(srgb 1 0 0 / inf)",
            "color(srgb 1 0 0) trailing",
            "color(srgb 1 0 0 1 2)",
            "color(display-p3 1 0 0 / bad)"
        ]
        for raw in invalid {
            XCTAssertNil(EBookSlideGeometry.parseCSSColor(raw), "Expected nil for \(raw)")
        }

        let rgb = EBookSlideGeometry.parseCSSColor("rgb(255, 128, 0)")
        XCTAssertEqual(rgb?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(rgb?.g ?? -1, 128.0 / 255.0, accuracy: 1e-6)
        XCTAssertEqual(rgb?.b ?? -1, 0.0, accuracy: 1e-6)

        let rgbPct = EBookSlideGeometry.parseCSSColor("rgb(100% 50% 0% / 50%)")
        XCTAssertEqual(rgbPct?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(rgbPct?.g ?? -1, 0.5, accuracy: 1e-6)
        XCTAssertEqual(rgbPct?.b ?? -1, 0.0, accuracy: 1e-6)

        let rgba = EBookSlideGeometry.parseCSSColor("rgba(255, 0, 0, 0.5)")
        XCTAssertEqual(rgba?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(rgba?.g ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(rgba?.b ?? -1, 0.0, accuracy: 1e-6)

        let srgb = EBookSlideGeometry.parseCSSColor("color(srgb 0.2 0.4 0.6 / 0.8)")
        XCTAssertEqual(srgb?.r ?? -1, 0.2, accuracy: 1e-6)
        XCTAssertEqual(srgb?.g ?? -1, 0.4, accuracy: 1e-6)
        XCTAssertEqual(srgb?.b ?? -1, 0.6, accuracy: 1e-6)
        XCTAssertEqual(srgb?.isDisplayP3, false)

        let p3 = EBookSlideGeometry.parseCSSColor("color(display-p3 1 0.5 0 / 50%)")
        XCTAssertEqual(p3?.r ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(p3?.g ?? -1, 0.5, accuracy: 1e-6)
        XCTAssertEqual(p3?.b ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(p3?.isDisplayP3, true)
    }

    func testReleaseVelocityRejectsNonFiniteSamplesAndStopsWalkBackAtCorruptSample() {
        let nonFiniteLatest = [
            EBookSlideGeometry.VelocitySample(signed: 0.1, timeMs: 120),
            EBookSlideGeometry.VelocitySample(signed: .nan, timeMs: 150)
        ]
        XCTAssertEqual(EBookSlideGeometry.releaseVelocity(samples: nonFiniteLatest, releaseTimeMs: 160, direction: 1), 0)

        let nonFiniteLatestTime = [
            EBookSlideGeometry.VelocitySample(signed: 0.1, timeMs: 120),
            EBookSlideGeometry.VelocitySample(signed: 0.2, timeMs: .infinity)
        ]
        XCTAssertEqual(EBookSlideGeometry.releaseVelocity(samples: nonFiniteLatestTime, releaseTimeMs: 160, direction: 1), 0)

        let nonFinitePrev = [
            EBookSlideGeometry.VelocitySample(signed: .infinity, timeMs: 120),
            EBookSlideGeometry.VelocitySample(signed: 0.2, timeMs: 150)
        ]
        XCTAssertEqual(EBookSlideGeometry.releaseVelocity(samples: nonFinitePrev, releaseTimeMs: 160, direction: 1), 0)

        let nonFinitePrevTime = [
            EBookSlideGeometry.VelocitySample(signed: 0.1, timeMs: .nan),
            EBookSlideGeometry.VelocitySample(signed: 0.2, timeMs: 150)
        ]
        XCTAssertEqual(EBookSlideGeometry.releaseVelocity(samples: nonFinitePrevTime, releaseTimeMs: 160, direction: 1), 0)

        let corruptEarlier = [
            EBookSlideGeometry.VelocitySample(signed: .nan, timeMs: 100),
            EBookSlideGeometry.VelocitySample(signed: 0.1, timeMs: 120),
            EBookSlideGeometry.VelocitySample(signed: 0.2, timeMs: 150)
        ]
        XCTAssertEqual(
            EBookSlideGeometry.releaseVelocity(samples: corruptEarlier, releaseTimeMs: 160, direction: 1),
            (0.2 - 0.1) / 30.0,
            accuracy: 1e-6
        )
    }

    func testNormalizedHostAndDomainURLHandleMixedCaseSubdomains() {
        let wwwURL = URL(string: "https://WWW.Example.com/article")!
        XCTAssertEqual(wwwURL.normalizedHost(stripWWWSubdomainOnly: true), "Example.com")
        XCTAssertEqual(wwwURL.normalizedHost(stripWWWSubdomainOnly: false), "Example.com")
        XCTAssertEqual(wwwURL.domainURL.absoluteString, "https://Example.com")

        let mobileURL = URL(string: "https://Mobile.Example.com/article")!
        XCTAssertEqual(mobileURL.normalizedHost(stripWWWSubdomainOnly: true), "Mobile.Example.com")
        XCTAssertEqual(mobileURL.normalizedHost(stripWWWSubdomainOnly: false), "Example.com")
        XCTAssertEqual(mobileURL.domainURL.absoluteString, "https://Example.com")

        let mURL = URL(string: "https://M.Example.com/article")!
        XCTAssertEqual(mURL.normalizedHost(stripWWWSubdomainOnly: true), "M.Example.com")
        XCTAssertEqual(mURL.normalizedHost(stripWWWSubdomainOnly: false), "Example.com")
        XCTAssertEqual(mURL.domainURL.absoluteString, "https://Example.com")
    }
}
