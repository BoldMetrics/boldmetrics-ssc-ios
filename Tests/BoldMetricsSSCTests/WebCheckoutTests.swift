import XCTest
@testable import BoldMetricsSSC

/// In-memory cookie store keyed like a real one (name, domain, path).
@MainActor
final class FakeCookieStore: SSCCookieStore {
    var cookies: [HTTPCookie] = []
    var sets: [HTTPCookie] = []
    var deletes: [HTTPCookie] = []
    var reads = 0

    func allCookies() async -> [HTTPCookie] { reads += 1; return cookies }

    func setCookie(_ cookie: HTTPCookie) async {
        sets.append(cookie)
        cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
        cookies.append(cookie)
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        deletes.append(cookie)
        cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
    }

    func value(_ name: String, domain: String) -> String? {
        cookies.first { $0.name == name && $0.domain == "." + domain }?.value
    }
}

private func makeEvent(_ type: String, recId: String?) -> SSCEvent {
    var payload: [String: SSCJSON] = ["sizeId": .string("M")]
    if let recId { payload["recId"] = .string(recId) }
    return SSCEvent(SSCMessage(v: 1, type: type, ts: 0, payload: .object(payload)))
}

final class WebCheckoutValueTests: XCTestCase {
    func testDomainNormalisation() {
        let domains = SSCWebCheckout.normalizedDomains([
            "example.com", " .Example.COM ", "secure.example.com", "shop.example.co.uk",
            "https://example.com", "example.com:443", "example.com/checkout", "example.com.", ".",
            "192.168.1.10", "::1", "[::1]", "under_score.com", "", "   ", "-example.com", "localhost",
        ])
        XCTAssertEqual(domains, ["example.com", "secure.example.com", "shop.example.co.uk", "localhost"])
    }

    func testPlainJSONWhenSafe() {
        let json = SSCWebCheckout.json(SSCRecIDs.entries(["Mens Nano Vest": "r1", "123456789": "r2", "a/b, \"c\" = d": "r3"]))
        // Foundation's sorted keys ignore case. Key order doesn't matter to purchase.js.
        XCTAssertEqual(json, #"{"123456789":{"rec_id":"r2"},"a/b, \"c\" = d":{"rec_id":"r3"},"Mens Nano Vest":{"rec_id":"r1"}}"#)
        XCTAssertEqual(SSCWebCheckout.cookieValue(json: json), json)
    }

    /// Reference values computed with the web widget's `encodeBase64URL` in node.
    func testBase64URLForNonASCIIPercentAndSemicolon() {
        XCTAssertEqual(
            SSCWebCheckout.cookieValue(json: #"{"Trail Jogger™":{"rec_id":"r1"}}"#),
            "JTdCJTIyVHJhaWwlMjBKb2dnZXIlRTIlODQlQTIlMjIlM0ElN0IlMjJyZWNfaWQlMjIlM0ElMjJyMSUyMiU3RCU3RA")
        XCTAssertEqual(
            SSCWebCheckout.cookieValue(json: #"{"50%":{"rec_id":"r2"}}"#),
            "JTdCJTIyNTAlMjUlMjIlM0ElN0IlMjJyZWNfaWQlMjIlM0ElMjJyMiUyMiU3RCU3RA")
        let semicolon = SSCWebCheckout.cookieValue(json: #"{"a;b":{"rec_id":"r"}}"#)
        XCTAssertNotNil(semicolon.range(of: "^[A-Za-z0-9_-]{21,}$", options: .regularExpression))
        XCTAssertEqual(SSCWebCheckout.decodeRecIds(semicolon)["a;b"] as? [String: String], ["rec_id": "r"])
    }

    func testEncodeURIComponentMatchesJavaScript() {
        XCTAssertEqual(SSCWebCheckout.encodeURIComponent("{\"a b\":\"™/;%\"}-_.!~*'()"),
                       "%7B%22a%20b%22%3A%22%E2%84%A2%2F%3B%25%22%7D-_.!~*'()")
    }

    func testDecodeExistingValues() {
        XCTAssertEqual(SSCWebCheckout.decodeRecIds(#"{"p1":{"rec_id":"a"}}"#)["p1"] as? [String: String], ["rec_id": "a"])
        let base64URL = "JTdCJTIyVHJhaWwlMjBKb2dnZXIlRTIlODQlQTIlMjIlM0ElN0IlMjJyZWNfaWQlMjIlM0ElMjJyMSUyMiU3RCU3RA"
        XCTAssertEqual(SSCWebCheckout.decodeRecIds(base64URL)["Trail Jogger™"] as? [String: String], ["rec_id": "r1"])
        XCTAssertEqual(SSCWebCheckout.decodeRecIds("%7B%22p1%22%3A%7B%22rec_id%22%3A%22a%22%7D%7D")["p1"] as? [String: String], ["rec_id": "a"])
        XCTAssertTrue(SSCWebCheckout.decodeRecIds("not-json-and-not-base64-encoded-json").isEmpty)
        XCTAssertTrue(SSCWebCheckout.decodeRecIds("[1,2]").isEmpty)
        XCTAssertTrue(SSCWebCheckout.decodeRecIds("").isEmpty)
    }

    func testMergeKeepsOtherProductsAndSDKWins() {
        let existing = #"{"web-only":{"rec_id":"w1","extra":true},"shared":{"rec_id":"old"}}"#
        let merged = SSCWebCheckout.mergedRecIds(existing: existing, stored: ["shared": "new", "app-only": "a1"])
        XCTAssertEqual(SSCWebCheckout.json(merged),
                       #"{"app-only":{"rec_id":"a1"},"shared":{"rec_id":"new"},"web-only":{"extra":true,"rec_id":"w1"}}"#)
        XCTAssertEqual(SSCWebCheckout.json(SSCWebCheckout.mergedRecIds(existing: "garbage", stored: ["p": "r"])),
                       #"{"p":{"rec_id":"r"}}"#)
    }

    func testCookieAttributes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cookie = try XCTUnwrap(SSCWebCheckout.cookie(name: "bm", value: "abc", domain: "example.com", now: now))
        XCTAssertEqual(cookie.name, "bm")
        XCTAssertEqual(cookie.value, "abc")
        XCTAssertEqual(cookie.domain, ".example.com")
        XCTAssertEqual(cookie.path, "/")
        XCTAssertTrue(cookie.isSecure)
        XCTAssertFalse(cookie.isHTTPOnly)
        XCTAssertFalse(cookie.isSessionOnly)
        XCTAssertEqual(cookie.expiresDate, now.addingTimeInterval(360 * 86_400))
        XCTAssertNil(cookie.sameSitePolicy) // no SameSite attribute: WebKit sends it cross-site (None)
    }
}

final class RecIDStorageTests: XCTestCase {
    var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "WebCheckoutTests.\(name)")
        defaults.removePersistentDomain(forName: "WebCheckoutTests.\(name)")
    }

    func testStoreLatestPerProductWins() throws {
        XCTAssertTrue(SSCRecIDs.store("r1", productId: "Mens Nano Vest", defaults: defaults))
        XCTAssertTrue(SSCRecIDs.store("r2", productId: "Kids Test Product", defaults: defaults))
        XCTAssertTrue(SSCRecIDs.store("r3", productId: "Mens Nano Vest", defaults: defaults))
        XCTAssertFalse(SSCRecIDs.store("r3", productId: "Mens Nano Vest", defaults: defaults))
        XCTAssertFalse(SSCRecIDs.store("", productId: "Mens Nano Vest", defaults: defaults))
        XCTAssertEqual(SSCRecIDs.all(defaults: defaults), ["Mens Nano Vest": "r3", "Kids Test Product": "r2"])
        // The stored shape is the web's boldMetricsRecIds.
        XCTAssertEqual(defaults.string(forKey: SSCRecIDs.defaultsKey),
                       #"{"Kids Test Product":{"rec_id":"r2"},"Mens Nano Vest":{"rec_id":"r3"}}"#)
    }

    func testRecordsOnlyRecommendationSelectedSizeAndAddToCart() {
        for type in ["bmi_recommendation_sent", "bmi_selected_size", "bmi_add_to_cart"] {
            SSCRecIDs.record(makeEvent(type, recId: "rec-\(type)"), productId: "p", config: nil, defaults: defaults)
            XCTAssertEqual(SSCRecIDs.all(defaults: defaults)["p"], "rec-\(type)")
        }
        SSCRecIDs.record(makeEvent("bmi_ssc_loaded", recId: "ignored"), productId: "p", config: nil, defaults: defaults)
        SSCRecIDs.record(makeEvent("bmi_selected_size", recId: nil), productId: "p", config: nil, defaults: defaults)
        XCTAssertEqual(SSCRecIDs.all(defaults: defaults), ["p": "rec-bmi_add_to_cart"])
    }

    func testResetForgets() {
        SSCRecIDs.store("r1", productId: "p", defaults: defaults)
        SSCRecIDs.reset(defaults: defaults)
        XCTAssertEqual(SSCRecIDs.all(defaults: defaults), [:])
    }

    func testCorruptStorageReadsEmpty() {
        defaults.set("not json", forKey: SSCRecIDs.defaultsKey)
        XCTAssertEqual(SSCRecIDs.all(defaults: defaults), [:])
        XCTAssertTrue(SSCRecIDs.store("r", productId: "p", defaults: defaults))
        XCTAssertEqual(SSCRecIDs.all(defaults: defaults), ["p": "r"])
    }
}

@MainActor
final class WebCheckoutSyncTests: XCTestCase {
    var defaults: UserDefaults!
    var store: FakeCookieStore!
    var savedProvider: (() -> SSCCookieStore?)!
    let hostId = "3F2B8C1E-7A4D-4E9B-9C55-0D6A1B2C3D4E"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "WebCheckoutSyncTests.\(name)")
        defaults.removePersistentDomain(forName: "WebCheckoutSyncTests.\(name)")
        store = FakeCookieStore()
        savedProvider = SSCWebCheckout.storeProvider
        let fake = store!
        SSCWebCheckout.storeProvider = { fake }
    }

    override func tearDown() async throws {
        await drain()
        SSCWebCheckout.storeProvider = savedProvider
    }

    /// Lets queued refreshes start, then waits for them.
    func drain() async {
        for _ in 0..<20 { await Task.yield() }
        await SSCWebCheckout.pending?.value
    }

    func config(_ domains: [String], anonId: String? = nil) -> SSCConfig {
        SSCConfig(client: "bmi", anonId: anonId, webCheckoutDomains: domains)
    }

    func testWritesBareLowerCaseShopperIdAndRecIds() async {
        SSCRecIDs.store("rec-1", productId: "Mens Nano Vest", defaults: defaults)
        await SSCWebCheckout.sync(config: config(["example.com", "https://bad", "shop.example.org"], anonId: hostId), defaults: defaults)
        for domain in ["example.com", "shop.example.org"] {
            XCTAssertEqual(store.value("bm", domain: domain), hostId.lowercased())
            XCTAssertEqual(store.value("bmRecIds", domain: domain), #"{"Mens Nano Vest":{"rec_id":"rec-1"}}"#)
        }
        XCTAssertEqual(store.sets.count, 4)
    }

    func testGeneratedShopperIdIsTheStoredAnonId() async {
        await SSCWebCheckout.sync(config: config(["example.com"]), defaults: defaults)
        XCTAssertEqual(store.value("bm", domain: "example.com"), SSCAnonID.stored(defaults: defaults))
    }

    func testMergesIntoExistingCookieOnTheDomainOnly() async throws {
        store.cookies = [
            try XCTUnwrap(SSCWebCheckout.cookie(name: "bmRecIds", value: #"{"web":{"rec_id":"w"},"p":{"rec_id":"old"}}"#, domain: "example.com")),
            try XCTUnwrap(SSCWebCheckout.cookie(name: "bmRecIds", value: #"{"elsewhere":{"rec_id":"x"}}"#, domain: "other.com")),
        ]
        SSCRecIDs.store("new", productId: "p", defaults: defaults)
        await SSCWebCheckout.sync(config: config(["example.com"]), defaults: defaults)
        XCTAssertEqual(store.value("bmRecIds", domain: "example.com"), #"{"p":{"rec_id":"new"},"web":{"rec_id":"w"}}"#)
        XCTAssertEqual(store.value("bmRecIds", domain: "other.com"), #"{"elsewhere":{"rec_id":"x"}}"#)
    }

    func testNoRecIdsCookieWhenNothingStored() async {
        await SSCWebCheckout.sync(config: config(["example.com"]), defaults: defaults)
        XCTAssertNotNil(store.value("bm", domain: "example.com"))
        XCTAssertNil(store.value("bmRecIds", domain: "example.com"))
    }

    func testOffWhenNoDomains() async {
        SSCRecIDs.store("r", productId: "p", defaults: defaults)
        SSCWebCheckout.refresh(config: config([]), defaults: defaults)
        await SSCWebCheckout.sync(config: config(["", "http://x.com"]), defaults: defaults)
        await drain()
        XCTAssertTrue(store.sets.isEmpty)
        XCTAssertEqual(store.reads, 0)
    }

    // MARK: Refresh triggers

    func testConfigureRefreshes() async {
        SSC.configure(config(["configure.example.com"], anonId: hostId))
        await drain()
        XCTAssertEqual(store.value("bm", domain: "configure.example.com"), hostId.lowercased())

        // A changed config applies on the next configure.
        SSC.configure(config(["changed.example.com"], anonId: hostId))
        await drain()
        XCTAssertEqual(store.value("bm", domain: "changed.example.com"), hostId.lowercased())
        SSC.configure(SSCConfig(client: "bmi"))
        await drain()
    }

    func testStoredRecIdRefreshesWithTheSheetsConfig() async {
        let sheetConfig = config(["sheet.example.com"])
        SSCRecIDs.record(makeEvent("bmi_recommendation_sent", recId: "rec-9"), productId: "123456789", config: sheetConfig, defaults: defaults)
        await drain()
        XCTAssertEqual(store.value("bmRecIds", domain: "sheet.example.com"), #"{"123456789":{"rec_id":"rec-9"}}"#)

        // The same ID again stores nothing and writes nothing.
        let writes = store.sets.count
        SSCRecIDs.record(makeEvent("bmi_selected_size", recId: "rec-9"), productId: "123456789", config: sheetConfig, defaults: defaults)
        await drain()
        XCTAssertEqual(store.sets.count, writes)
    }

    func testResetsExpireTheCookies() async {
        SSC.configure(config(["reset.example.com"]))
        await drain()
        SSCRecIDs.record(makeEvent("bmi_add_to_cart", recId: "r"), productId: "p", config: SSC.config)
        await drain()
        XCTAssertNotNil(store.value("bmRecIds", domain: "reset.example.com"))

        SSCRecIDs.reset()
        await drain()
        XCTAssertNil(store.value("bmRecIds", domain: "reset.example.com"))
        XCTAssertNotNil(store.value("bm", domain: "reset.example.com"))

        let before = SSCAnonID.stored()
        SSCAnonID.reset()
        await drain()
        XCTAssertNil(store.value("bm", domain: "reset.example.com"))
        SSC.configure(SSC.config!)
        await drain()
        XCTAssertNotEqual(store.value("bm", domain: "reset.example.com"), before)
        XCTAssertEqual(store.value("bm", domain: "reset.example.com"), SSCAnonID.stored())
        SSC.configure(SSCConfig(client: "bmi"))
        await drain()
    }
}
