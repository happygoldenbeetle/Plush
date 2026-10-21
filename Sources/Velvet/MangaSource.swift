import Foundation

/// Kitsu stays the catalog identity. These aliases and mappings are only for finding a source.
struct MangaSourceQuery: Sendable {
    let kitsuID: String
    let kitsuSlug: String?
    let titles: [String]
    let myAnimeListID: String?
    let year: Int?
}

struct MangaDexTitle: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let alternateTitles: [String]
    let kitsuID: String?
    let myAnimeListID: String?
    let year: Int?
    let originalLanguage: String?
    let contentRating: String?

    var url: URL { URL(string: "https://mangadex.org/title/\(id)")! }
}

struct MangaScanlationGroup: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var url: URL { URL(string: "https://mangadex.org/group/\(id)")! }
}

/// Releases are identified by UUID, not chapter number: different groups can translate the same chapter.
struct MangaChapter: Identifiable, Hashable, Sendable {
    let id: String
    let mangaID: String
    let title: String?
    let volume: String?
    let number: String?
    let language: String
    let pageCount: Int
    let publishedAt: Date?
    let groups: [MangaScanlationGroup]
    let externalURL: URL?

    var url: URL { URL(string: "https://mangadex.org/chapter/\(id)")! }
    var isExternal: Bool { externalURL != nil }
    var canReadPages: Bool { !isExternal && pageCount > 0 }
}

struct MangaChapterPage: Sendable {
    let chapters: [MangaChapter]
    /// Raw server counts. Filtered empty, future, or unavailable releases still advance the cursor.
    let offset: Int
    let limit: Int
    let total: Int
    let nextOffset: Int?
}

enum MangaPageQuality: String, Sendable {
    case original = "data"
    case dataSaver = "data-saver"
}

struct MangaPage: Identifiable, Hashable, Sendable {
    /// One based, in the exact order returned by MangaDex, never sorted by filename.
    let number: Int
    let chapterID: String
    let url: URL
    var id: String { "\(chapterID):\(number)" }
}

struct MangaChapterPages: Sendable {
    let chapterID: String
    let quality: MangaPageQuality
    let pages: [MangaPage]
    /// Resolve again after this time, or on an image HTTP 403/404. Do not persist signed image URLs.
    let expiresAt: Date
}

enum MangaSourceError: LocalizedError {
    case invalidRequest
    case ambiguous([MangaDexTitle])
    case externalChapter(URL)
    case unavailableChapter
    case rateLimited(Date)
    case service(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The manga source request is invalid."
        case .ambiguous: "Several MangaDex titles match. Choose the correct edition before reading."
        case .externalChapter: "This chapter is hosted by an external publisher."
        case .unavailableChapter: "This chapter has no readable pages on MangaDex."
        case .rateLimited: "MangaDex is receiving too many requests. Try again later."
        case .service(let status): "MangaDex didn't answer (\(status)). Try again later."
        case .invalidResponse: "MangaDex returned an incomplete response."
        }
    }
}
