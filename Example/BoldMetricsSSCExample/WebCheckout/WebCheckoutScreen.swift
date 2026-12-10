import BoldMetricsSSC
import SwiftUI
import WebKit

/// Case B of purchase tracking: an order confirmed in a web checkout inside the app.
///
/// Shows a test order confirmation page in a `WKWebView` on the default data store, on
/// `https://checkout.example.com/` (the example config sets `webCheckoutDomains = ["example.com"]`).
/// The page runs the real purchase script and calls `bmiWriteTransaction`. Every request the page
/// makes is captured and answered with a fake 200, so no order leaves the device. The screen then
/// checks that the captured payload carries the SDK's shopper ID and the product's rec ID.
struct WebCheckoutScreen: View {
    @EnvironmentObject var model: StoreModel
    @StateObject private var checkout = WebCheckoutModel()

    var body: some View {
        VStack(spacing: 0) {
            CheckoutWebView(checkout: checkout, order: order)
            Divider()
            result
        }
        .navigationTitle("Web checkout")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var productId: String { model.fixture?.product.id ?? "" }

    private var order: [String: Any] {
        [
            "client_id": model.client,
            "transaction_id": "TEST-\(Int(Date().timeIntervalSince1970))",
            "currency": "USD",
            "total_price": model.fixture?.product.price ?? 0,
            "purchases": [[
                "product_id": productId,
                "category": model.fixture?.product.type ?? "test",
                "size": model.selectedSize ?? "M",
                "quantity": 1,
            ]],
        ]
    }

    private var result: some View {
        let expectedUser = SSCAnonID.resolve(hostId: model.config.anonId)
        let expectedRec = SSCRecIDs.all()[productId]
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Script: \(checkout.scriptSource)").font(.caption)
                Text("Expected user_id \(expectedUser)").font(.caption.monospaced())
                Text("Expected rec_id \(expectedRec ?? "none (get a recommendation first)")").font(.caption.monospaced())
                if let payload = checkout.payload {
                    let userId = payload["user_id"] as? String
                    let recIds = payload["rec_ids"] as? [String: Any]
                    let recId = (recIds?[productId] as? [String: Any])?["rec_id"] as? String
                    let pass = userId == expectedUser && expectedRec != nil && recId == expectedRec
                    Text("Captured POST \(checkout.requestURL ?? "")").font(.caption.monospaced())
                    Text("user_id \(userId ?? "missing")").font(.caption.monospaced())
                    Text("rec_ids \(checkout.recIdsText)").font(.caption.monospaced())
                    Text(pass ? "PASS: payload carries the app's shopper ID and rec ID"
                              : "FAIL: payload doesn't match the SDK's IDs")
                        .font(.headline).foregroundColor(pass ? .green : .red)
                        .accessibilityIdentifier("checkoutResult")
                } else {
                    Text("No order reported yet. Tap “Report test order”.").font(.caption).foregroundColor(.secondary)
                }
                ForEach(Array(checkout.log.enumerated()), id: \.offset) { Text($0.element).font(.caption2.monospaced()) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .frame(maxHeight: 260)
    }
}

final class WebCheckoutModel: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published var payload: [String: Any]?
    @Published var requestURL: String?
    @Published var recIdsText = ""
    @Published var log: [String] = []
    @Published var scriptSource = ""

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        let value = body["value"] as? String ?? ""
        switch kind {
        case "request":
            let url = body["url"] as? String ?? ""
            let text = body["body"] as? String ?? ""
            print("[WebCheckout] captured \(url) \(text)")
            guard url.contains("purchase"),
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                log.append("blocked \(url)")
                return
            }
            requestURL = url
            payload = json
            if let recIds = json["rec_ids"],
               let data = try? JSONSerialization.data(withJSONObject: recIds, options: [.sortedKeys, .withoutEscapingSlashes]) {
                recIdsText = String(data: data, encoding: .utf8) ?? ""
            }
        case "cookies":
            print("[WebCheckout] document.cookie: \(value)")
            log.append("document.cookie: \(value)")
        default:
            print("[WebCheckout] \(value)")
            log.append(value)
        }
    }
}

struct CheckoutWebView: UIViewRepresentable {
    static let baseURL = URL(string: "https://checkout.example.com/checkout/thank_you")!

    let checkout: WebCheckoutModel
    let order: [String: Any]

    func makeUIView(context: Context) -> WKWebView {
        let content = WKUserContentController()
        content.add(checkout, name: "checkout")
        content.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))

        var html = Bundle.main.url(forResource: "checkout", withExtension: "html")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "<p>checkout.html missing</p>"
        let orderJSON = (try? JSONSerialization.data(withJSONObject: order))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        html = html.replacingOccurrences(of: "/*ORDER*/", with: orderJSON)

        // The purchase script is a local file (gitignored, see README); it isn't part of this repo.
        if let url = Bundle.main.url(forResource: "purchase", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            content.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            DispatchQueue.main.async { checkout.scriptSource = "WebCheckout/purchase.js" }
        } else {
            DispatchQueue.main.async { checkout.scriptSource = "none: add WebCheckout/purchase.js (see README)" }
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default() // the store the SDK writes the cookies to
        configuration.userContentController = content
        let webView = WKWebView(frame: .zero, configuration: configuration)
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        webView.loadHTMLString(html, baseURL: Self.baseURL)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: ()) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "checkout")
    }

    /// Hands every request to the app and answers 200 without sending it.
    static let captureScript = """
    (function () {
      function note(text) { try { window.webkit.messageHandlers.checkout.postMessage({ kind: 'log', value: text }); } catch (e) {} }
      function send(url, body) {
        try {
          window.webkit.messageHandlers.checkout.postMessage({
            kind: 'request', url: String(url), body: typeof body === 'string' ? body : (body == null ? '' : String(body))
          });
        } catch (e) {}
      }
      window.fetch = function (input, init) {
        send(input && input.url ? input.url : input, init && init.body);
        return Promise.resolve(new Response('{"ok":true}', { status: 200, headers: { 'Content-Type': 'application/json' } }));
      };
      if (navigator.sendBeacon) navigator.sendBeacon = function (url, body) { send(url, body); return true; };
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) { this.__bmUrl = url; return open.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function (body) {
        send(this.__bmUrl, body);
        Object.defineProperty(this, 'readyState', { value: 4 });
        Object.defineProperty(this, 'status', { value: 200 });
        Object.defineProperty(this, 'responseText', { value: '{"ok":true}' });
        var xhr = this;
        setTimeout(function () { xhr.onreadystatechange && xhr.onreadystatechange(); xhr.onload && xhr.onload(); }, 0);
      };
      note('request capture installed');
    })();
    """
}
