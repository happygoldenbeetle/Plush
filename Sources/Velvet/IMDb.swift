import SwiftUI

/// IMDb ratings, shown in place of TMDB's user score. TMDB gives each title's IMDb id and OMDb
/// gives its rating. OMDb's free key allows 1,000 lookups a day, so every answer is kept on disk
/// for a few days and each title is only looked up once at a time.
@MainActor @Observable
final class IMDb {
    static let shared = IMDb()

    private static let omdbKey = "69f3bcf4"
    private static let storageKey = "imdbRatings"
    /// How long a rating is trusted before it's looked up again.
    private static let freshFor: TimeInterval = 3 * 24 * 60 * 60

    private struct Entry: Codable {
        /// Nil when IMDb has no rating for the title (too new, too obscure).
        let rating: String?
        let fetched: Date
    }

    private var entries: [String: Entry]
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        entries = data.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// The IMDb rating ("7.8"), or nil if it isn't known (yet).
    func rating(for item: MediaItem) -> String? {
        entries[item.id]?.rating
    }

    /// Looks the rating up unless a recent answer is already stored.
    func load(_ item: MediaItem) async {
        let id = item.id
        if let entry = entries[id], Date.now.timeIntervalSince(entry.fetched) < Self.freshFor { return }
        guard !inFlight.contains(id) else { return }
        inFlight.insert(id)
        defer { inFlight.remove(id) }

        // Failures (offline, the daily limit) aren't stored, so they're retried next time.
        let imdbID: String?
        do { imdbID = try await TMDB.imdbID(for: item) } catch { return }
        let rating: String?
        if let imdbID {
            guard let fetched = await Self.fetchRating(imdbID) else { return }
            rating = fetched.isEmpty ? nil : fetched
        } else {
            rating = nil
        }
        entries[id] = Entry(rating: rating, fetched: .now)
        scheduleSave()
    }

    /// "" when OMDb answers but has no rating; nil when the lookup failed.
    private static func fetchRating(_ imdbID: String) async -> String? {
        struct Response: Decodable {
            let Response: String
            let imdbRating: String?
        }
        var components = URLComponents(string: "https://www.omdbapi.com/")!
        components.queryItems = [URLQueryItem(name: "apikey", value: omdbKey), URLQueryItem(name: "i", value: imdbID)]
        guard let url = components.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let response = try? JSONDecoder().decode(Response.self, from: data),
              response.Response == "True"
        else { return nil }
        guard let rating = response.imdbRating, Double(rating) != nil else { return "" }
        return rating
    }

    /// Writes once things settle rather than after every rating in a grid.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(entries) else { return }
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

extension View {
    /// Fetches the title's IMDb rating while this view is on screen.
    func loadsIMDbRating(for item: MediaItem) -> some View {
        task(id: item.id) { await IMDb.shared.load(item) }
    }
}
