import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Compile with StreamSupport.swift, StreamProviders.swift and StreamPlaylist.swift.
/// --live makes real provider requests but never starts a player or downloads a full video.
@main struct StandalonePlaybackChecks {
    actor Attempts {
        var providers: [String] = []
        func append(_ provider: String) { providers.append(provider) }
    }
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        let passed = try condition()
        if !passed { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func main() async throws {
        var anime = StreamMedia(type: "tv", id: 127532, title: "Solo Leveling", aliases: ["Solo Leveling", "Ore dake Level Up na Ken"], year: 2024, language: "ja", countries: ["JP"], anime: true, season: 1, episode: 1)
        let valid = try StreamJSON(data: Data(#"{"title":"Solo Leveling","subjectType":2,"genre":"Anime,Action","releaseDate":"2024-01-01","hasResource":true}"#.utf8))
        try expect(MovieBoxStreamProvider.score(valid, media: anime) > 0, "correct anime release should match")
        for json in [
            #"{"title":"Solo Leveling [Hindi]","subjectType":2,"genre":"Anime"}"#,
            #"{"title":"Solo Leveling","subjectType":1,"genre":"Anime"}"#,
            #"{"title":"Solo Leveling","subjectType":2,"genre":"Drama"}"#,
            #"{"title":"Solo Leveling Specials","subjectType":2,"genre":"Anime"}"#
        ] { try expect(MovieBoxStreamProvider.score(try StreamJSON(data: Data(json.utf8)), media: anime) < 0, "reject incorrect language, type or title") }
        try expect(anime.providers == ["NetMirror", "VixSrc", "MovieBox", "VidSrc"], "anime routing")
        for language in ["hi", "ur", "ta", "te", "ml", "kn", "bn", "mr", "pa"] {
            var southAsian = anime
            southAsian.language = language
            southAsian.anime = false
            try expect(southAsian.providers == ["NetMirror", "MovieBox", "VixSrc", "VidSrc"], "South Asian routing: " + language)
        }
        anime.language = "ko"
        try expect(anime.providers == ["NetMirror", "VixSrc", "KissKH", "MovieBox", "VidSrc"], "Korean routing")
        let korean = anime
        let englishTrack = "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME=\"English\",LANGUAGE=\"eng\",FORCED=NO,URI=\"en.m3u8\"\n"
        let italianTrack = "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME=\"Italian\",LANGUAGE=\"ita\",URI=\"it.m3u8\"\n"
        let direct = StreamSource(provider: "VixSrc", url: URL(string: "https://cdn.example/master.m3u8")!, hls: true, headers: [:], master: englishTrack)
        let withoutEnglish = StreamSource(provider: "VixSrc", url: direct.url, hls: true, headers: [:], master: italianTrack)
        let kiss = StreamSource(provider: "KissKH", url: direct.url, hls: true, headers: [:],
                                subtitles: [StreamSubtitle(language: "en", label: "English", url: URL(string: "https://cdn.example/en.srt")!)])
        let fastCalls = Attempts()
        let netmirror = StreamSource(provider: "NetMirror", url: direct.url, hls: true, headers: [:], master: englishTrack)
        let fast = try await StreamSelection.resolve(korean) { provider in
            await fastCalls.append(provider)
            guard provider == "NetMirror" else { throw StreamFailure() }; return netmirror
        }
        let fastProviders = await fastCalls.providers
        try expect(fast.provider == "NetMirror" && fastProviders == ["NetMirror"], "working NetMirror must not start other providers")
        let secondCalls = Attempts()
        let second = try await StreamSelection.resolve(korean) { provider in
            await secondCalls.append(provider)
            guard provider == "VixSrc" else { throw StreamFailure() }; return direct
        }
        let secondProviders = await secondCalls.providers
        try expect(second.provider == "VixSrc" && secondProviders == ["NetMirror", "VixSrc"], "failed NetMirror falls back to VixSrc")
        let failedCalls = Attempts()
        let fallback = try await StreamSelection.resolve(korean) { provider in
            await failedCalls.append(provider)
            guard provider == "KissKH" else { throw StreamFailure() }; return kiss
        }
        let failedProviders = await failedCalls.providers
        try expect(fallback.provider == "KissKH" && failedProviders == ["NetMirror", "VixSrc", "KissKH"], "missing NetMirror and VixSrc video falls back to KissKH")
        let captionCalls = Attempts()
        let captionFallback = try await StreamSelection.resolve(korean) { provider in
            await captionCalls.append(provider)
            if provider == "NetMirror" { throw StreamFailure() }
            return provider == "VixSrc" ? withoutEnglish : kiss
        }
        let captionProviders = await captionCalls.providers
        try expect(captionFallback.provider == "KissKH" && captionProviders == ["NetMirror", "VixSrc", "KissKH"], "missing English subtitles falls back to KissKH")
        let retained = try await StreamSelection.resolve(korean) { provider in
            guard provider == "VixSrc" else { throw StreamFailure() }; return withoutEnglish
        }
        try expect(retained.provider == "VixSrc", "retain working video when all English subtitle fallbacks fail")
        var forced = direct
        forced.master = englishTrack.replacingOccurrences(of: "FORCED=NO", with: "FORCED=YES")
        try expect(!forced.hasNativeEnglishSubtitles, "forced-only captions must not count as full dialogue")
        forced.master = englishTrack.replacingOccurrences(of: "LANGUAGE=\"eng\"", with: "LANGUAGE=\"eng-forced\"")
        try expect(!forced.hasNativeEnglishSubtitles, "forced language suffix must not count as full dialogue")
        var mp4 = kiss; mp4.hls = false
        try expect(!mp4.hasNativeEnglishSubtitles, "MP4 external subtitles are not native HLS subtitles")
        print("PASS: NetMirror first, Korean video/subtitle fallback, VidSrc final fallback, usable-video preservation")
        try expect(StreamTools.normalized("Frieren: Beyond Journey’s End [Japanese]") == StreamTools.normalized("Frieren Beyond Journeys End"), "title normalization")
        let largeID = try StreamJSON(data: Data(#"{"id":1234567890123456789}"#.utf8))
        try expect(largeID["id"].string == "1234567890123456789", "IDs must not lose integer precision")
        let signed = try StreamTools.url("https://cdn.example/x?token=expired&keep=1", ["token": "fresh"])
        try expect(URLComponents(url: signed, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "token" }.map(\.value) == ["fresh"], "replace expired signing parameters")
        for invalid in ["http://cdn.example/x", "https://127.0.0.1/x", "https://192.168.1.1/x", "https://user:pass@example.com/x", "https://example.com:444/x"] {
            do { _ = try StreamTools.mediaURL(invalid); throw StreamFailure("unsafe media URL accepted") }
            catch let error as StreamFailure { try expect(error.message != "unsafe media URL accepted", "URL validation") }
        }
        let base = URL(string: "https://cdn.example/master/index.m3u8?secret=hidden")!
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",LANGUAGE="en",DEFAULT=NO,URI="audio/en.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",DEFAULT=YES,URI="subs/en.m3u8"
        #EXT-X-SESSION-KEY:METHOD=AES-128,URI="../key.bin"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720
        video/720.m3u8
        """
        var refs: [(URL, StreamResourceKind)] = []
        let output = try StreamPlaylist.rewrite(master, base: base) { url, kind in
            refs.append((url, kind)); return "/opaque/\(refs.count).\(kind == .playlist ? "m3u8" : "bin")"
        }
        try expect(refs.count == 4 && refs[2].1 == .key && refs[3].0.path == "/master/video/720.m3u8", "rewrite every master URI with its resource kind")
        try expect(output.contains("LANGUAGE=\"en\",DEFAULT=YES") && output.contains("GROUP-ID=\"subs\",DEFAULT=NO"), "audio and subtitle defaults")
        try expect(!output.contains("cdn.example") && !output.contains("secret="), "upstream URLs stay private")
        // VixSrc starts Italian as default and English as non-autoselectable. Promoting
        // English must update both flags or AVPlayer can reject the entire master.
        let vixAudio = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Italian",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ita",URI="it.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="eng",URI="en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,AUDIO="audio"
        video.m3u8
        """
        let promoted = try StreamPlaylist.rewrite(vixAudio, base: base) { _, _ in "/opaque/stream.m3u8" }
        let audio = promoted.components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") }
        try expect(audio.filter { $0.contains("DEFAULT=YES") }.count == 1, "only one default audio rendition")
        try expect(audio.allSatisfy { !$0.contains("DEFAULT=YES") || $0.contains("AUTOSELECT=YES") }, "default audio must permit autoselection under RFC 8216")
        refs = []
        _ = try StreamPlaylist.rewrite("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:5,\npart.m4s\n#EXT-X-ENDLIST", base: base) { url, kind in refs.append((url, kind)); return "/opaque/\(refs.count)" }
        try expect(refs.map(\.1) == [.key, .segment, .segment], "rewrite encryption, init and media segments")
        let dialogue = (0..<12).map { "\($0 + 1)\n00:00:\(String(format: "%02d", $0)),000 --> 00:00:\(String(format: "%02d", $0 + 1)),000\n<font color=\"white\">Dialogue \($0)</font>" }.joined(separator: "\n\n")
        let captions = try StreamPlaylist.webVTT(dialogue + "\n\n" + dialogue)
        try expect(captions.components(separatedBy: " --> ").count == 13 && !captions.contains("<font"), "deduplicate and normalize subtitle cues")
        do { _ = try StreamPlaylist.webVTT("1\n00:00:00,000 --> 00:00:01,000\nSubtitles by Somebody"); throw StreamFailure("credit-only subtitles accepted") }
        catch let error as StreamFailure { try expect(error.message != "credit-only subtitles accepted", "reject subtitle placeholders") }
        print("PASS: provider matching, routing, IDs, media URL validation, all HLS URI forms, track defaults, subtitle conversion")
        if let flag = CommandLine.arguments.firstIndex(of: "--fixture"), flag + 1 < CommandLine.arguments.count {
            let base = CommandLine.arguments[flag + 1]
            var customized = URLRequest(url: URL(string: base + "/headers")!)
            customized.setValue("ProviderFixture/1.0", forHTTPHeaderField: "User-Agent")
            let (echo, _) = try await StreamHTTP.load(customized)
            try expect(try StreamJSON(data: echo)["agent"].string == "ProviderFixture/1.0", "provider user agent survives HTTP loader")
            let (_, redirect) = try await StreamHTTP.load(URLRequest(url: URL(string: base + "/redirect")!), followRedirects: false)
            try expect(redirect.statusCode == 302, "session handshake does not visit advertising redirect")
            let large = URLRequest(url: URL(string: base + "/large")!)
            let (sample, _) = try await StreamHTTP.load(large, limit: 1024, sample: true)
            try expect(sample.count == 1024, "stop sampling when the upstream ignores Range")
            do { _ = try await StreamHTTP.load(large, limit: 4096); throw StreamFailure("oversized metadata accepted") }
            catch let error as StreamFailure { try expect(error.message != "oversized metadata accepted", "bounded metadata") }
            let pending = Task { try await StreamHTTP.load(URLRequest(url: URL(string: base + "/slow")!)) }
            try await Task.sleep(for: .milliseconds(100))
            let start = Date(); pending.cancel()
            do { _ = try await pending.value; throw StreamFailure("canceled read returned success") }
            catch is CancellationError { }
            try expect(Date().timeIntervalSince(start) < 2, "cancel must not wait for the provider")
            print("PASS: ignored Range, oversized response rejection and immediate HTTP cancellation")
        }
        if CommandLine.arguments.contains("--live") {
            let cases = [
                StreamMedia(type: "movie", id: 360814, title: "Dangal", aliases: ["Dangal"], year: 2016, language: "hi", countries: ["IN"], anime: false, season: 1, episode: 1),
                StreamMedia(type: "tv", id: 127532, title: "Solo Leveling", aliases: ["Solo Leveling"], year: 2024, language: "ja", countries: ["JP"], anime: true, season: 1, episode: 1),
                StreamMedia(type: "movie", id: 27205, title: "Inception", aliases: ["Inception"], year: 2010, language: "en", countries: ["US"], anime: false, season: 1, episode: 1),
                StreamMedia(type: "movie", id: 969681, title: "Spider-Man: Brand New Day", aliases: ["Spider-Man: Brand New Day"], year: 2026, language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
            ]
            for media in cases {
                let source = try await media.language == "en" ? VixStreamProvider.resolve(media) : MovieBoxStreamProvider().resolve(media)
                if let master = source.master {
                    let rewritten = try StreamPlaylist.rewrite(master, base: source.url) { _, _ in "/opaque/media.m3u8" }
                    let defaults = rewritten.components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("DEFAULT=YES") }
                    try expect(defaults.allSatisfy { !$0.contains("AUTOSELECT=NO") }, "live master has invalid track selection flags")
                }
                print("PASS LIVE: \(media.title), \(source.provider), \(source.hls ? "HLS" : "MP4"), \(Int(source.duration)) seconds, \(source.qualities.count) qualities")
            }
        }
    }
}
