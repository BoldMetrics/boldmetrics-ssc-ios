# Bold Metrics Smart Size Chart — iOS SDK

Swift Package that embeds the Bold Metrics Smart Size Chart (SSC) in native iOS apps.

The SDK opens the hosted SSC embed page in a `WKWebView` sheet, hands it your product object, and turns the page's bridge messages into native callbacks. It contains no sizing logic and no client-specific code: the client name is runtime config.

> **Status:** pre-release (`0.1.0`). The hosted embed page is not deployed yet, so today the example runs against a locally served embed page (see [Running the example](#running-the-example-against-the-local-embed)).

Requirements: iOS 15+, Swift 5.9+ (Xcode 15+).

## Installation

Swift Package Manager, in Xcode (**File › Add Package Dependencies…**) or in `Package.swift`:

```swift
.package(url: "https://github.com/BoldMetrics/boldmetrics-ssc-ios.git", from: "0.1.0")
```

Add the `BoldMetricsSSC` product to your app target. The package ships a privacy manifest (`PrivacyInfo.xcprivacy`).

## Quick start

### 1. Configure once (e.g. at app launch)

```swift
import BoldMetricsSSC

SSC.configure(SSCConfig(
    client: "bmi",                 // your Bold Metrics client name
    environment: .production,      // .staging, or .custom(URL) for a local page
    locale: "en-US"                // optional, BCP 47
))
```

### 2. Describe the product

Same shape as the `window._boldmetrics.product` object your website sets:

```swift
let product = SSCProduct(
    id: "Mens Nano Vest",
    sizechart: "mens_nano_vest",
    title: "Nano Vest",
    type: "BMI MENS > Vests",
    price: 129,
    variants: [
        .init(id: "mens-nano-vest-04", size: "M", fit: "Regular", available: true),
        .init(id: "mens-nano-vest-05", size: "L", fit: "Regular", available: true),
    ]
)
```

### 3a. SwiftUI

```swift
struct ProductView: View {
    @State private var showSizeChart = false
    @State private var size: String?

    var body: some View {
        Button("Find my size") { showSizeChart = true }
            .sscSizeChart(isPresented: $showSizeChart, product: product, callbacks: SSCCallbacks(
                onRecommendation: { size = $0.sizeId },
                onSelectSize: { size = $0.sizeId },
                onAddToCart: { event in cart.add(product.id, size: event.sizeId) },
                onClose: { print("closed") },
                onError: { print("size chart error: \($0)") }
            ))
    }
}
```

### 3b. UIKit

```swift
let sizeChart = SSCSizeChartViewController(product: product, callbacks: SSCCallbacks(
    onSelectSize: { [weak self] in self?.select($0.sizeId) },
    onAddToCart: { [weak self] in self?.addToCart(sizeId: $0.sizeId) }
))
sizeChart.present(from: self)
```

Or set `delegate` to an `SSCDelegate` (every method is optional). Create a new controller for every presentation: after a close the page is blank.

## Events

| Callback | Bridge message | Notes |
| --- | --- | --- |
| `onLoad` | `bmi_ssc_loaded` | Widget is ready; the loading spinner is hidden. |
| `onRecommendation` | `bmi_recommendation_sent` | `sizeId`, `recId`. |
| `onSelectSize` | `bmi_selected_size` | Best match set, or the shopper tapped a size. |
| `onAddToCart` | `bmi_add_to_cart` | Add the item to **your** cart. `size` is the client's display label (e.g. `Medium`); match on `sizeId`. |
| `onSelectedItem` | `bmi_selected_item` | `variantId` of the matched product variant. |
| `onClose` | `bmi_close` or native dismissal | Fires exactly once per presentation, however the sheet closed. |
| `onError` | `bmi_error`, load failure, timeout | `SSCError.embed(code:message:)` (`missing_params`, `config_failed`, `no_size_chart`, `init_timeout`), `.loadFailed`, `.timeout` (no `bmi_ssc_loaded` within `loadTimeout`, default 10 s), `.notConfigured`. |
| `onEvent` | every message | Typed `SSCEvent` plus the raw `SSCMessage`. Unknown types arrive as `.unknown`. |

Size events (`SSCSizeEvent`) type only the stable fields: `size`, `sizeId`, `fit`, `recId`, `userId`. The raw vSizer response is `vsizer` and the whole payload is `raw`, both untyped (`SSCJSON`). The SDK keeps each product's latest `recId` itself for purchase attribution (see [Tracking purchases](#tracking-purchases)).

`bmi_open_url` and links in the page open in the system browser; the web view never leaves the embed origin.

### Inbound calls

```swift
sizeChart.setProduct(otherProduct) // re-runs the widget with another product
sizeChart.close()                  // same as the page's X
```

## Tracking purchases

Bold Metrics attributes an order to the size recommendations the shopper saw, using the shopper ID (`anon_id`) and the recommendation ID of each product. The SDK keeps both on the device: the shopper ID in `SSCAnonID`, and the latest recommendation ID per product in `SSCRecIDs` (stored on every recommendation, selected-size and add-to-cart event that carries one, keyed by the product the sheet shows).

How the order gets reported depends on where your app confirms it:

| Order confirmed in | What the app does | Who reports the order |
| --- | --- | --- |
| A. A native screen | Calls `SSC.trackPurchase(order)` after the order succeeds | The SDK |
| B. A web checkout inside the app (`WKWebView`) | Sets `webCheckoutDomains` in the config; nothing else | Your existing web purchase script (`purchase.js` or the Shopify pixel), as on your website |
| C. A hand-off to the system browser or `SFSafariViewController` | Not supported | Not attributed, unless your back end posts the order with the shopper and recommendation IDs |

**Report each order from one side only.** An order your in-app web checkout reports through the web purchase script (B) must not also go through `trackPurchase`, or it is posted twice with the same `transaction_id`. In a mixed flow (native checkout for most orders, a web page for some payment methods), set `webCheckoutDomains` and call `trackPurchase` only for the native orders. The SDK can't tell the two apart for you.

### Native checkout (A)

Call `trackPurchase` once per order, after your checkout confirms it. You pass the same order data your website passes to the web purchase script's `bmiWriteTransaction(data)`:

```swift
let order = SSCOrder(
    transactionId: "123456789",           // your order ID
    purchases: [
        SSCPurchase(
            productId: "Mens Nano Vest",  // the SSCProduct.id you open the size chart with
            category: "Vests",
            size: "M",
            productName: "Nano Vest",     // optional from here on
            variantId: "mens-nano-vest-04",
            variantSku: "NV-M-04",
            quantity: 1,
            msrp: 129,
            salePrice: 99
        ),
    ],
    shippingPrice: 5,                     // optional order fields
    currency: "USD",
    totalPrice: 104,
    zip: "10001",
    city: "New York",
    countryCode: "US"
)

SSC.trackPurchase(order) { result in
    if case .failure(let error) = result { print("purchase not reported: \(error)") }
}

// or, in async code:
let result = await SSC.trackPurchase(order)
```

What the SDK does:

- Adds your `client` (from the config), the shopper ID (`user_id`: the bare, lower-case UUID it sends to the size chart as `anon_id`), the recommendation IDs it stored (`rec_ids`), `is_shopify: false`, `platform: "ios"` and `sdk_version`, and posts the order as JSON in the background. Optional fields you leave nil are left out.
- Sends every stored recommendation ID, as the web purchase script does. An order with no recommendation (the shopper never opened the size chart) is still sent, with an empty `rec_ids`. The sheet doesn't need to be open.
- Never throws into or blocks your checkout. The completion runs on the main queue with `.success` (HTTP 2xx) or an `SSCPurchaseError`: `.notConfigured`, `.invalidOrder` (empty `transactionId`, no `purchases`, or a NaN / infinite amount; nothing is sent), `.network` (the request failed, then failed again on its one retry), or `.http(statusCode:body:)` (not retried).
- Keeps no offline queue: an order that fails twice isn't sent later. Report it from your back end if you need every order.
- Uses the global config from `SSC.configure`, or the `config:` you pass.

Request body (`POST`, `Content-Type: application/json`):

```json
{
  "client_id": "bmi",
  "transaction_id": "123456789",
  "user_id": "0f8e6c1a-1b2c-4d3e-8f90-123456789abc",
  "rec_ids": { "Mens Nano Vest": { "rec_id": "<recId>" } },
  "is_shopify": false,
  "platform": "ios",
  "sdk_version": "0.1.0",
  "shipping_price": 5,
  "currency": "USD",
  "total_price": 104,
  "zip": "10001",
  "city": "New York",
  "country_code": "US",
  "purchases": [
    {
      "product_id": "Mens Nano Vest",
      "category": "Vests",
      "size": "M",
      "product_name": "Nano Vest",
      "variant_id": "mens-nano-vest-04",
      "variant_sku": "NV-M-04",
      "quantity": 1,
      "msrp": 129,
      "sale_price": 99
    }
  ]
}
```

Endpoint by environment: `.production` posts to `https://web-api.boldmetrics.io/purchase`; `.staging` and `.custom` (a local embed page is a development setup) post to `https://web-api-staging.boldmetrics.io/purchase`. Set `purchaseURL` in the config to post somewhere else, e.g. a local purchase API. Test orders belong on staging: don't place test orders with a production config.

### Reporting orders from your own servers

If you send orders to Bold Metrics through your own server-side purchase feed instead of a purchase script, app orders need the same attribution values `trackPurchase` adds. Get them when the order is placed, attach them to the order, and pass them through your feed with the order:

```swift
let attribution = SSC.purchaseAttribution()
attribution.userId      // shopper ID, bare lower-case UUID
attribution.recIds      // [productId: recId], every stored recommendation ID
attribution.jsonObject  // [String: Any] with the snake_case keys below, for JSONSerialization
attribution.jsonString  // the same as a JSON string
```

```json
{
  "user_id": "0f8e6c1a-1b2c-4d3e-8f90-123456789abc",
  "rec_ids": { "Mens Nano Vest": { "rec_id": "<recId>" } },
  "platform": "ios",
  "sdk_version": "0.1.0"
}
```

These are exactly the keys and shapes `trackPurchase` puts in its request, so your feed can send them as the order's `user_id`, `rec_ids`, `platform` and `sdk_version`. `rec_ids` is `{}` when the shopper saw no recommendation. The call is synchronous, never throws, sends nothing, and works whether or not the size chart was ever opened; it uses your own shopper ID if the config has `anonId`.

Use it **instead of** `trackPurchase` for these orders, never both: an order reported from your servers and by the app is counted twice.

### Web checkout (B)

```swift
SSC.configure(SSCConfig(
    client: "bmi",
    webCheckoutDomains: ["example.com"]   // the checkout's domain; covers secure.example.com etc.
))
```

With `webCheckoutDomains` set, the SDK writes the cookies the Bold Metrics web widget writes, on each listed domain, into `WKWebsiteDataStore.default().httpCookieStore`:

- `bm`: the shopper ID (the bare, lower-case UUID the SDK sends as `anon_id`).
- `bmRecIds`: the recommendation IDs, `{ "<product id>": { "rec_id": "<recId>" } }`, merged into any `bmRecIds` already on that domain (the SDK's ID wins for the same product). Plain JSON, as the web widget writes it; when a product ID has characters a cookie can't carry safely (non-ASCII, `;`, `%`) the value is Base64URL-encoded the way the widget does it for such clients, which `purchase.js` and the Shopify pixel decode.

Both are domain cookies (`.example.com`) on `/`, `Secure`, expiring after 360 days like the web's. The SDK writes them when you call `SSC.configure` and whenever it stores a recommendation ID, in the background; it never blocks or throws into your app. Call `SSC.configure` again when the config changes. A sheet given its own `config` uses that config's domains for the IDs it stores.

Entries are bare hosts: a leading `.` is dropped, and URLs, hosts with a port or path, IP addresses and empty strings are ignored (logged when `debug` is on).

The purchase script on your order confirmation page then reads the cookies and reports the order exactly as it does on your website. Nothing else changes on the page.

Don't also call `trackPurchase` for these orders (see above).

**Limits**

- Only web views on the default data store see the cookies: a `WKWebView` whose configuration uses `WKWebsiteDataStore.nonPersistent()` or a custom store doesn't.
- `SFSafariViewController` and `ASWebAuthenticationSession` use Safari's cookies, not the app's. A checkout shown there is case C, not B.
- If shoppers also used the Bold Metrics size chart on your website inside that same web view, the checkout origin has `boldMetricsRecIds` in `localStorage`, which the purchase script reads instead of the `bmRecIds` cookie; the app's recommendation IDs are then not reported.
- Orders reported this way look like web orders: the web script doesn't send `platform` or `sdk_version`.
- Foundation has no `SameSite=None` value; the cookies carry no SameSite attribute, which WebKit treats the same way (sent in cross-site requests too).

### Resetting

`SSCRecIDs.reset()` forgets the stored recommendation IDs and `SSCAnonID.reset()` the shopper ID. With `webCheckoutDomains` set (in the global config), each also removes its cookie from those domains; a new `bm` is written on the next `SSC.configure` or stored recommendation ID.

### Privacy

`purchaseAttribution()` only returns values; what your servers send with them is up to you. `trackPurchase` sends the order you pass (items, prices, and the shipping zip, city and country if you set them) with the anonymous shopper ID and recommendation IDs, to measure how size recommendations affect purchases. The privacy manifest declares this as **purchase history**, linked to the user (your order ID can identify the shopper in your own systems), not used for tracking, purpose **analytics**. If you pass `zip` or `city`, consider whether your app's privacy label should also cover that part of the shipping address.

With web checkout (B) the cookies stay on the device until your checkout page's purchase script sends them with the order, as it does on your website; the SDK itself sends nothing for it. `UserDefaults` (where the IDs are kept) is declared too.

## Configuration reference

| `SSCConfig` field | Default | |
| --- | --- | --- |
| `client` | — | Required. |
| `environment` | `.production` | `.staging` (`ssc-assets.dev…`), `.production` (`ssc-assets.prd…`), or `.custom(URL)`. |
| `locale` | nil | BCP 47 tag. Sent with the product object and as `lang` / `locale` URL params. |
| `units` | nil | `.metric` / `.imperial`; overrides the client default. |
| `anonId` | nil | Your own shopper UUID. When nil the SDK generates one and keeps it in `UserDefaults` (not the Keychain, so it does not survive an uninstall). `SSCAnonID.reset()` forgets it. |
| `productDelivery` | `.userScript` | `.userScript` sets `window._boldmetrics` with a document-start `WKUserScript`. `.bridge` opens the page with `init=bridge` and answers `bmi_embed_boot` with `BoldMetricsEmbed.init(…)`. |
| `loadTimeout` | 10 | Seconds to wait for `bmi_ssc_loaded`. |
| `debug` | false | Makes the web view inspectable in Safari (iOS 16.4+) and logs what the SDK skips. |
| `webCheckoutDomains` | `[]` | Domains of a web checkout shown in a `WKWebView`; see [Tracking purchases](#tracking-purchases). Empty turns it off. |
| `purchaseURL` | nil | Where `trackPurchase` posts. Nil uses the environment's endpoint (production for `.production`, staging otherwise). |

The SDK adds `platform=ios`, `sdk_version` and `bridge=1` to the embed URL.

## Running the example against the local embed

`Example/` is a one-screen store (product page, size picker, cart badge, "Find my size", product switcher, a debug drawer with settings and the bridge event log). It depends on this package by local path, uses client `bmi`, and bundles three `bmi` fixture products.

1. Serve the SSC embed page on port 1337. Until the hosted page is deployed this needs a local build of the page, which is available to Bold Metrics developers only. Check that `http://localhost:1337/embed/index.html?client=bmi&product_id=Mens%20Nano%20Vest` loads in a browser.

2. Open `Example/BoldMetricsSSCExample.xcodeproj`, pick an iOS Simulator and run. The simulator reaches the Mac's `localhost` directly. The default environment is **Local (localhost:1337)**; switch to staging or production in the debug drawer (🐞) once the embed is deployed.

### Placing a test order in the example

**Place order** on the product page reports the cart with `SSC.trackPurchase`, the way a native checkout would, with a transaction ID of the form `sdk-test-ios-<unix time>` and every order and item field filled (fake values such as zip `00000` and city `Testville`), and logs the attribution values and the result in the event log. Add something to the cart first (from the product page or the size chart). The button is off when the environment is Production, so test orders only reach the staging endpoint (Local posts to staging too).

### Web checkout in the example

**Web checkout** on the product page opens a test order confirmation page in a `WKWebView` on the default data store, on `https://checkout.example.com/` (loaded from the app bundle, no network), and the example config sets `webCheckoutDomains = ["example.com"]`. The page runs your purchase script and calls `bmiWriteTransaction` when you tap **Report test order**. Every request the page makes is captured and answered with a fake 200, so no order is sent; the screen shows the captured `user_id` and `rec_ids` and checks them against the SDK's shopper ID and the product's recommendation ID.

The purchase script isn't part of this repository. Put a copy of your web purchase script at `Example/BoldMetricsSSCExample/WebCheckout/purchase.js` (gitignored); without it the page says the script is missing. `testWebCheckoutAttribution` runs the whole flow against the staging embed and needs that file.

Only the example app allows plain HTTP, and only to local hosts (`NSAllowsLocalNetworking` in `Example/Info.plist`). The SDK needs no ATS exception.

UI tests (`BoldMetricsSSCExampleUITests`) drive the whole flow against the local server: form → recommendation → add to cart → close, swipe-dismiss (one `onClose`), and the UIKit + `init=bridge` path:

```bash
xcodebuild test -project Example/BoldMetricsSSCExample.xcodeproj -scheme BoldMetricsSSCExample -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -skip-testing:BoldMetricsSSCExampleUITests/SizeChartFlowUITests/testExplore
```

## Development

```bash
swift test
```

```bash
xcodebuild test -scheme BoldMetricsSSC -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

`swift test` runs on macOS (the UIKit parts are compiled only for iOS). `WebCheckoutWebKitTests` runs only on the iOS Simulator: it writes the web checkout cookies through the real `WKHTTPCookieStore` and reads them back in a page, decoding them the way `purchase.js` does. `Tests/BoldMetricsSSCTests/Fixtures/` holds recorded bridge message sequences (`bridge.*.json`) and product objects (`product.*.json`) from the embed page; refresh them when the page's bridge recordings change.

## Troubleshooting

- **Inspect the page:** set `debug: true`, then in Safari on the Mac open **Develop › Simulator › …** (enable the Develop menu in Safari settings). iOS 16.4+.
- **Blank sheet or `.loadFailed` on localhost:** the dev server is not running, or your app has no ATS exception for local networking.
- **`.embed(code: "no_size_chart")`:** the client config has no chart for that `product_id`; check `sizechart` on the product.
- **`.timeout`:** no `bmi_ssc_loaded` within 10 s (slow network, or the page failed before loading).
- **Recommended size isn't selected in my picker:** match on `sizeId` (or the variant ID from `onSelectedItem`), not on `size`.

## License

MIT, see [LICENSE](LICENSE).
