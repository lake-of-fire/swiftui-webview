import Foundation

/// Painted cards follow the tracking signature. A live Undo offer is
/// independent of paint, but only for its verified page, layout and receipt.
struct EBookSlideReadCache {
    struct PageReadState {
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
    struct PageReadSample {
        let state: PageReadState
        let undoSequence: UInt64

        init?(_ payload: [String: Any]) {
            guard let isRead = payload["currentPageIsRead"] as? Bool else { return nil }
            undoSequence = (payload["pageUndoSequence"] as? NSNumber)?.uint64Value ?? 0
            state = PageReadState(isRead: isRead,
                canUnmark: undoSequence != 0 && payload["currentPageCanUnmark"] as? Bool == true)
        }
    }

    private(set) var undoSequence: UInt64 = 0
    private var retiredThrough: UInt64 = 0
    enum Source { case snapshot, publication, offerBeforePaint }

    // An offer may precede the paint signature of its Mark. Keep this single
    // observation separate so a late tracking proof can still reuse other pages.
    private struct ConfirmedRead {
        let page: Int
        let sequence: UInt64
        var signature: String?
    }
    private var confirmedRead: ConfirmedRead?
    private var context: EBookSlideSnapshotContext?
    private var signature = ""
    private var states: [Int: PageReadState] = [:]

    mutating func purgePages() {
        states.removeAll()
        confirmedRead = nil
        context = nil
        signature = ""
    }

    mutating func setUndoSequence(_ sequence: UInt64) {
        guard sequence != undoSequence else { return }
        retiredThrough = max(retiredThrough, undoSequence)
        undoSequence = sequence
        if sequence != 0 { confirmedRead = nil }
        states = states.mapValues { PageReadState(isRead: $0.isRead, canUnmark: false) }
    }

    func acceptsOffer(_ sample: PageReadSample) -> Bool {
        sample.state.canUnmark && sample.undoSequence > retiredThrough && sample.undoSequence >= undoSequence
    }

    func lastReadBit(for page: Int, context: EBookSlideSnapshotContext) -> Bool? {
        guard self.context == context else { return nil }
        return confirmedRead?.page == page ? true : states[page]?.isRead
    }

    func state(for page: Int, context: EBookSlideSnapshotContext?, signature: String) -> PageReadState? {
        guard let context, self.context == context else { return nil }
        if let read = confirmedRead, read.page == page,
           read.sequence == undoSequence || read.signature == nil || read.signature == signature {
            return PageReadState(isRead: true, canUnmark: read.sequence == undoSequence)
        }
        guard signature.isEmpty || self.signature == signature else { return nil }
        return states[page]
    }

    mutating func commitTrackingSignature(_ signature: String, context: EBookSlideSnapshotContext) {
        guard self.context == context, let read = confirmedRead else { return }
        if read.signature == nil || read.sequence == undoSequence {
            confirmedRead?.signature = signature
        } else if read.signature != signature {
            confirmedRead = nil
        }
    }

    mutating func retain(_ pages: Set<Int>, context: EBookSlideSnapshotContext, from: String, to: String) {
        guard self.context == context, signature == from else { return }
        states = states.filter { pages.contains($0.key) }
        signature = to
        commitTrackingSignature(to, context: context)
    }

    mutating func record(_ state: PageReadState, page: Int, context: EBookSlideSnapshotContext,
                         signature: String, source: Source = .snapshot) {
        if self.context != context {
            purgePages()
            self.context = context
        } else if self.signature != signature {
            states.removeAll(keepingCapacity: true)
            commitTrackingSignature(signature, context: context)
        }
        self.signature = signature
        if source != .snapshot && state.canUnmark && undoSequence != 0 {
            confirmedRead = ConfirmedRead(page: page, sequence: undoSequence,
                                          signature: source == .offerBeforePaint ? nil : signature)
        } else if confirmedRead?.page == page && !state.canUnmark {
            confirmedRead = nil
        }
        states[page] = state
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
    public private(set) var markReadCanUnmark: Bool
    // Cached read and eligibility bits can change while an action is in
    // flight. Capture the pressed direction once, independently of those bits.
    fileprivate var pendingMarkReadState: EBookMarkReadState?
    public var markReadCommandPending: Bool { pendingMarkReadState != nil }
    var markReadState: EBookMarkReadState {
        pendingMarkReadState ?? EBookMarkReadState(
            isRead: markReadIsRead, canUnmark: markReadCanUnmark, commandPending: false
        )
    }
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
        self.pendingMarkReadState = markReadCommandPending
            ? EBookMarkReadState(isRead: markReadIsRead, canUnmark: markReadCanUnmark, commandPending: true)
            : nil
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
    private let pendingMarkReadState: EBookMarkReadState?
    public var currentPageMarkReadCommandPending: Bool { pendingMarkReadState != nil }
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
        self.pendingMarkReadState = currentPageMarkReadCommandPending
            ? EBookMarkReadState(isRead: currentPageIsRead, canUnmark: currentPageCanUnmark, commandPending: true)
            : nil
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
        var labels = EBookSlideSheetLabels(
            topPrimaryText: topPrimary,
            topSecondaryText: topSecondary,
            bottomPercentText: resolvedPercent,
            topInset: topInset,
            bottomPadding: bottomPadding,
            showsMarkReadButton: resolvedMarkRead.visible,
            markReadIsRead: resolvedMarkRead.isRead,
            markReadCanUnmark: canUnmark,
            markReadNavHidden: resolvedMarkReadNavHidden,
            markReadBottomPadding: markReadBottomPadding,
            isDarkMode: isDarkMode
        )
        if isLiveAnchor { labels.pendingMarkReadState = pendingMarkReadState }
        return labels
    }
}
