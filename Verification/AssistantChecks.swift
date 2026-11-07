import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Checks for the list assistant (Sources/Plush/Assistant.swift). See ASSISTANT.md.
// Offline: reply decoding, title matching keys. With --live: one real request through OpenRouter,
// Wikipedia and TMDB, printed in the order it would be added.

@main struct AssistantChecks {
    static func require(_ value: Bool, _ message: String) {
        guard value else { print("CHECK FAILED: " + message); exit(1) }
    }

    static func main() async throws {
        // A reply wrapped in thinking and a code fence, with numbers as strings and one bad entry.
        let reply = """
        <think>They want the MCU after GotG 3 {not this}.</think>
        ```json
        {"folder": "MCU", "order": "release", "message": "Found 3.",
         "titles": [{"title": "Loki", "year": "2021", "type": "TV series", "season": "2"},
                    {"title": "The Marvels", "year": 2023.0, "type": "film"},
                    {"year": 2024},
                    {"title": "Thunderbolts*", "type": "movie"}]}
        ```
        """
        let pick = try Assistant.decodeJSON(Assistant.Pick.self, from: reply)
        require(pick.folder == "MCU" && pick.order == "release", "folder and order")
        require(pick.titles.count == 3, "a title without a name is dropped, the rest kept")
        require(pick.titles[0].type == .tv && pick.titles[0].year == 2021 && pick.titles[0].season == 2, "string numbers and 'TV series'")
        require(pick.titles[1].type == .movie && pick.titles[1].year == 2023, "decimal year and 'film'")
        require(pick.titles[2].year == nil && pick.titles[2].season == nil, "missing year")

        let plan = try Assistant.decodeJSON(Assistant.Plan.self, from: #"{"wikipedia": ["List of MCU films", "  ", "Loki"]}"#)
        require(plan.wikipedia == ["List of MCU films", "Loki"], "blank page names dropped")
        let noPlan = try Assistant.decodeJSON(Assistant.Plan.self, from: #"{"pages": 3}"#)
        require(noPlan.wikipedia.isEmpty && !noPlan.isChat, "a plan without pages reads as none")
        let chatPlan = try Assistant.decodeJSON(Assistant.Plan.self, from: #"{"intent": "Chat", "reply": " Hi there! "}"#)
        require(chatPlan.isChat && chatPlan.reply == "Hi there!", "chat intent and reply")
        let busyPlan = try Assistant.decodeJSON(Assistant.Plan.self, from: #"{"intent": "titles", "wikipedia": ["X"], "reading": "\"Checking the latest MCU films and shows.\"", "picking": "Lining up every single title that came out after Guardians of the Galaxy Vol. 3 in order"}"#)
        require(busyPlan.reading == "Checking the latest MCU films and shows…", "status line tidied: \(busyPlan.reading ?? "nil")")
        require((busyPlan.picking ?? "").count <= 58, "long status line cut to one line")

        require(Assistant.clean("Hi! 👋 Ready to watch? 🍿🎬", emojiAllowed: false) == "Hi! Ready to watch?", "emoji removed")
        require(Assistant.clean("Top 10 #1 pick 👨‍👩‍👧", emojiAllowed: false) == "Top 10 #1 pick", "digits and # kept, joined emoji removed")
        require(Assistant.clean("Sure 🍿", emojiAllowed: true) == "Sure 🍿", "emoji kept when asked for")

        require(TitleMatch.normalized("Thunderbolts*") == TitleMatch.normalized("thunderbolts"), "punctuation ignored")
        require(TitleMatch.normalized("Deadpool & Wolverine") == TitleMatch.normalized("Deadpool and Wolverine"), "& and 'and'")
        require(TitleMatch.normalized("Amélie") == TitleMatch.normalized("Amelie"), "accents ignored")
        print("Offline checks passed")

        if CommandLine.arguments.contains("--match") { await MatchCases.run() }
        guard CommandLine.arguments.contains("--live") else { return }
        let request = CommandLine.arguments.last.flatMap { $0.hasPrefix("--") ? nil : $0 }
            ?? "Add all the Marvel movies and series I need to watch to catch up to Avengers: Doomsday. The last one I watched was Guardians of the Galaxy Vol. 3. Put them in a folder called MCU."
        print("Request: \(request)\nModel: \(Assistant.model)")
        let started = Date()
        let outcome = try await Assistant.run(request) { line in print("  status: \(line)") }
        guard case .proposal(let proposal) = outcome else {
            if case .reply(let text) = outcome { print("Reply: \(text)") }
            return
        }
        print("\(Int(Date().timeIntervalSince(started)))s — folder: \(proposal.folder ?? "none")")
        print(proposal.message)
        for entry in proposal.entries {
            let season = entry.season.map { " S\($0)" } ?? ""
            print("  \(entry.date ?? "no date")  \(entry.item.mediaType.rawValue)  \(entry.item.title)\(season)  [tmdb \(entry.item.tmdbID)]\(entry.isUpcoming ? "  (upcoming)" : "")")
        }
        if !proposal.missing.isEmpty { print("Missing: \(proposal.missing)") }
        let dates = proposal.entries.compactMap(\.date)
        require(dates == dates.sorted(), "entries in release order")
        require(!proposal.entries.isEmpty, "something was found")
    }
}

/// Live TMDB matching cases (run with --match).
enum MatchCases {
    static func run() async {
        let cases: [(Assistant.Wanted, Int)] = [
            (.init(title: "What If", year: 2024, type: .tv, season: 3), 91363),
            (.init(title: "What If...?", year: 2021, type: .tv, season: 2), 91363),
            (.init(title: "Loki", year: 2023, type: .tv, season: 2), 84958),
            (.init(title: "Thunderbolts", year: 2025, type: .movie, season: nil), 986056),
        ]
        for (wanted, expected) in cases {
            let found = await TitleMatch.find(wanted)
            AssistantChecks.require(found?.tmdbID == expected, "\(wanted.label) S\(wanted.season ?? 0) -> \(found.map { "\($0.title) \($0.tmdbID)" } ?? "nil")")
        }
        print("Match checks passed")
    }
}
