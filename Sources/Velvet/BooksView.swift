import SwiftUI

/// Manga, manhwa and manhua from Kitsu, as Home is for films and shows: the same hero to swipe
/// through, rows of covers with the same hold menu, the drop-down for which kind, and Settings.
struct BooksView: View {
    @Environment(UpdateService.self) private var updates
    @Environment(MangaFeeds.self) private var feeds
    /// Owned by RootView so the sheet survives the tab bar being rebuilt.
    @Binding var showSettings: Bool
    /// Bumped when the Books tab is tapped while already on Books.
    let reselected: Int
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var kind: MangaKind = .all
    @State private var atTop = true
    @State private var stretch: CGFloat = 0
    @State private var holdingButton = false
    @State private var path = NavigationPath()

    private var feed: MangaFeed { feeds.feed(for: kind) }

    private var updateBadge: Int {
        if case .available = updates.status { 1 } else { 0 }
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    // A fresh carousel per kind, cross-fading in, as Home's per category.
                    ZStack {
                        HeroCarousel(heroes: feed.heroes, placeholders: MangaFeed.heroCount, glow: feed.heroGlow,
                                     loading: feed.heroes.isEmpty && feed.error == nil, stillLoading: feed.isLoadingHero,
                                     stretch: stretch, holdingButton: $holdingButton) { hero in
                            MangaHeroPage(manga: hero.manga, topInset: geo.safeAreaInsets.top)
                        } actions: { hero in
                            MangaHeroActions(manga: hero.manga, holdingButton: $holdingButton)
                        }
                        .geometryGroup()
                        .id(kind)
                        .transition(.opacity)
                    }
                    .animation(.easeInOut(duration: 0.35), value: kind)

                    if let error = feed.error, feed.rows.isEmpty {
                        ErrorState(message: error) { await feed.load() }
                    } else if feed.rows.isEmpty {
                        SkeletonRows()
                    } else {
                        ForEach(feed.rows) { row in
                            MangaRow(title: row.title, items: row.items, ranked: row.ranked)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollPosition($scrollPosition)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollEdgeEffectHidden(atTop, for: .top)
            .scrollDisabled(holdingButton)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 12 } action: { _, top in
                withAnimation(.easeOut(duration: 0.2)) { atTop = top }
            }
            .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, pull in
                stretch = pull
            }
            .ignoresSafeArea(edges: .top)
            }
            .background(Color.velvetBackground)
            .task(id: kind) { await feed.loadIfNeeded() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    KindMenu(selection: $kind)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape.fill") { showSettings = true }
                        .tint(.white)
                        .badge(updateBadge)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Manga.self) { MangaDetailView(manga: $0) }
            .environment(\.openManga) { path.append($0) }
        }
        // Tapping Books again, as Home: back out of a page first, then scroll to the top.
        .onChange(of: reselected) {
            if !path.isEmpty {
                path = NavigationPath()
            } else {
                withAnimation(.smooth) { scrollPosition.scrollTo(edge: .top) }
            }
        }
    }
}

/// All / Manga / Manhwa / Manhua as a drop-down in the top bar, as Home's categories.
private struct KindMenu: View {
    @Binding var selection: MangaKind

    var body: some View {
        Menu {
            Picker("Kind", selection: $selection.animation(.snappy)) {
                ForEach(MangaKind.allCases) { Text($0.rawValue).tag($0) }
            }
        } label: {
            DropdownLabel(title: selection == .all ? "Books" : selection.rawValue)
                .padding(.horizontal, 6)
        }
        .sensoryFeedback(.selection, trigger: selection)
    }
}

// MARK: - Hero

/// One featured title's name and genres, as Home's `HeroPage` (manga have no logo art, so the name
/// is set in Home's fallback type). The cover is drawn behind by the carousel.
private struct MangaHeroPage: View {
    let manga: Manga
    let topInset: CGFloat

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            NavigationLink(value: manga) {
                Text(manga.title)
                    .font(.largeTitle.weight(.black))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: 300)
                    .shadow(color: .black.opacity(0.35), radius: 12)
            }
            .buttonStyle(.plain)

            // Kitsu's trending list comes without genres; the year stands in then.
            Text(([manga.kindLabel] + (manga.genres.isEmpty ? [manga.year.map(String.init)].compactMap { $0 } : Array(manga.genres.prefix(2))))
                .joined(separator: " · "))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal)
        .padding(.top, topInset + 4)
        // Room for the buttons and page dots underneath.
        .padding(.bottom, HeroActions.bottomInset + HeroActions.height + 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
    }
}

/// Home's round buttons for a manga: Info, Read (where Home has Play) and My List.
private struct MangaHeroActions: View {
    let manga: Manga
    @Binding var holdingButton: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.openManga) private var openManga
    @State private var shelf = MangaShelf.shared
    @State private var listTaps = 0
    @State private var finding = false

    var body: some View {
        HStack(spacing: 30) {
            NavigationLink(value: manga) {
                InfoGlyph()
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.interactive(), in: .circle)

            Button {
                guard !finding else { return }
                finding = true
                Task {
                    await MangaReading.read(manga, openURL: openURL, open: openManga)
                    finding = false
                }
            } label: {
                Group {
                    if finding {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: "book.fill").font(.title.bold())
                    }
                }
                .foregroundStyle(.black)
                .frame(width: 78, height: 78)
                .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.tint(.white).interactive(), in: .circle)
            .accessibilityLabel("Read \(manga.title)")

            Button {
                shelf.toggle(manga)
                listTaps += 1
            } label: {
                Image(systemName: shelf.contains(manga) ? "checkmark" : "plus")
                    .font(.title3.bold())
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.interactive(), in: .circle)
            .sensoryFeedback(.success, trigger: listTaps)
        }
        .padding(.top, 6)
        .foregroundStyle(.white)
    }
}

// MARK: - Rows and cards

/// A titled row of covers, as Home's `MediaRow`: tap to open, hold for the preview and menu.
private struct MangaRow: View {
    let title: String
    let items: [Manga]
    var ranked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: title)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, manga in
                        MangaHoldCard(manga: manga) {
                            if ranked {
                                RankedMangaCard(manga: manga, rank: index + 1)
                            } else {
                                MangaCover(manga: manga, width: PosterCard.rowWidth)
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
            // Let a held card grow past the row's edges while it lifts, instead of being cut off.
            .scrollClipDisabled()
        }
    }
}

/// A cover at a row's size.
struct MangaCover: View {
    let manga: Manga
    var width: CGFloat

    var body: some View {
        RemoteImage(url: manga.cover, fallbackText: manga.title)
            .frame(width: width, height: width * 1.5)
            .clipShape(.rect(cornerRadius: 8))
            .contentShape(.rect)
            .accessibilityLabel(manga.title)
    }
}

/// A cover filling its grid cell (My List, search, More Like This).
struct MangaGridCover: View {
    let manga: Manga

    var body: some View {
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay { RemoteImage(url: manga.cover, fallbackText: manga.title) }
            .clipShape(.rect(cornerRadius: 8))
            .contentShape(.rect)
            .accessibilityLabel(manga.title)
    }
}

/// Home's Top 10 card, for a cover: the big outlined rank tucked behind it.
private struct RankedMangaCard: View {
    let manga: Manga
    let rank: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: -22) {
            Text("\(rank)")
                .font(.system(size: 120, weight: .black, design: .rounded))
                .foregroundStyle(Color.velvetBackground)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: 1.5)
                .frame(minWidth: 60)
                .offset(y: 18)
            MangaCover(manga: manga, width: PosterCard.rowWidth * 0.93)
        }
        .padding(.trailing, 4)
    }
}

// MARK: - Feed

/// One MangaFeed per kind, owned by the app so loaded rows survive view rebuilds, as `HomeFeeds`.
@MainActor
@Observable
final class MangaFeeds {
    private let feeds = Dictionary(uniqueKeysWithValues: MangaKind.allCases.map { ($0, MangaFeed(kind: $0)) })

    func feed(for kind: MangaKind) -> MangaFeed { feeds[kind]! }
}

/// A kind's hero and rows, loaded as Home's `BrowseFeed` loads a category's: last launch's rows
/// show at once (refreshed quietly when old), the hero and rows load side by side, failed rows
/// retry until they arrive, and each featured title only appears once its artwork has.
@MainActor
@Observable
final class MangaFeed {
    struct Row: Identifiable {
        let id: Int
        let title: String
        let ranked: Bool
        let items: [Manga]
    }

    struct RowSpec {
        let title: String
        var ranked = false
        let path: String
    }

    /// A featured title with its artwork, downloaded before it appears.
    struct Hero: HeroContent {
        let manga: Manga
        let art: LoadedArt
        var id: String { manga.id }
    }

    let kind: MangaKind
    static let heroCount = 3
    private(set) var heroes: [Hero] = []
    private(set) var rows: [Row] = []
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var isLoadingHero = false
    /// A tiny cover of the upcoming hero, its glow while the full artwork downloads.
    private(set) var heroGlow: UIImage?
    private var failedRows: Set<Int> = []
    private var isRetryingRows = false
    /// What's trending, with artwork, that the hero is picked from.
    private var heroPool: [Manga] = []
    private var restored = false

    init(kind: MangaKind) { self.kind = kind }

    private var specs: [RowSpec] { Self.rows(for: kind) }

    func loadIfNeeded() async {
        if rows.isEmpty, !isLoading, !restored {
            restored = true
            if let snapshot = await MangaFeedStore.read(kind), snapshot.age < FeedStore.maxAge {
                let specs = specs
                rows = snapshot.rows.keys.sorted().compactMap { index in
                    guard specs.indices.contains(index), let items = snapshot.rows[index] else { return nil }
                    return Self.row(index, specs[index], items)
                }
                if heroPool.isEmpty { heroPool = snapshot.heroPool }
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
            async let hero: Void = loadHero()
            async let missing: Void = retryFailedRows(waitFirst: false)
            _ = await (hero, missing)
        }
    }

    func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }
        async let rowsLoaded: Void = loadRows()
        async let heroLoaded: Void = loadHero()
        _ = await (rowsLoaded, heroLoaded)
    }

    private func loadRows() async {
        let specs = specs
        let loaded = await withTaskGroup(of: (Int, [Manga]?).self) { group in
            for (index, spec) in specs.enumerated() {
                group.addTask { (index, try? await Kitsu.list(spec.path)) }
            }
            var results = [Int: [Manga]]()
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

    private func retryFailedRows(waitFirst: Bool) async {
        guard !failedRows.isEmpty, !isRetryingRows else { return }
        isRetryingRows = true
        defer { isRetryingRows = false }
        let specs = specs
        var pause = 2.0
        if waitFirst { try? await Task.sleep(for: .seconds(pause)) }
        while !failedRows.isEmpty, !Task.isCancelled {
            for index in failedRows.sorted() {
                guard let items = try? await Kitsu.list(specs[index].path) else { continue }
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

    private static func row(_ index: Int, _ spec: RowSpec, _ items: [Manga]) -> Row? {
        let items = items.filter { $0.cover != nil }
        return items.isEmpty ? nil : Row(id: index, title: spec.title, ranked: spec.ranked, items: spec.ranked ? Array(items.prefix(10)) : items)
    }

    /// As Home's: picks titles from what's trending and adds each once its artwork has arrived,
    /// trying another with growing pauses if one fails, so the hero never sits empty.
    func loadHero() async {
        guard heroes.count < Self.heroCount, !isLoadingHero else { return }
        isLoadingHero = true
        defer { isLoadingHero = false }

        var pause = 2.0
        while heroes.count < Self.heroCount, !Task.isCancelled {
            if heroPool.isEmpty {
                heroPool = Array(((try? await Kitsu.list(specs[0].path)) ?? []).filter { $0.art != nil }.prefix(10))
                if !heroPool.isEmpty { save() }
            }
            let shown = Set(heroes.map(\.id))
            guard let pick = heroPool.filter({ !shown.contains($0.id) }).randomElement() else {
                if heroPool.isEmpty { try? await Task.sleep(for: .seconds(pause)); pause = min(pause * 2, 15); continue }
                return
            }
            if heroes.isEmpty, let glow = await LoadedArt.image(pick.thumb ?? pick.cover, maxPixel: 64) {
                withAnimation(.easeInOut(duration: 0.4)) { heroGlow = glow }
            }
            let art = await LoadedArt.load(artwork: pick.art, logo: nil)
            if art.artwork != nil {
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.35)) { heroes.append(Hero(manga: pick, art: art)) }
                pause = 2
            } else {
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 15)
            }
        }
    }

    private func save() {
        MangaFeedStore.write(MangaFeedStore.Snapshot(
            saved: .now,
            rows: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.items) }),
            heroPool: heroPool
        ), for: kind)
    }

    /// The rows, in order; the first (what's trending) also gives the hero its titles.
    private static func rows(for kind: MangaKind) -> [RowSpec] {
        let noun = kind == .all ? "Manga" : kind.rawValue
        // Every list is of this kind, and 20 long (Kitsu's most).
        let only = (kind.subtype.map { "filter[subtype]=\($0)&" } ?? "") + "page[limit]=20"
        let lastYear = Calendar.current.component(.year, from: .now) - 1
        var rows: [RowSpec] = [
            // Kitsu's trending list can't be narrowed to a kind; for one, it's what's most read now.
            .init(title: "Top 10 \(noun) Today", ranked: true,
                  path: kind == .all ? "/trending/manga?limit=20" : "/manga?\(only)&filter[status]=current&sort=-userCount"),
            .init(title: "Popular Right Now", path: "/manga?\(only)&filter[status]=current&sort=-userCount"),
            .init(title: "All-Time Favourites", path: "/manga?\(only)&sort=-favoritesCount"),
            .init(title: "Highly Rated", path: "/manga?\(only)&filter[averageRating]=82..&sort=-userCount"),
        ]
        if kind == .all {
            rows.append(.init(title: "Popular Manhwa", path: "/manga?filter[subtype]=manhwa&page[limit]=20&sort=-userCount"))
        }
        rows.append(.init(title: "New This Year", path: "/manga?\(only)&filter[year]=\(lastYear)..&sort=-userCount"))
        for genre in ["Action", "Romance", "Fantasy", "Comedy", "Slice of Life", "Psychological", "Horror", "Sports", "Isekai"] {
            let slug = genre.lowercased().replacingOccurrences(of: " ", with: "-")
            rows.append(.init(title: genre, path: "/manga?\(only)&filter[categories]=\(slug)&sort=-userCount"))
        }
        rows.append(.init(title: "Completed Series", path: "/manga?\(only)&filter[status]=finished&sort=-userCount"))
        return rows
    }
}

/// Each kind's rows as last loaded, saved in Caches, as Home's `FeedStore`.
enum MangaFeedStore {
    struct Snapshot: Codable, Sendable {
        let saved: Date
        let rows: [Int: [Manga]]
        let heroPool: [Manga]
        var age: TimeInterval { Date.now.timeIntervalSince(saved) }
    }

    private static func file(_ kind: MangaKind) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Feeds", directoryHint: .isDirectory)
            .appending(path: "Books-\(kind.rawValue).json")
    }

    static func read(_ kind: MangaKind) async -> Snapshot? {
        let url = file(kind)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(Snapshot.self, from: data)
        }.value
    }

    static func write(_ snapshot: Snapshot, for kind: MangaKind) {
        let url = file(kind)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
