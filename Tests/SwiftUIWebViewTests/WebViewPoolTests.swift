import SwiftUI
import WebKit
import XCTest
@testable import SwiftUIWebView

@MainActor
final class WebViewPoolTests: XCTestCase {
    func testWarmsReusesCapsAndRemovesWebViews() {
        let pool = WebViewPool(warmUpCount: 1, keepAliveCount: 0)
        var createdCount = 0
        var enqueuedCount = 0
        var dequeuedCount = 0
        pool.onEnqueue = { _ in enqueuedCount += 1 }
        pool.onDequeue = { _ in dequeuedCount += 1 }

        pool.setCreationClosureIfNeeded {
            createdCount += 1
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        XCTAssertEqual(createdCount, 1)
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(enqueuedCount, 1)

        let first = pool.dequeue {
            XCTFail("Expected a warmed web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(dequeuedCount, 1)

        pool.enqueue(first)
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(enqueuedCount, 2)

        let second = pool.dequeue {
            XCTFail("Expected the original web view to be reused")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertTrue(first === second)

        pool.enqueue(second)
        let overflow = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        pool.enqueue(overflow)
        XCTAssertEqual(pool.retainedCount, 1)

        pool.removeAll()
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertGreaterThanOrEqual(dequeuedCount, 3)
    }

    func testLegacyRetainedTargetRebalancesWhenCountsDecrease() {
        let pool = WebViewPool(warmUpCount: 2, keepAliveCount: 1)
        var createdCount = 0
        var releasedCount = 0
        pool.onEnqueue = { _ in }
        pool.onDequeue = { _ in releasedCount += 1 }
        pool.setCreationClosureIfNeeded {
            createdCount += 1
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        XCTAssertEqual(pool.retainedCount, 3)
        XCTAssertEqual(createdCount, 3)

        pool.warmUpCount = 1
        XCTAssertEqual(pool.retainedCount, 2)
        XCTAssertEqual(releasedCount, 1)

        pool.keepAliveCount = 0
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(releasedCount, 2)

        pool.warmUpCount = 2
        XCTAssertEqual(pool.retainedCount, 2)
        XCTAssertEqual(createdCount, 4)

        pool.warmUpCount = -1
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(releasedCount, 4)
    }

    func testTotalCountTargetIncludesCheckedOutAndRetainedWebViews() {
        let pool = WebViewPool()
        var createdCount = 0
        pool.setCreationClosureIfNeeded {
            createdCount += 1
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        pool.totalCountTarget = 4
        XCTAssertEqual(createdCount, 4)
        XCTAssertEqual(pool.totalCount, 4)
        XCTAssertEqual(pool.retainedCount, 4)

        let first = pool.dequeue {
            XCTFail("Expected a retained web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        let second = pool.dequeue {
            XCTFail("Expected a retained web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertEqual(pool.totalCount, 4)
        XCTAssertEqual(pool.retainedCount, 2)

        pool.totalCountTarget = 2
        XCTAssertEqual(pool.totalCount, 2)
        XCTAssertEqual(pool.retainedCount, 0)

        pool.enqueue(first)
        XCTAssertEqual(pool.totalCount, 2)
        XCTAssertEqual(pool.retainedCount, 1)

        pool.totalCountTarget = 0
        XCTAssertEqual(pool.totalCount, 1)
        XCTAssertEqual(pool.retainedCount, 0)

        pool.enqueue(second)
        XCTAssertEqual(pool.totalCount, 0)
        XCTAssertEqual(pool.retainedCount, 0)
    }

    func testTotalCountTargetClampsNegativeValues() {
        let pool = WebViewPool()
        pool.totalCountTarget = -4
        XCTAssertEqual(pool.totalCountTarget, 0)
    }

    func testDequeueFallbackFactoryIsNotRetainedByPool() {
        final class Owner {}

        let pool = WebViewPool()
        weak var weakOwner: Owner?

        autoreleasepool {
            var owner: Owner? = Owner()
            weakOwner = owner
            let webView = pool.dequeue { [owner] in
                _ = owner
                return EnhancedWKWebView(
                    frame: .zero,
                    configuration: WKWebViewConfiguration()
                )
            }
            pool.enqueue(webView)
            owner = nil
        }

        XCTAssertNil(weakOwner)

        // A checkout fallback is not silently promoted into the pool's long-lived
        // warming factory. Explicit factory registration remains the only way to
        // create retained views without another checkout.
        pool.totalCountTarget = 1
        XCTAssertEqual(pool.retainedCount, 0)
    }

    func testDequeueUsesCurrentCheckoutFactoryWhenNoRetainedViewExists() {
        let pool = WebViewPool()
        var warmingFactoryCalls = 0
        var checkoutFactoryCalls = 0

        pool.setCreationClosureIfNeeded {
            warmingFactoryCalls += 1
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }

        let webView = pool.dequeue {
            checkoutFactoryCalls += 1
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }

        XCTAssertEqual(warmingFactoryCalls, 0)
        XCTAssertEqual(checkoutFactoryCalls, 1)
        pool.enqueue(webView)
    }

    func testTotalCountTargetOneCreatesOnlySingleWebViewAcrossWarmupDequeueAndAttach() {
        let prewarmer = WebViewPrewarmer(
            warmUpCount: 1,
            keepAliveCount: 0,
            totalCountTarget: 1,
            skipsResetLoadOnImmediateCheckout: true,
            defaultResetURL: URL(string: "about:blank")
        )
        var factoryCalls = 0
        let factory: () -> EnhancedWKWebView = {
            factoryCalls += 1
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }

        prewarmer.pool.setCreationClosureIfNeeded(factory)
        let webView = prewarmer.pool.dequeue(createIfNeeded: factory)
        #if os(iOS)
        prewarmer.pool.attachWarmShelfIfNeeded(to: nil)
        #else
        prewarmer.pool.prepareIfPossible()
        #endif

        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(prewarmer.pool.leasedCount, 1)
        XCTAssertEqual(prewarmer.pool.retainedCount, 0)
        prewarmer.pool.enqueue(webView)
        XCTAssertEqual(prewarmer.pool.retainedCount, 1)
    }

    func testDequeueUsesCurrentCheckoutFactoryWhenProactiveTopUpIsNeeded() {
        let pool = WebViewPool(warmUpCount: 1)
        var warmingFactoryCalls = 0
        var checkoutFactoryCalls = 0

        pool.setCreationClosureIfNeeded {
            warmingFactoryCalls += 1
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }

        let first = pool.dequeue {
            XCTFail("Expected the initially warmed WebView")
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }
        XCTAssertEqual(warmingFactoryCalls, 1)
        XCTAssertEqual(pool.retainedCount, 0)

        let second = pool.dequeue {
            checkoutFactoryCalls += 1
            return EnhancedWKWebView(
                frame: .zero,
                configuration: WKWebViewConfiguration()
            )
        }

        XCTAssertEqual(warmingFactoryCalls, 1)
        XCTAssertEqual(checkoutFactoryCalls, 1)
        XCTAssertFalse(first === second)
        pool.enqueue(first)
        pool.enqueue(second)
    }

    func testDetachedFactoryAppliesMediaPlaybackUserActionPolicy() {
        let config = WebViewConfig(
            mediaTypesRequiringUserActionForPlayback: [.audio]
        )
        let sourceView = WebView(
            config: config,
            navigator: WebViewNavigator(),
            state: .constant(.empty)
        )

        let webView = sourceView.makeDetachedWebViewFactory(config: config)()

        XCTAssertEqual(
            webView.configuration.mediaTypesRequiringUserActionForPlayback.rawValue,
            WKAudiovisualMediaTypes.audio.rawValue
        )
    }

    func testDetachedProductionFactoryDoesNotRetainSourceNavigatorOrPrewarmer() {
        weak var weakNavigator: WebViewNavigator?
        weak var weakPrewarmer: WebViewPrewarmer?
        var retainedPool: WebViewPool?

        autoreleasepool {
            var navigator: WebViewNavigator? = WebViewNavigator()
            var prewarmer: WebViewPrewarmer? = WebViewPrewarmer()
            weakNavigator = navigator
            weakPrewarmer = prewarmer
            retainedPool = prewarmer?.pool

            var sourceView: SwiftUIWebView.WebView? = SwiftUIWebView.WebView(
                navigator: navigator!,
                state: .constant(.empty),
                webViewPrewarmer: prewarmer
            )
            let factory = sourceView!.makeDetachedWebViewFactory(config: .default)
            retainedPool?.setCreationClosureIfNeeded(factory)

            sourceView = nil
            navigator = nil
            prewarmer = nil
        }

        XCTAssertNil(weakNavigator)
        XCTAssertNil(weakPrewarmer)

        // The detached factory remains usable after the source SwiftUI value and
        // its owners are gone.
        retainedPool?.totalCountTarget = 1
        XCTAssertEqual(retainedPool?.retainedCount, 1)
        retainedPool?.invalidate()
    }

    func testInvalidateBreaksCreationClosureRetainCycle() {
        weak var weakPool: WebViewPool?

        autoreleasepool {
            var pool: WebViewPool? = WebViewPool()
            weakPool = pool
            pool?.totalCountTarget = 1
            pool?.setCreationClosureIfNeeded { [pool] in
                _ = pool
                return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            }
            XCTAssertEqual(pool?.totalCount, 1)

            pool?.invalidate()
            XCTAssertEqual(pool?.totalCount, 0)
            let lateView = pool?.dequeue {
                EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            }
            XCTAssertEqual(pool?.totalCount, 0)
            if let lateView {
                pool?.enqueue(lateView)
            }
            XCTAssertEqual(pool?.totalCount, 0)
            pool = nil
        }

        XCTAssertNil(weakPool)
    }

    func testInvalidatedPoolCannotBeReactivatedByLaterTargetUpdates() {
        let pool = WebViewPool(warmUpCount: 1, keepAliveCount: 0)
        pool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        let leased = pool.dequeue {
            XCTFail("Expected the warmed web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        pool.invalidate()

        // Permanent invalidation must outrank late configuration updates and
        // the later return of a WebView that was leased before teardown.
        pool.totalCountTarget = nil
        pool.warmUpCount = 2
        pool.keepAliveCount = 2
        XCTAssertEqual(pool.totalCountTarget, 0)

        pool.enqueue(leased)

        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(pool.leasedCount, 0)
        XCTAssertEqual(pool.totalCount, 0)
    }

    func testDequeuePrefersRetainedViewWithMatchingContentID() {
        let pool = WebViewPool()
        pool.totalCountTarget = 2
        pool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        let first = pool.dequeue { fatalError("Expected retained view") }
        let second = pool.dequeue { fatalError("Expected retained view") }
        first.poolReadyContentID = WebViewPoolContentID("page-1")
        second.poolReadyContentID = WebViewPoolContentID("page-2")
        pool.enqueue(first)
        pool.enqueue(second)

        let reused = pool.dequeue(preferredContentID: WebViewPoolContentID("page-2")) {
            fatalError("Expected matching retained view")
        }

        XCTAssertTrue(reused === second)
        XCTAssertEqual(reused.poolReadyContentID, WebViewPoolContentID("page-2"))
    }

    func testDequeueUsesCurrentWebViewContentIdentityInsteadOfEnqueueSnapshot() {
        let pool = WebViewPool()
        pool.totalCountTarget = 2
        pool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        let first = pool.dequeue { fatalError("Expected retained view") }
        let second = pool.dequeue { fatalError("Expected retained view") }
        let preferredContentID = WebViewPoolContentID("preferred")
        first.poolReadyContentID = preferredContentID
        second.poolReadyContentID = WebViewPoolContentID("other")
        pool.enqueue(first)
        pool.enqueue(second)

        // Retained WebViews own their exact navigation/content state. If that
        // state changes while pooled, selection must not use an enqueue-time copy.
        first.poolReadyContentID = nil
        second.poolReadyContentID = preferredContentID

        let reused = pool.dequeue(preferredContentID: preferredContentID) {
            fatalError("Expected matching retained view")
        }

        XCTAssertTrue(reused === second)
        XCTAssertEqual(reused.poolReadyContentID, preferredContentID)
    }

    func testDequeueFallsBackToFIFOWhenNoContentMatches() {
        let pool = WebViewPool()
        pool.totalCountTarget = 2
        pool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        let first = pool.dequeue { fatalError("Expected retained view") }
        let second = pool.dequeue { fatalError("Expected retained view") }
        first.poolReadyContentID = WebViewPoolContentID("page-1")
        second.poolReadyContentID = WebViewPoolContentID("page-2")
        pool.enqueue(first)
        pool.enqueue(second)

        let reused = pool.dequeue(preferredContentID: WebViewPoolContentID("page-3")) {
            fatalError("Expected FIFO retained view")
        }

        XCTAssertTrue(reused === first)
    }

    func testMatchingHTMLContentIDDoesNotReloadAttachedWebView() {
        let contentID = WebViewPoolContentID("page-1")
        let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.poolReadyContentID = contentID
        let navigator = WebViewNavigator()
        navigator.webView = webView

        navigator.loadHTML("<html>different bytes</html>", contentID: contentID)

        XCTAssertEqual(webView.poolReadyContentID, contentID)
        XCTAssertNil(webView.poolPendingContentID)
    }

    func testNewHTMLContentIDReplacesReadyIdentityUntilNavigationFinishes() {
        let oldID = WebViewPoolContentID("page-1")
        let newID = WebViewPoolContentID("page-2")
        let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.poolReadyContentID = oldID
        let navigator = WebViewNavigator()
        navigator.webView = webView

        navigator.loadHTML("<html>new page</html>", contentID: newID)

        XCTAssertNil(webView.poolReadyContentID)
        XCTAssertEqual(webView.poolPendingContentID, newID)
    }

    func testBeginningUnkeyedNavigationInvalidatesPendingAndReadyContentIdentity() {
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.setReadyContentID(WebViewPoolContentID("page-1"))
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: NSObject()
        )

        gate.beginUnkeyedNavigation()

        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
    }

    func testKeyedProvisionalNavigationKeepsItsPendingIdentity() {
        let contentID = WebViewPoolContentID("page-2")
        let navigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: contentID,
            navigation: navigation
        )

        gate.handleProvisionalNavigationStarted(navigation)

        XCTAssertEqual(gate.pendingContentID, contentID)
    }

    func testSupersededKeyedProvisionalStartCannotClearNewerPooledContentIdentity() {
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let secondContentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-1"),
            navigation: firstNavigation
        )
        gate.beginKeyedNavigation(
            contentID: secondContentID,
            navigation: secondNavigation
        )

        gate.handleProvisionalNavigationStarted(firstNavigation)

        XCTAssertEqual(gate.pendingContentID, secondContentID)
        XCTAssertNil(gate.readyContentID)
    }

    func testSupersededUnkeyedProvisionalStartCannotClearNewerPooledContentIdentity() {
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let secondContentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginUnkeyedNavigation(navigation: firstNavigation)
        gate.beginKeyedNavigation(
            contentID: secondContentID,
            navigation: secondNavigation
        )

        gate.handleProvisionalNavigationStarted(firstNavigation)

        XCTAssertEqual(gate.pendingContentID, secondContentID)
        XCTAssertNil(gate.readyContentID)
        XCTAssertFalse(gate.handleNavigationFinished(firstNavigation))
        XCTAssertTrue(gate.handleNavigationFinished(secondNavigation))
        XCTAssertEqual(gate.readyContentID, secondContentID)
    }

    func testNavigationCallbackDispositionDistinguishesCurrentStaleAndUnknownReceipts() {
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let unrelatedNavigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginUnkeyedNavigation(navigation: firstNavigation)
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: secondNavigation
        )

        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: firstNavigation),
            .stale
        )
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: secondNavigation),
            .current
        )
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: unrelatedNavigation),
            .unknown
        )
    }

    func testDisplacedNativeReceiptRemainsStaleAcrossHostOwnershipResets() {
        let displaced = NSObject()
        let successor = NSObject()
        let successorContent = WebViewPoolContentID("successor")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(contentID: successorContent, navigation: successor)
        XCTAssertEqual(gate.navigationCallbackDisposition(for: displaced), .unknown)

        gate.recordDisplacedNavigation(displaced)
        XCTAssertEqual(gate.handleProvisionalNavigationStarted(displaced), .stale)
        XCTAssertEqual(gate.admitNavigationCallback(displaced), .stale)
        XCTAssertFalse(gate.handleNavigationFinished(displaced))
        XCTAssertFalse(gate.handleNavigationFailed(displaced))
        XCTAssertEqual(gate.pendingContentID, successorContent)
        XCTAssertEqual(gate.navigationCallbackDisposition(for: successor), .current)
        XCTAssertTrue(gate.handleNavigationFinished(successor))
        XCTAssertEqual(gate.readyContentID, successorContent)

        gate.setReadyContentID(successorContent)
        XCTAssertEqual(gate.admitNavigationCallback(displaced), .stale)
        XCTAssertEqual(gate.readyContentID, successorContent)

        gate.resetNavigationOwnership()
        XCTAssertEqual(gate.admitNavigationCallback(displaced), .stale)
        let unownedNavigation = NSObject()
        XCTAssertEqual(gate.admitNavigationCallback(unownedNavigation), .current)
    }

    func testUnknownProvisionalNavigationBecomesCurrentAndInvalidatesKeyedIdentity() {
        let keyedNavigation = NSObject()
        let externalNavigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: keyedNavigation
        )

        XCTAssertEqual(
            gate.handleProvisionalNavigationStarted(externalNavigation),
            .current
        )
        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: keyedNavigation),
            .stale
        )
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: externalNavigation),
            .current
        )
    }

    func testUnknownCommitBecomesCurrentAndSupersedesPreviouslyAdmittedReceipt() {
        let admittedNavigation = NSObject()
        let externalNavigation = NSObject()
        let contentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: contentID,
            navigation: admittedNavigation
        )

        XCTAssertEqual(
            gate.admitNavigationCallback(externalNavigation),
            .current
        )
        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: admittedNavigation),
            .stale
        )
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: externalNavigation),
            .current
        )
    }

    func testUnknownTerminalCallbackSupersedesPriorReceiptBeforeItResumes() {
        let admittedNavigation = NSObject()
        let externalNavigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginUnkeyedNavigation(navigation: admittedNavigation)

        XCTAssertEqual(
            gate.admitNavigationCallback(externalNavigation),
            .current
        )
        XCTAssertFalse(gate.handleNavigationFinished(externalNavigation))
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: admittedNavigation),
            .stale
        )
    }

    func testUnknownProvisionalNavigationPreservesOlderReceiptAsStaleForLaterOwners() {
        let firstNavigation = NSObject()
        let externalNavigation = NSObject()
        let latestNavigation = NSObject()
        let latestContentID = WebViewPoolContentID("page-3")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-1"),
            navigation: firstNavigation
        )
        gate.handleProvisionalNavigationStarted(externalNavigation)
        gate.beginKeyedNavigation(
            contentID: latestContentID,
            navigation: latestNavigation
        )

        XCTAssertEqual(
            gate.handleProvisionalNavigationStarted(firstNavigation),
            .stale
        )
        XCTAssertEqual(gate.pendingContentID, latestContentID)
        XCTAssertFalse(gate.handleNavigationFinished(firstNavigation))
        XCTAssertTrue(gate.handleNavigationFinished(latestNavigation))
        XCTAssertEqual(gate.readyContentID, latestContentID)
    }

    func testReceiptlessCallbackSupersedesPreviouslyAdmittedNavigation() {
        let admittedNavigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: admittedNavigation
        )

        XCTAssertEqual(
            gate.admitNavigationCallback(nil),
            .unknown
        )
        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: admittedNavigation),
            .stale
        )
    }

    func testReceiptlessSupersessionMarksPreviouslyAdmittedNavigationStale() {
        let navigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: navigation
        )

        gate.beginUnkeyedNavigation()

        XCTAssertEqual(
            gate.navigationCallbackDisposition(for: navigation),
            .stale
        )
    }

    func testPoolResetMakesCancelledNavigationReceiptStaleBeforeReuse() throws {
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 1)
        pool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        let webView = pool.dequeue {
            XCTFail("Expected retained WebView")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        let navigation = try XCTUnwrap(webView.loadHTMLString(
            "<html><body>cancelled</body></html>",
            baseURL: URL(string: "https://example.com/cancelled")
        ))
        webView.beginUnkeyedNavigation(navigation: navigation)

        pool.enqueue(webView)

        XCTAssertEqual(
            webView.navigationCallbackDisposition(navigation),
            .stale
        )
    }

    func testStaleFinishCannotPromoteNewerPooledContentIdentity() {
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let secondContentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-1"),
            navigation: firstNavigation
        )
        gate.beginKeyedNavigation(
            contentID: secondContentID,
            navigation: secondNavigation
        )

        XCTAssertFalse(gate.handleNavigationFinished(firstNavigation))
        XCTAssertNil(gate.readyContentID)
        XCTAssertEqual(gate.pendingContentID, secondContentID)

        XCTAssertTrue(gate.handleNavigationFinished(secondNavigation))
        XCTAssertEqual(gate.readyContentID, secondContentID)
        XCTAssertNil(gate.pendingContentID)
    }

    func testStaleFailureCannotClearNewerPooledContentIdentity() {
        let firstNavigation = NSObject()
        let secondNavigation = NSObject()
        let secondContentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-1"),
            navigation: firstNavigation
        )
        gate.beginKeyedNavigation(
            contentID: secondContentID,
            navigation: secondNavigation
        )

        XCTAssertFalse(gate.handleNavigationFailed(firstNavigation))
        XCTAssertEqual(gate.pendingContentID, secondContentID)

        XCTAssertTrue(gate.handleNavigationFailed(secondNavigation))
        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
    }

    func testNonOwningProvisionalNavigationSupersedesPendingPooledContentIdentity() {
        let pendingNavigation = NSObject()
        let unrelatedNavigation = NSObject()
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: WebViewPoolContentID("page-2"),
            navigation: pendingNavigation
        )

        gate.handleProvisionalNavigationStarted(unrelatedNavigation)

        XCTAssertNil(gate.pendingContentID)
        XCTAssertNil(gate.readyContentID)
        XCTAssertFalse(gate.handleNavigationFinished(pendingNavigation))
    }

    func testUnknownFailureCannotClearExactPendingPooledContentIdentity() {
        let contentID = WebViewPoolContentID("page-2")
        var gate = WebViewPoolContentNavigationGate<NSObject>()
        gate.beginKeyedNavigation(
            contentID: contentID,
            navigation: NSObject()
        )

        XCTAssertFalse(gate.handleNavigationFailed(nil))
        XCTAssertEqual(gate.pendingContentID, contentID)
    }

    func testTransparentNonScrollingOverlayConfigIsGestureNeutralByDefault() {
        let config = WebViewConfig.transparentNonScrollingOverlay

        XCTAssertTrue(config.javaScriptEnabled)
        XCTAssertFalse(config.allowsBackForwardNavigationGestures)
        XCTAssertFalse(config.dataDetectorsEnabled)
        XCTAssertFalse(config.isScrollEnabled)
        XCTAssertFalse(config.isOpaque)
        XCTAssertFalse(config.adjustsScrollViewContentInsetsForSafeArea)
        XCTAssertFalse(config.nativeLookupHitTestingEnabled)
        XCTAssertEqual(config.paginationConfiguration.mode, .unpaginated)
    }

    func testReplacingUserScriptsPreservesUnrelatedConfiguration() {
        let originalScript = WebViewUserScript(
            source: "window.original = true",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        let replacementScript = WebViewUserScript(
            source: "window.replacement = true",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        let config = WebViewConfig(
            javaScriptEnabled: false,
            contentRules: "[]",
            allowsBackForwardNavigationGestures: false,
            allowsInlineMediaPlayback: false,
            mediaTypesRequiringUserActionForPlayback: [.audio],
            dataDetectorsEnabled: true,
            isScrollEnabled: false,
            pageZoom: 1.5,
            isOpaque: false,
            usesSampledPageTopColorForUnderPageBackground: true,
            usesConfiguredBackgroundForReaderDocuments: true,
            adjustsScrollViewContentInsetsForSafeArea: false,
            hidesTopScrollEdgeEffect: true,
            nativeLookupHitTestingEnabled: false,
            userScripts: [originalScript],
            darkModeSetting: .darkModeOverride
        )

        let replaced = config.withUserScripts([replacementScript], dataDetectorsEnabled: false)

        XCTAssertFalse(replaced.javaScriptEnabled)
        XCTAssertEqual(replaced.contentRules, "[]")
        XCTAssertFalse(replaced.allowsBackForwardNavigationGestures)
        XCTAssertFalse(replaced.allowsInlineMediaPlayback)
        XCTAssertEqual(replaced.mediaTypesRequiringUserActionForPlayback.rawValue, WKAudiovisualMediaTypes.audio.rawValue)
        XCTAssertFalse(replaced.dataDetectorsEnabled)
        XCTAssertFalse(replaced.isScrollEnabled)
        XCTAssertEqual(replaced.pageZoom, 1.5)
        XCTAssertFalse(replaced.isOpaque)
        XCTAssertTrue(replaced.usesSampledPageTopColorForUnderPageBackground)
        XCTAssertTrue(replaced.usesConfiguredBackgroundForReaderDocuments)
        XCTAssertFalse(replaced.adjustsScrollViewContentInsetsForSafeArea)
        XCTAssertTrue(replaced.hidesTopScrollEdgeEffect)
        XCTAssertFalse(replaced.nativeLookupHitTestingEnabled)
        XCTAssertEqual(replaced.userScripts, [replacementScript])
        XCTAssertEqual(replaced.darkModeSetting.rawValue, DarkModeSetting.darkModeOverride.rawValue)
    }

    func testTotalCountTargetIncludesLeasedViewsAndTrimsIdleViews() {
        let pool = WebViewPool()
        pool.totalCountTarget = 3
        var createdCount = 0
        pool.setCreationClosureIfNeeded {
            createdCount += 1
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }

        XCTAssertEqual(pool.retainedCount, 3)
        XCTAssertEqual(pool.leasedCount, 0)
        XCTAssertEqual(pool.totalCount, 3)

        let first = pool.dequeue {
            XCTFail("Expected a warmed web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        let second = pool.dequeue {
            XCTFail("Expected a warmed web view")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(pool.leasedCount, 2)
        XCTAssertEqual(pool.totalCount, 3)

        pool.totalCountTarget = 2
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(pool.leasedCount, 2)
        XCTAssertEqual(pool.totalCount, 2)

        pool.enqueue(first)
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(pool.leasedCount, 1)
        XCTAssertEqual(pool.totalCount, 2)

        pool.totalCountTarget = 1
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(pool.leasedCount, 1)
        XCTAssertEqual(pool.totalCount, 1)

        pool.enqueue(second)
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(pool.leasedCount, 0)
        XCTAssertEqual(pool.totalCount, 1)
        XCTAssertEqual(createdCount, 3)
    }

    @MainActor
    func testStartupPreloadRetainsNavigationUntilCleared() {
        let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let targetURL = URL(string: "ebook://ebook/load/local/Books/retained.epub")!
        weak var weakNavigation: WKNavigation?
        autoreleasepool {
            let navigation = webView.load(URLRequest(url: targetURL))
            weakNavigation = navigation
            webView.beginStartupPreload(url: targetURL, navigation: navigation)
        }
        // If `load` produced a WKNavigation, StartupPreloadState must hold it strongly.
        if webView.startupPreload?.navigation != nil {
            XCTAssertNotNil(weakNavigation)
        }
        let taken = webView.takeStartupPreload()
        XCTAssertNotNil(taken)
        XCTAssertNil(webView.startupPreload)
        XCTAssertNil(webView.takeStartupPreload())
        webView.clearStartupPreload()
        webView.stopLoading()
    }

    @MainActor
    func testSeedPreloadedStartupWebViewIsAdoptedOnceWithoutReset() {
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 0)
        pool.totalCountTarget = 1
        pool.skipsResetLoadOnImmediateCheckout = true
        let preloaded = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let targetURL = URL(string: "ebook://ebook/load/local/Books/sample.epub")!
        let nav = preloaded.load(URLRequest(url: URL(string: "about:blank")!))
        preloaded.beginStartupPreload(url: targetURL, navigation: nav)
        XCTAssertTrue(preloaded.recordStartupPreloadCommit(nav))
        pool.seedPreloadedStartupWebView(preloaded)

        let adopted = pool.dequeue {
            XCTFail("Expected preloaded startup web view to be adopted")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertTrue(adopted === preloaded)
        XCTAssertEqual(adopted.startupPreload?.url, targetURL)
        XCTAssertEqual(adopted.startupPreload?.didCommit, true)
        XCTAssertEqual(pool.leasedCount, 1)

        // Second dequeue must not reuse the single-shot preloaded slot.
        let replacement = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let second = pool.dequeue { replacement }
        XCTAssertTrue(second === replacement)
    }

    @MainActor
    func testRemoveAllInvalidateAndReplaceClearPreloadedStartupWebView() {
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 0)
        var dequeuedIDs = [ObjectIdentifier]()
        pool.onDequeue = { dequeuedIDs.append(ObjectIdentifier($0)) }

        let first = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let firstNav = first.load(URLRequest(url: URL(string: "about:blank")!))
        first.beginStartupPreload(url: URL(string: "ebook://ebook/load/local/Books/first.epub")!, navigation: firstNav)
        XCTAssertTrue(first.recordStartupPreloadCommit(firstNav))
        let second = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let secondNav = second.load(URLRequest(url: URL(string: "about:blank")!))
        second.beginStartupPreload(url: URL(string: "ebook://ebook/load/local/Books/second.epub")!, navigation: secondNav)
        XCTAssertTrue(second.recordStartupPreloadCommit(secondNav))

        pool.seedPreloadedStartupWebView(first)
        pool.seedPreloadedStartupWebView(second)
        XCTAssertEqual(dequeuedIDs, [ObjectIdentifier(first)])
        XCTAssertNil(first.startupPreload)

        pool.removeAll()
        XCTAssertEqual(dequeuedIDs, [ObjectIdentifier(first), ObjectIdentifier(second)])
        XCTAssertNil(second.startupPreload)

        let fallback = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let dequeued = pool.dequeue { fallback }
        XCTAssertTrue(dequeued === fallback)

        let third = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        third.beginStartupPreload(url: URL(string: "ebook://ebook/load/local/Books/third.epub")!, navigation: nil)
        pool.seedPreloadedStartupWebView(third)
        pool.invalidate()
        XCTAssertEqual(
            dequeuedIDs,
            [
                ObjectIdentifier(first),
                ObjectIdentifier(second),
                ObjectIdentifier(fallback),
                ObjectIdentifier(third),
            ]
        )
        XCTAssertNil(third.startupPreload)
    }

    @MainActor
    func testStartupPreloadStateTransitionsAndInvalidatedPoolSeedCleanup() {
        let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let otherWebView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let url = URL(string: "ebook://ebook/load/local/Books/state.epub")!
        let nav = webView.load(URLRequest(url: URL(string: "about:blank")!))
        let wrongNav = otherWebView.load(URLRequest(url: URL(string: "about:blank")!))

        webView.beginStartupPreload(url: url, navigation: nav)
        XCTAssertEqual(webView.startupPreload?.phase, .pending)
        XCTAssertFalse(webView.recordStartupPreloadCommit(wrongNav))
        XCTAssertEqual(webView.startupPreload?.phase, .pending)

        XCTAssertTrue(webView.recordStartupPreloadCommit(nav))
        XCTAssertEqual(webView.startupPreload?.phase, .committed)
        XCTAssertEqual(webView.startupPreload?.didCommit, true)
        XCTAssertEqual(webView.startupPreload?.didFinish, false)

        XCTAssertTrue(webView.recordStartupPreloadFinish(nav))
        XCTAssertEqual(webView.startupPreload?.phase, .finished)
        XCTAssertEqual(webView.startupPreload?.didFinish, true)

        XCTAssertTrue(webView.recordStartupPreloadFailure(nil))
        XCTAssertEqual(webView.startupPreload?.phase, .failed)
        XCTAssertEqual(webView.startupPreload?.didFail, true)
        XCTAssertTrue(webView.recordStartupPreloadFinish(nav))
        XCTAssertEqual(webView.startupPreload?.phase, .failed)

        webView.clearStartupPreload()
        XCTAssertNil(webView.startupPreload)

        // A nil navigation must not match nil === nil for commit/finish, while nil failure still terminates.
        webView.beginStartupPreload(url: url, navigation: nil)
        XCTAssertFalse(webView.recordStartupPreloadCommit(nil))
        XCTAssertFalse(webView.recordStartupPreloadFinish(nil))
        XCTAssertEqual(webView.startupPreload?.phase, .pending)
        XCTAssertTrue(webView.recordStartupPreloadFailure(nil))
        XCTAssertEqual(webView.startupPreload?.phase, .failed)
        webView.clearStartupPreload()

        // Seeding into an invalidated pool must immediately release & clear state.
        let pool = WebViewPool(warmUpCount: 0, keepAliveCount: 0)
        var released = [ObjectIdentifier]()
        pool.invalidate()
        pool.onDequeue = { released.append(ObjectIdentifier($0)) }
        webView.beginStartupPreload(url: url, navigation: nav)
        pool.seedPreloadedStartupWebView(webView)
        XCTAssertNil(webView.startupPreload)
        XCTAssertEqual(released, [ObjectIdentifier(webView)])
    }

    @MainActor
    func testQueuedRequestBeforeBindingPreloadedWebViewAdoptsWithoutDuplicateLoadAndReconcilesProgress() async throws {
        final class CountingEnhancedWKWebView: EnhancedWKWebView {
            var loadRequestCount = 0

            override func load(_ request: URLRequest) -> WKNavigation? {
                loadRequestCount += 1
                return super.load(request)
            }
        }

        final class DummyStartupNavigationDelegate: NSObject, WKNavigationDelegate {}

        let ebookURL = URL(string: "ebook://ebook/load/local/Books/queued-preload.epub")!

        // Scenario 1: StartupNavigationDelegate is still installed when scheduleWebViewBinding runs.
        // Adoption must wait for WebViewCoordinator to become navigationDelegate rather than
        // dropping reconciliation, then adopt once without reissuing load(_:).
        do {
            let navigator = WebViewNavigator()
            var committedStates = [WebViewState]()
            var finishedStates = [WebViewState]()
            let commitExpectation = expectation(description: "deferred preload didCommit reconciled")
            let finishExpectation = expectation(description: "deferred preload didFinish reconciled")
            let webViewModel = WebView(
                navigator: navigator,
                state: .constant(.empty),
                onNavigationCommitted: { state in
                    committedStates.append(state)
                    commitExpectation.fulfill()
                },
                onNavigationFinished: { state in
                    finishedStates.append(state)
                    finishExpectation.fulfill()
                }
            )
            let coordinator = webViewModel.makeCoordinatorForTesting()
            let preloadedWebView = CountingEnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 393, height: 852),
                configuration: WKWebViewConfiguration()
            )
            let preloadNav = try XCTUnwrap(
                preloadedWebView.load(URLRequest(url: URL(string: "about:blank")!))
            )
            preloadedWebView.loadRequestCount = 0
            preloadedWebView.beginStartupPreload(url: ebookURL, navigation: preloadNav)
            XCTAssertTrue(preloadedWebView.recordStartupPreloadCommit(preloadNav))
            XCTAssertTrue(preloadedWebView.recordStartupPreloadFinish(preloadNav))

            let startupDelegate = DummyStartupNavigationDelegate()
            preloadedWebView.navigationDelegate = startupDelegate

            // Queue request BEFORE attaching preloaded WebView.
            navigator.load(URLRequest(url: ebookURL))
            let expectedIssuedIdentity = try XCTUnwrap(navigator.issuedNavigationIdentity)
            let expectedProgressID = try XCTUnwrap(navigator.issuedNavigationProgressID)

            coordinator.scheduleWebViewBinding(preloadedWebView, paginationReason: "test.queued-before-delegate")
            XCTAssertNotNil(preloadedWebView.startupPreload, "Must defer adoption until WebViewCoordinator is navigationDelegate")
            XCTAssertEqual(navigator.pendingRequest?.url, ebookURL)
            XCTAssertEqual(preloadedWebView.loadRequestCount, 0)

            // Install WebViewCoordinator as navigationDelegate and trigger handoff.
            preloadedWebView.navigationDelegate = coordinator
            navigator.handleWindowAttachmentChanged(webView: preloadedWebView)

            XCTAssertNil(preloadedWebView.startupPreload)
            XCTAssertNil(navigator.pendingRequest)
            XCTAssertEqual(preloadedWebView.loadRequestCount, 0, "Matching startup preload must not trigger a duplicate load")

            await fulfillment(of: [commitExpectation, finishExpectation], timeout: 2.0)
            XCTAssertEqual(committedStates.count, 1)
            XCTAssertEqual(finishedStates.count, 1)
            XCTAssertEqual(committedStates.first?.committedNavigationProgressID, expectedProgressID)
            XCTAssertEqual(navigator.issuedNavigationIdentity, expectedIssuedIdentity)
            _ = startupDelegate
        }

        // Scenario 2: WebViewCoordinator is installed BEFORE scheduleWebViewBinding (configureWebView order).
        // Queued request adopts synchronously on binding without duplicate load and reconciles cleanly.
        do {
            let navigator = WebViewNavigator()
            var committedStates = [WebViewState]()
            var finishedStates = [WebViewState]()
            let commitExpectation = expectation(description: "immediate preload didCommit reconciled")
            let finishExpectation = expectation(description: "immediate preload didFinish reconciled")
            let webViewModel = WebView(
                navigator: navigator,
                state: .constant(.empty),
                onNavigationCommitted: { state in
                    committedStates.append(state)
                    commitExpectation.fulfill()
                },
                onNavigationFinished: { state in
                    finishedStates.append(state)
                    finishExpectation.fulfill()
                }
            )
            let coordinator = webViewModel.makeCoordinatorForTesting()
            let preloadedWebView = CountingEnhancedWKWebView(
                frame: CGRect(x: 0, y: 0, width: 393, height: 852),
                configuration: WKWebViewConfiguration()
            )
            let preloadNav = try XCTUnwrap(
                preloadedWebView.load(URLRequest(url: URL(string: "about:blank")!))
            )
            preloadedWebView.loadRequestCount = 0
            preloadedWebView.beginStartupPreload(url: ebookURL, navigation: preloadNav)
            XCTAssertTrue(preloadedWebView.recordStartupPreloadCommit(preloadNav))
            XCTAssertTrue(preloadedWebView.recordStartupPreloadFinish(preloadNav))

            navigator.load(URLRequest(url: ebookURL))
            let expectedIssuedIdentity = try XCTUnwrap(navigator.issuedNavigationIdentity)
            let expectedProgressID = try XCTUnwrap(navigator.issuedNavigationProgressID)

            preloadedWebView.navigationDelegate = coordinator
            coordinator.scheduleWebViewBinding(preloadedWebView, paginationReason: "test.queued-with-coordinator")

            XCTAssertNil(preloadedWebView.startupPreload)
            XCTAssertNil(navigator.pendingRequest)
            XCTAssertEqual(preloadedWebView.loadRequestCount, 0)

            await fulfillment(of: [commitExpectation, finishExpectation], timeout: 2.0)
            XCTAssertEqual(committedStates.count, 1)
            XCTAssertEqual(finishedStates.count, 1)
            XCTAssertEqual(committedStates.first?.committedNavigationProgressID, expectedProgressID)
            XCTAssertEqual(navigator.issuedNavigationIdentity, expectedIssuedIdentity)
        }
    }

    func testCancelledStartupPreloadCannotDisplaceReplacementHTMLCommit() throws {
        final class RecordingWebView: EnhancedWKWebView {
            var htmlNavigation: WKNavigation?
            override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
                htmlNavigation = super.loadHTMLString(string, baseURL: baseURL)
                return htmlNavigation
            }
        }

        let url = URL(string: "about:blank")!
        let contentID = WebViewPoolContentID("replacement")
        for queued in [true, false] {
            let navigator = WebViewNavigator()
            let model = WebView(navigator: navigator, state: .constant(.empty))
            let coordinator = model.makeCoordinatorForTesting()
            let view = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let preload = try XCTUnwrap(view.load(URLRequest(url: url)))
            view.beginStartupPreload(url: url, navigation: preload)
            if queued { navigator.loadHTML("<p>replacement</p>", contentID: contentID) }
            view.navigationDelegate = coordinator
            coordinator.scheduleWebViewBinding(view, paginationReason: "test.preload-cancellation")
            if !queued { navigator.loadHTML("<p>replacement</p>", contentID: contentID) }
            let replacement = try XCTUnwrap(view.htmlNavigation)
            XCTAssertNil(view.startupPreload)
            XCTAssertEqual(view.navigationCallbackDisposition(preload), .stale)

            coordinator.webView(view, didFailProvisionalNavigation: preload, withError: URLError(.cancelled))
            XCTAssertEqual(view.poolPendingContentID, contentID)
            XCTAssertEqual(view.navigationCallbackDisposition(replacement), .current)
            coordinator.webView(view, didCommit: replacement)
            XCTAssertNotNil(navigator.readerLoadCommittedAt)
            coordinator.webView(view, didFinish: replacement)
            XCTAssertEqual(view.poolReadyContentID, contentID)
        }
    }

    @MainActor
    func testWebContentProcessTerminationNotPoisonedAfterNonMatchingLoadsOrFailedStartupPreload() throws {
        let preloadURL = URL(string: "ebook://ebook/load/local/Books/preloaded.epub")!
        let articleURL = URL(string: "https://example.com/article")!

        func makeCoordinatorHarness() -> (
            navigator: WebViewNavigator,
            coordinator: WebViewCoordinator,
            reasons: () -> [WebViewDocumentContextInvalidationReason]
        ) {
            let navigator = WebViewNavigator()
            var invalidationReasons = [WebViewDocumentContextInvalidationReason]()
            let webViewModel = WebView(
                navigator: navigator,
                state: .constant(.empty),
                onDocumentContextInvalidated: { _, reason in
                    invalidationReasons.append(reason)
                }
            )
            let coordinator = webViewModel.makeCoordinatorForTesting()
            return (navigator, coordinator, { invalidationReasons })
        }

        // 1. Direct load(data:) after binding clears startupPreload so termination fires invalidation.
        do {
            let harness = makeCoordinatorHarness()
            let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let preloadNav = try XCTUnwrap(webView.load(URLRequest(url: URL(string: "about:blank")!)))
            webView.beginStartupPreload(url: preloadURL, navigation: preloadNav)
            webView.navigationDelegate = harness.coordinator
            harness.coordinator.scheduleWebViewBinding(webView, paginationReason: "test.data-direct")

            XCTAssertTrue(
                harness.navigator.load(
                    Data("<html><body>data</body></html>".utf8),
                    mimeType: "text/html",
                    characterEncodingName: "utf-8",
                    baseURL: articleURL
                )
            )
            XCTAssertNil(webView.startupPreload)

            harness.coordinator.webViewWebContentProcessDidTerminate(webView)
            XCTAssertEqual(harness.reasons(), [.webContentProcessTerminated])
        }

        // 2. Queued load(data:) flushed on binding clears startupPreload so termination fires invalidation.
        do {
            let harness = makeCoordinatorHarness()
            XCTAssertTrue(
                harness.navigator.load(
                    Data("<html><body>queued data</body></html>".utf8),
                    mimeType: "text/html",
                    characterEncodingName: "utf-8",
                    baseURL: articleURL
                )
            )
            let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let preloadNav = try XCTUnwrap(webView.load(URLRequest(url: URL(string: "about:blank")!)))
            webView.beginStartupPreload(url: preloadURL, navigation: preloadNav)
            webView.navigationDelegate = harness.coordinator
            harness.coordinator.scheduleWebViewBinding(webView, paginationReason: "test.data-queued")

            XCTAssertNil(webView.startupPreload)

            harness.coordinator.webViewWebContentProcessDidTerminate(webView)
            XCTAssertEqual(harness.reasons(), [.webContentProcessTerminated])
        }

        // 3. Direct and queued loadHTML clear startupPreload so termination fires invalidation.
        for queueBeforeBind in [false, true] {
            let harness = makeCoordinatorHarness()
            if queueBeforeBind {
                harness.navigator.loadHTML("<html><body>queued html</body></html>", baseURL: articleURL)
            }
            let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let preloadNav = try XCTUnwrap(webView.load(URLRequest(url: URL(string: "about:blank")!)))
            webView.beginStartupPreload(url: preloadURL, navigation: preloadNav)
            webView.navigationDelegate = harness.coordinator
            harness.coordinator.scheduleWebViewBinding(webView, paginationReason: "test.html")
            if !queueBeforeBind {
                harness.navigator.loadHTML("<html><body>direct html</body></html>", baseURL: articleURL)
            }

            XCTAssertNil(webView.startupPreload)

            harness.coordinator.webViewWebContentProcessDidTerminate(webView)
            XCTAssertEqual(harness.reasons(), [.webContentProcessTerminated])
        }

        // 4. Failed startup preload does not swallow subsequent WebContent process terminations.
        do {
            let harness = makeCoordinatorHarness()
            let webView = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let preloadNav = try XCTUnwrap(webView.load(URLRequest(url: URL(string: "about:blank")!)))
            webView.beginStartupPreload(url: preloadURL, navigation: preloadNav)
            webView.navigationDelegate = harness.coordinator
            harness.coordinator.scheduleWebViewBinding(webView, paginationReason: "test.failed-preload")

            // First failure (e.g. provisional failure during preload) transitions phase to .failed.
            XCTAssertTrue(webView.recordStartupPreloadFailure(preloadNav))
            XCTAssertEqual(webView.startupPreload?.phase, .failed)
            XCTAssertFalse(webView.recordStartupPreloadFailure(nil))

            // A subsequent WebContent process crash must NOT be swallowed.
            harness.coordinator.webViewWebContentProcessDidTerminate(webView)
            XCTAssertNil(webView.startupPreload)
            XCTAssertEqual(harness.reasons(), [.webContentProcessTerminated])
        }
    }

    @MainActor
    func testStartupPreloadFinishedReconcilesCommitAndFinish() {
        let targetURL = URL(string: "ebook://ebook/load/local/Books/reconcile.epub")!
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var currentState = WebViewState.empty
        let stateBinding = SwiftUI.Binding(
            get: { currentState },
            set: { currentState = $0 }
        )
        let commitReconciled = expectation(description: "startup preload didCommit reconciled")
        commitReconciled.assertForOverFulfill = false
        let finishReconciled = expectation(description: "startup preload didFinish reconciled")
        finishReconciled.assertForOverFulfill = false
        let model = WebView(
            navigator: navigator,
            state: stateBinding,
            scriptCaller: caller,
            onNavigationCommitted: { _ in
                commitReconciled.fulfill()
            },
            onNavigationFinished: { _ in
                finishReconciled.fulfill()
            }
        )
        let coordinator = model.makeCoordinatorForTesting()
        let view = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.setWebView(view)
        view.navigationDelegate = coordinator
        navigator.webView = view

        do {
            let nav = view.load(URLRequest(url: URL(string: "about:blank")!))
            view.beginStartupPreload(url: targetURL, navigation: nav)
            XCTAssertTrue(view.recordStartupPreloadCommit(nav))
            XCTAssertTrue(view.recordStartupPreloadFinish(nav))
            view.stopLoading()

            navigator.load(URLRequest(url: targetURL))
            XCTAssertNil(view.startupPreload)
        }

        wait(for: [commitReconciled, finishReconciled], timeout: 5.0)
        XCTAssertFalse(currentState.isLoading)
    }

    @MainActor
    func testSeedPreloadedStartupWebViewPreventsDuplicateWarmCreationAndRespectsTotalCountTarget() {
        let pool = WebViewPool(warmUpCount: 1, keepAliveCount: 0)
        pool.totalCountTarget = 1
        pool.skipsResetLoadOnImmediateCheckout = true

        let preloaded = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let targetURL = URL(string: "ebook://ebook/load/local/Books/budget.epub")!
        let nav = preloaded.load(URLRequest(url: URL(string: "about:blank")!))
        preloaded.beginStartupPreload(url: targetURL, navigation: nav)
        pool.seedPreloadedStartupWebView(preloaded)

        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(pool.totalCount, 1)

        var createdCount = 0
        pool.setCreationClosureIfNeeded {
            createdCount += 1
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertEqual(createdCount, 0)
        XCTAssertEqual(pool.retainedCount, 1)
        XCTAssertEqual(pool.totalCount, 1)

        let adopted = pool.dequeue {
            XCTFail("Expected preloaded startup web view to be adopted")
            return EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertTrue(adopted === preloaded)
        XCTAssertEqual(createdCount, 0)
        XCTAssertEqual(pool.retainedCount, 0)
        XCTAssertEqual(pool.leasedCount, 1)
        XCTAssertEqual(pool.totalCount, 1)

        // Seeding a preloaded view when a warm view is already retained trims the excess warm view.
        let secondPool = WebViewPool(warmUpCount: 1, keepAliveCount: 0)
        secondPool.totalCountTarget = 1
        secondPool.setCreationClosureIfNeeded {
            EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        XCTAssertEqual(secondPool.retainedCount, 1)
        XCTAssertEqual(secondPool.totalCount, 1)

        let secondPreloaded = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        secondPool.seedPreloadedStartupWebView(secondPreloaded)
        XCTAssertEqual(secondPool.retainedCount, 1)
        XCTAssertEqual(secondPool.totalCount, 1)
    }

    @MainActor
    func testStartupPreloadReconciliationSkipsDidFinishWhenCommitStartsNewNavigation() async {
        let targetURL = URL(string: "ebook://ebook/load/local/Books/first.epub")!
        let secondURL = URL(string: "ebook://ebook/load/local/Books/second.epub")!
        let caller = WebViewScriptCaller()
        let navigator = WebViewNavigator()
        var currentState = WebViewState.empty
        let stateBinding = SwiftUI.Binding(
            get: { currentState },
            set: { currentState = $0 }
        )
        var commitCount = 0
        var finishCount = 0
        let commitFired = expectation(description: "startup preload didCommit fired")
        commitFired.assertForOverFulfill = false
        let model = WebView(
            navigator: navigator,
            state: stateBinding,
            scriptCaller: caller,
            onNavigationCommitted: { _ in
                commitCount += 1
                if commitCount == 1 {
                    navigator.load(URLRequest(url: secondURL))
                    commitFired.fulfill()
                }
            },
            onNavigationFinished: { _ in
                finishCount += 1
            }
        )
        let coordinator = model.makeCoordinatorForTesting()
        let view = EnhancedWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.setWebView(view)
        view.navigationDelegate = coordinator
        navigator.webView = view

        let nav = view.load(URLRequest(url: URL(string: "about:blank")!))
        view.beginStartupPreload(url: targetURL, navigation: nav)
        XCTAssertTrue(view.recordStartupPreloadCommit(nav))
        XCTAssertTrue(view.recordStartupPreloadFinish(nav))
        view.stopLoading()

        navigator.load(URLRequest(url: targetURL))
        XCTAssertNil(view.startupPreload)

        await fulfillment(of: [commitFired], timeout: 5.0)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(finishCount, 0)
    }

    func testWebViewUserScriptSchemeFilteringAndSignature() {
        let ebookOnly = WebViewUserScript(
            source: "void 0;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            allowedSchemes: ["EBOOK"]
        )
        let nonEbook = WebViewUserScript(
            source: "void 0;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            excludedSchemes: ["ebook"]
        )
        let domainAndScheme = WebViewUserScript(
            source: "void 0;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            allowedDomains: ["example.com"],
            excludedSchemes: ["ebook"]
        )
        let ebookURL = URL(string: "ebook://ebook/load/book.epub")!
        let httpsExample = URL(string: "https://example.com/article")!
        let httpsOther = URL(string: "https://other.example/article")!

        XCTAssertTrue(ebookOnly.applies(to: ebookURL))
        XCTAssertFalse(ebookOnly.applies(to: httpsExample))
        XCTAssertFalse(ebookOnly.applies(to: nil))

        XCTAssertFalse(nonEbook.applies(to: ebookURL))
        XCTAssertTrue(nonEbook.applies(to: httpsExample))
        XCTAssertTrue(nonEbook.applies(to: nil))

        XCTAssertTrue(domainAndScheme.applies(to: httpsExample))
        XCTAssertFalse(domainAndScheme.applies(to: httpsOther))
        XCTAssertFalse(domainAndScheme.applies(to: ebookURL))

        XCTAssertNotEqual(ebookOnly, nonEbook)
        XCTAssertNotEqual(ebookOnly.configurationSignatureComponent, nonEbook.configurationSignatureComponent)
    }

    @MainActor
    func testResolvedUserScriptDomainUsesStartupPreloadAndPendingRequestWhenURLIsBlank() {
        let ebookURL = URL(string: "ebook://ebook/load/book.epub")!
        let ebookOnly = WebViewUserScript(
            source: "window.__ebookOnly = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            allowedSchemes: ["ebook"]
        )
        let webOnly = WebViewUserScript(
            source: "window.__webOnly = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            excludedSchemes: ["ebook"]
        )
        let config = WebViewConfig(userScripts: [ebookOnly, webOnly])
        let navigator = WebViewNavigator()
        let webViewModel = WebView(
            config: config,
            navigator: navigator,
            state: .constant(.empty)
        )
        let coordinator = webViewModel.makeCoordinatorForTesting()
        let enhanced = EnhancedWKWebView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            configuration: WKWebViewConfiguration()
        )
        enhanced.beginStartupPreload(url: ebookURL, navigation: nil)

        XCTAssertNil(enhanced.url)
        XCTAssertEqual(webViewModel.resolvedUserScriptDomain(for: enhanced), ebookURL)

        webViewModel.updateUserScripts(
            webView: enhanced,
            coordinator: coordinator,
            forDomain: webViewModel.resolvedUserScriptDomain(for: enhanced),
            config: config
        )
        let installedSources = Set(enhanced.configuration.userContentController.userScripts.map(\.source))
        XCTAssertTrue(installedSources.contains(ebookOnly.source))
        XCTAssertFalse(installedSources.contains(webOnly.source))

        enhanced.clearStartupPreload()
        navigator.pendingRequest = URLRequest(url: ebookURL)
        XCTAssertEqual(webViewModel.resolvedUserScriptDomain(for: enhanced), ebookURL)
    }
}
