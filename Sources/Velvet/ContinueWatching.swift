import SwiftUI

/// Where each title was left off (for a show, the episode last watched), kept between launches.
/// The player saves to it as it plays; Play picks up from here, and Home lists it.
@MainActor @Observable
final class WatchProgress {
    static let shared = WatchProgress()
    private static let key = "VelvetWatchProgress"
    private static let limit = 20

    struct Entry: Codable, Identifiable {
        let item: MediaItem
        let season: Int?
        let episode: Int?
        let position: Double
        let duration: Double
        let updated: Date

        var id: String { item.id }
        var fraction: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }
        var request: PlaybackRequest { PlaybackRequest(item: item, season: season, episode: episode) }

        /// "S1 E3 · 24m left" for an episode, "1h 12m left" for a film.
        var caption: String {
            let minutes = max(Int((duration - position) / 60), 1)
            let left = minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes)m left"
            guard let season, let episode else { return left }
            return "S\(season) E\(episode) · \(left)"
        }
    }

    /// Newest first.
    private(set) var entries: [Entry]

    private init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    /// Notes how far `request` has got. Under half a minute in doesn't count as started. Near the
    /// end it counts as watched and leaves the list, but only when the player closes (`final`), so
    /// the row isn't changed under a player that's still open over the credits.
    func record(_ request: PlaybackRequest, position: Double, duration: Double, final: Bool) {
        guard duration > 0, position.isFinite, duration.isFinite else { return }
        let finished = duration - position < max(duration * 0.05, 45)
        if finished {
            if final { remove(request.item.id) }
            return
        }
        guard position >= 30 else { return }
        entries.removeAll { $0.id == request.item.id }
        entries.insert(Entry(item: request.item, season: request.season, episode: request.episode,
                             position: position, duration: duration, updated: .now), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
    }

    /// Where to start `request` from: a few seconds before where it was left, if it's the same
    /// film or episode.
    func resumePoint(for request: PlaybackRequest) -> Double? {
        guard let entry = entries.first(where: { $0.id == request.item.id }),
              entry.season == request.season, entry.episode == request.episode else { return nil }
        return max(entry.position - 5, 0)
    }

    func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
}

/// Home's "Continue Watching" row: wide stills with how far along each one is. Tapping plays from
/// where it was left; holding offers the details page or removing it.
struct ContinueWatchingRow: View {
    @State private var progress = WatchProgress.shared
    @State private var playback: PlaybackRequest?
    @Environment(\.openTitle) private var openTitle

    var body: some View {
        if !progress.entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Continue Watching")
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(progress.entries) { entry in
                            Button { playback = entry.request } label: { ContinueCard(entry: entry) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Play", systemImage: "play.fill") { playback = entry.request }
                                    Button("Details", systemImage: "info.circle") { openTitle?(entry.item) }
                                    Button("Remove from Row", systemImage: "xmark", role: .destructive) {
                                        withAnimation(.smooth) { progress.remove(entry.id) }
                                    }
                                }
                                .tint(.white)
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            .fullScreenCover(item: $playback) { PlaybackScreen(request: $0) }
            .sensoryFeedback(.impact(flexibility: .soft), trigger: playback?.id) { _, new in new != nil }
        }
    }
}

private struct ContinueCard: View {
    let entry: WatchProgress.Entry
    private static let width: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteImage(url: TMDB.image(entry.item.backdropPath ?? entry.item.posterPath, size: "w780"), fallbackText: entry.item.title)
                .frame(width: Self.width, height: Self.width * 9 / 16)
                .overlay {
                    Image(systemName: "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular, in: .circle)
                }
                .overlay(alignment: .bottomLeading) {
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.white.opacity(0.3))
                        Rectangle().fill(Color.velvetRed).frame(width: Self.width * entry.fraction)
                    }
                    .frame(height: 3)
                }
                .clipShape(.rect(cornerRadius: 8))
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
        .accessibilityElement(children: .combine)
        .accessibilityHint("Resumes playback")
    }
}
