import Foundation

/// Opt in live native HLS download planning and one 1 KB media sample.
/// Does not save or download a complete movie.
@main struct VidSrcDownloadChecks {
    static func main() async throws {
        let media = StreamMedia(type: "movie", id: 27205, title: "Inception", aliases: ["Inception"], year: 2010,
                                language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
        let source = try await VidSrcStreamProvider().resolve(media)
        let plan = try await DownloadPlanner().build(source: source, height: 1080)
        guard plan.hls, !plan.resources.isEmpty, plan.height != nil,
              plan.resources.allSatisfy({ $0.headers == source.headers }),
              plan.playlists.values.allSatisfy({ !$0.contains("https://") && !$0.contains("http://") }),
              let resource = plan.resources.first(where: { $0.kind == .segment }) else {
            throw StreamFailure("VidSrc did not produce a closed native download plan with provider headers.")
        }
        let sample = try await StreamTools.sample(resource.url, headers: resource.headers)
        // The sampled stream is MPEG TS even when its CDN declares text/html.
        guard sample.count > 376, (0..<188).contains(where: { sample[$0] == 0x47 && sample[$0 + 188] == 0x47 && sample[$0 + 376] == 0x47 }) else {
            throw StreamFailure("VidSrc download sample was not MPEG TS video.")
        }
        print("PASS LIVE: VidSrc download plan, \(plan.height!) pixel height, \(plan.resources.count) resources, local playlist references, provider headers, valid MPEG TS sample")
    }
}
