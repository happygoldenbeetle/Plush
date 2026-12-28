import AppIntents
import UIKit

// "Hey Siri, add to Plush": Siri asks for the title, and it goes on the Watchlist without opening
// the app.
//
// iOS learns about these from Siri/Metadata.appintents, not from the code. Xcode writes that folder
// during a build; xtool doesn't, so it's written by hand and publish.sh copies it into the app.
// Change a name, title, parameter or phrase here and change it there too.

struct AddToWatchlist: AppIntent {
    static let title: LocalizedStringResource = "Add to Watchlist"

    @Parameter(title: "Title", requestValueDialog: "Which title?")
    var name: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let found = try await TMDB.search(name).filter { $0.posterPath != nil }
        guard var item = found.first else {
            return .result(dialog: "I couldn't find \(name).")
        }

        // Several well-known titles by that very name (Dune, 1984 and 2021): ask which.
        let choices = SpokenTitle.matches(for: name, in: found)
        if choices.count > 1 {
            let picked = try await $name.requestDisambiguation(among: choices.map(\.label), dialog: "Which one?")
            item = choices.first { $0.label == picked }?.item ?? item
        } else if let only = choices.first {
            item = only.item
        }

        let list = MyList.shared
        if list.contains(item) {
            return .result(dialog: "\(item.title) is already on your watchlist.")
        }
        list.add(item)
        Self.sync()
        return .result(dialog: "Added \(item.title) to your watchlist.")
    }

    /// Sends the change to the account now, with time from iOS to finish: Siri's answer doesn't wait
    /// for it, and the app is suspended soon after. If it doesn't get through, the next launch sends it.
    @MainActor
    private static func sync() {
        let app = UIApplication.shared
        var background = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor () -> Void = {
            guard background != .invalid else { return }
            app.endBackgroundTask(background)
            background = .invalid
        }
        background = app.beginBackgroundTask { MainActor.assumeIsolated { end() } }
        Task {
            await AccountSync.shared.sync()
            end()
        }
    }
}

/// Which search results a spoken title could mean.
enum SpokenTitle {
    struct Choice {
        let item: MediaItem
        let label: String
    }

    /// The results named exactly that, best match first and at most four, leaving out obscure ones
    /// beside a well-known one. Empty when nothing has that exact name.
    static func matches(for name: String, in results: [MediaItem]) -> [Choice] {
        let exact = results.filter { plain($0.title) == plain(name) }
        let known = (exact.map(\.voteCount).max() ?? 0) / 20
        var labels = Set<String>()
        return exact.filter { $0.voteCount >= known }
            .map { item in
                let kind = item.mediaType == .movie ? "movie" : "show"
                return Choice(item: item, label: "\(item.title), \([item.year, kind].compactMap { $0 }.joined(separator: " "))")
            }
            .filter { labels.insert($0.label).inserted }
            .prefix(4).map { $0 }
    }

    /// Letters and digits only, so "Dune: Part Two" and "dune part two" are the same.
    private static func plain(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }
}

struct SiriPhrases: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AddToWatchlist(),
            phrases: [
                "Add to \(.applicationName)",
                "Add to my \(.applicationName) watchlist",
                "Add a title to \(.applicationName)",
                "Add a movie to \(.applicationName)",
                "Add a show to \(.applicationName)",
                "Save to \(.applicationName)",
            ],
            shortTitle: "Add to Watchlist",
            systemImageName: "plus"
        )
    }
}
