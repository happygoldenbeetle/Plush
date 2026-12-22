import Foundation
import Observation

/// What to play: a film, or an episode of a show.
struct PlaybackRequest: Identifiable {
    let id = UUID()
    let item: MediaItem
    var season: Int? = nil
    var episode: Int? = nil
    var title: String {
        if let season, let episode { return "\(item.title) · S\(season) E\(episode)" }
        return item.title
    }
}

/// Where each title was left off (for a show, the episode last watched), kept between launches.
/// The player saves to it as it plays; Play picks up from here, and Home lists it.
@MainActor @Observable
final class WatchProgress {
    static let shared = WatchProgress()
    private static let key = "PlushWatchProgress"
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
        /// The source it last played from (NetMirror, VixSrc…), tried first when it's resumed.
        var source: String?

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
    /// `source` is what's playing it; a download isn't a source to go back to, so the one already
    /// noted is kept.
    func record(_ request: PlaybackRequest, position: Double, duration: Double, final: Bool, source: String? = nil) {
        guard duration > 0, position.isFinite, duration.isFinite else { return }
        let source = LocalPlayback.streamSources.contains(source ?? "") ? source : entry(for: request.item)?.source
        let finished = duration - position < max(duration * 0.05, 45)
        if finished {
            if final { finish(request, source: source) }
            return
        }
        guard position >= 30 else { return }
        place(Entry(item: request.item, season: request.season, episode: request.episode,
                    position: position, duration: duration, updated: .now, source: source))
    }

    /// A finished film goes to Watched. A finished episode queues the next one (which Play and the
    /// row then start); after the last episode out, the show goes to Watched.
    private func finish(_ request: PlaybackRequest, source: String?) {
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
                            position: 0, duration: 0, updated: .now, upNext: true, source: source))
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

    /// Puts progress from the account in place of this phone's.
    func replace(_ entries: [Entry]) {
        self.entries = Array(entries.sorted { $0.updated > $1.updated }.prefix(Self.limit))
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.key)
        AccountSync.shared.noteChange()
    }
}
