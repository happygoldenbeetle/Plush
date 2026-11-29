import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // Linux, for Verification/AssistantChecks.swift
#endif

/// The list assistant: asked in plain words ("catch me up on the MCU before Doomsday, I last watched
/// Guardians 3, put them in a folder called MCU"), it works out the titles with a model on
/// OpenRouter, reading Wikipedia for anything recent, then finds each one on TMDB and puts them in
/// release order. Nothing is saved until the proposal is confirmed.
///
/// Two plain JSON replies, with no tool calling, so it works with free and small models: the first
/// names the Wikipedia pages to read, the second lists the titles. The app does the lookups,
/// matching and sorting itself, so a model can't invent ids or get the order wrong.
enum Assistant {
    static let modelKey = "PlushAssistantModel"
    static let apiKeyName = "openrouter-key"
    /// OpenRouter's free router: picks a free model that can answer, at no cost.
    static let defaultModel = "openrouter/free"

    static var model: String {
        let saved = (UserDefaults.standard.string(forKey: modelKey) ?? "").trimmingCharacters(in: .whitespaces)
        return saved.isEmpty ? defaultModel : saved
    }

    static var apiKey: String? {
        Keychain.get(apiKeyName).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func setAPIKey(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        Keychain.set(trimmed?.isEmpty == false ? trimmed : nil, for: apiKeyName)
    }

    // MARK: Running a request

    /// An earlier message in the conversation, so follow-ups ("and the X-Men ones too") make sense.
    struct Message: Sendable {
        enum Role: String, Sendable { case user, assistant }
        let role: Role
        let text: String
    }

    enum Outcome: Sendable {
        /// Just talk: a greeting, a question, anything that isn't adding titles.
        case reply(String)
        case proposal(Proposal)
    }

    /// The whole request: whether it's chat or titles, then Wikipedia pages, the titles, and each
    /// title on TMDB, in order. `status` gets one short line for each stage, written by the model
    /// for this request where it can.
    static func run(_ request: String, history: [Message] = [],
                    status: @MainActor @Sendable (String) -> Void) async throws -> Outcome {
        guard let key = apiKey else { throw Failure.noKey }
        let model = model
        let started = Date()
        let emojiAllowed = request.localizedCaseInsensitiveContains("emoji")
        let history = Array(history.suffix(8))

        // Chat, or titles (and what to read). An unreadable reply is treated as a titles request
        // with nothing to read: the model still knows a lot.
        var plan = Plan.fallback
        do {
            plan = try await ask(planPrompt, request, history: history, key: key, model: model)
        } catch let failure as Failure where failure.stopsTheRequest {
            throw failure
        } catch {
            await RemoteLog.warning("Assistant", "Plan skipped", details: "\(error)")
        }
        if plan.isChat {
            await RemoteLog.info("Assistant", "Chat reply", details: "model \(model), \(Int(Date().timeIntervalSince(started)))s")
            return .reply(clean(plan.reply ?? "Hi! Tell me what you'd like to add to your Library.", emojiAllowed: emojiAllowed))
        }

        var references: [Wikipedia.Page] = []
        let pages = Array(plan.wikipedia.prefix(3))
        if !pages.isEmpty {
            await status(plan.reading.map { clean($0, emojiAllowed: false) } ?? "Reading up on it…")
            references = await Wikipedia.pages(for: pages)
        }

        await status(plan.picking.map { clean($0, emojiAllowed: false) } ?? "Picking the titles…")
        var prompt = request
        if !references.isEmpty {
            prompt += "\n\nReference pages from Wikipedia:\n"
                + references.map { "=== \($0.title) ===\n\($0.text)" }.joined(separator: "\n\n")
        }
        let pick: Pick = try await ask(pickPrompt, prompt, history: history, key: key, model: model)
        // Nothing to add: whatever the model said is the answer.
        guard !pick.titles.isEmpty else {
            return .reply(clean(pick.message ?? "I couldn't find any titles for that.", emojiAllowed: emojiAllowed))
        }

        await status("Finding them on TMDB…")
        var proposal = await match(pick)
        proposal.message = clean(proposal.message, emojiAllowed: emojiAllowed)
        await RemoteLog.info(
            "Assistant", "Proposal ready",
            details: "model \(model), \(Int(Date().timeIntervalSince(started)))s, pages \(references.map(\.title)), "
                + "\(pick.titles.count) asked, \(proposal.entries.count) matched, missing \(proposal.missing)"
        )
        return .proposal(proposal)
    }

    /// Trimmed, and without emoji unless they were asked for (small models add them regardless).
    static func clean(_ text: String, emojiAllowed: Bool) -> String {
        var text = text
        if !emojiAllowed {
            text = String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
                let p = scalar.properties
                // Pictographs, and the joiners and selectors that build them; digits and # stay.
                if p.isEmojiPresentation || (p.isEmoji && scalar.value > 0x2100) { return false }
                return scalar.value != 0x200D && scalar.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains(scalar.value)
            }))
            text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Each title on TMDB (in parallel), with the date that orders it: a show's season counts from
    /// when that season aired, so Loki season 2 sits in 2023, not 2021.
    private static func match(_ pick: Pick) async -> Proposal {
        let found = await withTaskGroup(of: (Int, Proposal.Entry?).self) { group in
            for (index, wanted) in pick.titles.enumerated() {
                group.addTask { (index, await entry(for: wanted)) }
            }
            var found: [Int: Proposal.Entry?] = [:]
            for await (index, entry) in group { found[index] = entry }
            return found
        }
        var entries: [Proposal.Entry] = []
        var missing: [String] = []
        var seen = Set<String>()
        for (index, wanted) in pick.titles.enumerated() {
            guard let entry = found[index] ?? nil else {
                missing.append(wanted.label)
                continue
            }
            // The same show twice (two seasons): it's one title on the list, at its first spot.
            if seen.insert(entry.item.id).inserted { entries.append(entry) }
        }
        if pick.order != "as_listed" {
            // Undated (unannounced) titles go last; ties keep the model's order.
            entries = entries.enumerated().sorted { a, b in
                switch (a.element.date, b.element.date) {
                case let (x?, y?) where x != y: x < y
                case (_?, nil): true
                case (nil, _?): false
                default: a.offset < b.offset
                }
            }.map(\.element)
        }
        let folder = pick.folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Proposal(
            folder: folder?.isEmpty == false ? folder : nil,
            message: pick.message ?? "",
            entries: entries,
            missing: missing
        )
    }

    private static func entry(for wanted: Wanted) async -> Proposal.Entry? {
        guard let item = await TitleMatch.find(wanted) else { return nil }
        var date = item.releaseDate
        if item.mediaType == .tv, let season = wanted.season, season > 0,
           let episodes = try? await TMDB.season(showID: item.tmdbID, number: season) {
            date = episodes.compactMap(\.airDate).filter { !$0.isEmpty }.min() ?? date
        }
        return Proposal.Entry(item: item, season: item.mediaType == .tv ? wanted.season : nil, date: date)
    }

    // MARK: Prompts

    private static var today: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        return format.string(from: .now)
    }

    private static var planPrompt: String {
        """
        You are Plushie, the assistant in Plush, a movie and TV app. You chat about films and shows, \
        and you add titles to the user's watchlist (My List), in a named folder when they ask. \
        Today is \(today).
        Your name is Plushie, and you always call yourself Plushie. If they ask who or what you are, \
        which model or AI you are, or who made you, start with "I'm Plushie" and say you're Plush's \
        built-in assistant for finding and saving films and shows. Don't name an underlying model \
        or company.
        Decide what their latest message wants:
        - "chat": a greeting, a question, thanks, or anything that isn't asking to add titles. Put your \
        answer in "reply": friendly, short, plain text. If they ask what you can do, say you can add \
        single titles or whole franchises in release order, into a folder if they like.
        - "titles": they want titles added to their Library (or the earlier list changed). Then:
          "wikipedia": up to 3 English Wikipedia pages to read so the list is accurate and up to date \
        (recent and upcoming releases especially), or [] when they name specific well-known titles.
          "reading" and "picking": two status lines shown while you work, first while reading those \
        pages, then while choosing the titles. Each under 45 characters, plain words about this \
        request (for example "Checking the latest MCU films and shows" and "Lining up everything after \
        Guardians 3"). No "Wikipedia", no quotes, no trailing period.
        Never use emoji unless the user asks for them.
        Reply with JSON only:
        {"intent": "chat" or "titles", "reply": "...", "wikipedia": ["..."], "reading": "...", "picking": "..."}
        """
    }

    private static var pickPrompt: String {
        """
        You are Plushie, the assistant in Plush, helping someone fill their movie and TV watchlist. \
        Today is \(today).
        Using the reference pages (when given) and what you know, work out exactly which titles the \
        request asks for. Rules:
        - Include films and TV series when the request asks for them, or when they belong to what is \
        asked (for example a franchise's series when catching up on "movies or series").
        - When they say what they last watched, include only what came out after it, in release order, \
        and stop at the title they are catching up to. Leave that target title out unless they ask for it.
        - For a franchise or series, list every entry: all the main films plus spin-offs that are \
        part of it (for Fast & Furious, also Hobbs & Shaw and the latest films). Don't stop early.
        - Only titles already released or with a confirmed release date; no rumours.
        - Use each title's official English name. "year" is the year the film or show FIRST came out \
        (for a show, its first season), so it can be found on TMDB.
        - For a show where only a later season is needed, set "season" to that season's number; \
        otherwise leave "season" out.
        - "folder": the name they gave for a folder. If they want a folder but didn't name it, \
        name it yourself after the franchise or topic, short (for example "Fast & Furious"). \
        null only when they didn't ask for a folder.
        - "message" describes what you found. Nothing is added until they confirm, so never say \
        you added anything (say "Here are the 11 Fast & Furious films in release order", not \
        "I added them").
        - "order" is "release" unless they asked for another order; then "as_listed", in that order.
        - When the request doesn't actually ask for titles, return an empty "titles" list and answer \
        them in "message".
        - Never use emoji unless the user asks for them.
        Reply with JSON only:
        {"folder": "MCU" or null, "order": "release", "titles": [{"title": "...", "year": 2021, "type": "movie" or "tv", "season": 2}], \
        "message": "one short sentence to the user about what you found"}
        """
    }

    // MARK: OpenRouter

    private static func ask<T: Decodable>(_ system: String, _ user: String, history: [Message],
                                          key: String, model: String) async throws -> T {
        var lastError: Error = Failure.badReply
        // One retry: the free router often lands on another model the second time.
        for attempt in 0..<2 {
            do {
                let content = try await chat(system, user, history: history, key: key, model: model)
                return try decodeJSON(T.self, from: content)
            } catch let failure as Failure where failure.stopsTheRequest {
                throw failure
            } catch {
                lastError = error
                await RemoteLog.warning("Assistant", "Model reply failed (attempt \(attempt + 1))", details: "\(error)")
                if attempt == 0 { try await Task.sleep(for: .seconds(2)) }
            }
        }
        throw lastError
    }

    private static func chat(_ system: String, _ user: String, history: [Message],
                             key: String, model: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        request.httpMethod = "POST"
        // Free models can take minutes on a long prompt.
        request.timeoutInterval = 300
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Plush", forHTTPHeaderField: "X-Title")
        let body: [String: Any] = [
            "model": model,
            "temperature": 0.2,
            "response_format": ["type": "json_object"],
            "messages": [["role": "system", "content": system]]
                + history.map { ["role": $0.role.rawValue, "content": $0.text] }
                + [["role": "user", "content": user]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        struct Reply: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message }
            struct Problem: Decodable { let message: String? }
            let choices: [Choice]?
            let error: Problem?
            let model: String?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        let problem = reply?.error?.message
        switch status {
        case 200: break
        case 401: throw Failure.badKey
        case 402: throw Failure.noCredit
        case 429: throw Failure.busy
        default: throw Failure.service(status, problem)
        }
        if let problem { throw Failure.service(status, problem) }
        guard let content = reply?.choices?.first?.message.content, !content.isEmpty else { throw Failure.badReply }
        await RemoteLog.info("Assistant", "Answered by \(reply?.model ?? model)")
        return content
    }

    /// The JSON object in a reply, past any thinking or ```json fences around it.
    static func decodeJSON<T: Decodable>(_ type: T.Type, from content: String) throws -> T {
        var text = content
        while let start = text.range(of: "<think>"), let end = text.range(of: "</think>", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else {
            throw Failure.badReply
        }
        return try JSONDecoder().decode(T.self, from: Data(text[open...close].utf8))
    }

    // MARK: Replies

    struct Plan: Decodable {
        var isChat = false
        var reply: String?
        var wikipedia: [String] = []
        var reading: String?
        var picking: String?

        /// A titles request with nothing to read, for when the plan can't be read.
        static let fallback = Plan()
        private init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String? {
                (try? container.decode(String.self, forKey: key))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 }
            }
            isChat = text(.intent)?.lowercased() == "chat"
            reply = text(.reply)
            wikipedia = ((try? container.decode([String].self, forKey: .wikipedia)) ?? [])
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // One short line each; a model that rambles is cut, not wrapped.
            reading = text(.reading).map(Self.statusLine)
            picking = text(.picking).map(Self.statusLine)
        }

        private static func statusLine(_ line: String) -> String {
            let line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'. …"))
            return (line.count > 60 ? String(line.prefix(57)) : line) + "…"
        }
        enum CodingKeys: CodingKey { case intent, reply, wikipedia, reading, picking }
    }

    struct Pick: Decodable {
        let folder: String?
        let order: String?
        let titles: [Wanted]
        let message: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            folder = try? container.decode(String.self, forKey: .folder)
            order = try? container.decode(String.self, forKey: .order)
            message = try? container.decode(String.self, forKey: .message)
            // One odd entry shouldn't sink the rest.
            titles = ((try? container.decode([Lenient<Wanted>].self, forKey: .titles)) ?? []).compactMap(\.value)
        }
        enum CodingKeys: CodingKey { case folder, order, titles, message }
    }

    /// One title the model asked for. Small models write numbers as strings now and then.
    struct Wanted: Decodable, Sendable {
        let title: String
        let year: Int?
        let type: MediaType?
        let season: Int?

        var label: String { year.map { "\(title) (\($0))" } ?? title }

        init(title: String, year: Int?, type: MediaType?, season: Int?) {
            self.title = title
            self.year = year
            self.type = type
            self.season = season
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = try container.decode(String.self, forKey: .title).trimmingCharacters(in: .whitespaces)
            year = Self.number(container, .year)
            season = Self.number(container, .season)
            let kind = (try? container.decode(String.self, forKey: .type))?.lowercased() ?? ""
            type = kind.contains("tv") || kind.contains("series") || kind.contains("show") ? .tv
                : kind.contains("movie") || kind.contains("film") ? .movie : nil
        }

        private static func number(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int? {
            if let value = try? container.decode(Int.self, forKey: key) { return value }
            if let value = try? container.decode(Double.self, forKey: key) { return Int(value) }
            if let text = try? container.decode(String.self, forKey: key) { return Int(text.prefix(4)) }
            return nil
        }
        enum CodingKeys: CodingKey { case title, year, type, season }
    }

    private struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    enum Failure: LocalizedError {
        case noKey, badKey, noCredit, busy, badReply
        case service(Int, String?)

        /// Problems a retry or a skipped step won't fix.
        var stopsTheRequest: Bool {
            switch self {
            case .noKey, .badKey, .noCredit, .busy: true
            default: false
            }
        }

        var errorDescription: String? {
            switch self {
            case .noKey: "Add your OpenRouter API key first."
            case .badKey: "OpenRouter didn't accept the API key. Check it in Settings › Plushie."
            case .noCredit: "This model needs OpenRouter credit. Pick a free model in Settings › Plushie."
            case .busy: "The model is busy or today's free limit is used up. Try again in a minute, or pick another model in Settings › Plushie."
            case .badReply: "The model's answer couldn't be read. Try again, or pick another model in Settings › Plushie."
            case .service(let status, let message): "OpenRouter: \(message ?? "error \(status)")"
            }
        }
    }
}

/// What the assistant would add, waiting for a yes.
struct Proposal: Sendable {
    struct Entry: Identifiable, Sendable {
        let item: MediaItem
        /// The season to watch, for a show that's only needed from a later season.
        let season: Int?
        /// When it came out (that season, for a show); orders the list. "yyyy-MM-dd".
        let date: String?

        var id: String { item.id }

        /// Not out yet (or no date at all), so it starts unticked.
        var isUpcoming: Bool {
            guard let date, date.count >= 10 else { return true }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyy-MM-dd"
            return format.date(from: String(date.prefix(10))).map { $0 > .now } ?? true
        }
    }

    var folder: String?
    var message: String
    var entries: [Entry]
    /// Titles the model named that TMDB doesn't have (or not under that name).
    var missing: [String]
}

// MARK: - Finding a title on TMDB

enum TitleMatch {
    /// The TMDB title the model meant: the right type and year first, then the same name in any
    /// year, then whatever a plain search puts first.
    static func find(_ wanted: Assistant.Wanted) async -> MediaItem? {
        let query = wanted.title
        var searches: [(String, [String: String], MediaType?)] = []
        switch wanted.type {
        case .movie?:
            if let year = wanted.year { searches.append(("/search/movie", ["primary_release_year": "\(year)"], .movie)) }
            searches.append(("/search/movie", [:], .movie))
        case .tv?:
            // For a later season, models often give that season's year rather than the show's.
            if let year = wanted.year, wanted.season ?? 1 <= 1 {
                searches.append(("/search/tv", ["first_air_date_year": "\(year)"], .tv))
            }
            searches.append(("/search/tv", [:], .tv))
        case nil:
            break
        }
        searches.append(("/search/multi", [:], nil))

        var fallback: MediaItem?
        for (path, extra, type) in searches {
            let params = extra.merging(["query": query, "include_adult": "false"]) { $1 }
            guard let results = try? await TMDB.list(path, params, type: type), !results.isEmpty else { continue }
            if let best = best(results, for: wanted) { return best }
            fallback = fallback ?? results.first
        }
        return fallback
    }

    /// Same name (ignoring punctuation and case), preferring the right year.
    private static func best(_ results: [MediaItem], for wanted: Assistant.Wanted) -> MediaItem? {
        let name = normalized(wanted.title)
        let sameName = results.filter { normalized($0.title) == name }
        // A later season's year isn't the show's, so it can't pick between shows of one name.
        if let year = wanted.year, wanted.season ?? 1 <= 1,
           let exact = sameName.first(where: { $0.year == "\(year)" }) { return exact }
        // Same name, different shows ("What If...?" and "What If"): the well-known one.
        return sameName.max { $0.voteCount < $1.voteCount }
    }

    static func normalized(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: "and")
            .unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(String.init).joined()
    }
}

// MARK: - Wikipedia

enum Wikipedia {
    struct Page: Sendable {
        let title: String
        let text: String
    }

    /// Plenty for a list page's lead and tables, without swamping a small model.
    private static let pageLimit = 24_000

    /// Each search's best page, in order, without repeats or failures.
    static func pages(for searches: [String]) async -> [Page] {
        let found = await withTaskGroup(of: (Int, Page?).self) { group in
            for (index, search) in searches.enumerated() {
                group.addTask { (index, try? await page(for: search)) }
            }
            var found: [Int: Page] = [:]
            for await (index, page) in group { if let page { found[index] = page } }
            return found
        }
        var seen = Set<String>()
        return searches.indices.compactMap { found[$0] }.filter { seen.insert($0.title).inserted }
    }

    private static func page(for search: String) async throws -> Page? {
        struct Search: Decodable {
            struct Query: Decodable { struct Hit: Decodable { let title: String }; let search: [Hit] }
            let query: Query
        }
        let hits: Search = try await get(["action": "query", "list": "search", "srsearch": search, "srlimit": "1"])
        guard let title = hits.query.search.first?.title else { return nil }

        struct Parse: Decodable { struct Body: Decodable { let title: String; let wikitext: String }; let parse: Body }
        let parsed: Parse = try await get(["action": "parse", "page": title, "prop": "wikitext", "redirects": "1"])
        // Citations and comments are most of a list page's source; the titles and dates are not.
        var text = parsed.parse.wikitext
        for pattern in [#"<!--[\s\S]*?-->"#, #"<ref[^>]*/>"#, #"<ref[^>]*>[\s\S]*?</ref>"#] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return Page(title: parsed.parse.title, text: String(text.prefix(pageLimit)))
    }

    private static func get<T: Decodable>(_ params: [String: String]) async throws -> T {
        var components = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
        components.queryItems = (params.merging(["format": "json", "formatversion": "2"]) { $1 })
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        // Wikipedia asks API clients to name themselves.
        request.setValue("Plush/1.0 (iOS watchlist app)", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
