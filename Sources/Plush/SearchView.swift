import SwiftUI

struct SearchView: View {
    /// Bumped when the Search tab is tapped while already on Search.
    let reselected: Int
    @State private var path = NavigationPath()
    @FocusState private var searchFieldFocused: Bool
    @State private var query = ""
    @State private var results: [MediaItem] = []
    @State private var topSearches: [MediaItem] = []
    /// The query the current results (or error) are for. Until it matches what's typed, the
    /// search is still on its way, so the skeleton shows rather than "No results".
    @State private var searchedQuery: String?
    @State private var error: String?
    @State private var recents = RecentSearches.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3)

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if trimmedQuery.isEmpty {
                    suggestions
                } else {
                    ScrollView { resultsContent }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .background(Color.plushBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("Search")
            // The system field, with its Liquid Glass look and dictation microphone.
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, shows, anime…")
            .searchFocused($searchFieldFocused)
            .onSubmit(of: .search) { searchFieldFocused = false }
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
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

    @ViewBuilder private var resultsContent: some View {
        if searchedQuery != trimmedQuery && results.isEmpty {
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
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
                .padding(.top, 80)
        } else {
            // Tap to open, or hold for the title's preview and menu.
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(results) { item in
                    HoldMenuCard(item: item) { GridPoster(item: item) }
                }
            }
            .padding(.horizontal)
            .environment(\.openTitle) { open($0, remember: true) }
        }
    }

    // MARK: - Lists

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// Recent and top searches as posters three across, like My List and Downloads, each under its
    /// heading. Every poster holds for the title's preview and menu; recents can be removed there.
    private var suggestions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !recents.items.isEmpty {
                    HStack(alignment: .firstTextBaseline) {
                        SuggestionHeader(title: "Recent Searches")
                        Spacer()
                        Button("Clear") {
                            withAnimation(.smooth) { recents.clear() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .buttonStyle(.plain)
                    }
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(recents.items) { item in
                            HoldMenuCard(item: item, remove: { withAnimation(.smooth) { recents.remove(item) } }) { GridPoster(item: item) }
                        }
                    }
                    .environment(\.openTitle) { open($0, remember: true) }
                }
                SuggestionHeader(title: "Top Searches")
                    .padding(.top, recents.items.isEmpty ? 0 : 14)
                LazyVGrid(columns: columns, spacing: 8) {
                    if topSearches.isEmpty {
                        ForEach(0..<9, id: \.self) { _ in
                            Color.clear
                                .aspectRatio(2 / 3, contentMode: .fit)
                                .overlay { SkeletonBlock(radius: 8) }
                        }
                    }
                    ForEach(topSearches) { item in
                        HoldMenuCard(item: item) { GridPoster(item: item) }
                    }
                }
                .environment(\.openTitle) { open($0, remember: false) }
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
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
            error = nil
            searchedQuery = nil
            return
        }
        // Debounce: .task(id:) cancels this when the query changes again.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        do {
            let found = try await TMDB.search(text)
            guard !Task.isCancelled else { return }
            results = found.filter { $0.posterPath != nil }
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
        topSearches = ((try? await TMDB.list("/trending/all/day")) ?? []).filter { $0.posterPath != nil }
    }
}

private struct SuggestionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.white)
            .textCase(nil)
    }
}

/// Titles opened from search, newest first, kept between launches.
@MainActor @Observable
final class RecentSearches {
    static let shared = RecentSearches()
    private static let key = "PlushRecentSearches"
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
