import CoreFoundation
import Foundation
import SwiftUI
import WebKit

extension WebViewCoordinator: WKScriptMessageHandler {
    /// A missing result ignores the message. An explicit JavaScript null clears the binding.
    nonisolated static func textSelectionValue(from body: Any) -> String?? {
        guard let body = body as? [String: Any], let value = body["text"] else { return nil }
        if value is NSNull { return .some(nil) }
        guard let text = value as? String else { return nil }
        return .some(text)
    }

    nonisolated static func isAllowedMetadataImageURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let sourceWebView = message.webView,
              admitsScriptMessage(
                from: sourceWebView,
                userContentController: userContentController
              ) else { return }

        if let body = message.body as? [String: Any],
           !admitsNavigationScrollMessage(
                named: message.name, body: body, isMainFrame: message.frameInfo.isMainFrame, from: sourceWebView
           ) { return }

        if message.name == WebViewTrustedUserActionBroker.handlerName {
            guard let body = message.body as? [String: Any],
                  let action = body["action"] as? String,
                  message.frameInfo.isMainFrame,
                  messageHandlers.trustedUserActionHandlerNames
                    .contains(action),
                  let context = captureDocumentCallbackContext(
                    for: sourceWebView
                  ) else {
                return
            }
            let scope = body["scope"] as? String
            _ = trustedUserActionAdmissions.admit(
                action: action,
                scope: scope,
                document: .init(
                    webViewID: context.webViewID,
                    generation: context.generation
                ),
                frameInfo: message.frameInfo
            )
            return
        }

        if message.name == "swiftUIWebViewBackgroundStatus", let hasBackground = message.body as? Bool {
            webView.drawsBackground = !hasBackground
            return
        }
        if message.name == "ebookSlideController" {
            guard message.frameInfo.isMainFrame,
                  sourceWebView.url?.scheme == "ebook", sourceWebView.url?.host == "ebook",
                  let body = message.body as? [String: Any],
                  let enhancedWebView = sourceWebView as? EnhancedWKWebView else { return }
#if os(iOS)
            hostLayoutController?.handleEBookSlideControllerMessage(body, from: enhancedWebView)
#elseif os(macOS)
            hostNSView?.handleEBookSlideControllerMessage(body, from: enhancedWebView)
#endif
            return
        }
        if message.name == "swiftUIWebViewLocationChanged" {
            guard let urlString = message.body as? String,
                  let newURL = URL(string: urlString), newURL == sourceWebView.url else { return }
            let receipt = urlPublicationReceiptSequencer.observe(newURL, from: ObjectIdentifier(sourceWebView))
            handleObservedURLChange(
                newURL,
                from: sourceWebView,
                receiptSequence: receipt.sequence,
                forceHistoryStatePublication: true,
                nativeTransition: receipt.intent
            )
            return
        } else if message.name == "swiftUIWebViewImageUpdated" {
            guard message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any],
                  let imageURLRaw = body["imageURL"] as? String,
                  let urlRaw = body["url"] as? String,
                  let url = URL(string: urlRaw),
                  let imageURL = URL(string: imageURLRaw),
                  Self.isAllowedMetadataImageURL(imageURL),
                  url == webView.state.pageURL else { return }
            var newState = webView.state
            newState.pageImageURL = imageURL
            webView.state = newState
        } else if message.name == "swiftUIWebViewPageIconUpdated" {
            guard message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any],
                  let imageURLRaw = body["pageIconURL"] as? String,
                  let urlRaw = body["url"] as? String,
                  let url = URL(string: urlRaw),
                  let imageURL = URL(string: imageURLRaw),
                  Self.isAllowedMetadataImageURL(imageURL),
                  url == webView.state.pageURL else { return }
            var newState = webView.state
            newState.pageIconURL = imageURL
            webView.state = newState
        } else if message.name == "swiftUIWebViewUnhandledTap" {
            let hasActiveLookup = navigator.nativeLookupHitTesting.hasActiveLookupForInteraction
            let navigationPayload = message.body as? [String: Any]
            let requestedHideNavigation = navigationPayload?["hideNavigationDueToScroll"] as? Bool
            let isNavigationStateMessage = requestedHideNavigation != nil
#if os(iOS)
            if !isNavigationStateMessage,
               hostLayoutController?.shouldSuppressUnhandledTapForSlideInteraction == true {
                return
            }
            if requestedHideNavigation == true,
               navigationPayload?["reason"] as? String == "documentScrollDown",
               navigationPayload?["inputType"] as? String == "touch",
               shouldSuppressNativeDownwardNavigationHide?() == true {
                return
            }
#elseif os(macOS)
            if !isNavigationStateMessage,
               hostNSView?.shouldSuppressUnhandledTapForSlideInteraction == true {
                return
            }
#endif
            if isNavigationStateMessage {
                lastScrollHideNavigationMessageAt = Date.timeIntervalSinceReferenceDate
            }
            if let requestedHideNavigation,
               requestedHideNavigation == currentHideNavigationDueToScroll {
                return
            }
            if !isNavigationStateMessage, navigator.nativeLookupHitTesting.handleUnhandledWebTap() {
                return
            }
            if !isNavigationStateMessage,
               let body = message.body as? [String: Any],
               let targetClosestSegment = body["targetClosestSegment"] as? String,
               !targetClosestSegment.isEmpty {
                return
            }
#if DEBUG
            let body = message.body as? [String: Any]
            let currentHideNavigation = currentHideNavigationDueToScroll
            debugPrint(
                "# TABBAR webUnhandledTapHideNav",
                "current=\(currentHideNavigation)",
                "next=\(!currentHideNavigation)",
                "frame=\(body?["frame"] ?? "nil")",
                "targetTag=\(body?["targetTag"] ?? "nil")",
                "targetClosestSegment=\(body?["targetClosestSegment"] ?? "nil")"
            )
#endif
            if let body = message.body as? [String: Any],
               let requestedHideNavigation = body["hideNavigationDueToScroll"] as? Bool {
                let reason = body["reason"] as? String ?? "unspecified"
                let inputType = body["inputType"] as? String ?? "unspecified"
                withAnimation(.easeOut(duration: 0.18)) {
                    setHideNavigationDueToScroll(requestedHideNavigation, cause: "message:\(reason):\(inputType)")
                }
            } else {
                if let lastScrollHideNavigationMessageAt,
                   Date.timeIntervalSinceReferenceDate - lastScrollHideNavigationMessageAt < 0.7 {
                    return
                }
                let nextHideNavigation = !currentHideNavigationDueToScroll
                withAnimation(.easeOut(duration: 0.18)) {
                    setHideNavigationDueToScroll(nextHideNavigation, cause: "blank-tap")
                }
            }
            return
        } else if message.name == "swiftUIWebViewTextSelection" {
            guard let selection = Self.textSelectionValue(from: message.body) else { return }
            textSelection.wrappedValue = selection
        } else if message.name == "swiftUIWebViewPaginationReadback" {
            guard let body = message.body as? [String: Any] else { return }
            let refreshedState = try? paginationController.refreshReadback(reason: "runtime-pagination-readback")
            let spreadSequence = webViewPaginationSpreadSequence(from: body["spreadSequence"])
            let paginationState = paginationController.updateRuntimeSpreadSequence(
                spreadSequence,
                reason: "runtime-pagination-readback"
            ) ?? refreshedState
            if let paginationState {
                schedulePaginationStateUpdate(paginationState)
            }
            return
        }
        /* else if message.name == "swiftUIWebViewIsWarm" {
         if !webView.isWarm, let onWarm = webView.onWarm {
         Task { @MainActor in
         webView.isWarm = true
         await onWarm()
         }
         }
         return
         }*/
        
        // Keep handler ownership and raw native inputs from this receipt even
        // if an application provider synchronously reenters configuration.
        let receiptHandlers = messageHandlers
        let receiptName = message.name
        let receiptFrame = message.frameInfo
        let receiptBody = message.body
        guard let messageHandler = receiptHandlers.handlers[receiptName],
              let documentContext = captureDocumentCallbackContext(
                for: sourceWebView
              ) else {
            return
        }
        // Receipt order is native arrival order, independent of provider
        // reentry, trusted-action deferral, and eventual handler scheduling.
        // Consumers use this sequence to reject stale publications, so reserve
        // it before app callbacks can deliver a newer message synchronously.
        let receiptSequence = WebViewMessageReceiptSequencer.reserve()
        // Freeze native ownership before calling app providers: a provider can
        // reenter binding setup synchronously. Both delivery paths must retain
        // this exact token, not sample a replacement after evidence capture.
        let receiptBindingToken = javaScriptBindingToken(for: sourceWebView)
        let receiptNativeDocumentURL = sourceWebView.url
        // Reconcile native URL ownership before app evidence capture. KVO has
        // already recorded every observed transition before its actor hop; this
        // path also works when WebKit delivers the script callback first.
        let receiptTransition: WebViewURLTransitionIntent?
        if let nativeURL = receiptNativeDocumentURL {
            let receipt = urlPublicationReceiptSequencer.observe(nativeURL, from: ObjectIdentifier(sourceWebView))
            receiptTransition = receipt.intent?.javaScriptBindingToken == receiptBindingToken ? receipt.intent : nil
            handleObservedURLChange(nativeURL, from: sourceWebView,
                receiptSequence: receipt.sequence,
                nativeTransition: receiptTransition)
        } else {
            receiptTransition = nil
        }
        guard ownsDocumentCallbackContext(documentContext),
              javaScriptBindingToken(for: sourceWebView) == receiptBindingToken,
              receiptTransition?.isCurrent != false else { return }
        // Copy only a strict Boolean hint. The page cannot authorize a fresh
        // visit; it can report restoration before provider or scheduler waits.
        let reportsBFCacheRestoration: Bool
        if let body = receiptBody as? [String: Any],
           let value = body["isBFCacheRestore"] as? NSNumber,
           CFGetTypeID(value) == CFBooleanGetTypeID() {
            reportsBFCacheRestoration = value.boolValue
        } else {
            reportsBFCacheRestoration = false
        }
        // Capture application evidence at receipt, before either the broker's
        // deferred admission or the handler scheduler can suspend this event.
        let receiptEvidence = receiptHandlers.captureReceiptEvidence(.init(
            name: receiptName,
            mainDocumentURL: receiptFrame.request.mainDocumentURL,
            requestURL: receiptFrame.request.url,
            nativeDocumentURL: receiptNativeDocumentURL,
            javaScriptBindingToken: receiptBindingToken,
            reportsBFCacheRestoration: reportsBFCacheRestoration,
            isMainFrame: receiptFrame.isMainFrame,
            urlTransitionIntent: receiptTransition
        ))
        let acceptsTrustedUserAction = receiptHandlers
            .trustedUserActionHandlerNames.contains(receiptName)
        let trustedUserAction = acceptsTrustedUserAction
            ? trustedUserActionAdmissions.consume(
                action: receiptName,
                document: .init(
                    webViewID: documentContext.webViewID,
                    generation: documentContext.generation
                ),
                frameInfo: receiptFrame
            )
            : nil
        if acceptsTrustedUserAction, trustedUserAction == nil {
            // Isolated- and page-world script messages use independent WebKit
            // delivery queues. The page command can therefore arrive just
            // before the isolated-world activation that its capture listener
            // posted first. Give that broker receipt one main-actor turn to
            // land, then consume it against the same document and frame.
            let handlerName = receiptName
            let frameInfo = receiptFrame
            let body = receiptBody
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self,
                      self.ownsDocumentCallbackContext(documentContext) else {
                    return
                }
                let delayedTrustedUserAction = self
                    .trustedUserActionAdmissions.consume(
                        action: handlerName,
                        document: .init(
                            webViewID: documentContext.webViewID,
                            generation: documentContext.generation
                        ),
                        frameInfo: frameInfo
                    )
                guard delayedTrustedUserAction != nil
                    || !receiptHandlers
                        .requiredTrustedUserActionHandlerNames
                        .contains(handlerName) else {
                    return
                }
                let delayedMessage = WebViewMessage(
                    frameInfo: frameInfo,
                    uuid: UUID(),
                    name: handlerName,
                    body: body,
                    receiptSequence: receiptSequence,
                    javaScriptBindingToken: receiptBindingToken,
                    trustedUserAction: delayedTrustedUserAction
                )
                self.scheduleDocumentMessageHandler(
                    messageHandler,
                    message: delayedMessage,
                    context: documentContext,
                    receiptEvidence: receiptEvidence,
                    cancellationHandler:
                        receiptHandlers.cancellationHandlers[handlerName]
                )
            }
            return
        }
        guard trustedUserAction != nil
            || !receiptHandlers.requiredTrustedUserActionHandlerNames
                .contains(receiptName) else {
            return
        }
        let message = WebViewMessage(
            frameInfo: receiptFrame,
            uuid: UUID(),
            name: receiptName,
            body: receiptBody,
            receiptSequence: receiptSequence,
            javaScriptBindingToken: receiptBindingToken,
            trustedUserAction: trustedUserAction
        )
        //        debugPrint("# RECV:", receiptName, receiptFrame.isMainFrame, receiptFrame.request.url, receiptFrame.securityOrigin.description)
        scheduleDocumentMessageHandler(
            messageHandler,
            message: message,
            context: documentContext,
            receiptEvidence: receiptEvidence,
            cancellationHandler: receiptHandlers.cancellationHandlers[receiptName]
        )
    }
}

