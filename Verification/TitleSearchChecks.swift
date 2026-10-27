import Foundation

@main struct TitleSearchChecks {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func media(_ title: String, aliases: [String] = []) -> StreamMedia {
        StreamMedia(type: "movie", id: 1, title: title, aliases: aliases, year: 2009,
                    language: "en", countries: [], anime: false, season: 1, episode: 1)
    }
    static func main() throws {
        for (original, expected) in [
            ("(500) Days of Summer", "500 Days of Summer"),
            ("Spider-Man: No Way Home", "Spider Man No Way Home"),
            ("Schindler’s List", "Schindlers List"),
            ("Amélie", "Amelie"),
            ("WALL·E", "WALL E"),
            ("Mission: Impossible – Dead Reckoning Part One", "Mission Impossible Dead Reckoning Part One"),
            ("극한직업", "극한직업"),
            ("ＲＥＳＩＤＥＮＴ ＥＶＩＬ ２", "RESIDENT EVIL 2")
        ] {
            let queries = StreamTitleSearch.queries(media(original))
            try require(queries.first == original && queries.contains(expected), "original and readable variant for " + original)
            try require(StreamTitleSearch.matches(expected, media: media(original)), "result variant retains the same title identity: " + original)
            try require(queries.count <= 8, "bounded query budget")
        }
        let summer = media("(500) Days of Summer", aliases: ["500 Days of Summer", "  (500)   days OF summer ", "500 jours ensemble"])
        let queries = StreamTitleSearch.queries(summer)
        try require(queries == ["(500) Days of Summer", "500 Days of Summer", "500 jours ensemble"], "retain punctuation variant and alternate name, remove case and spacing duplicates")
        try require(StreamTitleSearch.matches("500 DAYS OF SUMMER", media: summer), "result punctuation and case matching")
        try require(!StreamTitleSearch.matches("60 Days of Summer", media: summer), "different numbered title rejected")
        try require(!StreamTitleSearch.matches("Summer", media: summer), "partial title rejected")
        try require(StreamTitleSearch.queries(summer).allSatisfy { $0.contains("500") }, "never remove meaningful numbers or broaden to one word")
        let alias = media("La vita è bella", aliases: ["Life Is Beautiful"])
        try require(StreamTitleSearch.queries(alias).contains("Life Is Beautiful"), "TMDB alternate title queried")
        try require(StreamTitleSearch.matches("Life Is Beautiful", media: alias), "known alternate name accepted")
        try require(!StreamTitleSearch.matches("Life Is Beautiful 2", media: alias), "sequel number retained")
        var sequel = media("Sweet Home", aliases: ["스위트홈"]); sequel.type = "tv"; sequel.season = 2
        let seasonQueries = StreamTitleSearch.queries(sequel, suffix: " Season 2")
        try require(seasonQueries == ["Sweet Home Season 2", "스위트홈 Season 2"], "KissKH appends the requested season to every alternate title")
        try require(StreamTitleSearch.queries(media("\n  ", aliases: [" "])).isEmpty, "blank names never searched")
        try require(StreamTitleSearch.queries(media("Name", aliases: (1...20).map { "Alternate \($0)" })).count <= 8, "large alias list remains bounded")
        let wrongType = try StreamJSON(data: Data(#"{"title":"500 Days of Summer","subjectType":2,"releaseDate":"2009-01-01"}"#.utf8))
        let wrongYear = try StreamJSON(data: Data(#"{"title":"500 Days of Summer","subjectType":1,"releaseDate":"2013-01-01"}"#.utf8))
        let correct = try StreamJSON(data: Data(#"{"title":"500 Days of Summer","subjectType":1,"releaseDate":"2009-01-01"}"#.utf8))
        try require(MovieBoxStreamProvider.score(correct, media: summer) >= 0, "MovieBox accepts cleaned result using original identity")
        try require(MovieBoxStreamProvider.score(wrongType, media: summer) < 0 && MovieBoxStreamProvider.score(wrongYear, media: summer) < 0, "MovieBox type and year constraints preserved")
        print("PASS: shared queries across punctuation, spacing, apostrophes, accents, Unicode, alternate titles and seasons; numbers, identity checks and request budgets preserved")
    }
}
