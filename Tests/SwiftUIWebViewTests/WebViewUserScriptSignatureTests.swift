import JavaScriptCore
import WebKit
import XCTest
@testable import SwiftUIWebView

@MainActor
final class WebViewUserScriptSignatureTests: XCTestCase {
    func testConfigurationSignatureChangesForInstalledScriptConfiguration() {
        let base = WebViewUserScript(
            source: "window.exampleValue = 1",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )

        XCTAssertNotEqual(
            base.configurationSignatureComponent,
            WebViewUserScript(
                source: "window.exampleValue = 2",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ).configurationSignatureComponent
        )
        XCTAssertNotEqual(
            base.configurationSignatureComponent,
            WebViewUserScript(
                source: "window.exampleValue = 1",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ).configurationSignatureComponent
        )
        XCTAssertNotEqual(
            base.configurationSignatureComponent,
            WebViewUserScript(
                source: "window.exampleValue = 1",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: false
            ).configurationSignatureComponent
        )
        XCTAssertNotEqual(
            base.configurationSignatureComponent,
            WebViewUserScript(
                source: "window.exampleValue = 1",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .page
            ).configurationSignatureComponent
        )
    }

    func testConfigurationSignatureIncludesDomainFilterMetadata() {
        let unrestricted = WebViewUserScript(
            source: "window.exampleValue = 1",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        let restricted = WebViewUserScript(
            source: "window.exampleValue = 1",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            allowedDomains: ["example.com"]
        )

        XCTAssertNotEqual(
            unrestricted.configurationSignatureComponent,
            restricted.configurationSignatureComponent
        )
    }

    func testBackgroundStatusUserScriptDisconnectsRootObserverAndDeduplicatesBodyStyleObserver() throws {
        let context = try XCTUnwrap(JSContext())
        var jsException: String?
        context.exceptionHandler = { _, value in
            jsException = value?.toString()
        }
        context.evaluateScript("""
            var __observers = [];
            var __computedStyleCalls = 0;
            var __reportedValues = [];
            var __currentBgColor = 'rgb(255, 255, 255)';
            var document = { documentElement: { nodeName: 'HTML' }, body: null };
            var window = {
                location: { href: 'https://example.com/', protocol: 'https:', origin: 'https://example.com' },
                getComputedStyle: function() {
                    __computedStyleCalls += 1;
                    return {
                        getPropertyValue: function(prop) {
                            if (prop === 'background-color') return __currentBgColor;
                            if (prop === 'background-image') return 'none';
                            return '';
                        }
                    };
                },
                webkit: {
                    messageHandlers: {
                        swiftUIWebViewBackgroundStatus: {
                            postMessage: function(val) { __reportedValues.push(val); }
                        }
                    }
                }
            };
            window.top = window;
            function MutationObserver(callback) {
                this.callback = callback;
                this.disconnected = false;
                this.observedTargets = [];
                __observers.push(this);
            }
            MutationObserver.prototype.observe = function(target, options) {
                this.observedTargets.push({ target: target, options: options });
            };
            MutationObserver.prototype.disconnect = function() {
                this.disconnected = true;
            };
        """)

        let script = WebViewBackgroundStatusUserScript().userScript.source
        context.evaluateScript(script)
        XCTAssertNil(jsException)
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__observers[0].disconnected")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 0)

        // Mutations before document.body exists must not call getComputedStyle or attach body observers.
        context.evaluateScript("__observers[0].callback([{ type: 'childList' }, { type: 'childList' }]);")
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__observers[0].disconnected")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 0)

        // Once document.body appears, disconnect the root observer, check style once, and attach one bodyObserver.
        context.evaluateScript("""
            document.body = { nodeName: 'BODY' };
            __observers[0].callback([
                { type: 'childList' },
                { type: 'childList' },
                { type: 'childList' },
                { type: 'childList' }
            ]);
        """)
        XCTAssertNil(jsException)
        XCTAssertEqual(context.evaluateScript("__observers[0].disconnected")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__reportedValues.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__reportedValues[0]")?.toBool(), true)

        // Multiple style mutations in one batch must invoke getComputedStyle at most once
        // and never attach additional body observers.
        context.evaluateScript("""
            __currentBgColor = 'rgba(0, 0, 0, 0)';
            __observers[1].callback([
                { type: 'attributes', attributeName: 'style' },
                { type: 'attributes', attributeName: 'style' },
                { type: 'attributes', attributeName: 'style' }
            ]);
        """)
        XCTAssertNil(jsException)
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("__reportedValues.length")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("__reportedValues[1]")?.toBool(), false)
    }

    func testBackgroundStatusUserScriptFallsBackToDocumentWhenDocumentElementIsNullAtStart() throws {
        let context = try XCTUnwrap(JSContext())
        var jsException: String?
        context.exceptionHandler = { _, value in
            jsException = value?.toString()
        }
        context.evaluateScript("""
            var __observers = [];
            var __computedStyleCalls = 0;
            var __reportedValues = [];
            var __currentBgColor = 'rgb(255, 255, 255)';
            var document = { nodeName: '#document', documentElement: null, body: null };
            var window = {
                location: { href: 'https://example.com/', protocol: 'https:', origin: 'https://example.com' },
                getComputedStyle: function() {
                    __computedStyleCalls += 1;
                    return {
                        getPropertyValue: function(prop) {
                            if (prop === 'background-color') return __currentBgColor;
                            if (prop === 'background-image') return 'none';
                            return '';
                        }
                    };
                },
                webkit: {
                    messageHandlers: {
                        swiftUIWebViewBackgroundStatus: {
                            postMessage: function(val) { __reportedValues.push(val); }
                        }
                    }
                }
            };
            window.top = window;
            function MutationObserver(callback) {
                this.callback = callback;
                this.disconnected = false;
                this.observedTargets = [];
                __observers.push(this);
            }
            MutationObserver.prototype.observe = function(target, options) {
                this.observedTargets.push({ target: target, options: options });
            };
            MutationObserver.prototype.disconnect = function() {
                this.disconnected = true;
            };
        """)

        let script = WebViewBackgroundStatusUserScript().userScript.source
        context.evaluateScript(script)
        XCTAssertNil(jsException)
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__observers[0].observedTargets.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__observers[0].observedTargets[0].target === document")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("__observers[0].disconnected")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 0)

        context.evaluateScript("""
            document.documentElement = { nodeName: 'HTML' };
            document.body = { nodeName: 'BODY' };
            __observers[0].callback([{ type: 'childList' }]);
        """)
        XCTAssertNil(jsException)
        XCTAssertEqual(context.evaluateScript("__observers[0].disconnected")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("__observers.length")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("__computedStyleCalls")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__reportedValues.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("__reportedValues[0]")?.toBool(), true)
    }

#if os(iOS)
    func testPageTopColorSamplingInvokesDoubleSetterWithTypedIMP() {
        let probe = PageTopColorDoubleSetterProbe()
        WKWebViewConfiguration.invokeDoubleSetter(named: "recordDoubleValue:", value: 5.0, on: probe)
        XCTAssertEqual(probe.receivedValue, 5.0)

        let configuration = WKWebViewConfiguration()
        configuration.enableManabiPageTopColorSampling()
    }
#endif
}

#if os(iOS)
private final class PageTopColorDoubleSetterProbe: NSObject {
    var receivedValue: Double?
    @objc func recordDoubleValue(_ value: Double) {
        receivedValue = value
    }
}
#endif
