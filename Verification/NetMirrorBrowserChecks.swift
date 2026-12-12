import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main struct NetMirrorBrowserChecks {
    static func check(_ value: Bool, _ message: String) throws {
        guard value else { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static let agent = "Fixture iPhone WebKit /OS.Gatu v3.1"
    static let media = StreamMedia(type: "movie", id: 807, title: "Seven", aliases: ["Seven"], year: 1995,
                                   language: "en", countries: [], anime: false, season: 1, episode: 1)
    final class Cache: @unchecked Sendable {
        let lock = NSLock()
        private var data: Data?
        var value: Data? { lock.withLock { data } }
        var store: NetMirrorSessionStore { .init(read: { self.value }, write: { value in self.lock.withLock { self.data = value } }) }
    }
    actor Server {
        let site: NetMirrorBrowserSite
        init(site: NetMirrorBrowserSite = .mobile) { self.site = site }
        var reject = false
        var reads = 0
        func setRejected() { reject = true }
        func count() -> Int { reads }
        func load(_ request: URLRequest, _: Int, _: Bool) throws -> (Data, HTTPURLResponse) {
            reads += 1
            try check(request.value(forHTTPHeaderField: "User-Agent") == agent, "retain actual browser identity")
            try check(request.value(forHTTPHeaderField: "X-Requested-With") == "", "APK blank app header")
            let url = request.url!
            try check(url.host == site.origin.host && url.path.hasPrefix(site.apiPrefix + "/"), "use the matching site's metadata origin and API prefix")
            try check(!url.path.contains("verify") && !url.path.contains("home"), "playback must never initiate verification")
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            try check(cookie.contains("t_hash_t=fixture"), "use issued cookie on first party metadata")
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let text: String
            if url.path.hasSuffix("search.php") {
                text = reject ? #"{"status":"n","error":"Invalid User"}"# : #"{"searchResult":[{"id":"950149","t":"Seven"}]}"#
            } else if url.path.hasSuffix("post.php") {
                text = #"{"type":"m","title":"Seven","year":"1995"}"#
            } else if url.path.hasSuffix("playlist.php") {
                text = #"[{"sources":[{"label":"Mid HD","file":"/mobile/hls/950149.m3u8?in=fixture"}]}]"#
            } else if url.path.hasSuffix(".m3u8") {
                text = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720\nhttps://cdn.fixture/video.m3u8\n"
            } else { throw StreamFailure("Unexpected request") }
            return (Data(text.replacingOccurrences(of: "/mobile/", with: site.apiPrefix + "/").utf8), response)
        }
    }
    static func candidate(agent: String = agent, expires: Date = .now.addingTimeInterval(3600), site: NetMirrorBrowserSite = .mobile) throws -> Data {
        try JSONEncoder().encode(NetMirrorBrowserSession(origin: site.origin.absoluteString, userAgent: agent, expires: expires,
            cookies: [.init(name: "t_hash_t", value: "fixture", domain: "." + site.origin.host!, path: "/", secure: true, expires: expires)]))
    }
    static func provider(_ server: Server, _ cache: Cache, rejectMedia: Bool = false, site: NetMirrorBrowserSite = .mobile) -> NetMirrorStreamProvider {
        NetMirrorStreamProvider(origin: site.origin, apiPrefix: site.apiPrefix, store: cache.store, sessionUserAgent: agent, requestedWith: "",
            load: { try await server.load($0, $1, $2) }, verify: { source in
                if rejectMedia { throw StreamFailure("Invalid media sample") }
                try check(source.headers["Cookie"] == nil, "never expose session cookie to player or CDN")
                return source
            })
    }
    static func main() async throws {
        let policy = NetMirrorVerificationPolicy(handshakeHost: "userver.net52.cc")
        for raw in ["https://net52.cc/mobile/home?app=1", "https://userver.net52.cc/?secret=fixture", "about:blank", "about:srcdoc",
                    "https://net77.cc/", "https://net11.cc/", "https://net11.cc/home", "https://net77.cc/home", "https://net77.cc/verify2", "https://net77.cc/login_192-0-2-1", "https://net11.cc/login_2001:df6:85c0:575:8ca:4591:f7bd:1773", "https://net77.cc/login-status"] {
            try check(policy.permits(URL(string: raw)!, mainFrame: true), "required verification navigation")
        }
        for raw in ["https://ads.invalid", "https://net52.cc.evil.test/mobile/home", "http://net52.cc/mobile/home",
                    "https://net52.cc:444/mobile/home", "https://user:pass@net52.cc/mobile/home", "tel:123", "https://net52.cc/ad.php",
                    "https://net77.cc.evil.test/verify2", "http://net77.cc/home", "https://net77.cc/ad.php", "https://net77.cc/login_ad-redirect"] {
            try check(!policy.permits(URL(string: raw)!, mainFrame: true), "block ads and external application escapes")
        }
        try check(NetMirrorBrowserRoutes.builtIn.valid, "built-in check addresses are well formed")
        var bad = NetMirrorBrowserRoutes.builtIn; bad.webHosts = ["net77.cc/evil"]
        try check(!bad.valid && !NetMirrorBrowserRoutes.use(bad), "reject a served address that isn't a plain host")
        var moved = NetMirrorBrowserRoutes.builtIn; moved.webHosts = ["net99.cc"]
        try check(NetMirrorBrowserRoutes.use(moved), "take a served list")
        try check(policy.permits(URL(string: "https://net99.cc/home")!, mainFrame: true) && NetMirrorBrowserSite.matching(URL(string: "https://net99.cc/")!)?.isWeb == true,
                  "a served address is allowed without a new build")
        try check(policy.permits(URL(string: "https://net77.cc/home")!, mainFrame: true), "any NetMirror address stays allowed when the list changes")
        NetMirrorBrowserRoutes.use(.builtIn)
        try check(policy.permits(URL(string: "https://net89.cc/home")!, mainFrame: true) && NetMirrorBrowserSite.matching(URL(string: "https://net89.cc/")!)?.isWeb == true,
                  "an unlisted netNN.cc address is NetMirror's web site")
        for raw in ["https://net.cc/home", "https://netx9.cc/home", "https://net89.co/home", "https://net89.cc.evil.test/home", "https://a.net89.cc/home"] {
            try check(!policy.permits(URL(string: raw)!, mainFrame: true), "only netNN.cc itself counts as NetMirror")
        }
        try check(NetMirrorDomains.moveMobile(to: "net89.cc") && NetMirrorBrowserSite.mobile.origin.host == "net89.cc" &&
                  NetMirrorVerificationPolicy(handshakeHost: nil).permits(URL(string: "https://net89.cc/mobile/home?app=1")!, mainFrame: true) &&
                  NetMirrorVerificationPolicy.validHandshakeHost("userver.net89.cc") && !NetMirrorDomains.moveMobile(to: "evil.test"),
                  "follow NetMirror's mobile site to a new address")
        NetMirrorDomains.moveMobile(to: "net52.cc")
        let challenge = URL(string: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/")!
        try check(policy.permits(challenge, mainFrame: false), "allow real challenge frames")
        try check(!policy.permits(challenge, mainFrame: true), "challenge must remain embedded")
        try check(!NetMirrorVerificationPolicy.validHandshakeHost("userver.net52.cc.evil.test"), "reject misleading handshake hostname")
        try check(!NetMirrorVerificationPolicy.permitsMetadata(URL(string: "https://ads.invalid/mobile/playlist.php")!), "metadata stays on provider origin")
        try check(policy.permits(URL(string: "https://net52.cc/mobile/playlist.php?id=950149")!, mainFrame: true), "quiet JSON parking page")
        try check(NetMirrorVerificationPolicy.permitsMetadata(URL(string: "https://net77.cc/pv/playlist.php?id=fixture")!), "web catalog API")
        try check(!NetMirrorVerificationPolicy.permitsMetadata(URL(string: "https://net77.cc/verify2")!), "verification is not a metadata endpoint")
        let webCache = Cache(), webServer = Server(site: .web)
        let webData = try candidate(site: .web)
        try check(try JSONDecoder().decode(NetMirrorBrowserSession.self, from: webData).usable(), "web cookie snapshot belongs to its own origin")
        _ = try await provider(webServer, webCache, site: .web).acceptBrowserSession(webData, checking: media)
        _ = try await provider(webServer, webCache, site: .web).resolveBrowserSession(media)
        let webReads = await webServer.count()
        try check(webReads == 8 && webCache.value != nil, "web signed HLS validation and reuse without mobile endpoints")
        do {
            _ = try await provider(Server(), Cache()).acceptBrowserSession(webData, checking: media)
            throw StreamFailure("Accepted another origin")
        } catch let failure as StreamFailure { try check(failure.message != "Accepted another origin", "never import a web cookie into mobile origin") }

        let cache = Cache(), server = Server(), client = provider(server, cache)
        let absent = try await client.resolveBrowserSession(media)
        try check(absent == nil, "missing session returns immediately")
        let initialReads = await server.count()
        try check(initialReads == 0, "missing session starts no requests or popups")
        _ = try await client.acceptBrowserSession(candidate(), checking: media)
        try check(cache.value != nil, "persist only after actual source verification")
        _ = try await provider(server, cache).resolveBrowserSession(media)
        let restored = await server.count()
        try check(restored == 8, "restart restores session without bootstrap or verification")
        let prior = cache.value
        do {
            _ = try await provider(server, cache, rejectMedia: true).acceptBrowserSession(candidate(), checking: media)
            throw StreamFailure("Accepted invalid media")
        } catch let error as StreamFailure { try check(error.message != "Accepted invalid media", "media verification failure rejects candidate") }
        try check(cache.value == prior, "failed candidate preserves last saved session")
        for data in [try candidate(agent: "Wrong browser"), try candidate(expires: .now.addingTimeInterval(-10))] {
            do {
                _ = try await provider(server, cache).acceptBrowserSession(data, checking: media)
                throw StreamFailure("Accepted invalid identity")
            } catch let error as StreamFailure { try check(error.message != "Accepted invalid identity", "reject expired or mismatched browser identity") }
        }
        await server.setRejected()
        do { _ = try await client.resolveBrowserSession(media); throw StreamFailure("Accepted rejected cookie") }
        catch let error as StreamFailure { try check(error.message != "Accepted rejected cookie", "clear revoked cookie without renewing") }
        try check(cache.value == nil, "revocation removes saved session")
        let browserSource = StreamSource(provider: "browser fixture", url: URL(string: "https://cdn.fixture/video.m3u8")!, hls: true, headers: [:])
        let fallbackSource = StreamSource(provider: "reconstruction fixture", url: browserSource.url, hls: true, headers: [:])
        let fastBrowser = try await NetMirrorStreamProvider.firstWorking(browser: { browserSource }, fallback: {
            try await Task.sleep(for: .seconds(30)); return fallbackSource
        })
        try check(fastBrowser.provider == browserSource.provider, "accepted browser source can win")
        let started = Date.now
        let fastFallback = try await NetMirrorStreamProvider.firstWorking(browser: {
            // Deliberately ignore cancellation, like an in-flight WebKit callback.
            try? await Task.sleep(for: .seconds(30)); return nil
        }, fallback: { fallbackSource })
        try check(fastFallback.provider == fallbackSource.provider && Date.now.timeIntervalSince(started) < 1,
                  "fallback returns immediately without awaiting a slow browser")
        let rejected = try await NetMirrorStreamProvider.firstWorking(browser: { throw StreamFailure() }, fallback: { fallbackSource })
        try check(rejected.provider == fallbackSource.provider, "browser refusal retains reconstruction")
        let noSession = try await NetMirrorStreamProvider.firstWorking(browser: { nil }, fallback: { fallbackSource })
        try check(noSession.provider == fallbackSource.provider, "missing session retains reconstruction")
        let fallbackError = try await NetMirrorStreamProvider.firstWorking(browser: {
            try await Task.sleep(for: .milliseconds(30)); return browserSource
        }, fallback: { throw StreamFailure() })
        try check(fallbackError.provider == browserSource.provider, "fallback failure still allows browser success")
        do {
            _ = try await NetMirrorStreamProvider.firstWorking(browser: { nil }, fallback: { throw StreamFailure("fixture failure") })
            throw StreamFailure("Accepted two failures")
        } catch let failure as StreamFailure { try check(failure.message == "fixture failure", "preserve fallback error") }
        let canceled = Task { try await NetMirrorStreamProvider.firstWorking(browser: {
            try await Task.sleep(for: .seconds(30)); return browserSource
        }, fallback: { try await Task.sleep(for: .seconds(30)); return fallbackSource }) }
        canceled.cancel()
        do { _ = try await canceled.value; throw StreamFailure("Ignored cancellation") }
        catch is CancellationError { }
        print("PASS: verification navigation, ad escapes, browser identity, validated persistence, restart reuse and rejection without automatic renewal")
        print("PASS: browser/reconstruction race, slow browser isolation, failures and cancellation")
    }
}
