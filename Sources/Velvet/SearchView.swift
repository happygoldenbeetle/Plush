import SwiftUI

struct SearchView: View {
    /// Bumped when the Search tab is tapped while already on Search.
    let reselected: Int
    @State private var path = NavigationPath()
    @FocusState private var searchFieldFocused: Bool
    @State private var query = ""
    @State private var results: [MediaItem] = []
    /// Manga, manhwa and manhua by that name (from the Books tab's source), under the films and shows.
    @State private var manga: [Manga] = []
    @State private var topSearches: [MediaItem] = []
    /// The query the current results (or error) are for. Until it matches what's typed, the
    /// search is still on its way, so the skeleton shows rather than "No results".
    @State private var searchedQuery: String?
    @State private var error: String?
    @State private var recents = RecentSearches.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if trimmedQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 28) {
                        if !recents.items.isEmpty { recentList }
                        topSearchList
                    }
                } else if searchedQuery != trimmedQuery && results.isEmpty && manga.isEmpty {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(0..<9, id: \.self) { _ in
                            Color.clear
                                .aspectRatio(2 / 3, contentMode: .fit)
                                .overlay { SkeletonBlock(radius: 8) }
                        }
                    }
                    .padding(.horizontal)
                    .accessibilityElement()
                    .accessibilityLabel("Searching")
                } else if let error, searchedQuery == trimmedQuery {
                    ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark", description: Text(error))
                        .padding(.top, 80)
                } else if results.isEmpty && manga.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .padding(.top, 80)
                } else {
                    VStack(alignment: .leading, spacing: 28) {
                        if !results.isEmpty {
                            LazyVGrid(columns: columns, spacing: 8) {
                                ForEach(results) { item in
                                    Button { open(item, remember: true) } label: { GridPoster(item: item) }
                                        .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                        if !manga.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionHeader(title: "Books")
                                LazyVGrid(columns: columns, spacing: 8) {
                                    ForEach(manga) { title in
                                        MangaHoldCard(manga: title) { MangaGridCover(manga: title) }
                                    }
                                }
                                .padding(.horizontal)
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("Search")
            // The system field, with its Liquid Glass look and dictation microphone.
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, shows, anime, manga…")
            .searchFocused($searchFieldFocused)
            .onSubmit(of: .search) { searchFieldFocused = false }
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            .navigationDestination(for: Manga.self) { MangaDetailView(manga: $0) }
            .environment(\.openManga) { manga in
                searchFieldFocused = false
                path.append(manga)
            }
            .task(id: query) { await search() }
            .task { await loadTopSearches() }
        }
        // Tapping Search again jumps into the search field with the keyboard up, backing out of a
        // details page first if one is open.
        .onChange(of: reselected) {
            guard path.isEmpty else {
                path = NavigationPath()
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    searchFieldFocused = true
                }
                return
            }
            searchFieldFocused = true
        }
    }

    // MARK: - Lists

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Recent Searches")
                Spacer()
                Button("Clear") {
                    withAnimation(.smooth) { recents.clear() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal)
            }
            LazyVStack(spacing: 6) {
                ForEach(recents.items) { item in
                    titleRow(item, remember: true)
                        .contextMenu {
                            Button("Remove", systemImage: "xmark", role: .destructive) {
                                withAnimation(.smooth) { recents.remove(item) }
                            }
                        }
                }
            }
        }
    }

    private var topSearchList: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Top Searches")
            LazyVStack(spacing: 6) {
                if topSearches.isEmpty {
                    ForEach(0..<8, id: \.self) { _ in
                        HStack(spacing: 12) {
                            SkeletonBlock(width: 130, height: 73)
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonBlock(width: 140, height: 14, radius: 7)
                                SkeletonBlock(width: 90, height: 10, radius: 5)
                            }
                            Spacer()
                        }
                        .padding(.horizontal)
                    }
                }
                ForEach(topSearches) { item in
                    titleRow(item, remember: false)
                }
            }
        }
    }

    private func titleRow(_ item: MediaItem, remember: Bool) -> some View {
        Button { open(item, remember: remember) } label: {
            HStack(spacing: 12) {
                RemoteImage(url: TMDB.image(item.backdropPath, size: "w300"), fallbackText: item.title)
                    .frame(width: 130, height: 73)
                    .clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    MetadataLine(parts: [item.year, item.mediaType.label].compactMap { $0 }, rating: IMDb.shared.rating(for: item))
                        .font(.caption)
                        .loadsIMDbRating(for: item)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// Opens a title; ones picked from search results (or the recents) go to the top of the recents.
    private func open(_ item: MediaItem, remember: Bool) {
        searchFieldFocused = false
        if remember { recents.add(item) }
        path.append(item)
    }

    // MARK: - Loading

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            results = []
            manga = []
            error = nil
            searchedQuery = nil
            return
        }
        // Debounce: .task(id:) cancels this when the query changes again.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        // Books alongside; if that search fails, the films and shows still show.
        async let books = try? Kitsu.search(text)
        do {
            let found = try await TMDB.search(text)
            let foundBooks = await books ?? []
            guard !Task.isCancelled else { return }
            results = found.filter { $0.posterPath != nil }
            manga = foundBooks.filter { $0.cover != nil }
            error = nil
            searchedQuery = text
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            searchedQuery = text
        }
    }

    private func loadTopSearches() async {
        guard topSearches.isEmpty else { return }
        topSearches = (try? await TMDB.list("/trending/all/day")) ?? []
    }
}

/// Titles opened from search, newest first, kept between launches.
@MainActor @Observable
final class RecentSearches {
    static let shared = RecentSearches()
    private static let key = "VelvetRecentSearches"
    private static let limit = 10

    private(set) var items: [MediaItem]

    private init() {
        items = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([MediaItem].self, from: $0) } ?? []
    }

    func add(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }

    func remove(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func clear() {
        items = []
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }
}
