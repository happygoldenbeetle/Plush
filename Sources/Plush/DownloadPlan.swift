import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A transfer plan is private, temporary state: it can contain expiring URLs and cookies.
/// Completed download records only retain local filenames and title metadata.
struct DownloadPlan: Codable, Sendable {
    enum Track: String, Codable, Sendable { case video, audio, subtitle }
    enum Kind: String, Codable, Sendable { case video, segment, key, subtitle, sidecar }
    struct Resource: Codable, Sendable {
        let name: String
        let url: URL
        let headers: [String: String]
        let kind: Kind
        var optional: Bool = false
        var byteRange: DownloadByteRange? = nil
        var duration: Double? = nil
        var track: Track? = nil
        func request(allowsCellular: Bool) -> URLRequest {
            var request = URLRequest(url: url)
            request.allHTTPHeaderFields = headers; request.allowsCellularAccess = allowsCellular
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue(StreamTools.userAgent, forHTTPHeaderField: "User-Agent")
            }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let byteRange { request.setValue(byteRange.header, forHTTPHeaderField: "Range") }
            return request
        }
    }
    struct Subtitle: Codable, Sendable {
        let name: String
        let language: String
        let label: String
    }
    var entry: String
    var hls: Bool
    var height: Int?
    var playlists: [String: String] = [:]
    var resources: [Resource] = []
    var subtitles: [Subtitle] = []
    var bandwidth: Int64? = nil
    var audioBandwidth: Int64? = nil
    var duration: Double? = nil
    var size: DownloadSize? = nil

    /// Signed query parameters may change; encoding, paths, timeline, IVs and rendition
    /// layout must not. A different source/encode must never be spliced into saved media.
    func canReuseFiles(from previous: DownloadPlan) -> Bool {
        guard hls == previous.hls, height == previous.height, entry == previous.entry,
              playlists == previous.playlists, resources.count == previous.resources.count else { return false }
        return zip(resources, previous.resources).allSatisfy { fresh, old in
            fresh.name == old.name && fresh.kind == old.kind && fresh.byteRange == old.byteRange && Self.identity(fresh.url) == Self.identity(old.url)
        }
    }
    private static func identity(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let signing: Set<String> = ["token", "expires", "expire", "signature", "sig", "sign", "policy", "key-pair-id", "auth", "hdnts", "hdnea", "wssecret", "wstime"]
        parts.queryItems = parts.queryItems?.filter { !signing.contains($0.name.lowercased()) && !$0.name.lowercased().hasPrefix("x-amz-") }.sorted {
            ($0.name + "=" + ($0.value ?? "")) < ($1.name + "=" + ($1.value ?? ""))
        }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }
}

/// Builds a closed, finite VOD graph. No player, local proxy, or video warmup is involved.
/// Declared byte ranges become separate local resources with offsets rebased to zero.
actor DownloadPlanner {
    typealias Fetch = @Sendable (URL, [String: String]) async throws -> String
    private let fetch: Fetch
    private var plan = DownloadPlan(entry: "", hls: true)
    private var registered: [String: String] = [:]
    private var pending: [(URL, String, Int)] = []
    private var audioLists = Set<String>(), subtitleLists = Set<String>()
    private let limit = 20_000

    init(fetch: @escaping Fetch = { try await StreamTools.text($0, headers: $1) }) { self.fetch = fetch }

    func build(source: StreamSource, height: Int = 720, audioLanguage: String = "en", subtitles: Bool = true) async throws -> DownloadPlan {
        plan = DownloadPlan(entry: "", hls: source.hls)
        registered = [:]; pending = []; audioLists = []; subtitleLists = []
        plan.duration = source.duration > 0 ? source.duration : nil
        guard source.hls else {
            let chosen = source.qualities.sorted { $0.height < $1.height }.last(where: { $0.height <= height })
                ?? source.qualities.min(by: { $0.height < $1.height })
            plan.entry = try register(chosen?.url ?? source.url, kind: .video, headers: chosen?.headers ?? source.headers)
            plan.height = chosen?.height
            if subtitles { try addSidecars(source, required: false) }
            return plan
        }
        let master: String
        if let cached = source.master { master = cached } else { master = try await fetch(source.url, source.headers) }
        try validate(master)
        var root = master
        if master.contains("#EXT-X-STREAM-INF:") {
            let lines = master.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let variants = try lines.enumerated().compactMap { i, line -> (String, URL, Int)? in
                guard line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < lines.count, !lines[i + 1].hasPrefix("#"), !lines[i + 1].isEmpty else { return nil }
                return (line, try StreamTools.mediaURL(lines[i + 1], relativeTo: source.url), Int(StreamTools.capture(#"RESOLUTION=\d+x(\d+)"#, in: line) ?? "") ?? 0)
            }.sorted { $0.2 < $1.2 }
            guard let variant = variants.last(where: { $0.2 <= height }) ?? variants.first else { throw StreamFailure("No downloadable video quality was found.") }
            plan.height = variant.2
            plan.bandwidth = Int64(attribute("AVERAGE-BANDWIDTH", in: variant.0) ?? attribute("BANDWIDTH", in: variant.0) ?? "")
            let audioGroup = attribute("AUDIO", in: variant.0), subGroup = attribute("SUBTITLES", in: variant.0)
            let audio = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && attribute("TYPE", in: $0) == "AUDIO" && attribute("GROUP-ID", in: $0) == audioGroup }
            let captions = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && attribute("TYPE", in: $0) == "SUBTITLES" && attribute("GROUP-ID", in: $0) == subGroup }
            let pickedAudio = audio.first(where: { language(attribute("LANGUAGE", in: $0), matches: audioLanguage) })
                ?? audio.first(where: { attribute("DEFAULT", in: $0) == "YES" }) ?? audio.first
            let pickedSub = subtitles ? captions.first(where: {
                language(attribute("LANGUAGE", in: $0), matches: "en") && attribute("FORCED", in: $0) != "YES"
                    && !(attribute("NAME", in: $0)?.localizedCaseInsensitiveContains("forced") ?? false)
            }) : nil
            if let pickedAudio {
                plan.audioBandwidth = Int64(attribute("AVERAGE-BANDWIDTH", in: pickedAudio) ?? attribute("BANDWIDTH", in: pickedAudio) ?? "")
                if let uri = attribute("URI", in: pickedAudio) { audioLists.insert(try StreamTools.mediaURL(uri, relativeTo: source.url).absoluteString) }
            }
            if let pickedSub, let uri = attribute("URI", in: pickedSub) { subtitleLists.insert(try StreamTools.mediaURL(uri, relativeTo: source.url).absoluteString) }
            var tag = removing("CLOSED-CAPTIONS", from: variant.0)
            if pickedAudio == nil { tag = removing("AUDIO", from: tag) }
            if pickedSub == nil { tag = removing("SUBTITLES", from: tag) }
            // Drop unrelated renditions, preload hints, session data and iframe-only variants.
            var kept = lines.filter { $0 == "#EXTM3U" || $0.hasPrefix("#EXT-X-VERSION:") || $0 == "#EXT-X-INDEPENDENT-SEGMENTS" || $0.hasPrefix("#EXT-X-SESSION-KEY:") }
            if let pickedAudio {
                var line = pickedAudio.replacingOccurrences(of: "DEFAULT=NO", with: "DEFAULT=YES").replacingOccurrences(of: "AUTOSELECT=NO", with: "AUTOSELECT=YES")
                if attribute("AUTOSELECT", in: line) == nil { line += ",AUTOSELECT=YES" }
                kept.append(line)
            }
            if let pickedSub { kept.append(pickedSub.replacingOccurrences(of: "DEFAULT=YES", with: "DEFAULT=NO")) }
            kept += [tag, variant.1.absoluteString]; root = kept.joined(separator: "\n")
        }
        plan.entry = "index.m3u8"
        // Preserve the chosen audio default; StreamPlaylist.rewrite normally prefers English.
        plan.playlists[plan.entry] = try rewrite(root, base: source.url, headers: source.headers, depth: 0)
        while !pending.isEmpty {
            try Task.checkCancellation()
            let (url, name, depth) = pending.removeFirst()
            guard depth <= 4 else { throw StreamFailure("The source has too many nested playlists.") }
            let body: String
            if let generated = source.playlists[url] { body = generated }
            else { body = try await fetch(url, source.headers) }
            try validate(body)
            if !body.contains("#EXT-X-STREAM-INF:") && !body.contains("#EXT-X-ENDLIST") { throw StreamFailure("Only finished VOD playlists can be downloaded.") }
            guard !body.contains("#EXT-X-STREAM-INF:") else { throw StreamFailure("Nested master playlists are not supported for downloads.") }
            plan.playlists[name] = try rewrite(body, base: url, headers: source.headers, depth: depth,
                                              track: audioLists.contains(url.absoluteString) ? .audio : subtitleLists.contains(url.absoluteString) ? .subtitle : .video)
        }
        if !master.contains("#EXT-X-STREAM-INF:") && !master.contains("#EXT-X-ENDLIST") { throw StreamFailure("Live streams cannot be saved as a finished download.") }
        if subtitles && !plan.playlists[plan.entry, default: ""].contains("TYPE=SUBTITLES") {
            try addSidecars(source, required: true)
            if let sub = plan.subtitles.first, source.duration > 0 {
                let subName = "sidecar.m3u8"
                plan.playlists[subName] = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(Int(ceil(source.duration)))\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:\(source.duration),\n\(sub.name)\n#EXT-X-ENDLIST\n"
                var text = plan.playlists[plan.entry]!
                if !text.contains("#EXT-X-STREAM-INF:") {
                    plan.playlists["video.m3u8"] = text
                    text = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\nvideo.m3u8\n"
                }
                let media = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"offline-subs\",NAME=\"English\",LANGUAGE=\"en\",DEFAULT=NO,AUTOSELECT=YES,URI=\"\(subName)\""
                text = text.components(separatedBy: "\n").map { $0.hasPrefix("#EXT-X-STREAM-INF:") ? removing("SUBTITLES", from: $0) + ",SUBTITLES=\"offline-subs\"" : $0 }.joined(separator: "\n")
                plan.playlists[plan.entry] = text.replacingOccurrences(of: "#EXTM3U", with: "#EXTM3U\n" + media)
            }
        }
        guard !plan.resources.isEmpty else { throw StreamFailure("No downloadable media was found.") }
        return plan
    }

    private func addSidecars(_ source: StreamSource, required: Bool) throws {
        for sub in source.subtitles.filter({ language($0.language, matches: "en") }).prefix(1) {
            let name = try register(sub.url, kind: .sidecar, headers: sub.headers.isEmpty ? source.headers : sub.headers, optional: !required)
            plan.subtitles.append(.init(name: name, language: sub.language, label: sub.label))
        }
    }
    private func register(_ url: URL, kind: DownloadPlan.Kind, headers: [String: String], optional: Bool = false,
                          range: DownloadByteRange? = nil, duration: Double? = nil, track: DownloadPlan.Track? = nil) throws -> String {
        _ = try StreamTools.mediaURL(url.absoluteString)
        let key = kind.rawValue + url.absoluteString + headers.sorted(by: { $0.key < $1.key }).description + (range?.header ?? "")
        if let name = registered[key] {
            if let duration, let i = plan.resources.firstIndex(where: { $0.name == name }) { plan.resources[i].duration = (plan.resources[i].duration ?? 0) + duration }
            return name
        }
        guard registered.count < limit else { throw StreamFailure("This download contains too many files.") }
        let ext = kind == .video ? "mp4" : kind == .key ? "key" : kind == .subtitle || kind == .sidecar ? "vtt"
            : ["mp4", "m4s", "cmfa", "cmfv", "aac"].contains(url.pathExtension.lowercased()) ? url.pathExtension.lowercased() : "ts"
        let name = "file\(registered.count).\(ext)"
        registered[key] = name
        plan.resources.append(.init(name: name, url: url, headers: headers, kind: kind, optional: optional, byteRange: range, duration: duration, track: track))
        return name
    }
    private func rewrite(_ text: String, base: URL, headers: [String: String], depth: Int, track: DownloadPlan.Track = .video) throws -> String {
        for line in text.components(separatedBy: .newlines) where line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") {
            guard ["NONE", "AES-128"].contains(attribute("METHOD", in: line) ?? ""), attribute("KEYFORMAT", in: line) == nil || attribute("KEYFORMAT", in: line) == "identity" else {
                throw StreamFailure("This source uses encryption that cannot be saved by this downloader.")
            }
        }
        // Our master is already reduced to the intended audio track. Avoid changing its default.
        let prepared = try DownloadRangePlaylist.prepare(text, base: base)
        var cursors: [String: Int] = [:]
        let rewritten = try StreamPlaylist.rewrite(prepared.text, base: base) { url, kind in
            let index = cursors[url.absoluteString, default: 0]; cursors[url.absoluteString] = index + 1
            let reference = prepared.references[url.absoluteString]?[index]
            if kind == .playlist {
                let key = "playlist" + url.absoluteString
                if let name = registered[key] { return name }
                guard registered.count < limit else { throw StreamFailure("This download contains too many files.") }
                let name = "list\(registered.count).m3u8"; registered[key] = name
                pending.append((url, name, depth + 1)); return name
            }
            return try register(url, kind: kind == .key ? .key : kind == .subtitle ? .subtitle : .segment, headers: headers,
                                range: reference?.range, duration: reference?.duration,
                                track: kind == .subtitle ? .subtitle : kind == .key ? nil : track)
        }
        return rewritten.components(separatedBy: "\n").map { line in
            line.hasPrefix("#EXT-X-MEDIA:") && attribute("TYPE", in: line) == "AUDIO"
                ? line.replacingOccurrences(of: "DEFAULT=NO", with: "DEFAULT=YES").replacingOccurrences(of: "AUTOSELECT=NO", with: "AUTOSELECT=YES") : line
        }.joined(separator: "\n")
    }
    private func validate(_ text: String) throws {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U"), text.utf8.count <= 2 * 1024 * 1024 else { throw StreamFailure("Invalid download playlist.") }
    }
    private func attribute(_ name: String, in line: String) -> String? {
        StreamTools.capture("(?:[:,])" + name + #"=(?:"([^"]*)"|([^,]*))"#, in: line)
            ?? StreamTools.capture("(?:[:,])" + name + #"=(?:"([^"]*)"|([^,]*))"#, in: line, group: 2)
    }
    private func language(_ value: String?, matches wanted: String) -> Bool {
        let aliases = ["eng": "en", "jpn": "ja", "kor": "ko", "ita": "it", "spa": "es", "fra": "fr", "fre": "fr", "deu": "de", "ger": "de", "por": "pt", "ara": "ar", "hin": "hi", "zho": "zh", "chi": "zh"]
        let code = (value ?? "").lowercased().split(separator: "-").first.map(String.init) ?? ""
        let desired = wanted.lowercased().split(separator: "-").first.map(String.init) ?? wanted
        return (aliases[code] ?? code) == (aliases[desired] ?? desired)
    }
    private func removing(_ name: String, from line: String) -> String {
        line.replacingOccurrences(of: ",?" + name + #"="[^"]*""#, with: "", options: .regularExpression)
    }
}

enum DownloadFiles {
    /// Some CDNs ignore Range and return 200. Keep only the requested bytes without buffering
    /// the backing file. A proper 206 must match both Content-Range and the saved file length.
    static func normalizeRange(_ file: URL, resource: DownloadPlan.Resource, status: Int, contentRange: String?) throws {
        guard let range = resource.byteRange else { return }
        guard range.offset >= 0, range.length > 0, !range.offset.addingReportingOverflow(range.length).overflow else { throw StreamFailure("Invalid saved byte range.") }
        if status == 206 {
            let pattern = #"^bytes (\d+)-(\d+)/(?:\d+|\*)$"#
            guard let value = contentRange, let first = StreamTools.capture(pattern, in: value).flatMap(Int64.init),
                  let last = StreamTools.capture(pattern, in: value, group: 2).flatMap(Int64.init),
                  first == range.offset, last == range.offset + range.length - 1, size(file) == range.length else { throw StreamFailure("The source returned the wrong HLS byte range.") }
            return
        }
        guard size(file) >= range.offset + range.length else { throw StreamFailure("The source returned an incomplete HLS backing file.") }
        if range.offset == 0 && size(file) == range.length { return }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".range")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw StreamFailure("The HLS byte range could not be saved.") }
        let input = try FileHandle(forReadingFrom: file), output = try FileHandle(forWritingTo: temporary)
        defer { try? input.close(); try? output.close() }
        try input.seek(toOffset: UInt64(range.offset))
        var left = range.length
        while left > 0 {
            let bytes = try input.read(upToCount: Int(min(65536, left))) ?? Data()
            guard !bytes.isEmpty else { throw StreamFailure("The HLS byte range was truncated.") }
            try output.write(contentsOf: bytes); left -= Int64(bytes.count)
        }
        try output.close(); try input.close()
        try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: temporary, to: file)
    }
    /// Managed names only. Reject traversal, absolute paths and symlink escapes.
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 240 && !name.hasPrefix(".") && !name.contains("..")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:\"?*<>|#%")) == nil
            && !URL(fileURLWithPath: name).pathExtension.isEmpty
    }
    static func file(_ name: String, in directory: URL) throws -> URL {
        guard isSafeName(name) else { throw StreamFailure("Invalid offline filename.") }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(name)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) == nil else { throw StreamFailure("Invalid offline file location.") }
        let file = candidate.resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == root.path else { throw StreamFailure("Invalid offline file location.") }
        return file
    }
    static func size(_ url: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0 }
    static func range(_ header: String?, length: Int64) -> (start: Int64, count: Int64)? {
        guard length > 0 else { return header == nil ? (0, 0) : nil }
        guard let header else { return (0, length) }
        guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            let count = min(length, suffix); return (length - count, count)
        }
        guard let start = Int64(parts[0]), start >= 0, start < length else { return nil }
        let end = parts[1].isEmpty ? length - 1 : Int64(parts[1]) ?? -1
        guard end >= start else { return nil }; return (start, min(end, length - 1) - start + 1)
    }
    /// Called on a file queue, never buffering an MP4 or HLS backing file in memory.
    static func validate(_ file: URL, kind: DownloadPlan.Kind) throws {
        guard size(file) > 0 else { throw StreamFailure("The source returned an empty download.") }
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 512) ?? Data()
        if kind == .key {
            guard size(file) == 16 else { throw StreamFailure("The source returned an invalid encryption key.") }
        } else if kind == .video {
            guard prefix.prefix(80).range(of: Data("ftyp".utf8)) != nil else { throw StreamFailure("The source did not return an MP4 file.") }
        } else {
            let text = String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !text.hasPrefix("<html"), !text.hasPrefix("<!doctype"), !text.hasPrefix("{\"error"), !text.hasPrefix("{\"message") else { throw StreamFailure("The source returned an error instead of media.") }
        }
        if kind == .sidecar {
            guard size(file) <= 2 * 1024 * 1024 else { throw StreamFailure("Subtitle file is too large.") }
            let text = try String(contentsOf: file, encoding: .utf8)
            try Data(StreamPlaylist.webVTT(text).utf8).write(to: file, options: .atomic)
        }
    }
}
