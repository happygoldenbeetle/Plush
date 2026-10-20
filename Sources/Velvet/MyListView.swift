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
                Label {
                    Text("Nothing to watch yet")
                } icon: {
                    // The same bookmark as the My List tab in the tab bar.
                    Image(uiImage: TabIcon.myList)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 44, height: 44)
                }
            }
        case .watched:
            ContentUnavailableView("Nothing watched yet", systemImage: "checkmark.circle")
        case .upcoming:
            ContentUnavailableView("Nothing upcoming", systemImage: "calendar")
        }
    }
}
