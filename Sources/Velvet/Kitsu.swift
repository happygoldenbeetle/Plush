import Foundation

/// Which comics the Books page shows, by where they're from.
enum MangaKind: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case manga = "Manga"
    case manhwa = "Manhwa"
    case manhua = "Manhua"

    var id: String { rawValue }

    /// Kitsu's subtype for it.
    var subtype: String? { self == .all ? nil : rawValue.lowercased() }
}

/// A manga (or manhwa, manhua, light novel), from Kitsu.
struct Manga: Hashable, Identifiable, Sendable {
    let id: String
    let slug: String?
    let title: String
    let cover: URL?
    let genres: [String]
    /// Out of 100.
    let score: Double?
    let chapters: Int?
    let volumes: Int?
    let status: String?
    let subtype: String?
    let year: Int?

    /// "Manhwa", "Manga", "Light Novel"…
    var kindLabel: String {
        switch subtype {
        case "manhwa": "Manhwa"
        case "manhua": "Manhua"
        case "novel": "Light Novel"
        case "oneshot": "One-shot"
        case "oel": "Comic"
        default: "Manga"
        }
    }

    /// Out of 10, like the films' ratings.
    var rating: String? { score.map { String(format: "%.1f", $0 / 10) } }

    var statusLabel: String? {
        switch status {
        case "current": "Publishing"
        case "finished": "Finished"
        case "upcoming", "unreleased", "tba": "Upcoming"
        default: nil
        }
    }
}

/// Everything on a manga's page.
struct MangaDetails: Sendable {
    let manga: Manga
    let description: String?
    let recommendations: [Manga]
    /// Where it's officially published (MANGA Plus, VIZ, Webtoon…), from AniList.
    let readers: [Reader]
    /// AniList couldn't be asked where to read it (it's down), as opposed to listing nowhere.
    let readersUnavailable: Bool
    let page: URL?

    struct Reader: Hashable, Sendable {
        let site: String
        let url: URL
        let language: String?
    }

    /// Where Read goes: an English reader if there is one.
    var bestReader: Reader? {
        readers.first { $0.language == nil || $0.language == "English" } ?? readers.first
    }
}

enum BooksError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): message
        }
    }
}

/// Kitsu's public API (no key needed): lists, search and each title's details.
enum Kitsu {
    /// One row: Kitsu's list filters, e.g. `filter[status]=current&sort=-userCount`.
    struct RowQuery: Sendable {
        let title: String
        var ranked = false
        let path: String
    }

    /// Fills the rows, a few at a time, in the order given. Rows that come back empty are left out.
    static func rows(_ rows: [RowQuery]) async throws -> [(RowQuery, [Manga])] {
        var filled: [(RowQuery, [Manga])] = []
        for start in stride(from: 0, to: rows.count, by: 5) {
            let batch = Array(rows[start..<min(start + 5, rows.count)])
            let results = try await withThrowingTaskGroup(of: (Int, [Manga]).self) { group in
                for (index, row) in batch.enumerated() {
                    group.addTask { (index, try await list(row.path)) }
                }
                var results = [[Manga]](repeating: [], count: batch.count)
                for try await (index, items) in group { results[index] = items }
                return results
            }
            filled += zip(batch, results).map { ($0, $1) }
        }
        return filled.filter { !$0.1.isEmpty }
    }

    /// A list page (`/manga?…` or `/trending/manga`), with each title's genres.
    static func list(_ path: String) async throws -> [Manga] {
        let joiner = path.contains("?") ? "&" : "?"
        let document = try await get(path + joiner + "include=categories&fields[categories]=title")
        return document.titles
    }

    static func search(_ text: String) async throws -> [Manga] {
        let query = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return try await list("/manga?filter[text]=\(query)&page[limit]=20")
    }

    static func details(_ manga: Manga) async throws -> MangaDetails {
        let document = try await get("/manga/\(manga.id)?include=categories,mappings")
        guard let full = document.titles.first else { throw BooksError.failed("This title couldn't be loaded.") }
        let anilistID = document.included.first { $0.attributes.externalSite == "anilist/manga" }?.attributes.externalId

        // More Like This: what's popular in its first genre (its demographic, "Shounen", says little).
        let demographics: Set<String> = ["Shounen", "Shoujo", "Seinen", "Josei"]
        let genre = full.genres.first { !demographics.contains($0) } ?? full.genres.first
        async let similar: [Manga] = {
            guard let genre else { return [] }
            let slug = genre.lowercased().replacingOccurrences(of: " ", with: "-")
            let found = (try? await list("/manga?filter[categories]=\(slug)&sort=-userCount&page[limit]=19")) ?? []
            return found.filter { $0.id != manga.id }
        }()
        async let readers: [MangaDetails.Reader]? = {
            guard let anilistID else { return [] }
            return try? await AniList.readers(anilistID)
        }()

        let foundReaders = await readers
        return MangaDetails(
            manga: full,
            description: document.description,
            recommendations: Array(await similar.prefix(18)),
            readers: foundReaders ?? [],
            readersUnavailable: foundReaders == nil,
            page: full.slug.flatMap { URL(string: "https://kitsu.app/manga/\($0)") }
        )
    }

    private static func get(_ path: String) async throws -> Document {
        guard let url = URL(string: "https://kitsu.io/api/edge" + path) else { throw BooksError.failed("Bad request.") }
        if let cached = ResponseCache.data(for: url) { return try JSONDecoder().decode(Document.self, from: cached) }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw BooksError.failed("Kitsu didn't answer (\(status)). Try again in a minute.") }
        let document = try JSONDecoder().decode(Document.self, from: data)
        ResponseCache.insert(data, for: url)
        return document
    }

    // MARK: Kitsu's JSON (JSON:API: the titles, plus their genres and links listed alongside)

    private struct Document: Decodable {
        let data: [Resource]
        let included: [Resource]

        enum Keys: String, CodingKey { case data, included }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            // A list, or a single title.
            if let list = try? container.decode([Resource].self, forKey: .data) {
                data = list
            } else {
                data = [try container.decode(Resource.self, forKey: .data)]
            }
            included = try container.decodeIfPresent([Resource].self, forKey: .included) ?? []
        }

        var titles: [Manga] {
            let genres = Dictionary(included.filter { $0.type == "categories" }.map { ($0.id, $0.attributes.title ?? "") }) { a, _ in a }
            return data.compactMap { $0.manga(genres: genres) }
        }

        var description: String? {
            guard let text = data.first?.attributes.synopsis?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            // Kitsu keeps the "(Source: …)" note at the end.
            return text.replacingOccurrences(of: #"\s*\((Source|source):[^)]*\)\s*$"#, with: "", options: .regularExpression)
        }
    }

    private struct Resource: Decodable {
        struct Attributes: Decodable {
            struct Titles: Decodable {
                let en: String?
                let en_us: String?
            }
            struct Poster: Decodable { let large: String? }

            // Titles
            let canonicalTitle: String?
            let titles: Titles?
            let slug: String?
            let synopsis: String?
            let posterImage: Poster?
            let averageRating: String?
            let chapterCount: Int?
            let volumeCount: Int?
            let status: String?
            let subtype: String?
            let startDate: String?
            let ageRating: String?
            // Genres
            let title: String?
            // Links to other sites
            let externalSite: String?
            let externalId: String?
        }
        struct Relationships: Decodable {
            struct Link: Decodable {
                struct Item: Decodable { let id: String }
                let data: [Item]?
            }
            let categories: Link?
        }

        let id: String
        let type: String
        let attributes: Attributes
        let relationships: Relationships?

        func manga(genres: [String: String]) -> Manga? {
            guard type == "manga", attributes.ageRating != "R18",
                  let name = attributes.titles?.en ?? attributes.titles?.en_us ?? attributes.canonicalTitle else { return nil }
            return Manga(
                id: id, slug: attributes.slug, title: name,
                cover: attributes.posterImage?.large.flatMap(URL.init(string:)),
                genres: (relationships?.categories?.data ?? []).compactMap { genres[$0.id] }.filter { !$0.isEmpty },
                score: attributes.averageRating.flatMap(Double.init),
                chapters: attributes.chapterCount, volumes: attributes.volumeCount,
                status: attributes.status, subtype: attributes.subtype,
                year: attributes.startDate.flatMap { Int($0.prefix(4)) }
            )
        }
    }
}

/// AniList's public API, only to ask where a title is officially published. (Kitsu doesn't say.)
enum AniList {
    /// Nil when AniList can't be asked (it's sometimes switched off).
    static func readers(_ id: String) async throws -> [MangaDetails.Reader] {
        guard let number = Int(id) else { return [] }
        var request = URLRequest(url: URL(string: "https://graphql.anilist.co")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": "query { Media(id: \(number), type: MANGA) { externalLinks { url site type language } } }",
        ])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BooksError.failed("AniList is unavailable.") }
        let links = try JSONDecoder().decode(LinksEnvelope.self, from: data).data.Media.externalLinks ?? []
        return links.compactMap { link in
            // Readers are listed as "streaming" sites; the rest are publishers' and authors' pages.
            guard link.type == "STREAMING", let site = link.site, let url = link.url.flatMap(URL.init(string:)) else { return nil }
            return MangaDetails.Reader(site: site, url: url, language: link.language)
        }
    }

    private struct LinksEnvelope: Decodable {
        struct Data: Decodable {
            struct Media: Decodable {
                struct Link: Decodable {
                    let url: String?
                    let site: String?
                    let type: String?
                    let language: String?
                }
                let externalLinks: [Link]?
            }
            let Media: Media
        }
        let data: Data
    }
}
