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
        /// The episode after one that was finished, not started yet.
        var upNext: Bool?

        var id: String { item.id }
        var fraction: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }
        var request: PlaybackRequest { PlaybackRequest(item: item, season: season, episode: episode) }

        /// "S1 E3 · 24m left" for an episode, "1h 12m left" for a film.
        var caption: String {
            let minutes = max(Int((duration - position) / 60), 1)
            let left = minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes)m left"
            guard let season, let episode else { return left }
            if upNext == true { return "S\(season) E\(episode) · Up next" }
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
    /// end it counts as watched, but only once the player closes (`final`), so the row isn't
    /// changed under a player that's still open over the credits.
    func record(_ request: PlaybackRequest, position: Double, duration: Double, final: Bool) {
        guard duration > 0, position.isFinite, duration.isFinite else { return }
        let finished = duration - position < max(duration * 0.05, 45)
        if finished {
            if final { finish(request) }
            return
        }
        guard position >= 30 else { return }
        place(Entry(item: request.item, season: request.season, episode: request.episode,
                    position: position, duration: duration, updated: .now))
    }

    /// A finished film goes to Watched. A finished episode queues the next one (which Play and the
    /// row then start); after the last episode out, the show goes to Watched.
    private func finish(_ request: PlaybackRequest) {
        let item = request.item
        guard let season = request.season, let episode = request.episode else {
            remove(item.id)
            MyList.shared.markWatched(item)
            return
        }
        Task {
            let next: (season: Int, episode: Int)?
            do { next = try await Self.episode(after: episode, in: season, of: item) } catch {
                // Offline: leave things as they are rather than wrongly calling the show finished.
                return
            }
            if let next {
                place(Entry(item: item, season: next.season, episode: next.episode,
                            position: 0, duration: 0, updated: .now, upNext: true))
            } else {
                remove(item.id)
                MyList.shared.markWatched(item)
            }
        }
    }

    /// The next episode that has aired: later in this season, else the first of the next season.
    /// Nil when there's none yet.
    nonisolated private static func episode(after episode: Int, in season: Int, of item: MediaItem) async throws -> (season: Int, episode: Int)? {
        let today = TMDB.todayISO
        func aired(_ list: [Episode]) -> [Episode] { list.filter { ($0.airDate ?? "9999") <= today } }
        if let next = aired(try await TMDB.season(showID: item.tmdbID, number: season)).first(where: { $0.episodeNumber > episode }) {
            return (season, next.episodeNumber)
        }
        let details = try await TMDB.details(item)
        guard let following = details.seasons.first(where: { $0.seasonNumber > season }),
              let first = aired(try await TMDB.season(showID: item.tmdbID, number: following.seasonNumber)).first
        else { return nil }
        return (following.seasonNumber, first.episodeNumber)
    }

    private func place(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
    }

    /// Where a title was left: its film, or for a show the episode to carry on with.
    func entry(for item: MediaItem) -> Entry? {
        entries.first { $0.id == item.id }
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
