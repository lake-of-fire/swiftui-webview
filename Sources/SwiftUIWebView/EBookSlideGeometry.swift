import Foundation

public enum EBookSlideReadingDirection: String, Equatable, Hashable, Sendable {
    case ltr
    case rtl
}

public enum EBookSlideKind: String, Equatable, Hashable, Sendable {
    case sameSection
    case crossChapter
    case rubberBand
}

public struct EBookSlideCornerRadii: Equatable, Hashable, Sendable {
    public let topLeft: CGFloat
    public let topRight: CGFloat
    public let bottomLeft: CGFloat
    public let bottomRight: CGFloat

    public static let zero = EBookSlideCornerRadii()

    public init(
        topLeft: CGFloat = 0,
        topRight: CGFloat = 0,
        bottomLeft: CGFloat = 0,
        bottomRight: CGFloat = 0
    ) {
        self.topLeft = topLeft.isFinite ? max(0, topLeft) : 0
        self.topRight = topRight.isFinite ? max(0, topRight) : 0
        self.bottomLeft = bottomLeft.isFinite ? max(0, bottomLeft) : 0
        self.bottomRight = bottomRight.isFinite ? max(0, bottomRight) : 0
    }

    public init(
        topLeading: CGFloat,
        topTrailing: CGFloat,
        bottomLeading: CGFloat,
        bottomTrailing: CGFloat,
        isRightToLeft: Bool
    ) {
        if isRightToLeft {
            self.init(
                topLeft: topTrailing,
                topRight: topLeading,
                bottomLeft: bottomTrailing,
                bottomRight: bottomLeading
            )
        } else {
            self.init(
                topLeft: topLeading,
                topRight: topTrailing,
                bottomLeft: bottomLeading,
                bottomRight: bottomTrailing
            )
        }
    }

    public var isZero: Bool {
        topLeft <= 0 && topRight <= 0 && bottomLeft <= 0 && bottomRight <= 0
    }

    public func verticalEdgeInsets(isLeftSide: Bool) -> (top: CGFloat, bottom: CGFloat) {
        isLeftSide ? (topLeft, bottomLeft) : (topRight, bottomRight)
    }
}

public struct EBookSlideHighlightRevealTransition: Equatable, Sendable {
    public let fromHidden: Bool
    public let toHidden: Bool

    public init(fromHidden: Bool, toHidden: Bool) {
        self.fromHidden = fromHidden
        self.toHidden = toHidden
    }
}

public struct EBookSlideRGBA: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double
    public let isDisplayP3: Bool

    public init(r: Double, g: Double, b: Double, a: Double = 1.0, isDisplayP3: Bool = false) {
        self.r = r.isFinite ? max(0, min(1, r)) : 0
        self.g = g.isFinite ? max(0, min(1, g)) : 0
        self.b = b.isFinite ? max(0, min(1, b)) : 0
        self.a = a.isFinite ? max(0, min(1, a)) : 0
        self.isDisplayP3 = isDisplayP3
    }

    public var luma: Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

public struct EBookSlidePose: Equatable, Sendable {
    public let progress: Double
    public let currentX: CGFloat
    public let neighborX: CGFloat
    public let currentShade: Double
    public let neighborShade: Double
    public let currentLift: Double
    public let neighborLift: Double
}

public enum EBookSlideGeometry {
    public static let horizontalDragClaimThreshold: CGFloat = 4
    public static let flickVelocityThreshold: Double = 0.0009
    public static let flickMinProgress: Double = 0.08
    public static let flickSampleWindowMs: Double = 100
    public static let flickMinDtMs: Double = 8
    public static let flickMaxPauseMs: Double = 90
    public static let edgeShadowWidth: CGFloat = 20
    public static let parallaxRatio: Double = 0.35
    public static let underShadeMax: Double = 0.35
    public static let outgoingLiftMax: Double = 0.125
    public static let springOmega: Double = 22.0
    public static let springSettleEpsilon: Double = 0.001
    // Use a longer spring for committed turns only. Normalizing the final
    // sample lands exactly at the destination without a pause after motion.
    private static let commitSpringOmega = 12.5
    private static let commitSpringEpsilon = 0.005
    private static let springMaxDurationSec: Double = 0.65

    public static func parseCSSColor(_ raw: String?) -> EBookSlideRGBA? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "transparent" || trimmed == "clear" {
            return nil
        }
        if trimmed == "white" {
            return EBookSlideRGBA(r: 1, g: 1, b: 1, a: 1)
        }
        if trimmed == "black" {
            return EBookSlideRGBA(r: 0, g: 0, b: 0, a: 1)
        }
        if trimmed.hasPrefix("#") {
            let hex = trimmed.dropFirst()
            guard hex.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
                  let value = UInt64(hex, radix: 16) else {
                return nil
            }
            switch hex.count {
            case 3:
                return EBookSlideRGBA(
                    r: Double((value >> 8) & 0xF) / 15.0,
                    g: Double((value >> 4) & 0xF) / 15.0,
                    b: Double(value & 0xF) / 15.0,
                    a: 1
                )
            case 4:
                let a = Double(value & 0xF) / 15.0
                guard a > 0.01 else { return nil }
                return EBookSlideRGBA(
                    r: Double((value >> 12) & 0xF) / 15.0,
                    g: Double((value >> 8) & 0xF) / 15.0,
                    b: Double((value >> 4) & 0xF) / 15.0,
                    a: 1
                )
            case 6:
                return EBookSlideRGBA(
                    r: Double((value >> 16) & 0xFF) / 255.0,
                    g: Double((value >> 8) & 0xFF) / 255.0,
                    b: Double(value & 0xFF) / 255.0,
                    a: 1
                )
            case 8:
                let a = Double(value & 0xFF) / 255.0
                guard a > 0.01 else { return nil }
                return EBookSlideRGBA(
                    r: Double((value >> 24) & 0xFF) / 255.0,
                    g: Double((value >> 16) & 0xFF) / 255.0,
                    b: Double((value >> 8) & 0xFF) / 255.0,
                    a: 1
                )
            default:
                return nil
            }
        }
        if (trimmed.hasPrefix("rgb(") || trimmed.hasPrefix("rgba(")),
           trimmed.hasSuffix(")"),
           let openParen = trimmed.firstIndex(of: "(") {
            let inner = trimmed[trimmed.index(after: openParen)..<trimmed.index(before: trimmed.endIndex)]
            guard !inner.contains("("), !inner.contains(")") else { return nil }
            let cleaned = inner.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "/", with: " ")
            let tokens = cleaned.split(whereSeparator: { $0.isWhitespace })
            if tokens.count == 3 || tokens.count == 4 {
                let parseChan: (Substring) -> Double? = { tok in
                    if tok.hasSuffix("%") {
                        guard let pct = Double(tok.dropLast()), pct.isFinite else { return nil }
                        return pct / 100.0
                    }
                    guard let val = Double(tok), val.isFinite else { return nil }
                    return val / 255.0
                }
                let parseAlpha: (Substring) -> Double? = { tok in
                    if tok.hasSuffix("%") {
                        guard let pct = Double(tok.dropLast()), pct.isFinite else { return nil }
                        return pct / 100.0
                    }
                    guard let val = Double(tok), val.isFinite else { return nil }
                    return val
                }
                if let r = parseChan(tokens[0]), let g = parseChan(tokens[1]), let b = parseChan(tokens[2]) {
                    let a: Double
                    if tokens.count == 4 {
                        guard let parsedAlpha = parseAlpha(tokens[3]) else { return nil }
                        a = parsedAlpha
                    } else {
                        a = 1.0
                    }
                    guard a > 0.01 else { return nil }
                    return EBookSlideRGBA(r: r, g: g, b: b, a: 1)
                }
            }
        }
        if trimmed.hasPrefix("color("),
           trimmed.hasSuffix(")"),
           let openParen = trimmed.firstIndex(of: "(") {
            let inner = trimmed[trimmed.index(after: openParen)..<trimmed.index(before: trimmed.endIndex)]
            guard !inner.contains("("), !inner.contains(")") else { return nil }
            let cleaned = inner.replacingOccurrences(of: "/", with: " ")
            let tokens = cleaned.split(whereSeparator: { $0.isWhitespace })
            if tokens.count == 4 || tokens.count == 5 {
                let colorSpace = String(tokens[0])
                if colorSpace == "srgb" || colorSpace == "display-p3" {
                    let parseUnit: (Substring) -> Double? = { tok in
                        if tok.hasSuffix("%") {
                            guard let pct = Double(tok.dropLast()), pct.isFinite else { return nil }
                            return pct / 100.0
                        }
                        guard let val = Double(tok), val.isFinite else { return nil }
                        return val
                    }
                    if let r = parseUnit(tokens[1]), let g = parseUnit(tokens[2]), let b = parseUnit(tokens[3]) {
                        let a: Double
                        if tokens.count == 5 {
                            guard let parsedAlpha = parseUnit(tokens[4]) else { return nil }
                            a = parsedAlpha
                        } else {
                            a = 1.0
                        }
                        guard a > 0.01 else { return nil }
                        return EBookSlideRGBA(r: r, g: g, b: b, a: 1, isDisplayP3: colorSpace == "display-p3")
                    }
                }
            }
        }
        return nil
    }

    public static func paperLiftStrength(luma: Double) -> Double {
        guard luma.isFinite else { return 0 }
        if luma <= 0.06 { return outgoingLiftMax }
        if luma >= 0.22 { return 0 }
        return outgoingLiftMax * ((0.22 - luma) / (0.22 - 0.06))
    }

    public static func isNearBlackPaper(luma: Double) -> Bool {
        luma.isFinite && luma < 0.08
    }

    public static func slideGeometry(
        value: Double,
        turn: Int,
        reading: EBookSlideReadingDirection,
        width: CGFloat,
        paperLiftMax: Double = 0
    ) -> EBookSlidePose {
        let progress = value.isFinite ? max(0, min(1, value)) : 0
        let extent = width.isFinite ? max(0, Double(width)) : 0
        let sign: Double = reading == .rtl ? 1 : -1
        let liftMax = paperLiftMax.isFinite ? max(0, min(outgoingLiftMax, paperLiftMax)) : 0
        let currentX = sign * extent * (turn == 1 ? progress : -parallaxRatio * progress)
        let neighborX = sign * extent * (turn == 1 ? -parallaxRatio * (1 - progress) : 1 - progress)
        let currentShade = turn == -1 ? underShadeMax * progress : 0
        let neighborShade = turn == 1 ? underShadeMax * (1 - progress) : 0
        return EBookSlidePose(
            progress: progress,
            currentX: CGFloat(currentX),
            neighborX: CGFloat(neighborX),
            currentShade: currentShade,
            neighborShade: neighborShade,
            currentLift: liftMax * progress,
            neighborLift: 0
        )
    }

    public static func edgeRubberBandOffset(
        value: Double,
        turn: Int,
        reading: EBookSlideReadingDirection,
        width: CGFloat
    ) -> CGFloat {
        let progress = value.isFinite ? max(0, min(1, value)) : 0
        let extent = width.isFinite ? max(0, Double(width)) : 0
        let sign: Double = (reading == .rtl ? 1 : -1) * (turn == 1 ? 1 : -1)
        return CGFloat(sign * extent * 0.14 * (1 - exp(-progress * 3)))
    }

    public static func adjustedDragOriginX(
        startX: CGFloat,
        currentX: CGFloat,
        threshold: CGFloat = horizontalDragClaimThreshold
    ) -> CGFloat {
        guard startX.isFinite, currentX.isFinite else { return startX }
        let dx = currentX - startX
        let clampedThreshold = max(0, threshold)
        guard abs(dx) > 0, clampedThreshold > 0 else { return startX }
        let shift = min(abs(dx), clampedThreshold)
        return dx > 0 ? (startX + shift) : (startX - shift)
    }

    public static func shouldCommitSlideDrag(progress: Double, velocity: Double = 0) -> Bool {
        let clamped = progress.isFinite ? max(0, min(1, progress)) : 0
        let speed = velocity.isFinite ? velocity : 0
        if speed >= flickVelocityThreshold && clamped >= flickMinProgress { return true }
        if speed <= -flickVelocityThreshold { return false }
        return clamped >= 0.5
    }

    private static func clampedSpringInitialVelocitySec(delta: Double, velocityPerMs: Double?, omega: Double) -> Double {
        guard delta.isFinite, delta != 0, let velocityPerMs, velocityPerMs.isFinite else { return 0 }
        let v0 = velocityPerMs * 1000.0
        let limit = omega * delta
        return delta > 0
            ? max(0, min(limit, v0))
            : max(limit, min(0, v0))
    }

    public static func settleDurationMs(start: Double, end: Double, velocity: Double = 0) -> Double {
        let delta = (start.isFinite && end.isFinite) ? (end - start) : 1.0
        let absDelta = min(1.0, abs(delta))
        let omega = end == 1 ? commitSpringOmega : springOmega
        let epsilon = end == 1 ? commitSpringEpsilon : springSettleEpsilon
        if absDelta <= epsilon { return 0 }
        let absV0 = abs(clampedSpringInitialVelocitySec(delta: delta, velocityPerMs: velocity, omega: omega))
        func remaining(_ seconds: Double) -> Double {
            (absDelta + (omega * absDelta - absV0) * seconds) * exp(-omega * seconds)
        }
        var lo = 0.0
        var hi = springMaxDurationSec
        if remaining(hi) > epsilon {
            return (hi * 1000.0).rounded()
        }
        for _ in 0..<20 {
            let mid = 0.5 * (lo + hi)
            if remaining(mid) > epsilon {
                lo = mid
            } else {
                hi = mid
            }
        }
        return (hi * 1000.0).rounded()
    }

    public static func settleProgress(
        t: Double,
        start: Double,
        end: Double,
        velocity: Double? = nil,
        duration: Double? = nil
    ) -> Double {
        let clampedT = t.isFinite ? max(0, min(1, t)) : 1
        if clampedT <= 0 { return start }
        if clampedT >= 1 || start == end { return end }
        let delta = end - start
        let durationMs: Double
        if let duration, duration.isFinite, duration > 0 {
            durationMs = duration
        } else {
            durationMs = settleDurationMs(start: start, end: end, velocity: velocity ?? 0)
        }
        if durationMs <= 0 { return end }
        let totalSec = durationMs / 1000.0
        let omega = end == 1 ? commitSpringOmega : springOmega
        let v0 = clampedSpringInitialVelocitySec(delta: delta, velocityPerMs: velocity, omega: omega)
        let coeffB = omega * delta - v0
        func evalRaw(_ tau: Double) -> Double {
            end - (delta + coeffB * tau) * exp(-omega * tau)
        }
        let endRaw = evalRaw(totalSec)
        let span = endRaw - start
        if abs(span) <= 1e-12 { return end }
        let raw = evalRaw(clampedT * totalSec)
        let normalized = (raw - start) / span
        return start + delta * max(0, min(1, normalized))
    }

    public static func edgeShadowMetrics(
        pose: EBookSlidePose,
        turn: Int,
        reading: EBookSlideReadingDirection,
        width: CGFloat
    ) -> (visible: Bool, isLeftSide: Bool, x: CGFloat, opacity: Float) {
        let visible = pose.progress > 0 && pose.progress < 1 && width > 0
        let rtl = reading == .rtl
        guard visible else {
            return (false, rtl, 0, 0)
        }
        let topSheetX = turn > 0 ? pose.currentX : pose.neighborX
        let edgeX = rtl ? topSheetX - edgeShadowWidth : topSheetX + width
        let fade = min(1, min(pose.progress * 10, (1 - pose.progress) * 10))
        return (true, rtl, edgeX, Float(fade))
    }

    public struct VelocitySample: Equatable, Sendable {
        public let signed: Double
        public let timeMs: Double
        public init(signed: Double, timeMs: Double) {
            self.signed = signed
            self.timeMs = timeMs
        }
    }

    public static func releaseVelocity(
        samples: [VelocitySample],
        releaseTimeMs: Double,
        direction: Int
    ) -> Double {
        guard samples.count >= 2, releaseTimeMs.isFinite,
              let latest = samples.last,
              latest.timeMs.isFinite, latest.signed.isFinite else { return 0 }
        let prev = samples[samples.count - 2]
        guard prev.timeMs.isFinite, prev.signed.isFinite else { return 0 }
        if releaseTimeMs - latest.timeMs > flickMaxPauseMs { return 0 }
        let cutoff = releaseTimeMs - flickSampleWindowMs
        let trailingDelta = latest.signed - prev.signed
        let trailingSign = trailingDelta > 0 ? 1 : (trailingDelta < 0 ? -1 : 0)
        var startIdx = samples.count - 2
        while startIdx > 0 {
            let candidate = samples[startIdx - 1]
            guard candidate.timeMs.isFinite, candidate.signed.isFinite,
                  candidate.timeMs >= cutoff else { break }
            let stepDelta = samples[startIdx].signed - candidate.signed
            let stepSign = stepDelta > 0 ? 1 : (stepDelta < 0 ? -1 : 0)
            if trailingSign != 0 && stepSign != 0 && stepSign != trailingSign { break }
            startIdx -= 1
        }
        let earliest = samples[startIdx]
        let dt = latest.timeMs - earliest.timeMs
        guard dt.isFinite, dt >= flickMinDtMs && dt <= flickSampleWindowMs * 2 else { return 0 }
        let velocity = ((latest.signed - earliest.signed) * Double(direction)) / dt
        return velocity.isFinite ? velocity : 0
    }
}
