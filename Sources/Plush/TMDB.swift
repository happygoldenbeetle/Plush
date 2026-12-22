import Foundation
#if canImport(os)
import os
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking // Windows
#endif

// MARK: - Models

enum MediaType: String, Codable, Hashable, Sendable {
    case movie, tv

    var label: String { self == .movie ? "Movie" : "Series" }
}

/// A movie or show as it appears in rows, search results and My List.
struct MediaItem: Codable, Hashable, Identifiable, Sendable {
    let tmdbID: Int
    let mediaType: MediaType
    let title: String
    let overview: String
    let posterPath: String?
    let backdropPath: String?
    let voteAverage: Double
    let voteCount: Int
    let releaseDate: String?
    let genreIDs: [Int]

    /// Movies and shows can share TMDB ids, so the type is part of identity.
    var id: String { "\(mediaType.rawValue)-\(tmdbID)" }
    var year: String? { releaseDate.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
    /// Out by today (a film's release, a show's first episode). No date counts as not out yet.
    var isReleased: Bool {
        guard let releaseDate, let date = try? Date(String(releaseDate.prefix(10)), strategy: .iso8601.year().month().day()) else { return false }
        return date <= .now
    }
    var rating: String? { voteCount > 0 ? String(format: "%.1f", voteAverage) : nil }
    var posterURL: URL? { TMDB.image(posterPath, size: "w342") }
    var backdropURL: URL? { TMDB.image(backdropPath, size: "w1280") }
    var genreNames: [String] { genreIDs.compactMap { Genres.names[$0] } }
    /// Public TMDB page, used for sharing.
    var shareURL: URL { URL(string: "https://www.themoviedb.org/\(mediaType.rawValue)/\(tmdbID)")! }
}

struct CastMember: Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let character: String
    let profilePath: String?

    var photoURL: URL? { TMDB.image(profilePath, size: "w185") }
}

struct SeasonSummary: Hashable, Identifiable, Sendable {
    let seasonNumber: Int
    let name: String
    let episodeCount: Int

    var id: Int { seasonNumber }
}

struct Episode: Hashable, Identifiable, Sendable {
    let id: Int
    let episodeNumber: Int
    let name: String
    let overview: String
    let stillPath: String?
    let runtime: Int?
    let airDate: String?
    let voteAverage: Double

}

/// Everything the details page shows for one title.
/// A title's logo: the PNG is preferred; the SVG is a backup for titles with no usable PNG.
struct LogoArt: Hashable, Sendable {
    let svg: URL?
    let png: URL?
}

struct TitleDetails: Sendable {
    let item: MediaItem
    let tagline: String?
    let genres: [String]
    let runtimeMinutes: Int?
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let seasons: [SeasonSummary]
    let certification: String?
    let status: String?
    /// A show's last episode so far ("2015-02-18"), for its run of years.
    let lastAirDate: String?
    let cast: [CastMember]
    /// Director(s) for a film, creator(s) for a show, with photos; shown first in the cast row.
    let creators: [CastMember]
    let trailerKey: String?
    let similar: [MediaItem]
    var logo: LogoArt?

    var trailerURL: URL? { trailerKey.flatMap { URL(string: "https://www.youtube.com/watch?v=\($0)") } }

    /// "2008 – 2015" for a show that has finished, otherwise the first year.
    var yearsText: String? {
        guard let first = item.year else { return nil }
        guard item.mediaType == .tv, ["Ended", "Canceled"].contains(status ?? ""),
              let last = lastAirDate.flatMap({ $0.count >= 4 ? String($0.prefix(4)) : nil }), last != first else { return first }
        return "\(first) – \(last)"
    }

    /// A film's length, or a show's usual episode length: "1h 52m", "45m".
    var lengthText: String? {
        guard let runtimeMinutes, runtimeMinutes > 0 else { return nil }
        let h = runtimeMinutes / 60, m = runtimeMinutes % 60
        return h > 0 ? (m > 0 ? "\(h)h \(m)m" : "\(h)h") : "\(m)m"
    }

    var seasonsText: String? {
        guard item.mediaType == .tv, let numberOfSeasons, numberOfSeasons > 0 else { return nil }
        return numberOfSeasons == 1 ? "1 Season" : "\(numberOfSeasons) Seasons"
    }

    var runtimeText: String? {
        if let numberOfSeasons, item.mediaType == .tv {
            return numberOfSeasons == 1 ? "1 Season" : "\(numberOfSeasons) Seasons"
        }
        guard let runtimeMinutes, runtimeMinutes > 0 else { return nil }
        let h = runtimeMinutes / 60, m = runtimeMinutes % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}

// MARK: - Client

enum TMDBError: LocalizedError {
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .badStatus(401): "TMDB rejected the API key."
        case .badStatus(let code): "TMDB answered with error \(code)."
        }
    }
}

/// Thin wrapper over the TMDB v3 API (same key and endpoints as the Electron app's api.js).
enum TMDB {
    private static let apiKey = "0cc7f9b606eed786b0c5d01c1bb8e676"
    private static let base = URL(string: "https://api.themoviedb.org/3")!

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    static func image(_ path: String?, size: String) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")
    }

    static func get<T: Decodable & Sendable>(_ path: String, _ params: [String: String] = [:]) async throws -> T {
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        // English unless the caller says otherwise; an empty value leaves the parameter out.
        let params = ["language": "en-US"].merging(params) { $1 }.filter { !$0.value.isEmpty }
        components.queryItems = [URLQueryItem(name: "api_key", value: apiKey)]
            + params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let url = components.url!
        if let cached = ResponseCache.data(for: url) { return try decoder.decode(T.self, from: cached) }

        for attempt in 0..<3 {
            let (data, response) = try await URLSession.shared.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status == 429, attempt < 2 {
                // Rate limited — back off briefly and retry.
                try await Task.sleep(for: .seconds(1))
                continue
            }
            guard status == 200 else { throw TMDBError.badStatus(status) }
            let value: T = try decoder.decode(T.self, from: data)
            ResponseCache.insert(data, for: url)
            return value
        }
        throw TMDBError.badStatus(429)
    }

    /// Fetches a TMDB list endpoint. `type` is required for endpoints whose results lack `media_type`.
    /// `skipAnime` leaves out anime and its Chinese and Korean counterparts: animation in one of
    /// those languages or made there (Cyberpunk: Edgerunners is listed as English, Link Click is
    /// Chinese).
    static func list(_ path: String, _ params: [String: String] = [:], type: MediaType? = nil, skipAnime: Bool = false) async throws -> [MediaItem] {
        let page: Page = try await get(path, params)
        return page.results
            .filter { !skipAnime || !(($0.genreIds ?? []).contains(16)
                && (["ja", "zh", "cn", "ko"].contains($0.originalLanguage ?? "")
                    || ($0.originCountry ?? []).contains(where: ["JP", "CN", "KR", "TW"].contains))) }
            .compactMap { $0.item(defaultType: type) }
    }

    static func search(_ query: String) async throws -> [MediaItem] {
        try await list("/search/multi", ["query": query, "include_adult": "false"])
    }

    static func details(_ item: MediaItem) async throws -> TitleDetails {
        let raw: RawDetails = try await get("/\(item.mediaType.rawValue)/\(item.tmdbID)", [
            "append_to_response": item.mediaType == .movie
                ? "credits,videos,recommendations,similar,release_dates,images"
                : "credits,aggregate_credits,videos,recommendations,similar,content_ratings,images",
            "include_image_language": "en,null",
        ])
        var details = raw.details(type: item.mediaType)
        if let known = LogoChoice.known(for: item) {
            details.logo = known
            return details
        }
        // Only English and language-less images come with the details; when neither has a logo,
        // look through every language (e.g. a Chinese show's own logo) before falling back to text.
        if details.logo == nil, let all: RawImages = try? await get("/\(item.mediaType.rawValue)/\(item.tmdbID)/images", ["language": ""]) {
            details.logo = bestLogo(all)
        }
        details.logo = LogoChoice.remember(details.logo, for: item)
        return details
    }

    /// The title's IMDb id ("tt0111161"), or nil when TMDB doesn't have one.
    static func imdbID(for item: MediaItem) async throws -> String? {
        struct ExternalIDs: Decodable, Sendable { let imdbId: String? }
        let ids: ExternalIDs = try await get("/\(item.mediaType.rawValue)/\(item.tmdbID)/external_ids")
        return ids.imdbId.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func season(showID: Int, number: Int) async throws -> [Episode] {
        let raw: RawSeason = try await get("/tv/\(showID)/season/\(number)")
        return raw.episodes.map {
            Episode(
                id: $0.id, episodeNumber: $0.episodeNumber, name: $0.name, overview: $0.overview ?? "",
                stillPath: $0.stillPath, runtime: $0.runtime, airDate: $0.airDate, voteAverage: $0.voteAverage ?? 0
            )
        }
    }

    /// Logo plus portrait artwork for the Home hero. The hero is tall, so a textless poster (portrait key
    /// art framed for that shape) is used when TMDB has one; a 16:9 backdrop cropped to portrait often
    /// cuts the subject off.
    /// Throws when the lookup fails, so callers can tell "no logo" apart from "couldn't check".
    static func heroArt(for item: MediaItem) async throws -> (logo: LogoArt?, poster: String?) {
        // No language filter, so a title with only foreign-language logos still gets one.
        let raw: RawImages = try await get("/\(item.mediaType.rawValue)/\(item.tmdbID)/images", ["language": ""])
        let textless = (raw.posters ?? []).filter { $0.iso6391 == nil }
        let poster = textless.max { ($0.voteAverage ?? 0, $0.width ?? 0) < ($1.voteAverage ?? 0, $1.width ?? 0) }
        return (LogoChoice.known(for: item) ?? LogoChoice.remember(bestLogo(raw), for: item),
                PosterChoice.remember(poster?.filePath, for: item))
    }

    static var todayISO: String {
        Date.now.formatted(.iso8601.year().month().day())
    }

    /// Best logo: English, else language-less, and only when neither exists one in another language
    /// (e.g. a Chinese show's own logo). The top PNG, plus the top SVG as a backup.
    fileprivate static func bestLogo(_ images: RawImages) -> LogoArt? {
        let logos = images.logos ?? []
        let english = logos.filter { $0.iso6391 == "en" }
        let plain = logos.filter { $0.iso6391 == nil }
        let pool = !english.isEmpty ? english : !plain.isEmpty ? plain : logos
        func best(_ list: [RawImages.Logo]) -> String? {
            list.max { ($0.voteAverage ?? 0, $0.width ?? 0) < ($1.voteAverage ?? 0, $1.width ?? 0) }?.filePath
        }
        let isSVG = { (logo: RawImages.Logo) in logo.filePath.lowercased().hasSuffix(".svg") }
        let art = LogoArt(
            svg: image(best(pool.filter(isSVG)), size: "original"),
            png: image(best(pool.filter { !isSVG($0) }), size: "w500")
        )
        return art.svg == nil && art.png == nil ? nil : art
    }
}

// MARK: - Raw TMDB payloads

private struct Page: Decodable, Sendable {
    let results: [RawItem]
}

private struct RawItem: Decodable, Sendable {
    let id: Int
    let mediaType: String?
    let title: String?
    let name: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let voteAverage: Double?
    let voteCount: Int?
    let releaseDate: String?
    let firstAirDate: String?
    let genreIds: [Int]?
    let originalLanguage: String?
    let originCountry: [String]?

    func item(defaultType: MediaType?) -> MediaItem? {
        // search/multi also returns people; skip anything that isn't a movie or show.
        let type = mediaType.flatMap(MediaType.init(rawValue:)) ?? (mediaType == nil ? defaultType : nil)
        guard let type, let title = title ?? name, !title.isEmpty else { return nil }
        return MediaItem(
            tmdbID: id, mediaType: type, title: title, overview: overview ?? "",
            posterPath: posterPath, backdropPath: backdropPath,
            voteAverage: voteAverage ?? 0, voteCount: voteCount ?? 0,
            releaseDate: (releaseDate ?? firstAirDate).flatMap { $0.isEmpty ? nil : $0 },
            genreIDs: genreIds ?? []
        )
    }
}

private struct RawImages: Decodable, Sendable {
    struct Logo: Decodable, Sendable {
        let filePath: String
        let iso6391: String?
        let voteAverage: Double?
        let width: Int?

        enum CodingKeys: String, CodingKey {
            case filePath, voteAverage, width
            case iso6391 = "iso6391"
        }
    }
    let logos: [Logo]?
    /// Same fields as logos; `iso6391 == nil` marks textless key art.
    let posters: [Logo]?
}

private struct RawDetails: Decodable, Sendable {
    struct Named: Decodable, Sendable { let name: String }
    struct Person: Decodable, Sendable { let id: Int; let name: String; let profilePath: String? }
    struct AggregateCredits: Decodable, Sendable {
        struct Cast: Decodable, Sendable {
            struct Role: Decodable, Sendable { let character: String? }
            let id: Int
            let name: String
            let profilePath: String?
            let roles: [Role]?
        }
        let cast: [Cast]?
    }
    struct Credits: Decodable, Sendable {
        struct Cast: Decodable, Sendable { let id: Int; let name: String; let character: String?; let profilePath: String? }
        struct Crew: Decodable, Sendable { let id: Int; let name: String; let job: String?; let profilePath: String? }
        let cast: [Cast]?
        let crew: [Crew]?
    }
    struct Videos: Decodable, Sendable {
        struct Video: Decodable, Sendable { let key: String; let site: String; let type: String; let official: Bool? }
        let results: [Video]
    }
    struct ReleaseDates: Decodable, Sendable {
        struct Country: Decodable, Sendable {
            struct Release: Decodable, Sendable { let certification: String? }
            let iso31661: String
            let releaseDates: [Release]

            enum CodingKeys: String, CodingKey {
                case releaseDates
                case iso31661 = "iso31661"
            }
        }
        let results: [Country]
    }
    struct ContentRatings: Decodable, Sendable {
        struct Rating: Decodable, Sendable {
            let iso31661: String
            let rating: String?

            enum CodingKeys: String, CodingKey {
                case rating
                case iso31661 = "iso31661"
            }
        }
        let results: [Rating]
    }
    struct Season: Decodable, Sendable { let seasonNumber: Int; let name: String?; let episodeCount: Int? }

    let id: Int
    let title: String?
    let name: String?
    let overview: String?
    let tagline: String?
    let posterPath: String?
    let backdropPath: String?
    let voteAverage: Double?
    let voteCount: Int?
    let releaseDate: String?
    let firstAirDate: String?
    let lastAirDate: String?
    let genres: [Named]?
    let runtime: Int?
    let episodeRunTime: [Int]?
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let seasons: [Season]?
    let status: String?
    let createdBy: [Person]?
    let credits: Credits?
    /// A show's cast across every season (`credits` only has the latest season's regulars).
    let aggregateCredits: AggregateCredits?
    let videos: Videos?
    /// What people who liked this also liked; `similar` (shared genres and keywords) only when
    /// there are none, as it's a much looser match.
    let recommendations: Page?
    let similar: Page?
    let releaseDates: ReleaseDates?
    let contentRatings: ContentRatings?
    let images: RawImages?

    func details(type: MediaType) -> TitleDetails {
        let item = MediaItem(
            tmdbID: id, mediaType: type, title: title ?? name ?? "", overview: overview ?? "",
            posterPath: posterPath, backdropPath: backdropPath,
            voteAverage: voteAverage ?? 0, voteCount: voteCount ?? 0,
            releaseDate: (releaseDate ?? firstAirDate).flatMap { $0.isEmpty ? nil : $0 },
            genreIDs: []
        )

        let certification: String? = switch type {
        case .movie:
            releaseDates?.results.first { $0.iso31661 == "US" }?
                .releaseDates.compactMap(\.certification).first { !$0.isEmpty }
        case .tv:
            contentRatings?.results.first { $0.iso31661 == "US" }?.rating.flatMap { $0.isEmpty ? nil : $0 }
        }

        let youtube = (videos?.results ?? []).filter { $0.site == "YouTube" }
        let trailer = youtube.first { $0.type == "Trailer" && $0.official == true }
            ?? youtube.first { $0.type == "Trailer" }
            ?? youtube.first { $0.type == "Teaser" }

        let creators: [CastMember] = type == .tv
            ? (createdBy ?? []).map { CastMember(id: $0.id, name: $0.name, character: "Creator", profilePath: $0.profilePath) }
            : (credits?.crew ?? []).filter { $0.job == "Director" }
                .map { CastMember(id: $0.id, name: $0.name, character: "Director", profilePath: $0.profilePath) }

        return TitleDetails(
            item: item,
            tagline: tagline.flatMap { $0.isEmpty ? nil : $0 },
            genres: (genres ?? []).map(\.name),
            runtimeMinutes: runtime ?? episodeRunTime?.first,
            numberOfSeasons: numberOfSeasons,
            numberOfEpisodes: numberOfEpisodes,
            seasons: (seasons ?? [])
                .filter { $0.seasonNumber > 0 && ($0.episodeCount ?? 0) > 0 }
                .map { SeasonSummary(seasonNumber: $0.seasonNumber, name: $0.name ?? "Season \($0.seasonNumber)", episodeCount: $0.episodeCount ?? 0) },
            certification: certification,
            status: status,
            lastAirDate: lastAirDate.flatMap { $0.isEmpty ? nil : $0 },
            // Everyone, in billing order (a show's most-seen actors first).
            cast: aggregateCredits?.cast.map { cast in
                cast.map { CastMember(id: $0.id, name: $0.name, character: $0.roles?.first?.character ?? "", profilePath: $0.profilePath) }
            } ?? (credits?.cast ?? []).map {
                CastMember(id: $0.id, name: $0.name, character: $0.character ?? "", profilePath: $0.profilePath)
            },
            creators: Array(creators.prefix(3)),
            trailerKey: trailer?.key,
            similar: {
                let pick = { (page: Page?) in (page?.results ?? []).compactMap { $0.item(defaultType: type) }.filter { $0.posterPath != nil } }
                let recommended = pick(recommendations)
                return recommended.isEmpty ? pick(similar) : recommended
            }(),
            logo: images.flatMap(TMDB.bestLogo)
        )
    }
}

private struct RawSeason: Decodable, Sendable {
    struct RawEpisode: Decodable, Sendable {
        let id: Int
        let episodeNumber: Int
        let name: String
        let overview: String?
        let stillPath: String?
        let runtime: Int?
        let airDate: String?
        let voteAverage: Double?
    }
    let episodes: [RawEpisode]
}

// MARK: - Genres

enum Genres {
    /// TMDB movie + TV genre ids (stable, so bundled instead of fetched).
    static let names: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime", 99: "Documentary",
        18: "Drama", 10751: "Family", 14: "Fantasy", 36: "History", 27: "Horror", 10402: "Music",
        9648: "Mystery", 10749: "Romance", 878: "Sci-Fi", 10770: "TV Movie", 53: "Thriller", 10752: "War",
        37: "Western", 10759: "Action & Adventure", 10762: "Kids", 10763: "News", 10764: "Reality",
        10765: "Sci-Fi & Fantasy", 10766: "Soap", 10767: "Talk", 10768: "War & Politics",
    ]
}

/// TMDB answers from the last 15 minutes, kept in memory: going back and forth between a title,
/// its cast and the people's pages doesn't ask TMDB again, while anything older is fetched fresh.
enum ResponseCache {
    private static let lifetime: TimeInterval = 15 * 60
    private static let limit = 200
    private static let entries = OSAllocatedUnfairLock<[URL: (saved: Date, data: Data)]>(initialState: [:])

    static func data(for url: URL) -> Data? {
        entries.withLock { entries in
            guard let entry = entries[url] else { return nil }
            guard Date.now.timeIntervalSince(entry.saved) < lifetime else {
                entries[url] = nil
                return nil
            }
            return entry.data
        }
    }

    static func insert(_ data: Data, for url: URL) {
        entries.withLock { entries in
            if entries.count >= limit, let oldest = entries.min(by: { $0.value.saved < $1.value.saved })?.key {
                entries[oldest] = nil
            }
            entries[url] = (.now, data)
        }
    }
}

/// The logo picked for each title, remembered for the session so the hero, the hold-menu preview
/// and the details page all show the same one. TMDB's cached responses can give the same logo
/// different vote scores depending on the request, so picking afresh each time sometimes chose a
/// different logo for the same title.
enum LogoChoice {
    private static let picks = OSAllocatedUnfairLock<[String: LogoArt?]>(initialState: [:])

    /// The logo already chosen for this title (`.some(nil)` means it has none), or nil if not looked up yet.
    static func known(for item: MediaItem) -> LogoArt?? {
        picks.withLock { $0[item.id] }
    }

    /// Keeps the first choice made for a title and returns whichever one stands.
    static func remember(_ logo: LogoArt?, for item: MediaItem) -> LogoArt? {
        picks.withLock { picks in
            if let existing = picks[item.id] { return existing }
            picks[item.id] = logo
            return logo
        }
    }

    /// The same, for a logo saved with a download (read back at launch).
    static func remember(id: String, _ logo: LogoArt?) {
        picks.withLock { picks in
            if picks[id] == nil { picks[id] = .some(logo) }
        }
    }
}

/// The textless portrait poster chosen for each title's tall artwork (Home's hero and the details
/// page), so both show the same one.
enum PosterChoice {
    private static let picks = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])

    /// The poster already chosen (`.some(nil)` means the title has none), or nil if not looked up yet.
    static func known(for item: MediaItem) -> String?? {
        picks.withLock { $0[item.id] }
    }

    /// Keeps the first choice made for a title and returns whichever one stands.
    static func remember(_ path: String?, for item: MediaItem) -> String? {
        picks.withLock { picks in
            if let existing = picks[item.id] { return existing }
            picks[item.id] = path
            return path
        }
    }
}

/// The backdrop first seen for each title. TMDB's lists don't always agree on a title's backdrop
/// (one endpoint's cache can be behind another's), so the preview and the details page stick to
/// whichever one showed first instead of switching pictures between them.
enum CoverChoice {
    private static let picks = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])

    static func backdrop(for item: MediaItem) -> String? {
        picks.withLock { picks in
            if let existing = picks[item.id] { return existing }
            picks[item.id] = item.backdropPath
            return item.backdropPath
        }
    }
}

/// A cast or crew member's own page: who they are and what they're known for.
struct PersonDetails: Sendable {
    let id: Int
    let name: String
    let biography: String
    /// "Acting", "Directing", …
    let department: String?
    let birthday: Date?
    let deathday: Date?
    let placeOfBirth: String?
    let profilePath: String?
    /// Films and shows they acted in or directed/created, best-known first.
    let credits: [MediaItem]

    var photoURL: URL? { TMDB.image(profilePath, size: "h632") }
    var shareURL: URL { URL(string: "https://www.themoviedb.org/person/\(id)")! }
}

extension TMDB {
    static func person(_ id: Int) async throws -> PersonDetails {
        let raw: RawPerson = try await get("/person/\(id)", ["append_to_response": "combined_credits"])
        return raw.details
    }
}

private struct RawPerson: Decodable, Sendable {
    struct Credits: Decodable, Sendable {
        let cast: [RawItem]?
        let crew: [CrewItem]?
    }
    /// Crew entries also say what the person did; only directing and creating count as known-for.
    struct CrewItem: Decodable, Sendable {
        let job: String?
        let item: RawItem

        init(from decoder: any Decoder) throws {
            enum Keys: String, CodingKey { case job }
            job = try decoder.container(keyedBy: Keys.self).decodeIfPresent(String.self, forKey: .job)
            item = try RawItem(from: decoder)
        }
    }

    let id: Int
    let name: String
    let biography: String?
    let knownForDepartment: String?
    let birthday: String?
    let deathday: String?
    let placeOfBirth: String?
    let profilePath: String?
    let combinedCredits: Credits?

    var details: PersonDetails {
        let crew = (combinedCredits?.crew ?? []).filter { ["Director", "Creator"].contains($0.job ?? "") }.map(\.item)
        var seen = Set<String>()
        let credits = ((combinedCredits?.cast ?? []) + crew)
            .compactMap { $0.item(defaultType: nil) }
            // Talk and news shows are guest spots as themselves, not work they're known for.
            .filter { !$0.genreIDs.contains(where: [10767, 10763].contains) }
            .filter { $0.posterPath != nil && seen.insert($0.id).inserted }
            // Most-voted first, which tracks what they're best known for.
            .sorted { $0.voteCount > $1.voteCount }
        func date(_ text: String?) -> Date? {
            text.flatMap { try? Date($0, strategy: .iso8601.year().month().day()) }
        }
        return PersonDetails(
            id: id, name: name, biography: biography ?? "", department: knownForDepartment,
            birthday: date(birthday), deathday: date(deathday),
            placeOfBirth: placeOfBirth.flatMap { $0.isEmpty ? nil : $0 },
            profilePath: profilePath, credits: credits
        )
    }
}
