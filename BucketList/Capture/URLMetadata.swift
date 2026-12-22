import Foundation
import Darwin

// MARK: - Source type

// Where a shared/pasted URL came from. Drives copy and the rule-based fallback's
// category/tag choice (e.g. a YouTube link → a leisure/video subject).
enum SourceType: String, Sendable {
    case googleMaps, instagram, tiktok, x, youtube, web, unknown

    static func detect(from url: URL?) -> SourceType {
        guard let url, let host = url.host?.lowercased() else { return .unknown }
        let h = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let isGoogleHost = h == "google.com" || h.hasSuffix(".google.com")
        // A Knowledge-Graph id (kgmid) marks a shared place/entity: Google's
        // newer "share.google" place links resolve to a /search URL carrying it
        // (the place name sits in the q= param, which GoogleMapsURL reads).
        let hasKGMID = (URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains { $0.name == "kgmid" }) ?? false
        switch true {
        case h == "maps.google.com",
             isGoogleHost && url.path.contains("/maps"),
             isGoogleHost && hasKGMID,
             h == "goo.gl" && url.path.hasPrefix("/maps"),
             h == "maps.app.goo.gl",
             h == "share.google":
            return .googleMaps
        case h == "instagram.com", h.hasSuffix(".instagram.com"):
            return .instagram
        case h == "tiktok.com", h.hasSuffix(".tiktok.com"), h == "vm.tiktok.com":
            return .tiktok
        case h == "x.com", h.hasSuffix(".x.com"), h == "t.co", h == "twitter.com", h.hasSuffix(".twitter.com"):
            return .x
        case h == "youtube.com", h.hasSuffix(".youtube.com"), h == "youtu.be":
            return .youtube
        default:
            return .web
        }
    }
}

// MARK: - URL safety (best-effort SSRF guard)

// Keeps fetching to public http(s) endpoints. This is a best-effort check on
// the literal host — it intentionally does not do DNS resolution (rebinding is
// out of scope for an on-device convenience fetcher), but it blocks the obvious
// localhost / private-IP / link-local cases the spec calls out.
enum URLSafety {
    static func normalized(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Allow a bare "example.com/…" paste by assuming https.
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate) else { return nil }
        return isSafe(url) ? url : nil
    }

    // "Looks like a real web link" — stricter than `normalized`, used to decide
    // whether to bother fetching. Requires a dotted host so stray words like
    // "hello" (which normalize to https://hello) and free-text notes don't
    // trigger a doomed read or get saved as a broken link. Not a safety check —
    // `isSafe` still gates the actual fetch.
    static func looksLikeWebURL(_ raw: String) -> Bool {
        guard let url = normalized(raw), let host = url.host else { return false }
        return host.contains(".")
    }

    static func isSafe(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard url.user == nil, url.password == nil, var host = url.host?.lowercased(), !host.isEmpty else { return false }
        // Foundation returns bracketed IPv6 hosts. DNS's final root dot must not
        // hide a local hostname or change the interpretation of an IP literal.
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.contains("%") else { return false }
        if ["localhost", "local", "internal"].contains(where: {
            host == $0 || host.hasSuffix("." + $0)
        }) { return false }

        if host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
            let bytes = withUnsafeBytes(of: address) { Array($0) }
            // IPv4-mapped addresses must pass the same IPv4 policy.
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return isPublicIPv4(Array(bytes.suffix(4)))
            }
            // Only global-unicast literals; excludes loopback, unspecified,
            // unique/site/link-local, multicast, and IPv4-compatible addresses.
            return bytes[0] & 0xe0 == 0x20
        }
        var address = in_addr()
        if inet_aton(host, &address) == 1 {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            let octets = parts.compactMap { UInt8($0) }
            // Reject shorthand, integer, hexadecimal and octal spellings rather
            // than letting URLSession interpret them differently from our guard.
            guard parts.count == 4, octets.count == 4,
                  zip(parts, octets).allSatisfy({ String($0.0) == String($0.1) }) else { return false }
            return isPublicIPv4(octets)
        }
        // Invalid numeric-looking hosts must not fall through as DNS names.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        return true
    }

    private static func isPublicIPv4(_ octets: [UInt8]) -> Bool {
        switch (octets[0], octets[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168): return false
        case (172, let b) where (16...31).contains(b): return false
        case (100, let b) where (64...127).contains(b): return false
        case (let a, _) where a >= 224: return false
        default: return true
        }
    }
}

// MARK: - Fetched metadata

// On-device-collected facts about a URL. Only these values (never page bodies)
// are handed to the on-device model.
struct LinkMetadata: Sendable {
    var resolvedURL: URL
    var sourceType: SourceType
    var title: String?
    var description: String?
    var siteName: String?     // og:site_name — often the real business/brand name
    var placeName: String?    // extracted from a Google Maps URL path/query
    var canonical: URL?
    var subject: PageSubject?

    var bestURL: URL { canonical ?? resolvedURL }
}

struct PageSubject: Sendable {
    let name: String
    let tag: String?
    var recipe = false
    static let tags = [
        "Product": "shopping", "ProductGroup": "shopping", "Recipe": "food",
        "Restaurant": "food", "CafeOrCoffeeShop": "food", "Bakery": "food",
        "Hotel": "travel", "LodgingBusiness": "travel", "TouristAttraction": "travel",
        "Event": "leisure", "MusicEvent": "leisure", "ExhibitionEvent": "leisure",
        "Movie": "leisure", "Museum": "leisure"
    ]
}

// Titles that carry no real meaning ("Home", "Google Maps", a bare site name).
// Used to reject junk before it becomes a "ホーム"-style meaningless title.
enum GenericTitle {
    private static let blocked: Set<String> = [
        "google", "google maps", "google マップ", "グーグルマップ", "google search",
        "google検索", "マップ", "maps", "home", "ホーム", "top", "トップ", "トップページ",
        "menu", "メニュー", "index", "トップ ページ", "page", "ページ", "loading", "読み込み中",
        "untitled", "no title", "ログイン", "login", "sign in",
    ]
    static func isGeneric(_ name: String?) -> Bool {
        guard let n = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !n.isEmpty else {
            return true
        }
        return n.count < 2 || blocked.contains(n)
    }
}

// Pulls a place name out of a Google Maps URL — far more reliable than the page
// title, which LinkPresentation often reports as "Google Maps"/"Google Search".
enum GoogleMapsURL {
    static func placeName(from url: URL) -> String? {
        let segments = url.path.split(separator: "/").map(String.init)
        if let i = segments.firstIndex(of: "place"), i + 1 < segments.count {
            let raw = segments[i + 1]
            if !raw.hasPrefix("@"), !raw.hasPrefix("data=") { return decode(raw) }
        }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for key in ["q", "query", "destination"] {
                if let v = items.first(where: { $0.name == key })?.value,
                   !v.isEmpty, !v.contains(",") || !v.allSatisfy({ "0123456789.,- ".contains($0) }) {
                    return decode(v)
                }
            }
        }
        return nil
    }
    private static func decode(_ s: String) -> String {
        (s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Metadata fetcher

// One bounded HTML request owns redirects, timeout and cancellation. There is
// no second metadata provider with an independent, opaque network policy.
enum MetadataFetcher {
    static let requestTimeout: TimeInterval = 6
    static let maxRedirects = 5
    static let maxHTMLBytes = 256 * 1024

    static func fetch(_ url: URL, configuration: URLSessionConfiguration = .ephemeral,
                      timeout: TimeInterval = requestTimeout) async -> LinkMetadata {
        var meta = LinkMetadata(resolvedURL: url, sourceType: SourceType.detect(from: url))
        if meta.sourceType == .googleMaps { meta.placeName = GoogleMapsURL.placeName(from: url) }
        guard URLSafety.isSafe(url), !Task.isCancelled else { return meta }
        if let post = publicPostURL(url) {
            return await socialMetadata(post, configuration: configuration, timeout: timeout)
        }
        let host = url.host?.lowercased() ?? ""
        let short = ["t.co","vm.tiktok.com","vt.tiktok.com","v.tiktok.com"].contains(host)
            || (["tiktok.com","www.tiktok.com"].contains(host) && (url.path.hasPrefix("/t/") || url.path.hasPrefix("/share/video/")))
            || (["instagram.com","www.instagram.com"].contains(host) && url.path.hasPrefix("/share/"))
        if !short && [.instagram, .tiktok, .x].contains(meta.sourceType) { return meta }
        let reader = BoundedHTMLRequest(configuration: configuration, timeout: timeout)
        guard let result = await reader.fetch(short ? stripped(url) : url) else { return meta }
        if let post = publicPostURL(result.url) {
            return await socialMetadata(post, configuration: configuration, timeout: timeout)
        }
        if short { return meta }
        meta.resolvedURL = result.url
        meta.sourceType = SourceType.detect(from: result.url)
        meta.placeName = meta.sourceType == .googleMaps ? GoogleMapsURL.placeName(from: result.url) : nil
        guard let data = result.data else { return meta }
        return withHead(meta, data: data, charset: result.charset)
    }

    static func withHead(_ initial: LinkMetadata, data: Data, charset: String?) -> LinkMetadata {
        var meta = initial
        let page = webPage(data, charset: charset)
        let head = parseHead(page, baseURL: meta.resolvedURL)
        if meta.sourceType == .web {
            meta.subject = pageSubject(page, title: head.title)
        }
        if !GenericTitle.isGeneric(head.title), head.title?.contains("�") == false { meta.title = head.title }
        meta.siteName = head.siteName?.contains("�") == true ? nil : head.siteName
        meta.description = head.description?.contains("�") == true ? nil : head.description
        meta.canonical = head.canonical
        return meta
    }

    private static func socialMetadata(_ post: URL, configuration: URLSessionConfiguration,
                                       timeout: TimeInterval) async -> LinkMetadata {
        let source = SourceType.detect(from: post)
        var meta = LinkMetadata(resolvedURL: post, sourceType: source)
        let reader = BoundedHTMLRequest(configuration: configuration, timeout: min(5, timeout),
                                        kind: source == .tiktok ? .player : .post)
        async let page = reader.fetch(post)
        if let endpoint = oEmbedURL(for: post) {
            let json = BoundedHTMLRequest(configuration: configuration, timeout: min(4, timeout), kind: .json)
            if let data = await json.fetch(endpoint)?.data, let embedded = parseOEmbed(data, for: post) {
                if source != .youtube, !PostContext.clean(embedded.description).isEmpty { return embedded }
                meta = embedded
            }
        }
        if let data = await page?.data {
            let head = parseHead(String(decoding: data, as: UTF8.self), baseURL: post)
            meta.title = meta.title ?? head.title
            meta.description = head.description
        }
        return meta
    }

    // MARK: Public posts

    private static func stripped(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        parts?.query = nil
        parts?.fragment = nil
        return parts?.url ?? url
    }

    // Reconstruct from known path components. Never forward the shared query,
    // fragment, credentials or arbitrary path to an oEmbed endpoint.
    static func publicPostURL(_ url: URL) -> URL? {
        guard URLSafety.isSafe(url), url.port == nil, let host = url.host?.lowercased() else { return nil }
        let path = url.path
        switch host {
        case "youtu.be", "www.youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com":
            let id: String?
            if host.hasSuffix("youtu.be") {
                id = firstMatch(path, #"^/([a-z0-9_-]{11})/?$"#)
            } else if path == "/watch" {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "v" })?.value
            } else {
                id = firstMatch(path, #"^/(?:shorts|embed|live)/([a-z0-9_-]{11})/?$"#)
            }
            guard let id, id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
            return URL(string: "https://www.youtube.com/watch?v=\(id)")
        case "x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com":
            guard let post = firstMatch(path, #"^/((?:[a-z0-9_]{1,15}|i/web)/status/[0-9]{1,22})(?:/|$)"#) else { return nil }
            return URL(string: "https://twitter.com/\(post)")
        case "www.tiktok.com", "tiktok.com", "m.tiktok.com":
            guard let post = firstMatch(path, #"^/(@[a-z0-9_.]{1,32}/(?:video|photo)/[0-9]{1,22})/?$"#) else { return nil }
            return URL(string: "https://www.tiktok.com/\(post)")
        case "instagram.com", "www.instagram.com", "m.instagram.com":
            guard let post = firstMatch(path, #"^/(?:[a-z0-9_.]{1,30}/)?((?:p|reels?|tv)/[a-z0-9_-]{1,32})/?$"#) else { return nil }
            let canonical = post.hasPrefix("reels/") ? "reel/" + post.dropFirst(6) : post
            return URL(string: "https://www.instagram.com/\(canonical)/")
        default: return nil
        }
    }

    static func oEmbedURL(for url: URL) -> URL? {
        guard let post = publicPostURL(url) else { return nil }
        let endpoint: String
        switch SourceType.detect(from: post) {
        case .youtube: endpoint = "https://www.youtube.com/oembed"
        case .x: endpoint = "https://publish.x.com/oembed"
        case .tiktok where post.path.contains("/video/"): endpoint = "https://www.tiktok.com/oembed"
        default: return nil
        }
        var components = URLComponents(string: endpoint)
        components?.queryItems = [URLQueryItem(name: "url", value: post.absoluteString),
                                  URLQueryItem(name: "format", value: "json")]
        return components?.url
    }

    static func parseOEmbed(_ data: Data, for url: URL) -> LinkMetadata? {
        struct Payload: Decodable { let title: String?; let html: String? }
        guard data.count <= 64 * 1024, let post = publicPostURL(url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        let source = SourceType.detect(from: post)
        var result = LinkMetadata(resolvedURL: post, sourceType: source)
        let title = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch source {
        case .youtube: result.title = title
        case .tiktok:
            result.description = title
            if PostContext.clean(title).isEmpty,
               let section = firstMatch(payload.html ?? "", #"<section\b[^>]*>([\s\S]*?)</section>"#) {
                let stripped = section.replacingOccurrences(of: #"<a\b[^>]*>[\s\S]*?</a>"#, with: " ", options: [.regularExpression, .caseInsensitive])
                result.description = decodeEntities(stripped.replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case .x:
            // Ignore author/footer, scripts and widgets. Do not render HTML.
            guard let paragraph = firstMatch(payload.html ?? "", #"<p\b[^>]*>([\s\S]*?)</p>"#) else { return nil }
            let plain = paragraph.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression)
            result.description = decodeEntities(plain).trimmingCharacters(in: .whitespacesAndNewlines)
        default: return nil
        }
        return GenericTitle.isGeneric(result.title ?? result.description) ? nil : result
    }

    // The byte cap can split a multibyte character. Never guess a legacy
    // encoding from the domain, and never feed replacement characters to AI.
    static func webPage(_ data: Data, charset: String?) -> String {
        let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
        let declared = firstMatch(prefix, #"<meta\b[^>]*?\bcharset\s*=\s*["']?([a-zA-Z0-9_-]+)"#)
        let encoding = (charset ?? declared ?? "").lowercased().replacingOccurrences(of: "-", with: "_")
        let codec: String.Encoding
        switch encoding {
        case "windows_31j", "cp932", "shift_jis", "shiftjis", "sjis", "x_sjis": codec = .shiftJIS
        case "euc_jp", "eucjp": codec = .japaneseEUC
        default: return String(decoding: data, as: UTF8.self)
        }
        for count in 0...min(2, data.count) {
            if let page = String(data: data.dropLast(count), encoding: codec) { return page }
        }
        return String(decoding: data, as: UTF8.self)
    }

    // Only consider a single subject of the page itself. Never walk products
    // in recommendations, reviews, breadcrumb lists or another linked page.
    static func pageSubject(_ page: String, title: String?) -> PageSubject? {
        guard let title, !title.isEmpty, page.localizedCaseInsensitiveContains("ld+json") else { return nil }
        let pattern = #"<script\b[^>]*?\stype\s*=\s*["']application/ld\+json["'][^>]*>([\s\S]*?)</script\s*>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        typealias Object = [String: Any]
        var subjects: [String: PageSubject] = [:]
        let html = page as NSString
        let blocks = re.matches(in: page, range: NSRange(location: 0, length: html.length))
        guard blocks.count <= 16 else { return nil }
        for block in blocks {
            let body = html.substring(with: block.range(at: 1))
            guard body.utf8.count <= 96 * 1024,
                  let root = try? JSONSerialization.jsonObject(with: Data(body.utf8)) else { continue }
            let roots = (root as? [Object]) ?? [root as? Object].compactMap { $0 }
            for top in roots {
                for node in [top] + (top["@graph"] as? [Object] ?? []) {
                    let entry = node["mainEntity"] as? Object ?? node
                    let types = entry["@type"] as? [String] ?? [entry["@type"] as? String ?? ""]
                    guard let kind = types.compactMap({ PageSubject.tags[$0] }).first,
                          let raw = entry["name"] as? String else { continue }
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard (2...30).contains(name.count), !GenericTitle.isGeneric(name),
                          !name.contains("�"), !name.contains("<"), !name.contains(">"),
                          title.localizedCaseInsensitiveContains(name) else { continue }
                    subjects[name] = PageSubject(name: name, tag: kind, recipe: types.contains("Recipe"))
                }
            }
        }
        return subjects.count == 1 ? subjects.values.first : nil
    }

    struct HTMLHead { var title: String?; var description: String?; var siteName: String?; var canonical: URL? }

    static func parseHead(_ page: String, baseURL: URL) -> HTMLHead {
        var head = HTMLHead()
        let html = page.range(of: "</head>", options: .caseInsensitive).map { String(page[..<$0.lowerBound]) } ?? page
        head.title = firstMatch(html, #"<title[^>]*>([\s\S]*?)</title>"#)
            .map { decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let og = metaContent(html, property: "og:title") ?? metaContent(html, property: "twitter:title") { head.title = og }
        head.siteName = metaContent(html, property: "og:site_name")
        head.description = metaContent(html, property: "og:description")
            ?? metaContent(html, property: "twitter:description")
            ?? metaContent(html, property: "description")
        // Some TikTok responses contain only an iframe in oEmbed and no OG
        // description. Read just the matching public item's JSON string, never
        // related posts, executable script or the entire page as model input.
        if SourceType.detect(from: baseURL) == .tiktok,
           let url = publicPostURL(baseURL), head.description == nil,
           let marker = page.range(of: #""itemStruct":{"id":"\#(url.lastPathComponent)","desc":"#) {
            let prefix = String(page[marker.upperBound...].prefix(8192))
            if let literal = firstMatch(prefix, #"^("(?:[^"\\]|\\.)*")"#),
               let caption = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)) {
                head.description = caption
            }
        }
        if let canon = firstMatch(html, #"<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']+)["']"#)
            ?? firstMatch(html, #"<link[^>]+href=["']([^"']+)["'][^>]+rel=["']canonical["']"#) {
            if let target = URL(string: decodeEntities(canon), relativeTo: baseURL)?.absoluteURL,
               URLSafety.isSafe(target), target.host == baseURL.host, publicPostURL(baseURL) == nil {
                head.canonical = target
            }
        }
        return head
    }

    private static func metaContent(_ html: String, property: String) -> String? {
        let key = #"(?:property|name)\s*=\s*["']\#(property)["']"#
        for quote in ["\"", "'"] {
            let content = #"\bcontent\s*=\s*\#(quote)([^\#(quote)]*)\#(quote)"#
            if let value = firstMatch(html, "<meta\\s+[^>]*?\(key)[^>]*?\(content)")
                ?? firstMatch(html, "<meta\\s+[^>]*?\(content)[^>]*?\(key)") {
                return decodeEntities(value)
            }
        }
        return nil
    }

    private static func firstMatch(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let v = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    private static func decodeEntities(_ s: String) -> String {
        let decoded = s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        // Instagram metadata may encode Japanese text and emoji as numbers.
        return decoded.replacing(#/&#([xX]?[0-9A-Fa-f]{1,8});/#) { match in
            let digits = match.1
            let hex = digits.first == "x" || digits.first == "X"
            guard let value = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10),
                  let scalar = Unicode.Scalar(value) else { return String(match.0) }
            return String(scalar)
        }.replacingOccurrences(of: "&amp;", with: "&")
    }
}

// Delegate callbacks use a serial URLSession queue. The lock also coordinates
// cancellation/deadline callbacks so every continuation completes exactly once.
private final class BoundedHTMLRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result { let url: URL; let data: Data?; var charset: String? = nil }
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private let timeout: TimeInterval
    private var continuation: CheckedContinuation<Result?, Never>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var deadline: DispatchWorkItem?
    private var finished = false
    private var redirects = 0
    private var responseURL: URL?
    private var charset: String?
    private var data = Data()

    enum Kind { case web, post, player, json }
    private let kind: Kind
    private var limit: Int {
        switch kind {
        case .json: return 64 * 1024
        case .player: return 1024 * 1024
        default: return MetadataFetcher.maxHTMLBytes
        }
    }

    init(configuration: URLSessionConfiguration, timeout: TimeInterval, kind: Kind = .web) {
        self.kind = kind
        self.configuration = configuration.copy() as! URLSessionConfiguration
        self.timeout = timeout
    }

    func fetch(_ url: URL) async -> Result? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                configuration.timeoutIntervalForRequest = timeout
                configuration.timeoutIntervalForResource = timeout
                configuration.httpCookieStorage = nil
                configuration.urlCredentialStorage = nil
                configuration.urlCache = nil
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                var request = URLRequest(url: url, timeoutInterval: timeout)
                request.setValue(kind == .json ? "application/json" : "text/html", forHTTPHeaderField: "Accept")
                if kind == .web { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
                request.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
                let task = session.dataTask(with: request)
                self.task = task
                let deadline = DispatchWorkItem { [weak self] in self?.finish(nil) }
                self.deadline = deadline
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                task.resume()
                lock.unlock()
            }
        } onCancel: {
            self.finish(nil)
        }
    }

    private func finish(_ result: Result?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let result = result ?? responseURL.map { Result(url: $0, data: nil) }
        let continuation = self.continuation
        let session = self.session
        self.continuation = nil
        self.session = nil
        task = nil
        deadline?.cancel()
        deadline = nil
        lock.unlock()
        session?.invalidateAndCancel()
        continuation?.resume(returning: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              let url = http.url, URLSafety.isSafe(url) else {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        lock.withLock { responseURL = url }
        guard (200...299).contains(http.statusCode),
              http.mimeType == nil || (kind == .json ? http.mimeType?.contains("json") == true :
                  ["text/html", "application/xhtml+xml"].contains(http.mimeType?.lowercased() ?? "")) else {
            completionHandler(.cancel)
            finish(Result(url: url, data: nil))
            return
        }
        charset = http.textEncodingName
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        // Retain at most the cap even when the server ignores Range or has no
        // Content-Length. Cancel immediately at the cap or end of the head.
        data.append(chunk.prefix(limit - data.count))
        if data.count == limit || (kind != .json && kind != .player &&
            String(decoding: data, as: UTF8.self).range(of: "</head>", options: .caseInsensitive) != nil) {
            finish(responseURL.map { Result(url: $0, data: data, charset: charset) })
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error == nil ? responseURL.map { Result(url: $0, data: data, charset: charset) } : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= MetadataFetcher.maxRedirects, let url = request.url, URLSafety.isSafe(url) else {
            completionHandler(nil)
            finish(nil)
            return
        }
        if kind != .web {
            // Only follow a canonicalization of this very same public post.
            guard kind != .json, redirects <= 2, url.scheme == "https", url.port == nil,
                  let original = task.originalRequest?.url, let post = MetadataFetcher.publicPostURL(url),
                  post == MetadataFetcher.publicPostURL(original) else {
                completionHandler(nil)
                finish(nil)
                return
            }
            completionHandler(request)
            return
        }
        if let post = MetadataFetcher.publicPostURL(url) {
            completionHandler(nil)
            finish(Result(url: post, data: nil))
            return
        }
        completionHandler(request)
    }
}
