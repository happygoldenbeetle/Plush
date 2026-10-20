import Foundation

/// Parse the closed local graph once. Readiness advances only across complete segments and
/// their key/map dependencies; download order interleaves renditions by presentation time.
struct DownloadEvent: Sendable {
    struct Segment: Sendable {
        let lines: String
        let duration: Double
        let start: Double
        let file: String
        let dependencies: Set<String>
    }
    struct Media: Sendable {
        let name: String
        let header: String
        let track: DownloadPlan.Track
        let segments: [Segment]
    }
    let media: [Media]
    let masters: [String: String]
    let orderedResources: [DownloadPlan.Resource]
    var counts: [Int]
    var seconds: [Double]
    var playableSeconds: Double {
        // Do not open a master that points at an empty selected audio/subtitle rendition.
        guard counts.allSatisfy({ $0 > 0 }) else { return 0 }
        let required = media.indices.filter { media[$0].track != .subtitle }
        return required.map { seconds[$0] }.min() ?? 0
    }
    var readySegments: Int { media.indices.filter { media[$0].track == .video }.map { counts[$0] }.reduce(0, +) }
    var totalSegments: Int { media.filter { $0.track == .video }.map { $0.segments.count }.reduce(0, +) }

    init(plan: DownloadPlan) {
        var roles: [String: DownloadPlan.Track] = [:], sessionKeys = Set<String>()
        for text in plan.playlists.values where text.contains("#EXT-X-STREAM-INF:") {
            for line in text.components(separatedBy: .newlines) {
                if line.hasPrefix("#EXT-X-MEDIA:"), let uri = StreamTools.capture(#"URI="([^"]+)""#, in: line) {
                    roles[uri] = line.contains("TYPE=AUDIO") ? .audio : .subtitle
                }
                if line.hasPrefix("#EXT-X-SESSION-KEY:"), let uri = StreamTools.capture(#"URI="([^"]+)""#, in: line) { sessionKeys.insert(uri) }
            }
        }
        var lists: [Media] = [], masters: [String: String] = [:]
        for (name, text) in plan.playlists.sorted(by: { $0.key < $1.key }) {
            if text.contains("#EXT-X-STREAM-INF:") { masters[name] = text; continue }
            var header: [String] = [], pending: [String] = [], key: String?, map: String?, duration = 0.0, start = 0.0
            var segments: [Segment] = []
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line == "#EXT-X-ENDLIST" || line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") || line.hasPrefix("#EXT-X-START:") { continue }
                if ["#EXTM3U", "#EXT-X-VERSION:", "#EXT-X-TARGETDURATION:", "#EXT-X-MEDIA-SEQUENCE:", "#EXT-X-DISCONTINUITY-SEQUENCE:", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-I-FRAMES-ONLY"].contains(where: { line.hasPrefix($0) }) {
                    header.append(line); continue
                }
                if line.hasPrefix("#EXT-X-KEY:") { key = line.contains("METHOD=NONE") ? nil : StreamTools.capture(#"URI="([^"]+)""#, in: line) }
                if line.hasPrefix("#EXT-X-MAP:") { map = StreamTools.capture(#"URI="([^"]+)""#, in: line) }
                if line.hasPrefix("#EXTINF:") {
                    let value = Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0
                    duration = value.isFinite && value > 0 && value < Double(Int32.max) ? value : 0
                }
                pending.append(line)
                if !line.hasPrefix("#") {
                    var dependencies = sessionKeys; dependencies.insert(line)
                    if let key { dependencies.insert(key) }; if let map { dependencies.insert(map) }
                    segments.append(.init(lines: pending.joined(separator: "\n") + "\n", duration: duration, start: start, file: line, dependencies: dependencies))
                    start += duration; pending = []; duration = 0
                }
            }
            if !header.contains(where: { $0.hasPrefix("#EXT-X-TARGETDURATION:") }) {
                header.append("#EXT-X-TARGETDURATION:\(max(1, Int(ceil(segments.map(\.duration).max() ?? 1))))")
            }
            header += ["#EXT-X-PLAYLIST-TYPE:EVENT", "#EXT-X-START:TIME-OFFSET=0,PRECISE=YES"]
            lists.append(.init(name: name, header: header.joined(separator: "\n") + "\n", track: roles[name] ?? .video, segments: segments))
        }
        media = lists; self.masters = masters; counts = Array(repeating: 0, count: lists.count); seconds = Array(repeating: 0, count: lists.count)
        var priority: [String: (Int, Double)] = [:]
        for resource in plan.resources where resource.kind == .sidecar { priority[resource.name] = (0, 0) }
        for list in lists {
            for segment in list.segments {
                for dependency in segment.dependencies where dependency != segment.file {
                    if let old = priority[dependency], old.1 <= segment.start { continue }
                    priority[dependency] = (0, segment.start)
                }
                let value = (list.track == .subtitle ? 1 : 2, segment.start)
                if let old = priority[segment.file], old.1 < value.1 || (old.1 == value.1 && old.0 <= value.0) { continue }
                priority[segment.file] = value
            }
        }
        orderedResources = plan.resources.enumerated().sorted { a, b in
            let x = priority[a.element.name] ?? (1, 0), y = priority[b.element.name] ?? (1, 0)
            return x.1 != y.1 ? x.1 < y.1 : x.0 != y.0 ? x.0 < y.0 : a.offset < b.offset
        }.map { $0.element }
    }
    mutating func advance(finished: Set<String>) {
        for i in media.indices {
            while counts[i] < media[i].segments.count {
                let segment = media[i].segments[counts[i]]
                guard segment.duration > 0, segment.dependencies.isSubset(of: finished) else { break }
                counts[i] += 1; seconds[i] += segment.duration
            }
        }
    }
}

@propertyWrapper struct DownloadReadySeconds: Codable, Sendable {
    var wrappedValue: Double
    init(wrappedValue: Double = 0) { self.wrappedValue = wrappedValue }
    init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Double.self) }
    func encode(to encoder: any Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(wrappedValue) }
}
extension KeyedDecodingContainer {
    func decode(_ type: DownloadReadySeconds.Type, forKey key: Key) throws -> DownloadReadySeconds {
        try decodeIfPresent(type, forKey: key) ?? DownloadReadySeconds()
    }
}

enum DownloadFastStart {
    /// Only inspect top-level atom headers. Never load moov or mdat into memory.
    static func readable(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let available = DownloadFiles.size(file)
        var offset: Int64 = 0, moov = false, ftyp = false
        for _ in 0..<128 {
            guard offset <= available - 8, (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? handle.read(upToCount: 16), data.count >= 8 else { return false }
            let size = data.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let type = String(decoding: data[4..<8], as: UTF8.self)
            let header: UInt64 = size == 1 ? 16 : 8
            let length = size == 1 && data.count == 16 ? data[8..<16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } : size
            if type == "mdat" { return (size == 0 || length >= header) && ftyp && moov && available > offset + Int64(header) }
            guard length >= header, length <= UInt64(Int64.max), length <= UInt64(available - offset) else { return false }
            if type == "ftyp" { ftyp = true }; if type == "moov" { moov = true }
            offset += Int64(length)
        }
        return false
    }
}
