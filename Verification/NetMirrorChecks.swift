import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Compiles with StreamSupport.swift and NetMirrorStreamProvider.swift. Fixtures never use the network.
@main struct NetMirrorChecks {
    final class SessionCache: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var removals = 0
        var clearCount: Int { lock.withLock { removals } }
        var store: NetMirrorSessionStore {
            NetMirrorSessionStore(read: { [self] in lock.withLock { data } },
                                  write: { [self] value in lock.withLock { data = value; if value == nil { removals += 1 } } })
        }
        func expire() throws {
            try lock.withLock {
                var saved = try JSONSerialization.jsonObject(with: data!) as! [String: Any]
                saved["expires"] = Date.now.addingTimeInterval(-1).timeIntervalSinceReferenceDate
                data = try JSONSerialization.data(withJSONObject: saved)
            }
        }
    }
    static func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static let movie = StreamMedia(type: "movie", id: 807, title: "Se7en", aliases: ["Se7en", "Seven"], year: 1995,
                                   language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
    static let show = StreamMedia(type: "tv", id: 119051, title: "Wednesday", aliases: ["Wednesday"], year: 2022,
                                  language: "en", countries: ["US"], anime: false, season: 1, episode: 2)

    actor Server {
        var homes = 0, polls = 0, pingCount = 0, playlistCount = 0
        var masterReads = 0
        var requestedEpisodes: [String] = []
        var seenPages: [String] = []
        var seenCatalogs: [String] = []
        let staleOnce: Bool
        let primeOnly: Bool
        let blocked: Bool
        let rejectOnce: Bool
        let rejectedTokens: Set<String>
        let cdnQualities: Bool
        let titleLookup: (title: String, query: String, year: String)?
        var rejected = false
        init(staleOnce: Bool = false, primeOnly: Bool = false, blocked: Bool = false, rejectOnce: Bool = false,
             rejectedTokens: Set<String> = [], cdnQualities: Bool = false,
             titleLookup: (title: String, query: String, year: String)? = nil) {
            self.staleOnce = staleOnce; self.primeOnly = primeOnly; self.blocked = blocked
            self.rejectOnce = rejectOnce
            self.rejectedTokens = rejectedTokens
            self.cdnQualities = cdnQualities
            self.titleLookup = titleLookup
        }
        func counts() -> (Int, Int, Int) { (homes, polls, pingCount) }
        func masterCount() -> Int { masterReads }
        func snapshots() -> ([String], [String], [String]) { (requestedEpisodes, seenPages, seenCatalogs) }

        func request(_ request: URLRequest, limit: Int, redirects: Bool) throws -> (Data, HTTPURLResponse) {
            let url = request.url!, path = url.path
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func param(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
            try expect(request.value(forHTTPHeaderField: "User-Agent") == NetMirrorStreamProvider.userAgent, "provider user agent")
            try expect(limit <= 512 * 1024, "bounded metadata requests")
            var fields: [String: String] = [:]
            var text: String?
            var json: Any = [:]
            var status = 200
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if url.host == "userver.netmirror.fixture" {
                try expect(!redirects && param("token") == "fixture-hash", "handshake must not follow ad redirect")
                try expect(request.value(forHTTPHeaderField: "Cookie") == nil, "no session cookie on handshake host")
                pingCount += 1
                status = 301; fields["Location"] = "https://ads.invalid/never-follow"
                text = ""
            } else if path == "/mobile/home" {
                homes += 1
                fields["Set-Cookie"] = "addhash=fixture-hash; Path=/"
                text = blocked ? "<title>Just a moment</title>" : "<body data-addhash=\"fixture-hash\"><script>var Qury=\"token\"; var Vsite2=\"userver\";</script>"
            } else if path == "/mobile/verify2.php" {
                try expect(request.httpMethod == "POST", "session verification POST")
                try expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self) == "verify=fixture-hash", "form encoding")
                try expect(cookie.contains("addhash=fixture-hash"), "bootstrap cookie retained")
                polls += 1
                let ready = polls % 2 == 0
                json = ["statusup": ready ? "All Done" : "Waiting for your ads click."]
                if ready { fields["Set-Cookie"] = "t_hash_t=session\(homes)::valid; Max-Age=43200; Path=/" }
            } else {
                if !path.hasSuffix(".m3u8") { try expect(cookie.contains("t_hash_t="), "catalog request needs issued session") }
                if rejectedTokens.contains(where: { cookie.contains("t_hash_t=\($0);") }) {
                    json = ["status": "n", "error": "Invalid User"]
                } else if path.hasSuffix("/search.php") {
                    let name = param("s").lowercased()
                    // A failed literal query must not cancel its useful punctuation variant.
                    if let titleLookup, param("s") == titleLookup.title { throw StreamFailure("Literal search unavailable") }
                    let found: [[String: String]]
                    if let titleLookup { found = name == titleLookup.query.lowercased() ? [["id": "950149", "t": titleLookup.query]] : [] }
                    else {
                        found = primeOnly && !path.contains("/pv/") ? [] :
                            name.contains("seven") || name == "se7en" ? [["id": "wrong-year", "t": "Seven"], ["id": "950149", "t": "Seven"]] :
                            name == "wednesday" ? [["id": "81231974", "t": "Wednesday"]] : []
                    }
                    json = ["status": "y", "searchResult": found]
                } else if path.hasSuffix("/post.php") {
                    if rejectOnce && !rejected {
                        rejected = true
                        throw StreamFailure("The video source could not be reached.")
                    }
                    if param("id") == "81231974" {
                        json = ["status": "y", "type": "t", "title": "Wednesday", "year": "2022",
                                "season": [["s": "1", "id": "season-one"], ["s": "2", "id": "season-two"]],
                                "episodes": [["s": "S2", "ep": "E2", "id": "wrong-season"]]]
                    } else {
                        json = ["status": "y", "type": "m", "title": titleLookup?.query ?? "Seven", "year": param("id") == "wrong-year" ? "2019" : titleLookup?.year ?? "1995", "episodes": [NSNull()]]
                    }
                } else if path.hasSuffix("/episodes.php") {
                    try expect(param("s") == "season-one" && param("series") == "81231974", "season mapping")
                    let page = param("page")
                    seenPages.append(page)
                    json = ["status": "y", "episodes": [["s": "S1", "ep": page == "1" ? "E1" : "E2",
                                                               "id": page == "1" ? "wed-1-1" : "wed-1-2"]],
                            "nextPageShow": page == "1" ? 1 : 0]
                } else if path.hasSuffix("/playlist.php") {
                    playlistCount += 1; requestedEpisodes.append(param("id")); seenCatalogs.append(cookie)
                    let token = staleOnce && playlistCount == 1 ? "unknown::kp" : "session\(homes)::valid"
                    let prefix = cdnQualities ? "https://cdn.fixture" : ""
                    json = [["sources": [["label": "Full HD", "file": "\(prefix)/mobile/hls/\(param("id")).m3u8?in=\(token)"],
                                         ["label": "Mid HD", "file": "\(prefix)/mobile/hls/\(param("id")).m3u8?q=720p&in=\(token)"],
                                         ["label": "Low HD", "file": "\(prefix)/mobile/hls/\(param("id")).m3u8?q=480p&in=\(token)"]],
                             "tracks": [["kind": "captions", "file": "https://cdn.fixture/english.vtt", "label": "English"]]]]
                } else if path.hasSuffix(".m3u8") {
                    masterReads += 1
                    let audio = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",LANGUAGE=\"eng\",NAME=\"English\",DEFAULT=YES,URI=\"https://cdn.fixture/audio.m3u8\"\n"
                    let size = param("q") == "720p" ? "1280x720" : param("q") == "480p" ? "854x480" : "1920x1080"
                    text = audio + (url.host == "netmirror.fixture" && param("q").isEmpty && !cookie.contains("hd=on") ? "" : "#EXT-X-STREAM-INF:BANDWIDTH=1000000,AUDIO=\"aac\",RESOLUTION=\(size)\nhttps://cdn.fixture/video-\(size).m3u8\n")
                } else { throw StreamFailure("Unexpected fixture path: " + path) }
            }
            let data = try text.map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: json)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
            return (data, response)
        }
    }

    static func client(_ server: Server, interval: Duration = .milliseconds(2), store: NetMirrorSessionStore = .transient,
                       broker: @escaping @Sendable () async -> Data? = { nil }, brokerRetryDelay: TimeInterval = 10) -> NetMirrorStreamProvider {
        NetMirrorStreamProvider(origin: URL(string: "https://netmirror.fixture")!, pollInterval: interval,
            store: store, brokerRetryDelay: brokerRetryDelay, broker: broker,
            load: { try await server.request($0, limit: $1, redirects: $2) }, verify: { source in
                try expect(source.provider == "NetMirror", "source name for the player's Show Video Source setting")
                try expect(source.headers["Cookie"] == nil, "session credentials must not reach unrelated CDN hosts")
                try expect(source.headers["User-Agent"] == NetMirrorStreamProvider.userAgent, "media header propagation")
                try expect(source.master?.contains("#EXT-X-STREAM-INF:") == true, "HLS master retained")
                var validated = source; validated.duration = 100; return validated
            })
    }

    actor Broker {
        private var responses: [Data?]
        private(set) var calls = 0
        init(_ responses: [Data?]) { self.responses = responses }
        func fetch() -> Data? { calls += 1; return responses.isEmpty ? nil : responses.removeFirst() }
    }

    static func session(_ data: Data, token: String) throws -> Data {
        var saved = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var cookies = saved["cookies"] as! [[String: Any]]
        for index in cookies.indices where cookies[index]["name"] as? String == "t_hash_t" { cookies[index]["value"] = token }
        saved["cookies"] = cookies
        return try JSONSerialization.data(withJSONObject: saved)
    }

    /// One MPEG-TS packet opening a PES with the given stream id and 90 kHz PTS.
    static func tsPacket(stream: UInt8, pts: Int64, adaptation: Bool = false) -> [UInt8] {
        var packet: [UInt8] = [0x47, 0x41, 0x00, adaptation ? 0x30 : 0x10]
        if adaptation { packet += [7, 0x50, 0, 0, 0, 0, 0, 0] }
        packet += [0, 0, 1, stream, 0, 0, 0x80, 0x80, 5,
                   UInt8(0x21 | ((pts >> 29) & 0x0E)), UInt8((pts >> 22) & 0xFF), UInt8(0x01 | ((pts >> 14) & 0xFE)),
                   UInt8((pts >> 7) & 0xFF), UInt8(0x01 | ((pts << 1) & 0xFE))]
        return packet + [UInt8](repeating: 0xFF, count: 188 - packet.count)
    }

    static func main() async throws {
        // Subtitle alignment reads the video's first timestamp, past a fake image header and an audio packet.
        let fake = [UInt8](repeating: 0x89, count: 40)
        let segment = Data(fake + tsPacket(stream: 0xC0, pts: 120_000) + tsPacket(stream: 0xE0, pts: 126_000, adaptation: true)
                           + tsPacket(stream: 0xE0, pts: 129_600))
        try expect(StreamTools.firstPTS(segment) == 126_000, "video PTS read from segment start")
        try expect(StreamTools.firstPTS(Data(tsPacket(stream: 0xC0, pts: 900_000) + tsPacket(stream: 0xBD, pts: 1) + tsPacket(stream: 0xBD, pts: 1))) == 900_000, "audio PTS used without video")
        try expect(StreamTools.firstPTS(Data("#EXTM3U not media".utf8)) == nil, "non-TS yields no PTS")
        try expect(StreamTools.firstPTS(Data(tsPacket(stream: 0xE0, pts: 8_589_934_591) + tsPacket(stream: 0xE0, pts: 0) + tsPacket(stream: 0xE0, pts: 0))) == 8_589_934_591, "33-bit PTS")
        let cues = (1...12).map { "\($0)\n00:00:\(String(format: "%02d", $0)),000 --> 00:00:\(String(format: "%02d", $0)),900\nLine \($0)" }.joined(separator: "\n\n")
        let vtt = try StreamPlaylist.webVTT(cues, start: 126_000)
        try expect(vtt.hasPrefix("WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:126000\n\n00:00:01.000 --> 00:00:01.900"), "sidecar mapped to the video's start")
        try expect(StreamPlaylist.remap(try StreamPlaylist.webVTT(cues), start: 900_000).contains("MPEGTS:900000\n\n00:00:01.000"), "saved subtitles remapped")
        print("PASS: subtitle clock alignment reads segment start timestamps")
        for (title, query, year) in [("(500) Days of Summer", "500 Days of Summer", 2009), ("Spider-Man", "Spider Man", 2002)] {
            let target = StreamMedia(type: "movie", id: 1, title: title, aliases: [title], year: year,
                                     language: "en", countries: [], anime: false, season: 1, episode: 1)
            let server = Server(titleLookup: (title, query, String(year)))
            let source = try await client(server).resolve(target)
            try expect(source.provider == "NetMirror", "native search survives failed original and resolves cleaned query: " + title)
        }
        let server = Server(), provider = client(server)
        async let a = provider.resolve(movie)
        async let b = provider.resolve(show)
        let (film, episode) = try await (a, b)
        try expect(film.provider == "NetMirror" && episode.provider == "NetMirror", "resolved provider identity")
        try expect(film.qualities.map(\.height) == [480, 720, 1080], "all HLS quality choices")
        try expect(film.qualities.first(where: { $0.height == 720 })?.master?.hasPrefix("#EXTM3U") == true, "selected quality retains complete audio master")
        // Every quality's playlist loads alongside the starting one, so Auto can move between them.
        try expect(film.qualities.allSatisfy { $0.master?.hasPrefix("#EXTM3U") == true }, "every quality master loaded together")
        try expect((film.master ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }.count >= 2,
                   "Auto playlist lists more than the starting quality")
        try expect(film.subtitles.first?.language == "en", "caption language inference")
        let counts = await server.counts(), snapshots = await server.snapshots()
        try expect(counts.0 == 1 && counts.2 == 1, "concurrent resolutions reuse one session")
        let reads = await server.masterCount()
        // Two playbacks with three qualities each, all fetched together for Auto.
        try expect(reads == 6, "every quality root read once per playback")
        let fhd = film.qualities.first { $0.height == 1080 }!
        try expect(fhd.headers["Cookie"] == "hd=on", "lazy first-party FHD root retains the HD preference without session credentials")
        var qualityRequest = URLRequest(url: fhd.url); qualityRequest.allHTTPHeaderFields = fhd.headers
        let fhdRoot = try await server.request(qualityRequest, limit: 512 * 1024, redirects: true)
        try expect(String(decoding: fhdRoot.0, as: UTF8.self).contains("RESOLUTION=1920x1080"), "selecting FHD must return a video variant rather than audio only")
        qualityRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        let brokenRoot = try await server.request(qualityRequest, limit: 512 * 1024, redirects: true)
        try expect(!String(decoding: brokenRoot.0, as: UTF8.self).contains("#EXT-X-STREAM-INF:"), "fixture reproduces the missing-HD-preference regression")
        let cdnSource = try await client(Server(cdnQualities: true)).resolve(movie)
        try expect(cdnSource.headers["Cookie"] == nil && cdnSource.qualities.allSatisfy { $0.headers["Cookie"] == nil }, "HD preference and session cookies stay off foreign CDN quality roots")
        try expect(snapshots.0.contains("950149") && snapshots.0.contains("wed-1-2") && !snapshots.0.contains("wrong-season"), "movie and requested episode IDs")
        try expect(snapshots.1 == ["1", "2"], "episode pagination")
        _ = try await provider.resolve(movie)
        let reused = await server.counts()
        try expect(reused.0 == 1, "subsequent resolutions reuse the issued session")
        let cache = SessionCache(), cachedServer = Server()
        let warming = client(cachedServer, interval: .milliseconds(5), store: cache.store)
        await warming.prepareSession()
        _ = try await warming.resolve(movie)
        let warmed = await cachedServer.counts()
        try expect(warmed.0 == 1, "preparation and playback share the same verification")
        let cloudData = cache.store.read()!
        let guestURL = URL(string: "https://plush-fixture.workers.dev/v1/session")!
        let guestSession = await NetMirrorSessionBroker.fetch(url: guestURL, load: { request, limit, redirects in
            try expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil, "guest broker never requires or sends account credentials")
            try expect(limit == 32 * 1024 && !redirects, "guest broker response is bounded and never follows redirects")
            return (cloudData, HTTPURLResponse(url: guestURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        })
        try expect(guestSession == cloudData, "guest fetch returns a prepared session without any AccountSync dependency")
        let slowGuestStart = Date.now
        let slowGuest = await NetMirrorSessionBroker.fetch(url: guestURL, timeout: .milliseconds(20), load: { _, _, _ in
            try await Task.sleep(for: .seconds(10))
            throw StreamFailure()
        })
        try expect(slowGuest == nil && Date.now.timeIntervalSince(slowGuestStart) < 0.5, "slow guest broker is cancelled promptly for native fallback")
        let cloudServer = Server(), cloudCache = SessionCache()
        _ = try await client(cloudServer, store: cloudCache.store, broker: { cloudData }).resolve(movie)
        let cloudCounts = await cloudServer.counts()
        try expect(cloudCounts.0 == 0 && cloudCache.store.read() != nil, "cloud prepared session skips device verification and persists locally")
        let invalidCloud = Server()
        _ = try await client(invalidCloud, broker: { Data("{}".utf8) }).resolve(movie)
        let invalidCloudCounts = await invalidCloud.counts()
        try expect(invalidCloudCounts.0 == 1, "invalid cloud data falls back to native preparation")
        let rejectedCloud = Server(rejectOnce: true)
        _ = try await client(rejectedCloud, broker: { cloudData }).resolve(movie)
        let rejectedCloudCounts = await rejectedCloud.counts()
        try expect(rejectedCloudCounts.0 == 1, "a rejected cloud session renews on device instead of fetching the rejected cloud session again")

        let oldSession = try session(cloudData, token: "revoked"), newSession = try session(cloudData, token: "fresh-cloud")
        let recoveryCache = SessionCache(); recoveryCache.store.write(oldSession)
        let recoveryServer = Server(rejectedTokens: ["revoked"]), recoveryBroker = Broker([newSession])
        _ = try await client(recoveryServer, store: recoveryCache.store, broker: { await recoveryBroker.fetch() })
            .resolve(movie, allowLocalVerification: false)
        let recoveryCounts = await recoveryServer.counts(), recoveryCalls = await recoveryBroker.calls
        try expect(recoveryCounts.0 == 0 && recoveryCalls == 1, "rejected Keychain session recovers through the Worker without device verification")

        let replayServer = Server(blocked: true, rejectedTokens: ["revoked"]), replayBroker = Broker([oldSession, oldSession])
        let replay = client(replayServer, broker: { await replayBroker.fetch() }, brokerRetryDelay: 0)
        let fastStart = Date.now
        do { _ = try await replay.resolve(movie, allowLocalVerification: false); throw StreamFailure("replayed rejected cloud session") }
        catch let error as StreamFailure { try expect(error.message != "replayed rejected cloud session", "rejected cloud cannot resolve again") }
        try expect(Date.now.timeIntervalSince(fastStart) < 0.5, "automatic playback does not wait for native verification")
        try await Task.sleep(for: .milliseconds(20))
        let replayCalls = await replayBroker.calls
        try expect(replayCalls == 2, "rejected Worker session is checked once more, not replayed or fetched in a loop")

        let retryServer = Server(blocked: true), retryBroker = Broker([nil, newSession])
        let retry = client(retryServer, broker: { await retryBroker.fetch() }, brokerRetryDelay: 0)
        do { _ = try await retry.resolve(movie, allowLocalVerification: false); throw StreamFailure("missing session unexpectedly resolved") }
        catch let error as StreamFailure { try expect(error.message != "missing session unexpectedly resolved", "missing cloud uses background preparation") }
        try await Task.sleep(for: .milliseconds(20))
        _ = try await retry.resolve(movie, allowLocalVerification: false)
        let retryCalls = await retryBroker.calls
        try expect(retryCalls == 2, "a failed Worker fetch is retried later in the same app instance")
        _ = try await client(cachedServer, store: cache.store).resolve(movie)
        let restored = await cachedServer.counts()
        try expect(restored.0 == 1, "restored session skips verification after a provider/app restart")
        let revoked = Server(rejectOnce: true)
        _ = try await client(revoked, store: cache.store).resolve(movie)
        let revokedCounts = await revoked.counts()
        try expect(revokedCounts.0 == 1 && cache.clearCount == 1, "rejected restored session is removed and renewed instead of replayed")
        try cache.expire()
        _ = try await client(cachedServer, store: cache.store).resolve(movie)
        let expired = await cachedServer.counts()
        try expect(expired.0 == 2, "expired persisted session must renew")
        let sharedWarmServer = Server(), sharedWarm = client(sharedWarmServer, interval: .milliseconds(50))
        await sharedWarm.prepareSession()
        let cancelWaiting = Task { try await sharedWarm.resolve(movie) }
        try await Task.sleep(for: .milliseconds(20)); cancelWaiting.cancel()
        do { _ = try await cancelWaiting.value; throw StreamFailure("cancelled preparation waiter succeeded") }
        catch is CancellationError {}
        let automaticStart = Date.now
        do { _ = try await sharedWarm.resolve(movie, allowLocalVerification: false); throw StreamFailure("automatic playback waited for a cold session") }
        catch let error as StreamFailure { try expect(error.message != "automatic playback waited for a cold session", "automatic playback yields while native preparation is active") }
        try expect(Date.now.timeIntervalSince(automaticStart) < 0.5, "background verification does not block fallback providers")
        _ = try await sharedWarm.resolve(movie)
        let warmAfterCancel = await sharedWarmServer.counts()
        try expect(warmAfterCancel.0 == 1, "cancelling a player must not restart app session preparation")
        let stale = Server(staleOnce: true)
        _ = try await client(stale).resolve(movie)
        let renewed = await stale.counts()
        try expect(renewed.0 == 2, "placeholder media requires one fresh session")
        let rejected = Server(rejectOnce: true)
        _ = try await client(rejected).resolve(movie)
        let rejectedCounts = await rejected.counts()
        try expect(rejectedCounts.0 == 2, "HTTP rejected sessions renew once")
        let prime = Server(primeOnly: true)
        _ = try await client(prime).resolve(movie)
        let primeRequests = await prime.snapshots()
        try expect(primeRequests.2.first?.contains("ott=pv") == true, "catalog fallback cookie")
        let blocked = Server(blocked: true)
        do { _ = try await client(blocked).resolve(movie); throw StreamFailure("accepted a challenge page") }
        catch let error as StreamFailure { try expect(error.message != "accepted a challenge page", "HTML verification is not a source") }
        let cancelServer = Server(), cancellable = client(cancelServer, interval: .seconds(10))
        let pending = Task { try await cancellable.resolve(movie) }
        try await Task.sleep(for: .milliseconds(100))
        let started = Date.now; pending.cancel()
        do { _ = try await pending.value; throw StreamFailure("cancellation ignored") }
        catch is CancellationError {}
        try expect(Date.now.timeIntervalSince(started) < 0.5, "cancel interrupts session waiting")
        try expect(movie.providers == ["NetMirror", "VixSrc", "MovieBox", "VidSrc"], "preferred source order")
        var mismatched = movie; mismatched.year = 2019
        let details = try StreamJSON(data: Data(#"{"title":"Seven","type":"m","year":"1995"}"#.utf8))
        try expect(!NetMirrorStreamProvider.matches(details, media: mismatched), "wrong year release rejected")
        let low = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"English\",LANGUAGE=\"en\",URI=\"a/en.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=1280x720,AUDIO=\"aud\"\nv/720.m3u8\n"
        let high = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"English\",LANGUAGE=\"en\",URI=\"a/en.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1920x1080,AUDIO=\"aud\"\nv/1080.m3u8\n"
        let combined = NetMirrorStreamProvider.combinedMaster([(URL(string: "https://cdn.fixture/720/root.m3u8")!, low),
                                                               (URL(string: "https://cdn.fixture/1080/root.m3u8")!, high)])
        let combinedLines = combined.components(separatedBy: "\n")
        try expect(combinedLines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }.count == 2, "combined playlist lists every quality")
        try expect(combinedLines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.count == 1, "shared audio listed once")
        try expect(combinedLines.contains("https://cdn.fixture/720/v/720.m3u8") && combinedLines.contains("https://cdn.fixture/1080/v/1080.m3u8"),
                   "each quality resolved against its own root")
        try expect(combinedLines.firstIndex(of: "https://cdn.fixture/720/v/720.m3u8")! < combinedLines.firstIndex(of: "https://cdn.fixture/1080/v/1080.m3u8")!,
                   "starting quality listed first")
        try expect(combinedLines.contains("#EXT-X-VERSION:3"), "first root's header kept")
        var abroad = movie; abroad.year = 1997
        try expect(NetMirrorStreamProvider.matches(details, media: abroad), "release two years apart accepted")
        try expect(!NetMirrorStreamProvider.matches(details, media: abroad, yearsOff: 0), "exact year preferred")
        print("PASS: prepared/persisted sessions, restart reuse, expiry, independent cancellation, lazy quality roots, renewal, matching, episode mapping, headers, captions and provider identity")

        // A cloud session must work from this different network without silently renewing here.
        if let option = CommandLine.arguments.firstIndex(of: "--cloud-session"), CommandLine.arguments.count > option + 1 {
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[option + 1]))
            let imported = NetMirrorStreamProvider(store: NetMirrorSessionStore(read: { data }, write: { _ in }), load: { request, limit, redirects in
                if request.url?.path == "/mobile/home" { throw StreamFailure("Cloud session rejected: device verification was required") }
                return try await StreamHTTP.load(request, limit: limit, followRedirects: redirects)
            })
            var targets = [movie, show]
            if CommandLine.arguments.contains("--include-carrie") {
                targets.append(StreamMedia(type: "tv", id: 0, title: "Carrie", aliases: ["Carrie"], year: 0,
                                           language: "en", countries: [], anime: false, season: 1, episode: 1))
            }
            for target in targets {
                let started = Date.now
                let source = try await imported.resolve(target)
                try expect(source.duration > 300, "cloud session returned playable HLS")
                print("PASS CLOUD: \(target.title) resolution=\(String(format: "%.2f", Date.now.timeIntervalSince(started))) seconds, duration=\(Int(source.duration)); no device bootstrap; only 1024 media bytes")
            }
        }

        if CommandLine.arguments.contains("--live") {
            let liveCache = SessionCache()
            let native = NetMirrorStreamProvider(store: liveCache.store)
            let coldStart = Date.now
            await native.prepareSession()
            for target in [movie, show] {
                let started = Date.now
                let source = try await native.resolve(target)
                let elapsed = Date.now.timeIntervalSince(started)
                try expect(source.provider == "NetMirror" && source.master != nil && source.duration > 300, "live source validation")
                // Exercise each root without session cookies, as the native relay's quality menu does.
                for quality in source.qualities {
                    let text = try await StreamTools.text(quality.url, headers: quality.headers)
                    try expect(text.hasPrefix("#EXTM3U") && !text.contains("unknown::"), "live quality playlist")
                }
                print("PASS LIVE: \(target.title) S\(target.season)E\(target.episode), resolution=\(String(format: "%.2f", elapsed)) seconds, provider=\(source.provider), duration=\(Int(source.duration)), qualities=\(source.qualities.map(\.height)), subtitles=\(source.subtitles.count); media probe limited to 1024 bytes")
            }
            let restoredProvider = NetMirrorStreamProvider(store: liveCache.store)
            let restart = Date.now
            _ = try await restoredProvider.resolve(movie)
            print("PASS LIVE: restored session movie resolution=\(String(format: "%.2f", Date.now.timeIntervalSince(restart))) seconds; total probe time=\(String(format: "%.2f", Date.now.timeIntervalSince(coldStart))) seconds")
        }
    }
}
