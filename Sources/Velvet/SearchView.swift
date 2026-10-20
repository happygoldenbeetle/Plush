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

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    topSearchList
                } else if searchedQuery != trimmedQuery && results.isEmpty {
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
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(results) { item in
                            NavigationLink(value: item) { GridPoster(item: item) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("Search")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, shows, anime…")
            .searchFocused($searchFieldFocused)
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

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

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
                    NavigationLink(value: item) {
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
            }
        }
    }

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
        topSearches = (try? await TMDB.list("/trending/all/day")) ?? []
    }
}
