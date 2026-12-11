import BoldMetricsSSC
import Foundation

/// One fixture product (`Fixtures/product.<slug>.json`).
struct FixtureProduct: Identifiable, Decodable {
    let locale: String
    let product: SSCProduct
    var id: String { product.id }

    static func loadAll() -> [FixtureProduct] {
        ["mens-nano-vest", "womens-nano-vest", "kids-test-product"].compactMap { slug in
            guard let url = Bundle.main.url(forResource: "product.\(slug)", withExtension: "json"),
                  let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(FixtureProduct.self, from: data)
        }
    }
}

enum EnvironmentChoice: String, CaseIterable, Identifiable {
    case local = "Local (localhost:1337)"
    case staging = "Staging"
    case production = "Production"
    var id: String { rawValue }

    var environment: SSCEnvironment {
        switch self {
        case .local: return .custom(URL(string: "http://localhost:1337/embed/index.html")!)
        case .staging: return .staging
        case .production: return .production
        }
    }
}

/// One cart line: what `trackPurchase` reports when the order is placed.
struct CartItem {
    let product: SSCProduct
    let size: String
}

struct LogEntry: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
}

final class StoreModel: ObservableObject {
    let products = FixtureProduct.loadAll()
    @Published var productIndex = 0 { didSet { selectedSize = nil } }
    @Published var selectedSize: String?
    @Published var recommendedSize: String?
    @Published var cart: [CartItem] = []
    var cartCount: Int { cart.count }
    @Published var log: [LogEntry] = []

    // Debug drawer settings.
    @Published var environment: EnvironmentChoice = .local
    @Published var client = "bmi"
    @Published var locale = "en-US"
    @Published var useBridgeInit = false
    @Published var useUIKit = false

    init() {
        // Launch arguments (used by the UI tests), e.g. `-useUIKit YES -productIndex 2`.
        let args = UserDefaults.standard
        useUIKit = args.bool(forKey: "useUIKit")
        useBridgeInit = args.bool(forKey: "useBridgeInit")
        productIndex = args.integer(forKey: "productIndex")
        if let env = args.string(forKey: "environment"),
           let choice = EnvironmentChoice.allCases.first(where: { "\($0)" == env }) {
            environment = choice
        }
        applyConfig()
    }

    /// The test checkout page runs on https://checkout.example.com/ (see WebCheckoutScreen).
    static let webCheckoutDomains = ["example.com"]

    /// Global config: also (re)writes the web checkout cookies.
    func applyConfig() {
        SSC.configure(config)
    }

    var fixture: FixtureProduct? { products.indices.contains(productIndex) ? products[productIndex] : nil }

    var config: SSCConfig {
        SSCConfig(
            client: client,
            environment: environment.environment,
            locale: locale.isEmpty ? nil : locale,
            productDelivery: useBridgeInit ? .bridge : .userScript,
            debug: true,
            webCheckoutDomains: Self.webCheckoutDomains
        )
    }

    func addLog(_ text: String) {
        log.insert(LogEntry(text: text), at: 0)
        print("[SSC] \(text)")
    }

    /// Callbacks drive the page the way a real integration would.
    var callbacks: SSCCallbacks {
        SSCCallbacks(
            onRecommendation: { [weak self] e in
                self?.recommendedSize = e.sizeId
                self?.select(e.sizeId)
            },
            onSelectSize: { [weak self] e in self?.select(e.sizeId) },
            onAddToCart: { [weak self] e in
                self?.select(e.sizeId)
                self?.addToCart(size: e.sizeId)
            },
            onSelectedItem: { [weak self] item in
                self?.addLog("  ↳ matched variant \(item.variantId ?? "none")")
            },
            onClose: { [weak self] in self?.addLog("onClose") },
            onError: { [weak self] error in self?.addLog("onError \(error)") },
            onEvent: { [weak self] event, message in
                self?.addLog(Self.describe(event, message))
            }
        )
    }

    /// Selects a size only when it is one of the product's variants (matched on `sizeId`).
    func select(_ sizeId: String?) {
        guard let sizeId, fixture?.product.variants.contains(where: { $0.size == sizeId }) == true else { return }
        selectedSize = sizeId
    }

    func addToCart() {
        guard let size = selectedSize else { return }
        addToCart(size: size)
        addLog("Added \(size) from the product page")
    }

    func addToCart(size: String?) {
        guard let product = fixture?.product else { return }
        cart.append(CartItem(product: product, size: size ?? "ONE SIZE"))
    }

    /// Test orders go to the staging purchase endpoint only (Local uses staging too).
    var canPlaceOrder: Bool { !cart.isEmpty && environment != .production }

    /// What a native checkout does after the order succeeds: report it with `trackPurchase`.
    /// The transaction ID is clearly fake so test orders are easy to find and ignore.
    func placeOrder() {
        guard canPlaceOrder else { return }
        let transactionId = "sdk-test-ios-\(Int(Date().timeIntervalSince1970))"
        let lines = Dictionary(grouping: cart) { "\($0.product.id)|\($0.size)" }.values.map { items in
            let item = items[0]
            let variant = item.product.variants.first { $0.size == item.size }
            let variantId = variant?.id ?? "test-variant"
            let msrp = item.product.price ?? 100
            // Every field filled, with obviously fake values where the fixture has none.
            return SSCPurchase(
                productId: item.product.id,
                category: item.product.type ?? "Test category",
                size: item.size,
                productName: item.product.title ?? item.product.id,
                variantId: variantId,
                variantSku: "TEST-SKU-\(variantId)",
                quantity: items.count,
                msrp: msrp,
                salePrice: msrp - 10
            )
        }
        let shipping = 4.99
        let subtotal = lines.reduce(0) { $0 + ($1.salePrice ?? 0) * Double($1.quantity ?? 1) }
        let order = SSCOrder(
            transactionId: transactionId,
            purchases: lines.sorted { $0.productId < $1.productId },
            shippingPrice: shipping,
            currency: "USD",
            totalPrice: ((subtotal + shipping) * 100).rounded() / 100,
            zip: "00000",
            city: "Testville",
            countryCode: "US"
        )
        addLog("trackPurchase \(transactionId) \(SSC.purchaseAttribution(config: config).jsonString)")
        SSC.trackPurchase(order, config: config) { [weak self] result in
            switch result {
            case .success:
                self?.addLog("trackPurchase \(transactionId): reported")
                self?.cart.removeAll()
            case .failure(let error):
                self?.addLog("trackPurchase \(transactionId): failed \(error)")
            }
        }
    }

    static func describe(_ event: SSCEvent, _ message: SSCMessage) -> String {
        var parts = [message.type]
        switch event {
        case .recommendation(let e), .selectedSize(let e), .addToCart(let e):
            parts.append("sizeId=\(e.sizeId ?? "-")")
            if e.size != e.sizeId { parts.append("size=\(e.size ?? "-")") }
            if let rec = e.recId { parts.append("recId=\(rec.prefix(8))…") }
        case .selectedItem(let item):
            parts.append("variant=\(item.variantId ?? "-")")
        case .embedError(let code, _):
            parts.append("code=\(code)")
        case .openURL(let url):
            parts.append(url.absoluteString)
        default:
            break
        }
        return parts.joined(separator: " ")
    }
}
