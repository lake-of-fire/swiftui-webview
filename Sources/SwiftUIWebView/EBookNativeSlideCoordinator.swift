import SwiftUI
import WebKit
import Foundation
import CoreFoundation
import QuartzCore
#if DEBUG
import OSLog
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Native EPUB 3-Page Snapshot Slide Model & Geometry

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

public struct EBookMarkReadFaceAppearance: Equatable {
    public static let percentLabelColor = Color.secondary

    public let usesNativeGlassVisibleStyle: Bool
    public let showsCustomDropShadow: Bool
    public let unreadCheckmarkColor: Color

    public static func resolve(
        supportsLiquidGlass: Bool,
        isRead: Bool,
        isPressed: Bool,
        isNavigationHidden: Bool
    ) -> Self {
        let usesMarkedReadAppearance = isRead || isPressed
        let usesNativeGlassVisibleStyle = supportsLiquidGlass
            && !isRead
            && !isNavigationHidden
        let showsCustomDropShadow = !usesMarkedReadAppearance
            && !supportsLiquidGlass
        return Self(
            usesNativeGlassVisibleStyle: usesNativeGlassVisibleStyle,
            showsCustomDropShadow: showsCustomDropShadow,
            unreadCheckmarkColor: isNavigationHidden ? percentLabelColor : .primary
        )
    }
}

public struct EBookSlideSheetLabels: Equatable, Sendable {
    public let topPrimaryText: String
    public let topSecondaryText: String
    public let bottomPercentText: String
    public let topInset: CGFloat
    public let bottomPadding: CGFloat
    public let showsMarkReadButton: Bool
    public let markReadIsRead: Bool
    public fileprivate(set) var markReadCanUnmark: Bool
    public let markReadCommandPending: Bool
    public let markReadNavHidden: Bool
    public let markReadBottomPadding: CGFloat
    public let isDarkMode: Bool

    public init(
        topPrimaryText: String = "",
        topSecondaryText: String = "",
        bottomPercentText: String = "",
        topInset: CGFloat = 0,
        bottomPadding: CGFloat = 73,
        showsMarkReadButton: Bool = false,
        markReadIsRead: Bool = false,
        markReadCanUnmark: Bool = false,
        markReadCommandPending: Bool = false,
        markReadNavHidden: Bool = false,
        markReadBottomPadding: CGFloat = 27,
        isDarkMode: Bool = false
    ) {
        self.topPrimaryText = topPrimaryText
        self.topSecondaryText = topSecondaryText
        self.bottomPercentText = bottomPercentText
        self.topInset = topInset.isFinite ? max(0, topInset) : 0
        self.bottomPadding = bottomPadding.isFinite ? max(0, bottomPadding) : 73
        self.showsMarkReadButton = showsMarkReadButton
        self.markReadIsRead = markReadIsRead
        self.markReadCanUnmark = markReadIsRead && markReadCanUnmark
        self.markReadCommandPending = markReadIsRead && markReadCommandPending
        self.markReadNavHidden = markReadNavHidden
        self.markReadBottomPadding = markReadBottomPadding.isFinite ? max(0, markReadBottomPadding) : 27
        self.isDarkMode = isDarkMode
    }

    public var isEmpty: Bool {
        topPrimaryText.isEmpty
            && topSecondaryText.isEmpty
            && bottomPercentText.isEmpty
            && !showsMarkReadButton
    }
}

public struct EBookSlideChromeLabels: Equatable, Sendable {
    public let bookTitleLabel: String
    public let pagesLeftLabel: String
    public let showsTopLabels: Bool
    public let showsPagesLeft: Bool
    public let allowsTopLabelsWhenNavVisible: Bool
    public let usesPhoneTopLayout: Bool
    public let bottomPercentText: String
    public let currentPageNumber: Int?
    public let totalBookPages: Int?
    public let topInset: CGFloat
    public let bottomPadding: CGFloat
    public let sectionIndex: Int?
    public let sectionPageIndex: Int?
    public let showsMarkReadButton: Bool
    public let hidesMarkReadWhenNavHidden: Bool
    public let currentPageIsRead: Bool
    public fileprivate(set) var currentPageCanUnmark: Bool
    public let currentPageMarkReadCommandPending: Bool
    public let liveNavigationHidden: Bool?
    public let markReadBottomPadding: CGFloat
    public let isDarkMode: Bool

    public init(
        bookTitleLabel: String,
        pagesLeftLabel: String,
        showsTopLabels: Bool,
        showsPagesLeft: Bool,
        allowsTopLabelsWhenNavVisible: Bool,
        usesPhoneTopLayout: Bool,
        bottomPercentText: String,
        currentPageNumber: Int?,
        totalBookPages: Int?,
        topInset: CGFloat,
        bottomPadding: CGFloat,
        sectionIndex: Int? = nil,
        sectionPageIndex: Int? = nil,
        showsMarkReadButton: Bool = false,
        hidesMarkReadWhenNavHidden: Bool = false,
        currentPageIsRead: Bool = false,
        currentPageCanUnmark: Bool = false,
        currentPageMarkReadCommandPending: Bool = false,
        liveNavigationHidden: Bool? = nil,
        markReadBottomPadding: CGFloat = 27,
        isDarkMode: Bool = false
    ) {
        self.bookTitleLabel = bookTitleLabel
        self.pagesLeftLabel = pagesLeftLabel
        self.showsTopLabels = showsTopLabels
        self.showsPagesLeft = showsPagesLeft
        self.allowsTopLabelsWhenNavVisible = allowsTopLabelsWhenNavVisible
        self.usesPhoneTopLayout = usesPhoneTopLayout
        self.bottomPercentText = bottomPercentText
        self.currentPageNumber = currentPageNumber
        self.totalBookPages = totalBookPages
        self.topInset = topInset.isFinite ? max(0, topInset) : 0
        self.bottomPadding = bottomPadding.isFinite ? max(0, bottomPadding) : 73
        self.sectionIndex = sectionIndex
        self.sectionPageIndex = sectionPageIndex
        self.showsMarkReadButton = showsMarkReadButton
        self.hidesMarkReadWhenNavHidden = hidesMarkReadWhenNavHidden
        self.currentPageIsRead = currentPageIsRead
        self.currentPageCanUnmark = currentPageIsRead && currentPageCanUnmark
        self.currentPageMarkReadCommandPending = currentPageIsRead && currentPageMarkReadCommandPending
        self.liveNavigationHidden = liveNavigationHidden
        self.markReadBottomPadding = markReadBottomPadding.isFinite ? max(0, markReadBottomPadding) : 27
        self.isDarkMode = isDarkMode
    }

    public static func formattedPercent(currentPageNumber: Int, totalPages: Int) -> String {
        guard totalPages > 0 else { return "" }
        if totalPages == 1 { return "0%" }
        let clamped = min(max(currentPageNumber, 1), totalPages)
        let percent = (Double(clamped - 1) / Double(totalPages - 1)) * 100.0
        return "\(Int(percent.rounded()))%"
    }

    public static func formattedPagesLeft(targetPage: Int, totalSectionPages: Int, hasNextSection: Bool) -> String {
        let readableTotal = max(0, totalSectionPages - 2)
        let remaining = max(0, readableTotal - targetPage)
        guard remaining > 0 else { return "" }
        let scope = hasNextSection ? "chapter" : "book"
        return remaining == 1 ? "1 page left in \(scope)" : "\(remaining) pages left in \(scope)"
    }

    public func resolvedLabels(
        forPage pageIndex: Int,
        sourcePage: Int,
        sectionIndex currentSectionIndex: Int,
        totalSectionPages: Int,
        hasNextSection: Bool,
        navHidden: Bool,
        kind: EBookSlideKind,
        isCurrentSheet: Bool,
        direction: Int = 1,
        pageIsReadOverride: Bool? = nil,
        pageCanUnmarkOverride: Bool? = nil,
        isChainedContinuation: Bool = false,
        markReadNavHidden: Bool? = nil
    ) -> EBookSlideSheetLabels {
        let anchorPage = (self.sectionIndex == currentSectionIndex ? self.sectionPageIndex : nil) ?? sourcePage
        let pageDelta = pageIndex - anchorPage
        // Only the first outgoing card is the original live overlay. Returning
        // to its page in a chain carries the visibility of the arriving card.
        let isLiveAnchor = isCurrentSheet && pageDelta == 0 && !isChainedContinuation
        let navHidden = isLiveAnchor ? liveNavigationHidden ?? navHidden : navHidden
        let resolvedMarkReadNavHidden = isLiveAnchor
            ? (liveNavigationHidden ?? markReadNavHidden ?? navHidden)
            : (markReadNavHidden ?? navHidden)
        let resolvedMarkRead: (visible: Bool, isRead: Bool) = {
            guard showsMarkReadButton else { return (false, false) }
            if hidesMarkReadWhenNavHidden && resolvedMarkReadNavHidden {
                return (false, false)
            }
            if kind == .crossChapter && !isCurrentSheet {
                return (false, false)
            }
            if let pageIsReadOverride {
                return (true, pageIsReadOverride)
            }
            if pageDelta == 0 {
                return (true, currentPageIsRead)
            }
            return (false, false)
        }()
        // The slide is presentation only. A neighboring page never inherits
        // the anchor's Undo appearance just because both pages are read.
        let canUnmark = resolvedMarkRead.isRead
            && (pageCanUnmarkOverride ?? (pageDelta == 0 && currentPageCanUnmark))
        let resolvedPercent: String = {
            guard !bottomPercentText.isEmpty else { return "" }
            if kind == .crossChapter && !isCurrentSheet {
                if let currentPageNumber, let totalBookPages, totalBookPages > 0 {
                    let readableLastPage = max(1, totalSectionPages - 2)
                    let crossDelta = direction >= 0
                        ? (readableLastPage - anchorPage + 1)
                        : (0 - anchorPage)
                    return Self.formattedPercent(
                        currentPageNumber: currentPageNumber + crossDelta,
                        totalPages: totalBookPages
                    )
                }
                return bottomPercentText
            }
            if isCurrentSheet && pageDelta == 0 {
                return bottomPercentText
            }
            if let currentPageNumber, let totalBookPages, totalBookPages > 0 {
                return Self.formattedPercent(
                    currentPageNumber: currentPageNumber + pageDelta,
                    totalPages: totalBookPages
                )
            }
            return bottomPercentText
        }()
        // The anchor owns the live visibility. Chained outgoing sheets and
        // destinations use their own navigation state, even on a reversal.
        let showTop = isLiveAnchor ? showsTopLabels
            : !navHidden && (allowsTopLabelsWhenNavVisible || !usesPhoneTopLayout)
        let resolvedPagesLeft: String = {
            guard showTop, kind != .crossChapter || isCurrentSheet else { return "" }
            if usesPhoneTopLayout {
                let isSheetRead = pageIsReadOverride ?? (pageDelta == 0 ? currentPageIsRead : false)
                if isSheetRead {
                    return ""
                }
                if isLiveAnchor && !showsPagesLeft {
                    return ""
                }
            }
            if isLiveAnchor {
                return pagesLeftLabel
            }
            return Self.formattedPagesLeft(
                targetPage: pageIndex,
                totalSectionPages: totalSectionPages,
                hasNextSection: hasNextSection
            )
        }()
        let topPrimary = usesPhoneTopLayout && showTop ? bookTitleLabel : resolvedPagesLeft
        let topSecondary = usesPhoneTopLayout ? resolvedPagesLeft : ""
        return EBookSlideSheetLabels(
            topPrimaryText: topPrimary,
            topSecondaryText: topSecondary,
            bottomPercentText: resolvedPercent,
            topInset: topInset,
            bottomPadding: bottomPadding,
            showsMarkReadButton: resolvedMarkRead.visible,
            markReadIsRead: resolvedMarkRead.isRead,
            markReadCanUnmark: canUnmark,
            markReadCommandPending: isLiveAnchor && currentPageMarkReadCommandPending,
            markReadNavHidden: resolvedMarkReadNavHidden,
            markReadBottomPadding: markReadBottomPadding,
            isDarkMode: isDarkMode
        )
    }
}

public struct EBookSlideRGBA: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double
    public let isDisplayP3: Bool

    public init(r: Double, g: Double, b: Double, a: Double = 1.0, isDisplayP3: Bool = false) {
        self.r = max(0, min(1, r))
        self.g = max(0, min(1, g))
        self.b = max(0, min(1, b))
        self.a = max(0, min(1, a))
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
            let hex = String(trimmed.dropFirst())
            var value: UInt64 = 0
            guard Scanner(string: hex).scanHexInt64(&value) else { return nil }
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
        if trimmed.hasPrefix("rgb(") || trimmed.hasPrefix("rgba("),
           let openParen = trimmed.firstIndex(of: "("),
           let closeParen = trimmed.lastIndex(of: ")"),
           openParen < closeParen {
            let inner = trimmed[trimmed.index(after: openParen)..<closeParen]
            let cleaned = inner.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "/", with: " ")
            let tokens = cleaned.split(whereSeparator: { $0.isWhitespace })
            if tokens.count >= 3 {
                let parseChan: (Substring) -> Double? = { tok in
                    if tok.hasSuffix("%"), let pct = Double(tok.dropLast()) { return pct / 100.0 }
                    if let val = Double(tok) { return val / 255.0 }
                    return nil
                }
                if let r = parseChan(tokens[0]), let g = parseChan(tokens[1]), let b = parseChan(tokens[2]) {
                    let a: Double
                    if tokens.count >= 4 {
                        let aTok = tokens[3]
                        if aTok.hasSuffix("%"), let pct = Double(aTok.dropLast()) {
                            a = pct / 100.0
                        } else {
                            a = Double(aTok) ?? 1.0
                        }
                    } else {
                        a = 1.0
                    }
                    guard a > 0.01 else { return nil }
                    return EBookSlideRGBA(r: r, g: g, b: b, a: 1)
                }
            }
        }
        if trimmed.hasPrefix("color("),
           let openParen = trimmed.firstIndex(of: "("),
           let closeParen = trimmed.lastIndex(of: ")"),
           openParen < closeParen {
            let inner = trimmed[trimmed.index(after: openParen)..<closeParen]
            let cleaned = inner.replacingOccurrences(of: "/", with: " ")
            let tokens = cleaned.split(whereSeparator: { $0.isWhitespace })
            if tokens.count >= 4 {
                let colorSpace = String(tokens[0])
                if colorSpace == "srgb" || colorSpace == "display-p3" {
                    let parseUnit: (Substring) -> Double? = { tok in
                        if tok.hasSuffix("%"), let pct = Double(tok.dropLast()) { return pct / 100.0 }
                        return Double(tok)
                    }
                    if let r = parseUnit(tokens[1]), let g = parseUnit(tokens[2]), let b = parseUnit(tokens[3]) {
                        let a = tokens.count >= 5 ? (parseUnit(tokens[4]) ?? 1.0) : 1.0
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
              let latest = samples.last else { return 0 }
        if releaseTimeMs - latest.timeMs > flickMaxPauseMs { return 0 }
        let cutoff = releaseTimeMs - flickSampleWindowMs
        let trailingDelta = latest.signed - samples[samples.count - 2].signed
        let trailingSign = trailingDelta > 0 ? 1 : (trailingDelta < 0 ? -1 : 0)
        var startIdx = samples.count - 2
        while startIdx > 0 && samples[startIdx - 1].timeMs >= cutoff {
            let stepDelta = samples[startIdx].signed - samples[startIdx - 1].signed
            let stepSign = stepDelta > 0 ? 1 : (stepDelta < 0 ? -1 : 0)
            if trailingSign != 0 && stepSign != 0 && stepSign != trailingSign { break }
            startIdx -= 1
        }
        let earliest = samples[startIdx]
        let dt = latest.timeMs - earliest.timeMs
        guard dt >= flickMinDtMs && dt <= flickSampleWindowMs * 2 else { return 0 }
        let deltaProgress = (latest.signed - earliest.signed) * Double(direction)
        return deltaProgress / dt
    }
}

public struct EBookSlideSnapshotContext: Equatable, Hashable, Sendable {
    public let packageURL: String
    public let sectionIndex: Int
    public let totalPages: Int
    public let presentationSignature: String
    public let viewportSizeDeciPoints: (width: Int, height: Int)

    public init(
        packageURL: String,
        sectionIndex: Int,
        totalPages: Int,
        presentationSignature: String,
        viewportSize: CGSize
    ) {
        self.packageURL = packageURL
        self.sectionIndex = sectionIndex
        self.totalPages = totalPages
        self.presentationSignature = presentationSignature
        let w = viewportSize.width.isFinite ? Int((max(0, viewportSize.width) * 10).rounded()) : 0
        let h = viewportSize.height.isFinite ? Int((max(0, viewportSize.height) * 10).rounded()) : 0
        self.viewportSizeDeciPoints = (w, h)
    }

    private init(
        packageURL: String,
        sectionIndex: Int,
        totalPages: Int,
        presentationSignature: String,
        viewportSizeDeciPoints: (width: Int, height: Int)
    ) {
        self.packageURL = packageURL
        self.sectionIndex = sectionIndex
        self.totalPages = totalPages
        self.presentationSignature = presentationSignature
        self.viewportSizeDeciPoints = viewportSizeDeciPoints
    }

    public func withSection(sectionIndex: Int, totalPages: Int) -> Self {
        Self(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSizeDeciPoints: viewportSizeDeciPoints
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.packageURL == rhs.packageURL
            && lhs.sectionIndex == rhs.sectionIndex
            && lhs.totalPages == rhs.totalPages
            && lhs.presentationSignature == rhs.presentationSignature
            && lhs.viewportSizeDeciPoints.width == rhs.viewportSizeDeciPoints.width
            && lhs.viewportSizeDeciPoints.height == rhs.viewportSizeDeciPoints.height
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(packageURL)
        hasher.combine(sectionIndex)
        hasher.combine(totalPages)
        hasher.combine(presentationSignature)
        hasher.combine(viewportSizeDeciPoints.width)
        hasher.combine(viewportSizeDeciPoints.height)
    }
}

public struct EBookSlideSnapshotCacheKey: Equatable, Hashable, Sendable {
    public let context: EBookSlideSnapshotContext
    public let pageIndex: Int
    public let capturedNavHidden: Bool
    public let trackingSignature: String
    let readProofToken: Int?

    public init(
        context: EBookSlideSnapshotContext,
        pageIndex: Int,
        capturedNavHidden: Bool,
        trackingSignature: String = ""
    ) {
        self.init(
            context: context, pageIndex: pageIndex, capturedNavHidden: capturedNavHidden,
            trackingSignature: trackingSignature, readProofToken: nil
        )
    }

    init(
        context: EBookSlideSnapshotContext,
        pageIndex: Int,
        capturedNavHidden: Bool,
        trackingSignature: String,
        readProofToken: Int?
    ) {
        self.context = context
        self.pageIndex = pageIndex
        self.capturedNavHidden = capturedNavHidden
        self.trackingSignature = trackingSignature
        self.readProofToken = readProofToken
    }
}

public struct EBookSlideSnapshotRingBuffer<Image> {
    public static var forwardLookaheadRadius: Int { 8 }
    public static var backwardLookbehindRadius: Int { 2 }
    public static var defaultMaxNeighborSnapshots: Int { forwardLookaheadRadius + backwardLookbehindRadius }
    public static var constrainedMaxNeighborSnapshots: Int { 7 }
    public static var displayPreparationRadius: Int { 2 }

    public enum Slot: Equatable, Sendable {
        case prev
        case current
        case next
    }

    public struct Entry {
        public let key: EBookSlideSnapshotCacheKey
        public let image: Image
        public let entryID: UInt64

        public init(key: EBookSlideSnapshotCacheKey, image: Image, entryID: UInt64 = 0) {
            self.key = key
            self.image = image
            self.entryID = entryID
        }
    }

    public struct HarvestTarget: Equatable, Sendable {
        public let slot: Slot
        public let pageIndex: Int
        public let simulatedNavHidden: Bool

        public init(slot: Slot, pageIndex: Int, simulatedNavHidden: Bool) {
            self.slot = slot
            self.pageIndex = pageIndex
            self.simulatedNavHidden = simulatedNavHidden
        }
    }

    public struct WindowHarvestTarget: Equatable, Sendable {
        public let pageIndex: Int
        public let simulatedNavHidden: Bool
        public let isImmediateNeighbor: Bool

        public init(pageIndex: Int, simulatedNavHidden: Bool, isImmediateNeighbor: Bool) {
            self.pageIndex = pageIndex
            self.simulatedNavHidden = simulatedNavHidden
            self.isImmediateNeighbor = isImmediateNeighbor
        }
    }

    private var entriesByPage: [Int: Entry] = [:]
    private var anchorPage: Int?
    private var nextEntryID: UInt64 = 1
    public private(set) var lastStoredEntryID: UInt64?
    public private(set) var lastEvictedEntryIDs: [UInt64] = []

    public var prev: Entry? {
        guard let anchorPage else { return nil }
        return entriesByPage[anchorPage - 1]
    }

    public var current: Entry? {
        guard let anchorPage else { return nil }
        return entriesByPage[anchorPage]
    }

    public var next: Entry? {
        guard let anchorPage else { return nil }
        return entriesByPage[anchorPage + 1]
    }

    public var cachedPageCount: Int {
        entriesByPage.count
    }

    public var cachedPagesSummaryForTrace: String {
        entriesByPage.keys.sorted().map { page in
            let nav = entriesByPage[page]?.key.capturedNavHidden == true ? "H" : "V"
            return "\(page)\(nav)"
        }.joined(separator: ",")
    }

    public var isEmpty: Bool {
        entriesByPage.isEmpty
    }

    public var cachedContext: EBookSlideSnapshotContext? {
        entriesByPage.values.first?.key.context
    }

    public init() {}

    public static func recommendedMaxNeighborSnapshots(
        physicalMemoryBytes: UInt64,
        viewportPixelCount: Double,
        isMacOS: Bool = {
#if os(macOS)
            true
#else
            false
#endif
        }()
    ) -> Int {
        if isMacOS {
            return defaultMaxNeighborSnapshots
        }
        let minHighMemoryBytes: UInt64 = 5_500_000_000
        let maxFullBudgetPixels: Double = 4_500_000
        if physicalMemoryBytes < minHighMemoryBytes
            || !viewportPixelCount.isFinite
            || viewportPixelCount > maxFullBudgetPixels {
            return constrainedMaxNeighborSnapshots
        }
        return defaultMaxNeighborSnapshots
    }

    public static func directionalRadii(
        preferredDirection: Int,
        streak: Int = 2,
        maxNeighbors: Int = defaultMaxNeighborSnapshots
    ) -> (backward: Int, forward: Int) {
        let clampedTotal = max(2, min(defaultMaxNeighborSnapshots, maxNeighbors))
        let sustainedBehind = min(backwardLookbehindRadius, clampedTotal / 2)
        let sustainedAhead = max(sustainedBehind, clampedTotal - sustainedBehind)
        if streak <= 1 {
            // Single-glance reversal: retain ~60% of the neighbor budget in the previous
            // travel direction (6 of 10 -> 4/6; 4 of 7 -> 3/4) while warming ahead.
            let transitionLookahead = max(
                sustainedBehind,
                min(sustainedAhead, (clampedTotal * 2 + 2) / 5)
            )
            let transitionRetained = max(0, clampedTotal - transitionLookahead)
            return preferredDirection >= 0
                ? (backward: transitionRetained, forward: transitionLookahead)
                : (backward: transitionLookahead, forward: transitionRetained)
        }
        return preferredDirection >= 0
            ? (backward: sustainedBehind, forward: sustainedAhead)
            : (backward: sustainedAhead, forward: sustainedBehind)
    }

    public static func isValidReadablePage(_ pageIndex: Int, totalPages: Int) -> Bool {
        totalPages >= 3 && pageIndex >= 1 && pageIndex <= totalPages - 2
    }

    @discardableResult
    public mutating func store(_ image: Image, for key: EBookSlideSnapshotCacheKey, in slot: Slot) -> Bool {
        lastEvictedEntryIDs = []
        guard Self.isValidReadablePage(key.pageIndex, totalPages: key.context.totalPages) else {
            return false
        }
        var evicted = invalidateIfContextChangedReturningEvicted(key.context)
        if let replaced = entriesByPage[key.pageIndex] {
            evicted.append(replaced.entryID)
        }
        let entryID = nextEntryID
        nextEntryID &+= 1
        entriesByPage[key.pageIndex] = Entry(key: key, image: image, entryID: entryID)
        lastStoredEntryID = entryID
        lastEvictedEntryIDs = evicted
        switch slot {
        case .current:
            anchorPage = key.pageIndex
        case .prev:
            if anchorPage == nil {
                anchorPage = key.pageIndex + 1
            }
        case .next:
            if anchorPage == nil {
                anchorPage = key.pageIndex - 1
            }
        }
        return true
    }

    @discardableResult
    public mutating func store(
        _ image: Image,
        for key: EBookSlideSnapshotCacheKey,
        anchorPage explicitAnchor: Int? = nil,
        maxNeighbors: Int = defaultMaxNeighborSnapshots
    ) -> Bool {
        lastEvictedEntryIDs = []
        guard Self.isValidReadablePage(key.pageIndex, totalPages: key.context.totalPages) else {
            return false
        }
        var evicted = invalidateIfContextChangedReturningEvicted(key.context)
        if let replaced = entriesByPage[key.pageIndex] {
            evicted.append(replaced.entryID)
        }
        let entryID = nextEntryID
        nextEntryID &+= 1
        entriesByPage[key.pageIndex] = Entry(key: key, image: image, entryID: entryID)
        lastStoredEntryID = entryID
        let maxRadius = Self.directionalRadii(
            preferredDirection: 1,
            streak: 2,
            maxNeighbors: maxNeighbors
        ).forward
        let targetAnchor: Int
        if let explicitAnchor {
            targetAnchor = explicitAnchor
        } else if let existingAnchor = anchorPage,
                  abs(key.pageIndex - existingAnchor) <= maxRadius {
            targetAnchor = existingAnchor
        } else {
            targetAnchor = key.pageIndex
        }
        anchorPage = targetAnchor
        // Bound memory on intra-chapter jumps (TOC/search/bookmark) even when store()
        // is called directly without an explicit promote* transition.
        let minBound = targetAnchor - maxRadius
        let maxBound = targetAnchor + maxRadius
        if entriesByPage.keys.contains(where: { $0 < minBound || $0 > maxBound }) {
            var kept: [Int: Entry] = [:]
            kept.reserveCapacity(entriesByPage.count)
            for (page, entry) in entriesByPage {
                if page >= minBound && page <= maxBound {
                    kept[page] = entry
                } else {
                    evicted.append(entry.entryID)
                }
            }
            entriesByPage = kept
        }
        lastEvictedEntryIDs = evicted
        return true
    }

    private mutating func invalidateIfContextChangedReturningEvicted(
        _ context: EBookSlideSnapshotContext
    ) -> [UInt64] {
        guard let existing = entriesByPage.values.first, existing.key.context != context else {
            return []
        }
        let evicted = entriesByPage.values.map(\.entryID)
        entriesByPage.removeAll(keepingCapacity: false)
        anchorPage = nil
        lastEvictedEntryIDs = evicted
        return evicted
    }

    public mutating func invalidateIfContextChanged(_ context: EBookSlideSnapshotContext) {
        _ = invalidateIfContextChangedReturningEvicted(context)
    }

    public mutating func purgeAll() {
        lastEvictedEntryIDs = entriesByPage.values.map(\.entryID)
        entriesByPage.removeAll(keepingCapacity: false)
        anchorPage = nil
    }

    mutating func retainTrackingSnapshots(
        context: EBookSlideSnapshotContext,
        from: String,
        to: String,
        proofTokens: Set<Int>
    ) -> Set<Int> {
        var retained: Set<Int> = []
        for (page, entry) in entriesByPage {
            guard entry.key.context == context, entry.key.trackingSignature == from,
                  let token = entry.key.readProofToken, proofTokens.contains(token) else {
                continue
            }
            let key = EBookSlideSnapshotCacheKey(
                context: context,
                pageIndex: page,
                capturedNavHidden: entry.key.capturedNavHidden,
                trackingSignature: to,
                readProofToken: token
            )
            entriesByPage[page] = Entry(key: key, image: entry.image, entryID: entry.entryID)
            retained.insert(page)
        }
        return retained
    }

    @discardableResult
    public mutating func removeEntry(forPage pageIndex: Int) -> UInt64? {
        let removedID = entriesByPage.removeValue(forKey: pageIndex)?.entryID
        lastEvictedEntryIDs = removedID.map { [$0] } ?? []
        return removedID
    }

    public func entriesWithin(
        radius: Int,
        of anchor: Int,
        context: EBookSlideSnapshotContext
    ) -> [Entry] {
        guard radius >= 0 else { return [] }
        var result: [Entry] = []
        for page in (anchor - radius)...(anchor + radius) {
            if let entry = entriesByPage[page], entry.key.context == context {
                result.append(entry)
            }
        }
        return result
    }

    public func matchingEntry(
        in _: Slot,
        context: EBookSlideSnapshotContext,
        pageIndex: Int,
        requiredNavHidden: Bool? = nil,
        requiredTrackingSignature: String? = nil
    ) -> Entry? {
        matchingEntry(
            forPage: pageIndex,
            context: context,
            requiredNavHidden: requiredNavHidden,
            requiredTrackingSignature: requiredTrackingSignature
        )
    }

    public func matchingEntry(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext,
        requiredNavHidden: Bool? = nil,
        requiredTrackingSignature: String? = nil
    ) -> Entry? {
        guard Self.isValidReadablePage(pageIndex, totalPages: context.totalPages),
              let candidate = entriesByPage[pageIndex],
              candidate.key.context == context,
              candidate.key.pageIndex == pageIndex else {
            return nil
        }
        if let requiredNavHidden, candidate.key.capturedNavHidden != requiredNavHidden {
            return nil
        }
        if let requiredTrackingSignature, candidate.key.trackingSignature != requiredTrackingSignature {
            return nil
        }
        return candidate
    }

    private static func windowBounds(
        around page: Int,
        preferredDirection: Int,
        directionStreak: Int = 2,
        maxNeighbors: Int = defaultMaxNeighborSnapshots
    ) -> (minPage: Int, maxPage: Int) {
        let radii = directionalRadii(
            preferredDirection: preferredDirection,
            streak: directionStreak,
            maxNeighbors: maxNeighbors
        )
        return (page - radii.backward, page + radii.forward)
    }

    @discardableResult
    private mutating func pruneEntries(
        context: EBookSlideSnapshotContext,
        minPage: Int,
        maxPage: Int,
        newAnchorPage: Int
    ) -> [UInt64] {
        var evictedIDs = invalidateIfContextChangedReturningEvicted(context)
        var kept: [Int: Entry] = [:]
        kept.reserveCapacity(entriesByPage.count)
        for (page, entry) in entriesByPage {
            if page >= minPage
                && page <= maxPage
                && entry.key.context == context
                && Self.isValidReadablePage(page, totalPages: context.totalPages) {
                kept[page] = entry
            } else {
                evictedIDs.append(entry.entryID)
            }
        }
        entriesByPage = kept
        anchorPage = Self.isValidReadablePage(newAnchorPage, totalPages: context.totalPages) ? newAnchorPage : nil
        lastEvictedEntryIDs = evictedIDs
        return evictedIDs
    }

    /// Evicts entries outside the sliding window around `newAnchorPage` for `context`,
    /// returning the evicted `entryID`s so callers can cancel stale background display decodes.
    @discardableResult
    public mutating func pruneToWindow(
        around newAnchorPage: Int,
        context: EBookSlideSnapshotContext,
        preferredDirection: Int = 1,
        directionStreak: Int = 2,
        maxNeighbors: Int = defaultMaxNeighborSnapshots
    ) -> [UInt64] {
        let bounds = Self.windowBounds(
            around: newAnchorPage,
            preferredDirection: preferredDirection,
            directionStreak: directionStreak,
            maxNeighbors: maxNeighbors
        )
        return pruneEntries(
            context: context,
            minPage: bounds.minPage,
            maxPage: bounds.maxPage,
            newAnchorPage: newAnchorPage
        )
    }

    /// Promotes `next -> current` and `current -> prev` after a committed forward turn (`k -> k + 1`).
    /// Preserves any pre-buffered lookahead pages (`newPage + 1 ... newPage + forwardLookaheadRadius`)
    /// while evicting pages behind `newPage - 1`.
    /// Returns `true` when stationary `current` needs re-capture to match `liveNavHidden`.
    @discardableResult
    public mutating func promoteAfterForwardTurn(
        context: EBookSlideSnapshotContext,
        newPage: Int,
        liveNavHidden: Bool
    ) -> Bool {
        _ = pruneEntries(
            context: context,
            minPage: newPage - 1,
            maxPage: newPage + Self.forwardLookaheadRadius,
            newAnchorPage: newPage
        )
        return current?.key.capturedNavHidden != liveNavHidden
    }

    /// Promotes `prev -> current` and `current -> next` after a committed backward turn (`k -> k - 1`).
    /// Preserves any pre-buffered lookbehind pages (`newPage - forwardLookaheadRadius ... newPage - 1`)
    /// while evicting pages beyond `newPage + 1`.
    /// Returns `true` when stationary `current` needs re-capture to match `liveNavHidden`.
    @discardableResult
    public mutating func promoteAfterBackwardTurn(
        context: EBookSlideSnapshotContext,
        newPage: Int,
        liveNavHidden: Bool
    ) -> Bool {
        _ = pruneEntries(
            context: context,
            minPage: newPage - Self.forwardLookaheadRadius,
            maxPage: newPage + 1,
            newAnchorPage: newPage
        )
        return current?.key.capturedNavHidden != liveNavHidden
    }

    /// Promotes the sliding window to `newPage`, preserving up to `forwardLookaheadRadius` pages
    /// ahead in `preferredDirection` and `backwardLookbehindRadius` pages behind.
    /// Returns `true` when stationary `current` needs re-capture to match `liveNavHidden`.
    @discardableResult
    public mutating func promoteToPage(
        _ newPage: Int,
        context: EBookSlideSnapshotContext,
        liveNavHidden: Bool,
        preferredDirection: Int = 1,
        directionStreak: Int = 2,
        maxNeighbors: Int = defaultMaxNeighborSnapshots
    ) -> Bool {
        _ = pruneToWindow(
            around: newPage,
            context: context,
            preferredDirection: preferredDirection,
            directionStreak: directionStreak,
            maxNeighbors: maxNeighbors
        )
        return current?.key.capturedNavHidden != liveNavHidden
    }

    /// Missing same-section neighbor targets clamped strictly to `[1 ... totalPages - 2]`.
    /// Forward (`next`) simulates `navHidden = true`; backward (`prev`) simulates `navHidden = false`.
    public func missingNeighborTargets(
        currentPage: Int,
        context: EBookSlideSnapshotContext,
        requiredTrackingSignature: String? = nil
    ) -> [HarvestTarget] {
        guard Self.isValidReadablePage(currentPage, totalPages: context.totalPages) else { return [] }
        var targets: [HarvestTarget] = []
        let nextPage = currentPage + 1
        if Self.isValidReadablePage(nextPage, totalPages: context.totalPages),
           matchingEntry(
            in: .next,
            context: context,
            pageIndex: nextPage,
            requiredNavHidden: true,
            requiredTrackingSignature: requiredTrackingSignature
           ) == nil {
            targets.append(HarvestTarget(slot: .next, pageIndex: nextPage, simulatedNavHidden: true))
        }
        let prevPage = currentPage - 1
        if Self.isValidReadablePage(prevPage, totalPages: context.totalPages),
           matchingEntry(
            in: .prev,
            context: context,
            pageIndex: prevPage,
            requiredNavHidden: false,
            requiredTrackingSignature: requiredTrackingSignature
           ) == nil {
            targets.append(HarvestTarget(slot: .prev, pageIndex: prevPage, simulatedNavHidden: false))
        }
        return targets
    }

    /// Replaces an already-cached image only when the stored entry for `key.pageIndex`
    /// still has the exact same `EBookSlideSnapshotCacheKey` (and, when provided, the exact
    /// monotonic `expectedEntryID` assigned when stored). Used to swap in a decoded `UIImage`
    /// from `byPreparingForDisplay()` without reviving evicted entries or overwriting a newer
    /// post-invalidation snapshot of the same key.
    @discardableResult
    public mutating func replaceImageIfExactKeyMatches(
        _ image: Image,
        for key: EBookSlideSnapshotCacheKey,
        expectedEntryID: UInt64? = nil
    ) -> Bool {
        guard let existing = entriesByPage[key.pageIndex],
              existing.key == key else {
            return false
        }
        if let expectedEntryID, existing.entryID != expectedEntryID {
            return false
        }
        entriesByPage[key.pageIndex] = Entry(key: key, image: image, entryID: existing.entryID)
        return true
    }

    /// Priority-ordered missing pages in the sliding window around `currentPage`:
    /// 1. Immediate absent neighbors (`±1` biased by `preferredDirection`)
    /// 2. Immediate tracking-stale neighbors (`±1`)
    /// 3. Absent lookahead/lookbehind pages (`+2…+forwardLookaheadRadius`, `-2…-backwardLookbehindRadius`)
    /// 4. Tracking-stale lookahead/lookbehind pages
    /// 5. Pages that already match layout + tracking and only need a `navHidden` refresh.
    public func missingWindowTargets(
        currentPage: Int,
        context: EBookSlideSnapshotContext,
        liveNavHidden: Bool? = nil,
        preferredDirection: Int = 1,
        directionStreak: Int = 2,
        maxNeighbors: Int = defaultMaxNeighborSnapshots,
        requiredTrackingSignature: String? = nil
    ) -> [WindowHarvestTarget] {
        guard Self.isValidReadablePage(currentPage, totalPages: context.totalPages) else { return [] }
        let radii = Self.directionalRadii(
            preferredDirection: preferredDirection,
            streak: directionStreak,
            maxNeighbors: maxNeighbors
        )
        var offsets: [(offset: Int, navHidden: Bool, immediate: Bool)] = []
        offsets.reserveCapacity(radii.backward + radii.forward)
        if preferredDirection >= 0 {
            if radii.forward >= 1 {
                offsets.append((1, true, true))
            }
            if radii.backward >= 1 {
                offsets.append((-1, false, true))
            }
            if radii.forward >= 2 {
                for step in 2...radii.forward {
                    offsets.append((step, true, false))
                }
            }
            if radii.backward >= 2 {
                for step in 2...radii.backward {
                    offsets.append((-step, false, false))
                }
            }
        } else {
            if radii.backward >= 1 {
                offsets.append((-1, false, true))
            }
            if radii.forward >= 1 {
                offsets.append((1, true, true))
            }
            if radii.backward >= 2 {
                for step in 2...radii.backward {
                    offsets.append((-step, false, false))
                }
            }
            if radii.forward >= 2 {
                for step in 2...radii.forward {
                    offsets.append((step, true, false))
                }
            }
        }
        var immediateAbsent: [WindowHarvestTarget] = []
        var immediateTrackingStale: [WindowHarvestTarget] = []
        var lookaheadAbsent: [WindowHarvestTarget] = []
        var lookaheadTrackingStale: [WindowHarvestTarget] = []
        var navHiddenRefreshOnly: [WindowHarvestTarget] = []
        for item in offsets {
            let pageIndex = currentPage + item.offset
            guard Self.isValidReadablePage(pageIndex, totalPages: context.totalPages) else { continue }
            // A card carries the source page's highlight paint until it lands.
            // Farther pages anticipate the source of a continued swipe streak.
            let paintHidden = item.immediate ? (liveNavHidden ?? item.navHidden) : item.navHidden
            if matchingEntry(
                forPage: pageIndex,
                context: context,
                requiredNavHidden: paintHidden,
                requiredTrackingSignature: requiredTrackingSignature
            ) == nil {
                let target = WindowHarvestTarget(
                    pageIndex: pageIndex,
                    simulatedNavHidden: paintHidden,
                    isImmediateNeighbor: item.immediate
                )
                if matchingEntry(
                    forPage: pageIndex,
                    context: context,
                    requiredNavHidden: nil,
                    requiredTrackingSignature: requiredTrackingSignature
                ) != nil {
                    navHiddenRefreshOnly.append(target)
                } else if matchingEntry(
                    forPage: pageIndex,
                    context: context,
                    requiredNavHidden: nil,
                    requiredTrackingSignature: nil
                ) != nil {
                    if item.immediate {
                        immediateTrackingStale.append(target)
                    } else {
                        lookaheadTrackingStale.append(target)
                    }
                } else {
                    if item.immediate {
                        immediateAbsent.append(target)
                    } else {
                        lookaheadAbsent.append(target)
                    }
                }
            }
        }
        return immediateAbsent
            + immediateTrackingStale
            + lookaheadAbsent
            + lookaheadTrackingStale
            + navHiddenRefreshOnly
    }

    /// Refill behind an exact swipe pair using the stationary paint mode.
    /// A reverse neighbor with current tracking can wait for its chrome refresh.
    internal func rapidHarvestBatch(
        from missing: [WindowHarvestTarget],
        currentPage: Int,
        context: EBookSlideSnapshotContext,
        liveNavHidden: Bool,
        requiredTrackingSignature: String,
        direction: Int
    ) -> [WindowHarvestTarget] {
        guard liveNavHidden == (direction > 0),
              matchingEntry(
                  forPage: currentPage + direction,
                  context: context,
                  requiredNavHidden: liveNavHidden,
                  requiredTrackingSignature: requiredTrackingSignature
              ) != nil else { return [] }
        if let reverseNeighbor = missing.first(where: { $0.pageIndex == currentPage - direction }),
           matchingEntry(
               forPage: reverseNeighbor.pageIndex,
               context: context,
               requiredTrackingSignature: requiredTrackingSignature
           ) == nil {
            return []
        }

        return (2...3).compactMap { distance in
            missing.first { $0.pageIndex == currentPage + direction * distance }
        }
    }
}

public struct EBookSlideHarvestGate: Sendable {
    public private(set) var generation: UInt64 = 0
    public private(set) var isHarvesting: Bool = false
    public private(set) var isPeekActive: Bool = false

    public init() {}

    public mutating func beginHarvest() -> UInt64 {
        generation &+= 1
        isHarvesting = true
        return generation
    }

    /// Starts a new harvest only when neither a harvest nor a silent DOM peek is active.
    public mutating func tryBeginHarvest() -> UInt64? {
        guard !isHarvesting && !isPeekActive else { return nil }
        return beginHarvest()
    }

    public func isCurrent(_ token: UInt64) -> Bool {
        isHarvesting && generation == token
    }

    public mutating func markPeekEntered(for token: UInt64) -> Bool {
        guard isCurrent(token) else { return false }
        isPeekActive = true
        return true
    }

    public mutating func markPeekRestored() {
        isPeekActive = false
    }

    public mutating func finishHarvest(for token: UInt64) {
        if generation == token {
            isHarvesting = false
        }
    }

    /// Cancels an active harvest immediately on `touchesBegan`.
    /// Returns `true` if a silent DOM peek is currently active and must be restored.
    @discardableResult
    public mutating func cancelForTouchBegan() -> Bool {
        generation &+= 1
        isHarvesting = false
        return isPeekActive
    }

    @discardableResult
    public mutating func cancelForInvalidation() -> Bool {
        generation &+= 1
        isHarvesting = false
        return isPeekActive
    }
}

@MainActor
internal protocol EBookNativeSlideHost: AnyObject {
    var webView: EnhancedWKWebView { get }
    var isWebViewUnloaded: Bool { get }
    var hasSnapshotOverlay: Bool { get }
    var enablesImmediateNativeIdleTouchSlide: Bool { get }
    var isWebTextSelectionActiveForSlide: Bool { get }
    var isNativeLookupPresentedForSlide: Bool { get }
    var slideChromeLabels: EBookSlideChromeLabels? { get }
    func cancelNativeLookupForSlidePageTurn()
    func makeSlideDisplayLink(target: Any, selector: Selector) -> CADisplayLink?
    func notifySlideTransitionActiveChanged(_ isActive: Bool)
    func notifySlideHighlightTransitionRevealed(_ transition: EBookSlideHighlightRevealTransition)
}

extension EBookNativeSlideHost {
    var enablesImmediateNativeIdleTouchSlide: Bool { false }
    var isWebTextSelectionActiveForSlide: Bool { false }
    var isNativeLookupPresentedForSlide: Bool { false }
    var slideChromeLabels: EBookSlideChromeLabels? { nil }
    func notifySlideTransitionActiveChanged(_: Bool) {}
    func notifySlideHighlightTransitionRevealed(_: EBookSlideHighlightRevealTransition) {}
}

@MainActor
internal protocol EBookSlideOverlayControlling: AnyObject {
    var curtainImage: WebViewSnapshotPlatformImage? { get }
    var isCurtainHidden: Bool { get }
    func showCurtain(_ image: WebViewSnapshotPlatformImage)
    func hideCurtain()
    func restoreCurtainOverSlideLayers()
    func beginSlide(
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        currentImage: WebViewSnapshotPlatformImage?,
        currentFallbackView: AnyObject?,
        neighborImage: WebViewSnapshotPlatformImage?,
        paperColor: EBookSlideRGBA,
        paperLiftMax: Double,
        isNearBlackPaper: Bool
    )
    func setChromeLabels(
        current: EBookSlideSheetLabels?,
        neighbor: EBookSlideSheetLabels?,
        direction: Int,
        kind: EBookSlideKind
    )
    func updateNeighborChromeLabels(
        _ neighbor: EBookSlideSheetLabels?,
        direction: Int
    )
    func retireMarkReadUndoAppearance()
    func updatePose(
        progress: Double,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind
    )
    func updateNeighborImage(_ image: WebViewSnapshotPlatformImage, direction: Int)
    func revealLiveWebViewUnderneath(direction: Int)
    func lockCommittedCover(direction: Int)
    func hideSlideLayers()
    func resetAndHide()
}

extension EBookSlideOverlayControlling {
    func retireMarkReadUndoAppearance() {}
    func revealLiveWebViewUnderneath(direction _: Int) {}
    func setChromeLabels(
        current _: EBookSlideSheetLabels?,
        neighbor _: EBookSlideSheetLabels?,
        direction _: Int,
        kind _: EBookSlideKind
    ) {}
    func updateNeighborChromeLabels(
        _ _: EBookSlideSheetLabels?,
        direction _: Int
    ) {}
}

@MainActor
private final class WeakSlideDisplayLinkProxy: NSObject {
    weak var target: EBookNativeSlideCoordinator?
    init(target: EBookNativeSlideCoordinator) {
        self.target = target
    }
    @objc func tick(_ link: CADisplayLink) {
        target?.handleDisplayLinkTick(link)
    }
}

#if os(iOS)
extension WebViewController: EBookNativeSlideHost {}

internal extension UIColor {
    static func manabiSlideColor(fromCSS raw: String?) -> UIColor? {
        guard let rgba = EBookSlideGeometry.parseCSSColor(raw) else { return nil }
        return manabiSlideColor(from: rgba)
    }

    static func manabiSlideColor(from rgba: EBookSlideRGBA) -> UIColor {
        if rgba.isDisplayP3 {
            return UIColor(displayP3Red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
        }
        return UIColor(red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
    }

    func manabiResolvedPaperLuma(traitCollection: UITraitCollection) -> Double {
        let resolved = resolvedColor(with: traitCollection)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
        }
        var white: CGFloat = 0
        if resolved.getWhite(&white, alpha: &a) {
            return Double(white)
        }
        return 1.0
    }

    func manabiIsNearBlackPaper(traitCollection: UITraitCollection) -> Bool {
        EBookSlideGeometry.isNearBlackPaper(luma: manabiResolvedPaperLuma(traitCollection: traitCollection))
    }
}

@MainActor
public struct EBookMarkReadFace: View {
    public nonisolated static let controlSize: CGFloat = 43
    public let isRead: Bool
    public let canUnmark: Bool
    public let navigationHidden: Bool
    @Environment(\.colorScheme) private var colorScheme

    fileprivate let isCommandPending: Bool

    public init(isRead: Bool, canUnmark: Bool = false, navigationHidden: Bool, isCommandPending: Bool = false) {
        self.isCommandPending = isCommandPending
        self.isRead = isRead
        self.canUnmark = isRead && canUnmark
        self.navigationHidden = navigationHidden
    }

    public var diameter: CGFloat {
        // A native progress update may paint Read before the Mark reply
        // confirms Undo. Keep the size without granting the action early.
        if isRead { return canUnmark || isCommandPending ? Self.controlSize : Self.controlSize - 20 }
        return navigationHidden ? Self.controlSize - 6 : Self.controlSize
    }

    public var body: some View {
        let appearance = EBookMarkReadFaceAppearance.resolve(
            supportsLiquidGlass: {
                if #available(iOS 26, *) { return true }
                return false
            }(),
            isRead: isRead, isPressed: false, isNavigationHidden: navigationHidden
        )
        let icon = Image(systemName: "checkmark")
            .font(.system(size: 21, weight: isRead ? .semibold : .medium))
            .foregroundStyle(isRead ? Color.white : appearance.unreadCheckmarkColor)
            .frame(width: Self.controlSize, height: Self.controlSize)
        Group {
            if #available(iOS 26, *), !isRead {
                icon.glassEffect(.regular, in: Circle())
            } else {
                icon.background {
                    Circle()
                        .fill(isRead ? Color(red: 0.188, green: 0.553, blue: 0.376) : Color.clear)
                        .overlay {
                            Circle().stroke(Color.white.opacity(!isRead && colorScheme == .dark
                                ? (navigationHidden ? 0.15 : 0.075) : 0), lineWidth: 1)
                        }
                }
                .shadow(
                    color: .black.opacity(appearance.showsCustomDropShadow ? (navigationHidden ? 0.109 : 0.141) : 0),
                    radius: appearance.showsCustomDropShadow ? (navigationHidden ? 4.6 : 8.8) : 0,
                    y: appearance.showsCustomDropShadow ? (navigationHidden ? 2.55 : 3.3) : 0
                )
            }
        }
        .scaleEffect(diameter / Self.controlSize)
        .frame(width: Self.controlSize, height: Self.controlSize)
    }
}

@MainActor
private struct EBookMarkReadControlHostRoot: View {
    let isRead: Bool
    let canUnmark: Bool
    let navigationHidden: Bool
    let isCommandPending: Bool
    let animatesNavigationTransition: Bool
    let navigationTransitionDuration: Double

    var body: some View {
        let effectiveNavigationHidden = isRead ? false : navigationHidden
        EBookMarkReadFace(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: effectiveNavigationHidden,
            isCommandPending: isCommandPending
        )
        .animation(.default, value: isCommandPending)
        .animation(
            animatesNavigationTransition
                ? .easeOut(duration: navigationTransitionDuration)
                : nil,
            value: effectiveNavigationHidden
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

@MainActor
public final class EBookMarkReadControlView: UIControl {
    public static let minimumHitDiameter: CGFloat = 44

    private let host: UIHostingController<EBookMarkReadControlHostRoot>
    private var currentRoot: EBookMarkReadControlHostRoot
    private var onTap: (() -> Void)?

    internal var renderedNavigationHiddenForTesting: Bool {
        currentRoot.isRead ? false : currentRoot.navigationHidden
    }

    public override init(frame: CGRect) {
        let initialRoot = EBookMarkReadControlHostRoot(
            isRead: false,
            canUnmark: false,
            navigationHidden: false,
            isCommandPending: false,
            animatesNavigationTransition: false,
            navigationTransitionDuration: 0.30
        )
        self.currentRoot = initialRoot
        let host = UIHostingController(rootView: initialRoot)
        if #available(iOS 16.4, *) {
            host.safeAreaRegions = []
        }
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.clipsToBounds = false
        self.host = host
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isAccessibilityElement = true
        accessibilityTraits = [.button]
        addSubview(host.view)
        addTarget(self, action: #selector(handleTouchUpInside), for: .touchUpInside)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if host.view.frame != bounds {
            host.view.frame = bounds
        }
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return false }
        let radius = max(bounds.width, bounds.height, Self.minimumHitDiameter) * 0.5
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // UIControl.hitTest returns nil when isEnabled == false, which would let
        // taps on a visible busy/non-undoable Mark Read button pass through to
        // WKWebView and toggle navigation chrome. Keep absorbing hits while visible.
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else {
            return nil
        }
        return self
    }

    public override func accessibilityActivate() -> Bool {
        guard isEnabled, isUserInteractionEnabled else { return false }
        onTap?()
        return true
    }

    @objc private func handleTouchUpInside() {
        guard isEnabled else { return }
        onTap?()
    }

    func update(
        isRead: Bool,
        canUnmark: Bool,
        navigationHidden: Bool,
        isCommandPending: Bool,
        animatesNavigationTransition: Bool,
        navigationTransitionDuration: Double,
        isEnabled: Bool,
        absorbsTouches: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        isDarkMode: Bool,
        onTap: @escaping () -> Void
    ) {
        self.onTap = onTap
        if self.isEnabled != isEnabled {
            self.isEnabled = isEnabled
        }
        if isUserInteractionEnabled != absorbsTouches {
            isUserInteractionEnabled = absorbsTouches
        }
        let targetTraits: UIAccessibilityTraits = isEnabled ? [.button] : [.button, .notEnabled]
        if accessibilityTraits != targetTraits {
            accessibilityTraits = targetTraits
        }
        if self.accessibilityLabel != accessibilityLabel {
            self.accessibilityLabel = accessibilityLabel
        }
        if self.accessibilityValue != accessibilityValue {
            self.accessibilityValue = accessibilityValue
        }
        let style: UIUserInterfaceStyle = isDarkMode ? .dark : .light
        if host.overrideUserInterfaceStyle != style {
            host.overrideUserInterfaceStyle = style
        }
        let nextRoot = EBookMarkReadControlHostRoot(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: navigationHidden,
            isCommandPending: isCommandPending,
            animatesNavigationTransition: animatesNavigationTransition,
            navigationTransitionDuration: navigationTransitionDuration
        )
        if currentRoot.isRead != nextRoot.isRead
            || currentRoot.canUnmark != nextRoot.canUnmark
            || currentRoot.navigationHidden != nextRoot.navigationHidden
            || currentRoot.isCommandPending != nextRoot.isCommandPending
            || currentRoot.animatesNavigationTransition != nextRoot.animatesNavigationTransition
            || currentRoot.navigationTransitionDuration != nextRoot.navigationTransitionDuration {
            currentRoot = nextRoot
            host.rootView = nextRoot
        }
    }
}

/// Real UIKit `UIControl` hosting `EBookMarkReadFace` so touches over `WKWebView`
/// hit-test deterministically on iOS 26 Liquid Glass and are recognized as a
/// `UIControl` by window-level bottom safe-area tap probes.
@MainActor
public struct EBookMarkReadControl: UIViewRepresentable {
    public let isRead: Bool
    public let canUnmark: Bool
    public let navigationHidden: Bool
    public let isCommandPending: Bool
    public let animatesNavigationTransition: Bool
    public let navigationTransitionDuration: Double
    public let isEnabled: Bool
    public let absorbsTouches: Bool
    public let accessibilityLabelText: String
    public let accessibilityValueText: String
    public let action: () -> Void

    public init(
        isRead: Bool,
        canUnmark: Bool = false,
        navigationHidden: Bool,
        isCommandPending: Bool = false,
        animatesNavigationTransition: Bool = true,
        navigationTransitionDuration: Double = 0.30,
        isEnabled: Bool,
        absorbsTouches: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        action: @escaping () -> Void
    ) {
        self.isRead = isRead
        self.canUnmark = isRead && canUnmark
        self.navigationHidden = navigationHidden
        self.isCommandPending = isCommandPending
        self.animatesNavigationTransition = animatesNavigationTransition
        self.navigationTransitionDuration = navigationTransitionDuration
        self.isEnabled = isEnabled
        self.absorbsTouches = absorbsTouches
        self.accessibilityLabelText = accessibilityLabel
        self.accessibilityValueText = accessibilityValue
        self.action = action
    }

    public func makeUIView(context: Context) -> EBookMarkReadControlView {
        let control = EBookMarkReadControlView(
            frame: CGRect(x: 0, y: 0, width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
        )
        updateUIView(control, context: context)
        return control
    }

    public func updateUIView(_ uiView: EBookMarkReadControlView, context: Context) {
        uiView.update(
            isRead: isRead,
            canUnmark: canUnmark,
            navigationHidden: navigationHidden,
            isCommandPending: isCommandPending,
            animatesNavigationTransition: animatesNavigationTransition,
            navigationTransitionDuration: navigationTransitionDuration,
            isEnabled: isEnabled,
            absorbsTouches: absorbsTouches,
            accessibilityLabel: accessibilityLabelText,
            accessibilityValue: accessibilityValueText,
            isDarkMode: context.environment.colorScheme == .dark,
            onTap: action
        )
    }

    @available(iOS 16.0, *)
    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: EBookMarkReadControlView,
        context: Context
    ) -> CGSize? {
        CGSize(width: EBookMarkReadFace.controlSize, height: EBookMarkReadFace.controlSize)
    }
}

// A slide sheet positions its control in physical coordinates. Keep the
// hosting root edge-to-edge on iOS 15/16.0–16.3 as well, where the controller
// cannot opt out of receiving the window's safe area.
@MainActor
struct SlideMarkReadRoot: View {
    let face: EBookMarkReadFace

    var body: some View {
        face.frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
    }
}

@MainActor
internal final class SlideSheetLayerView: UIView {
    let paperView = UIView()
    let imageView = UIImageView()
    let topPrimaryLabel = UILabel()
    let topSecondaryLabel = UILabel()
    let bottomPercentLabel = UILabel()
    let markReadContainerView = UIView()
    // Use the live SwiftUI face here too. Approximating a large glass
    // button with a UIKit lens changed both scale and tint at handoff.
    private(set) var markReadHost: UIHostingController<SlideMarkReadRoot>?
    var markReadFace: EBookMarkReadFace? { markReadHost?.rootView.face }
    let liftView = UIView()
    let shadeView = UIView()
    private var fallbackSnapshotView: UIView?
    var attachedFallbackSnapshot: UIView? {
        guard fallbackSnapshotView?.superview === self else { return nil }
        return fallbackSnapshotView
    }
    var hasStaticSnapshot: Bool { imageView.image != nil || attachedFallbackSnapshot != nil }
    private var appliedCornerRadii: EBookSlideCornerRadii = .zero
    private(set) var appliedLabels: EBookSlideSheetLabels?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = true
        clipsToBounds = false
        layer.allowsGroupOpacity = false
        paperView.isUserInteractionEnabled = false
        paperView.isOpaque = true
        imageView.isUserInteractionEnabled = false
        imageView.isOpaque = true
        imageView.contentMode = .scaleToFill

        for label in [topPrimaryLabel, topSecondaryLabel] {
            label.isUserInteractionEnabled = false
            label.font = .systemFont(ofSize: 10, weight: .semibold)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.numberOfLines = 1
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.isHidden = true
        }
        bottomPercentLabel.isUserInteractionEnabled = false
        bottomPercentLabel.font = .systemFont(ofSize: 10, weight: .medium)
        bottomPercentLabel.textColor = .secondaryLabel
        bottomPercentLabel.textAlignment = .center
        bottomPercentLabel.numberOfLines = 1
        bottomPercentLabel.adjustsFontSizeToFitWidth = true
        bottomPercentLabel.minimumScaleFactor = 0.8
        bottomPercentLabel.isHidden = true

        markReadContainerView.isUserInteractionEnabled = false
        markReadContainerView.isHidden = true
        markReadContainerView.layer.allowsGroupOpacity = false
        markReadContainerView.accessibilityElementsHidden = true

        liftView.isUserInteractionEnabled = false
        liftView.backgroundColor = .white
        liftView.alpha = 0
        liftView.isHidden = true
        shadeView.isUserInteractionEnabled = false
        shadeView.backgroundColor = .black
        shadeView.alpha = 0
        shadeView.isHidden = true
        addSubview(paperView)
        addSubview(imageView)
        addSubview(topPrimaryLabel)
        addSubview(topSecondaryLabel)
        addSubview(bottomPercentLabel)
        addSubview(liftView)
        addSubview(shadeView)
        // Paper lighting must never change the read indicator's green.
        addSubview(markReadContainerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        paperView.frame = bounds
        imageView.frame = bounds
        attachedFallbackSnapshot?.frame = bounds
        layoutChromeLabels()
        liftView.frame = bounds
        shadeView.frame = bounds
    }

    private func layoutChromeLabels() {
        guard let labels = appliedLabels, !labels.isEmpty else { return }
        let topWidth = max(0, min(320, bounds.width - 48))
        let topX = (bounds.width - topWidth) * 0.5
        let lineHeight: CGFloat = 12
        var nextY = labels.topInset
        if !labels.topPrimaryText.isEmpty {
            let target = CGRect(x: topX, y: nextY, width: topWidth, height: lineHeight)
            if topPrimaryLabel.frame != target { topPrimaryLabel.frame = target }
            nextY += lineHeight
        }
        if !labels.topSecondaryText.isEmpty {
            let target = CGRect(x: topX, y: nextY, width: topWidth, height: lineHeight)
            if topSecondaryLabel.frame != target { topSecondaryLabel.frame = target }
        }
        if !labels.bottomPercentText.isEmpty {
            let percentWidth: CGFloat = 60
            let percentHeight: CGFloat = 12
            let percentX = (bounds.width - percentWidth) * 0.5
            let percentY = bounds.height - labels.bottomPadding - percentHeight
            let target = CGRect(x: percentX, y: percentY, width: percentWidth, height: percentHeight)
            if bottomPercentLabel.frame != target { bottomPercentLabel.frame = target }
        }
        if labels.showsMarkReadButton {
            let size = EBookMarkReadFace.controlSize
            let target = CGRect(
                x: bounds.midX - size / 2, y: bounds.height - labels.markReadBottomPadding - size,
                width: size, height: size
            )
            if markReadContainerView.frame != target { markReadContainerView.frame = target }
            if let hostView = markReadHost?.view, hostView.frame != markReadContainerView.bounds {
                hostView.frame = markReadContainerView.bounds
            }
        }
    }

    func applyLabels(_ labels: EBookSlideSheetLabels?) {
        let normalized = (labels?.isEmpty == false) ? labels : nil
        guard appliedLabels != normalized else { return }
        appliedLabels = normalized
        if let normalized {
            if topPrimaryLabel.text != normalized.topPrimaryText {
                topPrimaryLabel.text = normalized.topPrimaryText
            }
            let hidePrimary = normalized.topPrimaryText.isEmpty
            if topPrimaryLabel.isHidden != hidePrimary { topPrimaryLabel.isHidden = hidePrimary }
            if topSecondaryLabel.text != normalized.topSecondaryText {
                topSecondaryLabel.text = normalized.topSecondaryText
            }
            let hideSecondary = normalized.topSecondaryText.isEmpty
            if topSecondaryLabel.isHidden != hideSecondary { topSecondaryLabel.isHidden = hideSecondary }
            if bottomPercentLabel.text != normalized.bottomPercentText {
                bottomPercentLabel.text = normalized.bottomPercentText
            }
            let hidePercent = normalized.bottomPercentText.isEmpty
            if bottomPercentLabel.isHidden != hidePercent { bottomPercentLabel.isHidden = hidePercent }
            let hideMarkRead = !normalized.showsMarkReadButton
            if markReadContainerView.isHidden != hideMarkRead {
                markReadContainerView.isHidden = hideMarkRead
            }
            if normalized.showsMarkReadButton {
                let face = EBookMarkReadFace(
                    isRead: normalized.markReadIsRead,
                    canUnmark: normalized.markReadCanUnmark,
                    navigationHidden: normalized.markReadNavHidden,
                    isCommandPending: normalized.markReadCommandPending
                )
                let root = SlideMarkReadRoot(face: face)
                if let markReadHost {
                    let current = markReadHost.rootView.face
                    if current.isRead != face.isRead || current.canUnmark != face.canUnmark
                        || current.navigationHidden != face.navigationHidden
                        || current.isCommandPending != face.isCommandPending {
                        markReadHost.rootView = root
                    }
                } else {
                    let host = UIHostingController(rootView: root)
                    // Even this small host can inherit part of the home-indicator
                    // inset, shifting the face off the live button's center.
                    if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
                    host.view.backgroundColor = .clear
                    host.view.isUserInteractionEnabled = false
                    markReadContainerView.addSubview(host.view)
                    markReadHost = host
                }
                let style: UIUserInterfaceStyle = normalized.isDarkMode ? .dark : .light
                if markReadHost?.overrideUserInterfaceStyle != style {
                    markReadHost?.overrideUserInterfaceStyle = style
                }
            }
            layoutChromeLabels()
        } else {
            topPrimaryLabel.text = nil
            topPrimaryLabel.isHidden = true
            topSecondaryLabel.text = nil
            topSecondaryLabel.isHidden = true
            bottomPercentLabel.text = nil
            bottomPercentLabel.isHidden = true
            markReadContainerView.isHidden = true
        }
    }

    func applyCornerRadii(_ radii: EBookSlideCornerRadii) {
        guard appliedCornerRadii != radii else { return }
        appliedCornerRadii = radii
        if #available(iOS 26.0, *) {
            if radii.isZero {
                cornerConfiguration = .corners(radius: .fixed(0))
                clipsToBounds = false
                isOpaque = true
            } else {
                cornerConfiguration = .corners(
                    topLeftRadius: .fixed(Double(radii.topLeft)),
                    topRightRadius: .fixed(Double(radii.topRight)),
                    bottomLeftRadius: .fixed(Double(radii.bottomLeft)),
                    bottomRightRadius: .fixed(Double(radii.bottomRight))
                )
                clipsToBounds = true
                isOpaque = false
            }
        }
    }

    func configure(
        image: UIImage?,
        fallbackView: UIView? = nil,
        paperColor: UIColor,
        liftAlpha: CGFloat = 0,
        shadeAlpha: CGFloat = 0
    ) {
        clearFallbackSnapshot()
        paperView.isHidden = false
        paperView.backgroundColor = paperColor
        if let image {
            imageView.image = image
            imageView.isHidden = false
        } else {
            imageView.image = nil
            imageView.isHidden = true
            if let fallbackView {
                fallbackView.isUserInteractionEnabled = false
                fallbackView.frame = bounds
                insertSubview(fallbackView, belowSubview: topPrimaryLabel)
                fallbackSnapshotView = fallbackView
            }
        }
        setOverlayAlphas(lift: liftAlpha, shade: shadeAlpha)
    }

    func setOverlayAlphas(lift: CGFloat, shade: CGFloat) {
        let hideLift = lift <= 0.0001
        if liftView.isHidden != hideLift {
            liftView.isHidden = hideLift
        }
        if !hideLift {
            liftView.alpha = lift
        } else if liftView.alpha != 0 {
            liftView.alpha = 0
        }
        let hideShade = shade <= 0.0001
        if shadeView.isHidden != hideShade {
            shadeView.isHidden = hideShade
        }
        if !hideShade {
            shadeView.alpha = shade
        } else if shadeView.alpha != 0 {
            shadeView.alpha = 0
        }
    }

    private func clearFallbackSnapshot() {
        // A retry can move the restored cover to the other sheet before this sheet is configured.
        attachedFallbackSnapshot?.removeFromSuperview()
        fallbackSnapshotView = nil
    }

    func updateImage(_ image: UIImage) {
        clearFallbackSnapshot()
        paperView.isHidden = false
        imageView.image = image
        imageView.isHidden = false
    }

    func setTransparentForLiveWebView(_ transparent: Bool) {
        paperView.isHidden = transparent
        if transparent {
            clearFallbackSnapshot()
            imageView.image = nil
            imageView.isHidden = true
        }
    }
}

// The endcap is a live HTML surface outside the publication. Only move
// its native chrome here. The paginator still owns the gesture and commit.
@MainActor
final class EBookEndcapChromeView: UIView {
    let chapter = SlideSheetLayerView()
    let endcap = SlideSheetLayerView()
    private let exposed = UIView()

    init(frame: CGRect, labels: EBookSlideSheetLabels) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        exposed.clipsToBounds = true
        addSubview(exposed)
        exposed.addSubview(endcap)
        addSubview(chapter)
        for sheet in [chapter, endcap] {
            sheet.isOpaque = false
            sheet.setTransparentForLiveWebView(true)
            sheet.frame = bounds
        }
        chapter.applyLabels(labels)
        endcap.applyLabels(.init(bottomPercentText: labels.bottomPercentText, bottomPadding: labels.bottomPadding))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func move(chapterX: CGFloat, endcapX: CGFloat, shade: CGFloat) {
        chapter.frame.origin.x = chapterX
        // Both views are transparent. Clip the lower percentage to the
        // uncovered part of the page so it never bleeds through the book.
        exposed.frame = CGRect(x: chapterX > 0 ? 0 : bounds.width + chapterX, y: 0,
                               width: abs(chapterX), height: bounds.height)
        endcap.frame.origin.x = endcapX - exposed.frame.minX
        endcap.alpha = 1 - min(1, max(0, shade))
    }
}

@MainActor
internal final class SlideEdgeShadowView: UIView {
    private static let dropShadowRadius: CGFloat = 11
    private static let dropShadowHorizontalOffset: CGFloat = 4
    private static let dropShadowOpacity: Float = 0.24
    internal static let standardEdgeOutlineColor = UIColor(white: 0.5, alpha: 0.22)
    internal static let nearBlackEdgeOutlineColor = UIColor(white: 0.5, alpha: 0.26)

    internal let hairlineLayer = CAShapeLayer()
    private var currentIsLeftSide: Bool?
    private var currentIsNearBlackPaper: Bool = false
    private var currentOpacityFactor: Float = 1.0
    private var appliedCornerRadii: EBookSlideCornerRadii = .zero
    private var lastPathBounds: CGRect = .zero

    private var resolvedDisplayScale: CGFloat {
        let scale = window?.screen.scale ?? traitCollection.displayScale
        if scale.isFinite, scale >= 1 {
            return scale
        }
        return max(1, UIScreen.main.scale)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = false
        layer.masksToBounds = false
        layer.allowsGroupOpacity = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = Self.dropShadowRadius

        hairlineLayer.fillColor = nil
        hairlineLayer.strokeColor = Self.standardEdgeOutlineColor.cgColor
        hairlineLayer.allowsGroupOpacity = false
        hairlineLayer.isHidden = false
        updateHairlineScale()
        layer.addSublayer(hairlineLayer)

        setSide(isLeftSide: false, isNearBlackPaper: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateHairlineScale()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.displayScale != traitCollection.displayScale {
            updateHairlineScale()
        }
    }

    private func updateHairlineScale() {
        let scale = resolvedDisplayScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hairlineLayer.contentsScale = scale
        // Centered stroke along the exact sheet perimeter: overSheetView occludes
        // the inner half, leaving exactly 1 physical pixel (1 / scale pt) outside the edge.
        hairlineLayer.lineWidth = 2.0 / scale
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if lastPathBounds != bounds {
            rebuildShadowPath()
        }
    }

    func applyCornerRadii(_ radii: EBookSlideCornerRadii) {
        guard appliedCornerRadii != radii || lastPathBounds != bounds else { return }
        appliedCornerRadii = radii
        rebuildShadowPath()
    }

    func setSide(isLeftSide: Bool, isNearBlackPaper: Bool? = nil) {
        let nearBlack = isNearBlackPaper ?? currentIsNearBlackPaper
        guard currentIsLeftSide != isLeftSide || currentIsNearBlackPaper != nearBlack else { return }
        currentIsLeftSide = isLeftSide
        currentIsNearBlackPaper = nearBlack
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Always show the 1px faint gray contour outline along the moving page edge during slides.
        hairlineLayer.isHidden = false
        hairlineLayer.strokeColor = (nearBlack ? Self.nearBlackEdgeOutlineColor : Self.standardEdgeOutlineColor).cgColor
        if nearBlack {
            layer.shadowOpacity = 0
        } else {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowRadius = Self.dropShadowRadius
            layer.shadowOffset = CGSize(
                width: isLeftSide ? -Self.dropShadowHorizontalOffset : Self.dropShadowHorizontalOffset,
                height: 0
            )
            layer.shadowOpacity = Self.dropShadowOpacity * currentOpacityFactor
        }
        CATransaction.commit()
    }

    /// Fades shadow and hairline directly on their individual layers instead of
    /// changing `view.alpha` to a fractional value, which avoids CoreAnimation
    /// allocating a full-screen offscreen group-opacity render pass during the
    /// final 0.90 -> 1.00 spring tail.
    func setOpacityFactor(_ factor: Float) {
        let clamped = factor.isFinite ? max(0, min(1, factor)) : 0
        guard clamped != currentOpacityFactor,
              (clamped == 0 || clamped == 1 || abs(currentOpacityFactor - clamped) > 0.0005) else { return }
        currentOpacityFactor = clamped
        layer.shadowOpacity = currentIsNearBlackPaper ? 0 : (Self.dropShadowOpacity * clamped)
        hairlineLayer.opacity = clamped
    }

    private func rebuildShadowPath() {
        lastPathBounds = bounds
        guard bounds.width > 0, bounds.height > 0 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.shadowPath = nil
            hairlineLayer.path = nil
            CATransaction.commit()
            return
        }
        let path = Self.makeContinuousRoundedRectPath(in: bounds, radii: appliedCornerRadii)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowPath = path
        hairlineLayer.frame = bounds
        hairlineLayer.path = path
        CATransaction.commit()
    }

    internal static func makeContinuousRoundedRectPath(
        in rect: CGRect,
        radii: EBookSlideCornerRadii
    ) -> CGPath {
        if radii.isZero {
            return CGPath(rect: rect, transform: nil)
        }
        let maxR = min(rect.width, rect.height) * 0.5
        let tl = min(maxR, radii.topLeft)
        let tr = min(maxR, radii.topRight)
        let bl = min(maxR, radii.bottomLeft)
        let br = min(maxR, radii.bottomRight)
        if abs(tl - tr) < 0.01 && abs(tl - bl) < 0.01 && abs(tl - br) < 0.01 {
            // UIBezierPath(roundedRect:cornerRadius:) natively emits Apple's continuous squircle curve
            // and enables CoreAnimation's analytical rounded-rect shadow fast path.
            return UIBezierPath(roundedRect: rect, cornerRadius: tl).cgPath
        }
        if #available(iOS 16.0, *) {
            // Exact Apple continuous-corner squircle perimeter for asymmetric corner radii,
            // matching UIView.cornerConfiguration on iOS 26+ without receding inward at the corner.
            return UnevenRoundedRectangle(
                topLeadingRadius: tl,
                bottomLeadingRadius: bl,
                bottomTrailingRadius: br,
                topTrailingRadius: tr,
                style: .continuous
            )
            .path(in: rect)
            .cgPath
        }
        // Pre-iOS 16 fallback for asymmetric corner radii using exact circular corner arcs.
        let path = CGMutablePath()
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY
        let kappa: CGFloat = 0.5522847498

        let topLeftExtent = min(rect.width * 0.5, rect.height * 0.5, tl)
        let topRightExtent = min(rect.width * 0.5, rect.height * 0.5, tr)
        let bottomRightExtent = min(rect.width * 0.5, rect.height * 0.5, br)
        let bottomLeftExtent = min(rect.width * 0.5, rect.height * 0.5, bl)

        path.move(to: CGPoint(x: minX + topLeftExtent, y: minY))
        path.addLine(to: CGPoint(x: maxX - topRightExtent, y: minY))
        if topRightExtent > 0 {
            let c = topRightExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: maxX, y: minY + topRightExtent),
                control1: CGPoint(x: maxX - c, y: minY),
                control2: CGPoint(x: maxX, y: minY + c)
            )
        }
        path.addLine(to: CGPoint(x: maxX, y: maxY - bottomRightExtent))
        if bottomRightExtent > 0 {
            let c = bottomRightExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: maxX - bottomRightExtent, y: maxY),
                control1: CGPoint(x: maxX, y: maxY - c),
                control2: CGPoint(x: maxX - c, y: maxY)
            )
        }
        path.addLine(to: CGPoint(x: minX + bottomLeftExtent, y: maxY))
        if bottomLeftExtent > 0 {
            let c = bottomLeftExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: minX, y: maxY - bottomLeftExtent),
                control1: CGPoint(x: minX + c, y: maxY),
                control2: CGPoint(x: minX, y: maxY - c)
            )
        }
        path.addLine(to: CGPoint(x: minX, y: minY + topLeftExtent))
        if topLeftExtent > 0 {
            let c = topLeftExtent * (1 - kappa)
            path.addCurve(
                to: CGPoint(x: minX + topLeftExtent, y: minY),
                control1: CGPoint(x: minX, y: minY + c),
                control2: CGPoint(x: minX + c, y: minY)
            )
        }
        path.closeSubpath()
        return path
    }
}

@MainActor
internal final class SlideTransitionOverlayView: UIView, EBookSlideOverlayControlling {
    let curtainImageView = UIImageView()
    let underSheetView = SlideSheetLayerView()
    let overSheetView = SlideSheetLayerView()
    let edgeShadowView = SlideEdgeShadowView()
    let spinnerView = UIActivityIndicatorView(style: .medium)

#if DEBUG
    weak var curlTouch: PassiveSlideTouchTrackerGestureRecognizer?
    private(set) var curlSurface: EBookCurlSurface?
    private var visibleCurlPose: (progress: Double, direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind)?
    private(set) var curlRenderer: CurlRenderer?
    var curlEnabled = EBookPageCurlPreference.isEnabled {
        didSet {
            if !curlEnabled { curlRenderer = nil }
        }
    }

    func prepareCurlRenderer() -> CurlRenderer? {
        guard curlEnabled, !UIAccessibility.isReduceMotionEnabled else { return nil }
        if curlRenderer == nil { curlRenderer = CurlRenderer() }
        return curlRenderer
    }

    private func endCurl() {
        curlSurface?.removeFromSuperview()
        curlSurface = nil
        visibleCurlPose = nil
    }

    // A fenced replacement can arrive with the finger stationary. Repaint
    // the displayed pose even if there is no subsequent gesture sample.
    private func refreshCurl(replacing image: UIImage? = nil) {
        guard let curlSurface else { return }
        let pose = visibleCurlPose
        if let image, !curlSurface.replacePage(image) {
            endCurl()
            if pose != nil {
                overSheetView.isHidden = false
                underSheetView.isHidden = false
            }
        }
        if let pose {
            updatePose(progress: pose.progress, direction: pose.direction, reading: pose.reading, kind: pose.kind)
        }
    }

    private func applyCurl(progress: Double, direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind) -> Bool {
        guard let curlSurface else { return false }
        let amount = direction > 0 ? progress : 1 - progress
        if amount > 0 && amount < 1 {
            guard curlSurface.draw(amount: amount, rtl: reading == .rtl, incoming: direction < 0) else {
                endCurl()
                overSheetView.isHidden = false
                underSheetView.isHidden = false
                return false
            }
            visibleCurlPose = (progress, direction, reading, kind)
        } else {
            visibleCurlPose = nil
            curlSurface.isHidden = true
        }
        overSheetView.isHidden = amount > 0
        underSheetView.isHidden = amount <= 0
        return true
    }
#endif

    private var spinnerHostSheet: SlideSheetLayerView?
    private var slideLayersActive = false
    private var isUnderSheetTransparentForLiveWebView = false
    private var currentPaperLiftMax: Double = 0
    private var explicitContainerCornerRadii: EBookSlideCornerRadii?
    private var resolvedSheetCornerRadii: EBookSlideCornerRadii = .zero
    private var currentEdgeShadowIsLeftSide: Bool = false

    var curtainImage: UIImage? { curtainImageView.image }
    var isCurtainHidden: Bool { curtainImageView.isHidden }

    func setExplicitContainerCornerRadii(_ radii: EBookSlideCornerRadii?) {
        guard explicitContainerCornerRadii != radii else { return }
        explicitContainerCornerRadii = radii
        refreshSheetCornerRadii(force: true)
    }

    private func computeEffectiveCornerRadii() -> EBookSlideCornerRadii {
        if let explicit = explicitContainerCornerRadii {
            return explicit
        }
        if #available(iOS 26.0, *) {
            return EBookSlideCornerRadii(
                topLeft: effectiveRadius(corner: .topLeft),
                topRight: effectiveRadius(corner: .topRight),
                bottomLeft: effectiveRadius(corner: .bottomLeft),
                bottomRight: effectiveRadius(corner: .bottomRight)
            )
        }
        return .zero
    }

    private var lastCornerRadiiFrame: CGRect = .zero
    private weak var lastCornerRadiiWindow: UIWindow?

    private func refreshSheetCornerRadii(force: Bool = false) {
        if !force, lastCornerRadiiFrame == frame, lastCornerRadiiWindow === window {
            return
        }
        lastCornerRadiiFrame = frame
        lastCornerRadiiWindow = window
        let radii = computeEffectiveCornerRadii()
        let changed = resolvedSheetCornerRadii != radii
        resolvedSheetCornerRadii = radii
        underSheetView.applyCornerRadii(radii)
        overSheetView.applyCornerRadii(radii)
        edgeShadowView.applyCornerRadii(radii)
        if changed {
            layoutEdgeShadowBounds()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshSheetCornerRadii(force: true)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refreshSheetCornerRadii(force: true)
    }

    private func layoutEdgeShadowBounds() {
        let targetBounds = CGRect(origin: .zero, size: bounds.size)
        let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if edgeShadowView.bounds != targetBounds {
            edgeShadowView.bounds = targetBounds
        }
        if edgeShadowView.center != targetCenter {
            edgeShadowView.center = targetCenter
        }
        edgeShadowView.applyCornerRadii(resolvedSheetCornerRadii)
    }

    func restoreCurtainOverSlideLayers() {
        guard curtainImageView.image != nil else { return }
        curtainImageView.isHidden = false
        bringSubviewToFront(curtainImageView)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        backgroundColor = .clear
        isHidden = true
        layer.allowsGroupOpacity = false
        if #available(iOS 26.0, *) {
            cornerConfiguration = .corners(radius: .containerConcentric())
        }

        underSheetView.isHidden = true
        overSheetView.isHidden = true
        edgeShadowView.alpha = 0
        edgeShadowView.isHidden = true

        curtainImageView.isUserInteractionEnabled = false
        curtainImageView.contentMode = .scaleToFill
        curtainImageView.isHidden = true

        spinnerView.hidesWhenStopped = true
        spinnerView.color = UIColor(red: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0, alpha: 1)
        spinnerView.isUserInteractionEnabled = false

        // Z-order: underSheetView < edgeShadowView < overSheetView < curtainImageView
        // Placing edgeShadowView directly behind overSheetView lets its rounded shadowPath
        // wrap seamlessly around overSheetView's continuous corner curves while overSheetView
        // cleanly occludes the interior.
        addSubview(underSheetView)
        addSubview(edgeShadowView)
        addSubview(overSheetView)
        addSubview(curtainImageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        curtainImageView.frame = bounds
        underSheetView.bounds = CGRect(origin: .zero, size: bounds.size)
        underSheetView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        overSheetView.bounds = CGRect(origin: .zero, size: bounds.size)
        overSheetView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        refreshSheetCornerRadii(force: true)
        layoutEdgeShadowBounds()
        if let spinnerHostSheet {
            spinnerView.center = CGPoint(x: spinnerHostSheet.bounds.midX, y: spinnerHostSheet.bounds.midY)
        }
#if DEBUG
        if let curlSurface, curlSurface.frame != bounds {
            if bounds.width <= 1 || bounds.height <= 1 {
                let hadVisiblePose = visibleCurlPose != nil
                endCurl()
                if hadVisiblePose {
                    overSheetView.isHidden = false
                    underSheetView.isHidden = false
                }
            } else {
                curlSurface.frame = bounds
                overSheetView.layoutIfNeeded()
                curlSurface.updateLabels(from: overSheetView)
                refreshCurl()
            }
        }
#endif
    }

    func showCurtain(_ image: UIImage) {
        curtainImageView.frame = bounds
        curtainImageView.image = image
        curtainImageView.isHidden = false
        isHidden = false
        bringSubviewToFront(curtainImageView)
    }

    func hideCurtain() {
        curtainImageView.isHidden = true
        curtainImageView.image = nil
        if !slideLayersActive {
            isHidden = true
        }
    }

    func beginSlide(
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        currentImage: UIImage?,
        currentFallbackView: AnyObject? = nil,
        neighborImage: UIImage?,
        paperColor rgba: EBookSlideRGBA,
        paperLiftMax: Double,
        isNearBlackPaper: Bool
    ) {
        clearCachedSettle()
        let paperColor = UIColor.manabiSlideColor(from: rgba)
        let fallbackUIView = currentFallbackView as? UIView
        currentPaperLiftMax = paperLiftMax
        slideLayersActive = true
        isUnderSheetTransparentForLiveWebView = false
        isHidden = false
        curtainImageView.isHidden = true
        spinnerView.stopAnimating()
        spinnerView.removeFromSuperview()
        spinnerHostSheet = nil

        // Ensure z-order: underSheetView < edgeShadowView < overSheetView < curtainImageView
        // Only mutate subview order when needed to avoid invalidating CoreAnimation layer trees on every swipe.
        if subviews.count != 4
            || subviews[0] !== underSheetView
            || subviews[1] !== edgeShadowView
            || subviews[2] !== overSheetView
            || subviews[3] !== curtainImageView {
            bringSubviewToFront(underSheetView)
            bringSubviewToFront(edgeShadowView)
            bringSubviewToFront(overSheetView)
            bringSubviewToFront(curtainImageView)
        }

        underSheetView.isHidden = false
        overSheetView.isHidden = false
        edgeShadowView.isHidden = (kind == .rubberBand)
        edgeShadowView.alpha = 0
        currentEdgeShadowIsLeftSide = (reading == .rtl)
        edgeShadowView.setSide(
            isLeftSide: currentEdgeShadowIsLeftSide,
            isNearBlackPaper: isNearBlackPaper
        )
        let needsBoundsLayout = underSheetView.bounds.size != bounds.size
            || overSheetView.bounds.size != bounds.size
            || edgeShadowView.bounds.size != bounds.size
        refreshSheetCornerRadii()
        layoutEdgeShadowBounds()

        let effectiveNeighborImage: UIImage? = (kind == .sameSection) ? neighborImage : nil
        if kind == .rubberBand {
            underSheetView.configure(image: nil, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
            overSheetView.configure(image: currentImage, fallbackView: fallbackUIView, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
        } else if direction > 0 {
            overSheetView.configure(image: currentImage, fallbackView: fallbackUIView, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
            underSheetView.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: CGFloat(EBookSlideGeometry.underShadeMax))
            if kind == .crossChapter {
                attachSpinner(to: underSheetView)
            }
        } else {
            underSheetView.configure(image: currentImage, fallbackView: fallbackUIView, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
            overSheetView.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0)
            if kind == .crossChapter {
                attachSpinner(to: overSheetView)
            }
        }
        if needsBoundsLayout {
            setNeedsLayout()
            layoutIfNeeded()
        }
#if DEBUG
        endCurl()
        if kind != .rubberBand, let image = overSheetView.imageView.image,
           let renderer = prepareCurlRenderer() {
            let touch = curlTouch
            let active = touch?.hasActiveTouch == true
            let ended = active ? nil : touch?.recentEndedTouch()
            let y = active ? touch?.startY : ended?.startY
            if let surface = EBookCurlSurface(bounds: bounds, renderer: renderer, image: image,
                                              paper: rgba, startY: y ?? bounds.height * 0.5) {
                if let touch, active {
                    touch.curlTarget = surface
                    surface.currentY = touch.latestY
                } else if let ended {
                    surface.currentY = ended.endY
                }
                overSheetView.transform = .identity
                underSheetView.transform = .identity
                overSheetView.setOverlayAlphas(lift: 0, shade: 0)
                underSheetView.setOverlayAlphas(lift: 0, shade: 0)
                edgeShadowView.isHidden = true
                insertSubview(surface, aboveSubview: overSheetView)
                curlSurface = surface
            }
        }
#endif
    }

    func setChromeLabels(
        current: EBookSlideSheetLabels?,
        neighbor: EBookSlideSheetLabels?,
        direction: Int,
        kind: EBookSlideKind
    ) {
        if kind == .rubberBand {
            overSheetView.applyLabels(current)
            underSheetView.applyLabels(nil)
        } else if direction > 0 {
            overSheetView.applyLabels(current)
            underSheetView.applyLabels(neighbor)
        } else {
            underSheetView.applyLabels(current)
            overSheetView.applyLabels(neighbor)
        }
#if DEBUG
        curlSurface?.updateLabels(from: overSheetView)
        refreshCurl()
#endif
    }

    func updateNeighborChromeLabels(
        _ neighbor: EBookSlideSheetLabels?,
        direction: Int
    ) {
        guard slideLayersActive else { return }
        if direction > 0 {
            underSheetView.applyLabels(neighbor)
        } else {
            overSheetView.applyLabels(neighbor)
#if DEBUG
            curlSurface?.updateLabels(from: overSheetView)
            refreshCurl()
#endif
        }
    }

    func retireMarkReadUndoAppearance() {
        guard slideLayersActive else { return }
        for sheet in [overSheetView, underSheetView] {
            guard var labels = sheet.appliedLabels, labels.markReadCanUnmark else { continue }
            labels.markReadCanUnmark = false
            sheet.applyLabels(labels)
        }
#if DEBUG
        curlSurface?.updateLabels(from: overSheetView)
        refreshCurl()
#endif
    }

    private func attachSpinner(to sheet: SlideSheetLayerView) {
        spinnerHostSheet = sheet
        sheet.insertSubview(spinnerView, belowSubview: sheet.liftView)
        spinnerView.center = CGPoint(x: sheet.bounds.midX, y: sheet.bounds.midY)
        spinnerView.startAnimating()
    }

    // The compositor can move a frozen page against another snapshot or
    // the opaque chapter loading card while WebKit lays out the destination.
    private var settlingLayers: [(CALayer, String)] = []
    internal func animateCachedSettle(
        start: Double, velocity: Double?, durationMs: Double, beginTime: CFTimeInterval,
        direction: Int, reading: EBookSlideReadingDirection, kind: EBookSlideKind
    ) -> Bool {
        let source = direction > 0 ? overSheetView : underSheetView
        let destination = direction > 0 ? underSheetView : overSheetView
        guard let window, bounds.width > 0, slideLayersActive,
              !isUnderSheetTransparentForLiveWebView,
              durationMs > 0, start < 1 else { return false }
        switch kind {
        case .sameSection:
            guard (source.hasStaticSnapshot || !source.paperView.isHidden),
                  (destination.hasStaticSnapshot || !destination.paperView.isHidden) else { return false }
        case .crossChapter:
            guard source.hasStaticSnapshot, spinnerHostSheet === destination, !destination.paperView.isHidden else { return false }
        case .rubberBand:
            return false
        }
#if DEBUG
        guard curlSurface == nil else { return false }
#endif
        let count = max(2, Int(ceil(durationMs * 0.12)))
        let poses = (0...count).map { index in
            let progress = EBookSlideGeometry.settleProgress(
                t: Double(index) / Double(count), start: start, end: 1, velocity: velocity, duration: durationMs
            )
            return EBookSlideGeometry.slideGeometry(
                value: progress, turn: direction, reading: reading, width: bounds.width, paperLiftMax: currentPaperLiftMax
            )
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // Make both sheets and the edge visible even for a turn starting at zero.
        updatePose(progress: max(start, 0.001), direction: direction, reading: reading, kind: kind)
        let fps = Float(window.screen.maximumFramesPerSecond)
        let frameRate = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        func animate(_ layer: CALayer, _ key: String, _ values: [Double]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.preferredFrameRateRange = frameRate
            animation.duration = durationMs / 1000
            animation.beginTime = layer.convertTime(beginTime, from: nil)
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "reader.card.\(key)")
            settlingLayers.append((layer, key))
        }
        let forward = direction > 0
        let top = poses.map { Double(forward ? $0.currentX : $0.neighborX) }
        animate(overSheetView.layer, "transform.translation.x", top)
        animate(edgeShadowView.layer, "transform.translation.x", top)
        animate(underSheetView.layer, "transform.translation.x", poses.map { Double(forward ? $0.neighborX : $0.currentX) })
        let lift = (forward ? overSheetView : underSheetView).liftView
        if currentPaperLiftMax > 0 {
            lift.isHidden = false
            animate(lift.layer, "opacity", poses.map { $0.currentLift })
        }
        underSheetView.shadeView.isHidden = false
        animate(underSheetView.shadeView.layer, "opacity", poses.map { forward ? $0.neighborShade : $0.currentShade })
        let fades = poses.map { Double(EBookSlideGeometry.edgeShadowMetrics(
            pose: $0, turn: direction, reading: reading, width: bounds.width
        ).opacity) }
        edgeShadowView.setOpacityFactor(1)
        let peak = Double(edgeShadowView.layer.shadowOpacity)
        if peak > 0 {
            animate(edgeShadowView.layer, "shadowOpacity", fades.map { $0 * peak })
        }
        animate(edgeShadowView.hairlineLayer, "opacity", fades)
        return true
    }

    private func clearCachedSettle() {
        for (layer, key) in settlingLayers {
            layer.removeAnimation(forKey: "reader.card.\(key)")
        }
        settlingLayers.removeAll(keepingCapacity: true)
    }

    func updatePose(
        progress: Double,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind
    ) {
        let width = bounds.width
        guard width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
#if DEBUG
        if applyCurl(progress: progress, direction: direction, reading: reading, kind: kind) {
            CATransaction.commit()
            return
        }
#endif
        if kind == .rubberBand {
            let offsetX = EBookSlideGeometry.edgeRubberBandOffset(
                value: progress,
                turn: direction,
                reading: reading,
                width: width
            )
            overSheetView.transform = CGAffineTransform(translationX: offsetX, y: 0)
            underSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
            edgeShadowView.setOpacityFactor(0)
            if edgeShadowView.alpha != 0 {
                edgeShadowView.alpha = 0
            }
            if !edgeShadowView.isHidden {
                edgeShadowView.isHidden = true
            }
        } else {
            let pose = EBookSlideGeometry.slideGeometry(
                value: progress,
                turn: direction,
                reading: reading,
                width: width,
                paperLiftMax: currentPaperLiftMax
            )
            if direction > 0 {
                overSheetView.transform = CGAffineTransform(translationX: pose.currentX, y: 0)
                underSheetView.transform = isUnderSheetTransparentForLiveWebView
                    ? .identity
                    : CGAffineTransform(translationX: pose.neighborX, y: 0)
                overSheetView.setOverlayAlphas(lift: CGFloat(pose.currentLift), shade: CGFloat(pose.currentShade))
                underSheetView.setOverlayAlphas(lift: CGFloat(pose.neighborLift), shade: CGFloat(pose.neighborShade))
                let shouldHideUnder = pose.progress <= 0
                if underSheetView.isHidden != shouldHideUnder {
                    underSheetView.isHidden = shouldHideUnder
                }
            } else {
                underSheetView.transform = CGAffineTransform(translationX: pose.currentX, y: 0)
                overSheetView.transform = CGAffineTransform(translationX: pose.neighborX, y: 0)
                underSheetView.setOverlayAlphas(lift: CGFloat(pose.currentLift), shade: CGFloat(pose.currentShade))
                overSheetView.setOverlayAlphas(lift: CGFloat(pose.neighborLift), shade: CGFloat(pose.neighborShade))
                let shouldHideOver = pose.progress <= 0
                if overSheetView.isHidden != shouldHideOver {
                    overSheetView.isHidden = shouldHideOver
                }
            }
            let shadow = EBookSlideGeometry.edgeShadowMetrics(
                pose: pose,
                turn: direction,
                reading: reading,
                width: width
            )
            if shadow.visible {
                if edgeShadowView.isHidden {
                    edgeShadowView.isHidden = false
                }
                if currentEdgeShadowIsLeftSide != shadow.isLeftSide {
                    currentEdgeShadowIsLeftSide = shadow.isLeftSide
                }
                edgeShadowView.setSide(isLeftSide: shadow.isLeftSide)
                let topSheetX = direction > 0 ? pose.currentX : pose.neighborX
                edgeShadowView.transform = CGAffineTransform(translationX: topSheetX, y: 0)
                if edgeShadowView.alpha != 1 {
                    edgeShadowView.alpha = 1
                }
                edgeShadowView.setOpacityFactor(shadow.opacity)
            } else {
                edgeShadowView.setOpacityFactor(0)
                if edgeShadowView.alpha != 0 {
                    edgeShadowView.alpha = 0
                }
                if !edgeShadowView.isHidden {
                    edgeShadowView.isHidden = true
                }
            }
        }
        CATransaction.commit()
    }

    func updateNeighborImage(_ image: UIImage, direction: Int) {
        guard slideLayersActive else { return }
        if direction > 0 {
            isUnderSheetTransparentForLiveWebView = false
            underSheetView.updateImage(image)
        } else {
            overSheetView.updateImage(image)
#if DEBUG
            refreshCurl(replacing: image)
#endif
        }
    }

    func revealLiveWebViewUnderneath(direction: Int) {
        guard slideLayersActive, direction > 0 else { return }
        isUnderSheetTransparentForLiveWebView = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underSheetView.transform = .identity
        underSheetView.setTransparentForLiveWebView(true)
        CATransaction.commit()
    }

    func fallbackSnapshotForLockedCover(direction: Int) -> UIView? {
        let sheet = direction > 0 ? underSheetView : overSheetView
        guard slideLayersActive, !isHidden, !sheet.isHidden else { return nil }
        return sheet.attachedFallbackSnapshot
    }

    func lockCommittedCover(direction: Int) {
        clearCachedSettle()
#if DEBUG
        endCurl()
#endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeShadowView.setOpacityFactor(0)
        edgeShadowView.alpha = 0
        edgeShadowView.isHidden = true
        if direction > 0 {
            overSheetView.isHidden = true
            overSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
            underSheetView.isHidden = false
            underSheetView.transform = .identity
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
        } else {
            underSheetView.isHidden = true
            underSheetView.transform = .identity
            underSheetView.setOverlayAlphas(lift: 0, shade: 0)
            overSheetView.isHidden = false
            overSheetView.transform = .identity
            overSheetView.setOverlayAlphas(lift: 0, shade: 0)
        }
        CATransaction.commit()
    }

    func hideSlideLayers() {
        clearCachedSettle()
#if DEBUG
        endCurl()
#endif
        slideLayersActive = false
        isUnderSheetTransparentForLiveWebView = false
        currentPaperLiftMax = 0
        spinnerView.stopAnimating()
        spinnerView.removeFromSuperview()
        spinnerHostSheet = nil
        underSheetView.isHidden = true
        underSheetView.transform = .identity
        underSheetView.applyLabels(nil)
        underSheetView.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0)
        overSheetView.isHidden = true
        overSheetView.transform = .identity
        overSheetView.applyLabels(nil)
        overSheetView.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0)
        edgeShadowView.alpha = 0
        edgeShadowView.isHidden = true
        if curtainImageView.isHidden {
            isHidden = true
        }
    }

    func resetAndHide() {
        curtainImageView.isHidden = true
        curtainImageView.image = nil
        hideSlideLayers()
        isHidden = true
    }
}

@MainActor
final class PassiveSlideTouchTrackerGestureRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    struct RawSample {
        let x: CGFloat
        let timeMs: Double
    }

    struct EndedTouchSnapshot {
        let startX: CGFloat
        let endX: CGFloat
        let startY: CGFloat
        let endY: CGFloat
        let maxAbsDeltaX: CGFloat
        let maxAbsDeltaY: CGFloat
        let startUptime: CFTimeInterval
        let startEpochMs: Double
        let recordedAtUptime: CFTimeInterval
        let endTimeMs: Double
        let samples: [RawSample]
        let cancelled: Bool
        let rejectedAsVerticalOrDelayed: Bool
        let horizontalClaimDirection: Int?
        var hadTouchTargetResolution: Bool
        var eligibleTargetEpochMs: Double?
        var consumedForBegin: Bool = false
        var touchTargetInvalidated: Bool = false
    }

    static let maxTouchClaimDelaySeconds: CFTimeInterval = 0.45
    static let touchTargetEarlyEpochToleranceMs: Double = 20
    static let touchTargetEpochToleranceMs: Double = 80
    static let lateTouchTargetWindowSeconds: CFTimeInterval = 0.35

    private var trackedTouchID: ObjectIdentifier?
#if DEBUG
    // Bind vertical samples to the accepted contact. A later gesture must
    // never steer the outgoing turn while its spring is still settling.
    weak var curlTarget: EBookCurlSurface?
#endif
    private var suppressUntilAllTouchesEnd = false
    private(set) var startX: CGFloat = 0
    private(set) var latestX: CGFloat = 0
    private(set) var startY: CGFloat = 0
    private(set) var latestY: CGFloat = 0
    private(set) var maxAbsDeltaX: CGFloat = 0
    private(set) var maxAbsDeltaY: CGFloat = 0
    private(set) var startTimeMs: Double = 0
    private(set) var touchStartUptime: CFTimeInterval = 0
    private(set) var touchStartEpochMs: Double = 0
    private(set) var touchRejectedAsVerticalOrDelayed = false
    private var horizontalClaimDirection: Int?
    private struct TouchTarget {
        let startEpochMs: Double
        let allowLeft: Bool
        let allowRight: Bool
    }

    private var touchTarget: TouchTarget?
    private var touchTargetInvalidated = false
    private(set) var samples: [RawSample] = []
    private(set) var lastEndedTouch: EndedTouchSnapshot?

    var hasActiveTouch: Bool { trackedTouchID != nil }

    var onTouchesBegan: (@MainActor () -> Void)?
    var onTouchMoved: (@MainActor (_ x: CGFloat, _ timeMs: Double) -> Void)?
    var onTouchEnded: (@MainActor (_ x: CGFloat, _ timeMs: Double, _ cancelled: Bool) -> Void)?
    var onMultiTouch: (@MainActor () -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    private func recordSample(x: CGFloat, timeMs: Double) {
        samples.append(RawSample(x: x, timeMs: timeMs))
        let cutoff = timeMs - EBookSlideGeometry.flickSampleWindowMs
        while samples.count > 2, samples[0].timeMs < cutoff {
            samples.removeFirst()
        }
    }

    // UIKit can reset (and discard a tap or consumed flick) before WebKit
    // delivers its target. Keep start identities separate from replayable data.
    private struct ContactStart {
        let epochMs: Double
        let x: CGFloat
        let y: CGFloat
        var reportedEpochMs: Double?

        @MainActor
        func matches(_ epoch: Double, x: Double, y: Double) -> Bool {
            guard epochMs > 0, abs(x - Double(self.x)) <= 8, abs(y - Double(self.y)) <= 8 else { return false }
            // Revocations and duplicates carry exactly the original DOM timestamp.
            if let reportedEpochMs { return epoch == reportedEpochMs }
            let delta = epoch - epochMs
            return delta >= -PassiveSlideTouchTrackerGestureRecognizer.touchTargetEarlyEpochToleranceMs
                && delta <= PassiveSlideTouchTrackerGestureRecognizer.touchTargetEpochToleranceMs
        }
    }
    // Only the newest contact and the last ended flick are actionable.
    // Older starts can still make a delayed target ambiguous.
    private var contactStarts: [ContactStart] = []

    private enum TargetContact { case active(Int), ended(Int) }

    private func targetContact(startEpochMs: Double, x: Double, y: Double) -> TargetContact? {
        var match: Int?
        for index in contactStarts.indices where contactStarts[index].matches(startEpochMs, x: x, y: y) {
            guard match == nil else { return nil }
            match = index
        }
        guard let match else { return nil }
        if match == contactStarts.count - 1 { return hasActiveTouch ? .active(match) : .ended(match) }
        guard match == contactStarts.count - 2, hasActiveTouch,
              touchTarget == nil, !touchTargetInvalidated else { return nil }
        return .ended(match)
    }

    // WebKit and UIKit report the same touch through independent event queues.
    // Match the physical start rather than the time the script message arrived.
    func updateTouchTarget(startEpochMs: Double, x: Double, y: Double, allowLeft: Bool, allowRight: Bool) -> Bool {
        guard !touchTargetInvalidated,
              case let .active(index)? = targetContact(startEpochMs: startEpochMs, x: x, y: y) else { return false }
        contactStarts[index].reportedEpochMs = startEpochMs
        guard allowLeft || allowRight else {
            if touchTarget == nil || touchTarget?.startEpochMs == startEpochMs { invalidateTouchTarget() }
            return false
        }
        guard touchTarget == nil else { return false }
        touchTarget = TouchTarget(startEpochMs: startEpochMs, allowLeft: allowLeft, allowRight: allowRight)
        return true
    }

    // Fast flicks can finish in UIKit before WebKit's async pointerdown
    // touchTarget script message arrives. Match the just-ended touch at most
    // once within a tight recency window while preserving every spatial,
    // direction-latch, and epoch guard.
    func matchEndedTouchTarget(
        startEpochMs: Double,
        x: Double,
        y: Double,
        allowLeft: Bool,
        allowRight: Bool,
        nowUptime: CFTimeInterval = CACurrentMediaTime()
    ) -> EndedTouchSnapshot? {
        guard case let .ended(index)? = targetContact(startEpochMs: startEpochMs, x: x, y: y),
              let snapshot = lastEndedTouch,
              snapshot.startEpochMs == contactStarts[index].epochMs,
              !snapshot.cancelled,
              !snapshot.rejectedAsVerticalOrDelayed,
              !snapshot.consumedForBegin,
              !snapshot.hadTouchTargetResolution,
              !snapshot.touchTargetInvalidated,
              nowUptime - snapshot.recordedAtUptime <= Self.lateTouchTargetWindowSeconds else { return nil }
        contactStarts[index].reportedEpochMs = startEpochMs
        guard allowLeft || allowRight else {
            lastEndedTouch?.touchTargetInvalidated = true
            return nil
        }
        let dx = snapshot.endX - snapshot.startX
        guard abs(dx) >= 12, abs(dx) > abs(snapshot.endY - snapshot.startY),
              snapshot.horizontalClaimDirection == (dx < 0 ? -1 : 1) else {
            lastEndedTouch?.hadTouchTargetResolution = true
            return nil
        }
        guard dx < 0 ? allowLeft : allowRight else {
            lastEndedTouch?.touchTargetInvalidated = true
            return nil
        }
        lastEndedTouch?.hadTouchTargetResolution = true
        lastEndedTouch?.eligibleTargetEpochMs = startEpochMs
        return snapshot
    }

    func invalidateTouchTarget() {
        touchTarget = nil
        touchTargetInvalidated = true
        lastEndedTouch?.touchTargetInvalidated = true
    }

    func eligibleTouchStartEpochMs(for dx: CGFloat) -> Double? {
        // A horizontal start can drift into a scroll while WebKit resolves
        // the target. Check direction again only when claiming the contact.
        guard let touchTarget, abs(dx) > abs(latestY - startY), !touchRejectedAsVerticalOrDelayed,
              horizontalClaimDirection == (dx < 0 ? -1 : 1),
              dx < 0 ? touchTarget.allowLeft : touchTarget.allowRight else { return nil }
        return touchTarget.startEpochMs
    }

    internal func evaluateHorizontalClaimLatch(dx: CGFloat, dy: CGFloat, nowUptime: CFTimeInterval) {
        guard !touchRejectedAsVerticalOrDelayed, horizontalClaimDirection == nil else { return }
        let elapsed = nowUptime - touchStartUptime
        if elapsed > Self.maxTouchClaimDelaySeconds {
            touchRejectedAsVerticalOrDelayed = true
            return
        }
        guard hypot(dx, dy) >= EBookSlideGeometry.horizontalDragClaimThreshold else { return }
        if abs(dy) >= abs(dx) {
            touchRejectedAsVerticalOrDelayed = true
        } else {
            horizontalClaimDirection = dx < 0 ? -1 : 1
        }
    }

    private func beginTrackedTouch(
        id: ObjectIdentifier,
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        startUptime: CFTimeInterval,
        startEpochMs: Double
    ) {
        trackedTouchID = id
#if DEBUG
        curlTarget = nil
#endif
        startX = x
        latestX = x
        startY = y
        latestY = y
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
        startTimeMs = timeMs
        touchStartUptime = startUptime
        touchStartEpochMs = startEpochMs
        touchRejectedAsVerticalOrDelayed = false
        horizontalClaimDirection = nil
        touchTarget = nil
        touchTargetInvalidated = false
        // Two ±80 ms windows can overlap across several rapid contacts.
        // Keep identities that could match either actionable contact.
        if let previous = contactStarts.last {
            let span = 2 * Self.touchTargetEpochToleranceMs
            contactStarts.removeAll {
                abs($0.epochMs - previous.epochMs) > span && abs($0.epochMs - startEpochMs) > span
            }
        }
        contactStarts.append(ContactStart(epochMs: startEpochMs, x: x, y: y))
        samples = [RawSample(x: x, timeMs: timeMs)]
        onTouchesBegan?()
    }

    private func updateTrackedTouch(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval
    ) {
        latestX = x
        latestY = y
        maxAbsDeltaX = max(maxAbsDeltaX, abs(x - startX))
        maxAbsDeltaY = max(maxAbsDeltaY, abs(y - startY))
        evaluateHorizontalClaimLatch(dx: x - startX, dy: y - startY, nowUptime: nowUptime)
        recordSample(x: x, timeMs: timeMs)
#if DEBUG
        curlTarget?.currentY = y
#endif
        onTouchMoved?(x, timeMs)
    }

    private func finishTrackedTouch(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval,
        cancelled: Bool
    ) {
        defer {
            touchStartUptime = 0
            touchStartEpochMs = 0
            touchRejectedAsVerticalOrDelayed = false
            horizontalClaimDirection = nil
            touchTarget = nil
            touchTargetInvalidated = true
        }
        latestX = x
        latestY = y
        maxAbsDeltaX = max(maxAbsDeltaX, abs(x - startX))
        maxAbsDeltaY = max(maxAbsDeltaY, abs(y - startY))
        evaluateHorizontalClaimLatch(dx: x - startX, dy: y - startY, nowUptime: nowUptime)
        if let last = samples.last, abs(x - last.x) > 1.5 {
            recordSample(x: x, timeMs: timeMs)
        }
        lastEndedTouch = EndedTouchSnapshot(
            startX: startX,
            endX: x,
            startY: startY,
            endY: y,
            maxAbsDeltaX: maxAbsDeltaX,
            maxAbsDeltaY: maxAbsDeltaY,
            startUptime: touchStartUptime,
            startEpochMs: touchStartEpochMs,
            recordedAtUptime: CACurrentMediaTime(),
            endTimeMs: timeMs,
            samples: samples,
            cancelled: cancelled,
            rejectedAsVerticalOrDelayed: touchRejectedAsVerticalOrDelayed,
            horizontalClaimDirection: horizontalClaimDirection,
            hadTouchTargetResolution: touchTarget != nil || touchTargetInvalidated,
            eligibleTargetEpochMs: eligibleTouchStartEpochMs(for: x - startX),
            touchTargetInvalidated: cancelled || touchTargetInvalidated
        )
        trackedTouchID = nil
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
#if DEBUG
        curlTarget?.currentY = y
        curlTarget = nil
#endif
        onTouchEnded?(x, timeMs, cancelled)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let activeCount = event.allTouches?.filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        }.count ?? touches.count
        if activeCount > 1 {
            trackedTouchID = nil
            suppressUntilAllTouchesEnd = true
            maxAbsDeltaX = 0
            maxAbsDeltaY = 0
            touchStartUptime = 0
            touchStartEpochMs = 0
            touchRejectedAsVerticalOrDelayed = false
            horizontalClaimDirection = nil
            invalidateTouchTarget()
            lastEndedTouch = nil
            samples.removeAll()
            onMultiTouch?()
            return
        }
        if activeCount == 1 && touches.count == 1 {
            suppressUntilAllTouchesEnd = false
        }
        guard !suppressUntilAllTouchesEnd, trackedTouchID == nil, let touch = touches.first, let view else { return }
        let location = touch.location(in: view)
        beginTrackedTouch(
            id: ObjectIdentifier(touch),
            x: location.x,
            y: location.y,
            timeMs: touch.timestamp * 1000.0,
            startUptime: touch.timestamp,
            startEpochMs: Date().timeIntervalSince1970 * 1000.0
                + (touch.timestamp - CACurrentMediaTime()) * 1000.0
        )
    }

    private func adoptSingleRemainingTouchIfNeeded(from event: UIEvent) {
        let remaining = event.allTouches?.filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        } ?? []
        if remaining.isEmpty {
            suppressUntilAllTouchesEnd = false
            return
        }
        guard !suppressUntilAllTouchesEnd, trackedTouchID == nil, let view else { return }
        guard remaining.count == 1, let touch = remaining.first else { return }
        let location = touch.location(in: view)
        beginTrackedTouch(
            id: ObjectIdentifier(touch),
            x: location.x,
            y: location.y,
            timeMs: touch.timestamp * 1000.0,
            startUptime: touch.timestamp,
            startEpochMs: 0
        )
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if trackedTouchID == nil {
            adoptSingleRemainingTouchIfNeeded(from: event)
        }
        guard let trackedTouchID, let view,
              let touch = touches.first(where: { ObjectIdentifier($0) == trackedTouchID }) else { return }
        let location = touch.location(in: view)
        updateTrackedTouch(
            x: location.x,
            y: location.y,
            timeMs: event.timestamp * 1000.0,
            nowUptime: event.timestamp
        )
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finishTouch(touches, event: event, cancelled: false)
        adoptSingleRemainingTouchIfNeeded(from: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finishTouch(touches, event: event, cancelled: true)
        adoptSingleRemainingTouchIfNeeded(from: event)
    }

    override func reset() {
        super.reset()
        let hadActiveTouch = trackedTouchID != nil
        let lastX = latestX
        trackedTouchID = nil
        suppressUntilAllTouchesEnd = false
        maxAbsDeltaX = 0
        maxAbsDeltaY = 0
        touchStartUptime = 0
        touchStartEpochMs = 0
        touchRejectedAsVerticalOrDelayed = false
        horizontalClaimDirection = nil
        // UIKit resets a passive recognizer after touchesEnded, often before WebKit
        // delivers pointerdown. Keep only an unresolved flick for the bounded,
        // one-shot target match. An interrupted touch must never be replayed.
        touchTarget = nil
        touchTargetInvalidated = true
        if hadActiveTouch || lastEndedTouch?.horizontalClaimDirection == nil
            || lastEndedTouch?.touchTargetInvalidated == true
            || (lastEndedTouch?.consumedForBegin == true && lastEndedTouch?.hadTouchTargetResolution == true) {
            lastEndedTouch = nil
        }
        samples.removeAll()
        if hadActiveTouch {
            onTouchEnded?(lastX, CACurrentMediaTime() * 1000.0, true)
        }
    }

    private func finishTouch(_ touches: Set<UITouch>, event: UIEvent, cancelled: Bool) {
        guard let trackedTouchID,
              let touch = touches.first(where: { ObjectIdentifier($0) == trackedTouchID }) else { return }
        let timeMs = event.timestamp * 1000.0
        guard let view else {
            self.trackedTouchID = nil
            self.maxAbsDeltaX = 0
            self.maxAbsDeltaY = 0
            self.touchStartUptime = 0
            self.touchStartEpochMs = 0
            self.touchRejectedAsVerticalOrDelayed = false
            self.horizontalClaimDirection = nil
            invalidateTouchTarget()
            onTouchEnded?(latestX, timeMs, true)
            return
        }
        let location = touch.location(in: view)
        finishTrackedTouch(
            x: location.x,
            y: location.y,
            timeMs: timeMs,
            nowUptime: event.timestamp,
            cancelled: cancelled
        )
    }

#if DEBUG
    internal func beginSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        startUptime: CFTimeInterval = CACurrentMediaTime(),
        startEpochMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) {
        suppressUntilAllTouchesEnd = false
        beginTrackedTouch(
            id: ObjectIdentifier(self),
            x: x,
            y: y,
            timeMs: timeMs,
            startUptime: startUptime,
            startEpochMs: startEpochMs
        )
    }

    internal func moveSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval = CACurrentMediaTime()
    ) {
        guard trackedTouchID != nil else { return }
        updateTrackedTouch(x: x, y: y, timeMs: timeMs, nowUptime: nowUptime)
    }

    internal func endSyntheticTouchForTesting(
        x: CGFloat,
        y: CGFloat,
        timeMs: Double,
        nowUptime: CFTimeInterval = CACurrentMediaTime(),
        cancelled: Bool = false
    ) {
        guard trackedTouchID != nil else { return }
        finishTrackedTouch(
            x: x,
            y: y,
            timeMs: timeMs,
            nowUptime: nowUptime,
            cancelled: cancelled
        )
    }
#endif

    func recentEndedTouch(
        withinMs maxAgeMs: Double = 250,
        minimumHorizontalTravel: CGFloat = 4.0,
        includeConsumed: Bool = false
    ) -> EndedTouchSnapshot? {
        guard !hasActiveTouch, let snapshot = lastEndedTouch,
              !snapshot.cancelled,
              !snapshot.rejectedAsVerticalOrDelayed,
              !snapshot.touchTargetInvalidated,
              (includeConsumed || !snapshot.consumedForBegin),
              snapshot.maxAbsDeltaX >= minimumHorizontalTravel else { return nil }
        let nowMs = CACurrentMediaTime() * 1000.0
        guard abs(nowMs - snapshot.endTimeMs) <= maxAgeMs else { return nil }
        return snapshot
    }

    func consumeEndedTouch() {
        lastEndedTouch?.consumedForBegin = true
    }

    func clearEndedTouch() {
        contactStarts.removeAll()
        lastEndedTouch = nil
    }
}
#elseif os(macOS)
internal extension NSColor {
    static func manabiSlideColor(fromCSS raw: String?) -> NSColor? {
        guard let rgba = EBookSlideGeometry.parseCSSColor(raw) else { return nil }
        return manabiSlideColor(from: rgba)
    }

    static func manabiSlideColor(from rgba: EBookSlideRGBA) -> NSColor {
        if rgba.isDisplayP3 {
            return NSColor(displayP3Red: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
        }
        return NSColor(srgbRed: CGFloat(rgba.r), green: CGFloat(rgba.g), blue: CGFloat(rgba.b), alpha: 1)
    }

    func manabiResolvedPaperLuma(appearance: NSAppearance?) -> Double {
        var resolved = self
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = self.usingColorSpace(.sRGB) ?? self
            }
        } else {
            resolved = self.usingColorSpace(.sRGB) ?? self
        }
        if let srgb = resolved.usingColorSpace(.sRGB) {
            return 0.2126 * Double(srgb.redComponent) + 0.7152 * Double(srgb.greenComponent) + 0.0722 * Double(srgb.blueComponent)
        }
        return 1.0
    }
}

private func makeSlideLayerDisabledActions() -> [String: CAAction] {
    [
        "position": NSNull(),
        "bounds": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "backgroundColor": NSNull(),
        "colors": NSNull(),
        "locations": NSNull(),
    ]
}

internal final class SlideSheetCALayer: CALayer {
    let paperLayer = CALayer()
    let imageLayer = CALayer()
    let liftLayer = CALayer()
    let shadeLayer = CALayer()

    override init() {
        super.init()
        let disabled = makeSlideLayerDisabledActions()
        actions = disabled
        masksToBounds = false

        paperLayer.actions = disabled
        imageLayer.actions = disabled
        imageLayer.contentsGravity = .resize
        liftLayer.actions = disabled
        liftLayer.backgroundColor = NSColor.white.cgColor
        liftLayer.opacity = 0
        shadeLayer.actions = disabled
        shadeLayer.backgroundColor = NSColor.black.cgColor
        shadeLayer.opacity = 0

        addSublayer(paperLayer)
        addSublayer(imageLayer)
        addSublayer(liftLayer)
        addSublayer(shadeLayer)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func layoutSublayers(to size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        bounds = rect
        position = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        paperLayer.frame = rect
        imageLayer.frame = rect
        liftLayer.frame = rect
        shadeLayer.frame = rect
    }

    func configure(
        image: NSImage?,
        paperColor: NSColor,
        liftAlpha: Float = 0,
        shadeAlpha: Float = 0,
        backingScale: CGFloat
    ) {
        paperLayer.backgroundColor = paperColor.cgColor
        if let image {
            let scale = image.recommendedLayerContentsScale(backingScale)
            imageLayer.contentsScale = scale
            imageLayer.contents = image.layerContents(forContentsScale: scale)
            imageLayer.isHidden = false
        } else {
            imageLayer.contents = nil
            imageLayer.isHidden = true
        }
        liftLayer.opacity = liftAlpha
        shadeLayer.opacity = shadeAlpha
    }

    func updateImage(_ image: NSImage, backingScale: CGFloat) {
        let scale = image.recommendedLayerContentsScale(backingScale)
        imageLayer.contentsScale = scale
        imageLayer.contents = image.layerContents(forContentsScale: scale)
        imageLayer.isHidden = false
    }
}

internal final class SlideEdgeShadowCALayer: CAGradientLayer {
    internal let hairlineLayer = CALayer()
    private var currentIsLeftSide: Bool?
    private var currentIsNearBlackPaper: Bool = false

    override init() {
        super.init()
        let disabled = makeSlideLayerDisabledActions()
        actions = disabled
        startPoint = CGPoint(x: 0, y: 0.5)
        endPoint = CGPoint(x: 1, y: 0.5)
        hairlineLayer.actions = disabled
        addSublayer(hairlineLayer)
        setSide(isLeftSide: false, isNearBlackPaper: false)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        let scale = max(1, contentsScale)
        let hairlineWidth = 1.0 / scale
        hairlineLayer.contentsScale = scale
        let isLeft = currentIsLeftSide ?? false
        hairlineLayer.frame = CGRect(
            x: isLeft ? max(0, bounds.width - hairlineWidth) : 0,
            y: 0,
            width: hairlineWidth,
            height: bounds.height
        )
    }

    func setSide(isLeftSide: Bool, isNearBlackPaper: Bool? = nil) {
        let nearBlack = isNearBlackPaper ?? currentIsNearBlackPaper
        guard currentIsLeftSide != isLeftSide || currentIsNearBlackPaper != nearBlack else { return }
        currentIsLeftSide = isLeftSide
        currentIsNearBlackPaper = nearBlack
        hairlineLayer.backgroundColor = NSColor(white: 0.5, alpha: nearBlack ? 0.26 : 0.22).cgColor
        let strong: CGColor
        let mid: CGColor
        let clear = NSColor.clear.cgColor
        let leftLocations: [NSNumber]
        let rightLocations: [NSNumber]
        if nearBlack {
            strong = NSColor.white.withAlphaComponent(0.045).cgColor
            mid = NSColor.clear.cgColor
            leftLocations = [0.0, 0.94, 1.0]
            rightLocations = [0.0, 0.06, 1.0]
        } else {
            strong = NSColor.black.withAlphaComponent(0.16).cgColor
            mid = NSColor.black.withAlphaComponent(0.05).cgColor
            leftLocations = [0.0, 0.55, 1.0]
            rightLocations = [0.0, 0.45, 1.0]
        }
        if isLeftSide {
            colors = [clear, mid, strong]
            locations = leftLocations
        } else {
            colors = [strong, mid, clear]
            locations = rightLocations
        }
        layoutSublayers()
    }
}

@MainActor
internal final class SlideTransitionOverlayNSView: NSView, EBookSlideOverlayControlling {
    let underSheetLayer = SlideSheetCALayer()
    let overSheetLayer = SlideSheetCALayer()
    let edgeShadowLayer = SlideEdgeShadowCALayer()
    let curtainLayer = CALayer()
    let spinnerView = NSProgressIndicator()

    private var currentCurtainImage: NSImage?
    private var spinnerFollowsOverSheet: Bool?
    private var slideLayersActive = false
    private var currentPaperLiftMax: Double = 0
    private var underTranslateX: CGFloat = 0
    private var overTranslateX: CGFloat = 0
    private var shadowTranslateX: CGFloat = 0

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var curtainImage: NSImage? { currentCurtainImage }
    var isCurtainHidden: Bool { curtainLayer.isHidden }

    private var effectiveBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let rootLayer = layer ?? CALayer()
        if layer == nil {
            layer = rootLayer
        }
        let disabled = makeSlideLayerDisabledActions()
        rootLayer.masksToBounds = true
        rootLayer.actions = disabled
        isHidden = true

        underSheetLayer.isHidden = true
        underSheetLayer.zPosition = 10
        overSheetLayer.isHidden = true
        overSheetLayer.zPosition = 30
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        edgeShadowLayer.zPosition = 40

        curtainLayer.actions = disabled
        curtainLayer.contentsGravity = .resize
        curtainLayer.isHidden = true
        curtainLayer.zPosition = 50

        spinnerView.wantsLayer = true
        spinnerView.style = .spinning
        spinnerView.controlSize = .small
        spinnerView.isDisplayedWhenStopped = false
        spinnerView.isHidden = true
        spinnerView.layer?.zPosition = 15

        // Fixed z-order: underSheetLayer < overSheetLayer < edgeShadowLayer < curtainLayer
        rootLayer.addSublayer(underSheetLayer)
        rootLayer.addSublayer(overSheetLayer)
        rootLayer.addSublayer(edgeShadowLayer)
        rootLayer.addSublayer(curtainLayer)
        addSubview(spinnerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        edgeShadowLayer.contentsScale = scale
        edgeShadowLayer.layoutSublayers()
        if let image = currentCurtainImage {
            let cs = image.recommendedLayerContentsScale(scale)
            curtainLayer.contentsScale = cs
            curtainLayer.contents = image.layerContents(forContentsScale: cs)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutSlideLayers()
    }

    private func layoutSlideLayers() {
        let size = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.frame = CGRect(origin: .zero, size: size)
        underSheetLayer.transform = CATransform3DIdentity
        underSheetLayer.layoutSublayers(to: size)
        overSheetLayer.transform = CATransform3DIdentity
        overSheetLayer.layoutSublayers(to: size)
        edgeShadowLayer.transform = CATransform3DIdentity
        edgeShadowLayer.bounds = CGRect(x: 0, y: 0, width: EBookSlideGeometry.edgeShadowWidth, height: size.height)
        edgeShadowLayer.position = CGPoint(x: EBookSlideGeometry.edgeShadowWidth * 0.5, y: size.height * 0.5)
        edgeShadowLayer.layoutSublayers()
        if slideLayersActive {
            underSheetLayer.transform = CATransform3DMakeTranslation(underTranslateX, 0, 0)
            overSheetLayer.transform = CATransform3DMakeTranslation(overTranslateX, 0, 0)
            edgeShadowLayer.transform = CATransform3DMakeTranslation(shadowTranslateX, 0, 0)
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    private func positionSpinnerIfActive() {
        guard let followsOver = spinnerFollowsOverSheet else { return }
        let sheetX = followsOver ? overTranslateX : underTranslateX
        let spinnerSize = CGSize(width: 20, height: 20)
        spinnerView.frame = CGRect(
            x: sheetX + (bounds.width - spinnerSize.width) * 0.5,
            y: (bounds.height - spinnerSize.height) * 0.5,
            width: spinnerSize.width,
            height: spinnerSize.height
        )
    }

    func showCurtain(_ image: NSImage) {
        currentCurtainImage = image
        let scale = effectiveBackingScale
        let cs = image.recommendedLayerContentsScale(scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.frame = bounds
        curtainLayer.contentsScale = cs
        curtainLayer.contents = image.layerContents(forContentsScale: cs)
        curtainLayer.isHidden = false
        CATransaction.commit()
        isHidden = false
    }

    func hideCurtain() {
        currentCurtainImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        curtainLayer.contents = nil
        CATransaction.commit()
        if !slideLayersActive {
            isHidden = true
        }
    }

    func restoreCurtainOverSlideLayers() {
        guard currentCurtainImage != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = false
        CATransaction.commit()
        isHidden = false
    }

    func beginSlide(
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        currentImage: NSImage?,
        currentFallbackView _: AnyObject? = nil,
        neighborImage: NSImage?,
        paperColor rgba: EBookSlideRGBA,
        paperLiftMax: Double,
        isNearBlackPaper: Bool
    ) {
        let paperColor = NSColor.manabiSlideColor(from: rgba)
        let scale = effectiveBackingScale
        currentPaperLiftMax = paperLiftMax
        slideLayersActive = true
        underTranslateX = 0
        overTranslateX = 0
        shadowTranslateX = 0
        spinnerFollowsOverSheet = nil
        spinnerView.stopAnimation(nil)
        spinnerView.isHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        underSheetLayer.isHidden = false
        overSheetLayer.isHidden = false
        edgeShadowLayer.isHidden = (kind == .rubberBand)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.contentsScale = scale
        edgeShadowLayer.setSide(
            isLeftSide: reading == .rtl,
            isNearBlackPaper: isNearBlackPaper
        )
        edgeShadowLayer.layoutSublayers()

        let effectiveNeighborImage: NSImage? = (kind == .sameSection) ? neighborImage : nil
        if kind == .rubberBand {
            underSheetLayer.configure(image: nil, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            overSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        } else if direction > 0 {
            overSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            underSheetLayer.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: Float(EBookSlideGeometry.underShadeMax), backingScale: scale)
            if kind == .crossChapter {
                spinnerFollowsOverSheet = false
            }
        } else {
            underSheetLayer.configure(image: currentImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            overSheetLayer.configure(image: effectiveNeighborImage, paperColor: paperColor, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
            if kind == .crossChapter {
                spinnerFollowsOverSheet = true
            }
        }
        CATransaction.commit()

        isHidden = false
        layoutSlideLayers()
        if let followsOver = spinnerFollowsOverSheet {
            spinnerView.appearance = NSAppearance(named: (isNearBlackPaper || rgba.luma < 0.35) ? .darkAqua : .aqua)
            spinnerView.layer?.zPosition = followsOver ? 35 : 15
            spinnerView.isHidden = false
            spinnerView.startAnimation(nil)
        }
    }

    func updatePose(
        progress: Double,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind
    ) {
        let width = bounds.width
        guard width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if kind == .rubberBand {
            let offsetX = EBookSlideGeometry.edgeRubberBandOffset(
                value: progress,
                turn: direction,
                reading: reading,
                width: width
            )
            overTranslateX = offsetX
            underTranslateX = 0
            overSheetLayer.transform = CATransform3DMakeTranslation(offsetX, 0, 0)
            underSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            underSheetLayer.liftLayer.opacity = 0
            overSheetLayer.shadeLayer.opacity = 0
            underSheetLayer.shadeLayer.opacity = 0
            edgeShadowLayer.opacity = 0
        } else {
            let pose = EBookSlideGeometry.slideGeometry(
                value: progress,
                turn: direction,
                reading: reading,
                width: width,
                paperLiftMax: currentPaperLiftMax
            )
            if direction > 0 {
                overTranslateX = pose.currentX
                underTranslateX = pose.neighborX
                overSheetLayer.transform = CATransform3DMakeTranslation(pose.currentX, 0, 0)
                underSheetLayer.transform = CATransform3DMakeTranslation(pose.neighborX, 0, 0)
                overSheetLayer.liftLayer.opacity = Float(pose.currentLift)
                underSheetLayer.liftLayer.opacity = Float(pose.neighborLift)
                overSheetLayer.shadeLayer.opacity = Float(pose.currentShade)
                underSheetLayer.shadeLayer.opacity = Float(pose.neighborShade)
                let shouldHideUnder = pose.progress <= 0
                if underSheetLayer.isHidden != shouldHideUnder {
                    underSheetLayer.isHidden = shouldHideUnder
                }
            } else {
                underTranslateX = pose.currentX
                overTranslateX = pose.neighborX
                underSheetLayer.transform = CATransform3DMakeTranslation(pose.currentX, 0, 0)
                overSheetLayer.transform = CATransform3DMakeTranslation(pose.neighborX, 0, 0)
                underSheetLayer.liftLayer.opacity = Float(pose.currentLift)
                overSheetLayer.liftLayer.opacity = Float(pose.neighborLift)
                underSheetLayer.shadeLayer.opacity = Float(pose.currentShade)
                overSheetLayer.shadeLayer.opacity = Float(pose.neighborShade)
                let shouldHideOver = pose.progress <= 0
                if overSheetLayer.isHidden != shouldHideOver {
                    overSheetLayer.isHidden = shouldHideOver
                }
            }
            let shadow = EBookSlideGeometry.edgeShadowMetrics(
                pose: pose,
                turn: direction,
                reading: reading,
                width: width
            )
            if shadow.visible {
                if edgeShadowLayer.isHidden {
                    edgeShadowLayer.isHidden = false
                }
                edgeShadowLayer.setSide(isLeftSide: shadow.isLeftSide)
                shadowTranslateX = shadow.x
                edgeShadowLayer.transform = CATransform3DMakeTranslation(shadow.x, 0, 0)
                edgeShadowLayer.opacity = shadow.opacity
            } else {
                if edgeShadowLayer.opacity != 0 {
                    edgeShadowLayer.opacity = 0
                }
                if !edgeShadowLayer.isHidden {
                    edgeShadowLayer.isHidden = true
                }
            }
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    func updateNeighborImage(_ image: NSImage, direction: Int) {
        guard slideLayersActive else { return }
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if direction > 0 {
            underSheetLayer.updateImage(image, backingScale: scale)
        } else {
            overSheetLayer.updateImage(image, backingScale: scale)
        }
        CATransaction.commit()
    }

    func lockCommittedCover(direction: Int) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        overTranslateX = 0
        underTranslateX = 0
        shadowTranslateX = 0
        if direction > 0 {
            overSheetLayer.isHidden = true
            overSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            underSheetLayer.isHidden = false
            underSheetLayer.transform = CATransform3DIdentity
            underSheetLayer.liftLayer.opacity = 0
            underSheetLayer.shadeLayer.opacity = 0
        } else {
            underSheetLayer.isHidden = true
            underSheetLayer.transform = CATransform3DIdentity
            underSheetLayer.liftLayer.opacity = 0
            overSheetLayer.isHidden = false
            overSheetLayer.transform = CATransform3DIdentity
            overSheetLayer.liftLayer.opacity = 0
            overSheetLayer.shadeLayer.opacity = 0
        }
        positionSpinnerIfActive()
        CATransaction.commit()
    }

    func hideSlideLayers() {
        slideLayersActive = false
        currentPaperLiftMax = 0
        underTranslateX = 0
        overTranslateX = 0
        shadowTranslateX = 0
        spinnerFollowsOverSheet = nil
        spinnerView.stopAnimation(nil)
        spinnerView.isHidden = true
        let scale = effectiveBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underSheetLayer.isHidden = true
        underSheetLayer.transform = CATransform3DIdentity
        underSheetLayer.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        overSheetLayer.isHidden = true
        overSheetLayer.transform = CATransform3DIdentity
        overSheetLayer.configure(image: nil, paperColor: .clear, liftAlpha: 0, shadeAlpha: 0, backingScale: scale)
        edgeShadowLayer.opacity = 0
        edgeShadowLayer.isHidden = true
        CATransaction.commit()
        if curtainLayer.isHidden {
            isHidden = true
        }
    }

    func resetAndHide() {
        currentCurtainImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtainLayer.isHidden = true
        curtainLayer.contents = nil
        CATransaction.commit()
        hideSlideLayers()
        isHidden = true
    }
}
#endif

@MainActor
final class EBookNativeSlideCoordinator {
    private struct PendingFinishRequest {
        let commit: Bool
        let velocity: Double?
        let force: Bool

        init(commit: Bool, velocity: Double?, force: Bool = false) {
            self.commit = commit
            self.velocity = velocity
            self.force = force
        }
    }

    private struct PendingBeginRequest {
        let seq: Int
        let body: [String: Any]
        weak var webView: EnhancedWKWebView?
        enum Destination { case chapter, sameSection }
        let requiredDestination: Destination
        var latestProgress: Double? = nil
        var pendingFinish: PendingFinishRequest? = nil
        var preemptRequested: Bool = false
    }

    private struct ActiveSession {
        enum Phase: Equatable {
            case awaitingCurrentSnapshot
            case dragging
            case settling(shouldCommit: Bool)
            case covering(isCrossChapter: Bool)
        }

        let seq: Int
        let sectionIndex: Int
        let page: Int
        let targetPage: Int
        let totalPages: Int
        let direction: Int
        let reading: EBookSlideReadingDirection
        let kind: EBookSlideKind
        let hasPrevSection: Bool
        let hasNextSection: Bool
        let startX: CGFloat
        let width: CGFloat
        let baseProgress: Double
        var progress: Double
        var isTouchDriven: Bool
        var phase: Phase = .dragging
        var pendingFinish: PendingFinishRequest? = nil
        var preemptRequested: Bool = false
        var dragPoseDirty: Bool = false
        var isCommitting: Bool = false
        var displayLinkCompleted: Bool = false
        var jsCommitCompleted: Bool = false
        var jsCommitRejected: Bool = false
        var jsCommitDispatched: Bool = false
        var travelDirectionRecorded: Bool = false
        var settleStartMediaTime: CFTimeInterval = 0
        var settleStartProgress: Double = 0
        var settleEndProgress: Double = 0
        var settleVelocity: Double? = nil
        var settleDurationMs: Double = 0
        var compositorSettling = false
        var cachedSettleTrackingSignature: String? = nil
        var commitOverlappedSettle = false
        var publishedChapterContext: EBookSlideSnapshotContext? = nil
        var commitContext: EBookSlideSnapshotContext?
        var isNativeChained: Bool = false
        var hasDeferredIntermediateCommit: Bool = false
        var sourceNavHidden: Bool = false
        var sourceImageNavHidden: Bool? = nil
        var sourceImage: WebViewSnapshotPlatformImage? = nil
        var sourceImageTrackingSignature: String? = nil
        var waitingForNeighborPaint = false
        var destinationImage: WebViewSnapshotPlatformImage? = nil
        var destinationImageNavHidden: Bool? = nil
        var didStartLiveUnderneathJump: Bool = false
        var isLiveUnderneathRevealed: Bool = false

        // The visible snapshot may have different highlights from the intended
        // arrival state. Live jumps and blank paper use the source's paint.
        var destinationDisplayedNavHidden: Bool {
            if page == targetPage { return sourceImageNavHidden ?? sourceNavHidden }
            if isLiveUnderneathRevealed || destinationImage == nil { return sourceNavHidden }
            return destinationImageNavHidden ?? sourceNavHidden
        }

        var ownsLiveUnderneathJump: Bool {
            didStartLiveUnderneathJump || isLiveUnderneathRevealed
        }

        /// Expected `navHidden` state on `targetPage`: for a restored cover (`page == targetPage`)
        /// this is the page's preserved `sourceNavHidden`, not the locked sheet's `direction`.
        var destinationNavHidden: Bool {
            page == targetPage ? sourceNavHidden : (direction > 0)
        }

        var awaitingCurrentSnapshot: Bool {
            if case .awaitingCurrentSnapshot = phase { return true }
            return false
        }

        var isSettling: Bool {
            if case .settling = phase { return true }
            return false
        }

        var shouldCommit: Bool {
            switch phase {
            case .settling(let commit): return commit
            case .covering: return true
            case .awaitingCurrentSnapshot, .dragging: return false
            }
        }

        var covering: Bool {
            if case .covering = phase { return true }
            return false
        }

        // A released turn can still be waiting for its incoming image before
        // it enters settling. The capture now belongs to that turn, not idle work.
        var awaitingCommittedPaint: Bool {
            waitingForNeighborPaint && pendingFinish?.commit == true
        }

        var isProtectedFromCancellation: Bool {
            covering || jsCommitDispatched || isCommitting || awaitingCommittedPaint
        }

        mutating func markAwaitingCurrentSnapshot() {
            guard !isSettling, !isProtectedFromCancellation else { return }
            phase = .awaitingCurrentSnapshot
        }

        mutating func markSnapshotReady() {
            guard awaitingCurrentSnapshot else { return }
            phase = .dragging
        }

        mutating func enterSettling(shouldCommit: Bool) {
            guard !isSettling, !isProtectedFromCancellation else { return }
            phase = .settling(shouldCommit: shouldCommit)
        }

        mutating func enterCovering(isCrossChapter: Bool) {
            phase = .covering(isCrossChapter: isCrossChapter)
            isCommitting = true
        }
    }

    private struct KnownState: Equatable {
        let context: EBookSlideSnapshotContext
        let pageIndex: Int
        let liveNavHidden: Bool
        let trackingSignature: String
        let themeBackground: String
        let enabled: Bool
        let reading: EBookSlideReadingDirection
        let hasPrevSection: Bool
        let hasNextSection: Bool

        func updating(
            context: EBookSlideSnapshotContext? = nil,
            pageIndex: Int? = nil,
            liveNavHidden: Bool? = nil,
            trackingSignature: String? = nil,
            themeBackground: String? = nil,
            enabled: Bool? = nil,
            reading: EBookSlideReadingDirection? = nil,
            hasPrevSection: Bool? = nil,
            hasNextSection: Bool? = nil
        ) -> KnownState {
            KnownState(
                context: context ?? self.context,
                pageIndex: pageIndex ?? self.pageIndex,
                liveNavHidden: liveNavHidden ?? self.liveNavHidden,
                trackingSignature: trackingSignature ?? self.trackingSignature,
                themeBackground: themeBackground ?? self.themeBackground,
                enabled: enabled ?? self.enabled,
                reading: reading ?? self.reading,
                hasPrevSection: hasPrevSection ?? self.hasPrevSection,
                hasNextSection: hasNextSection ?? self.hasNextSection
            )
        }
    }

    private struct PendingChainedCommit {
        let sessionSeq: Int
        let sectionIndex: Int
        let targetPage: Int
        let direction: Int
        let kind: EBookSlideKind
        let context: EBookSlideSnapshotContext?
        let sourceNavHidden: Bool?
    }

    private static let idleHarvestDelayNanoseconds: UInt64 = 90_000_000
    private static let postTurnImmediateHarvestDelayNanoseconds: UInt64 = 120_000_000
    private static let postTurnLookaheadHarvestDelayNanoseconds: UInt64 = 320_000_000
    private static let lookaheadContinuationHarvestDelayNanoseconds: UInt64 = 150_000_000
    private static let rapidHarvestDelayNanoseconds: UInt64 = 60_000_000

    internal struct HarvestTurnCadence {
        private static let rapidTurnInterval: CFTimeInterval = 0.85
        private var lastTurn: (direction: Int, time: CFTimeInterval)?
        private var isRapid = false

        mutating func record(direction: Int, at time: CFTimeInterval) {
            isRapid = lastTurn.map {
                $0.direction == direction && time - $0.time <= Self.rapidTurnInterval
            } ?? false
            lastTurn = (direction, time)
        }

        func rapidDirection(at time: CFTimeInterval) -> Int? {
            guard isRapid, let lastTurn, time - lastTurn.time <= Self.rapidTurnInterval else { return nil }
            return lastTurn.direction
        }
    }

    // Warm both swipe directions before speculative pages. Avoid switching
    // paint modes in a lookahead pass, which can restyle the whole chapter.
    internal static func harvestBatch(
        _ missing: [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget],
        liveNavHidden: Bool
    ) -> [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget] {
        let adjacent = missing.filter { $0.isImmediateNeighbor }
        if !adjacent.isEmpty {
            return adjacent.filter { $0.simulatedNavHidden == liveNavHidden }
                + adjacent.filter { $0.simulatedNavHidden != liveNavHidden }
        }
        guard let first = missing.first else { return [] }
        return Array(missing.lazy.filter { $0.simulatedNavHidden == first.simulatedNavHidden }.prefix(3))
    }
    private static let harvestPreflightRetryDelayNanoseconds: UInt64 = 150_000_000
    private static let maxHarvestPreflightRetries = 5
    private static let cachedSettleCommitLeadMs: Double = 115
    private static let neighborPaintHoldTimeoutNanoseconds: UInt64 = 350_000_000
    private static let commitSafetyTimeoutNanoseconds: UInt64 = 4_000_000_000
    private static let crossChapterCoverSafetyTimeoutNanoseconds: UInt64 = 65_000_000_000
    private static let deferredTouchFlickCooldownSeconds: CFTimeInterval = 0.4
#if DEBUG
    private static let debugLogger = Logger(subsystem: "io.manabi.SwiftUIWebView", category: "EBookSlide")
    private static let slideTraceEnabled: Bool = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE"] == "1"
    private static var isSlideTraceEnabled: Bool { slideTraceEnabled }
    private static let slideTraceFilePath: String? = ProcessInfo.processInfo.environment["MANABI_SLIDE_TRACE_FILE"]
    private static let slideTraceOriginUptime: CFTimeInterval = CACurrentMediaTime()
    private static func trace(_ message: @autoclosure () -> String) {
        guard slideTraceEnabled else { return }
        let tMs = Int((CACurrentMediaTime() - slideTraceOriginUptime) * 1000.0)
        let line = "[SLIDE-TRACE +\(tMs)ms] \(message())"
        NSLog("%@", line)
        if let path = slideTraceFilePath, !path.isEmpty {
            let data = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: path),
               let handle = FileHandle(forWritingAtPath: path) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }
#else
    private static var isSlideTraceEnabled: Bool { false }
    private static func trace(_: @autoclosure () -> String) {}
#endif

    internal static func coverLockDirectionForCurrentPage(direction: Int, kind: EBookSlideKind) -> Int {
        // In `beginSlide`, `.rubberBand` always places `currentImage` on `overSheetView`
        // regardless of `direction`, so locking `currentImage` requires `direction: -1`.
        kind == .rubberBand ? -1 : -direction
    }

    internal static func shouldCommitChainedInitialFlick(
        kind: EBookSlideKind,
        progress: Double,
        velocity: Double,
        absDeltaX: CGFloat,
        velocitySampleCount: Int
    ) -> Bool {
        guard kind != .rubberBand else { return false }
        if EBookSlideGeometry.shouldCommitSlideDrag(progress: progress, velocity: velocity) {
            return true
        }
        return (velocity >= 0 || velocitySampleCount < 2) && absDeltaX >= 20
    }

    internal static func isTransientHarvestPreflightFailure(reason: String) -> Bool {
        switch reason {
        case "busy",
             "loading",
             "pendingNavTransition",
             "navTransitionInFlight",
             "pendingTrackingRefresh",
             "hydrationInFlight",
             "unsettledMetrics",
             "noDocument":
            return true
        default:
            return false
        }
    }

    private weak var host: (any EBookNativeSlideHost)?
    private let overlayView: any EBookSlideOverlayControlling
#if os(iOS)
    private weak var touchTracker: PassiveSlideTouchTrackerGestureRecognizer?
#endif
    private var ringBuffer = EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>()
    private var harvestGate = EBookSlideHarvestGate()
    private var activeSession: ActiveSession? {
        didSet {
#if os(iOS)
            // Transfer ownership without publishing an idle frame during the endcap handoff.
            if oldValue == nil, activeSession != nil, endcapChrome != nil {
                clearEndcapChrome(reset: false)
            }
#endif
        }
    }
    private var knownState: KnownState?
    // All `nonisolated(unsafe)` Task, CADisplayLink, and notification-token properties below are
    // strictly @MainActor-confined during the coordinator's lifetime and are only accessed
    // nonisolated in `deinit` to cancel/invalidate/remove them on teardown.
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    nonisolated(unsafe) private var idleHarvestTask: (task: Task<Void, Never>, deadline: UInt64, state: KnownState?)?
    nonisolated(unsafe) private var activeHarvestTask: Task<Void, Never>?
    private struct PendingClearJSDeferredSwipe {
        let maxTouchStartEpochMs: Double
        let suppressActivePointer: Bool
    }

    nonisolated(unsafe) private var pendingPeekRestoreTask: Task<Void, Never>?
    private var pendingPeekRestoreTaskID: UInt64 = 0
    private var interruptedHarvestRestoreID: UInt64?
    private var restoringInterruptedHarvest: Bool {
        pendingPeekRestoreTask != nil && interruptedHarvestRestoreID == pendingPeekRestoreTaskID
    }
    nonisolated(unsafe) private var pendingBeginSnapshotTask: Task<Void, Never>?
    nonisolated(unsafe) private var pendingTouchNeighborSnapshotTask: Task<Void, Never>?
    private var pendingTouchNeighborSnapshotTaskID: UInt64 = 0
    nonisolated(unsafe) private var clearJSDeferredSwipeTask: Task<Void, Never>?
    private var pendingClearJSDeferredSwipe: PendingClearJSDeferredSwipe?
    nonisolated(unsafe) private var displayPreparationTasks: [UInt64: Task<Void, Never>] = [:]
    private var preparedDisplayEntryIDs: Set<UInt64> = []
    private var activeTouchPeekCurtainImage: WebViewSnapshotPlatformImage?
    private var pendingBeginAfterProtectedCommit: PendingBeginRequest?
    // A chapter publication can invalidate snapshots without ending input.
    // A lifecycle interruption also retires gestures awaiting this commit.
    private var inputInterruptedDuringCommit = false
    private var nextNativeChainedSeq: Int = -1
    private var preparingChapterSeq: Int?
    private var preferredHarvestDirection: Int = 1
    private var preferredHarvestDirectionStreak: Int = 2
    private var harvestTurnCadence = HarvestTurnCadence()
    nonisolated(unsafe) private var inFlightJSCommitTask: Task<Void, Never>?
    private var inFlightJSCommitID: UUID?
    private var inFlightSameSectionCommitTarget: (sectionIndex: Int, pageIndex: Int, navHidden: Bool)?
    private var pendingChainedCommit: PendingChainedCommit?
#if DEBUG
    internal var neighborPaintHoldTimeoutNanosecondsForTesting: UInt64?
#endif
    private var currentTouchOwnedByNativeChain = false
    private var currentTouchBeganWhileSlideDisabled = false
    private var lastEndedTouchBeganWhileSlideDisabled = false
    private var lastConsumedNativeTouchStartEpochMs: Double = 0
    private var lastNativeChainedTouchEndUptime: CFTimeInterval = 0
    private var lastNativeChainedTouchEndSectionIndex: Int?
    private var harvestPreflightRetryCount = 0
    nonisolated(unsafe) private var safetyTimeoutTask: Task<Void, Never>?
    private var pendingReharvestAfterCurrent = false
    private var pendingPurgeAfterActiveSession = false
    private var pendingClearKnownStateAfterActiveSession = false
    private var pendingCurrentInvalidationAfterActiveSession = false
    private var pendingCurrentInvalidationPageIndex: Int?
    private var pendingCurrentInvalidationLiveNavHidden: Bool?
    private var pendingStateSyncAfterActiveSession = false
    private struct TrackingSnapshotReuse {
        let from: String
        let tokens: Set<Int>
    }
    private struct DeferredTrackingUpdate {
        let context: EBookSlideSnapshotContext
        let signature: String
        let reuse: TrackingSnapshotReuse?
        var samples: [Int: PageReadSample] = [:]
    }
    private var pendingTrackingUpdate: DeferredTrackingUpdate?
    private var stateReadyRevision: UInt64 = 0
    private var pendingForceStateSyncHarvest = false
    private var pendingRescheduleAfterActiveSession = false
    private var lastCoverLockedAt: CFTimeInterval = 0
#if os(iOS)
    private var endcapDocument: Double = 0
    private var endcapSequence = -1
    private var endcapChapterLabels: EBookSlideSheetLabels?
    private(set) var endcapChrome: EBookEndcapChromeView?

    private func clearEndcapChrome(reset: Bool) {
        let wasMoving = endcapChrome != nil
        endcapChrome?.removeFromSuperview()
        endcapChrome = nil
        if reset {
            endcapSequence = -1
            endcapDocument = 0
            endcapChapterLabels = nil
        }
        if wasMoving && activeSession == nil { setSlideTransitionActivePublished(false) }
    }

    private func handleEndcapSlide(_ body: [String: Any], in webView: EnhancedWKWebView) {
        guard webView === host?.webView,
              let document = (body["documentStartedAtMs"] as? NSNumber)?.doubleValue,
              document.isFinite, document >= endcapDocument,
              let sequence = (body["seq"] as? NSNumber)?.intValue,
              let package = body["packageURL"] as? String,
              knownState == nil || knownState?.context.packageURL == package else { return }
        if document > endcapDocument {
            clearEndcapChrome(reset: true)
            endcapDocument = document
        }
        if body["phase"] as? String == "settled" {
            guard sequence == endcapSequence else { return }
            clearEndcapChrome(reset: false)
            if body["endcapVisible"] as? Bool != true { endcapChapterLabels = nil }
            return
        }
        guard activeSession == nil, body["phase"] as? String == "moving",
              sequence > endcapSequence || (sequence == endcapSequence && endcapChrome != nil),
              let chapterX = (body["chapterOffsetX"] as? NSNumber)?.doubleValue, chapterX.isFinite,
              let endcapX = (body["endcapOffsetX"] as? NSNumber)?.doubleValue, endcapX.isFinite,
              let container = webView.superview else { return }
        if sequence > endcapSequence {
            guard let chrome = host?.slideChromeLabels else { return }
            let page = knownState?.pageIndex ?? 1
            if body["direction"] as? Int == 1 || endcapChapterLabels == nil {
                endcapChapterLabels = chrome.resolvedLabels(
                    forPage: page, sourcePage: page, sectionIndex: knownState?.context.sectionIndex ?? 0,
                    totalSectionPages: knownState?.context.totalPages ?? 3, hasNextSection: false,
                    navHidden: knownState?.liveNavHidden ?? !chrome.showsTopLabels,
                    kind: .sameSection, isCurrentSheet: true
                )
            }
            guard let labels = endcapChapterLabels else { return }
            endcapSequence = sequence
            endcapChrome?.removeFromSuperview()
            let overlay = EBookEndcapChromeView(frame: webView.frame, labels: labels)
            container.insertSubview(overlay, aboveSubview: webView)
            endcapChrome = overlay
            setSlideTransitionActivePublished(true)
        }
        endcapChrome?.move(chapterX: CGFloat(chapterX), endcapX: CGFloat(endcapX),
                           shade: CGFloat((body["endcapShade"] as? NSNumber)?.doubleValue ?? 0))
    }
#endif
    private var isSlideTransitionActivePublished = false
    private var chromeLabelsAnchor: (chrome: EBookSlideChromeLabels, sectionIndex: Int, pageIndex: Int)?
    private struct PageReadState {
        let isRead: Bool
        let canUnmark: Bool

        init(isRead: Bool, canUnmark: Bool) {
            self.isRead = isRead
            self.canUnmark = isRead && canUnmark
        }

        init?(peek: [String: Any]?, undoSequence: UInt64) {
            guard let isRead = peek?["pageIsRead"] as? Bool else { return nil }
            self.init(isRead: isRead, canUnmark: peek?["pageCanUnmark"] as? Bool == true
                && undoSequence != 0 && (peek?["pageUndoSequence"] as? NSNumber)?.uint64Value == undoSequence)
        }
    }

    // Capture the eligibility sequence with its page. A later retirement
    // must win even if the pixels survive a tracking signature change.
    private struct PageReadSample {
        let state: PageReadState
        let undoSequence: UInt64

        init?(_ payload: [String: Any]) {
            guard let isRead = payload["currentPageIsRead"] as? Bool else { return nil }
            undoSequence = (payload["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0
            state = PageReadState(isRead: isRead,
                canUnmark: undoSequence != 0 && payload["currentPageCanUnmark"] as? Bool == true)
        }
    }

    private var pageUndoSequence: UInt64 = 0
    private var pageReadStatesByPage: [Int: PageReadState] = [:]
    private var pageReadStatesContext: EBookSlideSnapshotContext?
    private var pageReadStatesTrackingSignature: String = ""
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    internal func recordPageReadStateForTesting(
        isRead: Bool,
        canUnmark: Bool,
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) {
        recordPageReadState(
            PageReadState(isRead: isRead, canUnmark: canUnmark),
            forPage: pageIndex,
            context: context,
            trackingSignature: trackingSignature
        )
    }

    private func recordPageReadState(
        _ state: PageReadState,
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) {
        guard let context else { return }
        let normalizedSignature = trackingSignature ?? knownState?.trackingSignature ?? ""
        if pageReadStatesContext != context || pageReadStatesTrackingSignature != normalizedSignature {
            pageReadStatesByPage.removeAll(keepingCapacity: true)
            pageReadStatesContext = context
            pageReadStatesTrackingSignature = normalizedSignature
        }
        pageReadStatesByPage[pageIndex] = state
    }

    private func cachedPageReadState(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        trackingSignature: String?
    ) -> PageReadState? {
        guard let context, pageReadStatesContext == context else { return nil }
        let normalizedSignature = trackingSignature ?? knownState?.trackingSignature ?? ""
        if !normalizedSignature.isEmpty && pageReadStatesTrackingSignature != normalizedSignature {
            return nil
        }
        return pageReadStatesByPage[pageIndex]
    }

    private func recordCurrentPageReadState(
        _ sample: PageReadSample?,
        pageIndex: Int,
        context: EBookSlideSnapshotContext,
        trackingSignature: String,
        previousIsRead: Bool? = nil
    ) {
        guard let sample else { return }
        // A confirmed read marker survives retirement of its Undo offer.
        let cached = pageReadStatesContext == context ? pageReadStatesByPage[pageIndex]?.isRead : nil
        if let previous = previousIsRead ?? cached, previous != sample.state.isRead,
           let removed = ringBuffer.removeEntry(forPage: pageIndex) {
            cancelDisplayPreparationTasks(for: [removed])
        }
        recordPageReadState(
            PageReadState(isRead: sample.state.isRead,
                          canUnmark: sample.state.canUnmark && sample.undoSequence == pageUndoSequence),
            forPage: pageIndex,
            context: context,
            trackingSignature: trackingSignature
        )
    }

    private func applyTrackingUpdate(_ update: DeferredTrackingUpdate) {
        // Reuse can drop unproven page metadata while leaving the old image
        // available as a fallback. Compare each new sample to its original state.
        let previous = pageReadStatesContext == update.context ? pageReadStatesByPage : [:]
        retainTrackingSnapshots(update.reuse, context: update.context, trackingSignature: update.signature)
        for (page, sample) in update.samples {
            recordCurrentPageReadState(sample, pageIndex: page, context: update.context,
                                       trackingSignature: update.signature, previousIsRead: previous[page]?.isRead)
        }
    }

    private func retainTrackingSnapshots(
        _ reuse: TrackingSnapshotReuse?,
        context: EBookSlideSnapshotContext,
        trackingSignature: String
    ) {
        guard let reuse, reuse.from != trackingSignature else { return }
        let retained = ringBuffer.retainTrackingSnapshots(
            context: context, from: reuse.from, to: trackingSignature, proofTokens: reuse.tokens
        )
        if pageReadStatesContext == context, pageReadStatesTrackingSignature == reuse.from {
            pageReadStatesByPage = pageReadStatesByPage.filter { retained.contains($0.key) }
            pageReadStatesTrackingSignature = trackingSignature
        }
    }

    private func updateNeighborMarkReadLabelIfNeeded(
        state: PageReadState? = nil,
        forSession session: ActiveSession
    ) {
        guard session.kind == .sameSection,
              let anchor = chromeLabelsAnchor,
              anchor.sectionIndex == session.sectionIndex else {
            return
        }
        let state = state ?? cachedPageReadState(
            forPage: session.targetPage,
            context: session.commitContext,
            trackingSignature: knownState?.trackingSignature
        )
        let neighborLabels = anchor.chrome.resolvedLabels(
            forPage: session.targetPage,
            sourcePage: anchor.pageIndex,
            sectionIndex: session.sectionIndex,
            totalSectionPages: session.totalPages,
            hasNextSection: session.hasNextSection,
            navHidden: session.direction > 0,
            kind: session.kind,
            isCurrentSheet: false,
            direction: session.direction,
            pageIsReadOverride: state?.isRead,
            pageCanUnmarkOverride: state?.canUnmark,
            markReadNavHidden: session.destinationDisplayedNavHidden
        )
        overlayView.updateNeighborChromeLabels(neighborLabels, direction: session.direction)
    }

    private struct PendingHighlightTransition {
        let token: Int
        let fromHidden: Bool
        let toHidden: Bool
    }

    private var pendingHighlightTransition: PendingHighlightTransition?

    private func revealPendingHighlights(animate: Bool) {
        guard let pending = pendingHighlightTransition else { return }
        pendingHighlightTransition = nil
        host?.webView.evaluateJavaScript(
            "window.reader?.revealNativeSlideHighlights?.(\(pending.token), { animate: \(animate) })",
            completionHandler: nil
        )
        if animate && pending.fromHidden != pending.toHidden {
            host?.notifySlideHighlightTransitionRevealed(EBookSlideHighlightRevealTransition(
                fromHidden: pending.fromHidden, toHidden: pending.toHidden
            ))
        }
    }

    private func setSlideTransitionActivePublished(_ active: Bool) {
#if os(iOS)
        if !active && endcapChrome != nil { return }
#endif
        if !active { revealPendingHighlights(animate: true) }
        guard isSlideTransitionActivePublished != active else { return }
        isSlideTransitionActivePublished = active
        host?.notifySlideTransitionActiveChanged(active)
    }

    private func applyChromeLabelsForSlide(
        page: Int,
        targetPage: Int,
        sectionIndex: Int,
        totalPages: Int,
        direction: Int,
        hasNextSection: Bool,
        sourceNavHidden: Bool,
        destinationDisplayedNavHidden: Bool,
        sourceImageNavHidden: Bool?,
        kind: EBookSlideKind,
        isChainedContinuation: Bool = false,
        chromeOverride: EBookSlideChromeLabels? = nil
    ) {
        let chrome: EBookSlideChromeLabels
        let anchorPage: Int
        if isChainedContinuation,
           let anchor = chromeLabelsAnchor,
           anchor.sectionIndex == sectionIndex {
            chrome = anchor.chrome
            anchorPage = anchor.pageIndex
        } else {
            guard let resolvedChrome = chromeOverride ?? host?.slideChromeLabels else {
                chromeLabelsAnchor = nil
                overlayView.setChromeLabels(current: nil, neighbor: nil, direction: direction, kind: kind)
                return
            }
            chrome = resolvedChrome
            anchorPage = page
            chromeLabelsAnchor = (chrome: resolvedChrome, sectionIndex: sectionIndex, pageIndex: page)
        }
        let lookupContext = knownState?.context.sectionIndex == sectionIndex ? knownState?.context : nil
        let trackingSig = knownState?.trackingSignature
        var currentPageReadOverride = cachedPageReadState(
            forPage: page,
            context: lookupContext,
            trackingSignature: trackingSig
        )
        if !isChainedContinuation,
           currentPageReadOverride == nil,
           chrome.showsMarkReadButton,
           let lookupContext {
            let live = PageReadState(isRead: chrome.currentPageIsRead, canUnmark: chrome.currentPageCanUnmark)
            recordPageReadState(
                live,
                forPage: page,
                context: lookupContext,
                trackingSignature: trackingSig
            )
            currentPageReadOverride = live
        }
        let neighborPageReadOverride = kind == .sameSection
            ? cachedPageReadState(
                forPage: targetPage,
                context: lookupContext,
                trackingSignature: trackingSig
            )
            : nil
        let currentLabels = chrome.resolvedLabels(
            forPage: page,
            sourcePage: anchorPage,
            sectionIndex: sectionIndex,
            totalSectionPages: totalPages,
            hasNextSection: hasNextSection,
            navHidden: sourceNavHidden,
            kind: kind,
            isCurrentSheet: true,
            direction: direction,
            pageIsReadOverride: currentPageReadOverride?.isRead,
            pageCanUnmarkOverride: currentPageReadOverride?.canUnmark,
            isChainedContinuation: isChainedContinuation,
            markReadNavHidden: sourceImageNavHidden
        )
        let neighborLabels: EBookSlideSheetLabels? = kind == .rubberBand
            ? nil
            : chrome.resolvedLabels(
                forPage: targetPage,
                sourcePage: anchorPage,
                sectionIndex: sectionIndex,
                totalSectionPages: totalPages,
                hasNextSection: hasNextSection,
                navHidden: direction > 0,
                kind: kind,
                isCurrentSheet: false,
                direction: direction,
                pageIsReadOverride: neighborPageReadOverride?.isRead,
                pageCanUnmarkOverride: neighborPageReadOverride?.canUnmark,
                markReadNavHidden: destinationDisplayedNavHidden
            )
        overlayView.setChromeLabels(
            current: currentLabels,
            neighbor: neighborLabels,
            direction: direction,
            kind: kind
        )
    }

    var shouldSuppressUnhandledTap: Bool {
        if activeSession != nil { return true }
#if os(iOS)
        return touchTracker?.recentEndedTouch(
            withinMs: 80,
            minimumHorizontalTravel: EBookSlideGeometry.horizontalDragClaimThreshold,
            includeConsumed: true
        ) != nil
#else
        return false
#endif
    }

#if os(iOS)
    init(
        host: any EBookNativeSlideHost,
        overlayView: any EBookSlideOverlayControlling,
        touchTracker: PassiveSlideTouchTrackerGestureRecognizer
    ) {
        self.host = host
        self.overlayView = overlayView
        self.touchTracker = touchTracker
#if DEBUG
        if let overlay = overlayView as? SlideTransitionOverlayView {
            overlay.curlTouch = touchTracker
            notificationTokens.append(NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
            ) { [weak self, weak overlay] _ in
                Task { @MainActor in
                    guard let self, let overlay, overlay.curlEnabled != EBookPageCurlPreference.isEnabled else { return }
                    overlay.curlEnabled = EBookPageCurlPreference.isEnabled
                    if let state = self.knownState {
                        self.prepareCurlWindow(around: state.pageIndex, context: state.context)
                    }
                }
            })
        }
#endif

        touchTracker.onTouchesBegan = { [weak self] in
            self?.handleTouchesBegan()
        }
        touchTracker.onTouchMoved = { [weak self] x, _ in
            self?.handleTouchMoved(x: x)
        }
        touchTracker.onTouchEnded = { [weak self] x, timeMs, cancelled in
            self?.handleTouchEnded(x: x, timeMs: timeMs, cancelled: cancelled)
        }
        touchTracker.onMultiTouch = { [weak self] in
            self?.handleMultiTouchCancel()
        }

        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.cancelOrRestoreActiveSessionForInterruption()
                    self.invalidateAndPurge(reason: "didEnterBackground", rescheduleHarvest: false)
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleViewDidAppear()
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.cancelDisplayPreparationTasks()
                    self?.invalidateAndPurge(reason: "memoryWarning", rescheduleHarvest: false)
                }
            }
        )
    }
#elseif os(macOS)
    init(
        host: any EBookNativeSlideHost,
        overlayView: any EBookSlideOverlayControlling
    ) {
        self.host = host
        self.overlayView = overlayView

        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.cancelOrRestoreActiveSessionForInterruption()
                    self.invalidateAndPurge(reason: "didHide", rescheduleHarvest: false)
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleViewDidAppear()
                }
            }
        )
    }
#endif

    deinit {
        displayLink?.invalidate()
        idleHarvestTask?.task.cancel()
        activeHarvestTask?.cancel()
        pendingPeekRestoreTask?.cancel()
        pendingBeginSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask?.cancel()
        clearJSDeferredSwipeTask?.cancel()
        for task in displayPreparationTasks.values {
            task.cancel()
        }
        inFlightJSCommitTask?.cancel()
        safetyTimeoutTask?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func clearCommitPipelineState() {
        inputInterruptedDuringCommit = false
#if os(iOS)
        touchTracker?.invalidateTouchTarget()
        touchTracker?.clearEndedTouch()
#endif
        if let pending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        inFlightJSCommitTask?.cancel()
        inFlightJSCommitTask = nil
        inFlightJSCommitID = nil
        inFlightSameSectionCommitTarget = nil
        pendingChainedCommit = nil
        pendingHighlightTransition = nil
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = false
        lastEndedTouchBeganWhileSlideDisabled = false
    }

    private func cancelOrRestoreActiveSessionForInterruption() {
        guard let session = activeSession, !session.isProtectedFromCancellation else { return }
        cancelOrRestoreSessionForInterruption(session)
    }

    private func rollbackCancelledChainedSession(_ session: ActiveSession) {
        let pipelineFinalTarget: (sectionIndex: Int, pageIndex: Int, navHidden: Bool)? = {
            if let pending = pendingChainedCommit {
                return pending.kind == .sameSection ? (pending.sectionIndex, pending.targetPage, pending.direction > 0) : nil
            }
            if inFlightJSCommitTask != nil {
                return inFlightSameSectionCommitTarget
            }
            return nil
        }()
        let pipelineAlreadyLandsOnBasePage = pipelineFinalTarget?.sectionIndex == session.sectionIndex
            && pipelineFinalTarget?.pageIndex == session.page
            && pipelineFinalTarget?.navHidden == session.sourceNavHidden
        let needsBasePageCommit: Bool = {
            if session.ownsLiveUnderneathJump { return true }
            guard !pendingPurgeAfterActiveSession, session.hasDeferredIntermediateCommit else {
                return false
            }
            if inFlightJSCommitTask != nil || pendingChainedCommit != nil {
                return !pipelineAlreadyLandsOnBasePage
            }
            guard let state = knownState, state.context.sectionIndex == session.sectionIndex else {
                return false
            }
            return state.pageIndex != session.page || state.liveNavHidden != session.sourceNavHidden
        }()
        if needsBasePageCommit {
            // Either a live-underneath jump superseded the prior commit, or earlier
            // rapid-chained turns deferred their intermediate JS commits. Re-commit
            // `session.page` behind an opaque cover so cancelling never snaps back 2+ pages.
            restoreInFlightCommitCover(from: session)
            enqueueChainedCommit(PendingChainedCommit(
                sessionSeq: session.seq,
                sectionIndex: session.sectionIndex,
                targetPage: session.page,
                direction: session.sourceNavHidden ? 1 : -1,
                kind: .sameSection,
                context: session.commitContext,
                sourceNavHidden: activeSession?.sourceImageNavHidden ?? session.sourceNavHidden
            ))
            return
        }
        if inFlightJSCommitTask != nil || pendingChainedCommit != nil {
            restoreInFlightCommitCover(from: session)
            return
        }
        let allowHarvest = endActiveSession(hideOverlay: true)
        if !replayPendingBeginIfAvailable(), allowHarvest, knownState?.enabled == true {
            schedulePostTurnHarvest()
        }
    }

    private func cancelOrRestoreSessionForInterruption(_ session: ActiveSession) {
        if session.isNativeChained {
            rollbackCancelledChainedSession(session)
        } else {
            cancelSessionAndNotifyJS(seq: session.seq, notifyJS: true)
        }
    }

    private func cancelDisplayPreparationTasks() {
#if DEBUG && os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard()
#endif
        for task in displayPreparationTasks.values {
            task.cancel()
        }
        displayPreparationTasks.removeAll()
        preparedDisplayEntryIDs.removeAll()
    }

    private func cancelDisplayPreparationTasks(for entryIDs: [UInt64]) {
#if DEBUG && os(iOS)
        (overlayView as? SlideTransitionOverlayView)?.curlRenderer?.textures.discard(entryIDs)
#endif
        for entryID in entryIDs {
            displayPreparationTasks.removeValue(forKey: entryID)?.cancel()
            preparedDisplayEntryIDs.remove(entryID)
        }
    }

    private func recordTravelDirection(_ direction: Int, resetStreakToFull: Bool = false) {
        let normalized = direction >= 0 ? 1 : -1
        if resetStreakToFull {
            harvestTurnCadence = HarvestTurnCadence()
        } else {
            harvestTurnCadence.record(direction: normalized, at: CACurrentMediaTime())
        }
        if normalized == preferredHarvestDirection {
            preferredHarvestDirectionStreak = resetStreakToFull
                ? 2
                : min(2, preferredHarvestDirectionStreak + 1)
        } else {
            preferredHarvestDirection = normalized
            preferredHarvestDirectionStreak = resetStreakToFull ? 2 : 1
        }
    }

    @discardableResult
    private func storeInRingBuffer(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        anchorPage: Int? = nil,
        maxNeighbors: Int? = nil
    ) -> UInt64? {
        let resolvedMaxNeighbors = maxNeighbors ?? activeMaxNeighborSnapshots()
        let stored = ringBuffer.store(
            image,
            for: key,
            anchorPage: anchorPage,
            maxNeighbors: resolvedMaxNeighbors
        )
        let evicted = ringBuffer.lastEvictedEntryIDs
        if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
        guard stored else { return nil }
        return ringBuffer.lastStoredEntryID
    }

    @discardableResult
    private func storeInRingBuffer(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        in slot: EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.Slot
    ) -> UInt64? {
        let stored = ringBuffer.store(image, for: key, in: slot)
        let evicted = ringBuffer.lastEvictedEntryIDs
        if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
        guard stored else { return nil }
        return ringBuffer.lastStoredEntryID
    }

    private func activeMaxNeighborSnapshots(for webView: EnhancedWKWebView? = nil) -> Int {
        let resolvedWebView = webView ?? host?.webView
        let pixelCount: Double = {
#if os(iOS)
            let screen = resolvedWebView?.window?.screen ?? UIScreen.main
            let scale = screen.scale
            if let bounds = resolvedWebView?.bounds, bounds.width >= 2, bounds.height >= 2 {
                return Double(bounds.width) * Double(bounds.height) * Double(scale * scale)
            }
            let screenBounds = screen.bounds
            return Double(screenBounds.width) * Double(screenBounds.height) * Double(scale * scale)
#elseif os(macOS)
            guard let resolvedWebView else { return 0 }
            let bounds = resolvedWebView.bounds
            let scale = resolvedWebView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            return Double(bounds.width) * Double(bounds.height) * Double(scale * scale)
#endif
        }()
        return EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.recommendedMaxNeighborSnapshots(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            viewportPixelCount: pixelCount
        )
    }

    private func promoteRingBufferToPage(
        _ newPage: Int,
        context: EBookSlideSnapshotContext,
        preferredDirection: Int,
        directionStreak: Int
    ) {
        let evicted = ringBuffer.pruneToWindow(
            around: newPage,
            context: context,
            preferredDirection: preferredDirection,
            directionStreak: directionStreak,
            maxNeighbors: activeMaxNeighborSnapshots()
        )
        if ringBuffer.isEmpty {
            cancelDisplayPreparationTasks()
        } else if !evicted.isEmpty {
            cancelDisplayPreparationTasks(for: evicted)
        }
    }

#if DEBUG && os(iOS)
    private func prepareCurlWindow(around page: Int, context: EBookSlideSnapshotContext) {
        guard let renderer = (overlayView as? SlideTransitionOverlayView)?.prepareCurlRenderer() else { return }
        // Forward curls use the current sheet, backward curls the previous.
        // The next page is useful for chaining when all three fit in memory.
        let entries = ringBuffer.entriesWithin(radius: 1, of: page, context: context)
            .filter { preparedDisplayEntryIDs.contains($0.entryID) }
            .sorted { abs($0.key.pageIndex - page) < abs($1.key.pageIndex - page) }
        renderer.textures.prepareWindow(entries.map { (image: $0.image, entryID: $0.entryID) })
    }
#endif

    private func prepareNearWindowEntriesForDisplay(
        around anchorPage: Int,
        context: EBookSlideSnapshotContext
    ) {
#if DEBUG && os(iOS)
        prepareCurlWindow(around: anchorPage, context: context)
#endif
#if os(iOS)
        let radius = EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.displayPreparationRadius
        let nearEntries = ringBuffer.entriesWithin(radius: radius, of: anchorPage, context: context)
        for entry in nearEntries {
            guard !preparedDisplayEntryIDs.contains(entry.entryID),
                  displayPreparationTasks[entry.entryID] == nil else {
                continue
            }
            scheduleBackgroundDisplayPreparation(for: entry.image, key: entry.key, entryID: entry.entryID)
        }
#endif
    }

    private func clearPendingCurrentInvalidation() {
        pendingCurrentInvalidationAfterActiveSession = false
        pendingCurrentInvalidationPageIndex = nil
        pendingCurrentInvalidationLiveNavHidden = nil
    }

    private func markDeferredPurgeForActiveSession() {
        if !pendingPurgeAfterActiveSession {
            pendingRescheduleAfterActiveSession = true
        }
        pendingPurgeAfterActiveSession = true
    }

    private func resolvedSectionEdges(
        from payload: [String: Any]?,
        sectionIndex: Int?,
        totalPages: Int? = nil
    ) -> (hasPrevSection: Bool, hasNextSection: Bool) {
        let matchingState: KnownState? = {
            guard let state = knownState,
                  let sectionIndex,
                  state.context.sectionIndex == sectionIndex else {
                return nil
            }
            if let totalPages, state.context.totalPages != totalPages {
                return nil
            }
            return state
        }()
        let hasPrev = (payload?["hasPrevSection"] as? Bool) ?? matchingState?.hasPrevSection ?? false
        let hasNext = (payload?["hasNextSection"] as? Bool) ?? matchingState?.hasNextSection ?? false
        return (hasPrev, hasNext)
    }

    private func purgeRingBuffer() {
        harvestTurnCadence = HarvestTurnCadence()
        cancelDisplayPreparationTasks()
        ringBuffer.purgeAll()
        pageReadStatesByPage.removeAll(keepingCapacity: false)
        pageReadStatesContext = nil
        pageReadStatesTrackingSignature = ""
    }

    func teardown() {
        resetForWebViewChange(reason: "teardown")
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    func resetForWebViewChange(reason: String) {
        pendingHighlightTransition = nil
#if os(iOS)
        clearEndcapChrome(reset: true)
#endif
        cancelChapterPreparation()
        stopDisplayLink()
        cancelIdleHarvest()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        pendingPeekRestoreTask?.cancel()
        pendingPeekRestoreTask = nil
        pendingPeekRestoreTaskID &+= 1
        interruptedHarvestRestoreID = nil
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        pendingTouchNeighborSnapshotTaskID &+= 1
        clearJSDeferredSwipeTask?.cancel()
        clearJSDeferredSwipeTask = nil
        pendingClearJSDeferredSwipe = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        pendingReharvestAfterCurrent = false
        pendingPurgeAfterActiveSession = false
        pendingClearKnownStateAfterActiveSession = false
        clearPendingCurrentInvalidation()
        pendingStateSyncAfterActiveSession = false
        pendingTrackingUpdate = nil
        pendingForceStateSyncHarvest = false
        pendingRescheduleAfterActiveSession = false
        pendingBeginAfterProtectedCommit = nil
        preferredHarvestDirection = 1
        preferredHarvestDirectionStreak = 2
        harvestTurnCadence = HarvestTurnCadence()
        clearCommitPipelineState()
        lastConsumedNativeTouchStartEpochMs = 0
        lastNativeChainedTouchEndUptime = 0
        lastNativeChainedTouchEndSectionIndex = nil
        lastCoverLockedAt = 0
        harvestPreflightRetryCount = 0
        _ = harvestGate.cancelForInvalidation()
        harvestGate.markPeekRestored()
        activeSession = nil
        knownState = nil
        chromeLabelsAnchor = nil
        pageUndoSequence = 0
        purgeRingBuffer()
        overlayView.resetAndHide()
        setSlideTransitionActivePublished(false)
    }

    func handleViewportResize(newSize _: CGSize) {
        invalidateAndPurge(reason: "viewportResize", rescheduleHarvest: false)
    }

#if os(macOS)
    func handleBackingScaleChanged() {
        invalidateAndPurge(reason: "backingScaleChanged", rescheduleHarvest: knownState?.enabled == true)
    }
#endif

    func handleViewDidAppear() {
        if activeSession == nil, knownState?.enabled == true, needsHarvestForKnownState() {
            scheduleIdleHarvest()
        }
    }

    func handleViewDidDisappear() {
        cancelOrRestoreActiveSessionForInterruption()
        invalidateAndPurge(reason: "viewDidDisappear", rescheduleHarvest: false)
    }

    func invalidateAndPurge(
        reason: String,
        rescheduleHarvest: Bool,
        updatedLiveNavHidden: Bool? = nil
    ) {
        Self.trace("invalidate reason=\(reason) resched=\(rescheduleHarvest) active=\(activeSession != nil) inFlight=\(inFlightJSCommitTask != nil) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
#if os(iOS)
        if reason == "close" || reason == "destroy" {
            lastConsumedNativeTouchStartEpochMs = 0
            clearEndcapChrome(reset: true)
        } else if reason == "viewportResize" || reason == "viewDidDisappear" || reason == "pageTurnStyleInstant" {
            clearEndcapChrome(reset: false)
        }
#endif
        if reason == "navHiddenChanged" {
            // Invalidate the current image immediately. Neighbor images
            // remain usable as fallbacks until the new paint is captured.
            guard activeSession == nil, inFlightJSCommitTask == nil, pendingChainedCommit == nil else {
                pendingCurrentInvalidationAfterActiveSession = true
                pendingCurrentInvalidationPageIndex = knownState?.pageIndex
                if let updatedLiveNavHidden {
                    pendingCurrentInvalidationLiveNavHidden = updatedLiveNavHidden
                }
                return
            }
            clearPendingCurrentInvalidation()
            cancelHarvest(restorePeekIfNeeded: true)
            harvestPreflightRetryCount = 0
            if let updatedLiveNavHidden, let existing = knownState {
                knownState = existing.updating(liveNavHidden: updatedLiveNavHidden)
            }
            if let currentPage = knownState?.pageIndex,
               let removedID = ringBuffer.removeEntry(forPage: currentPage) {
                cancelDisplayPreparationTasks(for: [removedID])
            }
            if rescheduleHarvest, knownState?.enabled == true {
                scheduleIdleHarvest()
            }
            return
        }
        if reason == "viewportResize" {
            if let session = activeSession, session.commitOverlappedSettle {
                // The captured page turns with the old width, so lock it to the
                // resized viewport while the already dispatched navigation finishes.
                pendingPurgeAfterActiveSession = true
                pendingClearKnownStateAfterActiveSession = true
                pendingRescheduleAfterActiveSession = rescheduleHarvest
                if let pending = pendingBeginAfterProtectedCommit {
                    pendingBeginAfterProtectedCommit = nil
                    dispatchJSCancelOnly(seq: pending.seq)
                }
#if os(iOS)
                touchTracker?.invalidateTouchTarget()
#endif
                if session.isSettling {
                    stopDisplayLink()
                    finishDisplayLinkSettle()
                }
                return
            }
        }
#if os(iOS)
        touchTracker?.invalidateTouchTarget()
#endif
        let isDestructiveInvalidation = reason == "viewportResize"
            || reason == "pageTurnStyleInstant"
            || reason == "close"
            || reason == "destroy"
            || reason == "disabled"
        if (activeSession != nil || inFlightJSCommitTask != nil || pendingChainedCommit != nil)
            && !isDestructiveInvalidation {
            if reason == "didEnterBackground" || reason == "didHide" || reason == "viewDidDisappear" {
                inputInterruptedDuringCommit = true
                if let pending = pendingBeginAfterProtectedCommit {
                    pendingBeginAfterProtectedCommit = nil
                    dispatchJSCancelOnly(seq: pending.seq)
                }
            }
            let wasAlreadyPending = pendingPurgeAfterActiveSession
            pendingPurgeAfterActiveSession = true
            if !rescheduleHarvest {
                pendingRescheduleAfterActiveSession = false
            } else if !wasAlreadyPending {
                pendingRescheduleAfterActiveSession = true
            }
            return
        }
        pendingPurgeAfterActiveSession = false
        pendingClearKnownStateAfterActiveSession = false
        clearPendingCurrentInvalidation()
        pendingStateSyncAfterActiveSession = false
        pendingTrackingUpdate = nil
        pendingForceStateSyncHarvest = false
        pendingRescheduleAfterActiveSession = false
        var skipPeekScrollRestore = false
        if isDestructiveInvalidation {
            if reason == "viewportResize" {
                knownState = nil
            }
            clearCommitPipelineState()
            if let session = activeSession {
                skipPeekScrollRestore = session.shouldCommit && session.isLiveUnderneathRevealed
                endActiveSession(hideOverlay: true, skipPeekScrollRestore: skipPeekScrollRestore)
                if session.seq > 0 && !session.jsCommitCompleted {
                    dispatchJSCancelOnly(seq: session.seq)
                }
            } else {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
            }
        }
        let hasActiveWork = harvestGate.isHarvesting || harvestGate.isPeekActive || pendingPeekRestoreTask != nil
        if ringBuffer.isEmpty && !hasActiveWork {
            cancelDisplayPreparationTasks()
            if !rescheduleHarvest {
                cancelIdleHarvest()
                pendingReharvestAfterCurrent = false
            } else if activeSession == nil, knownState?.enabled == true, idleHarvestTask == nil {
                scheduleIdleHarvest()
            }
            return
        }
#if DEBUG
        Self.debugLogger.debug("invalidate reason=\(reason, privacy: .public) reschedule=\(rescheduleHarvest)")
#endif
        cancelHarvest(restorePeekIfNeeded: !skipPeekScrollRestore)
        harvestPreflightRetryCount = 0
        if let pending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        purgeRingBuffer()
        if rescheduleHarvest, knownState?.enabled == true {
            scheduleIdleHarvest()
        }
    }

    func handleMessage(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard let action = body["action"] as? String else { return }
        switch action {
#if os(iOS)
        case "endcapSlide":
            handleEndcapSlide(body, in: webView)
        case "touchTarget":
            handleTouchTarget(body, webView: webView)
#endif
        case "begin":
            handleBegin(body, webView: webView)
        case "update":
            handleJSUpdate(body)
        case "finish":
            handleJSFinish(body)
        case "preempt":
            handleJSPreempt(body)
        case "cancel":
            let seq = (body["seq"] as? NSNumber)?.intValue
            let force = (body["force"] as? Bool) ?? false
            if let pending = pendingBeginAfterProtectedCommit,
               (seq == nil || seq == pending.seq) {
                pendingBeginAfterProtectedCommit = nil
            }
            if seq == nil && force {
                clearCommitPipelineState()
            }
            if let session = activeSession,
               (seq == nil || seq == session.seq) {
                let canCancelUntargeted = seq == nil
                    && (force || (!session.commitOverlappedSettle && !session.isNativeChained
                        && inFlightJSCommitTask == nil && pendingChainedCommit == nil))
                let canCancelTargeted = seq != nil && !session.isProtectedFromCancellation
                if canCancelUntargeted || canCancelTargeted {
                    let allowHarvest = endActiveSession(hideOverlay: true)
                    if allowHarvest, knownState?.enabled == true {
                        scheduleIdleHarvest()
                    }
                }
            } else if seq == nil && force {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
                let allowHarvest = drainPendingPurgeIfIdle()
                if allowHarvest, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
            }
        case "coverSettled":
            let seq = (body["seq"] as? NSNumber)?.intValue
            if let session = activeSession,
               !session.commitOverlappedSettle,
               (seq == session.seq
                || (seq == nil && !session.isNativeChained && inFlightJSCommitTask == nil && pendingChainedCommit == nil)) {
                let allowHarvest = endActiveSession(hideOverlay: true)
                if allowHarvest, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
            }
        case "pageUndoRetired":
            guard host?.webView === webView, pageUndoSequence != 0,
                  let packageURL = body["packageURL"] as? String, packageURL == knownState?.context.packageURL,
                  (body["pageUndoSequence"] as? NSNumber)?.uint64Value == pageUndoSequence else { return }
            stateReadyRevision &+= 1 // Fence a preflight sampled before retirement.
            updatePageUndoSequence(0)
        case "stateReady":
            handleStateReady(body, webView: webView)
        case "invalidate":
            let reschedule = (body["reschedule"] as? Bool) ?? false
            let reason = (body["reason"] as? String) ?? "jsInvalidate"
            let liveNavHidden = body["liveNavHidden"] as? Bool
            if reason == "pageTurnStyleInstant" || reason == "close" || reason == "destroy" {
                knownState = nil
            }
            invalidateAndPurge(
                reason: reason,
                rescheduleHarvest: reschedule,
                updatedLiveNavHidden: liveNavHidden
            )
        default:
            break
        }
    }

    // Undo is a native control. Retire its cached eligibility without
    // recapturing the WebKit images or discarding confirmed read markers.
    private func updatePageUndoSequence(_ sequence: UInt64) {
        guard pageUndoSequence != sequence else { return }
        if pageUndoSequence != 0 {
            chromeLabelsAnchor?.chrome.currentPageCanUnmark = false
            overlayView.retireMarkReadUndoAppearance()
        }
        pageUndoSequence = sequence
        pageReadStatesByPage = pageReadStatesByPage.mapValues {
            PageReadState(isRead: $0.isRead, canUnmark: false)
        }
    }

    private func handleStateReady(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard host?.webView === webView else { return }
        stateReadyRevision &+= 1
        let enabled = (body["enabled"] as? Bool) ?? true
        guard enabled else {
            knownState = nil
            invalidateAndPurge(reason: "disabled", rescheduleHarvest: false)
            return
        }
        let packageURL = (body["packageURL"] as? String) ?? ""
        let sectionIndex = (body["sectionIndex"] as? NSNumber)?.intValue ?? 0
        let pageIndex = (body["pageIndex"] as? NSNumber)?.intValue ?? 1
        let totalPages = (body["totalPages"] as? NSNumber)?.intValue ?? 0
        let liveNavHidden = (body["liveNavHidden"] as? Bool) ?? false
        let presentationSignature = (body["presentationSignature"] as? String) ?? ""
        let trackingSignature = (body["trackingSignature"] as? String) ?? ""
        let sample = PageReadSample(body)
        updatePageUndoSequence((body["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0)
        let trackingReuse: TrackingSnapshotReuse? = {
            guard let payload = body["trackingReuse"] as? [String: Any],
                  let from = payload["from"] as? String,
                  let tokens = payload["tokens"] as? [Int], !tokens.isEmpty, tokens.count <= 24 else {
                return nil
            }
            return TrackingSnapshotReuse(from: from, tokens: Set(tokens))
        }()
        let themeBackground = (body["themeBackground"] as? String) ?? ""
        let reading = (body["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let sectionEdges = resolvedSectionEdges(from: body, sectionIndex: sectionIndex)
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        let context = EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSize: webView.bounds.size
        )
        // A destination publication may precede the commit response. Invalidate
        // touches at the actual context change, once per handoff.
#if os(iOS)
        let previousContext = activeSession?.publishedChapterContext ?? knownState?.context
        if let previousContext, previousContext != context {
            touchTracker?.invalidateTouchTarget()
        }
#endif
        if activeSession?.kind == .crossChapter, activeSession?.jsCommitDispatched == true {
            activeSession?.publishedChapterContext = context
        }
        let isIdle = activeSession == nil && inFlightJSCommitTask == nil && pendingChainedCommit == nil
        if isIdle {
            Self.trace("stateReady idle p=\(pageIndex)/\(totalPages) s=\(sectionIndex) navH=\(liveNavHidden) trackSig=\(trackingSignature) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            pendingStateSyncAfterActiveSession = false
            pendingTrackingUpdate = nil
            pendingForceStateSyncHarvest = false
            let previousIsRead = pageReadStatesContext == context ? pageReadStatesByPage[pageIndex]?.isRead : nil
            retainTrackingSnapshots(trackingReuse, context: context, trackingSignature: trackingSignature)
            if let previous = knownState {
                if previous.context == context {
                    let delta = pageIndex - previous.pageIndex
                    if delta == 1 || delta == -1 {
                        recordTravelDirection(delta)
                    } else if delta != 0 {
                        harvestTurnCadence = HarvestTurnCadence()
                    }
                } else {
                    harvestTurnCadence = HarvestTurnCadence()
                    if previous.context.packageURL == context.packageURL,
                       previous.context.sectionIndex != context.sectionIndex {
                        let sectionDelta = context.sectionIndex - previous.context.sectionIndex
                        if sectionDelta == 1 || sectionDelta == -1 {
                            recordTravelDirection(sectionDelta, resetStreakToFull: true)
                        }
                    }
                }
            }
            let maxNeighbors = activeMaxNeighborSnapshots(for: webView)
            let evictedEntryIDs = ringBuffer.pruneToWindow(
                around: pageIndex,
                context: context,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak,
                maxNeighbors: maxNeighbors
            )
            if ringBuffer.isEmpty {
                cancelDisplayPreparationTasks()
            } else if !evictedEntryIDs.isEmpty {
                cancelDisplayPreparationTasks(for: evictedEntryIDs)
            }
            prepareNearWindowEntriesForDisplay(around: pageIndex, context: context)
            knownState = KnownState(
                context: context,
                pageIndex: pageIndex,
                liveNavHidden: liveNavHidden,
                trackingSignature: trackingSignature,
                themeBackground: themeBackground,
                enabled: true,
                reading: reading,
                hasPrevSection: hasPrevSection,
                hasNextSection: hasNextSection
            )
            recordCurrentPageReadState(sample, pageIndex: pageIndex, context: context,
                                       trackingSignature: trackingSignature, previousIsRead: previousIsRead)
            scheduleHarvestForKnownPage(
                maxNeighbors: maxNeighbors,
                immediateDelayNanoseconds: Self.idleHarvestDelayNanoseconds
            )
        } else {
            Self.trace("stateReady busy p=\(pageIndex)/\(totalPages) s=\(sectionIndex) navH=\(liveNavHidden) trackSig=\(trackingSignature) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            let knownContextDiffers = knownState.map { $0.context != context } ?? false
            let ringBufferContextDiffers = ringBuffer.cachedContext.map { $0 != context } ?? false
            if knownState?.context == context, !ringBufferContextDiffers,
               knownState?.trackingSignature == trackingSignature {
                recordCurrentPageReadState(sample, pageIndex: pageIndex, context: context, trackingSignature: trackingSignature)
            }
            if knownContextDiffers || ringBufferContextDiffers {
                markDeferredPurgeForActiveSession()
                if knownContextDiffers && !inputInterruptedDuringCommit {
                    pendingRescheduleAfterActiveSession = true
                }
            } else if knownState == nil
                || knownState?.trackingSignature != trackingSignature
                || trackingReuse != nil
                || knownState?.liveNavHidden != liveNavHidden {
                pendingStateSyncAfterActiveSession = true
                if knownState?.trackingSignature != trackingSignature || trackingReuse != nil {
                    if pendingTrackingUpdate?.signature != trackingSignature
                        || pendingTrackingUpdate?.context != context {
                        var reuse = trackingReuse
                        if let deferred = pendingTrackingUpdate, deferred.context == context {
                            reuse = nil
                            if let earlier = deferred.reuse,
                               let latest = trackingReuse, deferred.signature == latest.from {
                                reuse = TrackingSnapshotReuse(
                                    from: earlier.from, tokens: earlier.tokens.intersection(latest.tokens)
                                )
                            }
                        }
                        pendingTrackingUpdate = DeferredTrackingUpdate(
                            context: context, signature: trackingSignature, reuse: reuse
                        )
                    }
                    if let sample {
                        pendingTrackingUpdate?.samples[pageIndex] = sample
                    }
                } else if pendingTrackingUpdate?.context == context {
                    pendingTrackingUpdate = nil
                }
            } else if pendingTrackingUpdate?.context == context {
                pendingTrackingUpdate = nil
            }
        }
    }

    private func handleBegin(
        _ body: [String: Any],
        webView: EnhancedWKWebView,
        isChainedContinuation: Bool = false,
        hasPendingFinish: Bool = false
    ) {
        guard let seq = (body["seq"] as? NSNumber)?.intValue,
              let direction = (body["direction"] as? NSNumber)?.intValue,
              direction == 1 || direction == -1,
              let readingRaw = body["reading"] as? String,
              let reading = EBookSlideReadingDirection(rawValue: readingRaw),
              let kindRaw = body["kind"] as? String,
              let kind = EBookSlideKind(rawValue: kindRaw) else {
            return
        }
        let sectionIndex = (body["sectionIndex"] as? NSNumber)?.intValue ?? knownState?.context.sectionIndex ?? 0
        let page = (body["page"] as? NSNumber)?.intValue ?? knownState?.pageIndex ?? 1
        let targetPage = (body["targetPage"] as? NSNumber)?.intValue ?? (page + direction)
        let totalPages = (body["totalPages"] as? NSNumber)?.intValue ?? knownState?.context.totalPages ?? 0
        let themeBackground = (body["themeBackground"] as? String) ?? knownState?.themeBackground
        let matchingKnownState: KnownState? = {
            guard let state = knownState,
                  state.context.sectionIndex == sectionIndex,
                  state.context.totalPages == totalPages else {
                return nil
            }
            return state
        }()
        let sectionEdges = resolvedSectionEdges(
            from: body,
            sectionIndex: sectionIndex,
            totalPages: totalPages
        )
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        let isTouchHint = (body["isTouch"] as? Bool) ?? true
        let isDeferredTouchFlick = (body["deferredTouchFlick"] as? Bool) ?? false
        let initialProgress = (body["progress"] as? NSNumber)?.doubleValue ?? 0
        if let session = activeSession, session.seq == seq, session.jsCommitDispatched { return }

        guard !inputInterruptedDuringCommit else {
            dispatchJSCancelOnly(seq: seq)
            return
        }
        let followsChapter = activeSession?.kind == .crossChapter && activeSession?.jsCommitDispatched == true
        let followsChapterDestination = followsChapter && sectionIndex != activeSession?.sectionIndex
        let nativeOwnsSlide = activeSession?.isNativeChained == true && !followsChapter
        let cooldownMatchesSection = lastNativeChainedTouchEndSectionIndex.map { $0 == sectionIndex } ?? true
        // Compare the WebKit timestamp we claimed, not the time the delayed begin arrived.
        let touchEpoch = (body["touchStartEpochMs"] as? NSNumber).flatMap {
            $0.doubleValue.isFinite && $0.doubleValue > 0 ? $0.doubleValue : nil
        }
        let alreadyConsumedFlick: Bool
        if let epoch = touchEpoch {
            alreadyConsumedFlick = epoch <= lastConsumedNativeTouchStartEpochMs
        } else {
            alreadyConsumedFlick = !followsChapterDestination
                && cooldownMatchesSection && lastNativeChainedTouchEndUptime > 0
                && (CACurrentMediaTime() - lastNativeChainedTouchEndUptime) <= Self.deferredTouchFlickCooldownSeconds
        }
        // A native turn still owns all other touch input. A fresh contact
        // resumed from the landing page can wait for the commit receipt.
        let canWaitForNativeCommit = touchEpoch != nil && activeSession?.jsCommitDispatched == true
        if (isTouchHint || isDeferredTouchFlick) && (
            currentTouchOwnedByNativeChain
            || (nativeOwnsSlide && !canWaitForNativeCommit)
            || (isDeferredTouchFlick && pendingChainedCommit != nil)
            || ((isDeferredTouchFlick || touchEpoch != nil) && alreadyConsumedFlick)
        ) {
            dispatchJSCancelOnly(seq: seq)
            return
        }

#if os(iOS)
        let tracker = touchTracker
        let endedFlick = isTouchHint && tracker?.hasActiveTouch != true
            ? tracker?.recentEndedTouch(withinMs: 400)
            : nil
        let touchOwned = isTouchHint && (tracker?.hasActiveTouch == true || endedFlick != nil)
        // A held drag can be released or replaced while the previous turn is
        // committing. Recheck the original DOM contact at admission and replay.
        if isTouchHint, let touchEpoch {
            let dx = endedFlick.map { $0.endX - $0.startX }
                ?? tracker.map { $0.latestX - $0.startX } ?? 0
            let confirmedEpoch = endedFlick?.eligibleTargetEpochMs
                ?? (tracker?.hasActiveTouch == true ? tracker?.eligibleTouchStartEpochMs(for: dx) : nil)
            let expectsLeft = reading == .ltr ? direction > 0 : direction < 0
            guard confirmedEpoch == touchEpoch, (dx < 0) == expectsLeft,
                  canClaimNativeSlideTouch(isReplayingEndedTouch: endedFlick != nil) else {
                dispatchJSCancelOnly(seq: seq)
                return
            }
        }
        if isTouchHint && !touchOwned && !hasPendingFinish {
            // JS won't send `finish` for touch-originated drags, so if UIKit does not own an
            // active or recently-ended touch, cancel immediately without disturbing any active
            // session, native lookup, or background harvest work.
#if DEBUG
            Self.debugLogger.debug(
                "begin aborted (touch not owned) seq=\(seq) s=\(sectionIndex) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue, privacy: .public)"
            )
#endif
            dispatchJSCancelOnly(seq: seq)
            return
        }
#else
        let touchOwned = false
#endif

        // WebKit can release a new gesture before either kind of commit
        // replies, even after coverSettled retired the original session.
        // Validate its source now and again against the actual landing on replay.
        let awaitingCommit = activeSession?.isProtectedFromCancellation == true
            || inFlightJSCommitTask != nil || pendingChainedCommit != nil
        if awaitingCommit, activeSession?.seq != seq {
            let destination: PendingBeginRequest.Destination?
            if followsChapter {
                destination = followsChapterDestination ? .chapter : nil
            } else if let session = activeSession {
                destination = session.kind == .sameSection && !session.jsCommitRejected
                    && session.sectionIndex == sectionIndex && session.targetPage == page
                    && session.totalPages == totalPages ? .sameSection : nil
            } else if let pending = pendingChainedCommit {
                destination = pending.kind == .sameSection && pending.sectionIndex == sectionIndex
                    && pending.targetPage == page ? .sameSection : nil
            } else if let target = inFlightSameSectionCommitTarget {
                destination = target.sectionIndex == sectionIndex && target.pageIndex == page ? .sameSection : nil
            } else {
                destination = sectionIndex != knownState?.context.sectionIndex ? .chapter : nil
            }
            guard let destination, host?.webView === webView,
                  destination == .chapter || !pendingPurgeAfterActiveSession else {
                dispatchJSCancelOnly(seq: seq)
                return
            }
            if let pending = pendingBeginAfterProtectedCommit {
                if pending.seq == seq { return }
                dispatchJSCancelOnly(seq: pending.seq)
            }
            pendingBeginAfterProtectedCommit = PendingBeginRequest(
                seq: seq, body: body, webView: webView, requiredDestination: destination
            )
            preemptForPendingChapterBegin()
            return
        }

        if let state = matchingKnownState {
            knownState = state.updating(
                themeBackground: themeBackground ?? state.themeBackground,
                reading: reading,
                hasPrevSection: hasPrevSection,
                hasNextSection: hasNextSection
            )
        }

        // Stop any pending idle harvest; if a peek was mid-flight keep restoring behind the overlay.
        cancelIdleHarvest()
        interruptHarvestForSlide(showTouchPeekCurtainOnRestore: true)

        // Immediately cancel native lookup recognizer and clear any pressed segment outline on Frame 0.
        host?.cancelNativeLookupForSlidePageTurn()

        if let previousSession = activeSession,
           previousSession.seq != seq {
            cancelChapterPreparation()
            dispatchJSCancelOnly(seq: previousSession.seq)
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            var keepSlideLayersUntilPeekRestore = false
            if pendingPeekRestoreTask != nil {
                if overlayView.curtainImage == nil,
                   let touchPeekCurtain = activeTouchPeekCurtainImage {
                    overlayView.showCurtain(touchPeekCurtain)
                } else if overlayView.curtainImage == nil {
                    if !previousSession.awaitingCurrentSnapshot {
                        overlayView.lockCommittedCover(
                            direction: Self.coverLockDirectionForCurrentPage(
                                direction: previousSession.direction,
                                kind: previousSession.kind
                            )
                        )
                    }
                    keepSlideLayersUntilPeekRestore = true
                }
            }
            activeTouchPeekCurtainImage = nil
            if let stalePending = pendingBeginAfterProtectedCommit {
                pendingBeginAfterProtectedCommit = nil
                if stalePending.seq != seq {
                    dispatchJSCancelOnly(seq: stalePending.seq)
                }
            }
            harvestPreflightRetryCount = 0
            activeSession = nil
            stopDisplayLink()
            if !keepSlideLayersUntilPeekRestore {
                overlayView.hideSlideLayers()
                setSlideTransitionActivePublished(false)
            }
        } else {
            stopDisplayLink()
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil

        let width = max(1, webView.bounds.width)
        let paper = resolvePaperStyle(themeBackground: themeBackground, webView: webView)
        let resolvedPaperRGBA = paper.rgba
        let paperLiftMax = paper.liftMax
        let isNearBlackPaper = paper.isNearBlack

        let lookupContext = matchingKnownState?.context

        let currentResolution = resolveCurrentPageSnapshot(
            forPage: page,
            context: lookupContext,
            requiredNavHidden: knownState?.liveNavHidden,
            requiredTrackingSignature: knownState?.trackingSignature,
            fallbackToCurtainImage: true,
            webView: webView
        )
        let currentMatchesExactTracking = currentResolution.isExactMatch
        let currentImage = currentResolution.image
        let currentFallbackView = currentResolution.fallbackView

        let sourceNavHidden = matchingKnownState?.liveNavHidden ?? knownState?.liveNavHidden ?? false
        let neighborResolution = resolveNeighborSnapshot(
            forPage: targetPage,
            sourceNavHidden: sourceNavHidden,
            kind: kind,
            context: lookupContext,
            requiredTrackingSignature: matchingKnownState?.trackingSignature
        )
        let neighborImage = neighborResolution.image
#if os(iOS)
        let neighborNeedsLiveRefresh = !neighborResolution.isExactMatch
#endif

#if os(iOS)
        let startX: CGFloat = {
            if let tracker, tracker.hasActiveTouch {
                return EBookSlideGeometry.adjustedDragOriginX(
                    startX: tracker.startX,
                    currentX: tracker.latestX
                )
            }
            if let endedFlick {
                return EBookSlideGeometry.adjustedDragOriginX(
                    startX: endedFlick.startX,
                    currentX: endedFlick.endX
                )
            }
            return 0
        }()
        let liveProgress: Double = {
            let sign: Double = reading == .rtl ? 1 : -1
            if let tracker, tracker.hasActiveTouch {
                let signed = sign * Double(tracker.latestX - startX) / Double(width)
                return max(0, min(1, signed * Double(direction)))
            }
            if let endedFlick {
                let signed = sign * Double(endedFlick.endX - startX) / Double(width)
                return max(0, min(1, signed * Double(direction)))
            }
            return max(0, min(1, initialProgress))
        }()
#else
        let startX: CGFloat = 0
        let liveProgress = max(0, min(1, initialProgress))
#endif

        var session = ActiveSession(
            seq: seq,
            sectionIndex: sectionIndex,
            page: page,
            targetPage: targetPage,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            startX: startX,
            width: width,
            baseProgress: 0,
            progress: liveProgress,
            isTouchDriven: touchOwned,
            cachedSettleTrackingSignature: currentMatchesExactTracking && neighborResolution.isExactMatch
                ? matchingKnownState?.trackingSignature : nil,
            commitContext: lookupContext,
            sourceNavHidden: sourceNavHidden,
            sourceImageNavHidden: currentResolution.capturedNavHidden,
            sourceImage: currentFallbackView == nil ? currentImage : nil,
            sourceImageTrackingSignature: currentMatchesExactTracking ? matchingKnownState?.trackingSignature : nil,
            destinationImage: neighborImage,
            destinationImageNavHidden: neighborResolution.capturedNavHidden
        )

        let needsOnDemandCurrent: Bool = {
#if os(macOS)
            return currentImage == nil
#else
            return false
#endif
        }()
        let needsOnDemandNeighbor: Bool = !touchOwned
            && initialProgress <= 0.01
            && kind == .sameSection
            && !neighborResolution.isExactMatch
            && EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages)

        if (needsOnDemandCurrent || needsOnDemandNeighbor),
           !harvestGate.isPeekActive,
           pendingPeekRestoreTask == nil,
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2 {
            let capturedPreSlideChrome = host?.slideChromeLabels
            session.markAwaitingCurrentSnapshot()
            activeSession = session
            scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
            pendingBeginSnapshotTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                var resolvedCurrent = currentImage
                var resolvedCurrentNavHidden = currentResolution.capturedNavHidden
                if resolvedCurrent == nil {
                    resolvedCurrentNavHidden = self.knownState?.liveNavHidden ?? sourceNavHidden
                    resolvedCurrent = await self.takeFullBoundsSnapshot(of: webView)
                    guard !Task.isCancelled,
                          self.activeSession?.seq == seq,
                          self.activeSession?.awaitingCurrentSnapshot == true else {
                        return
                    }
                    if let resolvedCurrent,
                       let ctx = lookupContext,
                       !self.pendingCurrentInvalidationAfterActiveSession {
                        let key = EBookSlideSnapshotCacheKey(
                            context: ctx,
                            pageIndex: page,
                            capturedNavHidden: resolvedCurrentNavHidden ?? sourceNavHidden,
                            trackingSignature: self.knownState?.trackingSignature ?? ""
                        )
                        _ = self.storeInRingBuffer(resolvedCurrent, for: key, in: .current)
                    }
                }
                var resolvedNeighbor = neighborImage
                var resolvedNeighborNavHidden = neighborResolution.capturedNavHidden
                var startedOnDemandPeek = false
                if needsOnDemandNeighbor,
                   let curtain = resolvedCurrent,
                   self.pendingPeekRestoreTask == nil {
                    if self.harvestGate.isHarvesting && !self.harvestGate.isPeekActive {
                        _ = self.harvestGate.cancelForInvalidation()
                        self.activeHarvestTask?.cancel()
                        self.activeHarvestTask = nil
                    }
                    if !self.harvestGate.isHarvesting,
                       !self.harvestGate.isPeekActive,
                       let peekToken = self.harvestGate.tryBeginHarvest() {
                        if self.harvestGate.markPeekEntered(for: peekToken) {
                            startedOnDemandPeek = true
                            self.overlayView.showCurtain(curtain)
                            CATransaction.flush()
                            let peekResult = await self.callAsyncJS(
                                """
                                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                                    return { ok: false };
                                }
                                return await window.reader.beginSilentSnapshotPeek({
                                    page: page,
                                    simulatedNavHidden: simulatedNavHidden
                                });
                                """,
                                arguments: [
                                    "page": targetPage,
                                    "simulatedNavHidden": sourceNavHidden,
                                ],
                                in: webView
                            ) as? [String: Any]
                            if !Task.isCancelled,
                               self.activeSession?.seq == seq,
                               self.harvestGate.isCurrent(peekToken),
                               (peekResult?["ok"] as? Bool) == true {
                                if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                                    self.recordPageReadState(
                                        pageState,
                                        forPage: targetPage,
                                        context: lookupContext,
                                        trackingSignature: self.knownState?.trackingSignature
                                    )
                                }
#if os(iOS)
                                webView.layoutIfNeeded()
#elseif os(macOS)
                                webView.layoutSubtreeIfNeeded()
#endif
                                if let snapped = await self.takeFullBoundsSnapshot(of: webView),
                                   !Task.isCancelled,
                                   self.activeSession?.seq == seq {
                                    resolvedNeighbor = snapped
                                    resolvedNeighborNavHidden = sourceNavHidden
                                    if let ctx = lookupContext {
                                        let slot: EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.Slot = direction > 0 ? .next : .prev
                                        let key = EBookSlideSnapshotCacheKey(
                                            context: ctx,
                                            pageIndex: targetPage,
                                            capturedNavHidden: sourceNavHidden,
                                            trackingSignature: self.knownState?.trackingSignature ?? ""
                                        )
                                        _ = self.storeInRingBuffer(snapped, for: key, in: slot)
                                    }
                                }
                            }
                        }
                        self.harvestGate.finishHarvest(for: peekToken)
                        if startedOnDemandPeek {
                            // Restore the live DOM asynchronously behind the opaque slide layers;
                            // dispatchJSCompletion awaits pendingPeekRestoreTask before committing.
                            self.triggerPeekRestoreIfNeeded()
                        }
                    }
                }
                guard !Task.isCancelled,
                      var currentSession = self.activeSession,
                      currentSession.seq == seq,
                      currentSession.awaitingCurrentSnapshot else {
                    return
                }
                self.pendingBeginSnapshotTask = nil
                currentSession.sourceImage = currentFallbackView == nil ? resolvedCurrent : nil
                if currentSession.sourceImage != nil {
                    currentSession.sourceImageNavHidden = resolvedCurrentNavHidden
                }
                currentSession.destinationImage = resolvedNeighbor
                currentSession.destinationImageNavHidden = resolvedNeighborNavHidden
                currentSession.markSnapshotReady()
                let deferredFinish = currentSession.pendingFinish
                let wasPreempted = currentSession.preemptRequested
                currentSession.pendingFinish = nil
                self.activeSession = currentSession
                self.overlayView.beginSlide(
                    direction: direction,
                    reading: reading,
                    kind: kind,
                    currentImage: currentFallbackView == nil ? resolvedCurrent : nil,
                    currentFallbackView: currentFallbackView,
                    neighborImage: resolvedNeighbor,
                    paperColor: resolvedPaperRGBA,
                    paperLiftMax: paperLiftMax,
                    isNearBlackPaper: isNearBlackPaper
                )
                self.applyChromeLabelsForSlide(
                    page: page,
                    targetPage: targetPage,
                    sectionIndex: sectionIndex,
                    totalPages: totalPages,
                    direction: direction,
                    hasNextSection: hasNextSection,
                    sourceNavHidden: currentSession.sourceNavHidden,
                    destinationDisplayedNavHidden: currentSession.destinationDisplayedNavHidden,
                    sourceImageNavHidden: currentSession.sourceImageNavHidden,
                    kind: kind,
                    isChainedContinuation: isChainedContinuation,
                    chromeOverride: capturedPreSlideChrome
                )
                self.setSlideTransitionActivePublished(true)
                self.overlayView.updatePose(
                    progress: currentSession.progress,
                    direction: direction,
                    reading: reading,
                    kind: kind
                )
                if let deferredFinish {
                    self.beginSettle(
                        commit: deferredFinish.commit && currentSession.kind != .rubberBand,
                        velocity: deferredFinish.velocity,
                        skipAnimationOverride: wasPreempted
                    )
                }
            }
            return
        }

        overlayView.beginSlide(
            direction: direction,
            reading: reading,
            kind: kind,
            currentImage: currentFallbackView == nil ? currentImage : nil,
            currentFallbackView: currentFallbackView,
            neighborImage: neighborImage,
            paperColor: resolvedPaperRGBA,
            paperLiftMax: paperLiftMax,
            isNearBlackPaper: isNearBlackPaper
        )
        applyChromeLabelsForSlide(
            page: page,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            hasNextSection: hasNextSection,
            sourceNavHidden: session.sourceNavHidden,
            destinationDisplayedNavHidden: session.destinationDisplayedNavHidden,
            sourceImageNavHidden: session.sourceImageNavHidden,
            kind: kind,
            isChainedContinuation: isChainedContinuation
        )
        setSlideTransitionActivePublished(true)
#if DEBUG
        Self.debugLogger.debug(
            "begin seq=\(seq) s=\(sectionIndex) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue, privacy: .public) dir=\(direction) cur=\(currentImage != nil) nbr=\(neighborImage != nil) known=\(self.knownState != nil) touchOwned=\(touchOwned) bg=\(themeBackground ?? "", privacy: .public)"
        )
#endif
        overlayView.updatePose(progress: liveProgress, direction: direction, reading: reading, kind: kind)
        activeSession = session
        Self.trace("begin seq=\(seq) p=\(page)->\(targetPage)/\(totalPages) kind=\(kind.rawValue) dir=\(direction) curHit=\(currentImage != nil) fallback=\(currentFallbackView != nil) nbrHit=\(neighborImage != nil) touch=\(touchOwned) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
#if os(iOS)
        // If this touch drag started before idle harvest captured the neighbor page:
        // - For forward same-section turns, jump the live WKWebView in ~1 frame behind the opaque
        //   outgoing sheet and reveal it underneath (0 blank-cover hold, works for rapid flicks).
        // - For backward turns (incoming sheet slides on top), capture the neighbor snapshot.
        if touchOwned,
           kind == .sameSection,
           neighborNeedsLiveRefresh,
           (currentImage != nil || currentFallbackView != nil),
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2,
           EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            if direction > 0 {
                startLiveUnderneathJump(
                    seq: seq,
                    targetPage: targetPage,
                    lookupContext: lookupContext,
                    curtainFallback: currentImage,
                    webView: webView
                )
            } else {
                startLiveTouchNeighborCapture(
                    seq: seq,
                    direction: direction,
                    targetPage: targetPage,
                    lookupContext: lookupContext,
                    curtainFallback: currentImage,
                    webView: webView
                )
            }
            holdForNeighborPaintIfCapturing(seq: seq)
        }
        if touchOwned && endedFlick == nil {
            startHighFrameRateDisplayLink()
        }

        // If a fast flick already ended in UIKit before JS's `begin` arrived over IPC,
        // compute its real velocity immediately and run the 120Hz CADisplayLink settle.
        if let endedFlick {
            tracker?.consumeEndedTouch()
            if endedFlick.cancelled {
                activeSession?.isTouchDriven = false
                beginSettle(commit: false, velocity: 0)
            } else {
                let sign: Double = reading == .rtl ? 1 : -1
                let velSamples = endedFlick.samples.map { sample in
                    EBookSlideGeometry.VelocitySample(
                        signed: sign * Double(sample.x - endedFlick.startX) / Double(width),
                        timeMs: sample.timeMs
                    )
                }
                let velocity = EBookSlideGeometry.releaseVelocity(
                    samples: velSamples,
                    releaseTimeMs: endedFlick.endTimeMs,
                    direction: direction
                )
                let commit = kind != .rubberBand
                    && EBookSlideGeometry.shouldCommitSlideDrag(
                        progress: activeSession?.progress ?? session.progress,
                        velocity: velocity
                    )
                activeSession?.isTouchDriven = false
                beginSettle(commit: commit, velocity: velocity)
            }
        } else if !session.isTouchDriven {
            scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
        }
#else
        scheduleSafetyTimeout(seq: seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds * 3)
#endif
    }

    private func handleJSUpdate(_ body: [String: Any]) {
        guard let seq = (body["seq"] as? NSNumber)?.intValue,
              let progress = (body["progress"] as? NSNumber)?.doubleValue else {
            return
        }
        let clamped = progress.isFinite ? max(0, min(1, progress)) : 0
        if var pending = pendingBeginAfterProtectedCommit, pending.seq == seq {
            if pending.pendingFinish == nil {
                pending.latestProgress = clamped
                pendingBeginAfterProtectedCommit = pending
            }
            return
        }
        guard var session = activeSession,
              !session.isTouchDriven,
              !session.isSettling,
              !session.covering,
              seq == session.seq else {
            return
        }
        if abs(session.progress - clamped) < 1e-6 { return }
        session.progress = clamped
        activeSession = session
        guard !session.awaitingCurrentSnapshot, !session.waitingForNeighborPaint else { return }
        overlayView.updatePose(
            progress: clamped,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
    }

    private func handleJSFinish(_ body: [String: Any]) {
        let force = (body["force"] as? Bool) ?? false
        guard let seq = (body["seq"] as? NSNumber)?.intValue else {
            return
        }
        let commit = (body["commit"] as? Bool) ?? false
        let velocity = (body["velocity"] as? NSNumber)?.doubleValue
        if var pending = pendingBeginAfterProtectedCommit, pending.seq == seq {
            if pending.pendingFinish == nil || force {
                pending.pendingFinish = PendingFinishRequest(commit: commit, velocity: velocity, force: force)
                pendingBeginAfterProtectedCommit = pending
            }
            return
        }
        guard var session = activeSession,
              (!session.isTouchDriven || force),
              !session.isSettling,
              !session.covering,
              seq == session.seq else {
            return
        }
        if force && session.isTouchDriven {
            session.isTouchDriven = false
            activeSession = session
        }
        if session.awaitingCurrentSnapshot {
            session.pendingFinish = PendingFinishRequest(commit: commit, velocity: velocity, force: force)
            activeSession = session
            return
        }
        beginSettle(commit: commit && session.kind != .rubberBand, velocity: velocity)
    }

    private func handleJSPreempt(_ body: [String: Any]) {
        let seq = (body["seq"] as? NSNumber)?.intValue
        if var pending = pendingBeginAfterProtectedCommit,
           let seq,
           pending.seq == seq {
            pending.preemptRequested = true
            pendingBeginAfterProtectedCommit = pending
            return
        }
        guard var session = activeSession,
              !session.displayLinkCompleted,
              !session.covering else {
            return
        }
        guard seq == nil || seq == session.seq else { return }
        if session.awaitingCurrentSnapshot {
            session.preemptRequested = true
            activeSession = session
            return
        }
        guard session.isSettling else { return }
        session.progress = session.settleEndProgress
        activeSession = session
        overlayView.updatePose(
            progress: session.settleEndProgress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        stopDisplayLink()
        finishDisplayLinkSettle()
    }

    private func cancelPendingPeekRestore(hideCurtain: Bool = true) {
        guard pendingPeekRestoreTask != nil else { return }
        pendingPeekRestoreTask?.cancel()
        pendingPeekRestoreTask = nil
        pendingPeekRestoreTaskID &+= 1
        harvestGate.markPeekRestored()
        if hideCurtain {
            overlayView.hideCurtain()
        }
    }

    private func newerSessionOwnsActivePeek(excludingSeq seq: Int) -> Bool {
        guard let current = activeSession, current.seq != seq else { return false }
        return current.ownsLiveUnderneathJump
            || (pendingTouchNeighborSnapshotTask != nil && harvestGate.isPeekActive)
    }

    private func interruptHarvestForSlide(
        showTouchPeekCurtainOnRestore: Bool = false,
        hideCurtainIfNoRestore: Bool = true,
        cancelTouchNeighborSnapshot: Bool = true
    ) {
        guard harvestGate.isHarvesting || harvestGate.isPeekActive else { return }
        let interruptedIdlePass = activeSession == nil && activeHarvestTask != nil
            && harvestGate.isHarvesting && overlayView.curtainImage != nil
        let needsRestore = harvestGate.cancelForTouchBegan()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        if cancelTouchNeighborSnapshot {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        if needsRestore {
            if showTouchPeekCurtainOnRestore,
               overlayView.curtainImage == nil,
               let touchPeekCurtain = activeTouchPeekCurtainImage {
                overlayView.showCurtain(touchPeekCurtain)
            }
            triggerPeekRestoreIfNeeded()
            if interruptedIdlePass {
                interruptedHarvestRestoreID = pendingPeekRestoreTaskID
            }
        } else if hideCurtainIfNoRestore {
            overlayView.hideCurtain()
        }
    }

    private func resolveCurrentPageSnapshot(
        forPage pageIndex: Int,
        context: EBookSlideSnapshotContext?,
        requiredNavHidden: Bool?,
        requiredTrackingSignature: String?,
        fallbackToCurtainImage: Bool,
        webView: EnhancedWKWebView
    ) -> (image: WebViewSnapshotPlatformImage?, isExactMatch: Bool, fallbackView: AnyObject?, capturedNavHidden: Bool?) {
        // The ring stores a single image per page. Keep its paint metadata
        // even when the live framebuffer is unavailable and we use a soft hit.
        let entry = context.flatMap { ringBuffer.matchingEntry(forPage: pageIndex, context: $0) }
        let isExactMatch = entry.map { entry in
            (requiredNavHidden == nil || requiredNavHidden == entry.key.capturedNavHidden)
                && (requiredTrackingSignature == nil || requiredTrackingSignature == entry.key.trackingSignature)
        } ?? false
        let currentImage = entry?.image ?? (fallbackToCurtainImage ? overlayView.curtainImage : nil)
#if os(iOS)
        // When `current` is missing (e.g., immediate swipe after settle or cross-chapter turn)
        // or its tracking signature is stale, synchronously snapshot the live composited WebView
        // framebuffer (<1ms) so the settled page never blanks out or loses live highlights.
        let fallbackView: AnyObject? = {
            guard currentImage == nil || !isExactMatch else { return nil }
            guard !harvestGate.isPeekActive,
                  pendingPeekRestoreTask == nil,
                  overlayView.isCurtainHidden,
                  webView.window != nil,
                  webView.bounds.width >= 2,
                  webView.bounds.height >= 2 else {
                return nil
            }
            return webView.snapshotView(afterScreenUpdates: false)
        }()
#else
        let fallbackView: AnyObject? = nil
#endif
        return (currentImage, isExactMatch, fallbackView,
                fallbackView == nil ? entry?.key.capturedNavHidden : requiredNavHidden)
    }

    internal func resolveNeighborSnapshot(
        forPage targetPage: Int,
        sourceNavHidden: Bool,
        kind: EBookSlideKind,
        context: EBookSlideSnapshotContext?,
        requiredTrackingSignature: String?
    ) -> (image: WebViewSnapshotPlatformImage?, capturedNavHidden: Bool?, matchesTracking: Bool, isExactMatch: Bool) {
        guard kind == .sameSection, let context,
              let entry = ringBuffer.matchingEntry(forPage: targetPage, context: context) else {
            return (nil, nil, false, false)
        }
        let current = requiredTrackingSignature.map { $0 == entry.key.trackingSignature } ?? true
        let captured = entry.key.capturedNavHidden
        return (entry.image, captured, current, captured == sourceNavHidden && current)
    }

#if os(iOS)
    private static func isNoActivePeekFailure(_ result: [String: Any]?) -> Bool {
        guard let result else { return true }
        switch result["reason"] as? String {
        case "unavailable",
             "navigationInFlight",
             "noDocument",
             "unsettledMetrics",
             "outOfBounds",
             "peekFailed",
             "aborted":
            return true
        default:
            return false
        }
    }

    // A fallback can have the wrong navigation style or stale learning
    // highlights. Keep it covered until the requested refresh finishes.
    // A cache miss has no stale image and can continue animating immediately.
    private func holdForNeighborPaintIfCapturing(seq: Int) {
        guard var session = activeSession, session.seq == seq,
              session.destinationImage != nil, pendingTouchNeighborSnapshotTask != nil else { return }
        session.waitingForNeighborPaint = true
        activeSession = session
        overlayView.updatePose(progress: 0, direction: session.direction, reading: session.reading, kind: session.kind)
    }

    private func finishNeighborPaintCapture(seq: Int) {
        guard var session = activeSession, session.seq == seq, session.waitingForNeighborPaint else { return }
        session.waitingForNeighborPaint = false
        let finish = session.pendingFinish
        session.pendingFinish = nil
        if finish != nil { session.progress = 0 }
        activeSession = session
        if let finish {
            safetyTimeoutTask?.cancel()
            safetyTimeoutTask = nil
            beginSettle(commit: finish.commit, velocity: finish.velocity)
        } else {
            overlayView.updatePose(progress: session.progress, direction: session.direction,
                                   reading: session.reading, kind: session.kind)
        }
    }

    private func installNeighborImage(
        _ image: WebViewSnapshotPlatformImage,
        capturedNavHidden: Bool,
        seq: Int
    ) {
        guard var session = activeSession, session.seq == seq else { return }
        let previousPaint = session.destinationDisplayedNavHidden
        session.destinationImage = image
        session.destinationImageNavHidden = capturedNavHidden
        activeSession = session
        overlayView.updateNeighborImage(image, direction: session.direction)
        if previousPaint != session.destinationDisplayedNavHidden {
            updateNeighborMarkReadLabelIfNeeded(forSession: session)
        }
    }

    private func startLiveUnderneathJump(
        seq: Int,
        targetPage: Int,
        lookupContext: EBookSlideSnapshotContext?,
        curtainFallback: WebViewSnapshotPlatformImage?,
        webView: EnhancedWKWebView
    ) {
        guard let session = activeSession, session.seq == seq else { return }
        let sourceNavHidden = session.sourceNavHidden
        cancelPendingPeekRestore(hideCurtain: true)
        if harvestGate.isHarvesting || harvestGate.isPeekActive {
            _ = harvestGate.cancelForInvalidation()
            activeHarvestTask?.cancel()
            activeHarvestTask = nil
            harvestGate.markPeekRestored()
            overlayView.hideCurtain()
        }
        guard let token = harvestGate.tryBeginHarvest(),
              harvestGate.markPeekEntered(for: token) else {
            return
        }
        if var currentSession = activeSession, currentSession.seq == seq {
            currentSession.didStartLiveUnderneathJump = true
            activeSession = currentSession
        }
        activeTouchPeekCurtainImage = curtainFallback
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTaskID &+= 1
        let taskID = pendingTouchNeighborSnapshotTaskID
        pendingTouchNeighborSnapshotTask = Task { @MainActor [weak self, weak webView] in
            var jumpSucceeded = false
            var jsDidNotEnterPeek = false
            defer {
                if let self {
                    defer {
                        if self.pendingTouchNeighborSnapshotTaskID == taskID {
                            self.pendingTouchNeighborSnapshotTask = nil
                            if !Task.isCancelled { self.finishNeighborPaintCapture(seq: seq) }
                        }
                    }
                    let ownsGate = self.harvestGate.isCurrent(token)
                    self.harvestGate.finishHarvest(for: token)
                    let sessionStillOwnsJump = self.activeSession?.seq == seq
                        && !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false)
                    if jsDidNotEnterPeek {
                        if var currentSession = self.activeSession, currentSession.seq == seq {
                            currentSession.didStartLiveUnderneathJump = false
                            self.activeSession = currentSession
                        }
                        if ownsGate && self.harvestGate.isPeekActive {
                            self.harvestGate.markPeekRestored()
                        }
                    } else if ownsGate && !jumpSucceeded && !sessionStillOwnsJump && self.harvestGate.isPeekActive {
                        self.triggerPeekRestoreIfNeeded()
                    }
                }
            }
            guard let self, let webView,
                  !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  self.activeSession?.jsCommitDispatched != true,
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                jsDidNotEnterPeek = true
                return
            }
            let jumpStart = CACurrentMediaTime()
            let maxNavigationInFlightAttempts = 12
            var jumpResult: [String: Any]?
            var attempts = 0
            while attempts < maxNavigationInFlightAttempts {
                attempts += 1
                guard !Task.isCancelled,
                      self.activeSession?.seq == seq,
                      self.activeSession?.jsCommitDispatched != true,
                      !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                    jsDidNotEnterPeek = true
                    return
                }
                jumpResult = await self.callAsyncJS(
                    """
                    if (typeof window.reader?.beginLiveSlideMissJump !== 'function') {
                        return { ok: false, reason: 'unavailable' };
                    }
                    return await window.reader.beginLiveSlideMissJump({
                        seq: seq,
                        page: page,
                        simulatedNavHidden: simulatedNavHidden
                    });
                    """,
                    arguments: [
                        "seq": seq,
                        "page": targetPage,
                        "simulatedNavHidden": sourceNavHidden,
                    ],
                    in: webView
                ) as? [String: Any]
                if (jumpResult?["ok"] as? Bool) == true {
                    // JS owns the jump even if the task was cancelled during the bridge call.
                    jumpSucceeded = true
                    break
                }
                guard (jumpResult?["reason"] as? String) == "navigationInFlight",
                      attempts < maxNavigationInFlightAttempts else {
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let jumpMs = Int((CACurrentMediaTime() - jumpStart) * 1000.0)
            let ok = (jumpResult?["ok"] as? Bool) == true
            if !ok, Self.isNoActivePeekFailure(jumpResult) {
                jsDidNotEnterPeek = true
            }
            guard !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false),
                  ok else {
                if !ok,
                   !Task.isCancelled,
                   self.activeSession?.seq == seq,
                   self.activeSession?.isLiveUnderneathRevealed != true,
                   self.activeSession?.destinationImage == nil,
                   let ctx = lookupContext,
                   let fallback = self.ringBuffer.matchingEntry(
                       forPage: targetPage,
                       context: ctx,
                       requiredNavHidden: sourceNavHidden
                   ) ?? self.ringBuffer.matchingEntry(forPage: targetPage, context: ctx) {
                    self.installNeighborImage(fallback.image, capturedNavHidden: fallback.key.capturedNavHidden, seq: seq)
                }
                Self.trace("liveJump ABORT seq=\(seq) p=\(targetPage) ms=\(jumpMs) attempts=\(attempts) reason=\(jumpResult?["reason"] ?? "-") ok=\(jumpResult?["ok"] ?? false)")
                return
            }
            // WebKit may finish the jump after the native cover has locked.
            // Keep the successful peek for commit, but never uncover a turn
            // that already dispatched its relocation.
            guard let owner = self.activeSession, !owner.covering, !owner.jsCommitDispatched else { return }
            let pageState = PageReadState(peek: jumpResult, undoSequence: self.pageUndoSequence)
            if let pageState {
                self.recordPageReadState(
                    pageState,
                    forPage: targetPage,
                    context: lookupContext,
                    trackingSignature: self.knownState?.trackingSignature
                )
            }
            if var currentSession = self.activeSession, currentSession.seq == seq {
                let previousPaint = currentSession.destinationDisplayedNavHidden
                currentSession.isLiveUnderneathRevealed = true
                self.activeSession = currentSession
                if pageState != nil || previousPaint != currentSession.destinationDisplayedNavHidden {
                    self.updateNeighborMarkReadLabelIfNeeded(state: pageState, forSession: currentSession)
                }
            }
            self.overlayView.revealLiveWebViewUnderneath(direction: 1)
            Self.trace("liveJump OK seq=\(seq) p=\(targetPage) ms=\(jumpMs) attempts=\(attempts) canSkip=\(jumpResult?["traceCanSkip"] ?? "-") domMs=\(jumpResult?["traceDomMs"] ?? "-") rafMs=\(jumpResult?["traceRafMs"] ?? "-")")
        }
    }

    private func startLiveTouchNeighborCapture(
        seq: Int,
        direction: Int,
        targetPage: Int,
        lookupContext: EBookSlideSnapshotContext?,
        curtainFallback: WebViewSnapshotPlatformImage?,
        webView: EnhancedWKWebView
    ) {
        guard let session = activeSession, session.seq == seq else { return }
        let sourceNavHidden = session.sourceNavHidden
        let restoreToAwait = pendingPeekRestoreTask
        let immediatePeekToken: UInt64?
        let preemptedActivePeekImmediately: Bool
        if restoreToAwait == nil {
            preemptedActivePeekImmediately = harvestGate.isPeekActive
            if harvestGate.isHarvesting || harvestGate.isPeekActive {
                _ = harvestGate.cancelForInvalidation()
                activeHarvestTask?.cancel()
                activeHarvestTask = nil
                harvestGate.markPeekRestored()
                overlayView.hideCurtain()
            }
            guard let token = harvestGate.tryBeginHarvest() else { return }
            guard harvestGate.markPeekEntered(for: token) else {
                harvestGate.finishHarvest(for: token)
                return
            }
            immediatePeekToken = token
            activeTouchPeekCurtainImage = curtainFallback
        } else {
            immediatePeekToken = nil
            preemptedActivePeekImmediately = false
        }
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTaskID &+= 1
        let taskID = pendingTouchNeighborSnapshotTaskID
        pendingTouchNeighborSnapshotTask = Task { @MainActor [weak self, weak webView] in
            var acquiredToken = immediatePeekToken
            var liveCapSucceeded = false
            var jsDidNotEnterPeek = false
            var jsHasOpenPeekFromPreemption = preemptedActivePeekImmediately
            defer {
                if let self {
                    if !liveCapSucceeded {
                        Self.trace("liveCap ABORT seq=\(seq) p=\(targetPage) cancelled=\(Task.isCancelled) settling=\(self.activeSession?.isSettling == true) dispatched=\(self.activeSession?.jsCommitDispatched == true)")
                    }
                    defer {
                        if self.pendingTouchNeighborSnapshotTaskID == taskID {
                            self.pendingTouchNeighborSnapshotTask = nil
                            if !Task.isCancelled { self.finishNeighborPaintCapture(seq: seq) }
                        }
                    }
                    if let peekToken = acquiredToken {
                        let ownsGate = self.harvestGate.isCurrent(peekToken)
                        self.harvestGate.finishHarvest(for: peekToken)
                        let committingThisSession = self.activeSession?.seq == seq
                            && self.activeSession?.shouldCommit == true
                            && self.activeSession?.jsCommitDispatched == true
                        if ownsGate && self.harvestGate.isPeekActive {
                            if jsDidNotEnterPeek {
                                self.harvestGate.markPeekRestored()
                            } else if !committingThisSession {
                                self.triggerPeekRestoreIfNeeded()
                            }
                        }
                    }
                }
            }
            if let restoreToAwait {
                await restoreToAwait.value
            }
            guard let self, let webView,
                  !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  (self.activeSession?.jsCommitDispatched != true || (direction < 0 && self.activeSession?.shouldCommit == true)),
                  !(self.activeSession?.isSettling == true && self.activeSession?.shouldCommit == false) else {
                if !jsHasOpenPeekFromPreemption {
                    jsDidNotEnterPeek = true
                }
                return
            }
            if acquiredToken == nil {
                if self.harvestGate.isPeekActive {
                    jsHasOpenPeekFromPreemption = true
                }
                if self.harvestGate.isHarvesting || self.harvestGate.isPeekActive {
                    _ = self.harvestGate.cancelForInvalidation()
                    self.activeHarvestTask?.cancel()
                    self.activeHarvestTask = nil
                    self.harvestGate.markPeekRestored()
                    self.overlayView.hideCurtain()
                }
                guard let token = self.harvestGate.tryBeginHarvest() else { return }
                guard self.harvestGate.markPeekEntered(for: token) else {
                    self.harvestGate.finishHarvest(for: token)
                    return
                }
                acquiredToken = token
                self.activeTouchPeekCurtainImage = curtainFallback
            }
            guard let peekToken = acquiredToken else { return }
            let liveCapStartedAt = CACurrentMediaTime()
            let peekResult = await self.callAsyncJS(
                """
                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                    return { ok: false };
                }
                return await window.reader.beginSilentSnapshotPeek({
                    page: page,
                    simulatedNavHidden: simulatedNavHidden,
                    allowDuringCovering: true
                });
                """,
                arguments: [
                    "page": targetPage,
                    "simulatedNavHidden": sourceNavHidden,
                ],
                in: webView
            ) as? [String: Any]
            let ok = (peekResult?["ok"] as? Bool) == true
            if !ok, !jsHasOpenPeekFromPreemption, Self.isNoActivePeekFailure(peekResult) {
                jsDidNotEnterPeek = true
            }
            let allowPostPeekCommitHandoff = direction < 0
                && self.activeSession?.shouldCommit == true
            guard !Task.isCancelled,
                  self.activeSession?.seq == seq,
                  (self.activeSession?.jsCommitDispatched != true || allowPostPeekCommitHandoff),
                  self.harvestGate.isCurrent(peekToken),
                  ok else {
                return
            }
            if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                self.recordPageReadState(
                    pageState,
                    forPage: targetPage,
                    context: lookupContext,
                    trackingSignature: self.knownState?.trackingSignature
                )
                if let currentSession = self.activeSession, currentSession.seq == seq {
                    self.updateNeighborMarkReadLabelIfNeeded(state: pageState, forSession: currentSession)
                }
            }
            webView.layoutIfNeeded()
            let liveCapSnapStartedAt = CACurrentMediaTime()
            if let snapped = await self.takeFullBoundsSnapshot(of: webView, prepareForDisplay: false),
               !Task.isCancelled,
               self.activeSession?.seq == seq {
                liveCapSucceeded = true
                let peekMs = Int((liveCapSnapStartedAt - liveCapStartedAt) * 1000.0)
                let snapMs = Int((CACurrentMediaTime() - liveCapSnapStartedAt) * 1000.0)
                Self.trace("liveCap OK seq=\(seq) p=\(targetPage) peekMs=\(peekMs) snapMs=\(snapMs)")
                if let ctx = lookupContext {
                    let key = EBookSlideSnapshotCacheKey(
                        context: ctx,
                        pageIndex: targetPage,
                        capturedNavHidden: sourceNavHidden,
                        trackingSignature: self.knownState?.trackingSignature ?? ""
                    )
                    if let entryID = self.storeInRingBuffer(snapped, for: key, anchorPage: self.activeSession?.page) {
                        self.scheduleBackgroundDisplayPreparation(for: snapped, key: key, entryID: entryID)
                    }
                }
                self.installNeighborImage(snapped, capturedNavHidden: sourceNavHidden, seq: seq)
            }
        }
    }

    @discardableResult
    private func preemptCommittingSettleIfPossible() -> Bool {
        guard var session = activeSession,
              (session.isSettling && session.shouldCommit) || session.awaitingCommittedPaint,
              !session.covering else {
            return false
        }
        if session.awaitingCommittedPaint {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            session.waitingForNeighborPaint = false
            session.pendingFinish = nil
            session.enterSettling(shouldCommit: true)
            session.settleEndProgress = 1.0
        }
        session.progress = session.settleEndProgress
        activeSession = session
        overlayView.updatePose(
            progress: session.settleEndProgress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        stopDisplayLink()
        finishDisplayLinkSettle()
        return true
    }

    private func fireClearJSDeferredSwipe(
        in webView: EnhancedWKWebView,
        maxTouchStartEpochMs: Double,
        suppressActivePointer: Bool = true,
        mergeWithPending: Bool = true
    ) {
        let effectiveEpoch: Double
        let effectiveSuppress: Bool
        if mergeWithPending, let pending = pendingClearJSDeferredSwipe {
            effectiveEpoch = max(pending.maxTouchStartEpochMs, maxTouchStartEpochMs)
            effectiveSuppress = pending.suppressActivePointer || suppressActivePointer
        } else {
            effectiveEpoch = maxTouchStartEpochMs
            effectiveSuppress = suppressActivePointer
        }
        clearJSDeferredSwipeTask?.cancel()
        clearJSDeferredSwipeTask = nil
        pendingClearJSDeferredSwipe = nil
        guard host?.isWebViewUnloaded == false else { return }
        let pending = PendingClearJSDeferredSwipe(
            maxTouchStartEpochMs: effectiveEpoch,
            suppressActivePointer: effectiveSuppress
        )
        pendingClearJSDeferredSwipe = pending
        clearJSDeferredSwipeTask = Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, !Task.isCancelled, self.host?.isWebViewUnloaded == false else { return }
            self.pendingClearJSDeferredSwipe = nil
            _ = await self.callAsyncJS(
                """
                if (typeof window.reader?.view?.renderer?.clearDeferredSlideSwipe === 'function') {
                    window.reader.view.renderer.clearDeferredSlideSwipe({ suppressActivePointer, maxTouchStartEpochMs });
                }
                return null;
                """,
                arguments: [
                    "maxTouchStartEpochMs": effectiveEpoch,
                    "suppressActivePointer": effectiveSuppress,
                ],
                in: webView
            )
        }
    }

    private func handleTouchesBegan() {
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = (knownState?.enabled != true)
        if let pending = pendingClearJSDeferredSwipe, pending.suppressActivePointer {
            // Downgrade any unsent clear for a previous touch so it still clears JS's stale
            // deferred flick (bounded by maxTouchStartEpochMs) without suppressing this new touch.
            if let webView = host?.webView {
                fireClearJSDeferredSwipe(
                    in: webView,
                    maxTouchStartEpochMs: pending.maxTouchStartEpochMs,
                    suppressActivePointer: false,
                    mergeWithPending: false
                )
            } else {
                clearJSDeferredSwipeTask?.cancel()
                clearJSDeferredSwipeTask = nil
                pendingClearJSDeferredSwipe = nil
            }
        }
        cancelIdleHarvest()
        if harvestGate.isHarvesting || harvestGate.isPeekActive || activeSession != nil {
            Self.trace("touchesBegan harv=\(harvestGate.isHarvesting) peek=\(harvestGate.isPeekActive) settling=\(activeSession?.isSettling == true) covering=\(activeSession?.covering == true) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        }
        if let session = activeSession,
           session.isSettling,
           !session.covering,
           !session.shouldCommit,
           !session.jsCommitDispatched {
            cancelOrRestoreSessionForInterruption(session)
        }
        if activeSession?.ownsLiveUnderneathJump != true && activeSession?.awaitingCommittedPaint != true {
            interruptHarvestForSlide()
        }
    }

    private func handleTouchTarget(_ body: [String: Any], webView: EnhancedWKWebView) {
        guard let host, host.webView === webView, !host.isWebViewUnloaded,
              let tracker = touchTracker,
              let startEpochMs = (body["startEpochMs"] as? NSNumber)?.doubleValue,
              let x = (body["x"] as? NSNumber)?.doubleValue,
              let y = (body["y"] as? NSNumber)?.doubleValue,
              let allowLeft = body["allowLeft"] as? Bool,
              let allowRight = body["allowRight"] as? Bool else { return }
        if tracker.hasActiveTouch,
           tracker.updateTouchTarget(startEpochMs: startEpochMs, x: x, y: y, allowLeft: allowLeft, allowRight: allowRight) {
            guard tracker.eligibleTouchStartEpochMs(for: tracker.latestX - tracker.startX) != nil,
                  abs(tracker.latestX - tracker.startX) >= EBookSlideGeometry.horizontalDragClaimThreshold else { return }
            // UIKit may have delivered the first movement before the DOM target report.
            handleTouchMoved(x: tracker.latestX)
            return
        }
        guard let ended = tracker.matchEndedTouchTarget(
            startEpochMs: startEpochMs,
            x: x,
            y: y,
            allowLeft: allowLeft,
            allowRight: allowRight
        ) else { return }
        let dx = ended.endX - ended.startX
        let landed = preemptLandedChapterForSwipe(dx: dx, matchedEndedTouch: true)
        if tryStartNativeChainedSlide(
            dx: dx,
            currentX: ended.endX,
            isInitialFlick: true,
            flickTimeMs: ended.endTimeMs,
            endedTouch: ended,
            endedTouchStartEpochMs: startEpochMs
        ) { return }
        // A preceding flick may follow a confirmed chapter landing while the
        // next finger is down, but must never replay into an unrelated idle page.
        guard !tracker.hasActiveTouch || landed else { return }
        tryStartNativeIdleSlide(
            dx: dx,
            currentX: ended.endX,
            isInitialFlick: true,
            flickTimeMs: ended.endTimeMs,
            endedTouch: ended,
            endedTouchStartEpochMs: startEpochMs
        )
    }

    private func canClaimNativeSlideTouch(isReplayingEndedTouch: Bool) -> Bool {
        // matchEndedTouchTarget already checked the ended contact's own
        // horizontal claim. The live tracker may now describe another finger.
        if isReplayingEndedTouch {
            guard !lastEndedTouchBeganWhileSlideDisabled else { return false }
        } else {
            guard !currentTouchBeganWhileSlideDisabled,
                  touchTracker?.touchRejectedAsVerticalOrDelayed != true else { return false }
        }
        guard let host, !host.isWebViewUnloaded, !host.hasSnapshotOverlay,
              !host.isWebTextSelectionActiveForSlide, !host.isNativeLookupPresentedForSlide else { return false }
        return host.webView.scrollView.zoomScale <= 1.01
    }

    internal func canStartNativeChainedSlideNow(isReplayingEndedTouch: Bool = false) -> Bool {
        guard !pendingPurgeAfterActiveSession,
              let session = activeSession,
              !session.jsCommitRejected,
              session.kind == .sameSection,
              (session.isSettling && session.shouldCommit) || session.covering || session.awaitingCommittedPaint else { return false }
        if session.commitOverlappedSettle && session.jsCommitCompleted {
            guard knownState?.context.sectionIndex == session.sectionIndex,
                  knownState?.pageIndex == session.targetPage else { return false }
        }
        return canClaimNativeSlideTouch(isReplayingEndedTouch: isReplayingEndedTouch)
    }

    @discardableResult
    private func tryStartNativeChainedSlide(
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double = 0,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot? = nil,
        endedTouchStartEpochMs: Double? = nil
    ) -> Bool {
        guard canStartNativeChainedSlideNow(isReplayingEndedTouch: endedTouch != nil),
              let host, let outgoingSession = activeSession,
              let tracker = touchTracker,
              let touchStartEpochMs = endedTouchStartEpochMs ?? tracker.eligibleTouchStartEpochMs(for: dx) else {
            return false
        }
        let webView = host.webView
        let width = max(1, webView.bounds.width)
        let basePage = outgoingSession.targetPage
        let sectionIndex = outgoingSession.sectionIndex
        let totalPages = outgoingSession.totalPages
        let reading = outgoingSession.reading
        let matchingKnownState: KnownState? = {
            guard let state = knownState,
                  state.context.sectionIndex == sectionIndex,
                  state.context.totalPages == totalPages else {
                return nil
            }
            return state
        }()
        let context = outgoingSession.commitContext ?? matchingKnownState?.context
        let hasPrevSection = outgoingSession.hasPrevSection
        let hasNextSection = outgoingSession.hasNextSection
        let themeBackground = matchingKnownState?.themeBackground ?? knownState?.themeBackground

        let sign: Double = reading == .rtl ? 1 : -1
        let signedDelta = sign * Double(dx)
        let direction = signedDelta < 0 ? -1 : 1
        let targetPage = basePage + direction
        let kind: EBookSlideKind
        if EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            kind = .sameSection
        } else if targetPage < 1 {
            kind = hasPrevSection ? .crossChapter : .rubberBand
        } else {
            // Do not optimistically chain past the end of the book; let the endcap handoff run cleanly.
            guard hasNextSection else { return false }
            kind = .crossChapter
        }

        if restoringInterruptedHarvest, kind != .sameSection {
            return false
        }

        // Prefer rendered content for the outgoing destination page.
        let outgoingNavHidden = outgoingSession.destinationNavHidden
        let cachedOutgoingImage = context.flatMap {
            ringBuffer.matchingEntry(
                forPage: basePage,
                context: $0,
                requiredNavHidden: outgoingNavHidden,
                requiredTrackingSignature: matchingKnownState?.trackingSignature
            )?.image
        }
        let outgoingFallbackView: AnyObject? = {
            guard cachedOutgoingImage == nil else { return nil }
            // Cancelling a chained drag can leave its frozen source as the locked cover.
            // The WebView may still be committing underneath, so reuse the displayed snapshot.
            if outgoingSession.isNativeChained, outgoingSession.covering,
               outgoingSession.page == outgoingSession.targetPage,
               let coverContext = outgoingSession.commitContext,
               matchingKnownState?.context == coverContext,
               let overlay = overlayView as? SlideTransitionOverlayView,
               let snapshot = overlay.fallbackSnapshotForLockedCover(direction: outgoingSession.direction) {
                return snapshot
            }
            guard !restoringInterruptedHarvest, outgoingSession.page != outgoingSession.targetPage,
                  outgoingSession.isLiveUnderneathRevealed,
                  webView.window != nil,
                  webView.bounds.width >= 2,
                  webView.bounds.height >= 2 else {
                return nil
            }
            return webView.snapshotView(afterScreenUpdates: false)
        }()
        let fallbackEntry = context.flatMap {
            ringBuffer.matchingEntry(forPage: basePage, context: $0)
        }
        let candidateCurrentImage = cachedOutgoingImage ?? (outgoingFallbackView == nil
            ? outgoingSession.destinationImage ?? fallbackEntry?.image : nil)
        let sourceImageNavHidden: Bool? = {
            if cachedOutgoingImage != nil { return outgoingNavHidden }
            if outgoingFallbackView != nil || outgoingSession.destinationImage != nil {
                return outgoingSession.destinationDisplayedNavHidden
            }
            return fallbackEntry?.key.capturedNavHidden
        }()
        // Only refuse chaining without a source image when chapter context is unknown/mismatched
        // (avoid borrowing stale cross-chapter snapshots). Within the same confirmed chapter,
        // allow rapid multi-page chaining (including into an adjacent chapter) off a paper-backed
        // miss card so consecutive flicks stay responsive.
        let allowsSameChapterPaperChain = (kind == .sameSection || kind == .crossChapter)
            && matchingKnownState != nil
            && matchingKnownState?.context == context
            && outgoingSession.destinationImage == nil
        guard candidateCurrentImage != nil || outgoingFallbackView != nil || allowsSameChapterPaperChain else {
            Self.trace("chainedBegin REJECTED_NO_CUR p=\(basePage)->\(targetPage) kind=\(kind.rawValue) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
            return false
        }
        let resolvedCurrentImage = candidateCurrentImage
        // The old source may already have fallen out of the ring. It is
        // usable on reversal only if it has the current page's highlight paint.
        let reversalNeighborFallback: WebViewSnapshotPlatformImage? = {
            guard targetPage == outgoingSession.page,
                  let state = matchingKnownState, state.context == outgoingSession.commitContext,
                  (outgoingSession.sourceImageNavHidden ?? outgoingSession.sourceNavHidden) == outgoingNavHidden,
                  outgoingSession.sourceImageTrackingSignature == state.trackingSignature else { return nil }
            return outgoingSession.sourceImage
        }()

        // When chaining same-section native turns before the outgoing turn has dispatched
        // its JS commit (and without an active live-underneath jump), defer the throwaway
        // intermediate commit so WebKit's main thread stays idle for rapid multi-swipe bursts.
        // If this new turn is later cancelled, `rollbackCancelledChainedSession` commits `basePage`.
        let deferIntermediateNativeCommit = outgoingSession.isNativeChained
            && outgoingSession.kind == .sameSection
            && kind == .sameSection
            && !outgoingSession.ownsLiveUnderneathJump
            && !outgoingSession.jsCommitDispatched
            && ((outgoingSession.isSettling && outgoingSession.shouldCommit) || outgoingSession.awaitingCommittedPaint)
        var recordedOutgoingDirection = outgoingSession.travelDirectionRecorded
        if !deferIntermediateNativeCommit,
           ((outgoingSession.isSettling && outgoingSession.shouldCommit) || outgoingSession.awaitingCommittedPaint),
           !outgoingSession.jsCommitDispatched {
            if preemptCommittingSettleIfPossible() {
                recordedOutgoingDirection = activeSession?.travelDirectionRecorded ?? true
            }
        }
        // Drop any unstarted intermediate same-section chained commit queued behind an in-flight
        // commit; this newer same-section turn will either supersede it on commit or restore
        // `basePage` via `rollbackCancelledChainedSession` on cancel.
        let droppedPendingSameSectionCommit = kind == .sameSection
            && !outgoingSession.ownsLiveUnderneathJump
            && pendingChainedCommit?.kind == .sameSection
            && pendingChainedCommit?.sectionIndex == sectionIndex
        if droppedPendingSameSectionCommit {
            pendingChainedCommit = nil
        }
        let carryDeferredIntermediateCommit = deferIntermediateNativeCommit
            || droppedPendingSameSectionCommit
            || (outgoingSession.hasDeferredIntermediateCommit && kind == .sameSection)
        if !recordedOutgoingDirection {
            recordTravelDirection(outgoingSession.direction)
        }
        if let ctx = context {
            promoteRingBufferToPage(
                basePage,
                context: ctx,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak
            )
            prepareNearWindowEntriesForDisplay(around: basePage, context: ctx)
        }

        // Finish the outgoing page's paint under the next card. A cancelled
        // follow-up must not replay its predecessor's chrome animation.
        revealPendingHighlights(animate: false)
        // Fence JS deferred swipe / queued flick and any stale pending JS begin so this gesture
        // cannot trigger a duplicate turn after native already owns it.
        lastConsumedNativeTouchStartEpochMs = max(lastConsumedNativeTouchStartEpochMs, touchStartEpochMs)
        fireClearJSDeferredSwipe(
            in: webView,
            maxTouchStartEpochMs: touchStartEpochMs,
            suppressActivePointer: !tracker.hasActiveTouch || endedTouch == nil
        )
        if outgoingSession.jsCommitCompleted,
           inFlightJSCommitTask == nil,
           pendingChainedCommit == nil {
            endActiveSession(hideOverlay: false)
        }
        if let stalePending = pendingBeginAfterProtectedCommit {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: stalePending.seq)
        }
        host.cancelNativeLookupForSlidePageTurn()
        cancelIdleHarvest()
        if harvestGate.isPeekActive && pendingPeekRestoreTask == nil {
            if outgoingSession.isLiveUnderneathRevealed
                || (outgoingSession.ownsLiveUnderneathJump && inFlightJSCommitTask != nil) {
                // Outgoing session already jumped (or queued a commit that will finalize any live
                // jump) to `basePage`; do not restore it backward while chaining forward.
                activeHarvestTask?.cancel()
                activeHarvestTask = nil
            } else {
                interruptHarvestForSlide(
                    showTouchPeekCurtainOnRestore: true,
                    hideCurtainIfNoRestore: false,
                    cancelTouchNeighborSnapshot: false
                )
            }
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        if pendingPeekRestoreTask == nil {
            activeTouchPeekCurtainImage = nil
        }
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        stopDisplayLink()

        startNativeOwnedSlide(
            tracePrefix: "chainedBegin",
            extraTraceFields: " inFlight=\(inFlightJSCommitTask != nil)",
            webView: webView,
            tracker: tracker,
            width: width,
            basePage: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            context: context,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            sourceNavHidden: outgoingNavHidden,
            trackingSignature: matchingKnownState?.trackingSignature,
            themeBackground: themeBackground,
            currentImage: resolvedCurrentImage,
            currentFallbackView: outgoingFallbackView,
            sourceImageNavHidden: sourceImageNavHidden,
            sourceMatchesExactCache: cachedOutgoingImage != nil,
            neighborFallbackImage: reversalNeighborFallback,
            isChainedContinuation: true,
            outgoingWasNativeChained: outgoingSession.isNativeChained,
            hasDeferredIntermediateCommit: carryDeferredIntermediateCommit,
            dx: dx,
            currentX: currentX,
            isInitialFlick: isInitialFlick,
            flickTimeMs: flickTimeMs,
            endedTouch: endedTouch
        )
        return true
    }

    private func startNativeOwnedSlide(
        tracePrefix: String,
        extraTraceFields: String = "",
        webView: EnhancedWKWebView,
        tracker: PassiveSlideTouchTrackerGestureRecognizer,
        width: CGFloat,
        basePage: Int,
        targetPage: Int,
        sectionIndex: Int,
        totalPages: Int,
        direction: Int,
        reading: EBookSlideReadingDirection,
        kind: EBookSlideKind,
        context: EBookSlideSnapshotContext?,
        hasPrevSection: Bool,
        hasNextSection: Bool,
        sourceNavHidden: Bool,
        trackingSignature: String?,
        themeBackground: String?,
        currentImage: WebViewSnapshotPlatformImage?,
        currentFallbackView: AnyObject?,
        sourceImageNavHidden: Bool?,
        sourceMatchesExactCache: Bool,
        neighborFallbackImage: WebViewSnapshotPlatformImage? = nil,
        isChainedContinuation: Bool,
        outgoingWasNativeChained: Bool = false,
        hasDeferredIntermediateCommit: Bool = false,
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot?
    ) {
        let seq = nextNativeChainedSeq
        nextNativeChainedSeq -= 1
        if endedTouch == nil {
            currentTouchOwnedByNativeChain = true
        } else {
            lastNativeChainedTouchEndUptime = CACurrentMediaTime()
            lastNativeChainedTouchEndSectionIndex = sectionIndex
        }

        let sign: Double = reading == .rtl ? 1 : -1
        let paper = resolvePaperStyle(themeBackground: themeBackground, webView: webView)
        let neighborResolution = resolveNeighborSnapshot(
            forPage: targetPage,
            sourceNavHidden: sourceNavHidden,
            kind: kind,
            context: context,
            requiredTrackingSignature: trackingSignature
        )
        let neighborImage = neighborFallbackImage ?? neighborResolution.image
        // Chaining mid-drag can use the cached paint directly, just as a flick
        // does. A stale tracking signature still requires a fresh capture.
        let canReuseChainedPaint = isChainedContinuation && outgoingWasNativeChained
            && trackingSignature != nil && neighborResolution.matchesTracking
        let neighborNeedsLiveRefresh = neighborFallbackImage == nil
            && !neighborResolution.isExactMatch && !canReuseChainedPaint

        let rawStartX = endedTouch?.startX ?? tracker.startX
        let startX = EBookSlideGeometry.adjustedDragOriginX(
            startX: rawStartX,
            currentX: currentX
        )
        let signed = sign * Double(currentX - startX) / Double(width)
        let liveProgress = max(0, min(1, signed * Double(direction)))

        let session = ActiveSession(
            seq: seq,
            sectionIndex: sectionIndex,
            page: basePage,
            targetPage: targetPage,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            startX: startX,
            width: width,
            baseProgress: 0,
            progress: liveProgress,
            isTouchDriven: !isInitialFlick,
            cachedSettleTrackingSignature: sourceMatchesExactCache && !neighborNeedsLiveRefresh
                ? trackingSignature : nil,
            commitContext: context,
            isNativeChained: true,
            hasDeferredIntermediateCommit: hasDeferredIntermediateCommit,
            sourceNavHidden: sourceNavHidden,
            sourceImageNavHidden: sourceImageNavHidden,
            sourceImage: currentFallbackView == nil ? currentImage : nil,
            sourceImageTrackingSignature: sourceMatchesExactCache ? trackingSignature : nil,
            destinationImage: neighborImage,
            destinationImageNavHidden: neighborFallbackImage == nil ? neighborResolution.capturedNavHidden : sourceNavHidden
        )

        overlayView.beginSlide(
            direction: direction,
            reading: reading,
            kind: kind,
            currentImage: currentFallbackView == nil ? currentImage : nil,
            currentFallbackView: currentFallbackView,
            neighborImage: neighborImage,
            paperColor: paper.rgba,
            paperLiftMax: paper.liftMax,
            isNearBlackPaper: paper.isNearBlack
        )
        applyChromeLabelsForSlide(
            page: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            hasNextSection: hasNextSection,
            sourceNavHidden: sourceNavHidden,
            destinationDisplayedNavHidden: session.destinationDisplayedNavHidden,
            sourceImageNavHidden: session.sourceImageNavHidden,
            kind: kind,
            isChainedContinuation: isChainedContinuation
        )
        setSlideTransitionActivePublished(true)
        overlayView.updatePose(progress: liveProgress, direction: direction, reading: reading, kind: kind)
        activeSession = session
        Self.trace("\(tracePrefix) seq=\(seq) p=\(basePage)->\(targetPage)/\(totalPages) kind=\(kind.rawValue) dir=\(direction) curFallback=\(currentFallbackView != nil) nbrHit=\(neighborImage != nil) flick=\(isInitialFlick)\(extraTraceFields) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        // During rapid native-to-native chained flicks, paper-to-paper chained flicks,
        // or while restoring an interrupted idle harvest, skip speculative peek/live-jump
        // IPC (which would spin on navigationInFlight, hold `waitingForNeighborPaint`,
        // force an intermediate commit on the next flick, or drop off 120Hz render-server
        // settle) and let beginSettle animate smoothly on the compositor until the user
        // stops and commits the final landing page.
        let skipSpeculativePeekForChainedFlick = restoringInterruptedHarvest
            || (isChainedContinuation && outgoingWasNativeChained && direction > 0 && neighborImage == nil)
            || (isInitialFlick
                && isChainedContinuation
                && (outgoingWasNativeChained || (currentImage == nil && currentFallbackView == nil)))
        if kind == .sameSection,
           !skipSpeculativePeekForChainedFlick,
           neighborNeedsLiveRefresh,
           webView.window != nil,
           webView.bounds.width >= 2,
           webView.bounds.height >= 2,
           EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(targetPage, totalPages: totalPages) {
            if direction > 0 {
                startLiveUnderneathJump(
                    seq: seq,
                    targetPage: targetPage,
                    lookupContext: context,
                    curtainFallback: currentImage,
                    webView: webView
                )
            } else {
                startLiveTouchNeighborCapture(
                    seq: seq,
                    direction: direction,
                    targetPage: targetPage,
                    lookupContext: context,
                    curtainFallback: currentImage,
                    webView: webView
                )
            }
            holdForNeighborPaintIfCapturing(seq: seq)
        }

        if isInitialFlick {
            tracker.consumeEndedTouch()
            let rawSamples = endedTouch?.samples ?? tracker.samples
            let velSamples = rawSamples.map { sample in
                EBookSlideGeometry.VelocitySample(
                    signed: sign * Double(sample.x - rawStartX) / Double(width),
                    timeMs: sample.timeMs
                )
            }
            let velocity = EBookSlideGeometry.releaseVelocity(
                samples: velSamples,
                releaseTimeMs: flickTimeMs,
                direction: direction
            )
            let shouldCommit = Self.shouldCommitChainedInitialFlick(
                kind: kind,
                progress: liveProgress,
                velocity: velocity,
                absDeltaX: abs(dx),
                velocitySampleCount: velSamples.count
            )
            activeSession?.isTouchDriven = false
            beginSettle(commit: shouldCommit, velocity: velocity)
        } else {
            startHighFrameRateDisplayLink()
        }
    }

    internal func canStartNativeIdleSlideNow(isReplayingEndedTouch: Bool = false) -> Bool {
        // Already-owned drags run this check at touch sampling frequency. Skip
        // lookup, selection and WebKit queries while a session owns the gesture.
        guard activeSession == nil,
              let host,
              host.enablesImmediateNativeIdleTouchSlide,
              !pendingPurgeAfterActiveSession,
              inFlightJSCommitTask == nil,
              pendingChainedCommit == nil,
              pendingBeginAfterProtectedCommit == nil,
              (!harvestGate.isPeekActive && pendingPeekRestoreTask == nil) || restoringInterruptedHarvest,
              let state = knownState,
              state.enabled,
              EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(
                  state.pageIndex,
                  totalPages: state.context.totalPages
              ) else {
            return false
        }
        return canClaimNativeSlideTouch(isReplayingEndedTouch: isReplayingEndedTouch)
    }

    @discardableResult
    private func tryStartNativeIdleSlide(
        dx: CGFloat,
        currentX: CGFloat,
        isInitialFlick: Bool,
        flickTimeMs: Double = 0,
        endedTouch: PassiveSlideTouchTrackerGestureRecognizer.EndedTouchSnapshot? = nil,
        endedTouchStartEpochMs: Double? = nil
    ) -> Bool {
        guard canStartNativeIdleSlideNow(isReplayingEndedTouch: endedTouch != nil),
              let host,
              let state = knownState,
              let tracker = touchTracker,
              let touchStartEpochMs = endedTouchStartEpochMs ?? tracker.eligibleTouchStartEpochMs(for: dx) else {
            return false
        }
        let webView = host.webView
        let width = max(1, webView.bounds.width)
        let basePage = state.pageIndex
        let sectionIndex = state.context.sectionIndex
        let totalPages = state.context.totalPages
        let reading = state.reading
        let context = state.context
        let hasPrevSection = state.hasPrevSection
        let hasNextSection = state.hasNextSection

        let sign: Double = reading == .rtl ? 1 : -1
        let signedDelta = sign * Double(dx)
        let direction = signedDelta < 0 ? -1 : 1
        let targetPage = basePage + direction
        let kind: EBookSlideKind
        if EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(
            targetPage,
            totalPages: totalPages
        ) {
            kind = .sameSection
        } else if targetPage < 1 {
            kind = hasPrevSection ? .crossChapter : .rubberBand
        } else {
            // Let JS handle end-of-book endcap handoff cleanly.
            guard hasNextSection else { return false }
            kind = .crossChapter
        }

        let currentResolution = resolveCurrentPageSnapshot(
            forPage: basePage,
            context: context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature,
            fallbackToCurtainImage: false,
            webView: webView
        )
        let currentMatchesExactTracking = currentResolution.isExactMatch
        let currentImage = currentResolution.image
        // During idle peek restoration only an exact pair can move. Never
        // sample the live view or start another peek from a speculative page.
        if restoringInterruptedHarvest {
            guard currentMatchesExactTracking, kind == .sameSection,
                  ringBuffer.matchingEntry(
                    forPage: targetPage, context: context, requiredNavHidden: state.liveNavHidden,
                    requiredTrackingSignature: state.trackingSignature
                  ) != nil else { return false }
        }
        let currentFallbackView = currentResolution.fallbackView
        guard currentImage != nil || currentFallbackView != nil else {
            return false
        }

        lastConsumedNativeTouchStartEpochMs = max(lastConsumedNativeTouchStartEpochMs, touchStartEpochMs)
        fireClearJSDeferredSwipe(
            in: webView,
            maxTouchStartEpochMs: touchStartEpochMs,
            suppressActivePointer: !tracker.hasActiveTouch || endedTouch == nil
        )
        host.cancelNativeLookupForSlidePageTurn()
        cancelIdleHarvest()
        if harvestGate.isHarvesting {
            _ = harvestGate.cancelForTouchBegan()
            activeHarvestTask?.cancel()
            activeHarvestTask = nil
            overlayView.hideCurtain()
        }
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        activeTouchPeekCurtainImage = nil
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        stopDisplayLink()

        startNativeOwnedSlide(
            tracePrefix: "idleNativeBegin",
            webView: webView,
            tracker: tracker,
            width: width,
            basePage: basePage,
            targetPage: targetPage,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            direction: direction,
            reading: reading,
            kind: kind,
            context: context,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection,
            sourceNavHidden: state.liveNavHidden,
            trackingSignature: state.trackingSignature,
            themeBackground: state.themeBackground,
            currentImage: currentImage,
            currentFallbackView: currentFallbackView,
            sourceImageNavHidden: currentResolution.capturedNavHidden,
            sourceMatchesExactCache: currentMatchesExactTracking,
            isChainedContinuation: false,
            dx: dx,
            currentX: currentX,
            isInitialFlick: isInitialFlick,
            flickTimeMs: flickTimeMs,
            endedTouch: endedTouch
        )
        return true
    }

    @discardableResult
    private func preemptLandedChapterForSwipe(dx: CGFloat, matchedEndedTouch: Bool = false) -> Bool {
        guard !inputInterruptedDuringCommit, let session = activeSession, session.kind == .crossChapter,
              session.commitOverlappedSettle, session.jsCommitCompleted,
              let state = knownState, state.context.sectionIndex != session.sectionIndex,
              pendingBeginAfterProtectedCommit == nil,
              matchedEndedTouch || touchTracker?.eligibleTouchStartEpochMs(for: dx) != nil,
              canClaimNativeSlideTouch(isReplayingEndedTouch: matchedEndedTouch) else { return false }
        return preemptCommittingSettleIfPossible()
    }

    private func handleTouchMoved(x: CGFloat) {
        if let tracker = touchTracker, activeSession?.kind == .crossChapter {
            preemptLandedChapterForSwipe(dx: x - tracker.startX)
        }
        if let tracker = touchTracker {
            let dx = x - tracker.startX
            if abs(dx) >= EBookSlideGeometry.horizontalDragClaimThreshold {
                if tryStartNativeChainedSlide(dx: dx, currentX: x, isInitialFlick: false)
                    || tryStartNativeIdleSlide(dx: dx, currentX: x, isInitialFlick: false) {
                    return
                }
            }
        }
        guard var session = activeSession,
              session.isTouchDriven,
              !session.isSettling,
              !session.covering else {
            return
        }
        let sign: Double = session.reading == .rtl ? 1 : -1
        let signed = session.baseProgress + sign * Double(x - session.startX) / Double(max(1, session.width))
        let progress = max(0, min(1, signed * Double(session.direction)))
        session.progress = progress
        if session.waitingForNeighborPaint {
            activeSession = session
        } else if displayLink != nil {
            session.dragPoseDirty = true
            activeSession = session
        } else {
            activeSession = session
            overlayView.updatePose(
                progress: progress,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
        }
    }

    private func handleTouchEnded(x: CGFloat, timeMs: Double, cancelled: Bool) {
        defer {
            if currentTouchOwnedByNativeChain {
                lastNativeChainedTouchEndUptime = CACurrentMediaTime()
                lastNativeChainedTouchEndSectionIndex = activeSession?.sectionIndex ?? knownState?.context.sectionIndex
            }
            lastEndedTouchBeganWhileSlideDisabled = currentTouchBeganWhileSlideDisabled
            currentTouchOwnedByNativeChain = false
            currentTouchBeganWhileSlideDisabled = false
        }
        if !cancelled, let tracker = touchTracker, activeSession?.kind == .crossChapter {
            preemptLandedChapterForSwipe(dx: x - tracker.startX)
        }
        if !cancelled, let tracker = touchTracker {
            let dx = x - tracker.startX
            if abs(dx) >= 12 {
                if tryStartNativeChainedSlide(dx: dx, currentX: x, isInitialFlick: true, flickTimeMs: timeMs)
                    || tryStartNativeIdleSlide(dx: dx, currentX: x, isInitialFlick: true, flickTimeMs: timeMs) {
                    return
                }
            }
        }
        guard var session = activeSession,
              session.isTouchDriven,
              !session.isSettling,
              !session.covering else {
            return
        }
        touchTracker?.consumeEndedTouch()
        let sign: Double = session.reading == .rtl ? 1 : -1
        let signed = session.baseProgress + sign * Double(x - session.startX) / Double(max(1, session.width))
        session.progress = max(0, min(1, signed * Double(session.direction)))
        session.isTouchDriven = false
        activeSession = session

        if cancelled {
            beginSettle(commit: false, velocity: 0)
            return
        }
        let rawSamples = touchTracker?.samples ?? []
        let velSamples = rawSamples.map { sample in
            EBookSlideGeometry.VelocitySample(
                signed: session.baseProgress + sign * Double(sample.x - session.startX) / Double(max(1, session.width)),
                timeMs: sample.timeMs
            )
        }
        let velocity = EBookSlideGeometry.releaseVelocity(
            samples: velSamples,
            releaseTimeMs: timeMs,
            direction: session.direction
        )
        let shouldCommit = session.kind != .rubberBand
            && EBookSlideGeometry.shouldCommitSlideDrag(progress: session.progress, velocity: velocity)
        beginSettle(commit: shouldCommit, velocity: velocity)
    }

    private func handleMultiTouchCancel() {
        touchTracker?.invalidateTouchTarget()
        currentTouchOwnedByNativeChain = false
        currentTouchBeganWhileSlideDisabled = false
        lastEndedTouchBeganWhileSlideDisabled = false
        cancelOrRestoreActiveSessionForInterruption()
    }
#endif

    private static var isReduceMotionEnabled: Bool {
#if os(iOS)
        UIAccessibility.isReduceMotionEnabled
#elseif os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
#endif
    }

    private func resolvePaperStyle(
        themeBackground: String?,
        webView: EnhancedWKWebView
    ) -> (rgba: EBookSlideRGBA, liftMax: Double, isNearBlack: Bool) {
        let rgba: EBookSlideRGBA = {
            if let parsed = EBookSlideGeometry.parseCSSColor(themeBackground) {
                return parsed
            }
#if os(iOS)
            let luma = UIColor.systemBackground.manabiResolvedPaperLuma(traitCollection: webView.traitCollection)
            return EBookSlideRGBA(r: luma, g: luma, b: luma, a: 1)
#elseif os(macOS)
            let luma = NSColor.windowBackgroundColor.manabiResolvedPaperLuma(appearance: webView.effectiveAppearance)
            return EBookSlideRGBA(r: luma, g: luma, b: luma, a: 1)
#endif
        }()
        let luma = rgba.luma
        return (rgba, EBookSlideGeometry.paperLiftStrength(luma: luma), EBookSlideGeometry.isNearBlackPaper(luma: luma))
    }

    // Native-owned touches bypass the JS preview. Acquire only the adjacent
    // section while the card settles, leaving navigation to the commit.
    private func prepareChapterDuringSettle(_ session: ActiveSession) {
        guard session.kind == .crossChapter, session.isNativeChained, session.shouldCommit,
              let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        let seq = session.seq
        preparingChapterSeq = seq
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, self.host?.webView === webView,
                  self.preparingChapterSeq == seq, self.activeSession?.seq == seq,
                  self.activeSession?.isSettling == true, self.activeSession?.jsCommitDispatched == false else { return }
            _ = await self.callAsyncJS(
                "return window.reader?.view?.renderer?.prepareNativeChapterTurn?.({seq, sectionIndex, direction}) ?? false;",
                arguments: ["seq": seq, "sectionIndex": session.sectionIndex, "direction": session.direction],
                in: webView
            )
        }
    }

    private func cancelChapterPreparation() {
        guard let seq = preparingChapterSeq else { return }
        preparingChapterSeq = nil
        guard let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, self.host?.webView === webView else { return }
            _ = await self.callAsyncJS(
                "return window.reader?.view?.renderer?.cancelNativeChapterTurn?.(seq) ?? false;",
                arguments: ["seq": seq],
                in: webView
            )
        }
    }

    private func beginSettle(commit: Bool, velocity: Double?, skipAnimationOverride: Bool = false) {
        guard var session = activeSession, !session.isSettling else { return }
        let shouldCommit = commit && session.kind != .rubberBand
        if session.waitingForNeighborPaint {
            if shouldCommit && pendingTouchNeighborSnapshotTask != nil && !skipAnimationOverride {
                session.pendingFinish = PendingFinishRequest(commit: true, velocity: velocity)
                activeSession = session
                let paintHoldTimeout: UInt64 = {
#if DEBUG
                    return neighborPaintHoldTimeoutNanosecondsForTesting ?? Self.neighborPaintHoldTimeoutNanoseconds
#else
                    return Self.neighborPaintHoldTimeoutNanoseconds
#endif
                }()
                scheduleSafetyTimeout(seq: session.seq, nanoseconds: paintHoldTimeout)
                return
            }
            session.waitingForNeighborPaint = false
            session.pendingFinish = nil
            session.progress = 0
        }
        let end: Double = shouldCommit ? 1.0 : 0.0
        let start = session.progress
        let durationMs = EBookSlideGeometry.settleDurationMs(
            start: start,
            end: end,
            velocity: velocity ?? 0
        )
        let skipAnimation = skipAnimationOverride
            || Self.isReduceMotionEnabled
            || abs(end - start) <= EBookSlideGeometry.springSettleEpsilon
            || (session.kind == .rubberBand && start <= 0.01)

        session.enterSettling(shouldCommit: shouldCommit)
        // Avoid redundant WebKit/GPU snapshot work colliding with the 120Hz settle
        // animation when the drag is cancelling or we already have the destination image.
        if !shouldCommit || session.destinationImage != nil {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        // Anchored to `CADisplayLink.targetTimestamp` on the first settle tick for
        // jitter-free 120Hz ProMotion frame pacing.
        session.settleStartMediaTime = 0
        session.settleStartProgress = start
        session.settleEndProgress = end
        session.settleVelocity = velocity
        session.settleDurationMs = skipAnimation ? 0 : durationMs
        activeSession = session

        if skipAnimation || durationMs <= 0 {
            stopDisplayLink()
            overlayView.updatePose(
                progress: end,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
            finishDisplayLinkSettle()
            return
        }

        // The display link drives the settle unless both sheets can be animated
        // by the compositor independently of WebKit and the main thread.
        if !startHighFrameRateDisplayLink() {
            overlayView.updatePose(
                progress: end,
                direction: session.direction,
                reading: session.reading,
                kind: session.kind
            )
            finishDisplayLinkSettle()
            return
        }
#if os(iOS)
        prepareChapterDuringSettle(session)
        if shouldCommit, !session.ownsLiveUnderneathJump,
           let overlay = overlayView as? SlideTransitionOverlayView {
            let begin = CACurrentMediaTime()
            if overlay.animateCachedSettle(
                start: start, velocity: velocity, durationMs: durationMs, beginTime: begin,
                direction: session.direction, reading: session.reading, kind: session.kind
            ) {
                session.compositorSettling = true
                session.settleStartMediaTime = begin
                activeSession = session
            }
        }
#endif
    }

    @discardableResult
    private func startHighFrameRateDisplayLink() -> Bool {
        if displayLink != nil { return true }
        let proxy = WeakSlideDisplayLinkProxy(target: self)
        guard let link = host?.makeSlideDisplayLink(target: proxy, selector: #selector(WeakSlideDisplayLinkProxy.tick(_:))) else {
            return false
        }
#if os(iOS)
        let screenMaxFPS = Float(max(60, host?.webView.window?.screen.maximumFramesPerSecond ?? 120))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: screenMaxFPS, maximum: screenMaxFPS, preferred: screenMaxFPS)
#elseif os(macOS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
#endif
        link.add(to: .main, forMode: .common)
        displayLink = link
        return true
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        guard var session = activeSession else {
            stopDisplayLink()
            return
        }
        if !session.isSettling {
            guard session.isTouchDriven, !session.covering else {
                stopDisplayLink()
                return
            }
            if session.dragPoseDirty {
                session.dragPoseDirty = false
                activeSession = session
                overlayView.updatePose(
                    progress: session.progress,
                    direction: session.direction,
                    reading: session.reading,
                    kind: session.kind
                )
            }
            return
        }
        guard !session.displayLinkCompleted else {
            stopDisplayLink()
            return
        }
        if session.compositorSettling {
            // A future display-link target can precede the actual final
            // presentation. Wait for the compositor's media-time deadline.
            updateCompositorSettle(elapsedMs: (CACurrentMediaTime() - session.settleStartMediaTime) * 1000)
            return
        }
        let frameTargetTime = link.targetTimestamp
        if session.settleStartMediaTime <= 0 {
            let frameStep = max(1.0 / 120.0, min(1.0 / 30.0, link.targetTimestamp - link.timestamp))
            session.settleStartMediaTime = frameTargetTime - frameStep
        }
        let elapsedMs = (frameTargetTime - session.settleStartMediaTime) * 1000.0
        let t = session.settleDurationMs > 0 ? min(1.0, max(0.0, elapsedMs / session.settleDurationMs)) : 1.0
        let progress = EBookSlideGeometry.settleProgress(
            t: t,
            start: session.settleStartProgress,
            end: session.settleEndProgress,
            velocity: session.settleVelocity,
            duration: session.settleDurationMs
        )
        session.progress = progress
        activeSession = session
        overlayView.updatePose(
            progress: progress,
            direction: session.direction,
            reading: session.reading,
            kind: session.kind
        )
        if t >= 1.0 {
            stopDisplayLink()
            finishDisplayLinkSettle()
        }
    }

    private func updateCompositorSettle(elapsedMs: Double) {
        guard let session = activeSession, session.compositorSettling, session.isSettling else { return }
        if elapsedMs >= session.settleDurationMs {
            stopDisplayLink()
            finishDisplayLinkSettle()
            return
        }
        guard !session.jsCommitDispatched else { return }
        if session.kind == .sameSection {
            let leadMs = min(Self.cachedSettleCommitLeadMs, session.settleDurationMs / 2)
            guard elapsedMs >= session.settleDurationMs - leadMs else { return }
        }
        guard let state = knownState, state.context == session.commitContext,
              pendingPeekRestoreTask == nil, !harvestGate.isPeekActive,
              !pendingPurgeAfterActiveSession, !pendingCurrentInvalidationAfterActiveSession,
              pendingTrackingUpdate == nil, !pendingStateSyncAfterActiveSession,
              inFlightJSCommitTask == nil, pendingChainedCommit == nil
        else { return }

        if session.kind == .crossChapter {
            // Start the actual foreground navigation from the first compositor
            // tick. The existing chapter view owns layout and publication, so
            // there is no second iframe, duplicate relocation or speculative UI.
            guard state.pageIndex == session.page else { return }
            dispatchChapterCommit(overlappingSettle: true)
            return
        }
        guard session.cachedSettleTrackingSignature == state.trackingSignature else { return }
        // The exact snapshots continue animating while the live WebView turns
        // behind them. Neither endpoint can release the cover on its own.
        dispatchSameSectionCommit(overlappingSettle: true)
        scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
    }

    private func finishDisplayLinkSettle() {
        guard var session = activeSession, session.isSettling else { return }
        session.progress = session.settleEndProgress
        session.displayLinkCompleted = true
        activeSession = session

        if !session.shouldCommit {
            let seq = session.seq
            if session.isNativeChained {
                rollbackCancelledChainedSession(session)
                return
            }
            let allowHarvest = endActiveSession(hideOverlay: true)
            dispatchJSCancelOnly(seq: seq)
            if allowHarvest, knownState?.enabled == true {
                scheduleIdleHarvest()
            }
            return
        }

        if !session.travelDirectionRecorded {
            session.travelDirectionRecorded = true
            activeSession = session
            recordTravelDirection(
                session.direction,
                resetStreakToFull: session.kind == .crossChapter
            )
        }

        if session.kind == .sameSection {
            session.enterCovering(isCrossChapter: false)
            activeSession = session
            lastCoverLockedAt = CACurrentMediaTime()
            Self.trace("coverLocked seq=\(session.seq) p->\(session.targetPage) overlap=\(session.commitOverlappedSettle) nbrWasNil=\(session.destinationImage == nil)")
            overlayView.lockCommittedCover(direction: session.direction)
            if !finishCommitCoverIfReady() {
                dispatchSameSectionCommit(overlappingSettle: false)
                scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
            }
            return
        }

        // Cross-chapter commit: keep native spinner card covering webView while chapter loads & settles.
        session.enterCovering(isCrossChapter: true)
#if DEBUG && os(iOS)
        lastCoverLockedAt = CACurrentMediaTime()
#endif
        activeSession = session
        overlayView.lockCommittedCover(direction: session.direction)
        if session.jsCommitDispatched {
            finishCommitCoverIfReady()
        } else {
            dispatchChapterCommit(overlappingSettle: false)
        }
    }

    private func dispatchChapterCommit(overlappingSettle: Bool) {
        guard var session = activeSession, session.kind == .crossChapter, !session.jsCommitDispatched else { return }
        session.commitOverlappedSettle = overlappingSettle
        activeSession = session
        purgeRingBuffer()
        if session.isNativeChained {
            session.jsCommitDispatched = true
            activeSession = session
            enqueueChainedCommit(PendingChainedCommit(
                sessionSeq: session.seq,
                sectionIndex: session.sectionIndex,
                targetPage: session.targetPage,
                direction: session.direction,
                kind: .crossChapter,
                context: nil,
                sourceNavHidden: nil
            ))
        } else {
            dispatchJSCompletion(for: session, committed: true)
        }
        scheduleSafetyTimeout(seq: session.seq, nanoseconds: Self.crossChapterCoverSafetyTimeoutNanoseconds)
    }

    private func dispatchSameSectionCommit(overlappingSettle: Bool) {
        guard var session = activeSession, !session.jsCommitDispatched else { return }
        if !session.travelDirectionRecorded {
            session.travelDirectionRecorded = true
            recordTravelDirection(session.direction)
        }
        session.commitOverlappedSettle = overlappingSettle
        activeSession = session
        if !session.isNativeChained {
            dispatchJSCompletion(for: session, committed: true)
            return
        }
        session.jsCommitDispatched = true
        activeSession = session
        if let ctx = session.commitContext {
            promoteRingBufferToPage(
                session.targetPage,
                context: ctx,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak
            )
            prepareNearWindowEntriesForDisplay(around: session.targetPage, context: ctx)
        }
        enqueueChainedCommit(PendingChainedCommit(
            sessionSeq: session.seq,
            sectionIndex: session.sectionIndex,
            targetPage: session.targetPage,
            direction: session.direction,
            kind: .sameSection,
            context: session.commitContext,
            sourceNavHidden: session.destinationDisplayedNavHidden
        ))
    }

    @discardableResult
    private func finishCommitCoverIfReady() -> Bool {
        guard let session = activeSession, session.covering, session.jsCommitDispatched,
              inFlightJSCommitTask == nil, pendingChainedCommit == nil,
              !session.commitOverlappedSettle || (session.displayLinkCompleted && session.jsCommitCompleted)
        else { return false }
        let allowHarvest = endActiveSession(hideOverlay: true)
        if !replayPendingBeginIfAvailable(), allowHarvest {
            schedulePostTurnHarvest()
        }
        return true
    }

    private func enqueueChainedCommit(_ commit: PendingChainedCommit) {
        pendingChainedCommit = commit
        if inFlightJSCommitTask == nil {
            startCommitPipelineTask(initialSession: nil, committed: true)
        }
    }

    private func dispatchJSCompletion(for snapshot: ActiveSession, committed: Bool) {
        guard var session = activeSession, session.seq == snapshot.seq, !session.jsCommitDispatched else { return }
        session.jsCommitDispatched = true
        session.isCommitting = committed || session.covering
        activeSession = session
        startCommitPipelineTask(initialSession: snapshot, committed: committed)
    }

    private func startCommitPipelineTask(initialSession: ActiveSession?, committed: Bool) {
        if committed,
           let snapshot = initialSession,
           snapshot.kind == .sameSection,
           snapshot.direction > 0,
           let sourceImage = snapshot.sourceImage,
           let ctx = snapshot.commitContext {
            let trackingSig = knownState?.trackingSignature ?? ""
            // A provisional image may have different paint or tracking. Never
            // promote it to an exact reverse hit under the current live key.
            if snapshot.sourceImageTrackingSignature == trackingSig,
               ringBuffer.matchingEntry(
                forPage: snapshot.page,
                context: ctx,
                requiredNavHidden: snapshot.sourceNavHidden,
                requiredTrackingSignature: trackingSig
            ) == nil {
                let sourceKey = EBookSlideSnapshotCacheKey(
                    context: ctx,
                    pageIndex: snapshot.page,
                    capturedNavHidden: snapshot.sourceNavHidden,
                    trackingSignature: trackingSig
                )
                _ = storeInRingBuffer(sourceImage, for: sourceKey, anchorPage: snapshot.targetPage)
            }
            if cachedPageReadState(forPage: snapshot.page, context: ctx, trackingSignature: trackingSig) == nil,
               let anchor = chromeLabelsAnchor,
               anchor.sectionIndex == snapshot.sectionIndex,
               anchor.pageIndex == snapshot.page,
               anchor.chrome.showsMarkReadButton {
                recordPageReadState(
                    PageReadState(isRead: anchor.chrome.currentPageIsRead, canUnmark: anchor.chrome.currentPageCanUnmark),
                    forPage: snapshot.page,
                    context: ctx,
                    trackingSignature: trackingSig
                )
            }
        }
        let neighborCaptureTask = pendingTouchNeighborSnapshotTask
        let activeUsesLiveUnderneathJump = committed && activeSession?.ownsLiveUnderneathJump == true
        let preserveBackwardNeighborCapture = committed
            && activeSession?.kind == .sameSection
            && (activeSession?.direction ?? 0) < 0
            && activeSession?.destinationImage == nil
            && neighborCaptureTask != nil
        if !activeUsesLiveUnderneathJump && !preserveBackwardNeighborCapture {
            neighborCaptureTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
        }
        // A cached drag may animate before the DOM returns, but a navigation
        // must never commit against the speculative position.
        let waitForIdleRestore = restoringInterruptedHarvest
        if committed && !preserveBackwardNeighborCapture && !waitForIdleRestore {
            cancelPendingPeekRestore(hideCurtain: true)
        }

        let taskID = UUID()
        inFlightJSCommitID = taskID
        if committed, let snapshot = initialSession, snapshot.kind == .sameSection {
            inFlightSameSectionCommitTarget = (snapshot.sectionIndex, snapshot.targetPage, snapshot.destinationNavHidden)
        } else {
            inFlightSameSectionCommitTarget = nil
        }
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.inFlightJSCommitID == taskID {
                    self.inFlightJSCommitID = nil
                    self.inFlightJSCommitTask = nil
                    self.inFlightSameSectionCommitTarget = nil
                    // The host can unload while a protected commit waits for
                    // a capture. Release any deferred interruption on that exit.
                    self.drainPendingPurgeIfIdle()
                }
            }
            if !activeUsesLiveUnderneathJump, let neighborCaptureTask {
                await neighborCaptureTask.value
            }
            guard let self, !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
            if committed && preserveBackwardNeighborCapture {
                self.cancelPendingPeekRestore(hideCurtain: true)
            }
            if !committed || waitForIdleRestore, let pendingRestore = self.pendingPeekRestoreTask {
                let waitStart = CACurrentMediaTime()
                await pendingRestore.value
                Self.trace("commit waited pendingPeekRestore ms=\(Int((CACurrentMediaTime() - waitStart) * 1000.0))")
            }
            guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }

            if let snapshot = initialSession {
                guard let webView = self.host?.webView,
                      self.host?.isWebViewUnloaded == false else {
                    self.endActiveSessionIfMatching(seq: snapshot.seq)
                    return
                }
                let seq = snapshot.seq
                let kind = snapshot.kind
                let direction = snapshot.direction
                let expectedTargetPage = snapshot.targetPage
                let commitContext = snapshot.commitContext
                let commitStart = CACurrentMediaTime()
                let prevTrackSig = self.knownState?.trackingSignature ?? ""
                Self.trace("commitStart(init) seq=\(seq) p->\(expectedTargetPage)")
                let result = await self.callAsyncJS(
                    """
                    if (typeof window.manabiCompleteNativeSlideTurn !== 'function') {
                        return { ok: false, moved: false };
                    }
                    return await window.manabiCompleteNativeSlideTurn(seq, committed, {
                        clearDeferredSwipe, maxTouchStartEpochMs, kind, direction, sourceNavHidden
                    });
                    """,
                    arguments: [
                        "seq": seq,
                        "committed": committed,
                        "kind": kind.rawValue,
                        "direction": direction,
                        "sourceNavHidden": snapshot.destinationDisplayedNavHidden,
                        "maxTouchStartEpochMs": self.lastConsumedNativeTouchStartEpochMs,
                        "clearDeferredSwipe": self.pendingChainedCommit != nil || self.activeSession?.isNativeChained == true,
                    ],
                    in: webView
                ) as? [String: Any]
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                let commitMs = Int((CACurrentMediaTime() - commitStart) * 1000.0)
                if committed,
                   (result?["supersededByChainedJump"] as? Bool) != true,
                   !self.newerSessionOwnsActivePeek(excludingSeq: seq) {
                    self.harvestGate.markPeekRestored()
                }
                let newTrackSig = (result?["trackingSignature"] as? String) ?? ""
                Self.trace("commitDone(init) seq=\(seq) p->\(expectedTargetPage) ms=\(commitMs) scrollMs=\(result?["traceScrollMs"] ?? "-") relocMs=\(result?["traceRelocateWaitMs"] ?? "-") paintVer=\(result?["tracePaintVer"] ?? "-") mutVer=\(result?["traceMutVer"] ?? "-") moved=\(result?["moved"] ?? false) nbrWasNil=\(snapshot.destinationImage == nil) sigChanged=\(!newTrackSig.isEmpty && newTrackSig != prevTrackSig)")
                let hasMoreChainedWork = self.pendingChainedCommit != nil
                    || (self.activeSession != nil && self.activeSession?.seq != seq && self.activeSession?.covering != true)
                let commitWasRejected = self.applyJSCommitResult(
                    result,
                    committed: committed,
                    kind: kind,
                    direction: direction,
                    expectedTargetPage: expectedTargetPage,
                    commitContext: commitContext,
                    shouldUpdateRingBuffer: !hasMoreChainedWork
                )
                self.finishJSCommit(seq: seq, rejected: commitWasRejected)
            }

            while !Task.isCancelled,
                  self.inFlightJSCommitID == taskID,
                  let nextCommit = self.pendingChainedCommit {
                if nextCommit.kind == .sameSection,
                   let currentSession = self.activeSession,
                   currentSession.seq != nextCommit.sessionSeq,
                   currentSession.sectionIndex == nextCommit.sectionIndex,
                   currentSession.kind == .sameSection,
                   currentSession.didStartLiveUnderneathJump,
                   !currentSession.isLiveUnderneathRevealed,
                   !(currentSession.isSettling && !currentSession.shouldCommit),
                   let liveJumpTask = self.pendingTouchNeighborSnapshotTask {
                    await liveJumpTask.value
                    guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                    if self.pendingChainedCommit?.sessionSeq != nextCommit.sessionSeq {
                        continue
                    }
                }
                self.pendingChainedCommit = nil
                self.inFlightSameSectionCommitTarget = nextCommit.kind == .sameSection
                    ? (nextCommit.sectionIndex, nextCommit.targetPage, nextCommit.direction > 0)
                    : nil
                self.cancelPendingPeekRestore(hideCurtain: true)
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else {
                    return
                }
                guard let webView = self.host?.webView,
                      self.host?.isWebViewUnloaded == false else {
                    self.endActiveSessionIfMatching(seq: nextCommit.sessionSeq)
                    return
                }
                let chainedCommitStart = CACurrentMediaTime()
                let prevTrackSig = self.knownState?.trackingSignature ?? ""
                Self.trace("commitStart(chain) seq=\(nextCommit.sessionSeq) p->\(nextCommit.targetPage)")
                let result = await self.callAsyncJS(
                    """
                    if (typeof window.manabiCommitNativeChainedTurn !== 'function') {
                        return { ok: false, committed: false, moved: false };
                    }
                    return await window.manabiCommitNativeChainedTurn({
                        sectionIndex: sectionIndex,
                        targetPage: targetPage,
                        direction: direction,
                        kind: kind,
                        seq: seq,
                        sourceNavHidden: sourceNavHidden,
                        maxTouchStartEpochMs: maxTouchStartEpochMs
                    });
                    """,
                    arguments: [
                        "sectionIndex": nextCommit.sectionIndex,
                        "targetPage": nextCommit.targetPage,
                        "direction": nextCommit.direction,
                        "kind": nextCommit.kind.rawValue,
                        "seq": nextCommit.sessionSeq,
                        "sourceNavHidden": nextCommit.sourceNavHidden ?? NSNull(),
                        "maxTouchStartEpochMs": self.lastConsumedNativeTouchStartEpochMs,
                    ],
                    in: webView
                ) as? [String: Any]
                guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
                let chainedCommitMs = Int((CACurrentMediaTime() - chainedCommitStart) * 1000.0)
                if (result?["supersededByChainedJump"] as? Bool) != true,
                   !self.newerSessionOwnsActivePeek(excludingSeq: nextCommit.sessionSeq) {
                    self.harvestGate.markPeekRestored()
                }
                let newTrackSig = (result?["trackingSignature"] as? String) ?? ""
                Self.trace("commitDone(chain) seq=\(nextCommit.sessionSeq) p->\(nextCommit.targetPage) ms=\(chainedCommitMs) scrollMs=\(result?["traceScrollMs"] ?? "-") relocMs=\(result?["traceRelocateWaitMs"] ?? "-") paintVer=\(result?["tracePaintVer"] ?? "-") mutVer=\(result?["traceMutVer"] ?? "-") moved=\(result?["moved"] ?? false) sigChanged=\(!newTrackSig.isEmpty && newTrackSig != prevTrackSig)")
                let hasMoreChainedWork = self.pendingChainedCommit != nil
                    || (self.activeSession != nil && self.activeSession?.seq != nextCommit.sessionSeq && self.activeSession?.covering != true)
                let commitWasRejected = self.applyJSCommitResult(
                    result,
                    committed: true,
                    kind: nextCommit.kind,
                    direction: nextCommit.direction,
                    expectedTargetPage: nextCommit.targetPage,
                    commitContext: nextCommit.context,
                    shouldUpdateRingBuffer: !hasMoreChainedWork
                )
                self.finishJSCommit(seq: nextCommit.sessionSeq, rejected: commitWasRejected)
            }

            guard !Task.isCancelled, self.inFlightJSCommitID == taskID else { return }
            self.inFlightJSCommitID = nil
            self.inFlightJSCommitTask = nil
            self.inFlightSameSectionCommitTarget = nil

            if self.activeSession != nil {
                self.preemptForPendingChapterBegin()
                self.finishCommitCoverIfReady()
            } else {
                self.setSlideTransitionActivePublished(false)
                if self.activeSession == nil {
                    self.overlayView.hideSlideLayers()
                }
                let allowHarvest = self.drainPendingPurgeIfIdle()
                if !self.replayPendingBeginIfAvailable(), allowHarvest {
                    self.schedulePostTurnHarvest()
                }
            }
        }
        inFlightJSCommitTask = task
    }

    private func finishJSCommit(seq: Int, rejected: Bool) {
        // A rejection cannot authorize a queued turn, even when an earlier
        // state publication already identified its expected landing page.
        if rejected, pendingChainedCommit == nil, activeSession == nil || activeSession?.seq == seq,
           let pending = pendingBeginAfterProtectedCommit, pending.requiredDestination == .sameSection {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
        }
        // A cancelled follow-up can already be covering the same page under
        // a new sequence. Its pixels can be retained, but it owns the chrome.
        if pendingChainedCommit != nil || activeSession?.seq != seq {
            revealPendingHighlights(animate: false)
        }
        guard var current = activeSession, current.seq == seq else { return }
        current.jsCommitCompleted = true
        if rejected { current.jsCommitRejected = true }
        activeSession = current
    }

    private func restoreInFlightCommitCover(from session: ActiveSession) {
        stopDisplayLink()
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        let coverDirection = Self.coverLockDirectionForCurrentPage(
            direction: session.direction,
            kind: session.kind
        )
        overlayView.lockCommittedCover(direction: coverDirection)
        // A live fallback view already occupies the locked sheet. A cached
        // image of that page can have different paint and must not replace it.
        let fallback = session.sourceImage == nil && session.sourceImageNavHidden == nil ? session.commitContext.flatMap {
            ringBuffer.matchingEntry(forPage: session.page, context: $0)
        } : nil
        let coverImage = session.sourceImage ?? fallback?.image
        let coverNavHidden = fallback?.key.capturedNavHidden ?? session.sourceImageNavHidden
        var coveringSession = ActiveSession(
            seq: session.seq,
            sectionIndex: session.sectionIndex,
            page: session.page,
            targetPage: session.page,
            totalPages: session.totalPages,
            direction: coverDirection,
            reading: session.reading,
            kind: .sameSection,
            hasPrevSection: session.hasPrevSection,
            hasNextSection: session.hasNextSection,
            startX: session.startX,
            width: session.width,
            baseProgress: 0,
            progress: 1,
            isTouchDriven: false,
            commitContext: session.commitContext,
            isNativeChained: true,
            hasDeferredIntermediateCommit: session.hasDeferredIntermediateCommit,
            sourceNavHidden: session.sourceNavHidden,
            sourceImageNavHidden: coverNavHidden,
            sourceImage: coverImage,
            sourceImageTrackingSignature: fallback?.key.trackingSignature ?? session.sourceImageTrackingSignature,
            destinationImage: coverImage,
            destinationImageNavHidden: coverNavHidden,
            didStartLiveUnderneathJump: session.didStartLiveUnderneathJump,
            isLiveUnderneathRevealed: session.isLiveUnderneathRevealed
        )
        coveringSession.enterCovering(isCrossChapter: false)
        coveringSession.jsCommitDispatched = true
        coveringSession.displayLinkCompleted = true
        coveringSession.travelDirectionRecorded = true
        activeSession = coveringSession
        scheduleSafetyTimeout(seq: coveringSession.seq, nanoseconds: Self.commitSafetyTimeoutNanoseconds)
    }

    /// Returns `true` when JS rejected a same-section turn (`ok: true, committed: false, moved: false`).
    @discardableResult
    private func applyJSCommitResult(
        _ result: [String: Any]?,
        committed: Bool,
        kind: EBookSlideKind,
        direction: Int,
        expectedTargetPage: Int,
        commitContext: EBookSlideSnapshotContext?,
        shouldUpdateRingBuffer: Bool
    ) -> Bool {
        let ok = (result?["ok"] as? Bool) ?? false
        let moved = (result?["moved"] as? Bool) ?? false
        let reading = (result?["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let liveNavHidden = (result?["liveNavHidden"] as? Bool) ?? (direction > 0)
        let reportedTrackingSignature = result?["trackingSignature"] as? String
        let reportedSection = (result?["sectionIndex"] as? NSNumber)?.intValue
        let reportedPage = (result?["pageIndex"] as? NSNumber)?.intValue
        let reportedTotalPages = (result?["totalPages"] as? NSNumber)?.intValue
        let sectionEdges = resolvedSectionEdges(
            from: result,
            sectionIndex: reportedSection ?? commitContext?.sectionIndex
        )
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection

        guard committed else { return false }
        if (result?["supersededByChainedJump"] as? Bool) == true {
            pendingHighlightTransition = nil
            return false
        }

        if kind == .sameSection, ok, !moved, (result?["committed"] as? Bool) == false {
            // A rejected turn no longer owns the page. Clear any prior chained
            // highlight transition so cover lift cannot replay a stale reveal,
            // and reconcile through the live state path after the chain ends.
            pendingHighlightTransition = nil
            pendingStateSyncAfterActiveSession = true
            if let reportedSection, let currentSection = knownState?.context.sectionIndex ?? activeSession?.sectionIndex,
               reportedSection != currentSection {
                // The live reader already left our chapter. Do not chain from
                // its snapshots or discard a new chapter already published.
                markDeferredPurgeForActiveSession()
                pendingClearKnownStateAfterActiveSession = true
                if pendingChainedCommit?.sectionIndex == currentSection { pendingChainedCommit = nil }
                drainPendingPurgeIfIdle()
            }
            return true
        }

        if let token = (result?["highlightTransition"] as? NSNumber)?.intValue {
            let fromHidden = (result?["highlightTransitionFromHidden"] as? Bool)
                ?? activeSession?.sourceNavHidden
                ?? !liveNavHidden
            let toHidden = (result?["highlightTransitionToHidden"] as? Bool)
                ?? liveNavHidden
            pendingHighlightTransition = PendingHighlightTransition(
                token: token,
                fromHidden: fromHidden,
                toHidden: toHidden
            )
        } else {
            pendingHighlightTransition = nil
        }
        if let reportedTrackingSignature {
            if let deferred = pendingTrackingUpdate,
               kind == .sameSection, !pendingPurgeAfterActiveSession,
               deferred.context == commitContext, deferred.signature == reportedTrackingSignature {
                applyTrackingUpdate(deferred)
            }
            pendingTrackingUpdate = nil
        }

        let sectionMatchesContext = commitContext.map { ctx in
            (reportedSection == nil || reportedSection == ctx.sectionIndex)
                && (reportedTotalPages == nil || reportedTotalPages == ctx.totalPages)
        } ?? false
        if kind == .crossChapter || (kind == .sameSection && !sectionMatchesContext) {
            recordTravelDirection(direction, resetStreakToFull: true)
            if shouldUpdateRingBuffer {
                purgeRingBuffer()
            } else {
                markDeferredPurgeForActiveSession()
            }
            if let existing = knownState,
               let sectionIndex = reportedSection,
               let pageIndex = reportedPage,
               let totalPages = reportedTotalPages,
               EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(pageIndex, totalPages: totalPages) {
                let published = activeSession?.publishedChapterContext
                let updatedContext: EBookSlideSnapshotContext
                if let published, published.packageURL == existing.context.packageURL,
                   published.sectionIndex == sectionIndex, published.totalPages == totalPages {
                    updatedContext = published
                } else {
                    updatedContext = existing.context.withSection(sectionIndex: sectionIndex, totalPages: totalPages)
                }
#if os(iOS)
                if updatedContext != (published ?? existing.context) {
                    touchTracker?.invalidateTouchTarget()
                }
#endif
                if activeSession?.kind == .crossChapter {
                    activeSession?.publishedChapterContext = updatedContext
                }
                clearPendingCurrentInvalidation()
                knownState = existing.updating(
                    context: updatedContext,
                    pageIndex: pageIndex,
                    liveNavHidden: liveNavHidden,
                    trackingSignature: reportedTrackingSignature ?? existing.trackingSignature,
                    enabled: true,
                    reading: reading,
                    hasPrevSection: hasPrevSection,
                    hasNextSection: hasNextSection
                )
            }
            return false
        }

        if kind == .sameSection {
            let landedPage = reportedPage ?? expectedTargetPage
            if moved, let ctx = commitContext {
                if shouldUpdateRingBuffer {
                    promoteRingBufferToPage(
                        landedPage,
                        context: ctx,
                        preferredDirection: preferredHarvestDirection,
                        directionStreak: preferredHarvestDirectionStreak
                    )
                    prepareNearWindowEntriesForDisplay(around: landedPage, context: ctx)
                }
                clearPendingCurrentInvalidation()
                knownState = KnownState(
                    context: ctx,
                    pageIndex: landedPage,
                    liveNavHidden: liveNavHidden,
                    trackingSignature: reportedTrackingSignature ?? knownState?.trackingSignature ?? "",
                    themeBackground: knownState?.themeBackground ?? "",
                    enabled: true,
                    reading: reading,
                    hasPrevSection: hasPrevSection,
                    hasNextSection: hasNextSection
                )
            } else if !moved {
                if ok,
                   let actualPage = reportedPage,
                   let ctx = commitContext {
                    if shouldUpdateRingBuffer {
                        promoteRingBufferToPage(
                            actualPage,
                            context: ctx,
                            preferredDirection: preferredHarvestDirection,
                            directionStreak: preferredHarvestDirectionStreak
                        )
                        prepareNearWindowEntriesForDisplay(around: actualPage, context: ctx)
                    } else if actualPage != expectedTargetPage {
                        markDeferredPurgeForActiveSession()
                    }
                    clearPendingCurrentInvalidation()
                    knownState = KnownState(
                        context: ctx,
                        pageIndex: actualPage,
                        liveNavHidden: liveNavHidden,
                        trackingSignature: reportedTrackingSignature ?? knownState?.trackingSignature ?? "",
                        themeBackground: knownState?.themeBackground ?? "",
                        enabled: true,
                        reading: reading,
                        hasPrevSection: hasPrevSection,
                        hasNextSection: hasNextSection
                    )
                } else if shouldUpdateRingBuffer {
                    purgeRingBuffer()
                } else {
                    markDeferredPurgeForActiveSession()
                }
            }
        }
        return false
    }

    private func schedulePostTurnHarvest() {
        scheduleHarvestForKnownPage(
            maxNeighbors: activeMaxNeighborSnapshots(),
            immediateDelayNanoseconds: Self.postTurnImmediateHarvestDelayNanoseconds
        )
    }

    private func scheduleHarvestForKnownPage(maxNeighbors: Int, immediateDelayNanoseconds: UInt64) {
        guard let state = knownState, state.enabled else { return }
        let missing = ringBuffer.missingWindowTargets(
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors,
            requiredTrackingSignature: state.trackingSignature
        )
        let needsCurrent = ringBuffer.matchingEntry(
            forPage: state.pageIndex,
            context: state.context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature
        ) == nil
        guard pendingForceStateSyncHarvest || needsCurrent || !missing.isEmpty else { return }
        harvestPreflightRetryCount = 0
        let delay: UInt64
        if pendingForceStateSyncHarvest || needsCurrent {
            delay = immediateDelayNanoseconds
        } else if !rapidHarvestBatch(from: missing, for: state).isEmpty {
            delay = Self.rapidHarvestDelayNanoseconds
        } else {
            // Only a reverse neighbor with current tracking can wait for a chrome refresh.
            let needsNeighbor = missing.contains { target in
                target.isImmediateNeighbor && (
                    target.pageIndex == state.pageIndex + preferredHarvestDirection
                    || ringBuffer.matchingEntry(
                        forPage: target.pageIndex, context: state.context,
                        requiredTrackingSignature: state.trackingSignature
                    ) == nil
                )
            }
            delay = needsNeighbor ? immediateDelayNanoseconds : Self.postTurnLookaheadHarvestDelayNanoseconds
        }
        scheduleIdleHarvest(delayNanoseconds: delay)
    }

    private func rapidHarvestBatch(
        from missing: [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget],
        for state: KnownState
    ) -> [EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.WindowHarvestTarget] {
        guard let direction = harvestTurnCadence.rapidDirection(at: CACurrentMediaTime()) else { return [] }
        return ringBuffer.rapidHarvestBatch(
            from: missing,
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature,
            direction: direction
        )
    }

    private func dispatchJSCancelOnly(seq: Int) {
        guard seq > 0, let webView = host?.webView, host?.isWebViewUnloaded == false else { return }
        Task { @MainActor [weak self] in
            _ = await self?.callAsyncJS(
                """
                if (typeof window.manabiCompleteNativeSlideTurn === 'function') {
                    return await window.manabiCompleteNativeSlideTurn(seq, false);
                }
                return null;
                """,
                arguments: ["seq": seq],
                in: webView
            )
        }
    }

    private func cancelSessionAndNotifyJS(seq: Int, notifyJS: Bool) {
        let allowHarvest = endActiveSession(hideOverlay: true)
        if notifyJS {
            dispatchJSCancelOnly(seq: seq)
        }
        if allowHarvest, knownState?.enabled == true {
            scheduleIdleHarvest()
        }
    }

    private func endActiveSessionIfMatching(seq: Int) {
        guard activeSession?.seq == seq else { return }
        endActiveSession(hideOverlay: true)
    }

    private func matchesCommitDestination(_ pending: PendingBeginRequest) -> Bool {
        guard let state = knownState, let webView = pending.webView, host?.webView === webView else { return false }
        return pending.body["sectionIndex"] as? Int == state.context.sectionIndex
            && pending.body["page"] as? Int == state.pageIndex
            && pending.body["totalPages"] as? Int == state.context.totalPages
    }

    private func preemptForPendingChapterBegin() {
        guard let session = activeSession, session.kind == .crossChapter, session.jsCommitCompleted,
              let pending = pendingBeginAfterProtectedCommit, pending.requiredDestination == .chapter else { return }
        guard matchesCommitDestination(pending) else {
            pendingBeginAfterProtectedCommit = nil
            dispatchJSCancelOnly(seq: pending.seq)
            return
        }
        if session.isSettling { handleJSPreempt(["seq": session.seq]) }
    }

    @discardableResult
    private func replayPendingBeginIfAvailable() -> Bool {
        guard activeSession == nil,
              let pending = pendingBeginAfterProtectedCommit else {
            return false
        }
        pendingBeginAfterProtectedCommit = nil
        guard let webView = pending.webView,
              host?.isWebViewUnloaded == false else {
            dispatchJSCancelOnly(seq: pending.seq)
            return false
        }
        if !matchesCommitDestination(pending) {
            dispatchJSCancelOnly(seq: pending.seq)
            return false
        }
        if pending.requiredDestination == .chapter {
            lastNativeChainedTouchEndUptime = 0
            lastNativeChainedTouchEndSectionIndex = nil
        }
        handleBegin(
            pending.body,
            webView: webView,
            isChainedContinuation: pending.requiredDestination != .chapter,
            hasPendingFinish: pending.pendingFinish != nil
        )
        guard activeSession?.seq == pending.seq else {
            return activeSession != nil
        }
        if let latestProgress = pending.latestProgress {
            handleJSUpdate([
                "seq": pending.seq,
                "progress": latestProgress,
            ])
        }
        if let pendingFinish = pending.pendingFinish {
            var finishBody: [String: Any] = [
                "seq": pending.seq,
                "commit": pendingFinish.commit,
                "force": pendingFinish.force,
            ]
            if let velocity = pendingFinish.velocity {
                finishBody["velocity"] = velocity
            }
            handleJSFinish(finishBody)
        }
        if pending.preemptRequested {
            handleJSPreempt(["seq": pending.seq])
        }
        return activeSession != nil
    }

    /// Drains any deferred non-destructive invalidation once no session or JS commit is active.
    /// Returns `false` when the deferred invalidation suppressed re-harvesting (e.g. background/memoryWarning).
    @discardableResult
    private func drainPendingPurgeIfIdle() -> Bool {
        guard activeSession == nil, inFlightJSCommitTask == nil, pendingChainedCommit == nil else {
            return true
        }
        inputInterruptedDuringCommit = false
        if pendingPurgeAfterActiveSession {
            let shouldReschedule = pendingRescheduleAfterActiveSession
            let shouldClearKnownState = pendingClearKnownStateAfterActiveSession
            pendingPurgeAfterActiveSession = false
            pendingClearKnownStateAfterActiveSession = false
            clearPendingCurrentInvalidation()
            pendingForceStateSyncHarvest = shouldReschedule && pendingStateSyncAfterActiveSession
            pendingStateSyncAfterActiveSession = false
            pendingTrackingUpdate = nil
            pendingRescheduleAfterActiveSession = false
            if shouldClearKnownState { knownState = nil }
            // A deferred invalidation can preserve page identity even though
            // the interaction (for example, before backgrounding) has ended.
            if let pending = pendingBeginAfterProtectedCommit,
               shouldClearKnownState || pending.requiredDestination == .sameSection {
                pendingBeginAfterProtectedCommit = nil
                dispatchJSCancelOnly(seq: pending.seq)
            }
            purgeRingBuffer()
            if shouldReschedule && knownState == nil {
                scheduleIdleHarvest()
            }
            return shouldReschedule
        }
        if pendingCurrentInvalidationAfterActiveSession {
            let invalidatedPage = pendingCurrentInvalidationPageIndex
            let updatedLiveNavHidden = pendingCurrentInvalidationLiveNavHidden
            clearPendingCurrentInvalidation()
            if let existing = knownState,
               invalidatedPage == nil || invalidatedPage == existing.pageIndex {
                if let updatedLiveNavHidden {
                    knownState = existing.updating(liveNavHidden: updatedLiveNavHidden)
                }
                if let removedID = ringBuffer.removeEntry(forPage: existing.pageIndex) {
                    cancelDisplayPreparationTasks(for: [removedID])
                }
            }
        }
        if pendingStateSyncAfterActiveSession {
            pendingStateSyncAfterActiveSession = false
            if let deferred = pendingTrackingUpdate {
                pendingTrackingUpdate = nil
                if let existing = knownState, existing.context == deferred.context {
                    applyTrackingUpdate(deferred)
                    knownState = existing.updating(trackingSignature: deferred.signature)
                }
            }
            pendingForceStateSyncHarvest = true
            if knownState?.enabled == true {
                scheduleIdleHarvest()
            }
        }
        return true
    }

    @discardableResult
    private func endActiveSession(hideOverlay: Bool, skipPeekScrollRestore: Bool = false) -> Bool {
        cancelChapterPreparation()
        stopDisplayLink()
        pendingBeginSnapshotTask?.cancel()
        pendingBeginSnapshotTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        let touchPeekCurtain = activeTouchPeekCurtainImage
        activeTouchPeekCurtainImage = nil
        if harvestGate.isPeekActive && pendingPeekRestoreTask == nil {
            let needsRestore = harvestGate.cancelForInvalidation()
            if needsRestore {
                if !skipPeekScrollRestore, hideOverlay, overlayView.curtainImage == nil, let touchPeekCurtain {
                    overlayView.showCurtain(touchPeekCurtain)
                }
                triggerPeekRestoreIfNeeded(skipScrollRestore: skipPeekScrollRestore)
            }
        }
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
        let endedSession = activeSession
        activeSession = nil
        if hideOverlay {
            // If a rapid drag ended/cancelled while an aborted silent peek is still restoring
            // in WebContent, restore the curtain over the WebView until the restore finishes.
            // When the live drag used a synchronous `snapshotView` fallback (`touchPeekCurtain == nil`),
            // keep the current page's slide layer locked as cover until `triggerPeekRestoreIfNeeded` finishes.
            var keepSlideLayersUntilPeekRestore = false
            if pendingPeekRestoreTask != nil && !skipPeekScrollRestore {
                if overlayView.curtainImage == nil, let touchPeekCurtain {
                    overlayView.showCurtain(touchPeekCurtain)
                } else if overlayView.curtainImage != nil {
                    overlayView.restoreCurtainOverSlideLayers()
                } else if let endedSession, !endedSession.awaitingCurrentSnapshot {
                    let coverDirection = (endedSession.covering && endedSession.shouldCommit && endedSession.kind != .rubberBand && !endedSession.isLiveUnderneathRevealed)
                        ? endedSession.direction
                        : Self.coverLockDirectionForCurrentPage(
                            direction: endedSession.direction,
                            kind: endedSession.kind
                        )
                    overlayView.lockCommittedCover(direction: coverDirection)
                    keepSlideLayersUntilPeekRestore = true
                }
            }
            if !keepSlideLayersUntilPeekRestore {
                if let endedSession, endedSession.covering {
                    let coverMs = lastCoverLockedAt > 0 ? Int((CACurrentMediaTime() - lastCoverLockedAt) * 1000.0) : -1
#if DEBUG && os(iOS)
                    if (overlayView as? SlideTransitionOverlayView)?.curlEnabled == true {
                        os_signpost(.event, log: CurlMetrics.log, name: "Destination synchronization", "%d ms", coverMs)
                    }
#endif
                    Self.trace("overlayHide seq=\(endedSession.seq) p->\(endedSession.targetPage) coverHoldMs=\(coverMs) nbrWasNil=\(endedSession.destinationImage == nil)")
                }
                lastCoverLockedAt = 0
                setSlideTransitionActivePublished(false)
                if activeSession == nil {
                    overlayView.hideSlideLayers()
                }
            }
        }
        return drainPendingPurgeIfIdle()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func scheduleSafetyTimeout(seq: Int, nanoseconds: UInt64) {
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.handleSafetyTimeout(seq: seq)
        }
    }

    private func handleSafetyTimeout(seq: Int) {
        guard activeSession?.seq == seq else { return }
        if activeSession?.awaitingCommittedPaint == true {
            pendingTouchNeighborSnapshotTask?.cancel()
            pendingTouchNeighborSnapshotTask = nil
            finishNeighborPaintCapture(seq: seq)
            return
        }
        clearCommitPipelineState()
        cancelSessionAndNotifyJS(seq: seq, notifyJS: seq > 0)
    }

    // MARK: - Behind-the-Curtain 3-Slot Harvest

    private func needsHarvestForKnownState() -> Bool {
        guard let state = knownState, state.enabled else { return false }
        if pendingForceStateSyncHarvest { return true }
        let needsCurrent = ringBuffer.matchingEntry(
            forPage: state.pageIndex,
            context: state.context,
            requiredNavHidden: state.liveNavHidden,
            requiredTrackingSignature: state.trackingSignature
        ) == nil
        if needsCurrent { return true }
        return !ringBuffer.missingWindowTargets(
            currentPage: state.pageIndex,
            context: state.context,
            liveNavHidden: state.liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: activeMaxNeighborSnapshots(),
            requiredTrackingSignature: state.trackingSignature
        ).isEmpty
    }

    private func consumePendingReharvestIfReady() {
        guard pendingReharvestAfterCurrent,
              !harvestGate.isHarvesting,
              !harvestGate.isPeekActive,
              pendingPeekRestoreTask == nil else {
            return
        }
        pendingReharvestAfterCurrent = false
        if activeSession == nil, needsHarvestForKnownState() {
            scheduleIdleHarvest()
        }
    }

    private func cancelIdleHarvest() {
        idleHarvestTask?.task.cancel()
        idleHarvestTask = nil
    }

    private func scheduleIdleHarvest(delayNanoseconds: UInt64 = EBookNativeSlideCoordinator.idleHarvestDelayNanoseconds) {
        if let state = knownState, !state.enabled {
            cancelIdleHarvest()
            pendingReharvestAfterCurrent = false
            return
        }
        if harvestGate.isHarvesting || harvestGate.isPeekActive || pendingPeekRestoreTask != nil {
            pendingReharvestAfterCurrent = true
            return
        }
        // Repeated stateReady publications must not postpone an earlier refill.
        let deadline = DispatchTime.now().uptimeNanoseconds + delayNanoseconds
        if let pending = idleHarvestTask, pending.deadline <= deadline, pending.state == knownState { return }
        idleHarvestTask?.task.cancel()
        let task = Task { @MainActor [weak self] in
            let now = DispatchTime.now().uptimeNanoseconds
            if now < deadline { try? await Task.sleep(nanoseconds: deadline - now) }
            guard let self, !Task.isCancelled else { return }
            self.idleHarvestTask = nil
            self.startIdleHarvest()
        }
        idleHarvestTask = (task, deadline, knownState)
    }

    private func cancelHarvest(restorePeekIfNeeded: Bool) {
        cancelIdleHarvest()
        pendingReharvestAfterCurrent = false
        let needsRestore = harvestGate.cancelForInvalidation()
        activeHarvestTask?.cancel()
        activeHarvestTask = nil
        pendingTouchNeighborSnapshotTask?.cancel()
        pendingTouchNeighborSnapshotTask = nil
        if restorePeekIfNeeded && needsRestore {
            if overlayView.curtainImage == nil, let touchPeekCurtain = activeTouchPeekCurtainImage {
                overlayView.showCurtain(touchPeekCurtain)
            }
            activeTouchPeekCurtainImage = nil
            triggerPeekRestoreIfNeeded()
        } else if !needsRestore {
            activeTouchPeekCurtainImage = nil
            overlayView.hideCurtain()
        } else {
            activeTouchPeekCurtainImage = nil
        }
    }

    private func triggerPeekRestoreIfNeeded(skipScrollRestore: Bool = false) {
        guard pendingPeekRestoreTask == nil else { return }
        pendingPeekRestoreTaskID &+= 1
        let taskID = pendingPeekRestoreTaskID
        pendingPeekRestoreTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.pendingPeekRestoreTaskID == taskID {
                    self.pendingPeekRestoreTask = nil
                    self.consumePendingReharvestIfReady()
                }
            }
            guard let self, self.pendingPeekRestoreTaskID == taskID else { return }
            guard let webView = self.host?.webView,
                  self.host?.isWebViewUnloaded == false else {
                self.harvestGate.markPeekRestored()
                self.overlayView.hideCurtain()
                if self.activeSession == nil,
                   self.inFlightJSCommitTask == nil,
                   self.pendingChainedCommit == nil {
                    self.setSlideTransitionActivePublished(false)
                    if self.activeSession == nil {
                        self.overlayView.hideSlideLayers()
                    }
                }
                return
            }
            _ = await self.callAsyncJS(
                skipScrollRestore
                    ? """
                    if (typeof window.reader?.endSilentSnapshotPeek === 'function') {
                        return await window.reader.endSilentSnapshotPeek({ skipScrollRestore: true });
                    }
                    return null;
                    """
                    : """
                    if (typeof window.reader?.endSilentSnapshotPeek === 'function') {
                        return await window.reader.endSilentSnapshotPeek();
                    }
                    return null;
                    """,
                arguments: [:],
                in: webView
            )
            guard !Task.isCancelled, self.pendingPeekRestoreTaskID == taskID else { return }
            self.harvestGate.markPeekRestored()
            self.overlayView.hideCurtain()
            if self.activeSession == nil,
               self.inFlightJSCommitTask == nil,
               self.pendingChainedCommit == nil {
                self.setSlideTransitionActivePublished(false)
                if self.activeSession == nil {
                    self.overlayView.hideSlideLayers()
                }
            }
        }
    }

    private func isEnvironmentHarvestable(in webView: EnhancedWKWebView) -> Bool {
        guard let host,
              !host.isWebViewUnloaded,
              !host.hasSnapshotOverlay,
              webView.window != nil,
              webView.bounds.width >= 2,
              webView.bounds.height >= 2,
              activeSession == nil,
              inFlightJSCommitTask == nil,
              pendingChainedCommit == nil,
              pendingPeekRestoreTask == nil else {
            return false
        }
#if os(iOS)
        guard UIApplication.shared.applicationState == .active,
              touchTracker?.hasActiveTouch != true else {
            return false
        }
#elseif os(macOS)
        guard webView.window?.isVisible == true,
              !NSApplication.shared.isHidden else {
            return false
        }
#endif
        return true
    }

    private func canBeginHarvest(in webView: EnhancedWKWebView) -> Bool {
        isEnvironmentHarvestable(in: webView)
    }

    private func startIdleHarvest() {
        guard let webView = host?.webView, isEnvironmentHarvestable(in: webView) else { return }
        guard let token = harvestGate.tryBeginHarvest() else {
            pendingReharvestAfterCurrent = true
            return
        }
        activeHarvestTask = Task { @MainActor [weak self, weak webView] in
            guard let self else { return }
            guard let webView else {
                if self.harvestGate.generation == token {
                    self.activeHarvestTask = nil
                }
                self.harvestGate.finishHarvest(for: token)
                self.consumePendingReharvestIfReady()
                return
            }
            await self.runHarvest(token: token, webView: webView)
        }
    }

    private func scheduleBackgroundDisplayPreparation(
        for image: WebViewSnapshotPlatformImage,
        key: EBookSlideSnapshotCacheKey,
        entryID: UInt64
    ) {
#if os(iOS)
        displayPreparationTasks[entryID]?.cancel()
        displayPreparationTasks[entryID] = Task(priority: .utility) { @MainActor [weak self] in
            defer {
                self?.displayPreparationTasks.removeValue(forKey: entryID)
            }
            guard !Task.isCancelled else { return }
            guard let prepared = await image.byPreparingForDisplay(), !Task.isCancelled else { return }
            if self?.ringBuffer.replaceImageIfExactKeyMatches(
                prepared,
                for: key,
                expectedEntryID: entryID
            ) == true {
                self?.preparedDisplayEntryIDs.insert(entryID)
#if DEBUG
                if let self, let state = self.knownState, key.context == state.context,
                   abs(key.pageIndex - state.pageIndex) <= 1 {
                    self.prepareCurlWindow(around: state.pageIndex, context: state.context)
                }
#endif
            }
        }
#endif
    }

    private func takeFullBoundsSnapshot(
        of webView: EnhancedWKWebView,
        prepareForDisplay: Bool = true
    ) async -> WebViewSnapshotPlatformImage? {
        guard webView.window != nil,
              webView.bounds.width >= 2,
              webView.bounds.height >= 2 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.afterScreenUpdates = true
#if DEBUG && os(iOS)
        let captureID = OSSignpostID(log: CurlMetrics.log)
        os_signpost(.begin, log: CurlMetrics.log, name: "Snapshot", signpostID: captureID)
        defer { os_signpost(.end, log: CurlMetrics.log, name: "Snapshot", signpostID: captureID) }
#endif
        let rawImage: WebViewSnapshotPlatformImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, error in
#if DEBUG
                if let error {
                    Self.debugLogger.debug("takeSnapshot failed: \(error.localizedDescription, privacy: .public)")
                } else if let image {
                    Self.debugLogger.debug("takeSnapshot ok size=\(Int(image.size.width))x\(Int(image.size.height))")
                } else {
                    Self.debugLogger.debug("takeSnapshot returned nil image")
                }
#endif
                continuation.resume(returning: image)
            }
        }
        guard let rawImage else { return nil }
#if os(iOS)
        if prepareForDisplay {
            return await rawImage.byPreparingForDisplay() ?? rawImage
        }
        return rawImage
#else
        return rawImage
#endif
    }

    private func runHarvest(token: UInt64, webView: EnhancedWKWebView) async {
        var shouldScheduleTransientRetry = false
        var continuationDelayNanoseconds: UInt64?
        defer {
            if harvestGate.generation == token {
                activeHarvestTask = nil
            }
            harvestGate.finishHarvest(for: token)
            if shouldScheduleTransientRetry,
               activeSession == nil,
               knownState?.enabled != false {
                pendingReharvestAfterCurrent = false
                scheduleIdleHarvest(delayNanoseconds: Self.harvestPreflightRetryDelayNanoseconds)
            } else if let continuationDelayNanoseconds,
                      activeSession == nil,
                      knownState?.enabled != false,
                      needsHarvestForKnownState() {
                pendingReharvestAfterCurrent = false
                scheduleIdleHarvest(delayNanoseconds: continuationDelayNanoseconds)
            } else {
                consumePendingReharvestIfReady()
            }
        }
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        // An idle stateReady can publish a new page without cancelling
        // this harvest. Never let the older JS response prune that window.
        let preflightRevision = stateReadyRevision
        let rawPreflight = await callAsyncJS(
            """
            if (typeof window.reader?.canRunSilentSnapshotHarvest !== 'function') {
                return { ok: false, reason: 'missingReaderMethod' };
            }
            return window.reader.canRunSilentSnapshotHarvest({ includeExpandDiag: includeExpandDiag });
            """,
            arguments: ["includeExpandDiag": Self.isSlideTraceEnabled],
            in: webView
        ) as? [String: Any]
        guard harvestGate.isCurrent(token), !Task.isCancelled, preflightRevision == stateReadyRevision else { return }
        guard let preflight = rawPreflight, (preflight["ok"] as? Bool) == true else {
            let reason = (rawPreflight?["reason"] as? String) ?? "nilResult"
            Self.trace("harvestBlocked reason=\(reason) retry=\(harvestPreflightRetryCount)")
#if DEBUG
            Self.debugLogger.debug("harvest preflight blocked: \(reason, privacy: .public) retry=\(self.harvestPreflightRetryCount)")
#endif
            if Self.isTransientHarvestPreflightFailure(reason: reason),
               harvestPreflightRetryCount < Self.maxHarvestPreflightRetries {
                harvestPreflightRetryCount += 1
                shouldScheduleTransientRetry = true
            }
            return
        }
        harvestPreflightRetryCount = 0
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        let packageURL = (preflight["packageURL"] as? String) ?? ""
        let sectionIndex = (preflight["sectionIndex"] as? NSNumber)?.intValue ?? 0
        let currentPage = (preflight["pageIndex"] as? NSNumber)?.intValue ?? 0
        let totalPages = (preflight["totalPages"] as? NSNumber)?.intValue ?? 0
        let liveNavHidden = (preflight["liveNavHidden"] as? Bool) ?? false
        let presentationSignature = (preflight["presentationSignature"] as? String) ?? ""
        let trackingSignature = (preflight["trackingSignature"] as? String) ?? ""
        let themeBackground = (preflight["themeBackground"] as? String) ?? ""
        let reading = (preflight["reading"] as? String).flatMap(EBookSlideReadingDirection.init(rawValue:))
            ?? knownState?.reading ?? .ltr
        let sectionEdges = resolvedSectionEdges(from: preflight, sectionIndex: sectionIndex)
        let hasPrevSection = sectionEdges.hasPrevSection
        let hasNextSection = sectionEdges.hasNextSection
        if let expandDiag = preflight["expandDiag"] as? String, !expandDiag.isEmpty {
            Self.trace("harvestExpandDiag s=\(sectionIndex) p=\(currentPage)/\(totalPages) \(expandDiag)")
        }
        guard EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.isValidReadablePage(currentPage, totalPages: totalPages) else {
            return
        }

        let context = EBookSlideSnapshotContext(
            packageURL: packageURL,
            sectionIndex: sectionIndex,
            totalPages: totalPages,
            presentationSignature: presentationSignature,
            viewportSize: webView.bounds.size
        )
        let maxNeighbors = activeMaxNeighborSnapshots(for: webView)
        let evictedEntryIDs = ringBuffer.pruneToWindow(
            around: currentPage,
            context: context,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors
        )
        if ringBuffer.isEmpty {
            cancelDisplayPreparationTasks()
        } else if !evictedEntryIDs.isEmpty {
            cancelDisplayPreparationTasks(for: evictedEntryIDs)
        }
        if let previous = knownState, previous.context != context || previous.pageIndex != currentPage {
            harvestTurnCadence = HarvestTurnCadence()
        }
        let state = KnownState(
            context: context,
            pageIndex: currentPage,
            liveNavHidden: liveNavHidden,
            trackingSignature: trackingSignature,
            themeBackground: themeBackground,
            enabled: true,
            reading: reading,
            hasPrevSection: hasPrevSection,
            hasNextSection: hasNextSection
        )
        knownState = state
        pendingForceStateSyncHarvest = false
        updatePageUndoSequence((preflight["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0)
        recordCurrentPageReadState(PageReadSample(preflight), pageIndex: currentPage, context: context, trackingSignature: trackingSignature)

        // Step A: Capture stationary `current` if missing or stale for liveNavHidden/trackingSignature.
        var currentImage = ringBuffer.matchingEntry(
            forPage: currentPage,
            context: context,
            requiredNavHidden: liveNavHidden,
            requiredTrackingSignature: trackingSignature
        )?.image

        let harvestPassStart = CACurrentMediaTime()
        if currentImage == nil {
            let curSnapStart = CACurrentMediaTime()
            guard let captured = await takeFullBoundsSnapshot(of: webView, prepareForDisplay: false) else { return }
            let curSnapMs = Int((CACurrentMediaTime() - curSnapStart) * 1000.0)
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                Self.trace("harvestCurrent CANCELLED snapMs=\(curSnapMs)")
                return
            }
            // Verify JS is still stationary on the same page before caching `current`.
            guard let verify = await callAsyncJS(
                """
                if (typeof window.reader?.canRunSilentSnapshotHarvest !== 'function') return { ok: false };
                return window.reader.canRunSilentSnapshotHarvest();
                """,
                arguments: [:],
                in: webView
            ) as? [String: Any],
                  (verify["ok"] as? Bool) == true,
                  (verify["packageURL"] as? String) == packageURL,
                  (verify["sectionIndex"] as? NSNumber)?.intValue == sectionIndex,
                  (verify["pageIndex"] as? NSNumber)?.intValue == currentPage,
                  (verify["totalPages"] as? NSNumber)?.intValue == totalPages,
                  (verify["liveNavHidden"] as? Bool) == liveNavHidden,
                  (verify["presentationSignature"] as? String) == presentationSignature,
                  (verify["trackingSignature"] as? String) == trackingSignature else {
                Self.trace("harvestCurrent VERIFY_MISMATCH p=\(currentPage) snapMs=\(curSnapMs)")
                if harvestGate.isCurrent(token), activeSession == nil, knownState?.enabled == true {
                    scheduleIdleHarvest()
                }
                return
            }
            Self.trace("harvestCurrent OK p=\(currentPage) snapMs=\(curSnapMs)")
            guard harvestGate.isCurrent(token) else { return }
            let verifiedTrackingSignature = (verify["trackingSignature"] as? String) ?? trackingSignature
            let key = EBookSlideSnapshotCacheKey(
                context: context,
                pageIndex: currentPage,
                capturedNavHidden: liveNavHidden,
                trackingSignature: verifiedTrackingSignature
            )
            if let entryID = storeInRingBuffer(captured, for: key, anchorPage: currentPage, maxNeighbors: maxNeighbors) {
                scheduleBackgroundDisplayPreparation(for: captured, key: key, entryID: entryID)
            }
            currentImage = captured
        }

        // Step B: Cover only the selected missing pages in this pass.
        let missing = ringBuffer.missingWindowTargets(
            currentPage: currentPage,
            context: context,
            liveNavHidden: liveNavHidden,
            preferredDirection: preferredHarvestDirection,
            directionStreak: preferredHarvestDirectionStreak,
            maxNeighbors: maxNeighbors,
            requiredTrackingSignature: trackingSignature
        )
        guard !missing.isEmpty, let curtain = currentImage else { return }
        guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else { return }

        let rapidBatch = rapidHarvestBatch(from: missing, for: state)
        let batch = rapidBatch.isEmpty ? Self.harvestBatch(missing, liveNavHidden: liveNavHidden) : rapidBatch
        let hasMoreTargetsAfterBatch = missing.count > batch.count
        Self.trace("harvestBatchStart p=\(currentPage)/\(totalPages) maxNbr=\(maxNeighbors) batch=[\(batch.map { "\($0.pageIndex)\($0.simulatedNavHidden ? "H" : "V")" }.joined(separator: ","))] remaining=\(missing.count) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")

        overlayView.showCurtain(curtain)
        CATransaction.flush()

        var enteredPeek = false
        var completedFullBatch = true
        var storedCount = 0
        for target in batch {
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                completedFullBatch = false
                break
            }
            guard harvestGate.markPeekEntered(for: token) else {
                completedFullBatch = false
                break
            }
            enteredPeek = true
            let peekStart = CACurrentMediaTime()
            let peekResult = await callAsyncJS(
                """
                if (typeof window.reader?.beginSilentSnapshotPeek !== 'function') {
                    return { ok: false };
                }
                return await window.reader.beginSilentSnapshotPeek({
                    page: page,
                    simulatedNavHidden: simulatedNavHidden
                });
                """,
                arguments: [
                    "page": target.pageIndex,
                    "simulatedNavHidden": target.simulatedNavHidden,
                ],
                in: webView
            ) as? [String: Any]
            let peekMs = Int((CACurrentMediaTime() - peekStart) * 1000.0)
            guard (peekResult?["ok"] as? Bool) == true,
                  harvestGate.isCurrent(token),
                  canBeginHarvest(in: webView) else {
                Self.trace("harvestPage ABORT_PEEK p=\(target.pageIndex) peekMs=\(peekMs) ok=\(peekResult?["ok"] ?? false)")
                completedFullBatch = false
                break
            }
            if let pageState = PageReadState(peek: peekResult, undoSequence: self.pageUndoSequence) {
                recordPageReadState(
                    pageState,
                    forPage: target.pageIndex,
                    context: context,
                    trackingSignature: trackingSignature
                )
            }
#if os(iOS)
            webView.layoutIfNeeded()
#elseif os(macOS)
            webView.layoutSubtreeIfNeeded()
#endif
            let snapStart = CACurrentMediaTime()
            guard let neighborImage = await takeFullBoundsSnapshot(of: webView, prepareForDisplay: false) else {
                completedFullBatch = false
                break
            }
            let snapMs = Int((CACurrentMediaTime() - snapStart) * 1000.0)
            guard harvestGate.isCurrent(token), canBeginHarvest(in: webView) else {
                Self.trace("harvestPage ABORT_SNAP p=\(target.pageIndex) peekMs=\(peekMs) snapMs=\(snapMs)")
                completedFullBatch = false
                break
            }
            let key = EBookSlideSnapshotCacheKey(
                context: context,
                pageIndex: target.pageIndex,
                capturedNavHidden: target.simulatedNavHidden,
                trackingSignature: trackingSignature,
                readProofToken: (peekResult?["nativeSlideReadProofToken"] as? NSNumber)?.intValue
            )
            guard let entryID = storeInRingBuffer(neighborImage, for: key, anchorPage: currentPage, maxNeighbors: maxNeighbors) else {
                completedFullBatch = false
                break
            }
            storedCount += 1
            Self.trace("harvestPage OK p=\(target.pageIndex) navH=\(target.simulatedNavHidden) peekMs=\(peekMs) snapMs=\(snapMs) canSkip=\(peekResult?["traceCanSkip"] ?? "-") hyd=\(peekResult?["traceDidHydrate"] ?? "-") navSync=\(peekResult?["traceNavSync"] ?? "-") domMs=\(peekResult?["traceDomMs"] ?? "-") rafMs=\(peekResult?["traceRafMs"] ?? "-")")
            if abs(target.pageIndex - currentPage) <= EBookSlideSnapshotRingBuffer<WebViewSnapshotPlatformImage>.displayPreparationRadius {
                scheduleBackgroundDisplayPreparation(for: neighborImage, key: key, entryID: entryID)
            }
#if DEBUG
            Self.debugLogger.debug("harvest stored window page p=\(target.pageIndex) navHidden=\(target.simulatedNavHidden) immediate=\(target.isImmediateNeighbor)")
#endif
        }

        // Step D: Always restore Page k + wait 2 rAFs before lowering the curtain —
        // but ONLY when this harvest token still owns the gate so a superseded harvest
        // never tears down a live-underneath jump or a newer harvest's curtain/peek.
        let restoreStart = CACurrentMediaTime()
        if harvestGate.isCurrent(token) {
            if enteredPeek {
                if let existingRestore = pendingPeekRestoreTask {
                    await existingRestore.value
                } else if harvestGate.isPeekActive {
                    triggerPeekRestoreIfNeeded()
                    if let restoreTask = pendingPeekRestoreTask {
                        await restoreTask.value
                    }
                } else {
                    overlayView.hideCurtain()
                }
            } else {
                overlayView.hideCurtain()
            }
        }
        Self.trace("harvestBatchEnd stored=\(storedCount)/\(batch.count) full=\(completedFullBatch) restoreMs=\(Int((CACurrentMediaTime() - restoreStart) * 1000.0)) totalMs=\(Int((CACurrentMediaTime() - harvestPassStart) * 1000.0)) cached=[\(ringBuffer.cachedPagesSummaryForTrace)]")
        if completedFullBatch,
           storedCount == batch.count,
           hasMoreTargetsAfterBatch,
           harvestGate.isCurrent(token) {
            let remaining = ringBuffer.missingWindowTargets(
                currentPage: currentPage,
                context: context,
                liveNavHidden: liveNavHidden,
                preferredDirection: preferredHarvestDirection,
                directionStreak: preferredHarvestDirectionStreak,
                maxNeighbors: maxNeighbors,
                requiredTrackingSignature: trackingSignature
            )
            if !remaining.isEmpty && remaining.count < missing.count {
                continuationDelayNanoseconds = rapidHarvestBatch(from: remaining, for: state).isEmpty
                    ? Self.lookaheadContinuationHarvestDelayNanoseconds
                    : Self.rapidHarvestDelayNanoseconds
            }
        }
    }

    private func callAsyncJS(
        _ body: String,
        arguments: [String: Any],
        in webView: EnhancedWKWebView
    ) async -> Any? {
#if DEBUG
        if let override = callAsyncJSOverrideForTesting {
            return await override(body, arguments)
        }
#endif
        return try? await webView.callAsyncJavaScriptUsingCompletionHandler(
            body,
            arguments: arguments,
            in: nil,
            contentWorld: .page
        )
    }

#if DEBUG
    internal var callAsyncJSOverrideForTesting: (@MainActor (String, [String: Any]) async -> Any?)?
    internal var hasPendingHighlightTransitionForTesting: Bool { pendingHighlightTransition != nil }
    internal var activeSessionSeqForTesting: Int? { activeSession?.seq }
    internal var activeSessionPageForTesting: Int? { activeSession?.page }
    internal var activeSessionTargetPageForTesting: Int? { activeSession?.targetPage }
    internal var activeSessionOwnsLiveUnderneathJumpForTesting: Bool { activeSession?.ownsLiveUnderneathJump ?? false }
    internal var activeSessionDirectionForTesting: Int? { activeSession?.direction }
    internal var activeSessionDestinationNavHiddenForTesting: Bool? { activeSession?.destinationNavHidden }
    internal var activeSessionKindForTesting: EBookSlideKind? { activeSession?.kind }
    internal var activeSessionIsNativeChainedForTesting: Bool { activeSession?.isNativeChained ?? false }
    internal var activeSessionHasPrevSectionForTesting: Bool? { activeSession?.hasPrevSection }
    internal var activeSessionHasNextSectionForTesting: Bool? { activeSession?.hasNextSection }
    internal func runIdleHarvestForTesting() async {
        cancelIdleHarvest()
        startIdleHarvest()
        await activeHarvestTask?.value
    }

    internal var knownStatePageIndexForTesting: Int? { knownState?.pageIndex }
    internal var knownStateLiveNavHiddenForTesting: Bool? { knownState?.liveNavHidden }
    internal var knownStateTrackingSignatureForTesting: String? { knownState?.trackingSignature }
    internal var knownStateHasPrevSectionForTesting: Bool? { knownState?.hasPrevSection }
    internal var knownStateHasNextSectionForTesting: Bool? { knownState?.hasNextSection }
    internal var ringBufferCachedPageCountForTesting: Int { ringBuffer.cachedPageCount }
    internal func ringBufferHasPageForTesting(_ pageIndex: Int) -> Bool {
        guard let ctx = knownState?.context else { return false }
        return ringBuffer.matchingEntry(forPage: pageIndex, context: ctx) != nil
    }
    internal var isPendingPurgeAfterActiveSessionForTesting: Bool { pendingPurgeAfterActiveSession }
    internal var isRestoringInterruptedHarvestForTesting: Bool { restoringInterruptedHarvest }
    internal var isPendingCurrentInvalidationAfterActiveSessionForTesting: Bool {
        pendingCurrentInvalidationAfterActiveSession
    }
    internal var isPendingStateSyncAfterActiveSessionForTesting: Bool {
        pendingStateSyncAfterActiveSession
    }
    internal var isPendingForceStateSyncHarvestForTesting: Bool {
        pendingForceStateSyncHarvest
    }
    internal var idleHarvestDeadlineForTesting: UInt64? { idleHarvestTask?.deadline }
    internal var hasScheduledIdleHarvestForTesting: Bool {
        idleHarvestTask != nil || pendingReharvestAfterCurrent
    }
    internal var preparedDisplayEntryIDsForTesting: Set<UInt64> { preparedDisplayEntryIDs }
    internal var preferredHarvestDirectionForTesting: Int { preferredHarvestDirection }
    internal var preferredHarvestDirectionStreakForTesting: Int { preferredHarvestDirectionStreak }
    internal var hasCommitPipelineWorkForTesting: Bool {
        inFlightJSCommitTask != nil || pendingChainedCommit != nil
    }
    internal var activeDisplayLinkPreferredFrameRateRangeForTesting: CAFrameRateRange? {
        displayLink?.preferredFrameRateRange
    }

    internal func fireSafetyTimeoutForTesting(seq: Int) { handleSafetyTimeout(seq: seq) }

    internal func advanceCompositorSettleForTesting(remainingMs: Double) {
        guard let session = activeSession, session.compositorSettling else { return }
        displayLink?.isPaused = true
        updateCompositorSettle(elapsedMs: session.settleDurationMs - remainingMs)
    }

    internal func storeSnapshotForTesting(
        _ image: WebViewSnapshotPlatformImage,
        for key: EBookSlideSnapshotCacheKey,
        anchorPage: Int? = nil
    ) {
        _ = storeInRingBuffer(image, for: key, anchorPage: anchorPage)
    }

    internal func markPreparedDisplayEntryForTesting(_ entryID: UInt64) {
        preparedDisplayEntryIDs.insert(entryID)
    }

    internal func lastStoredEntryIDForTesting() -> UInt64? {
        ringBuffer.lastStoredEntryID
    }

    internal func setActiveSessionDestinationImageForTesting(_ image: WebViewSnapshotPlatformImage?) {
        activeSession?.destinationImage = image
    }

    internal func markPeekActiveForTesting() {
        if let token = harvestGate.tryBeginHarvest() {
            _ = harvestGate.markPeekEntered(for: token)
        }
    }

    internal var isPeekActiveForTesting: Bool { harvestGate.isPeekActive }
    internal var hasPendingPeekRestoreForTesting: Bool { pendingPeekRestoreTask != nil }

    internal func seedPendingChainedCommitForTesting(
        sessionSeq: Int = -99,
        sectionIndex: Int = 0,
        targetPage: Int = 2,
        direction: Int = 1,
        kind: EBookSlideKind = .sameSection
    ) {
        pendingChainedCommit = PendingChainedCommit(
            sessionSeq: sessionSeq,
            sectionIndex: sectionIndex,
            targetPage: targetPage,
            direction: direction,
            kind: kind,
            context: knownState?.context,
            sourceNavHidden: nil
        )
    }

    internal func finishInFlightCommitTaskForTesting() {
        inFlightJSCommitTask?.cancel()
        inFlightJSCommitTask = nil
        inFlightJSCommitID = nil
    }

    internal func applyJSCommitResultForTesting(
        _ result: [String: Any]?,
        committed: Bool,
        kind: EBookSlideKind,
        direction: Int,
        expectedTargetPage: Int,
        commitContext: EBookSlideSnapshotContext?,
        shouldUpdateRingBuffer: Bool
    ) {
        applyJSCommitResult(
            result,
            committed: committed,
            kind: kind,
            direction: direction,
            expectedTargetPage: expectedTargetPage,
            commitContext: commitContext,
            shouldUpdateRingBuffer: shouldUpdateRingBuffer
        )
    }
#endif
}


