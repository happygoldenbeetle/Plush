import SwiftUI

/// Saved titles in three tabs, like New & Hot: what's out to watch, what's been watched, and what
/// hasn't come out yet. Hold a poster for its preview and actions.
struct MyListView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case watchlist = "Watchlist"
        case watched = "Watched"
        case upcoming = "Upcoming"
        var id: String { rawValue }
    }

    @Environment(MyList.self) private var myList
    @State private var tab: Tab = .watchlist
    @State private var path = NavigationPath()

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    private var items: [MediaItem] {
        switch tab {
        case .watchlist: myList.released
        case .watched: myList.watched
        case .upcoming: myList.upcoming
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 20) {
                    Picker("Section", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .sensoryFeedback(.selection, trigger: tab)

                    if items.isEmpty {
                        empty.padding(.top, 60)
                    } else {
                        LazyVGrid(columns: columns, spacing: 8) {
                            // Same hold preview and menu as Home (white items): My List,
                            // Mark as Watched/Unwatched, Play Trailer, Share. Tap to open.
                            ForEach(items) { item in
                                HoldMenuCard(item: item) { GridPoster(item: item) }
                            }
                        }
                        .padding(.horizontal)
                        .environment(\.openTitle) { path.append($0) }
                    }
                }
                .padding(.bottom, 24)
            }
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("My List")
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
        }
    }

    @ViewBuilder
    private var empty: some View {
        switch tab {
        case .watchlist:
            ContentUnavailableView {
                Label("Nothing to watch yet", systemImage: "plus.square.on.square")
            } description: {
                Text("Tap My List on any movie or show to save it here.")
            }
        case .watched:
            ContentUnavailableView {
                Label("Nothing watched yet", systemImage: "eye")
            } description: {
                Text("Hold a poster and choose Mark as Watched.")
            }
        case .upcoming:
            ContentUnavailableView {
                Label("Nothing upcoming", systemImage: "calendar")
            } description: {
                Text("Saved titles that haven't come out yet show up here.")
            }
        }
    }
}
