import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where NetMirror's iPhone check may go. The Plush worker serves the list (`/v1/browser-routes`),
/// so a new NetMirror address needs no new build: the app keeps the last copy it got, and falls
/// back to the built-in one below. Only the iPhone web site and sign-in pages are listed here.
/// Any other netNN.cc address is NetMirror's too (see `NetMirrorDomains`), so a move to a new
/// number is followed without the list or a new build.
struct NetMirrorBrowserRoutes: Codable, Sendable, Equatable {
    /// The iPhone web site's addresses (NetMirror sends iPhones to any of them).
    var webHosts: [String]
    /// Pages of the web site the check may open, exactly.
    var webPaths: [String]
    /// Pages of the web site the check may open, as regular expressions on the path.
    var webPathPatterns: [String]
    /// Sign-in pages: each allows its host and every path under its own.
    var extra: [String]

    static let builtIn = NetMirrorBrowserRoutes(
        webHosts: ["net77.cc", "net11.cc"],
        webPaths: ["", "/", "/home", "/verify2", "/playlist.php", "/login-status"],
        // The address NetMirror saw, as IPv4 (login_192-0-2-1) or IPv6 (login_2001:db8::1).
        webPathPatterns: [#"^/login_[0-9A-Fa-f:.\-]{3,45}$"#],
        extra: ["https://accounts.google.com/", "https://accounts.google.com.pk/accounts/",
                "https://accounts.youtube.com/accounts/", "https://net52.cc/move.php"])

    static let endpoint = URL(string: "https://plush-netmirror-session.plush-abdullah1215x.workers.dev/v1/browser-routes")!
    private static let savedKey = "NetMirrorBrowserRoutes"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: NetMirrorBrowserRoutes = {
        guard let data = UserDefaults.standard.data(forKey: savedKey),
              let saved = try? JSONDecoder().decode(NetMirrorBrowserRoutes.self, from: data), saved.valid else { return builtIn }
        return saved
    }()
    static var current: NetMirrorBrowserRoutes { lock.withLock { stored } }

    /// Takes a list only if every address is a plain host and every page an HTTPS URL; keeps it for later launches.
    @discardableResult static func use(_ routes: NetMirrorBrowserRoutes) -> Bool {
        guard routes.valid else { return false }
        lock.withLock { stored = routes }
        if let data = try? JSONEncoder().encode(routes) { UserDefaults.standard.set(data, forKey: savedKey) }
        return true
    }

    /// Gets the worker's list, giving up after `timeout` seconds (the saved one is used meanwhile).
    static func refresh(timeout: TimeInterval = 4) async -> Bool {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 16 * 1024,
              let routes = try? JSONDecoder().decode(NetMirrorBrowserRoutes.self, from: data) else { return false }
        return use(routes)
    }

    var valid: Bool {
        let hostShape = #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"#
        return !webHosts.isEmpty && webHosts.count <= 16 && webPaths.count <= 64 && webPathPatterns.count <= 16 && extra.count <= 32 &&
            webHosts.allSatisfy { $0.range(of: hostShape, options: .regularExpression) != nil } &&
            webPaths.allSatisfy { $0.isEmpty || ($0.hasPrefix("/") && $0.count <= 128) } &&
            webPathPatterns.allSatisfy { $0.hasPrefix("^") && $0.hasSuffix("$") && $0.count <= 200 && (try? NSRegularExpression(pattern: $0)) != nil } &&
            extra.allSatisfy { URL(string: $0).map { $0.scheme == "https" && $0.host != nil } ?? false }
    }

    func permitsWebPage(_ path: String) -> Bool {
        webPaths.contains(path) || webPathPatterns.contains { path.range(of: $0, options: .regularExpression) != nil }
    }
}

/// NetMirror's own addresses: net followed by a number, .cc (net52.cc, net77.cc, net89.cc…). It moves
/// between them, so any such address is allowed, and the mobile site is wherever NetMirror last
/// sent the check's /mobile/ pages (kept for later launches).
enum NetMirrorDomains {
    static func isNetMirror(_ host: String) -> Bool {
        host.lowercased().range(of: #"^net[0-9]{1,4}\.cc$"#, options: .regularExpression) != nil
    }

    private static let savedKey = "NetMirrorMobileHost"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: String = {
        let saved = UserDefaults.standard.string(forKey: savedKey) ?? ""
        return isNetMirror(saved) ? saved : "net52.cc"
    }()
    /// The mobile site's address.
    static var mobileHost: String { lock.withLock { stored } }

    /// Follows NetMirror to a new mobile address; true if it moved.
    @discardableResult static func moveMobile(to host: String) -> Bool {
        let host = host.lowercased()
        guard isNetMirror(host) else { return false }
        let moved: Bool = lock.withLock {
            guard stored != host else { return false }
            stored = host
            return true
        }
        if moved { UserDefaults.standard.set(host, forKey: savedKey) }
        return moved
    }
}

/// The provider routes iPhone browsers to its web site, while the Android APK stays on mobile.
/// The web site's addresses come from `NetMirrorBrowserRoutes`.
struct NetMirrorBrowserSite: Sendable, Hashable {
    let origin: URL
    static var mobile: NetMirrorBrowserSite { NetMirrorBrowserSite(origin: URL(string: "https://" + NetMirrorDomains.mobileHost)!) }
    /// The first iPhone web address, for the checks.
    static let web = NetMirrorBrowserSite(origin: URL(string: "https://net77.cc")!)
    /// The mobile site and every iPhone web address in the current list.
    static var all: [NetMirrorBrowserSite] {
        [.mobile] + NetMirrorBrowserRoutes.current.webHosts.compactMap { URL(string: "https://" + $0) }
            .map(NetMirrorBrowserSite.init(origin:)).filter { $0 != .mobile }
    }
    var isWeb: Bool { self != .mobile }
    var apiPrefix: String { self == .mobile ? "/mobile" : "" }
    var home: URL { URL(string: origin.absoluteString + apiPrefix + "/home" + (self == .mobile ? "?app=1" : ""))! }
    var playlistPath: String { apiPrefix + "/playlist.php" }
    static func matching(_ url: URL) -> Self? {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return nil }
        if let listed = all.first(where: { $0.origin.host == host }) { return listed }
        // Another NetMirror address: its iPhone web site, moved to a number not listed yet.
        return NetMirrorDomains.isNetMirror(host) ? NetMirrorBrowserSite(origin: URL(string: "https://" + host)!) : nil
    }
}

/// Limits browser navigation without rewriting Cloudflare's scripts or opening Safari.
struct NetMirrorVerificationPolicy: Sendable {
    static var origin: URL { NetMirrorBrowserSite.mobile.origin }
    var handshakeHost: String?
    /// Sign-in pages found by logging what the check was blocked on; nil uses the current list.
    /// They only add pages, never lift the rules below.
    var extra: [URL]? = nil

    func permitsExtra(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return (extra ?? NetMirrorBrowserRoutes.current.extra.compactMap(URL.init(string:))).contains { page in
            page.scheme == "https" && page.host?.lowercased() == host && url.path.hasPrefix(page.path)
        }
    }

    static func validHandshakeHost(_ host: String) -> Bool {
        let suffix = "." + NetMirrorDomains.mobileHost
        guard host.hasSuffix(suffix) else { return false }
        let name = String(host.dropLast(suffix.count))
        return !name.isEmpty && name.count <= 63 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func permits(_ url: URL, mainFrame: Bool) -> Bool {
        if ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return true }
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        if permitsExtra(url) { return true }
        // The sign-in hand-back page, on whichever NetMirror address it's on.
        if NetMirrorDomains.isNetMirror(host) && url.path == "/move.php" { return true }
        if !mainFrame && host == "challenges.cloudflare.com" { return true }
        if host == handshakeHost && Self.validHandshakeHost(host) { return true }
        if let site = NetMirrorBrowserSite.matching(url), site.isWeb {
            if !mainFrame { return true }
            return url.path.hasPrefix("/cdn-cgi/") || NetMirrorBrowserRoutes.current.permitsWebPage(url.path)
        }
        guard host == Self.origin.host else { return false }
        if !mainFrame { return true }
        return ["/mobile/home", "/mobile/verify2.php", "/mobile/playlist.php"].contains(url.path) || url.path.hasPrefix("/cdn-cgi/")
    }

    static func permitsMetadata(_ url: URL) -> Bool {
        guard let site = NetMirrorBrowserSite.matching(url) else { return false }
        if site == .mobile { return url.path.hasPrefix("/mobile/") }
        return url.path.range(of: #"^/(?:pv/|hs/)?(?:search|post|episodes|playlist)\.php$"#, options: .regularExpression) != nil ||
            url.path.hasPrefix("/hls/")
    }
}

/// Compatible with the native provider's saved session, with no browser objects crossing actors.
struct NetMirrorBrowserSession: Codable, Sendable {
    struct Cookie: Codable, Sendable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let secure: Bool
        let expires: Date?
    }
    let origin: String
    let userAgent: String
    let expires: Date
    let cookies: [Cookie]

    func usable(at now: Date = .now) -> Bool {
        guard let url = URL(string: origin), let site = NetMirrorBrowserSite.matching(url),
              origin == site.origin.absoluteString else { return false }
        return !userAgent.isEmpty &&
        expires > now && expires <= now.addingTimeInterval(12 * 3600) &&
        cookies.contains { $0.name == "t_hash_t" && !$0.value.isEmpty &&
            $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site.origin.host &&
            ($0.expires == nil || $0.expires! > now) }
    }
}
