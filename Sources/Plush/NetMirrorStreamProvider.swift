import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Build 315 NetMirror resolver with cloud reconstruction and automatic device fallback.
actor NetMirrorStreamProvider {
    typealias HTTPTransport = @Sendable (URLRequest, Int, Bool) async throws -> (Data, HTTPURLResponse)
    static let shared = NetMirrorStreamProvider(reconstructed: NetMirrorCDNProvider(cloudRebuild: {
        try await NetMirrorCloudProvider.shared.resolve(id: $0, catalog: $1, master: $2)
    }), verifiedResolve: {
        #if canImport(WebKit) && canImport(UIKit)
        return try await NetMirrorVerification.shared.resolveIfReady($0)
        #else
        return nil
        #endif
    }, verifiedReady: {
        #if canImport(WebKit) && canImport(UIKit)
        return await MainActor.run { (NetMirrorVerification.shared.readyUntil ?? .distantPast) > .now }
        #else
        return false
        #endif
    })
    static let userAgent = "Mozilla/5.0 (Linux; Android 12; RMX2117 Build/SP1A.210812.016; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/147.0.7727.55 Mobile Safari/537.36 /OS.Gatu v3.0"
    private static let appID = "app.netmirror.netmirrornew"
    private let origin: URL
    private let apiPrefix: String
    private let pollInterval: Duration
    private let load: HTTPTransport
    private let verify: @Sendable (StreamSource) async throws -> StreamSource
    private let store: NetMirrorSessionStore
    private let broker: @Sendable () async -> Data?
    private let reconstructed: NetMirrorCDNProvider?
    private let verifiedResolve: (@Sendable (StreamMedia) async throws -> StreamSource?)?
    private let verifiedReady: (@Sendable () async -> Bool)?
    private let sessionUserAgent: String
    private let requestedWith: String
    private var brokerRetryAt = Date.distantPast
    private let brokerRetryDelay: TimeInterval
    private var rejectedSessions: Set<String> = []
    private var cookies: [String: HTTPCookie] = [:]
    private var sessionExpires = Date.distantPast
    private var creatingSession = false
    private var creatingLocalSession = false
    private var generation = 0
    private var restoredSession = false
    private var preparing: Task<Void, Never>?
    private var prepareRetryAt = Date.distantPast

    /// The transport overrides make session/episode fixtures independent of external services.
    init(origin: URL = URL(string: "https://net52.cc")!, pollInterval: Duration = .seconds(4),
         apiPrefix: String = "/mobile",
         store: NetMirrorSessionStore = .transient,
         brokerRetryDelay: TimeInterval = 10,
         broker: @escaping @Sendable () async -> Data? = { nil },
         reconstructed: NetMirrorCDNProvider? = nil,
         verifiedResolve: (@Sendable (StreamMedia) async throws -> StreamSource?)? = nil,
         verifiedReady: (@Sendable () async -> Bool)? = nil,
         sessionUserAgent: String = NetMirrorStreamProvider.userAgent,
         requestedWith: String = "app.netmirror.netmirrornew",
         load: @escaping HTTPTransport = { try await StreamHTTP.load($0, limit: $1, followRedirects: $2) },
         verify: @escaping @Sendable (StreamSource) async throws -> StreamSource = { try await StreamTools.verifyHLS($0) }) {
        self.origin = origin; self.apiPrefix = apiPrefix; self.pollInterval = pollInterval
        self.load = load; self.verify = verify
        self.store = store
        self.broker = broker
        self.reconstructed = reconstructed
        self.verifiedResolve = verifiedResolve; self.verifiedReady = verifiedReady
        self.sessionUserAgent = sessionUserAgent; self.requestedWith = requestedWith
        self.brokerRetryDelay = brokerRetryDelay
    }

    private enum Failure: Error { case session(String), preparing }
    private enum Catalog: String, CaseIterable, Sendable {
        case netflix = "nf", prime = "pv", hotstar = "hs"
        func directory(prefix: String) -> String { prefix + (self == .netflix ? "" : "/\(rawValue)") }
    }

    /// Start the small session handshake while the catalog is visible, without waiting to open a player.
    /// It is app scoped, so navigating or cancelling a player doesn't discard completed verification.
    func prepareSession() {
        guard reconstructed == nil else { return }
        startPreparation(checkBroker: true)
    }

    private func startPreparation(checkBroker: Bool) {
        guard preparing == nil, prepareRetryAt <= .now else { return }
        restoreSession()
        guard sessionExpires <= .now || cookies["t_hash_t"] == nil else { return }
        guard !creatingSession else { return }
        // Reserve ownership before returning so a simultaneous Play tap cannot take over
        // verification and cancel it when that player closes.
        creatingSession = true
        preparing = Task { [weak self] in
            guard let self else { return }
            do { try await self.acquireSession(checkBroker: checkBroker); await self.preparationFinished(failed: false) }
            catch { await self.preparationFinished(failed: true) }
        }
    }

    private func preparationFinished(failed: Bool) {
        creatingSession = false
        preparing = nil
        prepareRetryAt = failed ? .now.addingTimeInterval(30) : .distantPast
    }

    func resolve(_ media: StreamMedia, allowLocalVerification: Bool = true) async throws -> StreamSource {
        // Playback only uses a session verified in Settings. Without one NetMirror is skipped
        // straight away so the next source starts, instead of rebuilding the stream.
        if let verifiedResolve {
            let started = ContinuousClock.now
            guard let source = try await verifiedResolve(media) else {
                log("\(media.title): no saved session; skipping NetMirror")
                throw StreamFailure("NetMirror needs verifying in Settings. Trying another source.")
            }
            log("\(media.title): source ready in \(Self.milliseconds(since: started)) ms; qualities \(source.qualities.map(\.height))")
            return source
        }
        if let reconstructed {
            let source = try await reconstructed.resolve(media)
            log("\(media.title): source ready; qualities \(source.qualities.map(\.height))")
            return source
        }
        // A stale saved session and a rejected cloud session are distinct recovery steps.
        for attempt in 0...2 {
            do { try await ensureSession(allowLocalVerification: allowLocalVerification) }
            catch Failure.preparing {
                startPreparation(checkBroker: false)
                log("\(media.title): session preparation continues in background; automatic playback can try the next source")
                throw StreamFailure("NetMirror is preparing a session in the background. Trying another source.")
            }
            let current = generation
            let token = cookies["t_hash_t"]?.value
            do { return try await findSource(media) }
            catch Failure.session(let reason) {
                log("\(media.title): session rejected (\(reason)); checking for a different prepared session")
                if let token { rejectedSessions.insert(token) }
                // Another concurrent playback/download may already have renewed this session.
                if generation == current {
                    sessionExpires = .distantPast; cookies.removeAll(); store.write(nil)
                    brokerRetryAt = .distantPast
                }
                if attempt == 2 { throw StreamFailure("NetMirror couldn't establish a working playback session.") }
            }
        }
        throw StreamFailure()
    }

    /// A slow or rejected browser session cannot hold up the existing reconstruction path.
    /// Unstructured children are canceled on every exit; AsyncStream lets the winner return
    /// immediately even while WebKit finishes aborting its bounded in-flight request.
    static func firstWorking(browser: @escaping @Sendable () async throws -> StreamSource?,
                             fallback: @escaping @Sendable () async throws -> StreamSource) async throws -> StreamSource {
        enum Outcome: Sendable { case browser(StreamSource?), fallback(Result<StreamSource, any Error>) }
        let (events, sink) = AsyncStream<Outcome>.makeStream()
        let browserTask = Task {
            do { sink.yield(.browser(try await browser())) }
            catch { sink.yield(.browser(nil)) }
        }
        let fallbackTask = Task {
            do { sink.yield(.fallback(.success(try await fallback()))) }
            catch { sink.yield(.fallback(.failure(error))) }
        }
        defer { browserTask.cancel(); fallbackTask.cancel(); sink.finish() }
        return try await withTaskCancellationHandler {
            var failure: (any Error)?
            var browserDone = false
            for await outcome in events {
                try Task.checkCancellation()
                switch outcome {
                case .browser(let source):
                    if let source { return source }
                    browserDone = true
                    if let failure { throw failure }
                case .fallback(.success(let source)): return source
                case .fallback(.failure(let error)):
                    failure = error
                    if browserDone { throw error }
                }
            }
            throw CancellationError()
        } onCancel: {
            browserTask.cancel(); fallbackTask.cancel(); sink.finish()
        }
    }

    private func ensureSession(allowLocalVerification: Bool) async throws {
        // Actor reentrancy must not start a new verification for each concurrent playback job.
        // Waiting callers remain independently cancellable, unlike awaiting a shared unstructured task.
        while creatingSession {
            if creatingLocalSession && !allowLocalVerification { throw Failure.preparing }
            try await Task.sleep(for: .milliseconds(100))
        }
        restoreSession()
        if sessionExpires > .now, cookies["t_hash_t"] != nil { return }
        creatingSession = true
        defer { creatingSession = false }
        try await acquireSession(allowLocalVerification: allowLocalVerification)
    }

    private func acquireSession(allowLocalVerification: Bool = true, checkBroker: Bool = true) async throws {
        if checkBroker && brokerRetryAt <= .now {
            brokerRetryAt = .now.addingTimeInterval(brokerRetryDelay)
            let started = Date.now
            let data = await broker()
            try Task.checkCancellation()
            if let data {
                if importSession(data) {
                    store.write(data)
                    log("Using a cloud prepared session after \(String(format: "%.1f", Date.now.timeIntervalSince(started))) seconds")
                    return
                }
                log("Cloud session is invalid, expired, or already rejected; it will not be replayed")
            } else {
                log("Cloud session unavailable after \(String(format: "%.1f", Date.now.timeIntervalSince(started))) seconds; a later attempt can retry")
            }
        }
        guard allowLocalVerification else { throw Failure.preparing }
        creatingLocalSession = true
        defer { creatingLocalSession = false }
        try await createSession()
    }

    private func log(_ message: String) {
        #if canImport(UIKit)
        Task { @MainActor in RemoteLog.info("netmirror", message) }
        #endif
    }

    private func createSession() async throws {
        let started = Date.now
        log("Preparing a session on this device")
        cookies.removeAll()
        let home = try await request("/mobile/home", params: ["app": "1"])
        guard let hash = StreamTools.capture(#"data-addhash\s*=\s*["']([^"']+)"#, in: home),
              let parameter = StreamTools.capture(#"\bQury\s*=\s*["']([^"']+)"#, in: home),
              let server = StreamTools.capture(#"\bVsite2\s*=\s*["']([^"']+)"#, in: home),
              server.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil,
              let host = origin.host else {
            throw StreamFailure("NetMirror's HTTP session is unavailable. Try another source.")
        }
        let handshake = try StreamTools.url("https://\(server).\(host)/", [
            parameter: hash, "a": "y", "t": String(Int(Date.now.timeIntervalSince1970 * 1000)),
        ])
        var ping = URLRequest(url: handshake)
        ping.allHTTPHeaderFields = mediaHeaders
        // The redirect points to an advertising site. Its body and redirect target aren't needed.
        _ = try await load(ping, 4096, false)
        for _ in 0..<12 {
            try await Task.sleep(for: pollInterval)
            let body = try await request("/mobile/verify2.php", form: ["verify": hash], ajax: true)
            guard let data = body.data(using: .utf8), let result = try? StreamJSON(data: data) else { continue }
            if result["statusup"].string == "All Done", let cookie = cookies["t_hash_t"] {
                sessionExpires = min(cookie.expiresDate ?? .now.addingTimeInterval(12 * 3600), .now.addingTimeInterval(12 * 3600))
                guard sessionExpires > .now else { break }
                generation += 1
                saveSession()
                log("Session ready after \(String(format: "%.1f", Date.now.timeIntervalSince(started))) seconds")
                return
            }
        }
        throw StreamFailure("NetMirror's session verification took too long. Try again or use another source.")
    }

    private typealias SavedSession = NetMirrorBrowserSession

    /// A candidate stays transient until genuine HLS and a bounded media sample succeed.
    /// This path never starts HTTP verification or asks the cloud broker for another session.
    func acceptBrowserSession(_ data: Data, checking media: StreamMedia) async throws -> StreamSource {
        guard importSession(data) else { throw StreamFailure("NetMirror did not issue a usable session.") }
        restoredSession = true
        let source = try await findSource(media)
        try Task.checkCancellation()
        saveSession()
        return source
    }

    func hasBrowserSession() -> Bool {
        restoreSession()
        return sessionExpires > .now && cookies["t_hash_t"] != nil
    }

    func resolveBrowserSession(_ media: StreamMedia) async throws -> StreamSource? {
        guard hasBrowserSession() else { return nil }
        do { return try await findSource(media) }
        catch Failure.session {
            if let token = cookies["t_hash_t"]?.value { rejectedSessions.insert(token) }
            cookies.removeAll(); sessionExpires = .distantPast; store.write(nil)
            throw StreamFailure("NetMirror's saved session was rejected. Verify it again in Settings.")
        }
    }

    private func saveSession() {
        let saved = SavedSession(origin: origin.absoluteString, userAgent: sessionUserAgent, expires: sessionExpires,
                                 cookies: cookies.values.map {
            SavedSession.Cookie(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path,
                                secure: $0.isSecure, expires: $0.expiresDate)
        })
        if let data = try? JSONEncoder().encode(saved) { store.write(data) }
    }

    private func restoreSession() {
        guard !restoredSession else { return }
        restoredSession = true
        guard let data = store.read() else { return }
        if importSession(data) { log("Reusing a saved session") }
        else { store.write(nil) }
    }

    private func importSession(_ data: Data) -> Bool {
        guard let saved = try? JSONDecoder().decode(SavedSession.self, from: data),
              saved.origin == origin.absoluteString, saved.userAgent == sessionUserAgent,
              saved.expires > .now, saved.expires <= .now.addingTimeInterval(12 * 3600),
              let host = origin.host else { return false }
        var restored: [String: HTTPCookie] = [:]
        for item in saved.cookies {
            guard item.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == host,
                  item.expires == nil || item.expires! > .now else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: item.name, .value: item.value, .domain: item.domain, .path: item.path,
                .secure: item.secure ? "TRUE" : "FALSE",
            ]
            if let expires = item.expires { properties[.expires] = expires }
            if let cookie = HTTPCookie(properties: properties) { restored[cookie.name] = cookie }
        }
        guard let token = restored["t_hash_t"]?.value, !token.isEmpty, !rejectedSessions.contains(token) else { return false }
        cookies = restored; sessionExpires = saved.expires; generation += 1
        return true
    }

    /// Whether NetMirror has this film or episode: the same search and matching as playback, without
    /// fetching its playlist. Never waits for verification on the phone; throws when it can't tell.
    func isAvailable(_ media: StreamMedia) async throws -> Bool {
        // Without a saved session playback skips NetMirror, so the Source menu shouldn't offer it.
        if let verifiedReady, !(await verifiedReady()) { return false }
        if let reconstructed { return try await reconstructed.isAvailable(media) }
        do { try await ensureSession(allowLocalVerification: false) }
        catch Failure.preparing {
            startPreparation(checkBroker: false)
            throw StreamFailure("NetMirror is preparing a session in the background.")
        }
        do { return try await locate(media) { _, _ in true } }
        catch let failure as StreamFailure where failure.message == Self.noMatch { return false }
    }

    private static let noMatch = "NetMirror has no matching movie or episode available."

    private func findSource(_ media: StreamMedia) async throws -> StreamSource {
        try await locate(media) { episode, catalog in try await self.stream(episode: episode, catalog: catalog) }
    }

    /// Finds the film or episode in each catalog and hands its id to `use`. When `use` fails, the
    /// next match is tried.
    private func locate<T: Sendable>(_ media: StreamMedia, _ use: (String, Catalog) async throws -> T) async throws -> T {
        let names = StreamTitleSearch.queries(media)
        var lastSearchError: (any Error)?
        for catalog in Catalog.allCases {
            var checked: Set<String> = []
            // A catalog's searches go out together; catalogs stay one after another because the
            // browser picks the catalog with a cookie.
            let searches = await withTaskGroup(of: (Int, Result<StreamJSON, any Error>).self) { group in
                for (index, alias) in names.enumerated() {
                    group.addTask {
                        do { return (index, .success(try await self.json(catalog.directory(prefix: self.apiPrefix) + "/search.php", params: ["s": alias], catalog: catalog))) }
                        catch { return (index, .failure(error)) }
                    }
                }
                var found: [Int: Result<StreamJSON, any Error>] = [:]
                for await (index, result) in group { found[index] = result }
                return found
            }
            // Same-named results a year or two off (a film's US release vs its original one) are
            // kept until the catalog has no exact-year one.
            var nearby: [(id: String, details: StreamJSON)] = []
            for index in names.indices {
                guard let search = searches[index] else { continue }
                let result: StreamJSON
                do { result = try search.get() }
                catch is CancellationError { throw CancellationError() }
                catch Failure.session(let reason) { throw Failure.session(reason) }
                catch { try Task.checkCancellation(); lastSearchError = error; continue }
                let exact = result["searchResult"].array.filter { item in
                    StreamTitleSearch.matches(item["t"].string, media: media)
                }
                for item in exact.prefix(4) {
                    let id = item["id"].string
                    guard !id.isEmpty, checked.insert(id).inserted else { continue }
                    let details = try await json(catalog.directory(prefix: apiPrefix) + "/post.php", params: ["id": id], catalog: catalog)
                    guard Self.matches(details, media: media) else {
                        log("\(media.title): \(catalog.rawValue) result \(id) rejected: \(Self.mismatch(details, media: media))")
                        continue
                    }
                    guard Self.matches(details, media: media, yearsOff: 0) else { nearby.append((id, details)); continue }
                    if let found = try await play(id: id, details: details) { return found }
                }
            }
            for (id, details) in nearby {
                log("\(media.title): \(catalog.rawValue) result \(id) accepted with a nearby year: \(Self.mismatch(details, media: media))")
                if let found = try await play(id: id, details: details) { return found }
            }
            /// Nil when this result has no such episode or `use` couldn't play it.
            func play(id: String, details: StreamJSON) async throws -> T? {
                let episode: String
                if media.type == "movie" { episode = id }
                else {
                    guard let found = try await episodeID(details: details, id: id, catalog: catalog, media: media) else { return nil }
                    episode = found
                }
                do { return try await use(episode, catalog) }
                catch is CancellationError { throw CancellationError() }
                catch Failure.session(let reason) { throw Failure.session(reason) }
                catch { try Task.checkCancellation(); return nil }
            }
        }
        if let lastSearchError { throw lastSearchError }
        throw StreamFailure(Self.noMatch)
    }

    /// What differs, for the log when a same-named result turns out to be another title.
    static func mismatch(_ details: StreamJSON, media: StreamMedia) -> String {
        let type = details["type"].string == "m" ? "movie" : details["type"].string == "t" ? "series" : "type '\(details["type"].string)'"
        return "it is \(type) '\(details["title"].string)' (\(details["year"].string.isEmpty ? "no year" : details["year"].string)); " +
            "wanted \(media.type == "movie" ? "movie" : "series") '\(media.title)' (\(media.year == 0 ? "no year" : String(media.year)))"
    }

    /// Release years can differ by country (Italy 1965, US 1967), so by default a couple of years
    /// either way still counts.
    static func matches(_ details: StreamJSON, media: StreamMedia, yearsOff: Int = 2) -> Bool {
        guard details["type"].string == (media.type == "movie" ? "m" : "t"),
              StreamTitleSearch.matches(details["title"].string, media: media) else { return false }
        let year = Int(details["year"].string.prefix(4)) ?? 0
        return year == 0 || media.year == 0 || abs(year - media.year) <= yearsOff
    }

    static func episode(in data: StreamJSON, season: Int, number: Int) -> String? {
        data["episodes"].array.first {
            $0["s"].string.replacingOccurrences(of: "S", with: "").replacingOccurrences(of: "s", with: "") == String(season)
                && $0["ep"].string.replacingOccurrences(of: "E", with: "").replacingOccurrences(of: "e", with: "") == String(number)
                && !$0["id"].string.isEmpty
        }?["id"].string
    }

    private func episodeID(details: StreamJSON, id: String, catalog: Catalog, media: StreamMedia) async throws -> String? {
        if let found = Self.episode(in: details, season: media.season, number: media.episode) { return found }
        guard let season = details["season"].array.first(where: { $0["s"].string == String(media.season) }),
              !season["id"].string.isEmpty else { return nil }
        for page in 1...40 {
            let result = try await json(catalog.directory(prefix: apiPrefix) + "/episodes.php", params: [
                "s": season["id"].string, "series": id, "page": String(page),
            ], catalog: catalog)
            if let found = Self.episode(in: result, season: media.season, number: media.episode) { return found }
            if result["nextPageShow"].int != 1 || result["episodes"].array.isEmpty { return nil }
        }
        return nil
    }

    private func stream(episode: String, catalog: Catalog) async throws -> StreamSource {
        let playlist = try await json(catalog.directory(prefix: apiPrefix) + "/playlist.php", params: ["id": episode], catalog: catalog)
        var seen: Set<URL> = []
        var qualities: [StreamQuality] = []
        var subtitles: [StreamSubtitle] = []
        for entry in playlist.array {
            for item in entry["sources"].array {
                let raw = item["file"].string.replacingOccurrences(of: "\\", with: "")
                guard !raw.isEmpty else { continue }
                if (raw.removingPercentEncoding ?? raw).contains("unknown::") { throw Failure.session("placeholder in playlist response") }
                let url = try StreamTools.mediaURL(raw, relativeTo: origin)
                guard seen.insert(url).inserted else { continue }
                let label = item["label"].string
                let height = Int(StreamTools.capture(#"(\d{3,4})p"#, in: raw + " " + label) ?? "")
                    ?? (label.localizedCaseInsensitiveContains("Full") ? 1080 : label.localizedCaseInsensitiveContains("Mid") ? 720 : label.localizedCaseInsensitiveContains("Low") ? 480 : 0)
                var headers = mediaHeaders
                // The FHD root is audio-only without this public preference. Keep it on
                // first-party quality roots; CDN children inherit the cookie-free source headers.
                if url.host == origin.host { headers["Cookie"] = "hd=on" }
                qualities.append(StreamQuality(height: height, url: url, headers: headers))
            }
            for track in entry["tracks"].array where track["kind"].string == "captions" {
                guard let url = try? StreamTools.mediaURL(track["file"].string.replacingOccurrences(of: "\\", with: ""), relativeTo: origin),
                      !subtitles.contains(where: { $0.url == url }) else { continue }
                let label = track["label"].string
                let language = track["language"].string
                subtitles.append(StreamSubtitle(language: language.isEmpty ? Self.language(label) : language,
                                                label: label.isEmpty ? "Subtitles" : label, url: url, headers: mediaHeaders))
            }
        }
        qualities.sort { $0.height < $1.height }
        guard let chosen = qualities.last(where: { $0.height <= 720 }) ?? qualities.first else { throw StreamFailure() }
        // Fetch the signed root while the session is available. Only public playback headers,
        // never the session cookie, travel to the CDN through the relay or downloader.
        var started = ContinuousClock.now
        // Each quality is its own playlist here. The others load alongside the chosen one and go
        // into one playlist with it, so Auto can move up to 1080p (and down) like other sources.
        async let otherRoots = roots(for: qualities.filter { $0.height > 0 && $0.url != chosen.url }, catalog: catalog)
        let master = try await requestURL(chosen.url, catalog: catalog)
        let others = await otherRoots
        log("step signed playlist: \(Self.milliseconds(since: started)) ms; \(others.count + 1) of \(qualities.filter { $0.height > 0 }.count) qualities")
        guard master.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else { throw Failure.session("signed root returned invalid HLS") }
        if (master.removingPercentEncoding ?? master).contains("unknown::") { throw Failure.session("placeholder in signed HLS") }
        // Only the selected quality blocks startup. Other complete roots load through the relay
        // on selection, including audio/captions, without two more network round trips before Play.
        var prepared: [StreamQuality] = []
        for var quality in qualities where quality.height > 0 && !prepared.contains(where: { $0.height == quality.height }) {
            if quality.url == chosen.url { quality.master = master } else { quality.master = others[quality.url] }
            prepared.append(quality)
        }
        let combined = Self.combinedMaster([(chosen.url, master)] + qualities.compactMap { quality in
            others[quality.url].map { (quality.url, $0) }
        })
        // The relay exposes up to three sidecars. Keep usable English dialogue among them.
        subtitles.sort { a, b in
            func rank(_ track: StreamSubtitle) -> Int {
                ["en", "eng"].contains(track.language.lowercased()) ? (track.label.localizedCaseInsensitiveContains("forced") ? 1 : 0) : 2
            }
            return rank(a) < rank(b)
        }
        let source = StreamSource(provider: "NetMirror", url: chosen.url, hls: true, headers: mediaHeaders,
                                  master: combined, subtitles: subtitles, qualities: prepared)
        started = ContinuousClock.now
        defer { log("step stream check: \(Self.milliseconds(since: started)) ms") }
        return try await verify(source)
    }

    private static func language(_ label: String) -> String {
        let text = label.lowercased()
        if text.contains("english") { return "en" }
        if text.contains("korean") { return "ko" }
        if text.contains("japanese") { return "ja" }
        return "und"
    }

    private var mediaHeaders: [String: String] {
        ["User-Agent": sessionUserAgent, "X-Requested-With": requestedWith,
         "Referer": origin.absoluteString + apiPrefix + "/home" + (apiPrefix == "/mobile" ? "?app=1" : ""), "Accept": "*/*"]
    }

    /// The other quality playlists, fetched together; one that fails or is a placeholder is left out.
    private func roots(for qualities: [StreamQuality], catalog: Catalog) async -> [URL: String] {
        await withTaskGroup(of: (URL, String?).self) { group in
            for quality in qualities {
                group.addTask {
                    let text = try? await self.requestURL(quality.url, catalog: catalog)
                    guard let text, text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U"),
                          text.contains("#EXT-X-STREAM-INF:"), !(text.removingPercentEncoding ?? text).contains("unknown::") else { return (quality.url, nil) }
                    return (quality.url, text)
                }
            }
            var found: [URL: String] = [:]
            for await (url, text) in group { if let text { found[url] = text } }
            return found
        }
    }

    /// One playlist listing every quality's video, the first root's first. Addresses are made
    /// absolute since each root sits at its own URL; audio and subtitle tracks are listed once.
    static func combinedMaster(_ roots: [(base: URL, text: String)]) -> String {
        guard roots.count > 1, let first = roots.first else { return roots.first?.text ?? "" }
        var header: [String] = [], media: [String] = [], variants: [String] = []
        var seenMedia: Set<String> = [], seenVariants: Set<String> = []
        func absolute(_ uri: String, _ base: URL) -> String { URL(string: uri, relativeTo: base)?.absoluteString ?? uri }
        for (base, text) in roots {
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            var index = 0
            while index < lines.count {
                let line = lines[index]
                if line.hasPrefix("#EXT-X-MEDIA:") {
                    var entry = line
                    if let uri = StreamTools.capture(#"URI="([^"]+)""#, in: line) {
                        entry = line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(absolute(uri, base))\"")
                    }
                    let key = ["TYPE", "GROUP-ID", "NAME", "LANGUAGE"].map { StreamTools.capture("\($0)=\"?([^\",]*)", in: line) ?? "" }.joined(separator: "|")
                    if seenMedia.insert(key).inserted { media.append(entry) }
                } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    var next = index + 1
                    while next < lines.count, lines[next].isEmpty || lines[next].hasPrefix("#") { next += 1 }
                    if next < lines.count {
                        let uri = absolute(lines[next], base)
                        if seenVariants.insert(uri).inserted { variants += [line, uri] }
                    }
                    index = next
                } else if base == first.base, line.hasPrefix("#"), line != "#EXTM3U", !line.hasPrefix("#EXT-X-I-FRAME") {
                    header.append(line)
                }
                index += 1
            }
        }
        return (["#EXTM3U"] + header + media + variants).joined(separator: "\n") + "\n"
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func json(_ path: String, params: [String: String], catalog: Catalog) async throws -> StreamJSON {
        let started = ContinuousClock.now
        defer { log("step \(path): \(Self.milliseconds(since: started)) ms") }
        let body = try await request(path, params: params.merging(["t": String(Int(Date.now.timeIntervalSince1970)),
                                                                 "tm": String(Int(Date.now.timeIntervalSince1970))]) { a, _ in a }, catalog: catalog)
        guard let data = body.data(using: .utf8), let result = try? StreamJSON(data: data) else { throw Failure.session("catalog returned invalid JSON") }
        if result["status"].string == "n" || result["error"].string.localizedCaseInsensitiveContains("Invalid User") { throw Failure.session("catalog rejected user") }
        return result
    }

    private func request(_ path: String, params: [String: String] = [:], form: [String: String]? = nil,
                         catalog: Catalog = .netflix, ajax: Bool = false) async throws -> String {
        try await requestURL(StreamTools.url(origin.absoluteString + path, params), form: form, catalog: catalog, ajax: ajax)
    }

    private func requestURL(_ url: URL, form: [String: String]? = nil, catalog: Catalog, ajax: Bool = false) async throws -> String {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = mediaHeaders
        if url.host == origin.host {
            let applicable = cookies.values.filter {
                ($0.expiresDate == nil || $0.expiresDate! > .now) && url.path.hasPrefix($0.path) && !["ott", "hd"].contains($0.name)
            }.map { "\($0.name)=\($0.value)" }
            request.setValue((applicable + ["ott=\(catalog.rawValue)", "hd=on"]).joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        if ajax { request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With") }
        if let form {
            var components = URLComponents()
            components.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpMethod = "POST"; request.httpBody = components.percentEncodedQuery?.data(using: .utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: HTTPURLResponse
        do { (data, response) = try await load(request, 512 * 1024, true) }
        catch let error as StreamFailure {
            // Some expired sessions are rejected with HTTP 403 instead of an Invalid User body.
            // Network URLErrors and failures from a CDN remain ordinary provider errors.
            if url.host == origin.host, sessionExpires > .now,
               error.message == "The video source could not be reached." { throw Failure.session("first party HTTP rejection") }
            throw error
        }
        if response.url?.host == origin.host {
            let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
                if let key = entry.key as? String { result[key] = String(describing: entry.value) }
            }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if domain == origin.host { cookies[cookie.name] = cookie }
            }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw StreamFailure("NetMirror returned invalid text.") }
        return text
    }
}
