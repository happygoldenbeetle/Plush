import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Compiles with StreamSupport.swift and NetMirrorStreamProvider.swift. Fixtures never use the network.
@main struct NetMirrorChecks {
    static func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static let movie = StreamMedia(type: "movie", id: 807, title: "Se7en", aliases: ["Se7en", "Seven"], year: 1995,
                                   language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
    static let show = StreamMedia(type: "tv", id: 119051, title: "Wednesday", aliases: ["Wednesday"], year: 2022,
                                  language: "en", countries: ["US"], anime: false, season: 1, episode: 2)

    actor Server {
        var homes = 0, polls = 0, pingCount = 0, playlistCount = 0
        var requestedEpisodes: [String] = []
        var seenPages: [String] = []
        var seenCatalogs: [String] = []
        let staleOnce: Bool
        let primeOnly: Bool
        let blocked: Bool
        let rejectOnce: Bool
        var rejected = false
        init(staleOnce: Bool = false, primeOnly: Bool = false, blocked: Bool = false, rejectOnce: Bool = false) {
            self.staleOnce = staleOnce; self.primeOnly = primeOnly; self.blocked = blocked
            self.rejectOnce = rejectOnce
        }
        func counts() -> (Int, Int, Int) { (homes, polls, pingCount) }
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
                try expect(cookie.contains("t_hash_t="), "catalog request needs issued session")
                if path.hasSuffix("/search.php") {
                    let name = param("s").lowercased()
                    let found = primeOnly && !path.contains("/pv/") ? [] :
                        name.contains("seven") || name == "se7en" ? [["id": "wrong-year", "t": "Seven"], ["id": "950149", "t": "Seven"]] :
                        name == "wednesday" ? [["id": "81231974", "t": "Wednesday"]] : []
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
                        json = ["status": "y", "type": "m", "title": "Seven", "year": param("id") == "wrong-year" ? "2019" : "1995", "episodes": [NSNull()]]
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
                    json = [["sources": [["label": "Full HD", "file": "/mobile/hls/\(param("id")).m3u8?in=\(token)"],
                                         ["label": "Mid HD", "file": "/mobile/hls/\(param("id")).m3u8?q=720p&in=\(token)"],
                                         ["label": "Low HD", "file": "/mobile/hls/\(param("id")).m3u8?q=480p&in=\(token)"]],
                             "tracks": [["kind": "captions", "file": "https://cdn.fixture/english.vtt", "label": "English"]]]]
                } else if path.hasSuffix(".m3u8") {
                    text = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",LANGUAGE=\"eng\",NAME=\"English\",DEFAULT=YES,URI=\"https://cdn.fixture/audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=400000,AUDIO=\"aac\",RESOLUTION=854x480\nhttps://cdn.fixture/video.m3u8\n"
                } else { throw StreamFailure("Unexpected fixture path: " + path) }
            }
            let data = try text.map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: json)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
            return (data, response)
        }
    }

    static func client(_ server: Server, interval: Duration = .milliseconds(2)) -> NetMirrorStreamProvider {
        NetMirrorStreamProvider(origin: URL(string: "https://netmirror.fixture")!, pollInterval: interval,
            load: { try await server.request($0, limit: $1, redirects: $2) }, verify: { source in
                try expect(source.provider == "NetMirror", "source name for the player's Show Video Source setting")
                try expect(source.headers["Cookie"] == nil, "session credentials must not reach unrelated CDN hosts")
                try expect(source.headers["User-Agent"] == NetMirrorStreamProvider.userAgent, "media header propagation")
                try expect(source.master?.contains("#EXT-X-STREAM-INF:") == true, "HLS master retained")
                var validated = source; validated.duration = 100; return validated
            })
    }

    static func main() async throws {
        let server = Server(), provider = client(server)
        async let a = provider.resolve(movie)
        async let b = provider.resolve(show)
        let (film, episode) = try await (a, b)
        try expect(film.provider == "NetMirror" && episode.provider == "NetMirror", "resolved provider identity")
        try expect(film.qualities.map(\.height) == [480, 720, 1080], "all HLS quality choices")
        try expect(film.qualities.allSatisfy { $0.master?.hasPrefix("#EXTM3U") == true }, "quality roots retain complete audio masters")
        try expect(film.subtitles.first?.language == "en", "caption language inference")
        let counts = await server.counts(), snapshots = await server.snapshots()
        try expect(counts.0 == 1 && counts.2 == 1, "concurrent resolutions reuse one session")
        try expect(snapshots.0.contains("950149") && snapshots.0.contains("wed-1-2") && !snapshots.0.contains("wrong-season"), "movie and requested episode IDs")
        try expect(snapshots.1 == ["1", "2"], "episode pagination")
        _ = try await provider.resolve(movie)
        let reused = await server.counts()
        try expect(reused.0 == 1, "subsequent resolutions reuse the issued session")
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
        try expect(movie.providers == ["NetMirror", "VixSrc", "MovieBox"], "preferred source order")
        var mismatched = movie; mismatched.year = 2019
        let details = try StreamJSON(data: Data(#"{"title":"Seven","type":"m","year":"1995"}"#.utf8))
        try expect(!NetMirrorStreamProvider.matches(details, media: mismatched), "wrong year release rejected")
        print("PASS: native session bootstrap, concurrency/reuse, renewal, catalog fallback, exact title/year, TV season mapping/pagination, cancellation, headers, captions, HLS qualities and provider identity")

        if CommandLine.arguments.contains("--live") {
            let native = NetMirrorStreamProvider.shared
            for target in [movie, show] {
                let source = try await native.resolve(target)
                try expect(source.provider == "NetMirror" && source.master != nil && source.duration > 300, "live source validation")
                // Exercise each root without session cookies, as the native relay's quality menu does.
                for quality in source.qualities {
                    let text = try await StreamTools.text(quality.url, headers: quality.headers)
                    try expect(text.hasPrefix("#EXTM3U") && !text.contains("unknown::"), "live quality playlist")
                }
                print("PASS LIVE: \(target.title) S\(target.season)E\(target.episode), provider=\(source.provider), duration=\(Int(source.duration)), qualities=\(source.qualities.map(\.height)), subtitles=\(source.subtitles.count); media probe limited to 1024 bytes")
            }
        }
    }
}
