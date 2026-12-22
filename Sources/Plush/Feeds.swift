import Foundation

/// One horizontal row on a browse page.
struct RowSpec: Sendable {
    let title: String
    var ranked = false
    let load: @Sendable () async throws -> [MediaItem]
}

/// The chips at the top of Home, each with its own hero and rows (mirrors the Electron app's pages).
enum Category: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case movies = "Movies"
    case shows = "Shows"
    case anime = "Anime"

    var id: String { rawValue }
    /// The name on the picker: "Home" for everything (the raw value stays "All", which names the saved feed).
    var title: String { self == .all ? "Home" : rawValue }

    private static let animeTV = ["with_genres": "16", "with_original_language": "ja"]
    private static let animeMovie = ["with_genres": "16", "with_original_language": "ja"]

    /// What's on Netflix in Pakistan matching `filters`, most popular first.
    private static func netflix(_ type: MediaType, _ filters: [String: String], sort: String = "popularity.desc") async throws -> [MediaItem] {
        let path = type == .movie ? "/discover/movie" : "/discover/tv"
        return try await TMDB.list(path, filters.merging(["with_watch_providers": "8", "watch_region": "PK", "sort_by": sort]) { $1 }, type: type)
    }

    /// The newest films and series on Netflix in Pakistan (out already, with a few votes, so it's
    /// not unreleased or obscure titles), films and series alternating when both are wanted.
    private static func newOnNetflix(_ only: MediaType? = nil) async throws -> [MediaItem] {
        let today = Date.now.formatted(.iso8601.year().month().day())
        async let movies = only == .tv ? [] : netflix(.movie, ["primary_release_date.lte": today, "vote_count.gte": "10"], sort: "primary_release_date.desc")
        async let shows = only == .movie ? [] : netflix(.tv, ["first_air_date.lte": today, "vote_count.gte": "5"], sort: "first_air_date.desc")
        let (films, series) = try await (movies, shows)
        return (0..<max(films.count, series.count)).flatMap { index in
            [films.indices.contains(index) ? films[index] : nil, series.indices.contains(index) ? series[index] : nil].compactMap { $0 }
        }
    }

    /// Korean dramas airing now (an episode out in the last three months), most popular first, on
    /// any service: what's being watched this season rather than the all-time favourites.
    private static func trendingKDramas() async throws -> [MediaItem] {
        let day: (Int) -> String = { Calendar.current.date(byAdding: .day, value: $0, to: .now)!.formatted(.iso8601.year().month().day()) }
        return try await TMDB.list("/discover/tv", [
            "with_origin_country": "KR", "with_genres": "18", "air_date.gte": day(-90), "air_date.lte": day(7),
            "sort_by": "popularity.desc",
        ], type: .tv)
    }

    /// Netflix's own series, from the last decade and well known (older and licensed ones are
    /// listed under Netflix too).
    private static func onlyOnNetflix() async throws -> [MediaItem] {
        try await TMDB.list("/discover/tv", ["with_networks": "213", "first_air_date.gte": "2016-01-01", "vote_count.gte": "200", "sort_by": "popularity.desc"], type: .tv)
    }

    /// Where the hero banner is picked from.
    var heroSource: RowSpec {
        switch self {
        // Anime has its own tab, so it isn't the hero anywhere else.
        case .all: RowSpec(title: "") { try await TMDB.list("/trending/all/week", skipAnime: true) }
        case .movies: RowSpec(title: "") { try await TMDB.list("/trending/movie/week", type: .movie, skipAnime: true) }
        case .shows: RowSpec(title: "") { try await TMDB.list("/trending/tv/week", type: .tv, skipAnime: true) }
        case .anime: RowSpec(title: "") {
            try await TMDB.list("/discover/tv", Self.animeTV.merging(["sort_by": "popularity.desc"]) { $1 }, type: .tv)
        }
        }
    }

    var rows: [RowSpec] {
        switch self {
        // As Netflix's home in Pakistan: its Top 10s, what's new, its originals, then what's on
        // Netflix there by kind (`netflix` keeps a list to Netflix's Pakistan catalogue).
        case .all: [
            RowSpec(title: "Top 10 Movies in Pakistan", ranked: true) { try await NetflixTop10.movies() },
            RowSpec(title: "Top 10 Shows in Pakistan", ranked: true) { try await NetflixTop10.shows() },
            RowSpec(title: "New Releases") { try await Self.newOnNetflix() },
            RowSpec(title: "Streaming Originals") { try await Self.onlyOnNetflix() },
            RowSpec(title: "Trending K-Dramas") { try await Self.trendingKDramas() },
            RowSpec(title: "Bingeworthy TV Shows") { try await Self.netflix(.tv, ["vote_average.gte": "8", "vote_count.gte": "500"]) },
            RowSpec(title: "Hollywood Movies") { try await Self.netflix(.movie, ["with_original_language": "en", "vote_count.gte": "300"]) },
            RowSpec(title: "Anime") { try await Self.netflix(.tv, Self.animeTV) },
            RowSpec(title: "Thriller Movies") { try await Self.netflix(.movie, ["with_genres": "53", "vote_count.gte": "100"]) },
            RowSpec(title: "Comedies") { try await Self.netflix(.movie, ["with_genres": "35", "vote_count.gte": "100"]) },
            RowSpec(title: "Romantic Movies") { try await Self.netflix(.movie, ["with_genres": "10749", "vote_count.gte": "100"]) },
            RowSpec(title: "Critically Acclaimed Movies") { try await Self.netflix(.movie, ["vote_count.gte": "2000"], sort: "vote_average.desc") },
        ]
        case .movies: [
            RowSpec(title: "Top 10 Movies in Pakistan", ranked: true) { try await NetflixTop10.movies() },
            RowSpec(title: "New Releases") { try await Self.newOnNetflix(.movie) },
            RowSpec(title: "Hollywood Movies") { try await Self.netflix(.movie, ["with_original_language": "en", "vote_count.gte": "300"]) },
            RowSpec(title: "Action & Adventure") { try await Self.netflix(.movie, ["with_genres": "28", "vote_count.gte": "100"]) },
            RowSpec(title: "Thriller Movies") { try await Self.netflix(.movie, ["with_genres": "53", "vote_count.gte": "100"]) },
            RowSpec(title: "Comedies") { try await Self.netflix(.movie, ["with_genres": "35", "vote_count.gte": "100"]) },
            RowSpec(title: "Romantic Movies") { try await Self.netflix(.movie, ["with_genres": "10749", "vote_count.gte": "100"]) },
            RowSpec(title: "Horror Movies") { try await Self.netflix(.movie, ["with_genres": "27", "vote_count.gte": "100"]) },
            RowSpec(title: "Sci-Fi Movies") { try await Self.netflix(.movie, ["with_genres": "878", "vote_count.gte": "100"]) },
            RowSpec(title: "Critically Acclaimed Movies") { try await Self.netflix(.movie, ["vote_count.gte": "2000"], sort: "vote_average.desc") },
        ]
        case .shows: [
            RowSpec(title: "Top 10 Shows in Pakistan", ranked: true) { try await NetflixTop10.shows() },
            RowSpec(title: "New Releases") { try await Self.newOnNetflix(.tv) },
            RowSpec(title: "Streaming Originals") { try await Self.onlyOnNetflix() },
            RowSpec(title: "Trending K-Dramas") { try await Self.trendingKDramas() },
            RowSpec(title: "Indian TV Shows") { try await Self.netflix(.tv, ["with_origin_country": "IN"]) },
            RowSpec(title: "Bingeworthy TV Shows") { try await Self.netflix(.tv, ["vote_average.gte": "8", "vote_count.gte": "500"]) },
            RowSpec(title: "Crime TV Shows") { try await Self.netflix(.tv, ["with_genres": "80", "vote_count.gte": "100"]) },
            RowSpec(title: "Docuseries") { try await Self.netflix(.tv, ["with_genres": "99"]) },
            RowSpec(title: "Sci-Fi & Fantasy") { try await Self.netflix(.tv, ["with_genres": "10765", "vote_count.gte": "100"]) },
        ]
        case .anime: [
            RowSpec(title: "Popular Anime Series", ranked: true) {
                try await TMDB.list("/discover/tv", Self.animeTV.merging(["sort_by": "popularity.desc"]) { $1 }, type: .tv)
            },
            RowSpec(title: "Top Rated Anime Series") {
                try await TMDB.list("/discover/tv", Self.animeTV.merging(["sort_by": "vote_average.desc", "vote_count.gte": "200"]) { $1 }, type: .tv)
            },
            RowSpec(title: "Fantasy Anime") {
                try await TMDB.list("/discover/tv", ["with_genres": "16,10765", "with_original_language": "ja", "sort_by": "popularity.desc", "vote_count.gte": "100"], type: .tv)
            },
            RowSpec(title: "Shonen Adventure") {
                try await TMDB.list("/discover/tv", ["with_genres": "16,10759", "with_original_language": "ja", "sort_by": "popularity.desc", "vote_count.gte": "100"], type: .tv)
            },
            RowSpec(title: "Popular Anime Movies") {
                try await TMDB.list("/discover/movie", Self.animeMovie.merging(["sort_by": "popularity.desc"]) { $1 }, type: .movie)
            },
            RowSpec(title: "Top Rated Anime Movies") {
                try await TMDB.list("/discover/movie", Self.animeMovie.merging(["sort_by": "vote_average.desc", "vote_count.gte": "200"]) { $1 }, type: .movie)
            },
            RowSpec(title: "Anime Movie Gems") {
                try await TMDB.list("/discover/movie", ["with_genres": "16,14", "with_original_language": "ja", "sort_by": "popularity.desc", "vote_count.gte": "100"], type: .movie)
            },
        ]
        }
    }
}

/// Each Home category's rows as last loaded, saved in Caches so the next launch can show them at
/// once instead of a skeleton, then refresh them quietly.
enum FeedStore {
    struct Snapshot: Codable, Sendable {
        let saved: Date
        /// Row index (into `Category.rows`) to its titles.
        let rows: [Int: [MediaItem]]
        let heroPool: [MediaItem]
        var age: TimeInterval { Date.now.timeIntervalSince(saved) }
    }

    /// Where Home's lists are kept. Windows has one caches folder for every app.
    static var folder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #if os(Windows)
        return caches.appending(path: "Plush/Feeds", directoryHint: .isDirectory)
        #else
        return caches.appending(path: "Feeds", directoryHint: .isDirectory)
        #endif
    }

    /// Older than this, the saved rows are ignored and Home loads as on a first launch.
    static let maxAge: TimeInterval = 24 * 60 * 60
    /// Older than this, the saved rows are shown but refreshed straight away.
    static let refreshAge: TimeInterval = 30 * 60

    private static func file(_ category: Category) -> URL {
        folder
            // Numbered with the row list: saved rows are by position, so new rows need a new file.
            .appending(path: "\(category.rawValue)-7.json")
    }

    static func read(_ category: Category) async -> Snapshot? {
        let url = file(category)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(Snapshot.self, from: data)
        }.value
    }

    static func write(_ snapshot: Snapshot, for category: Category) {
        let url = file(category)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
