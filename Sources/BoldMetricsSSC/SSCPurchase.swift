import Foundation

/// An order placed in the app, passed to `SSC.trackPurchase(_:)` after a native checkout succeeds.
///
/// Same fields the web purchase script takes in `bmiWriteTransaction(data)`, in Swift naming.
/// Optional fields that are nil are left out of the request.
public struct SSCOrder: Equatable, Sendable {
    /// Your order ID (`transaction_id`). Required.
    public var transactionId: String
    /// The items bought (`purchases`). At least one.
    public var purchases: [SSCPurchase]
    public var shippingPrice: Double?
    /// ISO 4217 code, e.g. `"USD"`.
    public var currency: String?
    public var totalPrice: Double?
    /// Shipping postal code.
    public var zip: String?
    /// Shipping city.
    public var city: String?
    /// Shipping country, e.g. `"US"`.
    public var countryCode: String?

    public init(
        transactionId: String,
        purchases: [SSCPurchase],
        shippingPrice: Double? = nil,
        currency: String? = nil,
        totalPrice: Double? = nil,
        zip: String? = nil,
        city: String? = nil,
        countryCode: String? = nil
    ) {
        self.transactionId = transactionId
        self.purchases = purchases
        self.shippingPrice = shippingPrice
        self.currency = currency
        self.totalPrice = totalPrice
        self.zip = zip
        self.city = city
        self.countryCode = countryCode
    }
}

/// One line of an `SSCOrder`.
public struct SSCPurchase: Equatable, Sendable {
    /// The product ID, as passed to the size chart in `SSCProduct.id` (`product_id`). This is how
    /// the item is matched to its recommendation.
    public var productId: String
    public var category: String
    /// The size bought, e.g. `"M"`.
    public var size: String
    public var productName: String?
    public var variantId: String?
    public var variantSku: String?
    public var quantity: Int?
    public var msrp: Double?
    /// Unit price paid.
    public var salePrice: Double?

    public init(
        productId: String,
        category: String,
        size: String,
        productName: String? = nil,
        variantId: String? = nil,
        variantSku: String? = nil,
        quantity: Int? = nil,
        msrp: Double? = nil,
        salePrice: Double? = nil
    ) {
        self.productId = productId
        self.category = category
        self.size = size
        self.productName = productName
        self.variantId = variantId
        self.variantSku = variantSku
        self.quantity = quantity
        self.msrp = msrp
        self.salePrice = salePrice
    }
}

/// Why `trackPurchase` didn't report an order. It never throws; this arrives in the completion.
public enum SSCPurchaseError: Error, Equatable, Sendable {
    /// No config: call `SSC.configure(_:)` first, or pass one. Also when `client` is empty.
    case notConfigured
    /// The order can't be reported: empty `transactionId` or no `purchases`.
    case invalidOrder(String)
    /// The request failed twice (first attempt and one retry), e.g. offline.
    case network(String)
    /// The endpoint answered with a non-2xx status. Not retried.
    case http(statusCode: Int, body: String)
}

/// The attribution values the SDK adds to an order: the shopper ID and the recommendation IDs it
/// holds, plus the platform and SDK version. `SSC.trackPurchase` adds exactly these; use
/// `SSC.purchaseAttribution()` to attach them to an order you report from your own servers instead.
public struct SSCPurchaseAttribution: Equatable, Sendable {
    /// The shopper ID: the bare, lower-case UUID the SDK sends to the size chart as `anon_id`.
    public let userId: String
    /// Product ID → recommendation ID, every one the SDK has stored (see `SSCRecIDs`).
    public let recIds: [String: String]
    /// `"ios"`.
    public let platform: String
    /// The SDK version, e.g. `"0.1.0"`.
    public let sdkVersion: String

    public init(userId: String, recIds: [String: String], platform: String, sdkVersion: String) {
        self.userId = userId
        self.recIds = recIds
        self.platform = platform
        self.sdkVersion = sdkVersion
    }

    /// The four fields with the keys and shapes `trackPurchase` sends:
    /// `user_id`, `rec_ids` (`{ "<product id>": { "rec_id": "<recId>" } }`, `{}` when none),
    /// `platform` and `sdk_version`. Ready for `JSONSerialization`.
    public var jsonObject: [String: Any] {
        [
            "user_id": userId,
            "rec_ids": SSCRecIDs.entries(recIds),
            "platform": platform,
            "sdk_version": sdkVersion,
        ]
    }

    /// `jsonObject` as a JSON string (keys sorted, `/` not escaped), e.g.
    /// `{"platform":"ios","rec_ids":{"Mens Nano Vest":{"rec_id":"…"}},"sdk_version":"0.1.0","user_id":"…"}`.
    public var jsonString: String {
        SSCWebCheckout.json(jsonObject)
    }
}

extension SSCEnvironment {
    /// Purchase endpoints, one per environment. Kept here only.
    static let productionPurchaseURL = URL(string: "https://web-api.boldmetrics.io/purchase")!
    static let stagingPurchaseURL = URL(string: "https://web-api-staging.boldmetrics.io/purchase")!

    /// Where `trackPurchase` posts orders: production for `.production`, staging for `.staging`.
    /// A `.custom` embed page is a development setup, so its orders go to staging; set
    /// `SSCConfig.purchaseURL` to post somewhere else.
    public var purchaseURL: URL {
        switch self {
        case .production: return Self.productionPurchaseURL
        case .staging, .custom: return Self.stagingPurchaseURL
        }
    }
}

/// Purchase reporting (`SSC.trackPurchase`).
///
/// Posts the payload the web purchase script posts, with the shopper ID and stored recommendation
/// IDs added, plus `platform` and `sdk_version`.
enum SSCPurchaseTracker {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let platform = "ios"
    static let timeout: TimeInterval = 15

    static let urlSessionTransport: Transport = { request in
        try await URLSession.shared.data(for: request)
    }

    /// The attribution values for `config` (nil: no host shopper ID, so the stored one).
    static func attribution(config: SSCConfig?, defaults: UserDefaults = .standard) -> SSCPurchaseAttribution {
        SSCPurchaseAttribution(
            userId: SSCAnonID.resolve(hostId: config?.anonId, defaults: defaults),
            recIds: SSCRecIDs.all(defaults: defaults),
            platform: platform,
            sdkVersion: SSC.sdkVersion
        )
    }

    /// The request body: snake_case keys, nil fields left out. `user_id`, `rec_ids`, `platform` and
    /// `sdk_version` come from `attribution(config:)`, the same values `SSC.purchaseAttribution()` returns.
    static func payload(order: SSCOrder, config: SSCConfig, defaults: UserDefaults = .standard) -> [String: Any] {
        var body: [String: Any] = [
            "client_id": config.client,
            "transaction_id": order.transactionId,
            "is_shopify": false,
            "purchases": order.purchases.map(payload(purchase:)),
        ]
        body.merge(attribution(config: config, defaults: defaults).jsonObject) { _, new in new }
        body["shipping_price"] = number(order.shippingPrice)
        body["currency"] = order.currency
        body["total_price"] = number(order.totalPrice)
        body["zip"] = order.zip
        body["city"] = order.city
        body["country_code"] = order.countryCode
        return body
    }

    static func payload(purchase: SSCPurchase) -> [String: Any] {
        var item: [String: Any] = [
            "product_id": purchase.productId,
            "category": purchase.category,
            "size": purchase.size,
        ]
        item["product_name"] = purchase.productName
        item["variant_id"] = purchase.variantId
        item["variant_sku"] = purchase.variantSku
        item["quantity"] = purchase.quantity
        item["msrp"] = number(purchase.msrp)
        item["sale_price"] = number(purchase.salePrice)
        return item
    }

    /// An amount as JSON writes it best: `JSONSerialization` on iOS can write a `Double` with 17
    /// significant digits (`4.99` as `4.9900000000000002`), so a finite value goes through the
    /// `Decimal` of its shortest round-trip description, which is written as is (`4.99`, `129`).
    /// NaN and infinity are kept as `Double` so the order is rejected as invalid.
    static func number(_ value: Double?) -> Any? {
        guard let value else { return nil }
        guard value.isFinite, let decimal = Decimal(string: "\(value)", locale: Locale(identifier: "en_US_POSIX"))
        else { return value }
        return decimal
    }

    static func validate(_ order: SSCOrder) -> SSCPurchaseError? {
        if order.transactionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .invalidOrder("transactionId is empty")
        }
        if order.purchases.isEmpty { return .invalidOrder("purchases is empty") }
        return nil
    }

    static func request(order: SSCOrder, config: SSCConfig, defaults: UserDefaults) -> URLRequest? {
        let body = payload(order: order, config: config, defaults: defaults)
        // JSONSerialization raises an Objective-C exception (a crash) on NaN or infinity
        // instead of throwing, so check first.
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        var request = URLRequest(url: config.purchaseURL ?? config.environment.purchaseURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return request
    }

    /// Validates, posts, retries once on a network failure. Never throws.
    static func send(
        _ order: SSCOrder,
        config: SSCConfig?,
        defaults: UserDefaults = .standard,
        transport: Transport = urlSessionTransport,
        retryDelay: TimeInterval = 1
    ) async -> Result<Void, SSCPurchaseError> {
        guard let config, !config.client.isEmpty else { return .failure(.notConfigured) }
        if let invalid = validate(order) {
            log(config, "trackPurchase: \(invalid)")
            return .failure(invalid)
        }
        guard let request = request(order: order, config: config, defaults: defaults) else {
            // Only non-finite numbers (NaN, infinity) can't be encoded.
            return .failure(.invalidOrder("order has a value that can't be encoded as JSON"))
        }
        if config.debug, let body = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }) {
            log(config, "trackPurchase POST \(request.url!.absoluteString) \(body)")
        }

        var lastError = ""
        for attempt in 0..<2 {
            if attempt > 0, retryDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
            do {
                let (data, response) = try await transport(request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let text = String(data: data, encoding: .utf8) ?? ""
                log(config, "trackPurchase: HTTP \(status) \(text)")
                return (200..<300).contains(status) ? .success(()) : .failure(.http(statusCode: status, body: text))
            } catch {
                lastError = (error as? URLError).map { "\($0.code.rawValue) \($0.localizedDescription)" }
                    ?? error.localizedDescription
                log(config, "trackPurchase: attempt \(attempt + 1) failed: \(lastError)")
                if (error as? URLError)?.code == .cancelled { break }
            }
        }
        return .failure(.network(lastError))
    }

    private static func log(_ config: SSCConfig, _ message: String) {
        if config.debug { NSLog("BoldMetricsSSC: \(message)") }
    }
}

public extension SSC {
    /// Reports an order placed in a native checkout, for purchase attribution.
    ///
    /// Call it once per order, after the order succeeds. The SDK adds your client name, the
    /// shopper ID and the recommendation IDs it stored for each product, and posts the order to
    /// the purchase endpoint of the config's environment in the background. It never throws or
    /// blocks; a network failure is retried once, and nothing is queued for later.
    ///
    /// Don't call it for an order your in-app web checkout already reports through the web
    /// purchase script (`webCheckoutDomains`): report each order from one side only.
    ///
    /// - Parameters:
    ///   - order: the order.
    ///   - config: the config to use; nil uses the one set with `SSC.configure(_:)`.
    ///   - completion: called on the main queue with the result.
    static func trackPurchase(
        _ order: SSCOrder,
        config: SSCConfig? = nil,
        completion: (@Sendable (Result<Void, SSCPurchaseError>) -> Void)? = nil
    ) {
        let resolved = config ?? SSC.config
        Task.detached(priority: .utility) {
            let result = await SSCPurchaseTracker.send(order, config: resolved)
            guard let completion else { return }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// The attribution values `trackPurchase` adds to an order, for an order you report from your
    /// own servers (a server-side purchase feed) instead of with `trackPurchase`: attach them to the
    /// order when it's placed and pass them through your feed. Use one or the other for an order,
    /// never both.
    ///
    /// Synchronous and never throws; works whether or not the size chart was ever opened. Uses
    /// `config`, else the global config, for your own shopper ID (`anonId`); with neither it
    /// returns the SDK's stored shopper ID.
    static func purchaseAttribution(config: SSCConfig? = nil) -> SSCPurchaseAttribution {
        SSCPurchaseTracker.attribution(config: config ?? SSC.config)
    }

    /// `async` form of `trackPurchase(_:config:completion:)`. Returns the result instead of throwing.
    @discardableResult
    static func trackPurchase(_ order: SSCOrder, config: SSCConfig? = nil) async -> Result<Void, SSCPurchaseError> {
        await SSCPurchaseTracker.send(order, config: config ?? SSC.config)
    }
}
