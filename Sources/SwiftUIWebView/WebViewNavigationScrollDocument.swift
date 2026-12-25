import WebKit

/// A presentation identity for scroll messages from one committed main document.
struct WebViewNavigationScrollDocument {
    let context: WebViewDocumentCallbackContext
    let identifier: String

    init(context: WebViewDocumentCallbackContext, sequence: UInt64) {
        self.context = context
        let digits = String(sequence, radix: 16)
        identifier = String(repeating: "0", count: 16 - digits.count) + digits
    }

    static let senderField = "scrollDocument"
    static let documentProperty = "__swiftUIWebViewNavigationScrollDocument"

    // Sequences are fixed-width and process-wide. A late invocation from a
    // retired coordinator cannot overwrite a newer mark on the same DOM.
    static let installJavaScript = """
    const prior = document.\(documentProperty);
    if (typeof prior !== 'string' || prior < identifier) {
      Object.defineProperty(document, '\(documentProperty)', {
        value: identifier, writable: true, configurable: true
      });
      document.dispatchEvent?.(new Event('swiftUIWebViewNavigationScrollDocumentChanged'));
    }
    """

    static func requiresSender(name: String, body: [String: Any]) -> Bool {
        if name == "ebookSlideController" { return true }
        if name == "ebookNavigationVisibility" {
            return body["source"] as? String == "nonEBookDocumentScroll"
        }
        guard name == "swiftUIWebViewUnhandledTap",
              body["hideNavigationDueToScroll"] is Bool,
              let reason = body["reason"] as? String else { return false }
        return reason == "documentScrollDown" || reason == "documentScrollUp"
            || reason == "documentScrollBottom" || reason == "documentScrollUpFromObservedBottom"
    }

    func admits(_ sender: String?, isMainFrame: Bool, current: WebViewDocumentCallbackContext?) -> Bool {
        isMainFrame && current == context && sender == identifier
    }
}
