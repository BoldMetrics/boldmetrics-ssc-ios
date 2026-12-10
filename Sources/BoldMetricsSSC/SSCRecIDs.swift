import Foundation

/// Recommendation IDs per product, kept for purchase attribution.
///
/// Stored in `UserDefaults` as one JSON object with the shape of the web widget's
/// `boldMetricsRecIds`: `{ "<product id>": { "rec_id": "<recId>" } }`. The SDK updates it on every
/// `bmi_recommendation_sent`, `bmi_selected_size` and `bmi_add_to_cart` that carries a `recId`,
/// keyed by the product the sheet shows. The latest ID per product wins.
public enum SSCRecIDs {
    public static let defaultsKey = "com.boldmetrics.ssc.recIds"

    /// Stored recommendation IDs, product ID → rec ID.
    public static func all(defaults: UserDefaults = .standard) -> [String: String] {
        guard let json = defaults.string(forKey: defaultsKey),
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var result: [String: String] = [:]
        for (productId, entry) in object {
            if let recId = (entry as? [String: Any])?["rec_id"] as? String, !recId.isEmpty {
                result[productId] = recId
            }
        }
        return result
    }

    /// Forgets the stored IDs (for a "reset" in the host's privacy settings). When
    /// `webCheckoutDomains` is set in the global config, also removes the SDK's `bmRecIds`
    /// cookie from those domains.
    public static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
        SSCWebCheckout.expire(cookie: SSCWebCheckout.recIdsCookieName, config: SSC.config)
    }

    /// Stores `recId` for `productId`. Returns false when there is nothing to store.
    @discardableResult
    static func store(_ recId: String, productId: String, defaults: UserDefaults = .standard) -> Bool {
        guard !recId.isEmpty, !productId.isEmpty else { return false }
        var map = all(defaults: defaults)
        guard map[productId] != recId else { return false }
        map[productId] = recId
        defaults.set(SSCWebCheckout.json(entries(map)), forKey: defaultsKey)
        return true
    }

    /// Stores the `recId` a recommendation, selected-size or add-to-cart event carries, then
    /// refreshes the web checkout cookies for `config`. Called by the sheet for every event.
    static func record(
        _ event: SSCEvent,
        productId: String,
        config: SSCConfig?,
        defaults: UserDefaults = .standard
    ) {
        let recId: String?
        switch event {
        case .recommendation(let e), .selectedSize(let e), .addToCart(let e): recId = e.recId
        default: recId = nil
        }
        guard let recId, store(recId, productId: productId, defaults: defaults) else { return }
        SSCWebCheckout.refresh(config: config, defaults: defaults)
    }

    /// `[productId: recId]` as the `{ "<id>": { "rec_id": "<recId>" } }` object.
    static func entries(_ map: [String: String]) -> [String: Any] {
        map.mapValues { ["rec_id": $0] }
    }
}
