import SwiftUI

/// Saved titles in three tabs, like New & Hot: what's out to watch, what's been watched, and what
/// hasn't come out yet. Hold a poster for its actions.
struct MyListView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case watchlist = "Watchlist"
        case watched = "Watched"
        case upcoming = "Upcoming"
        var id: String { rawValue }
    }

    @Environment(MyList.self) private var myList
    @State private var tab: Tab = .watchlist

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    private var items: [MediaItem] {
        switch tab {
        case .watchlist: myList.released
        case .watched: myList.watched
        case .upcoming: myList.upcoming
        }
    }

    var body: some View {
        NavigationStack {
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
                            ForEach(items) { item in
                                NavigationLink(value: item) { GridPoster(item: item) }
                                    .buttonStyle(.plain)
                                    .contextMenu { menu(for: item) }
                            }
                        }
                        .padding(.horizontal)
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
    private func menu(for item: MediaItem) -> some View {
        if tab == .watched {
            Button("Mark as Unwatched", systemImage: "eye.slash") {
                withAnimation { myList.toggleWatched(item) }
            }
        } else {
            if tab == .watchlist {
                Button("Mark as Watched", systemImage: "eye") {
                    withAnimation { myList.toggleWatched(item) }
                }
            }
            Button("Remove from My List", systemImage: "minus.circle", role: .destructive) {
                withAnimation { myList.toggle(item) }
            }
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
