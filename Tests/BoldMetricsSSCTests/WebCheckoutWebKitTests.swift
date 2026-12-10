#if os(iOS)
import WebKit
import XCTest
@testable import BoldMetricsSSC

/// Writes through the real `WKHTTPCookieStore` and reads the cookies back in a page on the
/// domain, decoding `bmRecIds` the way `purchase.js` does. Runs on the iOS Simulator
/// (`xcodebuild test -scheme BoldMetricsSSC -destination 'platform=iOS Simulator,…'`).
@MainActor
final class WebCheckoutWebKitTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate {
        var finished: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finished?.resume(); finished = nil
        }
    }

    let domain = "sdk-webkit-test.example"

    func testCookiesReachDocumentCookieAndDecodeLikePurchaseJS() async throws {
        let suite = "WebCheckoutWebKitTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let anon = "3F2B8C1E-7A4D-4E9B-9C55-0D6A1B2C3D4E"
        let config = SSCConfig(client: "bmi", anonId: anon, webCheckoutDomains: [domain])
        let store = WKWebsiteDataStore.default().httpCookieStore

        // 1. Plain JSON: product IDs with spaces, quotes, commas and slashes.
        SSCRecIDs.store("rec-1", productId: "Mens Nano Vest", defaults: defaults)
        SSCRecIDs.store("rec-2", productId: "Tee, \"Classic\" a/b", defaults: defaults)
        await SSCWebCheckout.sync(config: config, defaults: defaults)
        var page = try await read()
        XCTAssertEqual(page["bm"] as? String, anon.lowercased())
        XCTAssertEqual(page["raw"] as? String, #"{"Mens Nano Vest":{"rec_id":"rec-1"},"Tee, \"Classic\" a/b":{"rec_id":"rec-2"}}"#)
        XCTAssertEqual(page["decoded"] as? [String: [String: String]],
                       ["Mens Nano Vest": ["rec_id": "rec-1"], "Tee, \"Classic\" a/b": ["rec_id": "rec-2"]])

        // 2. A product ID that needs encoding switches the whole value to Base64URL.
        SSCRecIDs.store("rec-3", productId: "Trail Jogger™ 50%", defaults: defaults)
        await SSCWebCheckout.sync(config: config, defaults: defaults)
        page = try await read()
        let raw = try XCTUnwrap(page["raw"] as? String)
        XCTAssertNotNil(raw.range(of: "^[A-Za-z0-9_-]{21,}$", options: .regularExpression), raw)
        XCTAssertEqual((page["decoded"] as? [String: [String: String]])?["Trail Jogger™ 50%"], ["rec_id": "rec-3"])
        XCTAssertEqual((page["decoded"] as? [String: Any])?.count, 3)

        let written = await store.allCookies().filter { $0.domain == "." + domain }
        XCTAssertEqual(Set(written.map(\.name)), ["bm", "bmRecIds"])
        for cookie in written {
            XCTAssertTrue(cookie.isSecure)
            XCTAssertEqual(cookie.path, "/")
            XCTAssertGreaterThan(cookie.expiresDate ?? .distantPast, Date().addingTimeInterval(359 * 86_400))
        }

        await SSCWebCheckout.remove(cookie: "bm", config: config)
        await SSCWebCheckout.remove(cookie: "bmRecIds", config: config)
        let left = await store.allCookies().filter { $0.domain == "." + domain }
        XCTAssertTrue(left.isEmpty)
    }

    /// Loads a page on a subdomain and returns `bm`, the raw `bmRecIds` and its decoded value,
    /// decoded with purchase.js's own rules (js-cookie reading + decodeURIComponent + Base64URL).
    private func read() async throws -> [String: Any] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let loader = Loader()
        webView.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.finished = continuation
            webView.loadHTMLString("<p>checkout</p>", baseURL: URL(string: "https://secure.\(domain)/checkout")!)
        }
        let script = """
        var jar = {};
        document.cookie.split('; ').forEach(function (c) {
          var parts = c.split('='); var name = parts.shift(); var value = parts.join('=');
          if (!(name in jar)) jar[name] = decodeURIComponent(value.replace(/(%[\\dA-F]{2})+/gi, decodeURIComponent));
        });
        var raw = jar.bmRecIds; var text = raw;
        if (/^[A-Za-z0-9_-]+$/.test(text) && text.length > 20) {
          var b = text.replace(/-/g, '+').replace(/_/g, '/'); while (b.length % 4) b += '=';
          text = decodeURIComponent(atob(b));
        }
        return JSON.stringify({ bm: jar.bm, raw: raw, decoded: JSON.parse(text) });
        """
        let result = try await webView.callAsyncJavaScript(script, contentWorld: .page) as? String
        let data = try XCTUnwrap(result?.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
#endif
