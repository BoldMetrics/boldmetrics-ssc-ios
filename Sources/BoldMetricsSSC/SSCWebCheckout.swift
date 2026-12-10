import Foundation
#if canImport(WebKit)
import WebKit
#endif

/// The cookie store the web checkout sync writes to. `WKHTTPCookieStore` in the app; a fake in tests.
@MainActor
protocol SSCCookieStore: AnyObject {
    func allCookies() async -> [HTTPCookie]
    func setCookie(_ cookie: HTTPCookie) async
    func deleteCookie(_ cookie: HTTPCookie) async
}

#if canImport(WebKit)
extension WKHTTPCookieStore: SSCCookieStore {}
#endif

/// Web checkout attribution (`SSCConfig.webCheckoutDomains`).
///
/// Writes the cookies the web widget writes, `bm` (the shopper UUID) and `bmRecIds` (the
/// recommendation-ID map), on the client's checkout domains in the app's default
/// `WKWebsiteDataStore`. The client's existing web purchase script (`purchase.js` or the Shopify
/// pixel) on a checkout page shown in a `WKWebView` then reports the order as it does on the web.
enum SSCWebCheckout {
    static let shopperCookieName = "bm"
    static let recIdsCookieName = "bmRecIds"
    /// 360 days, like the web widget's cookies.
    static let lifetime: TimeInterval = 360 * 86_400

    // MARK: - Domains

    private static let hostPattern = try! NSRegularExpression(
        pattern: "^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*$"
    )

    /// Bare hosts from `webCheckoutDomains`: trimmed, lower-cased, one leading `.` removed,
    /// duplicates dropped. URLs, ports, paths, IP addresses and empty entries are ignored
    /// (logged when `debug` is on).
    static func normalizedDomains(_ entries: [String], debug: Bool = false) -> [String] {
        var result: [String] = []
        for entry in entries {
            var host = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if host.hasPrefix(".") { host.removeFirst() }
            let range = NSRange(host.startIndex..., in: host)
            let isHost = !host.isEmpty && hostPattern.firstMatch(in: host, range: range) != nil
            let isIPv4 = host.allSatisfy { $0 == "." || $0.isASCII && $0.isNumber }
            guard isHost, !isIPv4 else {
                if debug { NSLog("BoldMetricsSSC: ignoring webCheckoutDomains entry \"\(entry)\": expected a bare host such as \"example.com\"") }
                continue
            }
            if !result.contains(host) { result.append(host) }
        }
        return result
    }

    // MARK: - Values

    /// JSON as `JSON.stringify` writes it for these values (no `\/` escaping), keys sorted.
    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }

    /// The `bmRecIds` cookie value for a JSON string. Plain JSON (what the web widget writes)
    /// when every character is printable ASCII other than `;` and `%`; otherwise the web
    /// widget's Base64URL form, which `purchase.js` and the Shopify pixel decode.
    ///
    /// `;` ends a cookie value, `purchase.js` URI-decodes cookie values twice (so `%` changes
    /// the value or throws), and non-ASCII isn't allowed in a cookie by RFC 6265.
    static func cookieValue(json: String) -> String {
        let plain = json.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) && $0 != ";" && $0 != "%" }
        return plain ? json : encodeBase64URL(json)
    }

    /// The web widget's `encodeBase64URL`: `btoa(encodeURIComponent(s))`, URL alphabet, no padding.
    static func encodeBase64URL(_ string: String) -> String {
        Data(encodeURIComponent(string).utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// JavaScript's `encodeURIComponent`.
    static func encodeURIComponent(_ string: String) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8)
        var out = ""
        for byte in string.utf8 {
            if unreserved.contains(byte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// Reads an existing `bmRecIds` value the way `purchase.js` does: Base64URL when it matches
    /// `^[A-Za-z0-9_-]+$` and is longer than 20 characters, else plain (or URI-encoded) JSON.
    /// Anything that isn't a JSON object reads as empty.
    static func decodeRecIds(_ value: String) -> [String: Any] {
        var text = value.trimmingCharacters(in: .whitespaces)
        let base64URLChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        if text.count > 20, text.unicodeScalars.allSatisfy({ base64URLChars.contains($0) }) {
            var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            if let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .isoLatin1) {
                text = decoded
            }
        }
        if text.contains("%"), let decoded = text.removingPercentEncoding { text = decoded }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    /// `existing` (the domain's current `bmRecIds`) with the SDK's entries on top.
    static func mergedRecIds(existing: String?, stored: [String: String]) -> [String: Any] {
        var merged = existing.map(decodeRecIds) ?? [:]
        for (productId, entry) in SSCRecIDs.entries(stored) { merged[productId] = entry }
        return merged
    }

    // MARK: - Cookies

    /// A domain cookie (`.domain`) on `/`, `Secure`, expiring in 360 days. Foundation has no
    /// `SameSite=None` value: a cookie without a SameSite policy is sent cross-site by WebKit,
    /// which is what `SameSite=None` asks for.
    static func cookie(name: String, value: String, domain: String, now: Date = Date()) -> HTTPCookie? {
        HTTPCookie(properties: [
            .name: name,
            .value: value,
            .domain: "." + domain,
            .path: "/",
            .secure: "TRUE",
            .expires: now.addingTimeInterval(lifetime),
        ])
    }

    private static func matches(_ cookie: HTTPCookie, name: String, domain: String) -> Bool {
        cookie.name == name && (cookie.domain == "." + domain || cookie.domain == domain) && cookie.path == "/"
    }

    // MARK: - Sync

    @MainActor static var storeProvider: () -> SSCCookieStore? = {
        #if canImport(WebKit)
        return WKWebsiteDataStore.default().httpCookieStore
        #else
        return nil
        #endif
    }

    /// The last queued write. Writes run one after another on the main actor.
    @MainActor private(set) static var pending: Task<Void, Never>?

    @MainActor private static func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = pending
        pending = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// Writes `bm` and `bmRecIds` for `config` in the background. Does nothing when
    /// `webCheckoutDomains` is empty. Never blocks or throws.
    static func refresh(config: SSCConfig?, defaults: UserDefaults = .standard) {
        guard let config, !config.webCheckoutDomains.isEmpty else { return }
        Task { @MainActor in
            enqueue { await sync(config: config, defaults: defaults) }
        }
    }

    /// Removes the SDK's cookie `name` from the configured domains in the background.
    static func expire(cookie name: String, config: SSCConfig?) {
        guard let config, !config.webCheckoutDomains.isEmpty else { return }
        Task { @MainActor in
            enqueue { await remove(cookie: name, config: config) }
        }
    }

    @MainActor
    static func sync(config: SSCConfig, defaults: UserDefaults = .standard, now: Date = Date()) async {
        let domains = normalizedDomains(config.webCheckoutDomains, debug: config.debug)
        guard !domains.isEmpty, let store = storeProvider() else { return }
        let shopperId = SSCAnonID.resolve(hostId: config.anonId, defaults: defaults)
        let stored = SSCRecIDs.all(defaults: defaults)
        let existing = stored.isEmpty ? [] : await store.allCookies()

        for domain in domains {
            if let bm = cookie(name: shopperCookieName, value: shopperId, domain: domain, now: now) {
                await store.setCookie(bm)
            }
            guard !stored.isEmpty else { continue }
            let current = existing.first { matches($0, name: recIdsCookieName, domain: domain) }?.value
            let merged = mergedRecIds(existing: current, stored: stored)
            if let recIds = cookie(name: recIdsCookieName, value: cookieValue(json: json(merged)), domain: domain, now: now) {
                await store.setCookie(recIds)
            }
        }
        if config.debug {
            NSLog("BoldMetricsSSC: web checkout cookies written for \(domains.joined(separator: ", ")) (\(stored.count) rec IDs)")
        }
    }

    @MainActor
    static func remove(cookie name: String, config: SSCConfig) async {
        let domains = normalizedDomains(config.webCheckoutDomains, debug: config.debug)
        guard !domains.isEmpty, let store = storeProvider() else { return }
        for cookie in await store.allCookies() where domains.contains(where: { matches(cookie, name: name, domain: $0) }) {
            await store.deleteCookie(cookie)
        }
    }
}
