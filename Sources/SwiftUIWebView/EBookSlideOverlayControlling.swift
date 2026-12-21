import Foundation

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
    func revealLiveWebViewUnderneath(_ webView: EnhancedWKWebView, direction: Int)
    func lockCommittedCover(direction: Int)
    func hideSlideLayers()
    func resetAndHide()
}

extension EBookSlideOverlayControlling {
    func retireMarkReadUndoAppearance() {}
    func revealLiveWebViewUnderneath(_: EnhancedWKWebView, direction _: Int) {}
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
