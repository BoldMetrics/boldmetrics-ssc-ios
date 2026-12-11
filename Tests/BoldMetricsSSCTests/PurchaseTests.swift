import XCTest
@testable import BoldMetricsSSC

/// Records requests and answers them from a script of responses (or errors).
private final class StubTransport: @unchecked Sendable {
    enum Reply {
        case status(Int, String)
        case failure(URLError.Code)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    var count: Int { lock.lock(); defer { lock.unlock() }; return requests.count }

    var transport: SSCPurchaseTracker.Transport {
        { [self] request in
            lock.lock()
            requests.append(request)
            let reply = replies.isEmpty ? .status(200, "{\"message\":\"Success\"}") : replies.removeFirst()
            lock.unlock()
            switch reply {
            case .status(let code, let body):
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), response)
            case .failure(let code):
                throw URLError(code)
            }
        }
    }

    func body(_ index: Int = 0) throws -> [String: Any] {
        let data = try XCTUnwrap(requests[index].httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

final class PurchaseTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "PurchaseTests"
    private let shopper = "0F8E6C1A-1B2C-4D3E-8F90-123456789ABC"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func config(_ environment: SSCEnvironment = .staging, anonId: String? = nil, purchaseURL: URL? = nil) -> SSCConfig {
        SSCConfig(client: "bmi", environment: environment, anonId: anonId, purchaseURL: purchaseURL)
    }

    private let fullOrder = SSCOrder(
        transactionId: "order-123456789",
        purchases: [
            SSCPurchase(
                productId: "Mens Nano Vest", category: "BMI MENS > Vests", size: "M",
                productName: "Nano Vest", variantId: "mens-nano-vest-04", variantSku: "SKU-04",
                quantity: 2, msrp: 129, salePrice: 59.95
            ),
        ],
        shippingPrice: 4.99, currency: "USD", totalPrice: 124.89,
        zip: "10001", city: "New York", countryCode: "US"
    )

    private let minimalOrder = SSCOrder(
        transactionId: "order-1",
        purchases: [SSCPurchase(productId: "Kids Test Product", category: "Kids", size: "4T")]
    )

    // MARK: - Payload

    func testPayloadWithEveryField() async throws {
        SSCRecIDs.store("rec-mens", productId: "Mens Nano Vest", defaults: defaults)
        SSCRecIDs.store("rec-womens", productId: "Womens Nano Vest", defaults: defaults)
        let stub = StubTransport([])
        let result = await SSCPurchaseTracker.send(fullOrder, config: config(anonId: shopper), defaults: defaults, transport: stub.transport)
        XCTAssertNoThrow(try result.get())

        let request = stub.requests[0]
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://web-api-staging.boldmetrics.io/purchase")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try stub.body()
        XCTAssertEqual(Set(body.keys), [
            "client_id", "transaction_id", "user_id", "rec_ids", "is_shopify", "platform", "sdk_version",
            "purchases", "shipping_price", "currency", "total_price", "zip", "city", "country_code",
        ])
        XCTAssertEqual(body["client_id"] as? String, "bmi")
        XCTAssertEqual(body["transaction_id"] as? String, "order-123456789")
        // Bare lower-case UUID, as the web purchase script sends it (not "bm=<uuid>").
        XCTAssertEqual(body["user_id"] as? String, shopper.lowercased())
        XCTAssertEqual(body["is_shopify"] as? Bool, false)
        XCTAssertEqual(body["platform"] as? String, "ios")
        XCTAssertEqual(body["sdk_version"] as? String, SSC.sdkVersion)
        XCTAssertEqual(body["shipping_price"] as? Double, 4.99)
        XCTAssertEqual(body["currency"] as? String, "USD")
        XCTAssertEqual(body["total_price"] as? Double, 124.89)
        XCTAssertEqual(body["zip"] as? String, "10001")
        XCTAssertEqual(body["city"] as? String, "New York")
        XCTAssertEqual(body["country_code"] as? String, "US")
        XCTAssertEqual(body["rec_ids"] as? [String: [String: String]], [
            "Mens Nano Vest": ["rec_id": "rec-mens"],
            "Womens Nano Vest": ["rec_id": "rec-womens"],
        ])

        let items = try XCTUnwrap(body["purchases"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(Set(items[0].keys), [
            "product_id", "category", "size", "product_name", "variant_id", "variant_sku", "quantity", "msrp", "sale_price",
        ])
        XCTAssertEqual(items[0]["product_id"] as? String, "Mens Nano Vest")
        XCTAssertEqual(items[0]["category"] as? String, "BMI MENS > Vests")
        XCTAssertEqual(items[0]["size"] as? String, "M")
        XCTAssertEqual(items[0]["product_name"] as? String, "Nano Vest")
        XCTAssertEqual(items[0]["variant_id"] as? String, "mens-nano-vest-04")
        XCTAssertEqual(items[0]["variant_sku"] as? String, "SKU-04")
        XCTAssertEqual(items[0]["quantity"] as? Int, 2)
        XCTAssertEqual(items[0]["msrp"] as? Double, 129)
        XCTAssertEqual(items[0]["sale_price"] as? Double, 59.95)

        // Numbers are written as the shortest decimal (no 59.950000000000003), slashes unescaped.
        let raw = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(raw.contains("\"sale_price\":59.95"), raw)
        XCTAssertTrue(raw.contains("\"total_price\":124.89"), raw)
        XCTAssertTrue(raw.contains("\"msrp\":129,"), raw)
        XCTAssertTrue(raw.contains("\"shipping_price\":4.99,"), raw)
    }

    /// iOS's JSONSerialization writes some doubles with 17 digits (4.99 → 4.9900000000000002).
    func testAmountsAreWrittenShortest() async throws {
        let amounts: [Double] = [4.99, 123.99, 0.1, 19.95, 1234.56, 129, 0, 1e-7]
        for amount in amounts {
            let order = SSCOrder(
                transactionId: "order-1",
                purchases: [SSCPurchase(productId: "p", category: "c", size: "M", msrp: amount, salePrice: amount)],
                shippingPrice: amount, totalPrice: amount
            )
            let stub = StubTransport([])
            _ = await SSCPurchaseTracker.send(order, config: config(), defaults: defaults, transport: stub.transport)
            let raw = String(decoding: try XCTUnwrap(stub.requests.first?.httpBody), as: UTF8.self)
            let body = try stub.body()
            for key in ["shipping_price", "total_price"] {
                XCTAssertEqual((body[key] as? NSNumber)?.doubleValue, amount, "\(key) \(amount): \(raw)")
            }
        }
        let stub = StubTransport([])
        let order = SSCOrder(transactionId: "o", purchases: minimalOrder.purchases, shippingPrice: 4.99, totalPrice: 123.99)
        _ = await SSCPurchaseTracker.send(order, config: config(), defaults: defaults, transport: stub.transport)
        let raw = String(decoding: try XCTUnwrap(stub.requests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(raw.contains("\"shipping_price\":4.99,"), raw)
        XCTAssertTrue(raw.contains("\"total_price\":123.99,"), raw)
        for (amount, text) in [(0.1, "0.1"), (19.95, "19.95"), (1234.56, "1234.56"), (129.0, "129"), (0.0, "0")] {
            let order = SSCOrder(transactionId: "o", purchases: minimalOrder.purchases, shippingPrice: amount)
            let stub = StubTransport([])
            _ = await SSCPurchaseTracker.send(order, config: config(), defaults: defaults, transport: stub.transport)
            let raw = String(decoding: try XCTUnwrap(stub.requests.first?.httpBody), as: UTF8.self)
            XCTAssertTrue(raw.contains("\"shipping_price\":\(text),"), raw)
        }
    }

    func testOptionalFieldsAreOmittedAndRecIdsEmpty() async throws {
        let stub = StubTransport([])
        _ = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport)
        let body = try stub.body()
        XCTAssertEqual(Set(body.keys), [
            "client_id", "transaction_id", "user_id", "rec_ids", "is_shopify", "platform", "sdk_version", "purchases",
        ])
        // No recommendation ever shown: the order is still sent, with an empty object.
        XCTAssertEqual((body["rec_ids"] as? [String: Any])?.count, 0)
        let raw = String(decoding: try XCTUnwrap(stub.requests[0].httpBody), as: UTF8.self)
        XCTAssertTrue(raw.contains("\"rec_ids\":{}"), raw)
        let items = try XCTUnwrap(body["purchases"] as? [[String: Any]])
        XCTAssertEqual(Set(items[0].keys), ["product_id", "category", "size"])
    }

    func testUserIdIsTheStoredShopperIdWithoutHostId() async throws {
        let stub = StubTransport([])
        _ = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport)
        let userId = try XCTUnwrap(try stub.body()["user_id"] as? String)
        XCTAssertEqual(userId, SSCAnonID.stored(defaults: defaults))
        XCTAssertNotNil(UUID(uuidString: userId))
        XCTAssertEqual(userId, userId.lowercased())
        XCTAssertFalse(userId.hasPrefix("bm="))
    }

    func testRecIdsAfterReset() async throws {
        SSCRecIDs.store("rec-mens", productId: "Mens Nano Vest", defaults: defaults)
        defaults.removeObject(forKey: SSCRecIDs.defaultsKey)
        let stub = StubTransport([])
        _ = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport)
        XCTAssertEqual((try stub.body()["rec_ids"] as? [String: Any])?.count, 0)
    }

    // MARK: - Attribution helper

    /// One source of truth: the helper's JSON is exactly the matching part of the trackPurchase body.
    func testAttributionEqualsTrackPurchaseFields() async throws {
        SSCRecIDs.store("rec-mens", productId: "Mens Nano Vest", defaults: defaults)
        SSCRecIDs.store("rec-kids", productId: "Kids Test Product", defaults: defaults)
        let cfg = config(anonId: shopper)
        let stub = StubTransport([])
        _ = await SSCPurchaseTracker.send(fullOrder, config: cfg, defaults: defaults, transport: stub.transport)
        let body = try stub.body()

        let attribution = SSCPurchaseTracker.attribution(config: cfg, defaults: defaults)
        let helper = attribution.jsonObject
        XCTAssertEqual(Set(helper.keys), ["user_id", "rec_ids", "platform", "sdk_version"])
        let subset = body.filter { helper.keys.contains($0.key) }
        XCTAssertEqual(NSDictionary(dictionary: subset), NSDictionary(dictionary: helper))
        // The string form parses back to the same object.
        let parsed = try JSONSerialization.jsonObject(with: Data(attribution.jsonString.utf8)) as? [String: Any]
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(parsed)), NSDictionary(dictionary: subset))
    }

    func testAttributionValues() {
        SSCRecIDs.store("rec-mens", productId: "Mens Nano Vest", defaults: defaults)
        let attribution = SSCPurchaseTracker.attribution(config: config(anonId: shopper), defaults: defaults)
        XCTAssertEqual(attribution, SSCPurchaseAttribution(
            userId: shopper.lowercased(), recIds: ["Mens Nano Vest": "rec-mens"], platform: "ios", sdkVersion: SSC.sdkVersion
        ))
        XCTAssertEqual(
            attribution.jsonString,
            "{\"platform\":\"ios\",\"rec_ids\":{\"Mens Nano Vest\":{\"rec_id\":\"rec-mens\"}},\"sdk_version\":\"\(SSC.sdkVersion)\",\"user_id\":\"\(shopper.lowercased())\"}"
        )
    }

    /// No config at all and no recommendation yet: still the stored shopper ID and an empty map.
    func testAttributionWithoutConfigOrRecommendations() {
        let attribution = SSCPurchaseTracker.attribution(config: nil, defaults: defaults)
        XCTAssertEqual(attribution.userId, SSCAnonID.stored(defaults: defaults))
        XCTAssertNotNil(UUID(uuidString: attribution.userId))
        XCTAssertEqual(attribution.userId, attribution.userId.lowercased())
        XCTAssertEqual(attribution.recIds, [:])
        XCTAssertTrue(attribution.jsonString.contains("\"rec_ids\":{}"), attribution.jsonString)
    }

    func testPublicHelperNeverNeedsConfig() {
        let attribution = SSC.purchaseAttribution(config: SSCConfig(client: "bmi", anonId: shopper))
        XCTAssertEqual(attribution.userId, shopper.lowercased())
        XCTAssertEqual(attribution.platform, "ios")
        XCTAssertEqual(attribution.sdkVersion, SSC.sdkVersion)
        let fallback = SSC.purchaseAttribution()
        XCTAssertNotNil(UUID(uuidString: fallback.userId))
    }

    // MARK: - Endpoint

    func testEndpointPerEnvironment() {
        XCTAssertEqual(SSCEnvironment.production.purchaseURL.absoluteString, "https://web-api.boldmetrics.io/purchase")
        XCTAssertEqual(SSCEnvironment.staging.purchaseURL.absoluteString, "https://web-api-staging.boldmetrics.io/purchase")
        let local = SSCEnvironment.custom(URL(string: "http://localhost:1337/embed/index.html")!)
        XCTAssertEqual(local.purchaseURL.absoluteString, "https://web-api-staging.boldmetrics.io/purchase")
    }

    func testPurchaseURLOverride() async {
        let stub = StubTransport([])
        let override = URL(string: "http://localhost:3000/purchase")!
        _ = await SSCPurchaseTracker.send(minimalOrder, config: config(.production, purchaseURL: override), defaults: defaults, transport: stub.transport)
        XCTAssertEqual(stub.requests.first?.url, override)
    }

    func testProductionPostsToProduction() async {
        let stub = StubTransport([])
        _ = await SSCPurchaseTracker.send(minimalOrder, config: config(.production), defaults: defaults, transport: stub.transport)
        XCTAssertEqual(stub.requests.first?.url?.host, "web-api.boldmetrics.io")
    }

    // MARK: - Retry and failures

    func testOneRetryOnNetworkFailureThenSuccess() async {
        let stub = StubTransport([.failure(.networkConnectionLost), .status(200, "{}")])
        let result = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport, retryDelay: 0)
        XCTAssertNoThrow(try result.get())
        XCTAssertEqual(stub.count, 2)
        XCTAssertEqual(stub.requests[0].httpBody, stub.requests[1].httpBody, "the retry sends the same order")
    }

    func testOnlyOneRetry() async {
        let stub = StubTransport([.failure(.notConnectedToInternet), .failure(.notConnectedToInternet), .status(200, "{}")])
        let result = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport, retryDelay: 0)
        XCTAssertEqual(stub.count, 2)
        guard case .failure(.network(let message)) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(message.contains("\(URLError.Code.notConnectedToInternet.rawValue)"), message)
    }

    func testHTTPErrorIsNotRetried() async {
        let stub = StubTransport([.status(400, "{\"message\":\"ERR\"}"), .status(200, "{}")])
        let result = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport, retryDelay: 0)
        XCTAssertEqual(stub.count, 1)
        XCTAssertEqual(result.failure, .http(statusCode: 400, body: "{\"message\":\"ERR\"}"))
    }

    func testCancelledIsNotRetried() async {
        let stub = StubTransport([.failure(.cancelled), .status(200, "{}")])
        let result = await SSCPurchaseTracker.send(minimalOrder, config: config(), defaults: defaults, transport: stub.transport, retryDelay: 0)
        XCTAssertEqual(stub.count, 1)
        guard case .failure(.network) = result else { return XCTFail("\(result)") }
    }

    func testInvalidOrdersAreNotSent() async {
        let stub = StubTransport([])
        let noId = SSCOrder(transactionId: "  ", purchases: minimalOrder.purchases)
        let noItems = SSCOrder(transactionId: "order-1", purchases: [])
        let nan = SSCOrder(transactionId: "order-1", purchases: minimalOrder.purchases, totalPrice: .nan)
        for order in [noId, noItems, nan] {
            let result = await SSCPurchaseTracker.send(order, config: config(), defaults: defaults, transport: stub.transport)
            guard case .failure(.invalidOrder) = result else { return XCTFail("\(order): \(result)") }
        }
        XCTAssertEqual(stub.count, 0)
    }

    func testNotConfigured() async {
        let stub = StubTransport([])
        let noConfig = await SSCPurchaseTracker.send(minimalOrder, config: nil, defaults: defaults, transport: stub.transport)
        XCTAssertEqual(noConfig.failure, .notConfigured)
        let noClient = await SSCPurchaseTracker.send(minimalOrder, config: SSCConfig(client: ""), defaults: defaults, transport: stub.transport)
        XCTAssertEqual(noClient.failure, .notConfigured)
        XCTAssertEqual(stub.count, 0)
    }

    /// The public completion API reports on the main queue and never throws.
    func testCompletionOnMainQueue() {
        let done = expectation(description: "completion")
        SSC.trackPurchase(SSCOrder(transactionId: "", purchases: []), config: config()) { result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(result.failure, .invalidOrder("transactionId is empty"))
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
