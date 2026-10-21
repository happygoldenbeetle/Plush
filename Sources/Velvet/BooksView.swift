import SwiftUI

/// Manga, manhwa and manhua from Kitsu, laid out like Home: featured titles at the top you can
/// swipe through, then rows. The drop-down picks where they're from, as Home's picks films or shows.
struct BooksView: View {
    /// Bumped when the Books tab is tapped while already on it.
    let reselected: Int
    @State private var kind: MangaKind = .all
    @State private var feeds = MangaFeeds()
    @State private var path = NavigationPath()
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var atTop = true

    private var feed: MangaFeed { feeds.feed(for: kind) }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        MangaHero(items: feed.featured, loading: feed.rows.isEmpty && feed.error == nil, topInset: geo.safeAreaInsets.top)
                            .id(kind)
                            .transition(.opacity)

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
                    .animation(.easeInOut(duration: 0.35), value: kind)
                }
                .scrollPosition($scrollPosition)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .scrollEdgeEffectHidden(atTop, for: .top)
                .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 12 } action: { _, top in
                    withAnimation(.easeOut(duration: 0.2)) { atTop = top }
                }
                .ignoresSafeArea(edges: .top)
            }
            .background(Color.velvetBackground)
            .task(id: kind) { await feed.loadIfNeeded() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Kind", selection: $kind.animation(.snappy)) {
                            ForEach(MangaKind.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        DropdownLabel(title: kind == .all ? "Books" : kind.rawValue)
                            .padding(.horizontal, 6)
                    }
                    .sensoryFeedback(.selection, trigger: kind)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: MangaSearchRoute()) {
                        Image(systemName: "magnifyingglass")
                    }
                    .tint(.white)
                    .accessibilityLabel("Search Books")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Manga.self) { MangaDetailView(manga: $0) }
            .navigationDestination(for: MangaSearchRoute.self) { _ in MangaSearchView() }
            .environment(\.openManga) { path.append($0) }
        }
        // Tapping Books again: back out of a page first, then scroll to the top.
        .onChange(of: reselected) {
            if !path.isEmpty {
                path = NavigationPath()
            } else {
                withAnimation(.smooth) { scrollPosition.scrollTo(edge: .top) }
            }
        }
    }
}

extension EnvironmentValues {
    /// Opens a manga's page on the Books stack (from the hero's Read when there's nowhere to read it).
    @Entry var openManga: (@MainActor (Manga) -> Void)? = nil
}

// MARK: - Feed

/// Each kind's page, loaded once and kept while the app runs, as Home's are.
@MainActor
@Observable
final class MangaFeeds {
    private var feeds: [MangaKind: MangaFeed] = [:]

    func feed(for kind: MangaKind) -> MangaFeed {
        if let feed = feeds[kind] { return feed }
        let feed = MangaFeed(kind: kind)
        feeds[kind] = feed
        return feed
    }
}

@MainActor
@Observable
final class MangaFeed {
    struct Row: Identifiable {
        let title: String
        let items: [Manga]
        let ranked: Bool
        var id: String { title }
    }

    let kind: MangaKind
    private(set) var rows: [Row] = []
    /// The hero's titles: the top of what's trending, the ones with a cover.
    private(set) var featured: [Manga] = []
    private(set) var error: String?
    private var loading = false

    static let featuredCount = 6

    init(kind: MangaKind) { self.kind = kind }

    func loadIfNeeded() async {
        guard rows.isEmpty, !loading else { return }
        await load()
    }

    func load() async {
        loading = true
        defer { loading = false }
        error = nil
        do {
            let filled = try await Kitsu.rows(Self.rows(for: kind))
            withAnimation(.easeOut(duration: 0.3)) {
                rows = filled.map { query, items in
                    Row(title: query.title, items: query.ranked ? Array(items.prefix(10)) : items, ranked: query.ranked)
                }
                featured = Array((filled.first?.1 ?? []).filter { $0.cover != nil }.prefix(Self.featuredCount))
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The rows, in order; the first (what's trending) also gives the hero its titles.
    private static func rows(for kind: MangaKind) -> [Kitsu.RowQuery] {
        let noun = kind == .all ? "Manga" : kind.rawValue
        // Every list is of this kind, and 20 long (Kitsu's most).
        let only = (kind.subtype.map { "filter[subtype]=\($0)&" } ?? "") + "page[limit]=20"
        let lastYear = Calendar.current.component(.year, from: .now) - 1
        var rows: [Kitsu.RowQuery] = [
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

// MARK: - Hero

/// The featured titles, swiped through like Home's: each one's cover large in the middle over a
/// blurred wash of itself, with its name, kind and genres, and Info / Read under it.
private struct MangaHero: View {
    let items: [Manga]
    let loading: Bool
    let topInset: CGFloat
    @State private var page: Int? = 0
    @State private var swiping = false

    private var current: Int { min(max(page ?? 0, 0), max(items.count - 1, 0)) }

    var body: some View {
        ZStack(alignment: .bottom) {
            if items.isEmpty {
                Color.velvetCard
                    .shimmer()
                    .mask { HeroBackdropFade() }
                    .opacity(loading ? 1 : 0)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, manga in
                            MangaHeroPage(manga: manga, topInset: topInset)
                                .containerRelativeFrame(.horizontal)
                                .id(index)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .onScrollPhaseChange { _, phase in swiping = phase.isScrolling }
                .transaction { $0.animation = nil }

                if items.count > 1 {
                    PageDots(count: items.count, current: current)
                        .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.72 }
        .sensoryFeedback(trigger: page) { _, _ in swiping ? .selection : nil }
    }
}

private struct MangaHeroPage: View {
    let manga: Manga
    let topInset: CGFloat

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: topInset + 8)
            NavigationLink(value: manga) {
                RemoteImage(url: manga.cover, fallbackText: manga.title)
                    .frame(width: 176, height: 264)
                    .clipShape(.rect(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)

            Text(manga.title)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 24)

            // Kitsu's trending list comes without genres; the year stands in then.
            Text(([manga.kindLabel] + (manga.genres.isEmpty ? [manga.year.map(String.init)].compactMap { $0 } : Array(manga.genres.prefix(2))))
                .joined(separator: " · "))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))

            MangaHeroActions(manga: manga)
                .padding(.top, 4)
        }
        // Room for the page dots underneath.
        .padding(.bottom, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background {
            // The cover itself, blurred and dimmed, fading into the page.
            RemoteImage(url: manga.cover)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 40, opaque: true)
                .overlay(Color.black.opacity(0.35))
                .clipped()
                .mask { HeroBackdropFade() }
        }
    }
}

/// Info and Read, round like Home's. Read opens the title where it's officially published (MANGA
/// Plus, Webtoon…), or its page here when nowhere is known.
private struct MangaHeroActions: View {
    let manga: Manga
    @Environment(\.openURL) private var openURL
    @Environment(\.openManga) private var openManga
    @State private var finding = false

    var body: some View {
        HStack(spacing: 30) {
            NavigationLink(value: manga) {
                InfoGlyph()
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("About \(manga.title)")

            Button(action: read) {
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
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.white).interactive(), in: .circle)
            .accessibilityLabel("Read \(manga.title)")

            // Balances Info, so Read stays centred.
            Color.clear.frame(width: 54, height: 54)
        }
    }

    private func read() {
        guard !finding else { return }
        finding = true
        Task {
            defer { finding = false }
            if let details = try? await Kitsu.details(manga), let link = details.bestReader {
                openURL(link.url)
            } else {
                openManga?(manga)
            }
        }
    }
}

// MARK: - Rows and cards

/// A titled row of covers, as on Home; each opens the title's page.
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
                        NavigationLink(value: manga) {
                            if ranked {
                                RankedMangaCard(manga: manga, rank: index + 1)
                            } else {
                                MangaCover(manga: manga, width: PosterCard.rowWidth)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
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

/// A cover filling its grid cell (search, More Like This).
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

// MARK: - Search

struct MangaSearchRoute: Hashable {}

/// Search Kitsu's manga by name.
private struct MangaSearchView: View {
    @State private var text = ""
    @State private var results: [Manga] = []
    @State private var searching = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            if let error, results.isEmpty {
                ContentUnavailableView("Couldn't Search", systemImage: "wifi.exclamationmark", description: Text(error))
                    .padding(.top, 80)
            } else if !text.isEmpty, !searching, results.isEmpty {
                ContentUnavailableView.search(text: text)
                    .padding(.top, 80)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(results) { manga in
                        NavigationLink(value: manga) { MangaGridCover(manga: manga) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
        }
        .background(Color.velvetBackground)
        .navigationTitle("Search Books")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Manga, manhwa, manhua")
        .task(id: text) {
            let query = text.trimmingCharacters(in: .whitespaces)
            guard !query.isEmpty else {
                results = []
                error = nil
                return
            }
            // Waits for a pause in typing, so each letter isn't a request.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            searching = true
            defer { searching = false }
            do {
                let found = try await Kitsu.search(query)
                guard !Task.isCancelled else { return }
                results = found
                error = nil
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
