import Foundation

/// Limits browser navigation without rewriting Cloudflare's scripts or opening Safari.
struct NetMirrorVerificationPolicy: Sendable {
    static let origin = URL(string: "https://net52.cc")!
    var handshakeHost: String?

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
        if !mainFrame && host == "challenges.cloudflare.com" { return true }
        if host == handshakeHost && Self.validHandshakeHost(host) { return true }
        guard host == Self.origin.host else { return false }
        if !mainFrame { return true }
        return ["/mobile/home", "/mobile/verify2.php", "/mobile/playlist.php"].contains(url.path) || url.path.hasPrefix("/cdn-cgi/")
    }

    static func permitsMetadata(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == origin.host && url.user == nil && url.password == nil &&
        (url.port == nil || url.port == 443) && url.path.hasPrefix("/mobile/")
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
        origin == NetMirrorVerificationPolicy.origin.absoluteString && !userAgent.isEmpty &&
        expires > now && expires <= now.addingTimeInterval(12 * 3600) &&
        cookies.contains { $0.name == "t_hash_t" && !$0.value.isEmpty &&
            $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "net52.cc" &&
            ($0.expires == nil || $0.expires! > now) }
    }
}
