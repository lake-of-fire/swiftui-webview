import Foundation

public struct EBookSlideSheetLabels: Equatable, Sendable {
    public let topPrimaryText: String
    public let topSecondaryText: String
    public let bottomPercentText: String
    public let topInset: CGFloat
    public let bottomPadding: CGFloat
    public let showsMarkReadButton: Bool
    public let markReadIsRead: Bool
    public private(set) var markReadCanUnmark: Bool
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

    mutating func retireMarkReadUndo() {
        markReadCanUnmark = false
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
    public private(set) var currentPageCanUnmark: Bool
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

    mutating func retireMarkReadUndo() {
        currentPageCanUnmark = false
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
