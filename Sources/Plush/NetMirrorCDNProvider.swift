import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Native adaptation of LooStream's NetMirror reconstruction method.
/// https://github.com/Loo-stick/loostream/blob/main/src/scrapers/netmirror.ts
/// The original master supplies rendition metadata, never trusted guest video URLs.
/// Attribution and upstream MIT license: Resources/LooStream.txt (bundled with the app).
actor NetMirrorCDNProvider {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    typealias CloudRebuild = @Sendable (String, String, String) async throws -> StreamSource?
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:136.0) Gecko/20100101 Firefox/136.0 /OS.GatuNewTV v1.0"
    private let fallback: URL
    private let discovery: [URL]
    private let load: Transport
    private let cloudRebuild: CloudRebuild?
    private let deviceDelay: Duration
    private var resolved: (URL, Date)?

    init(api: URL = URL(string: "https://tv.imgcdn.kim")!,
         discovery: [URL] = ["https://mobidetect.art", "https://mobidetect.cc", "https://mobidetect.live"].compactMap(URL.init(string:)),
         cloudRebuild: CloudRebuild? = nil, deviceDelay: Duration = .milliseconds(750),
         load: @escaping Transport = { request, limit in
             try await StreamHTTP.load(request, limit: limit, sample: request.value(forHTTPHeaderField: "Range") != nil, allowNotFound: true)
         }) {
        fallback = api; self.discovery = discovery; self.load = load
        self.cloudRebuild = cloudRebuild; self.deviceDelay = deviceDelay
    }

    private enum Catalog: String, CaseIterable, Sendable { case netflix = "nf", prime = "pv", hotstar = "hs" }
    private struct Audio: Sendable {
        let line: String
        let url: URL
        let text: String
        let prefix: String
        let durations: [Double]
    }

    private var cdnHeaders: [String: String] {
        ["User-Agent": Self.userAgent, "Referer": "https://net52.cc/", "Accept": "*/*"]
    }

    private func apiBase() async throws -> URL {
        if let (url, until) = resolved, until > .now { return url }
        for base in discovery {
            do {
                let data = try await json(base.appendingPathComponent("checknewtv.php"), catalog: .netflix)
                if let bytes = Data(base64Encoded: data["token_hash"].string),
                   let text = String(data: bytes, encoding: .utf8),
                   let url = try? StreamTools.mediaURL(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                   url.path.isEmpty || url.path == "/" {
                    resolved = (url, .now.addingTimeInterval(3600)); return url
                }
            } catch { try Task.checkCancellation() }
        }
        return fallback
    }

    private func request(_ url: URL, headers: [String: String], sample: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        if sample { request.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
        let (data, response) = try await load(request, sample ? 1024 : 512 * 1024)
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode) || (sample && response.statusCode == 404) else { throw StreamFailure("NetMirror's CDN is unavailable.") }
        return (sample ? Data(data.prefix(1024)) : data, response)
    }

    private func text(_ url: URL, headers: [String: String]) async throws -> String {
        let (data, _) = try await request(url, headers: headers)
        guard let text = String(data: data, encoding: .utf8) else { throw StreamFailure() }
        return text
    }

    private func json(_ url: URL, catalog: Catalog) async throws -> StreamJSON {
        var headers = cdnHeaders
        headers["X-Requested-With"] = "NetmirrorNewTV v1.0"
        headers["Ott"] = catalog.rawValue
        headers["Usertoken"] = ""
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        let (data, _) = try await request(url, headers: headers)
        let result = try StreamJSON(data: data)
        guard result["status"].string != "n", result["error"].string.isEmpty else { throw StreamFailure() }
        return result
    }

    private func endpoint(_ base: URL, _ path: String, _ params: [String: String] = [:]) throws -> URL {
        try StreamTools.url(base.appendingPathComponent("newtv/" + path).absoluteString, params)
    }

    func resolve(_ media: StreamMedia) async throws -> StreamSource {
        let base = try await apiBase()
        do {
            guard let source = try await locate(media, base: base, use: { id, catalog in
                try await self.reconstruct(id: id, catalog: catalog, base: base)
            }) else { throw StreamFailure("NetMirror has no matching movie or episode.") }
            return source
        } catch {
            // Discovery and CDN hosts can rotate. Don't retain a failed host for an hour.
            resolved = nil
            throw error
        }
    }

    func isAvailable(_ media: StreamMedia) async throws -> Bool {
        let base = try await apiBase()
        return try await locate(media, base: base) { _, _ in true } ?? false
    }

    private func locate<T: Sendable>(_ media: StreamMedia, base: URL,
                                    use: (String, Catalog) async throws -> T) async throws -> T? {
        var seen = Set<String>()
        let aliases = ([media.title] + media.aliases).filter { !$0.isEmpty && seen.insert(StreamTools.normalized($0)).inserted }
        var lastError: (any Error)?
        for catalog in Catalog.allCases {
            var checked = Set<String>()
            for alias in aliases.prefix(3) {
                do {
                    let result = try await json(endpoint(base, "search.php", ["s": alias]), catalog: catalog)
                    for item in result["searchResult"].array where aliases.contains(where: {
                        StreamTools.normalized($0) == StreamTools.normalized(item["t"].string)
                    }) {
                        let id = item["id"].string
                        guard Self.validID(id), checked.insert(id).inserted else { continue }
                        let details = try await json(endpoint(base, "post.php", ["id": id]), catalog: catalog)
                        guard NetMirrorStreamProvider.matches(details, media: media) else { continue }
                        let playbackID: String
                        if media.type == "movie" {
                            playbackID = Self.validID(details["main_id"].string) ? details["main_id"].string : id
                        } else {
                            guard let episode = try await episodeID(details, media: media, base: base, catalog: catalog) else { continue }
                            playbackID = episode
                        }
                        do { return try await use(playbackID, catalog) }
                        catch { try Task.checkCancellation(); lastError = error }
                    }
                } catch { try Task.checkCancellation(); lastError = error }
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 40 && id.allSatisfy(\.isNumber)
    }

    private static func number(_ value: String) -> Int? {
        Int(value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"^[^0-9]*([0-9]+).*$"#, with: "$1", options: .regularExpression))
    }

    private func episodeID(_ details: StreamJSON, media: StreamMedia, base: URL, catalog: Catalog) async throws -> String? {
        let seasons = details["season"].array
        let selected = seasons.firstIndex { $0["selected"].bool || $0["sele"].string == "1" }
        let wanted = seasons.enumerated().first { index, season in
            (Self.number(season["s"].string) ?? index + 1) == media.season
        }
        func find(_ data: StreamJSON, fallbackSeason: Int?) -> String? {
            data["episodes"].array.first { episode in
                let info = episode["info"].array.map(\.string)
                let season = Self.number(episode["s"].string) ?? Self.number(episode["sNum"].string)
                    ?? info.first(where: { $0.hasPrefix("S") }).flatMap(Self.number) ?? fallbackSeason
                let number = Self.number(episode["ep"].string) ?? info.first(where: { $0.hasPrefix("E") }).flatMap(Self.number)
                return season == media.season && number == media.episode && Self.validID(episode["id"].string)
            }?["id"].string
        }
        if let id = find(details, fallbackSeason: selected.map { Self.number(seasons[$0]["s"].string) ?? $0 + 1 }) { return id }
        guard let wanted, Self.validID(wanted.element["id"].string) else { return nil }
        for page in 1...40 {
            let result = try await json(endpoint(base, "episodes.php", ["id": wanted.element["id"].string, "page": String(page)]), catalog: catalog)
            if let id = find(result, fallbackSeason: media.season) { return id }
            if result["nextPageShow"].int != 1 || result["episodes"].array.isEmpty { break }
        }
        return nil
    }

    /// Check actual MPEG transport packets, not HTTP status or a misleading image MIME type.
    static func isTransportStream(_ data: Data) -> Bool {
        let bytes = Array(data.prefix(1024))
        return bytes.count > 376 && bytes[0] == 0x47 && bytes[188] == 0x47 && bytes[376] == 0x47
    }

    private func segmentExists(_ url: URL) async throws -> Bool {
        let (bytes, response) = try await request(url, headers: cdnHeaders, sample: true)
        if response.statusCode == 404 { return false }
        guard Self.isTransportStream(bytes) else { throw StreamFailure("NetMirror returned invalid video bytes.") }
        return true
    }

    private func reconstruct(id: String, catalog: Catalog, base: URL) async throws -> StreamSource {
        let masterURL = try endpoint(base, "hls/\(catalog.rawValue)/\(id).m3u8")
        let original = try await text(masterURL, headers: cdnHeaders)
        guard original.hasPrefix("#EXTM3U") else { throw StreamFailure() }
        guard let cloudRebuild else { return try await reconstructDevice(id: id, catalog: catalog, masterURL: masterURL, original: original) }
        // A slow/blocked cloud path must not hold playback for its whole timeout.
        // The existing device resolver starts after a short head start; first valid result wins.
        return try await withThrowingTaskGroup(of: StreamSource.self) { group in
            let (wakeDevice, resumeDevice) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            group.addTask {
                do {
                    guard let source = try await cloudRebuild(id, catalog.rawValue, original) else { throw StreamFailure("Cloud reconstruction unavailable") }
                    return source
                } catch {
                    resumeDevice.yield(()); resumeDevice.finish()
                    throw error
                }
            }
            group.addTask { [self] in
                let timer = Task {
                    try? await Task.sleep(for: deviceDelay)
                    guard !Task.isCancelled else { return }
                    resumeDevice.yield(()); resumeDevice.finish()
                }
                defer { timer.cancel() }
                for await _ in wakeDevice { break }
                try Task.checkCancellation()
                return try await self.reconstructDevice(id: id, catalog: catalog, masterURL: masterURL, original: original)
            }
            defer { group.cancelAll() }
            var failure: (any Error)?
            while !group.isEmpty {
                do { if let source = try await group.next() { return source } }
                catch { try Task.checkCancellation(); failure = error }
            }
            throw failure ?? StreamFailure()
        }
    }

    private func reconstructDevice(id: String, catalog: Catalog, masterURL: URL, original: String) async throws -> StreamSource {
        var audio: [Audio] = [], subtitleLines: [String] = []
        var playlists: [URL: String] = [:]
        for line in original.components(separatedBy: .newlines) where line.hasPrefix("#EXT-X-MEDIA:") {
            guard let uri = StreamTools.capture(#"URI="([^"]+)""#, in: line),
                  let url = try? StreamTools.mediaURL(uri, relativeTo: masterURL) else { continue }
            var rendition = line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(url.absoluteString)\"")
            if let language = StreamTools.capture(#"LANGUAGE="([^"]+)""#, in: rendition),
               let code = StreamTools.capture(#"^([a-z]{2,3}(?:-[a-z]{2})?)"#, in: language) {
                rendition = rendition.replacingOccurrences(of: "LANGUAGE=\"\(language)\"", with: "LANGUAGE=\"\(code.lowercased())\"")
            }
            if line.contains("TYPE=SUBTITLES") { subtitleLines.append(rendition); continue }
            guard line.contains("TYPE=AUDIO"), audio.count < 24,
                  url.path.range(of: "^/(?:[a-zA-Z0-9.-]+/)?files/\(id)/a/[0-9]+/[0-9]+\\.m3u8$", options: .regularExpression) != nil else { continue }
            do {
                let text = try await self.text(url, headers: cdnHeaders)
                let lines = text.components(separatedBy: .newlines)
                let durations = lines.filter { $0.hasPrefix("#EXTINF:") }.compactMap { Double($0.dropFirst(8).split(separator: ",").first ?? "") }
                guard text.hasPrefix("#EXTM3U"), text.contains("#EXT-X-ENDLIST"), durations.count >= 30,
                      durations.count <= 10000, durations.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 30 }),
                      let segment = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                      let prefix = StreamTools.capture(#"^(\d+)_\d+\.js$"#, in: segment.trimmingCharacters(in: .whitespaces)),
                      durations.reduce(0, +) > 300 else { continue }
                audio.append(Audio(line: rendition, url: url, text: text, prefix: prefix, durations: durations))
                playlists[url] = text
            } catch { try Task.checkCancellation() }
        }
        guard let reference = audio.first else { throw StreamFailure("NetMirror has no usable audio timeline for this title.") }
        let cdn = reference.url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func segment(_ height: Int, _ index: Int) -> URL {
            cdn.appendingPathComponent("\(height)p/\(reference.prefix)_\(String(format: "%03d", index)).jpg")
        }
        var heights: [Int] = []
        for height in [480, 720, 1080] {
            if try await segmentExists(segment(height, 0)) { heights.append(height) }
        }
        guard let chosen = heights.last(where: { $0 <= 720 }) ?? heights.first else { throw StreamFailure("NetMirror has no usable video for this title.") }

        // Audio and video can differ by a final segment. Locate the real end, bounded to 10k.
        // A short guest placeholder cannot pass the real ID, TS-byte and minimum-duration checks.
        let estimate = reference.durations.count
        func count(_ height: Int) async throws -> Int {
            var low = 0, high = estimate
            if try await segmentExists(segment(height, estimate - 1)) {
                low = estimate - 1
                while high < 10000 {
                    guard try await segmentExists(segment(height, high)) else { break }
                    low = high; high = min(10000, high * 2)
                }
                guard high < 10000 else { throw StreamFailure("NetMirror's video timeline is too large.") }
            }
            while high - low > 1 {
                let middle = (low + high) / 2
                if try await segmentExists(segment(height, middle)) { low = middle } else { high = middle }
            }
            guard high >= 30 else { throw StreamFailure("NetMirror returned an incomplete video.") }
            return high
        }
        let segmentCount = try await count(chosen)
        let average = reference.durations.reduce(0, +) / Double(estimate)
        let duration = Double(segmentCount) * average
        let token = "https://plush.invalid/netmirror/\(catalog.rawValue)/\(id)/"
        // Only audio encodes sharing the reference timeline can accompany the reconstructed video.
        audio = audio.filter { $0.prefix == reference.prefix && $0.durations.count == estimate }
        var qualities: [StreamQuality] = []
        var sourceMaster = ""
        for height in heights {
            if height != chosen {
                guard try await segmentExists(segment(height, segmentCount - 1)),
                      !(try await segmentExists(segment(height, segmentCount))) else { continue }
            }
            let videoURL = URL(string: token + "\(height)-video.m3u8")!
            let qualityURL = URL(string: token + "\(height)-master.m3u8")!
            var video = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-PLAYLIST-TYPE:VOD",
                         "#EXT-X-TARGETDURATION:\(max(12, Int(ceil(average))))", "#EXT-X-MEDIA-SEQUENCE:0"]
            for index in 0..<segmentCount {
                video += ["#EXTINF:\(String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), average)),", segment(height, index).absoluteString]
            }
            video.append("#EXT-X-ENDLIST")
            playlists[videoURL] = video.joined(separator: "\n") + "\n"
            let resolution = height == 1080 ? "1920x1080" : height == 720 ? "1280x720" : "854x480"
            let bandwidth = height == 1080 ? 3_000_000 : height == 720 ? 1_500_000 : 800_000
            let audioLines = audio.map { track in
                track.line.contains("AUTOSELECT=") ? track.line : track.line + ",AUTOSELECT=YES"
            }
            let master = (["#EXTM3U", "#EXT-X-VERSION:3"] + audioLines + subtitleLines + [
                "#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),RESOLUTION=\(resolution),AUDIO=\"aac\"" + (subtitleLines.isEmpty ? "" : ",SUBTITLES=\"subs\""),
                videoURL.absoluteString,
            ]).joined(separator: "\n") + "\n"
            qualities.append(StreamQuality(height: height, url: qualityURL, headers: cdnHeaders, master: master))
            if height == chosen { sourceMaster = master }
        }
        // The root offers every checked rendition so the download planner can honor its
        // requested height. Each Quality still has its own complete audio/subtitle master.
        let renditions = qualities.flatMap { quality in
            Array((quality.master ?? "").split(separator: "\n").suffix(2)).map(String.init)
        }
        sourceMaster = (sourceMaster.split(separator: "\n").dropLast(2).map(String.init) + renditions).joined(separator: "\n") + "\n"
        // Prove this is media before handing generated text to AVPlayer or the downloader.
        guard try await segmentExists(segment(chosen, segmentCount / 2)) else { throw StreamFailure("NetMirror's video is incomplete.") }
        return StreamSource(provider: "NetMirror", url: URL(string: token + "master.m3u8")!, hls: true,
                            headers: cdnHeaders, master: sourceMaster, duration: duration, qualities: qualities, playlists: playlists)
    }
}
