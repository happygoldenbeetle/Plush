import Foundation

struct LocalPlayback: Sendable {
    let url: URL
    let provider: String
    let qualityURLs: [Int: URL]
    let preferredAudioLanguage: String
    let relay: MediaRelay?
    var media: StreamMedia? = nil
    func stop() { relay?.stop() }

    @MainActor static func resolve(_ request: PlaybackRequest, provider: String? = nil) async throws -> LocalPlayback {
        if provider == nil || provider == "Downloaded" {
            if let offline = try await DownloadManager.shared.offlinePlayback(for: request) { return offline }
            if provider == "Downloaded" { throw StreamFailure("The downloaded video is no longer available.") }
        }
        let (target, source) = try await resolveSource(request, provider: provider, allowLocalVerification: provider != nil)
        return try await prepare(media: target, source: source)
    }

    @MainActor static func prepare(media target: StreamMedia, source: StreamSource) async throws -> LocalPlayback {
        try Task.checkCancellation()
        let relay = try MediaRelay(source: source)
        do {
            let started = try await relay.start()
            try Task.checkCancellation()
            return LocalPlayback(url: started.url, provider: source.provider, qualityURLs: started.qualityURLs,
                                 preferredAudioLanguage: target.isKorean ? (target.language.isEmpty ? "ko" : target.language) : "en", relay: relay, media: target)
        } catch { relay.stop(); throw error }
    }

    @MainActor static func media(for request: PlaybackRequest) async throws -> StreamMedia {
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
        return media
    }

    /// Shared resolution for playback and downloads. Downloads never start a player or relay.
    @MainActor static func resolveSource(_ request: PlaybackRequest, provider: String? = nil,
                                        allowLocalVerification: Bool = true) async throws -> (StreamMedia, StreamSource) {
        let target = try await media(for: request)
        if let provider {
            return (target, try await resolveProvider(provider, media: target, allowLocalVerification: allowLocalVerification))
        }
        let source = try await withThrowingTaskGroup(of: StreamSource.self) { group in
            group.addTask {
                return try await StreamSelection.resolve(target) { provider in
                    try await resolveProvider(provider, media: target, allowLocalVerification: allowLocalVerification)
                }
            }
            // Keep the chain's existing budget. Automatic playback never waits for native
            // NetMirror verification; explicit requests/downloads may still await preparation.
            group.addTask { try await Task.sleep(for: .seconds(110)); throw StreamFailure("The video sources took too long to respond. Try again.") }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw StreamFailure() }; return result
        }
        try Task.checkCancellation()
        return (target, source)
    }

    /// Explicit selection never silently falls through to a different provider.
    static func resolveProvider(_ provider: String, media: StreamMedia, allowLocalVerification: Bool = false,
                                timeout: Double? = nil) async throws -> StreamSource {
        try await withThrowingTaskGroup(of: StreamSource.self) { group in
            group.addTask {
                switch provider {
                case "VixSrc": return try await VixStreamProvider.resolve(media)
                case "MovieBox": return try await MovieBoxStreamProvider().resolve(media)
                case "KissKH": return try await KissStreamProvider.resolve(media)
                case "NetMirror": return try await NetMirrorStreamProvider.shared.resolve(media, allowLocalVerification: allowLocalVerification)
                default: throw StreamFailure("Unknown video provider.")
                }
            }
            let limit = timeout ?? (provider == "NetMirror" && allowLocalVerification ? 110 : 45)
            group.addTask { try await Task.sleep(for: .seconds(limit)); throw StreamFailure("This provider took too long to respond. Try again.") }
            defer { group.cancelAll() }
            guard let source = try await group.next() else { throw StreamFailure() }
            try Task.checkCancellation()
            return source
        }
    }
}
