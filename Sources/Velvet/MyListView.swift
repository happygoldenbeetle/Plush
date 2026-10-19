import SwiftUI

struct MyListView: View {
    @Environment(MyList.self) private var myList

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack {
            Group {
                if myList.items.isEmpty {
                    ContentUnavailableView {
                        Label("Your list is empty", systemImage: "plus.square.on.square")
                    } description: {
                        Text("Tap My List on any movie or show to save it here.")
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(myList.items) { item in
                                NavigationLink(value: item) { GridPoster(item: item) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Remove from My List", systemImage: "minus.circle", role: .destructive) {
                                            withAnimation { myList.toggle(item) }
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("My List")
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
        }
    }
}
