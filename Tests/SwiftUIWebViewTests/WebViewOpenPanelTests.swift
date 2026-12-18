#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import SwiftUIWebView

@MainActor
private final class UploadPanelParameters: WKOpenPanelParameters {
    var supportsMultipleSelection = false
    var supportsDirectories = false

    override var allowsMultipleSelection: Bool { supportsMultipleSelection }
    override var allowsDirectories: Bool { supportsDirectories }
}

@MainActor
private final class UploadOpenPanel: NSOpenPanel {
    var selection: [URL] = []
    var response: NSApplication.ModalResponse = .OK

    override var url: URL? { selection.first }
    override var urls: [URL] { selection }

    override func begin(completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
        handler(response)
    }
}

@MainActor
private final class UploadPanelFrameProbe: NSObject, WKScriptMessageHandler {
    let ready = XCTestExpectation(description: "upload panel source frame")
    var frame: WKFrameInfo?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard frame == nil, message.frameInfo.isMainFrame else { return }
        frame = message.frameInfo
        ready.fulfill()
    }
}

@MainActor
final class WebViewOpenPanelTests: XCTestCase {
    func testSingleFileInputDisablesMultipleSelection() async throws {
        let panel = makePanel()
        panel.selection = [URL(fileURLWithPath: "/tmp/upload.txt")]

        let result = try await runPanel(panel, parameters: UploadPanelParameters())

        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertFalse(panel.canChooseDirectories)
        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertEqual(result, panel.selection)
    }

    func testMultipleFileInputReturnsEverySelectedURL() async throws {
        let parameters = UploadPanelParameters()
        parameters.supportsMultipleSelection = true
        let panel = makePanel()
        panel.selection = [
            URL(fileURLWithPath: "/tmp/first.txt"),
            URL(fileURLWithPath: "/tmp/二番目.txt")
        ]

        let result = try await runPanel(panel, parameters: parameters)

        XCTAssertTrue(panel.allowsMultipleSelection)
        XCTAssertEqual(result, panel.selection)
    }

    func testDirectoryInputPermitsDirectorySelection() async throws {
        let parameters = UploadPanelParameters()
        parameters.supportsDirectories = true
        let panel = makePanel()
        panel.selection = [URL(fileURLWithPath: "/tmp/upload-folder", isDirectory: true)]

        let result = try await runPanel(panel, parameters: parameters)

        XCTAssertTrue(panel.canChooseDirectories)
        XCTAssertEqual(result, panel.selection)
    }

    func testCancelDiscardsPanelSelection() async throws {
        let panel = makePanel()
        panel.selection = [URL(fileURLWithPath: "/tmp/upload.txt")]
        panel.response = .cancel

        let result = try await runPanel(panel, parameters: UploadPanelParameters())
        XCTAssertNil(result)
    }

    func testAbortedPanelCompletesWithNoSelection() async throws {
        let panel = makePanel()
        panel.response = .abort

        let result = try await runPanel(panel, parameters: UploadPanelParameters())
        XCTAssertNil(result)
    }

    private func makePanel() -> UploadOpenPanel {
        _ = NSApplication.shared
        return UploadOpenPanel()
    }

    private func runPanel(
        _ panel: UploadOpenPanel,
        parameters: UploadPanelParameters,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [URL]? {
        let navigator = WebViewNavigator()
        let view = WebView(navigator: navigator, state: .constant(.empty))
        let coordinator = view.makeCoordinatorForTesting()
        // WebKit owns the backing frame. A directly initialized WKFrameInfo
        // can trap in dealloc and terminate the entire XCTest worker.
        let probe = UploadPanelFrameProbe()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(probe, name: "uploadPanelFrame")
        defer { configuration.userContentController.removeScriptMessageHandler(forName: "uploadPanelFrame") }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString("<script>window.webkit.messageHandlers.uploadPanelFrame.postMessage(1)</script>",
                               baseURL: nil)
        await fulfillment(of: [probe.ready], timeout: 10)
        let sourceFrame = try XCTUnwrap(probe.frame, file: file, line: line)
        navigator.webView = webView
        defer { navigator.webView = nil }
        coordinator.makeOpenPanel = { panel }
        var result: [URL]?
        var completionCount = 0

        coordinator.webView(
            webView,
            runOpenPanelWith: parameters,
            initiatedByFrame: sourceFrame
        ) { urls in
            completionCount += 1
            result = urls
        }

        XCTAssertEqual(completionCount, 1, file: file, line: line)
        return result
    }
}
#endif
