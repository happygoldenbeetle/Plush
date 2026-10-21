import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A manga, from Kitsu.
struct Manga: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let slug: String?
    let title: String
    /// The cover at card size.
    let cover: URL?
    /// The cover at full size, for the hero.
    let art: URL?
    /// A tiny cover, for the hero's glow while the rest loads.
    let thumb: URL?
    /// A wide banner, when there is one (the hold preview's picture).
    let banner: URL?
    let synopsis: String?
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

    var shareURL: URL {
        URL(string: "https://kitsu.app/manga/\(slug ?? id)")!
    }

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
    /// Pass this to MangaDex.shared.resolve when opening the reader. Metadata never waits on MangaDex.
    let sourceQuery: MangaSourceQuery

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
    /// A list page (`/manga?…` or `/trending/manga`), with each title's genres.
    static func list(_ path: String) async throws -> [Manga] {
        let joiner = path.contains("?") ? "&" : "?"
        let document = try await get(path + joiner + "include=categories&fields[categories]=title")
        return document.titles
    }

    static func search(_ text: String) async throws -> [Manga] {
        let query = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return try await list("/manga?filter[text]=\(query)&filter[subtype]=manga&page[limit]=20")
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
            let found = (try? await list("/manga?filter[categories]=\(slug)&filter[subtype]=manga&sort=-userCount&page[limit]=19")) ?? []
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
            page: full.shareURL,
            sourceQuery: document.sourceQuery(for: full)
        )
    }

    /// Reader entry points with only a catalog card can obtain the same source identity here.
    static func sourceQuery(_ manga: Manga) async throws -> MangaSourceQuery {
        let document = try await get("/manga/\(manga.id)?include=categories,mappings")
        return document.sourceQuery(for: document.titles.first ?? manga)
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
            let payload = try container.superDecoder(forKey: .data)
            if (try? payload.unkeyedContainer()) != nil {
                data = try [Resource](from: payload)
            } else {
                data = [try Resource(from: payload)]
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
            return Resource.trimSource(text)
        }

        func sourceQuery(for manga: Manga) -> MangaSourceQuery {
            let attributes = data.first?.attributes
            // Search English, canonical, then romanized/native aliases. Keep Kitsu IDs separate.
            let aliases = [manga.title, attributes?.canonicalTitle]
                .compactMap { $0 } + (attributes?.titles?.values ?? [:]).sorted { $0.key < $1.key }.map(\.value)
                + (attributes?.abbreviatedTitles ?? [])
            var seen: Set<String> = []
            let titles = aliases.filter { !$0.isEmpty && seen.insert($0).inserted }
            let mal = included.first { $0.type == "mappings" && $0.attributes.externalSite == "myanimelist/manga" }?.attributes.externalId
            return MangaSourceQuery(kitsuID: manga.id, kitsuSlug: manga.slug, titles: titles,
                                    myAnimeListID: mal, year: manga.year)
        }
    }

    private struct Resource: Decodable {
        struct Attributes: Decodable {
            struct Titles: Decodable {
                let values: [String: String]
                init(from decoder: any Decoder) throws {
                    // Kitsu explicitly returns null for untranslated titles.
                    values = try [String: String?](from: decoder).compactMapValues { $0 }
                }
                subscript(_ language: String) -> String? { values[language] }
            }
            struct Picture: Decodable {
                let tiny: String?
                let large: String?
                let original: String?
            }

            // Titles
            let canonicalTitle: String?
            let titles: Titles?
            let abbreviatedTitles: [String]?
            let slug: String?
            let synopsis: String?
            let posterImage: Picture?
            let coverImage: Picture?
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
                  let name = attributes.titles?["en"] ?? attributes.titles?["en_us"] ?? attributes.canonicalTitle else { return nil }
            let synopsis = attributes.synopsis.map { Self.trimSource($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return Manga(
                id: id, slug: attributes.slug, title: name,
                cover: attributes.posterImage?.large.flatMap(URL.init(string:)),
                art: (attributes.posterImage?.original ?? attributes.posterImage?.large).flatMap(URL.init(string:)),
                thumb: attributes.posterImage?.tiny.flatMap(URL.init(string:)),
                banner: attributes.coverImage?.large.flatMap(URL.init(string:)),
                synopsis: synopsis?.isEmpty == false ? synopsis : nil,
                genres: (relationships?.categories?.data ?? []).compactMap { genres[$0.id] }.filter { !$0.isEmpty },
                score: attributes.averageRating.flatMap(Double.init),
                chapters: attributes.chapterCount, volumes: attributes.volumeCount,
                status: attributes.status, subtype: attributes.subtype,
                year: attributes.startDate.flatMap { Int($0.prefix(4)) }
            )
        }

        /// Kitsu keeps a "(Source: …)" note at the end.
        static func trimSource(_ text: String) -> String {
            text.replacingOccurrences(of: #"\s*\((Source|source):[^)]*\)\s*$"#, with: "", options: .regularExpression)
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
