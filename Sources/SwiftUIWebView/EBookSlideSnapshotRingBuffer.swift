import Foundation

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
    // Only a verified capture of the settled live page can cover background
    // work. A neighbor can match layout and tracking yet contain preview paint.
    let stationaryPaint: String?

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
        readProofToken: Int?,
        stationaryPaint: String? = nil
    ) {
        self.stationaryPaint = stationaryPaint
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

    func stationaryImage(for key: EBookSlideSnapshotCacheKey) -> Image? {
        guard key.stationaryPaint != nil, let entry = entriesByPage[key.pageIndex],
              entry.key == key else { return nil }
        return entry.image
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
