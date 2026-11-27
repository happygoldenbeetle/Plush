import SwiftUI
import UIKit

/// A named group of saved titles on the Watchlist, like a Home Screen folder.
struct ListFolder: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    /// Saved titles' ids (`MediaItem.id`), in the folder's own order.
    var itemIDs: [String] = []
}

/// One spot on the Watchlist grid: a saved title or a folder.
enum ListSlot: Codable, Hashable, Identifiable, Sendable {
    case title(String)
    case folder(UUID)

    var id: String {
        switch self {
        case .title(let id): "title-" + id
        case .folder(let id): "folder-" + id.uuidString
        }
    }
}

/// The user's saved titles ("My List") and the ones they've watched, persisted on the phone.
/// Marking a title watched moves it out of the saved list, so each title is in one place.
@MainActor
@Observable
final class MyList {
    static let shared = MyList()
    private(set) var items: [MediaItem] = []
    private(set) var watched: [MediaItem] = []
    /// The Watchlist's folders, each holding saved titles.
    private(set) var folders: [ListFolder] = []
    /// The Watchlist as arranged by hand: titles outside folders, and the folders. New titles go first.
    private(set) var layout: [ListSlot] = []
    private static let key = "PlushMyList"
    private static let watchedKey = "PlushWatched"
    private static let foldersKey = "PlushListFolders"
    private static let layoutKey = "PlushListLayout"

    init() {
        items = Self.read(Self.key)
        watched = Self.read(Self.watchedKey)
        folders = Self.decode([ListFolder].self, Self.foldersKey) ?? []
        layout = Self.decode([ListSlot].self, Self.layoutKey) ?? []
        tidy()
    }


    func isWatched(_ item: MediaItem) -> Bool {
        watched.contains { $0.id == item.id }
    }

    /// Puts a title on Watched (and off the saved list) if it isn't there yet.
    func markWatched(_ item: MediaItem) {
        if !isWatched(item) { toggleWatched(item) }
    }

    /// Watched moves the title from the saved list to Watched; unwatched just takes it off Watched.
    func toggleWatched(_ item: MediaItem) {
        if let index = watched.firstIndex(where: { $0.id == item.id }) {
            watched.remove(at: index)
        } else {
            watched.insert(item, at: 0)
            items.removeAll { $0.id == item.id }
            save()
        }
        Self.write(watched, Self.watchedKey)
        arrange()
    }

    private static func read(_ key: String) -> [MediaItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode([MediaItem].self, from: data) else { return [] }
        return saved
    }

    private static func write(_ list: [MediaItem], _ key: String) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
        AccountSync.shared.noteChange()
    }

    func contains(_ item: MediaItem) -> Bool {
        items.contains { $0.id == item.id }
    }

    func toggle(_ item: MediaItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items.remove(at: index)
        } else {
            items.insert(item, at: 0)
            // Saving a watched title again (to rewatch) takes it off Watched.
            if isWatched(item) { toggleWatched(item) }
        }
        save()
        arrange()
    }

    private func save() {
        Self.write(items, Self.key)
    }

    // MARK: Arranging the Watchlist

    func item(withID id: String) -> MediaItem? { items.first { $0.id == id } }

    func folder(_ id: UUID) -> ListFolder? { folders.first { $0.id == id } }

    func items(in folder: ListFolder) -> [MediaItem] { folder.itemIDs.compactMap(item(withID:)) }

    /// A new folder where the first chosen title was (else first), holding the chosen titles.
    @discardableResult
    func createFolder(named name: String, with ids: [String]) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = ListFolder(name: trimmed.isEmpty ? "New Folder" : trimmed)
        let spot = ids.lazy.compactMap { self.layout.firstIndex(of: .title($0)) }.first ?? 0
        folders.append(folder)
        layout.insert(.folder(folder.id), at: min(spot, layout.count))
        for id in ids { place(id, in: folder.id) }
        arrange()
        return folder.id
    }

    func rename(_ folderID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[i].name = trimmed
        arrange()
    }

    /// The folder goes; its titles stay on the Watchlist where it was.
    func deleteFolder(_ folderID: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let ids = folders[i].itemIDs
        folders.remove(at: i)
        let spot = layout.firstIndex(of: .folder(folderID)) ?? 0
        layout.removeAll { $0 == .folder(folderID) }
        layout.insert(contentsOf: ids.map(ListSlot.title), at: min(spot, layout.count))
        arrange()
    }

    func move(_ id: String, into folderID: UUID) {
        place(id, in: folderID)
        arrange()
    }

    /// Back onto the Watchlist, just after its folder.
    func takeOut(_ id: String, of folderID: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[i].itemIDs.removeAll { $0 == id }
        let spot = layout.firstIndex(of: .folder(folderID)).map { $0 + 1 } ?? 0
        layout.insert(.title(id), at: min(spot, layout.count))
        arrange()
    }

    /// Drag to rearrange: the dragged tiles take `target`'s place (or go to the end, for nil).
    func moveSlots(_ slots: [ListSlot], over target: ListSlot?) {
        let moved = Self.rearranged(layout, moving: slots, over: target)
        guard moved != layout else { return }
        layout = moved
        storeArrangement()
    }

    func moveInFolder(_ folderID: UUID, _ ids: [String], over target: String?) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let moved = Self.rearranged(folders[i].itemIDs, moving: ids, over: target)
        guard moved != folders[i].itemIDs else { return }
        folders[i].itemIDs = moved
        storeArrangement()
    }

    /// The dragged entries, together in the order they were picked up, take `target`'s place, as on
    /// the Home Screen: just after it when they came from before it (the others shift back), just
    /// before it when they came from after (the others shift on). With no target they go last.
    static func rearranged<T: Equatable>(_ list: [T], moving: [T], over target: T?) -> [T] {
        let group = moving.filter(list.contains)
        guard let first = group.first else { return list }
        var others = list.filter { !group.contains($0) }
        guard let target, let spot = others.firstIndex(of: target),
              let from = list.firstIndex(of: first), let to = list.firstIndex(of: target) else { return others + group }
        others.insert(contentsOf: group, at: from < to ? spot + 1 : spot)
        return others
    }

    /// Out of wherever it was and onto the end of the folder.
    private func place(_ id: String, in folderID: UUID) {
        for i in folders.indices { folders[i].itemIDs.removeAll { $0 == id } }
        layout.removeAll { $0 == .title(id) }
        if let i = folders.firstIndex(where: { $0.id == folderID }) { folders[i].itemIDs.append(id) }
    }

    private func arrange() {
        tidy()
        storeArrangement()
    }

    /// Keeps folders and the layout in step with the saved titles: removed titles drop out, each
    /// title is in one place, and newly saved ones go first.
    private func tidy() {
        let saved = Set(items.map(\.id))
        var inFolders = Set<String>()
        for i in folders.indices {
            folders[i].itemIDs = folders[i].itemIDs.filter { saved.contains($0) && inFolders.insert($0).inserted }
        }
        let folderIDs = Set(folders.map(\.id))
        var seen = Set<ListSlot>()
        var arranged = layout.filter { slot in
            guard seen.insert(slot).inserted else { return false }
            switch slot {
            case .title(let id): return saved.contains(id) && !inFolders.contains(id)
            case .folder(let id): return folderIDs.contains(id)
            }
        }
        let newcomers = items.map(\.id).filter { !inFolders.contains($0) && !seen.contains(.title($0)) }
        arranged.insert(contentsOf: newcomers.map(ListSlot.title), at: 0)
        arranged += folders.map { ListSlot.folder($0.id) }.filter { !seen.contains($0) }
        layout = arranged
    }

    private func storeArrangement() {
        if let data = try? JSONEncoder().encode(folders) { UserDefaults.standard.set(data, forKey: Self.foldersKey) }
        if let data = try? JSONEncoder().encode(layout) { UserDefaults.standard.set(data, forKey: Self.layoutKey) }
        AccountSync.shared.noteChange()
    }

    /// Puts a library from the account in place of this phone's.
    func replace(items: [MediaItem], watched: [MediaItem], folders: [ListFolder], layout: [ListSlot]) {
        self.items = items
        self.watched = watched
        self.folders = folders
        self.layout = layout
        save()
        Self.write(watched, Self.watchedKey)
        arrange()
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}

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

    /// Older than this, the saved rows are ignored and Home loads as on a first launch.
    static let maxAge: TimeInterval = 24 * 60 * 60
    /// Older than this, the saved rows are shown but refreshed straight away.
    static let refreshAge: TimeInterval = 30 * 60

    private static func file(_ category: Category) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Feeds", directoryHint: .isDirectory)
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

/// One BrowseFeed per Home chip, owned by the app so loaded rows survive view rebuilds.
@MainActor
@Observable
final class HomeFeeds {
    private let feeds = Dictionary(uniqueKeysWithValues: Category.allCases.map { ($0, BrowseFeed(category: $0)) })

    func feed(for category: Category) -> BrowseFeed { feeds[category]! }
}

/// Loaded hero + rows for one category; kept around so switching chips doesn't refetch.
@MainActor
@Observable
final class BrowseFeed {
    struct LoadedRow: Identifiable {
        let id: Int
        let title: String
        let ranked: Bool
        let items: [MediaItem]
    }

    let category: Category
    /// A featured title with its artwork and logo, downloaded together so they appear as one.
    struct Hero: Identifiable {
        let item: MediaItem
        let art: LoadedArt
        var id: String { item.id }
    }

    /// How many titles the hero pages through.
    static let heroCount = 3
    /// The featured titles, filled one at a time as each one's art arrives.
    private(set) var heroes: [Hero] = []
    private(set) var rows: [LoadedRow] = []
    private(set) var isLoading = false
    private(set) var error: String?
    /// True while a hero is being picked and its art downloaded.
    private(set) var isLoadingHero = false
    /// A small thumbnail of the upcoming hero, shown as the frosted glow while the full artwork and
    /// logo download (they then appear together).
    private(set) var heroGlow: UIImage?
    /// Rows (by index into `category.rows`) whose request failed, as opposed to coming back empty.
    private var failedRows: Set<Int> = []
    private var isRetryingRows = false
    /// Popular titles with a backdrop that the hero is picked from.
    private var heroPool: [MediaItem] = []
    /// Whether the rows saved last launch have been looked at yet.
    private var restored = false

    init(category: Category) {
        self.category = category
    }

    func loadIfNeeded() async {
        // First visit since launch: show the rows saved last time straight away (if under a day
        // old), then refresh them in the background when they're over half an hour old.
        if rows.isEmpty, !isLoading, !restored {
            restored = true
            if let snapshot = await FeedStore.read(category), snapshot.age < FeedStore.maxAge {
                let specs = category.rows
                rows = snapshot.rows.keys.sorted().compactMap { index in
                    guard specs.indices.contains(index), let items = snapshot.rows[index] else { return nil }
                    return Self.row(index, specs[index], items)
                }
                if heroPool.isEmpty { heroPool = snapshot.heroPool.filter { $0.isReleased } }
                if !rows.isEmpty {
                    if snapshot.age > FeedStore.refreshAge { await load() } else { await loadHero() }
                    return
                }
            }
        }
        if rows.isEmpty {
            guard !isLoading else { return }
            await load()
        } else {
            // Some of it failed earlier (e.g. a bad network): try the hero and missing rows again.
            await retryMissing(waitFirst: false)
        }
    }

    /// Loads the rows and the hero side by side, so the hero doesn't wait for every row first.
    func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        async let rowsLoaded: Void = loadRows()
        async let heroLoaded: Void = loadHero()
        _ = await (rowsLoaded, heroLoaded)
    }

    private func loadRows() async {
        let specs = category.rows
        let loaded = await withTaskGroup(of: (Int, [MediaItem]?).self) { group in
            for (index, spec) in specs.enumerated() {
                group.addTask { (index, try? await spec.load()) }
            }
            // A failed request leaves its index out, so failures can be told apart from empty rows.
            var results = [Int: [MediaItem]]()
            for await (index, items) in group { results[index] = items }
            return results
        }

        let newRows = specs.indices.compactMap { index in loaded[index].flatMap { Self.row(index, specs[index], $0) } }
        if newRows.isEmpty {
            error = "Couldn't load titles. Check your internet connection and try again."
            return
        }
        rows = newRows
        failedRows = Set(specs.indices.filter { loaded[$0] == nil })
        save()
        await retryFailedRows(waitFirst: true)
    }

    /// Loads the hero and any rows that failed, side by side, each retrying until it arrives.
    private func retryMissing(waitFirst: Bool) async {
        async let hero: Void = loadHero()
        async let rows: Void = retryFailedRows(waitFirst: waitFirst)
        _ = await (hero, rows)
    }

    /// Re-requests rows whose request failed, with growing pauses, slotting each one back into its
    /// place as it arrives. Stops when the category's task ends; `loadIfNeeded` picks it up again.
    private func retryFailedRows(waitFirst: Bool) async {
        guard !failedRows.isEmpty, !isRetryingRows else { return }
        isRetryingRows = true
        defer { isRetryingRows = false }

        let specs = category.rows
        var pause = 2.0
        if waitFirst { try? await Task.sleep(for: .seconds(pause)) }
        while !failedRows.isEmpty, !Task.isCancelled {
            for index in failedRows.sorted() {
                guard let items = try? await specs[index].load() else { continue }
                failedRows.remove(index)
                if let row = Self.row(index, specs[index], items) {
                    withAnimation {
                        rows.append(row)
                        rows.sort { $0.id < $1.id }
                    }
                }
            }
            if failedRows.isEmpty { return }
            pause = min(pause * 2, 15)
            try? await Task.sleep(for: .seconds(pause))
        }
    }

    /// A displayable row, or nil when nothing in it has a poster.
    private static func row(_ index: Int, _ spec: RowSpec, _ items: [MediaItem]) -> LoadedRow? {
        let items = items.filter { $0.posterPath != nil }
        return items.isEmpty ? nil : LoadedRow(id: index, title: spec.title, ranked: spec.ranked, items: spec.ranked ? Array(items.prefix(10)) : items)
    }

    /// Picks the featured titles and downloads each one's artwork and logo before adding it, so they
    /// appear together as one image (and the plain-text title never flashes first). The first shows
    /// as soon as it's ready and the others join one by one. A title is only added once its art has
    /// actually arrived; on failure (e.g. a bad network) it tries another with growing pauses, and
    /// `loadIfNeeded` resumes whenever the category is shown, so the hero never gets stuck black.
    func loadHero() async {
        guard heroes.count < Self.heroCount, !isLoadingHero else { return }
        isLoadingHero = true
        defer { isLoadingHero = false }

        var pause = 2.0
        while heroes.count < Self.heroCount, !Task.isCancelled {
            if heroPool.isEmpty {
                heroPool = Self.heroPool(from: try? await category.heroSource.load())
                if !heroPool.isEmpty { save() }
            }
            let shown = Set(heroes.map(\.id))
            // Only titles already out; a saved pool from before this rule may still hold upcoming ones.
            guard let pick = heroPool.filter({ !shown.contains($0.id) && $0.isReleased }).randomElement() else {
                if heroPool.isEmpty { try? await Task.sleep(for: .seconds(pause)); pause = min(pause * 2, 15); continue }
                return // fewer candidates than pages
            }
            if let art = await art(for: pick) {
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.35)) { heroes.append(Hero(item: pick, art: art)) }
                pause = 2
            } else {
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 15)
            }
        }
    }

    /// Saves what's loaded for next launch.
    private func save() {
        let snapshot = FeedStore.Snapshot(
            saved: .now,
            rows: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.items) }),
            heroPool: heroPool
        )
        FeedStore.write(snapshot, for: category)
    }

    private static func heroPool(from candidates: [MediaItem]?) -> [MediaItem] {
        // Upcoming titles (trending ahead of release) aren't featured: there's nothing to play yet.
        Array((candidates ?? []).filter { $0.backdropPath != nil && $0.isReleased }.prefix(10))
    }

    /// The pick's artwork and logo, or nil if anything that should exist failed to download.
    /// A textless portrait poster is preferred: the hero is tall, and a 16:9 backdrop cropped to
    /// it often cuts the subject off.
    private func art(for pick: MediaItem) async -> LoadedArt? {
        async let lookup = try? TMDB.heroArt(for: pick)
        // Meanwhile, a tiny version of the title's own backdrop (known straight away, and blurred
        // anyway) so the hero glows with its colours while the rest loads.
        if heroes.isEmpty, let glow = await LoadedArt.image(TMDB.image(pick.backdropPath, size: "w300"), maxPixel: 64) {
            withAnimation(.easeInOut(duration: 0.4)) { heroGlow = glow }
        }
        guard let meta = await lookup else { return nil }
        let artwork = meta.poster.flatMap { TMDB.image($0, size: "w780") } ?? TMDB.image(pick.backdropPath, size: "w1280")
        let art = await LoadedArt.load(artwork: artwork, logo: meta.logo)
        guard art.artwork != nil, meta.logo == nil || art.logo != nil else { return nil }
        return art
    }
}
