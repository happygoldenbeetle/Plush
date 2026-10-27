import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

enum VixStreamProvider {
    static func resolve(_ media: StreamMedia) async throws -> StreamSource {
        let origin = "https://vixsrc.to"
        let headers = ["Referer": origin + "/", "Origin": origin]
        let path = media.type == "movie" ? "/api/movie/\(media.id)" : "/api/tv/\(media.id)/\(media.season)/\(media.episode)"
        let player = try await StreamTools.json(StreamTools.url(origin + path), headers: headers)
        guard let embed = URL(string: player["src"].string, relativeTo: URL(string: origin)), embed.host == "vixsrc.to", embed.scheme == "https" else { throw StreamFailure() }
        let html = try await StreamTools.text(embed, headers: headers)
        guard let token = StreamTools.capture(#"token["']\s*:\s*["']([^"']+)"#, in: html),
              let expires = StreamTools.capture(#"expires["']\s*:\s*["']([^"']+)"#, in: html),
              let raw = StreamTools.capture(#"url\s*:\s*["']([^"']+)"#, in: html) else { throw StreamFailure() }
        let url = try StreamTools.url(StreamTools.mediaURL(raw).absoluteString, ["token": token, "expires": expires, "h": "1"])
        return try await StreamTools.verifyHLS(StreamSource(provider: "VixSrc", url: url, hls: true, headers: headers))
    }

    /// Whether VixSrc has this film or episode: its lookup answers with a player address (about
    /// 150 bytes) or a 404. A lost connection throws instead, since that doesn't say either way.
    static func isAvailable(_ media: StreamMedia) async throws -> Bool {
        let origin = "https://vixsrc.to"
        let path = media.type == "movie" ? "/api/movie/\(media.id)" : "/api/tv/\(media.id)/\(media.season)/\(media.episode)"
        do {
            let player = try await StreamTools.json(StreamTools.url(origin + path), headers: ["Referer": origin + "/", "Origin": origin])
            return !player["src"].string.isEmpty
        } catch is StreamFailure { return false }
    }
}

/// One instance per resolution: tokens and signed headers are never shared across playback jobs.
struct MovieBoxStreamProvider {
    /// Wi-Fi or wired, not mobile data or Low Data Mode. Unknown counts as metered.
    static func onUnmeteredNetwork() async -> Bool {
        #if canImport(Network)
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        return await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor(), once = Once()
            monitor.pathUpdateHandler = { path in
                guard once.first() else { return }
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied && !path.isExpensive && !path.isConstrained)
            }
            monitor.start(queue: .global(qos: .userInitiated))
        }
        #else
        return false
        #endif
    }

    private let api = "https://h5-api.aoneroom.com/wefeed-h5api-bff"
    private let webHeaders = ["Referer": "https://moviebox.ph/", "Origin": "https://moviebox.ph", "Accept": "application/json"]

    static func score(_ item: StreamJSON, media: StreamMedia) -> Int {
        guard item["subjectType"].int == (media.type == "movie" ? 1 : 2),
              StreamTitleSearch.matches(item["title"].string, media: media) else { return -1 }
        if media.anime && item["genre"].string.range(of: "anime|animation", options: [.regularExpression, .caseInsensitive]) == nil { return -1 }
        let year = Int(item["releaseDate"].string.prefix(4)) ?? 0
        if media.type == "movie", year > 0, media.year > 0, abs(year - media.year) > 1 { return -1 }
        let tagged = StreamTools.capture(#"\[([^\]]+)\]"#, in: item["title"].string)?.lowercased()
        let wanted = ["hi": "hindi", "en": "english", "ja": "japanese", "ko": "korean"][media.language] ?? ""
        if let tagged, tagged != wanted { return -1 }
        return 100 + (year == media.year ? 10 : 0) + (tagged == nil ? 5 : 0) + (item["hasResource"].bool ? 2 : 0)
    }
    private func request(_ path: String, headers: [String: String], body: [String: Any]? = nil) async throws -> StreamJSON {
        let value = try await StreamTools.json(StreamTools.url(api + path, ["host": "moviebox.ph"]), headers: headers, body: body)
        guard value["code"].int == 0 else { throw StreamFailure() }; return value["data"]
    }
    /// The site's headers plus a guest token. The token comes in a response header, so only the
    /// headers are read, not the ~300 KB home page behind them.
    private func signIn() async throws -> [String: String] {
        var login = URLRequest(url: try StreamTools.url(api + "/home", ["host": "moviebox.ph"])); login.allHTTPHeaderFields = webHeaders
        let (_, response) = try await StreamHTTP.load(login, limit: 1, sample: true)
        var headers = webHeaders
        if let user = response.value(forHTTPHeaderField: "x-user"), let data = user.data(using: .utf8),
           let value = try? StreamJSON(data: data), !value["token"].string.isEmpty { headers["Authorization"] = "Bearer " + value["token"].string }
        return headers
    }

    /// Titles matching `media`, searched with the shared bounded title variants.
    private func findMatches(_ media: StreamMedia, headers: [String: String]) async throws -> [StreamJSON] {
        var lastError: (any Error)?
        for title in StreamTitleSearch.queries(media) {
            try Task.checkCancellation()
            do {
                let found = try await request("/subject/search", headers: headers, body: ["keyword": title, "page": 1, "perPage": 50])
                let matches = found["items"].array.filter { Self.score($0, media: media) >= 0 }.sorted { Self.score($0, media: media) > Self.score($1, media: media) }
                if !matches.isEmpty { return matches }
            } catch { try Task.checkCancellation(); lastError = error }
        }
        if let lastError { throw lastError }
        return []
    }

    private func playerDomain(headers: [String: String]) async throws -> String {
        let domainResult = try await request("/media-player/get-domain", headers: headers)
        guard let host = try StreamTools.mediaURL(domainResult.string).host else { throw StreamFailure() }
        return "https://" + host
    }

    /// The film's or episode's playable MP4 streams, lowest resolution first, from a small JSON
    /// answer; nil when this match doesn't have them.
    private func playableStreams(for match: StreamJSON, media: StreamMedia, domain: String) async throws -> (referer: String, streams: [StreamJSON])? {
        let se = media.type == "movie" ? 0 : media.season, ep = media.type == "movie" ? 0 : media.episode
        let params = ["subjectId": match["subjectId"].string, "se": String(se), "ep": String(ep), "detailPath": match["detailPath"].string]
        let slug = match["detailPath"].string.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        let referer = try StreamTools.url(domain + "/spa/videoPlayPage/movies/" + slug, ["id": match["subjectId"].string, "type": "/movie/detail", "detailSe": String(se), "detailEp": String(ep), "lang": "en"]).absoluteString
        let response = try await StreamTools.json(StreamTools.url(domain + "/wefeed-h5api-bff/subject/play", params), headers: ["Referer": referer, "Accept": "application/json"])
        let play = response["data"]
        guard response["code"].int == 0, play["hasResource"].bool, !play["vipLocked"].bool, !play["limited"].bool else { return nil }
        let streams = play["streams"].array.filter {
            $0["format"].string == "MP4" && !$0["vipLocked"].bool && $0["duration"].double > 300
                && $0["codecName"].string.range(of: "^(h264|avc)", options: [.regularExpression, .caseInsensitive]) != nil
        }.sorted { $0["resolutions"].int < $1["resolutions"].int }
        return streams.isEmpty ? nil : (referer, streams)
    }

    /// Whether MovieBox has this film or episode: the same search and stream list as playback,
    /// without touching the video. A lost connection throws instead, since that doesn't say either way.
    func isAvailable(_ media: StreamMedia) async throws -> Bool {
        let headers = try await signIn()
        let matches = try await findMatches(media, headers: headers)
        guard !matches.isEmpty else { return false }
        let domain = try await playerDomain(headers: headers)
        for match in matches.prefix(2) {
            if (try? await playableStreams(for: match, media: media, domain: domain)) != nil { return true }
            try Task.checkCancellation()
        }
        return false
    }

    func resolve(_ media: StreamMedia) async throws -> StreamSource {
        let headers = try await signIn()
        let matches = try await findMatches(media, headers: headers)
        guard !matches.isEmpty else { throw StreamFailure() }
        let domain = try await playerDomain(headers: headers)
        for match in matches.prefix(2) {
            do {
                guard let found = try await playableStreams(for: match, media: media, domain: domain) else { continue }
                let (referer, streams) = found
                // MovieBox's files are one quality each and can't adapt, so the start decides: up
                // to 1080p on Wi-Fi, 720p on mobile data or Low Data Mode.
                let ceiling = await Self.onUnmeteredNetwork() ? 1080 : 720
                guard let chosen = streams.last(where: { $0["resolutions"].int <= ceiling }) ?? streams.first else { continue }
                func streamHeaders(_ item: StreamJSON) -> [String: String] {
                    var result = ["Referer": referer]
                    if !item["signCookie"].string.isEmpty, item["signHeaderKey"].string.isEmpty || item["signHeaderKey"].string.lowercased() == "cookie" { result["Cookie"] = item["signCookie"].string }
                    return result
                }
                var source = StreamSource(provider: "MovieBox", url: try StreamTools.mediaURL(chosen["url"].string), hls: false, headers: streamHeaders(chosen), duration: chosen["duration"].double)
                let sample = try await StreamTools.sample(source.url, headers: source.headers)
                guard sample.prefix(80).range(of: Data("ftyp".utf8)) != nil else { continue }
                source.qualities = try streams.map { StreamQuality(height: $0["resolutions"].int, url: try StreamTools.mediaURL($0["url"].string), headers: streamHeaders($0)) }
                if let url = try? StreamTools.url(api + "/subject/caption", ["host": "moviebox.ph", "format": "MP4", "id": chosen["id"].string, "subjectId": match["subjectId"].string, "detailPath": match["detailPath"].string]),
                   let captions = try? await StreamTools.json(url, headers: headers) {
                    source.subtitles = captions["data"]["captions"].array.filter { $0["lan"].string == "en" }.compactMap {
                        guard let url = try? StreamTools.mediaURL($0["url"].string) else { return nil }
                        return StreamSubtitle(language: "en", label: "English", url: url)
                    }
                }
                try Task.checkCancellation()
                return source
            } catch { try Task.checkCancellation() }
        }
        throw StreamFailure()
    }
}
