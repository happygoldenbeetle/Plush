import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Stand-ins for the app's iOS-only pieces, so Assistant.swift runs on Linux for AssistantChecks.
// TMDB here is a thin copy of the app's search and season calls, against the real API.

@MainActor enum RemoteLog {
    static func info(_ category: String, _ message: String, details: String? = nil) {
        print("  [log] \(message)\(details.map { " — \($0)" } ?? "")")
    }
    static func warning(_ category: String, _ message: String, details: String? = nil) {
        print("  [warn] \(message)\(details.map { " — \($0)" } ?? "")")
    }
}

enum Keychain {
    static func get(_ key: String) -> String? { ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"] }
    static func set(_ value: String?, for key: String) {}
}

enum MediaType: String, Codable, Hashable, Sendable { case movie, tv }

struct MediaItem: Hashable, Sendable {
    let tmdbID: Int
    let mediaType: MediaType
    let title: String
    let releaseDate: String?
    var voteCount = 0
    var id: String { "\(mediaType.rawValue)-\(tmdbID)" }
    var year: String? { releaseDate.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
}

struct Episode: Sendable { let airDate: String? }

enum TMDB {
    private static let apiKey = "0cc7f9b606eed786b0c5d01c1bb8e676"

    private static func get(_ path: String, _ params: [String: String]) async throws -> [String: Any] {
        var components = URLComponents(string: "https://api.themoviedb.org/3" + path)!
        components.queryItems = [URLQueryItem(name: "api_key", value: apiKey), URLQueryItem(name: "language", value: "en-US")]
            + params.map { URLQueryItem(name: $0.key, value: $0.value) }
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func list(_ path: String, _ params: [String: String] = [:], type: MediaType? = nil) async throws -> [MediaItem] {
        let results = (try await get(path, params)["results"] as? [[String: Any]]) ?? []
        return results.compactMap { raw in
            let kind = (raw["media_type"] as? String).flatMap(MediaType.init(rawValue:)) ?? (raw["media_type"] == nil ? type : nil)
            guard let kind, let id = raw["id"] as? Int, let title = (raw["title"] ?? raw["name"]) as? String else { return nil }
            let date = (raw["release_date"] ?? raw["first_air_date"]) as? String
            return MediaItem(tmdbID: id, mediaType: kind, title: title, releaseDate: date?.isEmpty == false ? date : nil,
                             voteCount: raw["vote_count"] as? Int ?? 0)
        }
    }

    static func season(showID: Int, number: Int) async throws -> [Episode] {
        let episodes = (try await get("/tv/\(showID)/season/\(number)", [:])["episodes"] as? [[String: Any]]) ?? []
        return episodes.map { Episode(airDate: $0["air_date"] as? String) }
    }
}
