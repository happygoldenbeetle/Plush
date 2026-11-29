import Foundation

/// The provider routes iPhone browsers to its web site, while the Android APK stays on mobile.
/// The web site is at net77.cc or net11.cc: since 2026-11-28 the provider sends iPhones to either.
enum NetMirrorBrowserSite: String, Sendable, CaseIterable {
    case mobile, web, web11
    var isWeb: Bool { self != .mobile }
    var origin: URL {
        switch self {
        case .mobile: URL(string: "https://net52.cc")!
        case .web: URL(string: "https://net77.cc")!
        case .web11: URL(string: "https://net11.cc")!
        }
    }
    var apiPrefix: String { self == .mobile ? "/mobile" : "" }
    var home: URL { URL(string: origin.absoluteString + apiPrefix + "/home" + (self == .mobile ? "?app=1" : ""))! }
    var playlistPath: String { apiPrefix + "/playlist.php" }
    static func matching(_ url: URL) -> Self? {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        return allCases.first { $0.origin.host == url.host?.lowercased() }
    }
}

/// Limits browser navigation without rewriting Cloudflare's scripts or opening Safari.
struct NetMirrorVerificationPolicy: Sendable {
    static let origin = URL(string: "https://net52.cc")!
    var handshakeHost: String?
    /// NetMirror's Google sign-in, found by logging what it was blocked on: each allows its host
    /// and every path under its own. They only add pages, never lift the rules below.
    var extra: [URL] = [
        "https://accounts.google.com/",
        "https://accounts.google.com.pk/accounts/",
        "https://accounts.youtube.com/accounts/",
        "https://net52.cc/move.php",
    ].compactMap(URL.init(string:))

    func permitsExtra(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return extra.contains { page in
            page.scheme == "https" && page.host?.lowercased() == host && url.path.hasPrefix(page.path)
        }
    }

    static func validHandshakeHost(_ host: String) -> Bool {
        let suffix = ".net52.cc"
        guard host.hasSuffix(suffix) else { return false }
        let name = String(host.dropLast(suffix.count))
        return !name.isEmpty && name.count <= 63 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func permits(_ url: URL, mainFrame: Bool) -> Bool {
        if ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return true }
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        if permitsExtra(url) { return true }
        if !mainFrame && host == "challenges.cloudflare.com" { return true }
        if host == handshakeHost && Self.validHandshakeHost(host) { return true }
        if NetMirrorBrowserSite.allCases.contains(where: { $0.isWeb && $0.origin.host == host }) {
            if !mainFrame { return true }
            return ["", "/", "/home", "/verify2", "/playlist.php", "/login-status"].contains(url.path) ||
                url.path.hasPrefix("/cdn-cgi/") ||
                url.path.range(of: #"^/login_[0-9]{1,3}(?:-[0-9]{1,3}){3}$"#, options: .regularExpression) != nil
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
