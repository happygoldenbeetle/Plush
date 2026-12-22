import Foundation
#if canImport(os)
import os
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking // Windows
#endif

/// Netflix's public Top 10 for Pakistan (netflix.com/tudum/top10), as the desktop app shows it: the
/// week's ten most-watched films and series, matched to TMDB by name.
enum NetflixTop10 {
    static func movies() async throws -> [MediaItem] { try await list("films", type: .movie) }
    static func shows() async throws -> [MediaItem] { try await list("tv", type: .tv) }

    /// Each page is a few hundred kilobytes, so a matched list is saved on the phone and fetched
    /// again only once a day, not on every launch or refresh of Home.
    private static let lifetime: TimeInterval = 24 * 60 * 60
    private static let kept = OSAllocatedUnfairLock<[String: Saved]>(initialState: [:])

    private struct Saved: Codable, Sendable {
        let saved: Date
        let items: [MediaItem]
    }

    private static func file(_ page: String) -> URL {
        FeedStore.folder.appending(path: "Netflix-Pakistan-\(page).json")
    }

    /// The saved list, from memory or else from disk, if it's less than a day old.
    private static func fresh(_ page: String) -> [MediaItem]? {
        let saved = kept.withLock { $0[page] } ?? (try? Data(contentsOf: file(page))).flatMap { data in
            let saved = try? JSONDecoder().decode(Saved.self, from: data)
            if let saved { kept.withLock { $0[page] = saved } }
            return saved
        }
        // One with titles missing is tried again after an hour.
        guard let saved, Date.now.timeIntervalSince(saved.saved) < (saved.items.count < 10 ? 60 * 60 : lifetime) else { return nil }
        return saved.items
    }

    private static func save(_ items: [MediaItem], for page: String) {
        let saved = Saved(saved: .now, items: items)
        kept.withLock { $0[page] = saved }
        let url = file(page)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func list(_ page: String, type: MediaType) async throws -> [MediaItem] {
        if let items = fresh(page) { return items }
        let names = try await ranking(page)
        // Matched side by side, then put back in Netflix's order; a name TMDB doesn't know is left out.
        let found = await withTaskGroup(of: (Int, MediaItem?).self) { group in
            for (rank, name) in names.enumerated() {
                group.addTask { (rank, try? await match(name, type: type)) }
            }
            var found: [Int: MediaItem] = [:]
            for await (rank, item) in group { found[rank] = item }
            return found
        }
        var seen = Set<String>()
        let items = found.keys.sorted().compactMap { found[$0] }.filter { seen.insert($0.id).inserted }
        if !items.isEmpty { save(items, for: page) }
        return items
    }

    /// The ten names on the page, in rank order.
    private static func ranking(_ page: String) async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://www.netflix.com/tudum/top10/pakistan/\(page)")!)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let html = String(data: data, encoding: .utf8) else { throw TMDBError.badStatus(status) }
        // Each row of the table: <span class="rank">01</span><img …/><button>Name</button>
        let pattern = try NSRegularExpression(pattern: #"<span class="rank">(\d+)</span>[\s\S]*?<button>([^<]+)</button>"#)
        let rows = pattern.matches(in: html, range: NSRange(html.startIndex..., in: html)).prefix(10).compactMap { match -> (Int, String)? in
            guard let rank = Range(match.range(at: 1), in: html).flatMap({ Int(html[$0]) }),
                  let name = Range(match.range(at: 2), in: html).map({ decode(String(html[$0])) }) else { return nil }
            return (rank, name.trimmingCharacters(in: .whitespaces))
        }
        return rows.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// TMDB's title for a Netflix name: one called exactly that if there is one, else its best guess.
    private static func match(_ name: String, type: MediaType) async throws -> MediaItem? {
        // Netflix names a series' season ("Season 4", "Limited Series"); TMDB names the series.
        let query = type == .tv
            ? name.replacingOccurrences(of: #":\s*(Season|Part|Volume)\s+\d+$|:\s*Limited Series$"#, with: "",
                                        options: [.regularExpression, .caseInsensitive])
            : name
        func search(_ query: String) async throws -> [MediaItem] {
            try await TMDB.list(type == .movie ? "/search/movie" : "/search/tv",
                                ["query": query, "include_adult": "false"], type: type)
                .filter { $0.posterPath != nil }
        }
        var results = try await search(query)
        // Not known by that name: without its last word, which may be a season's ("Roadies Rebirth",
        // "Raat Abhi Baaki Hain 1").
        let words = query.split(separator: " ")
        if results.isEmpty, words.count > 1 { results = try await search(words.dropLast().joined(separator: " ")) }
        let wanted = simplified(query)
        return results.first { simplified($0.title) == wanted } ?? results.first
    }

    private static func simplified(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        // Numbered characters: &#x27; and &#8217;
        while let range = text.range(of: #"&#x?[0-9a-fA-F]+;"#, options: .regularExpression) {
            let code = text[range].dropFirst(2).dropLast()
            let value = code.hasPrefix("x") || code.hasPrefix("X") ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
            text.replaceSubrange(range, with: value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "")
        }
        return text
    }
}
