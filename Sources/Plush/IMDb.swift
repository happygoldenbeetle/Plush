import Foundation
import Observation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking // Windows
#endif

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

    /// A season's episode ratings, by episode number; one OMDb lookup covers the whole season.
    private struct SeasonEntry: Codable {
        let ratings: [Int: String]
        let fetched: Date
    }

    private static let seasonStorageKey = "imdbSeasonRatings"

    private var entries: [String: Entry]
    private var seasons: [String: SeasonEntry]
    /// IMDb ids already looked up this session, so a show's seasons don't each ask TMDB again.
    @ObservationIgnored private var imdbIDs: [String: String?] = [:]
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        entries = data.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        let seasonData = UserDefaults.standard.data(forKey: Self.seasonStorageKey)
        seasons = seasonData.flatMap { try? JSONDecoder().decode([String: SeasonEntry].self, from: $0) } ?? [:]
    }

    private static func seasonKey(_ show: MediaItem, _ season: Int) -> String { "\(show.id)-s\(season)" }

    /// An episode's IMDb rating, or nil if it isn't known (yet).
    func rating(show: MediaItem, season: Int, episode: Int) -> String? {
        seasons[Self.seasonKey(show, season)]?.ratings[episode]
    }

    /// Looks up every episode rating of a season in one go, unless a recent answer is stored.
    func loadSeason(show: MediaItem, season: Int) async {
        let key = Self.seasonKey(show, season)
        if let entry = seasons[key], Date.now.timeIntervalSince(entry.fetched) < Self.freshFor { return }
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        guard let lookedUp = await imdbID(for: show) else { return }
        var ratings: [Int: String] = [:]
        if let imdbID = lookedUp {
            struct Response: Decodable {
                struct Episode: Decodable { let Episode: String; let imdbRating: String? }
                let Response: String
                let Episodes: [Episode]?
            }
            guard let data = await Self.omdb(["i": imdbID, "Season": String(season)]),
                  let response = try? JSONDecoder().decode(Response.self, from: data),
                  response.Response == "True"
            else { return }
            for episode in response.Episodes ?? [] {
                if let number = Int(episode.Episode), let rating = episode.imdbRating, Double(rating) != nil {
                    ratings[number] = rating
                }
            }
        }
        seasons[key] = SeasonEntry(ratings: ratings, fetched: .now)
        scheduleSave()
    }

    /// `.some(nil)` when TMDB has no IMDb id for the title; nil when the lookup failed.
    private func imdbID(for item: MediaItem) async -> String?? {
        if let known = imdbIDs[item.id] { return known }
        do {
            let id = try await TMDB.imdbID(for: item)
            imdbIDs[item.id] = id
            return id
        } catch {
            return nil
        }
    }

    private static func omdb(_ params: [String: String]) async -> Data? {
        var components = URLComponents(string: "https://www.omdbapi.com/")!
        components.queryItems = [URLQueryItem(name: "apikey", value: omdbKey)]
            + params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url, let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return data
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
        guard let imdbID = await imdbID(for: item) else { return }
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
        guard let data = await omdb(["i": imdbID]),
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
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(entries) {
                UserDefaults.standard.set(data, forKey: Self.storageKey)
            }
            if let data = try? JSONEncoder().encode(seasons) {
                UserDefaults.standard.set(data, forKey: Self.seasonStorageKey)
            }
        }
    }
}

#if canImport(SwiftUI)
extension View {
    /// Fetches the title's IMDb rating while this view is on screen.
    func loadsIMDbRating(for item: MediaItem) -> some View {
        task(id: item.id) { await IMDb.shared.load(item) }
    }
}
#endif
