import Foundation

enum StreamResourceKind: String, Sendable { case playlist, subtitle, key, segment, video }

enum StreamPlaylist {
    /// Rewrites all HLS URI forms, including audio, subtitles, encryption keys and fMP4 maps.
    static func rewrite(_ text: String, base: URL, register: (URL, StreamResourceKind) throws -> String) throws -> String {
        let master = text.contains("#EXT-X-STREAM-INF:")
        let uri = try NSRegularExpression(pattern: #"URI="([^"]+)""#)
        return try text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { input in
            var line = input.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return input }
            if !line.hasPrefix("#") {
                let url = try StreamTools.mediaURL(line, relativeTo: base)
                return try register(url, master ? .playlist : url.pathExtension.lowercased() == "vtt" ? .subtitle : .segment)
            }
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO") {
                let english = line.range(of: #"LANGUAGE="(?:en|eng|en-[^"]+)""#, options: [.regularExpression, .caseInsensitive]) != nil
                line = line.replacingOccurrences(of: "DEFAULT=(YES|NO)", with: "DEFAULT=\(english ? "YES" : "NO")", options: .regularExpression)
                // RFC 8216 requires AUTOSELECT=YES when DEFAULT=YES. VixSrc's
                // English track starts with both flags NO; promoting only DEFAULT
                // produces a master AVPlayer rejects (CoreMedia -12642).
                if english {
                    line = line.contains("AUTOSELECT=")
                        ? line.replacingOccurrences(of: "AUTOSELECT=(YES|NO)", with: "AUTOSELECT=YES", options: .regularExpression)
                        : line + ",AUTOSELECT=YES"
                }
            }
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=SUBTITLES") { line = line.replacingOccurrences(of: "DEFAULT=YES", with: "DEFAULT=NO") }
            let matches = uri.matches(in: line, range: NSRange(line.startIndex..., in: line))
            for match in matches.reversed() {
                guard let valueRange = Range(match.range(at: 1), in: line) else { continue }
                let url = try StreamTools.mediaURL(String(line[valueRange]), relativeTo: base)
                let kind: StreamResourceKind = line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") ? .key
                    : line.hasPrefix("#EXT-X-MAP:") ? .segment : url.pathExtension.lowercased() == "vtt" ? .subtitle : .playlist
                line.replaceSubrange(valueRange, with: try register(url, kind))
            }
            return line
        }.joined(separator: "\n")
    }

    /// Ties cue time 0 to the video's first timestamp. A sidecar file's cues count from the start
    /// of playback, but the segments' clock often starts later (1.4 s is common, sometimes 10 s),
    /// and pinning cues to 0 shows every line that much early.
    static func timestampMap(_ start: Int64) -> String { "X-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:\(max(0, start))" }
    /// Replaces the map line of a converted file, for subtitles saved before the start was known.
    static func remap(_ vtt: String, start: Int64) -> String {
        vtt.replacingOccurrences(of: #"X-TIMESTAMP-MAP=[^\n]*"#, with: timestampMap(start), options: .regularExpression)
    }
    static func webVTT(_ text: String, start: Int64 = 0) throws -> String {
        let text = text.replacingOccurrences(of: "\u{feff}", with: "").replacingOccurrences(of: "\r", with: "")
        let blocks = text.components(separatedBy: try NSRegularExpression(pattern: #"\n\s*\n"#))
        var cues: [String] = [], seen = Set<String>()
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            guard let index = lines.firstIndex(where: { $0.range(of: #"\d{2}:\d{2}(?::\d{2})?[.,]\d{3}\s*-->"#, options: .regularExpression) != nil }) else { continue }
            let timing = lines[index].replacingOccurrences(of: #"(\d),(\d{3})"#, with: "$1.$2", options: .regularExpression)
            let body = lines.dropFirst(index + 1).joined(separator: "\n").replacingOccurrences(of: #"</?(?:font|span)[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive]).trimmingCharacters(in: .whitespacesAndNewlines)
            let cue = timing + "\n" + body
            if !body.isEmpty, seen.insert(cue).inserted { cues.append(cue) }
        }
        guard cues.count >= 10 else { throw StreamFailure("This source has no usable subtitle dialogue.") }
        return "WEBVTT\n" + timestampMap(start) + "\n\n" + cues.joined(separator: "\n\n") + "\n"
    }
}

private extension String {
    func components(separatedBy regex: NSRegularExpression) -> [String] {
        let source = self as NSString
        var result: [String] = [], start = 0
        for match in regex.matches(in: self, range: NSRange(location: 0, length: source.length)) {
            result.append(source.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = NSMaxRange(match.range)
        }
        result.append(source.substring(from: start)); return result
    }
}
