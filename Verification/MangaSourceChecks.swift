import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Kitsu uses the app's shared response cache. These standalone checks need no disk/global cache.
enum ResponseCache {
    static func data(for url: URL) -> Data? { nil }
    static func insert(_ data: Data, for url: URL) {}
}

@main struct MangaSourceChecks {
    static let mangaID = "11111111-1111-4111-8111-111111111111"
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw NSError(domain: "MangaSourceChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func query(_ title: String = "Fixture Manga", id: String = "42", mal: String? = "77") -> MangaSourceQuery {
        MangaSourceQuery(kitsuID: id, kitsuSlug: "fixture-manga", titles: [title], myAnimeListID: mal, year: 2020)
    }
    static func candidate(_ id: String = mangaID, title: String = "Fixture Manga", kitsu: String? = nil,
                          mal: String? = nil, year: Int? = 2020) -> MangaDexTitle {
        MangaDexTitle(id: id, title: title, alternateTitles: [], kitsuID: kitsu, myAnimeListID: mal,
                      year: year, originalLanguage: "ja", contentRating: "safe")
    }
    static func main() async throws {
        if CommandLine.arguments.contains("--live") { try await live(); return }
        guard let address = CommandLine.arguments.dropFirst().first, let url = URL(string: address) else { fatalError("Fixture URL required") }
        let client = MangaDex(baseURL: url)
        try require(try MangaDex.select([candidate(kitsu: "42", year: 1990)], for: query())?.id == mangaID,
                    "Kitsu mapping must win over a year mismatch")
        try require(try MangaDex.select([candidate(kitsu: "https://kitsu.io/manga/fixture-manga")], for: query()) != nil,
                    "Kitsu slug URLs must match")
        try require(try MangaDex.select([candidate(title: "Another name", mal: "77")], for: query()) != nil,
                    "MAL mappings must support translated names")
        try require(try MangaDex.select([candidate(kitsu: "999", mal: "77")], for: query()) == nil,
                    "Conflicting Kitsu mappings must not auto match")
        try require(try MangaDex.select([candidate(title: "Fixture Manga Sequel")], for: query()) == nil,
                    "Fuzzy search results must not silently select sequels")
        try require(try MangaDex.select([candidate(title: "Fixture Manga", year: 2021)], for: query()) == nil,
                    "Unmapped wrong year editions must not auto match")
        do {
            _ = try MangaDex.select([candidate(), candidate("22222222-2222-4222-8222-222222222222")], for: query())
            throw BooksError.failed("Ambiguous editions were silently selected")
        } catch MangaSourceError.ambiguous(let choices) { try require(choices.count == 2, "Missing edition choices") }

        let resolved = try await client.resolve(query())
        try require(resolved?.id == mangaID, "Cross reference resolution failed")
        // The fixture requires the secondary search page before the mapped result appears.
        let paginated = try await client.resolve(query("Paged Manga"))
        try require(paginated?.id == mangaID, "Title search was truncated at first page")
        let missing = try await client.resolve(query("Missing Manga"))
        try require(missing == nil, "No match should be nil")
        let first = try await client.chapters(mangaID: mangaID, limit: 3)
        try require(first.chapters.count == 1 && first.nextOffset == 3 && first.total == 10,
                    "Pagination must advance by raw count despite duplicate/wrong language filtering")
        try require(first.chapters[0].groups.first?.name == "Fixture Group", "Scanlation attribution was lost")
        let chapters = try await client.allChapters(mangaID: mangaID)
        try require(chapters.map(\.number) == ["1", "1.5", "2"], "All chapters must preserve decimal order and filter unreadable releases")
        let externalFeed = try await client.allChapters(mangaID: mangaID, includeExternal: true)
        let external = externalFeed.first { $0.isExternal }!
        do {
            _ = try await client.pages(for: external)
            throw BooksError.failed("External publisher chapters must not use at home")
        } catch MangaSourceError.externalChapter(let link) {
            try require(link.host == "publisher.example", "External publisher URL lost")
        }
        let delivery = try await client.pages(for: chapters[0])
        try require(delivery.quality == .dataSaver && delivery.pages.count == 2, "Data Saver manifest failed")
        try require(delivery.pages.map(\.number) == [1, 2], "Page indices must be one based")
        try require(delivery.pages[0].url.path == "/signed-token/data-saver/hash/10.jpg", "CDN token prefix or API page order lost")
        try require(delivery.pages[1].url.lastPathComponent == "2.jpg", "Filenames must never be sorted")
        let cached = try await client.pages(for: chapters[0])
        try require(cached.expiresAt == delivery.expiresAt, "Cached signed URLs must not extend expiration")
        let refreshed = try await client.pages(for: chapters[0], refresh: true)
        try require(refreshed.pages[0].url.path.contains("new-token"), "Refresh must bypass expired delivery cache")
        let original = try await client.pages(for: chapters[0], quality: .original)
        try require(original.pages[0].url.path.contains("/data/"), "Original quality route failed")
        let fallback = try await client.pages(for: chapters[1])
        try require(fallback.quality == .original, "Missing Data Saver manifest must fall back to originals")
        do {
            _ = try await client.chapters(mangaID: "bad/id")
            throw BooksError.failed("Invalid UUID was accepted")
        } catch MangaSourceError.invalidRequest {}
        do {
            _ = try await client.resolve(query("Broken Manga"))
            throw BooksError.failed("Service errors must not become missing titles")
        } catch MangaSourceError.service(503) {}
        do {
            _ = try await client.resolve(query("Rate Manga"))
            throw BooksError.failed("Rate limit was ignored")
        } catch MangaSourceError.rateLimited(let until) {
            try require(until > .now, "Rate limit deadline missing")
        }
        do {
            _ = try await client.chapters(mangaID: mangaID, refresh: true)
            throw BooksError.failed("Rate limit cooldown was ignored")
        } catch MangaSourceError.rateLimited {}
        print("PASS: identity matching, search pagination, feed pagination, language/availability filters, attribution, external links, signed URLs, quality, cache refresh, errors and cooldown")
    }

    static func live() async throws {
        // Public title with hosted English chapters. No chapter image is downloaded in bulk.
        let matches = try await Kitsu.search("Yotsuba")
        guard let manga = matches.first(where: { $0.title.lowercased().contains("yotsuba") }) else { throw BooksError.failed("Live Kitsu title missing") }
        let identity = try await Kitsu.sourceQuery(manga)
        guard let title = try await MangaDex.shared.resolve(identity) else { throw BooksError.failed("Live MangaDex mapping missing") }
        let feed = try await MangaDex.shared.chapters(mangaID: title.id, limit: 5)
        guard let chapter = feed.chapters.first else { throw BooksError.failed("No hosted English chapter in live probe") }
        let pages = try await MangaDex.shared.pages(for: chapter)
        guard let page = pages.pages.first else { throw BooksError.failed("Live page manifest empty") }
        var request = URLRequest(url: page.url, timeoutInterval: 30)
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        try require((response as? HTTPURLResponse)?.statusCode == 200, "Live image URL did not resolve")
        print("PASS LIVE: Kitsu \(manga.id) -> MangaDex \(title.id), English chapter \(chapter.number ?? "oneshot"), \(pages.pages.count) page URLs, first image HEAD 200")
    }
}
