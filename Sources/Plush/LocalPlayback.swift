import Foundation

struct LocalPlayback: Sendable {
    let url: URL
    let provider: String
    let qualityURLs: [Int: URL]
    let preferredAudioLanguage: String
    let relay: MediaRelay?
    /// The title as the sources see it; its `providers` are what the player's Source menu offers.
    /// Nil for a download.
    var media: StreamMedia? = nil
    /// A download still in progress plays the part saved so far, which ends at `savedUntil`
    /// seconds (0 for anything complete); the player reloads there to carry on. `length` is the
    /// whole video's.
    var savedUntil: Double = 0
    var length: Double = 0
    func stop() { relay?.stop() }

    /// The sources a title can be played from by name (not "Downloaded").
    static let streamSources: Set<String> = ["NetMirror", "VixSrc", "MovieBox", "KissKH", "VidSrc"]

    /// With a `provider`, only that source is tried and a download is skipped. A `preferred` source
    /// is tried first, briefly, and the usual order follows if it can't play the title.
    @MainActor static func resolve(_ request: PlaybackRequest, provider: String? = nil, preferred: String? = nil) async throws -> LocalPlayback {
        if provider == nil, let offline = try await DownloadManager.shared.offlinePlayback(for: request) { return offline }
        if provider == nil, let preferred, streamSources.contains(preferred) {
            let started = ContinuousClock.now
            do {
                let found = try await withThrowingTaskGroup(of: LocalPlayback.self) { group in
                    group.addTask { try await resolve(request, provider: preferred) }
                    group.addTask { try await Task.sleep(for: .seconds(15)); throw StreamFailure() }
                    defer { group.cancelAll() }
                    guard let first = try await group.next() else { throw StreamFailure() }
                    return first
                }
                RemoteLog.info("playback", "\(request.title): resumed from the remembered source, \(preferred)")
                return found
            } catch {
                try Task.checkCancellation()
                let wait = (ContinuousClock.now - started).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
                RemoteLog.warning("playback", "\(request.title): remembered source \(preferred) couldn't play it after \(wait); trying the usual order",
                                  details: error.localizedDescription)
            }
        }
        let (target, source) = try await resolveSource(request, provider: provider, allowLocalVerification: provider != nil)
        try Task.checkCancellation()
        let relay = try MediaRelay(source: source)
        do {
            let started = try await relay.start()
            try Task.checkCancellation()
            return LocalPlayback(url: started.url, provider: source.provider, qualityURLs: started.qualityURLs,
                                 preferredAudioLanguage: target.isKorean ? (target.language.isEmpty ? "ko" : target.language) : "en", relay: relay, media: target)
        } catch { relay.stop(); throw error }
    }

    /// Shared resolution for playback and downloads. Downloads never start a player or relay.
    @MainActor static func resolveSource(_ request: PlaybackRequest, provider: String? = nil,
                                        allowLocalVerification: Bool = true) async throws -> (StreamMedia, StreamSource) {
        let item = request.item
        var media = StreamMedia(type: item.mediaType.rawValue, id: item.tmdbID, title: item.title, aliases: [item.title],
                                year: Int(item.year ?? "") ?? 0, language: "", countries: [], anime: false,
                                season: request.season ?? 1, episode: request.episode ?? 1)
        struct Metadata: Decodable, Sendable {
            var title: String?, name: String?, originalTitle: String?, originalName: String?, originalLanguage: String?
            var originCountry: [String]?, productionCountries: [Country]?, genres: [Genre]?, alternativeTitles: Alternatives?
            struct Country: Decodable, Sendable { var iso31661: String }
            struct Genre: Decodable, Sendable { var id: Int }
            struct Alternatives: Decodable, Sendable { var titles: [Title]?, results: [Title]? }
            struct Title: Decodable, Sendable { var title: String }
        }
        // Reuse the existing TMDB client and its cache; there is no second API key or server.
        let path = "/\(media.type)/\(media.id)"
        if let metadata = try? await withThrowingTaskGroup(of: Metadata.self, returning: Metadata.self, body: { group in
            group.addTask { try await TMDB.get(path, ["append_to_response": "alternative_titles"]) }
            group.addTask { try await Task.sleep(for: .seconds(10)); throw StreamFailure() }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw StreamFailure() }; return value
        }) {
            media.language = metadata.originalLanguage ?? ""
            media.countries = metadata.originCountry ?? metadata.productionCountries?.map(\.iso31661) ?? []
            media.anime = media.language == "ja" && (metadata.genres ?? []).contains { $0.id == 16 }
            var seen = Set<String>()
            media.aliases = [item.title, metadata.title, metadata.name, metadata.originalTitle, metadata.originalName].compactMap { $0 }
                + (metadata.alternativeTitles?.titles ?? metadata.alternativeTitles?.results ?? []).map(\.title)
            media.aliases = media.aliases.filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        try Task.checkCancellation()
        let target = media
        let source = try await withThrowingTaskGroup(of: StreamSource.self) { group in
            group.addTask {
                if let provider {
                    switch provider {
                    case "MovieBox": return try await MovieBoxStreamProvider().resolve(target)
                    case "KissKH": return try await KissStreamProvider.resolve(target)
                    case "NetMirror": return try await NetMirrorStreamProvider.shared.resolve(target)
                    case "VidSrc": return try await VidSrcStreamProvider().resolve(target)
                    default: return try await VixStreamProvider.resolve(target)
                    }
                }
                return try await StreamSelection.resolve(target) { provider in
                    switch provider {
                    case "MovieBox": return try await MovieBoxStreamProvider().resolve(target)
                    case "KissKH": return try await KissStreamProvider.resolve(target)
                    case "NetMirror": return try await NetMirrorStreamProvider.shared.resolve(target, allowLocalVerification: allowLocalVerification)
                    case "VidSrc": return try await VidSrcStreamProvider().resolve(target)
                    default: return try await VixStreamProvider.resolve(target)
                    }
                }
            }
            // Keep the chain's existing budget. Automatic playback never waits for native
            // NetMirror verification; explicit requests/downloads may still await preparation.
            let timeout: Double = provider == nil || provider == "NetMirror" ? 110 : 45
            group.addTask { try await Task.sleep(for: .seconds(timeout)); throw StreamFailure("The video sources took too long to respond. Try again.") }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw StreamFailure() }; return result
        }
        try Task.checkCancellation()
        return (target, source)
    }
}
