import SwiftUI

/// Home's "Continue Watching" row: covers with how far along each one is. Tapping (or tapping the
/// hold preview) plays from where it was left; the hold menu has the usual options and Remove.
struct ContinueWatchingRow: View {
    @State private var progress = WatchProgress.shared
    @State private var downloads = DownloadManager.shared
    /// The row opens the player itself, from inside Home's page like the hero's Play button and a
    /// details page do. Opened from above the tab bar instead, rotating it brought the phone back
    /// to the lock screen.
    @State private var playback: PlaybackRequest?

    var body: some View {
        // Downloaded ones are played from the Downloads page instead.
        let entries = progress.entries.filter { downloads.record(for: $0.request)?.state != .completed }
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Continue Watching")
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(entries) { entry in
                            HoldMenuCard(item: entry.item, tapPlays: true, remove: { progress.remove(entry.id) }) {
                                ContinueCard(entry: entry)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            .environment(\.playTitle) { playback = $0 }
            .fullScreenCover(item: $playback) { PlaybackScreen(request: $0) }
            // These play straight from here, without a details page to get NetMirror ready.
            .onAppear { NetMirrorVerification.shared.warmUp() }
        }
    }
}

private struct ContinueCard: View {
    let entry: WatchProgress.Entry
    private static let width: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ReleaseCover(item: entry.item, logoWidth: 110, logoHeight: 34, inset: 10, radius: 8)
                .frame(width: Self.width)
                .overlay(alignment: .bottomLeading) {
                    if entry.fraction > 0 {
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.3))
                            Rectangle().fill(.white).frame(width: Self.width * entry.fraction)
                        }
                        .frame(height: 3)
                        .clipShape(.rect(bottomLeadingRadius: 8, bottomTrailingRadius: 8))
                    }
                }
            Text(entry.item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(entry.caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: Self.width, alignment: .leading)
        .contentShape(.rect)
    }
}

/// Netflix's "Because You Watched": TMDB's suggestions for the title watched most recently (one in
/// progress, else the last one finished). Hidden until there's something watched to go on.
struct BecauseYouWatchedRow: View {
    @Environment(MyList.self) private var myList
    @State private var progress = WatchProgress.shared
    /// The suggestions, with the title they're for.
    @State private var found: (seed: MediaItem, items: [MediaItem])?

    private var seed: MediaItem? { progress.entries.first?.item ?? myList.watched.first }

    var body: some View {
        Group {
            if let found, found.seed.id == seed?.id, !found.items.isEmpty {
                MediaRow(title: "Because You Watched \(found.seed.title)", items: found.items)
            }
        }
        .task(id: seed?.id) {
            guard let seed else { return }
            let path = "/\(seed.mediaType.rawValue)/\(seed.tmdbID)/recommendations"
            guard let items = try? await TMDB.list(path, type: seed.mediaType) else { return }
            found = (seed, items.filter { $0.posterPath != nil && $0.id != seed.id })
        }
    }
}
