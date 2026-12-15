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

    func testBackgroundObserverDisconnectsAfterBodyAppearsAndBatchesStyleChanges() throws {
        for initialRoot in ["null", "{}"] {
            let context = try XCTUnwrap(JSContext())
            var exceptions: [String] = []
            context.exceptionHandler = { _, exception in
                exceptions.append(exception?.toString() ?? "Unknown JavaScript exception")
            }
            context.evaluateScript("""
                var document = { documentElement: \(initialRoot), body: null };
                var observers = [];
                var styleReads = 0;
                var reported = [];
                var color = 'rgb(255, 255, 255)';
                var window = {
                    location: { origin: 'https://example.com' },
                    getComputedStyle: function() {
                        styleReads++;
                        return {
                            getPropertyValue: name => name === 'background-color' ? color : 'none'
                        };
                    },
                    webkit: { messageHandlers: {
                        swiftUIWebViewBackgroundStatus: { postMessage: value => reported.push(value) }
                    } }
                };
                window.top = window;
                function MutationObserver(callback) {
                    this.callback = callback;
                    this.observe = (target, options) => {
                        if (!target) throw new TypeError('An observer requires a target');
                        this.target = target;
                        this.options = options;
                    };
                    this.disconnect = () => { this.target = null; };
                    observers.push(this);
                }
                """)
            context.evaluateScript(WebViewBackgroundStatusUserScript().userScript.source)
            XCTAssertEqual(context.evaluateScript("observers.length")?.toInt32(), 1)
            XCTAssertTrue(try XCTUnwrap(context.evaluateScript(
                "observers[0].target === (document.documentElement || document)"
            )).toBool())

            context.evaluateScript("observers[0].callback([{ type: 'childList' }]);")
            XCTAssertEqual(context.evaluateScript("observers.length")?.toInt32(), 1)
            XCTAssertEqual(context.evaluateScript("styleReads")?.toInt32(), 0)

            context.evaluateScript("""
                document.documentElement = document.documentElement || {};
                document.body = {};
                observers[0].callback([{ type: 'childList' }, { type: 'childList' }]);
                """)
            XCTAssertTrue(try XCTUnwrap(context.evaluateScript("observers[0].target === null")).toBool())
            XCTAssertTrue(try XCTUnwrap(context.evaluateScript("observers[1].target === document.body")).toBool())
            XCTAssertEqual(context.evaluateScript("observers[1].options.attributeFilter.join(',')")?.toString(), "style")
            XCTAssertEqual(context.evaluateScript("observers.length")?.toInt32(), 2)
            XCTAssertEqual(context.evaluateScript("styleReads")?.toInt32(), 1)

            context.evaluateScript("""
                color = 'rgba(0, 0, 0, 0)';
                const style = { type: 'attributes', attributeName: 'style' };
                observers[1].callback([style, style, style]);
                """)
            XCTAssertEqual(context.evaluateScript("observers.length")?.toInt32(), 2)
            XCTAssertEqual(context.evaluateScript("styleReads")?.toInt32(), 2)
            XCTAssertEqual(context.evaluateScript("JSON.stringify(reported)")?.toString(), "[true,false]")
            XCTAssertTrue(exceptions.isEmpty, exceptions.joined(separator: "\n"))
        }
    }
}
