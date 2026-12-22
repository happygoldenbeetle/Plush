import SwiftUI
import UIKit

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
