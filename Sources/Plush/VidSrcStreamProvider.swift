import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Resolves VidSrc through bounded HTTP requests, then hands verified HLS to the
/// existing native relay/player and download planner. Never opens a web player.
struct VidSrcStreamProvider: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> Data
    typealias Verify = @Sendable (StreamSource) async throws -> StreamSource
    private let load: Transport
    private let verify: Verify
    private let origin = "https://vidsrc.sh"

    init(load: @escaping Transport = { request, limit in
        try await StreamHTTP.load(request, limit: limit).0
    }, verify: @escaping Verify = { try await StreamTools.verifyHLS($0) }) {
        self.load = load; self.verify = verify
    }

    private func data(_ url: URL, headers: [String: String], limit: Int = 512 * 1024) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url); request.allHTTPHeaderFields = headers
        let data = try await load(request, limit)
        try Task.checkCancellation()
        guard data.count <= limit else { throw StreamFailure() }
        return data
    }
    private func json(_ url: URL, headers: [String: String]) async throws -> StreamJSON {
        try StreamJSON(data: await data(url, headers: headers))
    }
    private func configuration(_ url: URL, name: String, headers: [String: String]) async throws -> StreamJSON {
        let html = String(decoding: try await data(url, headers: headers), as: UTF8.self)
        guard let raw = StreamTools.capture(#"window\."# + name + #"\s*=\s*(\{[^\r\n]*\})\s*;"#, in: html),
              let bytes = raw.data(using: .utf8) else { throw StreamFailure() }
        return try StreamJSON(data: bytes)
    }

    func isAvailable(_ media: StreamMedia) async throws -> Bool {
        let path = media.type == "movie" ? "/info/movie/\(media.id).json" : "/info/tv/\(media.id)/\(media.season)/\(media.episode).json"
        var request = URLRequest(url: try StreamTools.url(origin + path))
        request.setValue(origin + "/", forHTTPHeaderField: "Referer")
        let (bytes, response) = try await StreamHTTP.load(request, limit: 64 * 1024, allowNotFound: true)
        if response.statusCode == 404 { return false }
        return try StreamJSON(data: bytes)["status_code"].int == 200
    }

    func resolve(_ media: StreamMedia) async throws -> StreamSource {
        try await withThrowingTaskGroup(of: StreamSource.self) { group in
            group.addTask { try await self.resolveStream(media) }
            group.addTask { try await Task.sleep(for: .seconds(35)); throw StreamFailure("VidSrc took too long to respond.") }
            defer { group.cancelAll() }
            guard let source = try await group.next() else { throw StreamFailure() }; return source
        }
    }

    private func resolveStream(_ media: StreamMedia) async throws -> StreamSource {
        guard ["movie", "tv"].contains(media.type), media.id > 0,
              media.type == "movie" || (media.season > 0 && media.episode > 0) else { throw StreamFailure() }
        var params = ["type": media.type, "id": String(media.id)]
        if media.type == "tv" { params["season"] = String(media.season); params["episode"] = String(media.episode) }
        let gate = try await json(StreamTools.url(origin + "/vs_src.php", params), headers: ["Referer": origin + "/"])
        let landing = try StreamTools.mediaURL(gate["src"].string)
        let playerOrigin = "https://" + (landing.host ?? "")
        let landingConfig = try await configuration(landing, name: "CFG", headers: ["Referer": origin + "/"])
        let player = try StreamTools.mediaURL(landingConfig["playerUrl"].string, relativeTo: landing)
        guard player.host == landing.host, player.path.hasPrefix("/embed/player/") else { throw StreamFailure() }
        let headers = ["Referer": playerOrigin + "/", "Origin": playerOrigin]
        let config = try await configuration(player, name: "CONFIG", headers: headers)
        guard config["mediaType"].string == media.type, config["tmdb"].int == media.id,
              media.type == "movie" || (config["season"].int == media.season && config["episode"].int == media.episode),
              !config["turnstile"].bool else { throw StreamFailure("VidSrc requires browser verification for this request.") }
        let rawAPI = config["api"].string.isEmpty ? config["streamBase"].string : config["api"].string
        let api = try StreamTools.mediaURL(rawAPI)
        guard api.host == "data.vidsrc.sh", api.path == "/api.php", !config["apiToken"].string.isEmpty else { throw StreamFailure() }
        var query = ["type": media.type, "tmdb": String(media.id), "stream_urls": "", "api_token": config["apiToken"].string]
        if media.type == "tv" { query["season"] = String(media.season); query["episode"] = String(media.episode) }
        let result = try await json(StreamTools.url(api.absoluteString, query), headers: headers)
        guard result["status_code"].int == 200 else { throw StreamFailure() }
        let streams: [String]
        if case .string(let encrypted) = result["data"]["stream_urls"] {
            let module: Data
            if !result["vs"]["wasm_url"].string.isEmpty {
                let url = try StreamTools.mediaURL(result["vs"]["wasm_url"].string)
                guard url.host == api.host, url.path == "/wasm.php" else { throw StreamFailure() }
                module = try await data(url, headers: headers, limit: 128 * 1024)
            } else {
                guard result["vs"]["wasm"].string.utf8.count <= 180 * 1024,
                      let bytes = Data(base64Encoded: result["vs"]["wasm"].string) else { throw StreamFailure() }
                module = bytes
            }
            streams = try VidSrcDecoder.decode(encrypted, module: module)
        } else { streams = result["data"]["stream_urls"].array.map(\.string) }
        var tokens: [String: String] = [:]
        for raw in streams.prefix(3) {
            do {
                try Task.checkCancellation()
                let url = try StreamTools.mediaURL(raw), cdn = "https://" + (url.host ?? "")
                let token: String
                if let cached = tokens[cdn] { token = cached }
                else {
                    let bytes = try await data(StreamTools.url(cdn + "/generate.php"), headers: headers, limit: 8192)
                    token = try Self.token(bytes); tokens[cdn] = token
                }
                let signed: URL
                if raw.contains("__TOKEN__") {
                    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#?"))
                    guard let escaped = token.addingPercentEncoding(withAllowedCharacters: allowed) else { throw StreamFailure() }
                    signed = try StreamTools.mediaURL(raw.replacingOccurrences(of: "__TOKEN__", with: escaped))
                } else { signed = try StreamTools.url(url.absoluteString, ["token": token]) }
                // A successful metadata response alone never marks this source playable.
                var source = try await verify(StreamSource(provider: "VidSrc", url: signed, hls: true, headers: headers))
                let captions = result["default_subs"].array + result["data"]["default_subs"].array
                var seen = Set<URL>()
                source.subtitles = captions.compactMap { caption in
                    let code = caption["code"].string.lowercased(), label = caption["lang"].string
                    guard ["en", "eng"].contains(code) || ["en", "eng", "english"].contains(label.lowercased()),
                          let url = try? StreamTools.mediaURL(caption["url"].string), seen.insert(url).inserted else { return nil }
                    return StreamSubtitle(language: "en", label: label.isEmpty ? "English" : label, url: url, headers: headers)
                }
                return source
            } catch { try Task.checkCancellation() }
        }
        throw StreamFailure("VidSrc has no working native stream for this title or episode.")
    }

    static func token(_ bytes: Data) throws -> String {
        var value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let text = (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) as? String {
            value = text
        } else if let json = try? StreamJSON(data: bytes) {
            value = ["token", "data", "string", "result"].map { json[$0].string }.first { !$0.isEmpty } ?? ""
        }
        guard value.range(of: #"^[A-Za-z0-9._~+/=\-]{1,4096}$"#, options: .regularExpression) != nil else { throw StreamFailure() }
        return value
    }
}
