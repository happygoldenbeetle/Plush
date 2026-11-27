import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct StreamFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String = "No working video was found for this title or episode. Try again or choose another title.") { self.message = message }
}

/// Provider JSON has string and numeric IDs. Preserve integer IDs without rounding through Double.
enum StreamJSON: Sendable {
    case object([String: StreamJSON]), array([StreamJSON]), string(String), number(String), bool(Bool), null
    init(_ value: Any) {
        if let v = value as? String { self = .string(v) }
        else if let v = value as? [String: Any] { self = .object(v.mapValues(Self.init)) }
        else if let v = value as? [Any] { self = .array(v.map(Self.init)) }
        else if let v = value as? NSNumber { self = .number(v.stringValue) }
        else { self = .null }
    }
    init(data: Data) throws { self.init(try JSONSerialization.jsonObject(with: data)) }
    subscript(_ key: String) -> Self { if case .object(let values) = self { return values[key] ?? .null }; return .null }
    var string: String { switch self { case .string(let s), .number(let s): s; default: "" } }
    var array: [Self] { if case .array(let values) = self { return values }; return [] }
    var int: Int { Int(string) ?? 0 }
    var double: Double { Double(string) ?? 0 }
    var bool: Bool { if case .bool(let v) = self { return v }; return string == "1" || string == "true" }
}

struct StreamMedia: Sendable {
    var type: String
    var id: Int
    var title: String
    var aliases: [String]
    var year: Int
    var language: String
    var countries: [String]
    var anime: Bool
    var season: Int
    var episode: Int
    var isKorean: Bool { language == "ko" || countries.contains("KR") }
    var providers: [String] {
        if isKorean { return ["NetMirror", "VixSrc", "KissKH", "MovieBox", "VidSrc"] }
        if ["hi", "ur", "ta", "te", "ml", "kn", "bn", "mr", "pa"].contains(language) { return ["NetMirror", "MovieBox", "VixSrc", "VidSrc"] }
        return ["NetMirror", "VixSrc", "MovieBox", "VidSrc"]
    }
}

struct StreamSubtitle: Sendable {
    var language: String
    var label: String
    var url: URL
    var headers: [String: String] = [:]
}
struct StreamQuality: Sendable {
    var height: Int
    var url: URL
    var headers: [String: String]
    var master: String? = nil
}
struct StreamSource: Sendable {
    var provider: String
    var url: URL
    var hls: Bool
    var headers: [String: String]
    var master: String? = nil
    var duration: Double = 0
    var subtitles: [StreamSubtitle] = []
    var qualities: [StreamQuality] = []
    /// Provider generated child playlists, shared by verification, playback and downloads.
    /// Their addresses are identifiers only; never fetch them from the upstream server.
    var playlists: [URL: String] = [:]
    /// The first video segment of the quality checked, for lining sidecar subtitles up with the
    /// video's own clock. Unset when the segments are encrypted.
    var firstSegment: URL? = nil

    /// MP4 sidecars are not discovered by the native player, and forced-only tracks
    /// do not provide dialogue subtitles for a complete Korean episode.
    var hasNativeEnglishSubtitles: Bool {
        guard hls else { return false }
        if subtitles.contains(where: {
            ["en", "eng"].contains($0.language.lowercased()) && !$0.label.localizedCaseInsensitiveContains("forced")
        }) { return true }
        return (master ?? "").components(separatedBy: .newlines).contains { line in
            line.hasPrefix("#EXT-X-MEDIA:") && line.contains("TYPE=SUBTITLES") && line.contains("URI=\"")
                && !line.contains("FORCED=YES")
                && StreamTools.capture(#"NAME="([^"]*)""#, in: line)?.localizedCaseInsensitiveContains("forced") != true
                && line.range(of: #"LANGUAGE="(?:eng|en(?:-[a-z]{2})?)""#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

enum StreamSelection {
    static func resolve(_ media: StreamMedia,
                        using resolver: @Sendable (String) async throws -> StreamSource) async throws -> StreamSource {
        var videoWithoutEnglish: StreamSource?
        for provider in media.providers {
            try Task.checkCancellation()
            do {
                let source = try await resolver(provider)
                try Task.checkCancellation()
                if media.isKorean && !source.hasNativeEnglishSubtitles {
                    // Prefer a fallback with English, but retain usable video if none has it.
                    if videoWithoutEnglish == nil { videoWithoutEnglish = source }
                    continue
                }
                return source
            } catch { try Task.checkCancellation() }
        }
        if let videoWithoutEnglish { return videoWithoutEnglish }
        throw StreamFailure()
    }
}

/// Search spelling is deliberately separate from the key used to accept a title.
/// Providers may index punctuation literally even when two names identify the same film.
enum StreamTitleSearch {
    static func queryKey(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func queries(_ media: StreamMedia, suffix: String = "") -> [String] {
        var seenNames = Set<String>()
        let names = ([media.title] + media.aliases).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty && seenNames.insert(queryKey($0)).inserted }.prefix(3)
        var result: [String] = [], seenQueries = Set<String>()
        func append(_ title: String, addSuffix: Bool = true) {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let title = (title + (addSuffix ? suffix : "")).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !title.isEmpty, seenQueries.insert(queryKey(title)).inserted { result.append(title) }
        }
        for name in names {
            append(name)
            // Apostrophes join letters; brackets, colons, dashes and other separators
            // become spaces. Keep every letter and number, including non Latin names.
            let readable = name.precomposedStringWithCompatibilityMapping
                .replacingOccurrences(of: #"['’‘ʼ＇]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[^\p{L}\p{N}\p{M}\s]"#, with: " ", options: .regularExpression)
            append(readable)
        }
        // Accent insensitive variants are fallback queries, never replacements for the original.
        for name in Array(result) {
            let folded = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            append(folded, addSuffix: false)
        }
        return Array(result.prefix(8))
    }

    static func matches(_ title: String, media: StreamMedia) -> Bool {
        func key(_ value: String) -> String {
            StreamTools.normalized(value.folding(options: [.widthInsensitive], locale: Locale(identifier: "en_US_POSIX")))
        }
        let wanted = key(title)
        return !wanted.isEmpty && ([media.title] + media.aliases).contains { key($0) == wanted }
    }
}

enum StreamTools {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: #"\[[^\]]*\]|\(\d{4}\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(?:season\s*|s)\d+(?:\s*-\s*s?\d+)?\s*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^\p{L}\p{N}]"#, with: "", options: .regularExpression)
    }
    static func capture(_ pattern: String, in text: String, group: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }
    static func mediaURL(_ value: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: value, relativeTo: base)?.absoluteURL, url.scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              host.range(of: #"^(localhost$|127\.|0\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.|\[|::)"#, options: .regularExpression) == nil else { throw StreamFailure("The provider returned an invalid media address.") }
        return url
    }
    static func url(_ base: String, _ params: [String: String] = [:]) throws -> URL {
        guard var parts = URLComponents(string: base) else { throw StreamFailure() }
        parts.queryItems = (parts.queryItems ?? []).filter { params[$0.name] == nil }
            + params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw StreamFailure() }; return url
    }
    static func json(_ url: URL, headers: [String: String] = [:], body: [String: Any]? = nil) async throws -> StreamJSON {
        var request = URLRequest(url: url)
        if let body { request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try StreamJSON(data: await StreamHTTP.load(request).0)
    }
    static func text(_ url: URL, headers: [String: String] = [:]) async throws -> String {
        var request = URLRequest(url: url); request.allHTTPHeaderFields = headers
        let (data, _) = try await StreamHTTP.load(request)
        guard let text = String(data: data, encoding: .utf8) else { throw StreamFailure() }; return text
    }
    static func sample(_ url: URL, headers: [String: String], bytes: Int = 1024) async throws -> Data {
        var request = URLRequest(url: url); request.allHTTPHeaderFields = headers
        request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
        return try await StreamHTTP.load(request, limit: bytes, sample: true).0
    }
    /// The first presentation timestamp (90 kHz) in the opening bytes of an MPEG-TS segment:
    /// the video's if one is found, else the audio's. Some hosts put a fake image header first.
    static func firstPTS(_ data: Data) -> Int64? {
        let bytes = [UInt8](data)
        guard let start = (0..<min(bytes.count, 4096)).first(where: { o in
            o + 376 < bytes.count && bytes[o] == 0x47 && bytes[o + 188] == 0x47 && bytes[o + 376] == 0x47
        }) else { return nil }
        var audio: Int64?
        var o = start
        while o + 188 <= bytes.count {
            defer { o += 188 }
            // A packet that starts a PES and carries a payload.
            guard bytes[o] == 0x47, bytes[o + 1] & 0x40 != 0 else { continue }
            let control = (bytes[o + 3] >> 4) & 0x3
            guard control & 0x1 != 0 else { continue }
            let p = o + 4 + (control == 3 ? 1 + Int(bytes[o + 4]) : 0)
            guard p + 14 <= o + 188, bytes[p] == 0, bytes[p + 1] == 0, bytes[p + 2] == 1 else { continue }
            let stream = bytes[p + 3]
            guard (0xC0...0xEF).contains(stream), bytes[p + 7] & 0x80 != 0 else { continue }
            let pts = (Int64(bytes[p + 9] & 0x0E) << 29) | (Int64(bytes[p + 10]) << 22) | (Int64(bytes[p + 11] & 0xFE) << 14)
                | (Int64(bytes[p + 12]) << 7) | (Int64(bytes[p + 13]) >> 1)
            if stream >= 0xE0 { return pts }
            if audio == nil { audio = pts }
        }
        return audio
    }
    /// `sampleMedia: false` stops at the quality's playlist, for a source whose session was
    /// already proven with a video sample; the player then loads the video itself.
    static func verifyHLS(_ input: StreamSource, sampleMedia: Bool = true) async throws -> StreamSource {
        var source = input
        let master: String
        if let resolved = source.master { master = resolved }
        else { master = try await text(source.url, headers: source.headers) }
        guard master.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else { throw StreamFailure() }
        source.master = master
        var playlist = master, base = source.url
        if master.contains("#EXT-X-STREAM-INF:") {
            let lines = master.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var variants: [(Int, URL)] = []
            for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") && i + 1 < lines.count {
                let next = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if !next.isEmpty && !next.hasPrefix("#"), let url = try? mediaURL(next, relativeTo: base) {
                    variants.append((Int(capture(#"RESOLUTION=\d+x(\d+)"#, in: line) ?? "") ?? 0, url))
                }
            }
            variants.sort { $0.0 < $1.0 }
            guard let chosen = variants.last(where: { $0.0 <= 720 }) ?? variants.first else { throw StreamFailure() }
            base = chosen.1
            if let generated = source.playlists[base] { playlist = generated }
            else { playlist = try await text(base, headers: source.headers) }
        }
        guard playlist.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else { throw StreamFailure() }
        let lines = playlist.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        source.duration = lines.filter { $0.hasPrefix("#EXTINF:") }.reduce(0) { $0 + (Double($1.dropFirst(8).split(separator: ",").first ?? "") ?? 0) }
        guard let segment = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else { throw StreamFailure() }
        let encrypted = lines.contains { $0.hasPrefix("#EXT-X-KEY:") && !$0.contains("METHOD=NONE") }
        source.firstSegment = encrypted ? nil : try? mediaURL(segment.trimmingCharacters(in: .whitespaces), relativeTo: base)
        guard sampleMedia else { return source }
        let bytes = try await sample(mediaURL(segment, relativeTo: base), headers: source.headers)
        guard !bytes.isEmpty, !String(decoding: bytes.prefix(64), as: UTF8.self).lowercased().contains("<html") else { throw StreamFailure() }
        return source
    }
}

/// Bounded HTTP reads also stop an upstream that ignores Range. No full movie enters RAM.
final class StreamHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let sample: Bool
    private let followRedirects: Bool
    private let allowNotFound: Bool
    private var buffer = Data()
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var finished = false
    init(limit: Int, sample: Bool, followRedirects: Bool = true, allowNotFound: Bool = false) {
        self.limit = limit; self.sample = sample; self.followRedirects = followRedirects
        self.allowNotFound = allowNotFound
    }
    static func load(_ input: URLRequest, limit: Int = 2 * 1024 * 1024, sample: Bool = false,
                     followRedirects: Bool = true, allowNotFound: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let loader = StreamHTTP(limit: limit, sample: sample, followRedirects: followRedirects, allowNotFound: allowNotFound)
        var request = input; request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(StreamTools.userAgent, forHTTPHeaderField: "User-Agent")
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in loader.start(request, continuation) }
        } onCancel: { loader.finish(.failure(CancellationError())) }
    }
    private func start(_ request: URLRequest, _ continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.timeoutIntervalForResource = 16
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session; let task = session.dataTask(with: request); self.task = task
        lock.unlock(); task.resume()
    }
    private func finish(_ result: Result<(Data, HTTPURLResponse), any Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation, session = session
        self.continuation = nil; self.session = nil; self.task = nil
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        session?.invalidateAndCancel(); continuation?.resume(with: result)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) || (allowNotFound && http.statusCode == 404) || (!followRedirects && (300...399).contains(http.statusCode)),
              response.url?.scheme == "https" || response.url?.host == "127.0.0.1" else {
            completionHandler(.cancel); finish(.failure(StreamFailure("The video source could not be reached."))); return
        }
        lock.withLock { self.response = http }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(followRedirects ? request : nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let remaining = limit - buffer.count
        if !sample && data.count > remaining { lock.unlock(); finish(.failure(StreamFailure("The provider returned too much data."))); return }
        buffer.append(data.prefix(remaining))
        let result = sample && buffer.count >= limit ? response.map { (buffer, $0) } : nil
        lock.unlock()
        if let result { finish(.success(result)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { finish(.failure(error)); return }
        let result = lock.withLock { response.map { (buffer, $0) } }
        if let result { finish(.success(result)) } else { finish(.failure(StreamFailure())) }
    }
}
