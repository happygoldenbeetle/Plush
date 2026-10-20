import Foundation

/// Opt-in HTTP-only compatibility probes. Never starts a player or downloads a full video.
@main struct DownloadLiveChecks {
    static func main() async throws {
        let media = [
            StreamMedia(type: "tv", id: 93405, title: "Squid Game", aliases: ["Squid Game"], year: 2021, language: "ko", countries: ["KR"], anime: false, season: 1, episode: 1),
            StreamMedia(type: "tv", id: 85937, title: "Demon Slayer: Kimetsu no Yaiba", aliases: ["Demon Slayer: Kimetsu no Yaiba"], year: 2019, language: "ja", countries: ["JP"], anime: true, season: 1, episode: 1)
        ]
        for item in media {
            let source = try await item.anime ? MovieBoxStreamProvider().resolve(item) : VixStreamProvider.resolve(item)
            let plan = try await DownloadPlanner().build(source: source, audioLanguage: item.language)
            let names = Set(plan.resources.map(\.name)).union(plan.playlists.keys)
            for text in plan.playlists.values {
                guard !text.contains("https://"), !text.contains("http://") else { throw StreamFailure("Remote reference in offline manifest") }
                for line in text.components(separatedBy: .newlines) where !line.isEmpty {
                    if !line.hasPrefix("#"), !names.contains(line) { throw StreamFailure("Unregistered offline media reference") }
                    let regex = try NSRegularExpression(pattern: #"URI="([^"]+)""#)
                    for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                        if let range = Range(match.range(at: 1), in: line), !names.contains(String(line[range])) { throw StreamFailure("Unregistered offline rendition reference") }
                    }
                }
            }
            print("PASS: \(source.provider), HLS=\(plan.hls), \(plan.playlists.count) saved playlists, \(plan.resources.count) resources, quality=\(plan.height ?? 0)")
        }
    }
}
