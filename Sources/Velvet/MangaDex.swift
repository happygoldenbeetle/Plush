import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Public, read only MangaDex API. No account, secret, HTML scraping, or reader UI.
actor MangaDex {
    static let shared = MangaDex()
    private let session: URLSession
    private let baseURL: URL
    private var nextRequestAt = Date.distantPast
    private var blockedUntil = Date.distantPast
    private var cache: [URL: (expires: Date, data: Data)] = [:]

    init(session: URLSession = .shared, baseURL: URL = URL(string: "https://api.mangadex.org")!) {
        self.session = session
        self.baseURL = baseURL
    }

    /// Prefer Kitsu/MAL cross references. Title fallback requires a unique exact alias match.
    /// Nil means no match; ambiguity and service failures remain separate, retryable states.
    func resolve(_ query: MangaSourceQuery) async throws -> MangaDexTitle? {
        var titles: [String] = []
        for title in query.titles where !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !titles.contains(where: { Self.normalized($0) == Self.normalized(title) }) { titles.append(title) }
        }
        var candidates: [String: MangaDexTitle] = [:]
        for title in titles.prefix(4) {
            // Search is bounded and paginated. MangaDex has no reverse Kitsu link filter.
            var offset = 0
            repeat {
                let result: Collection<TitleResource> = try await get("/manga", query: [
                    .init(name: "title", value: title), .init(name: "limit", value: "100"),
                    .init(name: "offset", value: String(offset)), .init(name: "order[relevance]", value: "desc"),
                ] + Self.ratings, lifetime: 15 * 60)
                for resource in result.data {
                    if let candidate = resource.title { candidates[candidate.id] = candidate }
                }
                let mapped = Self.mapped(Array(candidates.values), to: query)
                if mapped.count == 1 { return mapped[0] }
                if mapped.count > 1 { throw MangaSourceError.ambiguous(mapped) }
                offset += result.data.count
                if result.data.isEmpty || offset >= result.total { break }
            } while offset < 300
        }
        return try Self.select(Array(candidates.values), for: query)
    }

    /// One page at a time, oldest chapter first, with every scanlation release preserved.
    /// External publisher links are opt in and never treated as image chapters.
    func chapters(mangaID: String, language: String = "en", offset: Int = 0,
                  limit: Int = 100, includeExternal: Bool = false,
                  refresh: Bool = false) async throws -> MangaChapterPage {
        guard UUID(uuidString: mangaID) != nil, offset >= 0, (1...500).contains(limit),
              !language.isEmpty else { throw MangaSourceError.invalidRequest }
        let result: Collection<ChapterResource> = try await get("/manga/\(mangaID)/feed", query: [
            .init(name: "translatedLanguage[]", value: language),
            .init(name: "limit", value: String(limit)), .init(name: "offset", value: String(offset)),
            .init(name: "order[volume]", value: "asc"), .init(name: "order[chapter]", value: "asc"),
            .init(name: "order[publishAt]", value: "asc"),
            .init(name: "includes[]", value: "scanlation_group"),
            .init(name: "includeEmptyPages", value: includeExternal ? "1" : "0"),
            .init(name: "includeExternalUrl", value: includeExternal ? "1" : "0"),
            .init(name: "includeFuturePublishAt", value: "0"),
            .init(name: "includeFutureUpdates", value: "0"),
            .init(name: "includeUnavailable", value: "0"),
        ] + Self.ratings, lifetime: refresh ? 0 : 60)
        var seen: Set<String> = []
        let chapters = result.data.compactMap { $0.chapter(mangaID: mangaID, language: language, includeExternal: includeExternal) }
            .filter { seen.insert($0.id).inserted }
        let next = result.offset + result.data.count
        return MangaChapterPage(chapters: chapters, offset: result.offset, limit: result.limit,
                                total: result.total, nextOffset: !result.data.isEmpty && next < result.total ? next : nil)
    }

    /// Fetch ALL feed pages explicitly. An error never returns a silently truncated chapter list.
    func allChapters(mangaID: String, language: String = "en", includeExternal: Bool = false) async throws -> [MangaChapter] {
        var chapters: [MangaChapter] = []
        var seen: Set<String> = []
        var offset = 0
        repeat {
            try Task.checkCancellation()
            let page = try await self.chapters(mangaID: mangaID, language: language, offset: offset,
                                               limit: 500, includeExternal: includeExternal)
            chapters += page.chapters.filter { seen.insert($0.id).inserted }
            guard let next = page.nextOffset, next > offset else { return chapters }
            offset = next
        } while true
    }

    /// Resolve the signed delivery URLs only when opening a chapter. Data Saver fits mobile connections.
    /// `refresh: true` bypasses cache after an expired/failed image URL.
    func pages(for chapter: MangaChapter, quality: MangaPageQuality = .dataSaver,
               refresh: Bool = false) async throws -> MangaChapterPages {
        if let external = chapter.externalURL { throw MangaSourceError.externalChapter(external) }
        guard chapter.canReadPages else { throw MangaSourceError.unavailableChapter }
        guard UUID(uuidString: chapter.id) != nil else { throw MangaSourceError.invalidRequest }
        // Keep the original response timestamp: cache hits must not extend signed URL validity.
        let deliveryURL = try url("/at-home/server/\(chapter.id)", query: [.init(name: "forcePort443", value: "true")])
        let response: Delivery = try await get("/at-home/server/\(chapter.id)", query: [
            .init(name: "forcePort443", value: "true"),
        ], lifetime: refresh ? 0 : 10 * 60)
        guard let base = URL(string: response.baseUrl), base.scheme == "https", base.host != nil,
              !response.chapter.hash.isEmpty else { throw MangaSourceError.invalidResponse }
        let saver = quality == .dataSaver && !response.chapter.dataSaver.isEmpty
        let actual: MangaPageQuality = saver ? .dataSaver : .original
        let names = saver ? response.chapter.dataSaver : response.chapter.data
        guard !names.isEmpty else { throw MangaSourceError.unavailableChapter }
        let root = base.appendingPathComponent(actual.rawValue).appendingPathComponent(response.chapter.hash)
        let pages = names.enumerated().map { MangaPage(number: $0.offset + 1, chapterID: chapter.id,
                                                       url: root.appendingPathComponent($0.element)) }
        return MangaChapterPages(chapterID: chapter.id, quality: actual, pages: pages,
                                 expiresAt: cache[deliveryURL]?.expires ?? .now)
    }

    // MARK: Identity matching

    private static func mapped(_ candidates: [MangaDexTitle], to query: MangaSourceQuery) -> [MangaDexTitle] {
        let kitsu = candidates.filter { candidate in
            guard let value = candidate.kitsuID else { return false }
            return linkID(value) == query.kitsuID || (query.kitsuSlug != nil && linkID(value) == query.kitsuSlug)
        }
        if !kitsu.isEmpty { return kitsu.sorted { $0.id < $1.id } }
        guard let mal = query.myAnimeListID else { return [] }
        return candidates.filter {
            $0.myAnimeListID.map(linkID) == mal && !conflictingKitsu($0, query: query)
        }.sorted { $0.id < $1.id }
    }

    static func select(_ candidates: [MangaDexTitle], for query: MangaSourceQuery) throws -> MangaDexTitle? {
        let mapped = mapped(candidates, to: query)
        if mapped.count == 1 { return mapped[0] }
        if mapped.count > 1 { throw MangaSourceError.ambiguous(mapped) }
        let names = Set(query.titles.map(normalized).filter { !$0.isEmpty })
        let exact = candidates.filter { candidate in
            guard !conflictingKitsu(candidate, query: query),
                  !(candidate.myAnimeListID != nil && query.myAnimeListID != nil &&
                    candidate.myAnimeListID.map(linkID) != query.myAnimeListID),
                  !(candidate.year != nil && query.year != nil && candidate.year != query.year) else { return false }
            return ([candidate.title] + candidate.alternateTitles).contains { names.contains(normalized($0)) }
        }.sorted { $0.id < $1.id }
        if exact.count > 1 { throw MangaSourceError.ambiguous(exact) }
        return exact.first
    }

    private static func conflictingKitsu(_ candidate: MangaDexTitle, query: MangaSourceQuery) -> Bool {
        guard let value = candidate.kitsuID.map(linkID) else { return false }
        return value != query.kitsuID && value != query.kitsuSlug
    }

    private static func linkID(_ value: String) -> String {
        if let url = URL(string: value), url.host != nil { return url.lastPathComponent }
        return value
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    // MARK: Transport

    private static var ratings: [URLQueryItem] {
        ["safe", "suggestive"].map { .init(name: "contentRating[]", value: $0) }
    }

    private func url(_ path: String, query: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw MangaSourceError.invalidRequest }
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw MangaSourceError.invalidRequest }
        return url
    }

    private func get<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem], lifetime: TimeInterval) async throws -> T {
        let url = try url(path, query: query)
        if lifetime > 0, let hit = cache[url], hit.expires > .now {
            return try JSONDecoder().decode(T.self, from: hit.data)
        }
        guard blockedUntil <= .now else { throw MangaSourceError.rateLimited(blockedUntil) }
        // Reserve before awaiting: actor reentrancy cannot burst concurrent reader requests.
        let start = max(nextRequestAt, .now)
        nextRequestAt = start.addingTimeInterval(0.3)
        let delay = start.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        try Task.checkCancellation()
        guard blockedUntil <= .now else { throw MangaSourceError.rateLimited(blockedUntil) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Velvet/1.0 (iOS; MangaDex reader)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MangaSourceError.invalidResponse }
        if http.statusCode == 429 {
            let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Retry-After").flatMap(Double.init)
            blockedUntil = max(Date.now.addingTimeInterval(max(1, seconds)), reset.map(Date.init(timeIntervalSince1970:)) ?? .distantPast)
            throw MangaSourceError.rateLimited(blockedUntil)
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 404 && path.hasPrefix("/at-home/") { throw MangaSourceError.unavailableChapter }
            throw MangaSourceError.service(http.statusCode)
        }
        let decoded = try JSONDecoder().decode(T.self, from: data)
        if let envelope = try? JSONDecoder().decode(ResultEnvelope.self, from: data), envelope.result != "ok" {
            throw MangaSourceError.invalidResponse
        }
        if cache.count >= 200, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key { cache[oldest] = nil }
        // Refresh bypasses lookup, then replaces the cached entry with a normal lifetime.
        let ttl: TimeInterval = path.hasPrefix("/at-home/") ? 10 * 60 : (lifetime > 0 ? lifetime : 60)
        cache[url] = (.now.addingTimeInterval(ttl), data)
        return decoded
    }

    private struct ResultEnvelope: Decodable { let result: String }
    private struct Collection<T: Decodable & Sendable>: Decodable, Sendable {
        let data: [T]
        let limit: Int
        let offset: Int
        let total: Int
    }

    private struct TitleResource: Decodable, Sendable {
        struct Attributes: Decodable, Sendable {
            let title: [String: String]
            let altTitles: [[String: String]]?
            let links: [String: String]?
            let year: Int?
            let originalLanguage: String?
            let contentRating: String?
        }
        let id: String
        let attributes: Attributes
        var title: MangaDexTitle? {
            guard UUID(uuidString: id) != nil,
                  attributes.contentRating.map({ ["safe", "suggestive"].contains($0) }) ?? true,
                  let title = attributes.title["en"] ?? attributes.title["ja-ro"] ?? attributes.title.sorted(by: { $0.key < $1.key }).first?.value else { return nil }
            return MangaDexTitle(id: id, title: title,
                                 alternateTitles: Array(attributes.title.values) + (attributes.altTitles ?? []).flatMap { $0.values },
                                 kitsuID: attributes.links?["kt"], myAnimeListID: attributes.links?["mal"],
                                 year: attributes.year, originalLanguage: attributes.originalLanguage, contentRating: attributes.contentRating)
        }
    }

    private struct ChapterResource: Decodable, Sendable {
        struct Attributes: Decodable, Sendable {
            let title: String?
            let volume: String?
            let chapter: String?
            let translatedLanguage: String
            let pages: Int
            let publishAt: String?
            let readableAt: String?
            let externalUrl: String?
            let isUnavailable: Bool?
        }
        struct Relationship: Decodable, Sendable {
            struct Attributes: Decodable, Sendable { let name: String? }
            let id: String
            let type: String
            let attributes: Attributes?
        }
        let id: String
        let attributes: Attributes
        let relationships: [Relationship]

        func chapter(mangaID: String, language: String, includeExternal: Bool) -> MangaChapter? {
            let a = attributes
            guard UUID(uuidString: id) != nil, a.translatedLanguage == language, a.isUnavailable != true,
                  !relationships.contains(where: { $0.type == "manga" && $0.id != mangaID }) else { return nil }
            let date = MangaDex.date(a.publishAt)
            if let date, date > .now { return nil }
            if let readable = MangaDex.date(a.readableAt), readable > .now { return nil }
            let external = a.externalUrl.flatMap(URL.init(string:)).flatMap { url in
                ["https", "http"].contains(url.scheme) && url.host != nil ? url : nil
            }
            if let raw = a.externalUrl, !raw.isEmpty, external == nil { return nil }
            guard external != nil ? includeExternal : a.pages > 0 else { return nil }
            let groups = relationships.filter { $0.type == "scanlation_group" }.map {
                MangaScanlationGroup(id: $0.id, name: $0.attributes?.name ?? "Unknown group")
            }
            return MangaChapter(id: id, mangaID: mangaID, title: a.title, volume: a.volume, number: a.chapter,
                                language: a.translatedLanguage, pageCount: a.pages, publishedAt: date,
                                groups: groups, externalURL: external)
        }
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }

    private struct Delivery: Decodable, Sendable {
        struct Chapter: Decodable, Sendable {
            let hash: String
            let data: [String]
            let dataSaver: [String]
        }
        let baseUrl: String
        let chapter: Chapter
    }
}
