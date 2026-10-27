import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@main struct NetMirrorCDNChecks {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static let movie = StreamMedia(type: "movie", id: 807, title: "Se7en", aliases: ["Seven"], year: 1995,
                                   language: "en", countries: [], anime: false, season: 1, episode: 1)
    static let show = StreamMedia(type: "tv", id: 119051, title: "Wednesday", aliases: ["Wednesday"], year: 2022,
                                  language: "en", countries: [], anime: false, season: 1, episode: 2)

    actor Server {
        enum Mode { case normal, htmlVideo, midstreamError, noMatch, missingAudio, slow, punctuation }
        let mode: Mode
        var requests: [URL] = []
        init(_ mode: Mode = .normal) { self.mode = mode }
        func fetch(_ request: URLRequest, _ limit: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            requests.append(url)
            if mode == .slow { try await Task.sleep(for: .seconds(10)) }
            try require(request.value(forHTTPHeaderField: "Cookie") == nil, "no cloud or browser credentials")
            try require(request.value(forHTTPHeaderField: "User-Agent") == NetMirrorCDNProvider.userAgent, "app headers")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func param(_ name: String) -> String { query.first(where: { $0.name == name })?.value ?? "" }
            var status = 200, body = "", data: Data?
            func json(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self) }
            if url.path.hasSuffix("checknewtv.php") {
                body = try json(["token_hash": Data("https://api.fixture".utf8).base64EncodedString()])
            } else if url.path.hasPrefix("/newtv/") && url.path.hasSuffix(".php") {
                try require(request.value(forHTTPHeaderField: "X-Requested-With") == "NetmirrorNewTV v1.0", "NewTV headers")
                try require(request.value(forHTTPHeaderField: "Ott") != nil, "catalog header")
                if url.path.hasSuffix("search.php") {
                    let items: [[String: String]] = mode == .punctuation ? (param("s") == "500 Days of Summer" ? [["id": "1770000925", "t": "500 Days of Summer"]] : []) : mode == .noMatch ? [] : param("s") == "Wednesday"
                        ? [["id": "81231974", "t": "Wednesday"]]
                        : param("s") == "Seven" ? [["id": "1000", "t": "Seven"], ["id": "950149", "t": "Seven"]] : []
                    body = try json(["status": "y", "searchResult": items])
                } else if url.path.hasSuffix("post.php") {
                    if mode == .punctuation {
                        body = try json(["title": "500 Days of Summer", "type": "m", "year": "2009", "main_id": "1770000925"])
                    } else if param("id") == "81231974" {
                        body = try json(["title": "Wednesday", "type": "t", "year": "2022",
                                         "season": [["s": "Season 1 (8 EP)", "id": "81231975", "selected": false],
                                                    ["s": "Season 2 (8 EP)", "id": "81435630", "selected": true]],
                                         "episodes": [["id": "81662172", "ep": "2", "info": ["E2", "S2", "61m"]]]])
                    } else {
                        body = try json(["title": "Seven", "type": "m", "year": param("id") == "1000" ? "2019" : "1995", "main_id": param("id")])
                    }
                } else if url.path.hasSuffix("episodes.php") {
                    try require(param("id") == "81231975", "requested season, not latest season")
                    let page = param("page")
                    body = try json(["episodes": [["id": page == "1" ? "81257204" : "81257205", "ep": page == "1" ? "1" : "2", "info": [page == "1" ? "E1" : "E2", "S1"]]],
                                     "nextPageShow": page == "1" ? 1 : 0])
                }
            } else if url.path.hasPrefix("/newtv/hls/") {
                let id = url.deletingPathExtension().lastPathComponent
                try require(id != "1000" && id != "81662172", "wrong year or episode never reaches media")
                body = "#EXTM3U\n#EXT-X-VERSION:3\n"
                let gateway = id == "81257205" ? "/s26.cdn.fixture" : ""
                for (index, lang) in ["eng", "hin"].enumerated() {
                    body += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",NAME=\"\(lang)\",LANGUAGE=\"\(lang)\",DEFAULT=\(index == 0 ? "YES" : "NO"),URI=\"https://cdn.fixture\(gateway)/files/\(id)/a/\(index)/\(index).m3u8\"\n"
                }
                body += "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"English [CC]\",LANGUAGE=\"en.[CC]\",DEFAULT=NO,URI=\"https://sub.fixture/subs/\(id)/en.m3u8\"\n"
                body += "#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,AUDIO=\"aac\"\nhttps://dummy.fixture/files/220884/720p/720p.m3u8?in=unknown::kp::t\n"
            } else if url.path.contains("/a/") {
                if mode == .missingAudio { status = 404; body = "missing" }
                else {
                    body = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:11\n#EXT-X-MEDIA-SEQUENCE:0\n"
                    for index in 0..<40 { body += "#EXTINF:10.0,\n4333_\(String(format: "%03d", index)).js\n" }
                    body += "#EXT-X-ENDLIST\n"
                }
            } else if url.path.hasSuffix(".jpg") {
                try require(limit == 1024 && request.value(forHTTPHeaderField: "Range") == "bytes=0-1023", "bounded video probes")
                let index = Int(url.deletingPathExtension().lastPathComponent.split(separator: "_").last ?? "")!
                if url.path.contains("/480p/") || index >= 39 { status = 404; body = "missing" }
                else if mode == .midstreamError && index >= 38 { status = 503; body = "unavailable" }
                else if mode == .htmlVideo { body = "<h1>Only Valid Users Allowed</h1>" }
                else {
                    status = 206
                    var bytes = [UInt8](repeating: 0, count: 1024)
                    for offset in stride(from: 0, to: 1024, by: 188) { bytes[offset] = 0x47 }
                    data = Data(bytes)
                }
            } else { throw StreamFailure("Unexpected fixture URL " + url.path) }
            return (data ?? Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        func snapshot() -> [URL] { requests }
    }

    static func provider(_ server: Server) -> NetMirrorCDNProvider {
        NetMirrorCDNProvider(api: URL(string: "https://api.fixture")!, discovery: [URL(string: "https://discover.fixture")!],
                            load: { try await server.fetch($0, $1) })
    }

    static func checks() async throws {
        let punctuation = Server(.punctuation)
        let summer = StreamMedia(type: "movie", id: 19913, title: "(500) Days of Summer", aliases: ["(500) Days of Summer"], year: 2009,
                                  language: "en", countries: [], anime: false, season: 1, episode: 1)
        try require(await provider(punctuation).isAvailable(summer), "CDN search resolves punctuation alternative")
        let server = Server(), cdn = provider(server)
        let wrapped = NetMirrorStreamProvider(broker: { fatalError("new resolver must not request a cloud session") }, reconstructed: cdn)
        await wrapped.prepareSession()
        let source = try await wrapped.resolve(movie, allowLocalVerification: false)
        try require(source.provider == "NetMirror" && source.hls, "existing NetMirror player identity")
        try require(source.qualities.map(\.height) == [720, 1080], "only verified qualities exposed")
        try require(source.duration == 390, "video end probed independently of audio count")
        try require(source.hasNativeEnglishSubtitles, "original English subtitles retained")
        for quality in source.qualities {
            let master = quality.master!
            try require(master.contains("LANGUAGE=\"hin\"") && master.contains("LANGUAGE=\"eng\""), "multiple audio tracks preserved")
            try require(!master.contains("unknown::") && !master.contains("220884"), "dummy video never returned")
            let rewritten = try StreamPlaylist.rewrite(master, base: quality.url) { url, _ in
                if let generated = source.playlists[url] {
                    let count = generated.components(separatedBy: .newlines).filter { $0.hasPrefix("#EXTINF:") }.count
                    try require(count == (url.path.contains("video") ? 39 : 40), "relay child playlist available without HTTP")
                }
                return "http://127.0.0.1/resource"
            }
            try require(rewritten.contains("http://127.0.0.1/resource"), "generated master rewrites through native relay")
        }
        let tv = try await cdn.resolve(show)
        try require(tv.master?.contains("81257205") == true, "requested TV episode ID retained")
        let requests = await server.snapshot()
        try require(requests.filter { $0.path.hasSuffix("checknewtv.php") }.count == 1, "discovery reused")
        try require(!requests.contains { $0.host == "dummy.fixture" || $0.host == "plush.invalid" }, "dummy and generated playlists never fetched")

        // A complete offline graph must consume embedded children instead of fetching virtual URLs.
        let planner = DownloadPlanner(fetch: { _, _ in throw StreamFailure("unexpected playlist network fetch") })
        let plan = try await planner.build(source: source, height: 1080, audioLanguage: "hi", subtitles: false)
        try require(plan.height == 1080 && plan.resources.filter { $0.track == .video }.count == 39, "generated video downloads at requested quality")
        try require(plan.resources.filter { $0.track == .audio }.count == 40, "selected audio downloads")
        try require(plan.resources.filter { $0.track == .audio }.allSatisfy { $0.url.path.contains("/a/1/") }, "Hindi audio selection")
        try require(plan.resources.allSatisfy { $0.headers["Cookie"] == nil && $0.headers["Referer"] == "https://net52.cc/" }, "download CDN headers")
        for mode in [Server.Mode.htmlVideo, .midstreamError, .missingAudio] {
            do { _ = try await provider(Server(mode)).resolve(movie); throw StreamFailure("accepted invalid CDN response") }
            catch let error as StreamFailure { try require(error.message != "accepted invalid CDN response", "invalid video or audio rejected") }
        }
        let cloudServer = Server()
        let cloudFirst = NetMirrorCDNProvider(api: URL(string: "https://api.fixture")!, discovery: [],
            cloudRebuild: { id, catalog, original in
                try require(id == "950149" && catalog == "nf" && original.contains("TYPE=AUDIO"), "cloud receives matched episode metadata")
                return source
            }, load: { try await cloudServer.fetch($0, $1) })
        _ = try await cloudFirst.resolve(movie)
        let cloudRequests = await cloudServer.snapshot()
        try require(!cloudRequests.contains { $0.path.contains("/a/") || $0.path.hasSuffix(".jpg") }, "fast cloud reconstruction avoids device audio/segment rebuilding")
        for slowCloud in [false, true] {
            let fallbackServer = Server()
            let fallback = NetMirrorCDNProvider(api: URL(string: "https://api.fixture")!, discovery: [],
                cloudRebuild: { _, _, _ in
                    if slowCloud { try await Task.sleep(for: .seconds(10)) }
                    return nil
                }, deviceDelay: slowCloud ? .milliseconds(2) : .seconds(10), load: { try await fallbackServer.fetch($0, $1) })
            let started = Date.now
            let result = try await fallback.resolve(movie)
            try require(result.qualities.map(\.height) == [720, 1080] && Date.now.timeIntervalSince(started) < 1,
                        "unavailable or slow cloud retains the device resolver without waiting for cloud timeout")
        }
        let available = try await provider(Server(.noMatch)).isAvailable(movie)
        try require(!available, "missing catalog match")
        let task = Task { try await provider(Server(.slow)).resolve(movie) }
        try await Task.sleep(for: .milliseconds(20)); task.cancel()
        do { _ = try await task.value; throw StreamFailure("cancellation ignored") } catch is CancellationError {}
        print("PASS: cloud-first graph handoff, prompt device fallback for failed/slow cloud; NewTV matching and season/page, real CDN video and end count, invalid media rejection, audio/subtitles, quality/offline graphs, credential-free requests and cancellation")
    }

    static func live(cloud: Bool = false) async throws {
        let rebuild: NetMirrorCDNProvider.CloudRebuild?
        if cloud {
            rebuild = { id, catalog, master in
                try await NetMirrorCloudProvider.shared.resolve(id: id, catalog: catalog, master: master)
            }
        } else { rebuild = nil }
        let provider = NetMirrorCDNProvider(cloudRebuild: rebuild)
        for media in [movie, show] {
            let start = Date.now
            let source = try await provider.resolve(media)
            try require(source.duration > 300 && source.qualities.count > 0, "live reconstructed source")
            // This validates the generated child graph and takes one more bounded video sample.
            let verified = try await StreamTools.verifyHLS(source)
            try require(abs(verified.duration - source.duration) < 0.1, "generated duration")
            print("PASS LIVE: \(media.title) S\(media.season)E\(media.episode), \(String(format: "%.2f", Date.now.timeIntervalSince(start))) seconds, duration=\(Int(source.duration)), qualities=\(source.qualities.map(\.height)), cloud-enabled=\(cloud), no session; each video probe <=1024 bytes")
        }
    }

    static func main() async {
        do {
            try await checks()
            if CommandLine.arguments.contains("--search-live") {
                let summer = StreamMedia(type: "movie", id: 19913, title: "(500) Days of Summer", aliases: ["(500) Days of Summer"], year: 2009,
                                          language: "en", countries: [], anime: false, season: 1, episode: 1)
                let found = try await NetMirrorCDNProvider().isAvailable(summer)
                try require(found, "live NetMirror finds the correct 2009 title using shared variants")
                print("PASS LIVE: NetMirror catalog matches (500) Days of Summer, movie, 2009; no video or session verification requested")
            }
            if CommandLine.arguments.contains("--live") { try await live() }
            if CommandLine.arguments.contains("--cloud-live") { try await live(cloud: true) }
        } catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }
}
