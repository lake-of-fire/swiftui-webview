import Foundation
import WebKit

/// Delivered only to an opted-in document consumer. Request headers never
/// enter WebViewState, history metadata or the SwiftUI binding.
public enum WebViewMainFrameEvent: Sendable {
    case committed(id: UUID, url: URL, request: URLRequest?, type: WKNavigationType,
                   mimeType: String?, httpStatus: Int?)
    case retired(id: UUID)
}

public typealias WebViewMainFrameHandler = @MainActor @Sendable (WebViewMainFrameEvent, WKWebsiteDataStore) -> Void

/// Match policy callbacks to WebKit's navigation handle where available.
/// Older systems must withhold replay when starts or responses overlap.
@MainActor
struct WebViewMainFrameDocuments {
    private struct Action {
        let navigation: AnyObject?
        let request: URLRequest
        let type: WKNavigationType
    }
    private struct Response {
        let url: URL
        let mimeType: String?
        let status: Int?
    }
    private var accepted: Action?
    private var awaitingLegacyStart = false
    private var provisional: (navigation: AnyObject, action: Action?, response: Response?)?
    private var current: (id: UUID, navigation: AnyObject?)?
    // A page-cache traversal can restore a document without a new response.
    // Retain only the response summary for that exact history item.
    private var history: [(WKBackForwardListItem, Response)] = []

    mutating func beginPolicy() {
        accepted = nil
    }

    mutating func allow(_ request: URLRequest, type: WKNavigationType, navigation: AnyObject? = nil,
                        currentURL: URL? = nil) {
        accepted = nil
        if navigation == nil {
            // A same-document fragment transition (add, change, or strip) can
            // finish without a provisional start. It provides no document
            // evidence and must not poison a reload.
            if let url = request.url, let currentURL,
               (url.fragment != nil || currentURL.fragment != nil),
               url != currentURL,
               url.absoluteString.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                == currentURL.absoluteString.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first { return }
            guard !awaitingLegacyStart else { return }
            awaitingLegacyStart = true
        }
        guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              type != .formSubmitted, type != .formResubmitted else { return }
        accepted = Action(navigation: navigation, request: request, type: type)
    }

    mutating func start(_ navigation: AnyObject?) {
        defer {
            accepted = nil
            awaitingLegacyStart = false
        }
        guard let navigation else { provisional = nil; return }
        let owned: Bool
        if let handle = accepted?.navigation {
            owned = handle === navigation
        } else {
            // A late response from the first start is indistinguishable
            // from the second response, even when both URLs are identical.
            owned = provisional == nil
        }
        provisional = (navigation, owned ? accepted : nil, nil)
    }

    mutating func redirect(_ navigation: AnyObject?) {
        guard provisional?.navigation === navigation else { return }
        // Preserve the slot until a terminal callback. Even a redirect back
        // to the initial URL can change headers or the request method.
        provisional?.action = nil
        provisional?.response = nil
    }

    mutating func respond(_ response: URLResponse, navigation: AnyObject? = nil) {
        guard let action = provisional?.action else { return }
        guard action.navigation === navigation else {
            // A policy callback with missing ownership is not a cache hit.
            if navigation == nil { provisional?.action = nil }
            return
        }
        provisional?.response = nil
        guard let url = response.url else { return }
        provisional?.response = Response(url: url, mimeType: response.mimeType,
                                         status: (response as? HTTPURLResponse)?.statusCode)
    }

    mutating func failProvisional(_ navigation: AnyObject?) {
        if provisional?.navigation === navigation { provisional = nil }
    }

    mutating func commit(_ navigation: AnyObject?, url: URL, item: WKBackForwardListItem?) -> WebViewMainFrameEvent {
        let id = UUID()
        current = (id, navigation)
        let source = provisional?.navigation === navigation ? provisional : nil
        if source != nil { provisional = nil }
        let action = source?.action
        var response = source?.response
        if let item {
            if response == nil, action?.type == .backForward {
                response = history.first { $0.0 === item }?.1
            }
            history.removeAll { $0.0 === item }
            if let response, response.url == url, action?.request.url == url {
                history.append((item, response))
                if history.count > 16 { history.removeFirst() }
            }
        }
        let matches = response?.url == url && action?.request.url == url
        return .committed(id: id, url: url, request: matches ? action?.request : nil,
                          type: action?.type ?? .other, mimeType: matches ? response?.mimeType : nil,
                          httpStatus: matches ? response?.status : nil)
    }

    mutating func failCommitted(_ navigation: AnyObject?) -> WebViewMainFrameEvent? {
        guard let current, current.navigation === navigation else { return nil }
        self.current = nil
        return .retired(id: current.id)
    }

    mutating func reset() -> WebViewMainFrameEvent? {
        defer { self = Self() }
        return current.map { .retired(id: $0.id) }
    }
}

