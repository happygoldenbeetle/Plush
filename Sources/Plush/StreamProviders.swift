import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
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
}

/// One instance per resolution: tokens and signed headers are never shared across playback jobs.
struct MovieBoxStreamProvider {
    private let api = "https://h5-api.aoneroom.com/wefeed-h5api-bff"
    private let webHeaders = ["Referer": "https://moviebox.ph/", "Origin": "https://moviebox.ph", "Accept": "application/json"]

    static func score(_ item: StreamJSON, media: StreamMedia) -> Int {
        guard item["subjectType"].int == (media.type == "movie" ? 1 : 2),
              media.aliases.contains(where: { StreamTools.normalized($0) == StreamTools.normalized(item["title"].string) }) else { return -1 }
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
    func resolve(_ media: StreamMedia) async throws -> StreamSource {
        let home = try StreamTools.url(api + "/home", ["host": "moviebox.ph"])
        var login = URLRequest(url: home); login.allHTTPHeaderFields = webHeaders
        let (_, response) = try await StreamHTTP.load(login)
        var headers = webHeaders
        if let user = response.value(forHTTPHeaderField: "x-user"), let data = user.data(using: .utf8),
           let value = try? StreamJSON(data: data), !value["token"].string.isEmpty { headers["Authorization"] = "Bearer " + value["token"].string }
        var matches: [StreamJSON] = []
        var searched = Set<String>()
        for title in ([media.title] + media.aliases).filter({ searched.insert($0).inserted }).prefix(3) {
            try Task.checkCancellation()
            let found = try await request("/subject/search", headers: headers, body: ["keyword": title, "page": 1, "perPage": 50])
            matches = found["items"].array.filter { Self.score($0, media: media) >= 0 }.sorted { Self.score($0, media: media) > Self.score($1, media: media) }
            if !matches.isEmpty { break }
        }
        guard !matches.isEmpty else { throw StreamFailure() }
        let domainResult = try await request("/media-player/get-domain", headers: headers)
        let domainURL = try StreamTools.mediaURL(domainResult.string)
        guard let host = domainURL.host else { throw StreamFailure() }
        let domain = "https://" + host
        for match in matches.prefix(2) {
            do {
                let se = media.type == "movie" ? 0 : media.season, ep = media.type == "movie" ? 0 : media.episode
                let params = ["subjectId": match["subjectId"].string, "se": String(se), "ep": String(ep), "detailPath": match["detailPath"].string]
                let slug = match["detailPath"].string.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
                let referer = try StreamTools.url(domain + "/spa/videoPlayPage/movies/" + slug, ["id": match["subjectId"].string, "type": "/movie/detail", "detailSe": String(se), "detailEp": String(ep), "lang": "en"]).absoluteString
                let response = try await StreamTools.json(StreamTools.url(domain + "/wefeed-h5api-bff/subject/play", params), headers: ["Referer": referer, "Accept": "application/json"])
                let play = response["data"]
                guard response["code"].int == 0, play["hasResource"].bool, !play["vipLocked"].bool, !play["limited"].bool else { continue }
                let streams = play["streams"].array.filter {
                    $0["format"].string == "MP4" && !$0["vipLocked"].bool && $0["duration"].double > 300
                        && $0["codecName"].string.range(of: "^(h264|avc)", options: [.regularExpression, .caseInsensitive]) != nil
                }.sorted { $0["resolutions"].int < $1["resolutions"].int }
                guard let chosen = streams.last(where: { $0["resolutions"].int <= 720 }) ?? streams.first else { continue }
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
