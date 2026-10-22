import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Portable checks. No provider requests and no media player are used.
@main struct DownloadChecks {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func main() async {
        do { try await checks() } catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }
    static func checks() async throws {
        let resource = DownloadPlan.Resource(name: "video.ts", url: URL(string: "https://cdn.example/video.jpg")!,
                                             headers: ["User-Agent": "ProviderFixture/1.0"], kind: .segment)
        try expect(resource.request(allowsCellular: false).value(forHTTPHeaderField: "User-Agent") == "ProviderFixture/1.0", "provider user agent survives download requests")
        let origin = URL(string: "https://media.example/master.m3u8?token=secret")!
        let vod = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-MEDIA-SEQUENCE:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"64@0\"\n#EXTINF:6,\n#EXT-X-BYTERANGE:188@64\nmedia.mp4\n#EXTINF:6,\n#EXT-X-BYTERANGE:188@252\nmedia.mp4\n#EXT-X-ENDLIST\n"
        let audio = "#EXTM3U\n#EXTINF:12,\naudio.aac\n#EXT-X-ENDLIST\n"
        let sub = "#EXTM3U\n#EXTINF:12,\nen.vtt\n#EXT-X-ENDLIST\n"
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Italian",LANGUAGE="ita",DEFAULT=YES,AUTOSELECT=YES,URI="it.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Japanese",LANGUAGE="jpn",DEFAULT=NO,AUTOSELECT=NO,URI="ja.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="Forced English",LANGUAGE="en",FORCED=YES,URI="forced.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="eng",FORCED=NO,URI="en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360,AUDIO="a",SUBTITLES="s"
        360.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,AVERAGE-BANDWIDTH=2400000,RESOLUTION=1280x720,AUDIO="a",SUBTITLES="s"
        720.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,AUDIO="a",SUBTITLES="s"
        1080.m3u8
        """
        let fixture: [String: String] = ["/720.m3u8": vod, "/ja.m3u8": audio, "/en.m3u8": sub]
        let planner = DownloadPlanner { url, headers in
            guard headers["Referer"] == "https://source.example/", let body = fixture[url.path] else { throw StreamFailure("Unexpected fetch: " + url.path) }; return body
        }
        let source = StreamSource(provider: "Fixture", url: origin, hls: true, headers: ["Referer": "https://source.example/"], master: master)
        let plan = try await planner.build(source: source, audioLanguage: "ja")
        let root = plan.playlists[plan.entry] ?? ""
        try expect(plan.height == 720 && plan.playlists.count == 4, "one video, requested audio and full English subtitles")
        try expect(root.contains("Japanese") && !root.contains("Italian") && !root.contains("Forced English"), "discard unselected languages and forced captions")
        try expect(root.contains("DEFAULT=YES,AUTOSELECT=YES") && !root.contains("1080"), "valid audio default and chosen quality only")
        try expect(plan.playlists.values.allSatisfy { !$0.contains("https:") && !$0.contains("secret") }, "offline manifests have no network URLs")
        let ranges = plan.resources.filter { $0.url.lastPathComponent == "media.mp4" }
        try expect(ranges.count == 2 && Set(ranges.map(\.name)).count == 2, "different ranges become separate local resources")
        try expect(ranges.map { $0.byteRange?.header } == ["bytes=64-251", "bytes=252-439"], "retain remote byte range offsets")
        try expect(plan.bandwidth == 2_400_000 && ranges.allSatisfy { $0.duration == 6 && $0.track == .video }, "prefer chosen average bandwidth and persist media durations")
        try expect(plan.resources.contains { $0.kind == .key } && plan.resources.contains { $0.url.pathExtension == "aac" }, "encryption key and audio are downloaded")
        try expect(plan.playlists.values.contains { $0.contains("188@0") && !$0.contains("188@252") && $0.contains("64@0") }, "rebase saved media and initialization ranges")
        let roundtrip = try JSONDecoder().decode(DownloadPlan.self, from: JSONEncoder().encode(plan))
        try expect(roundtrip.resources.count == plan.resources.count, "plan survives restart")
        for language in ["spa": "es", "fra": "fr"] {
            var translated = source
            translated.master = master.replacingOccurrences(of: "LANGUAGE=\"jpn\"", with: "LANGUAGE=\"\(language.key)\"")
            let original = try await planner.build(source: translated, audioLanguage: language.value)
            let originalRoot = original.playlists[original.entry] ?? ""
            try expect(originalRoot.contains("LANGUAGE=\"\(language.key)\"") && originalRoot.components(separatedBy: "TYPE=AUDIO").count == 2 && originalRoot.contains("TYPE=SUBTITLES"), "one original-language audio rendition plus English subtitles")
        }

        var direct = source; direct.hls = false; direct.master = nil
        direct.qualities = [360, 720, 1080].map { .init(height: $0, url: URL(string: "https://media.example/\($0).mp4")!, headers: ["Cookie": "signed=yes"]) }
        direct.subtitles = [.init(language: "en", label: "English", url: URL(string: "https://media.example/en.srt")!)]
        let mp4 = try await DownloadPlanner().build(source: direct)
        try expect(mp4.height == 720 && mp4.resources.first?.headers["Cookie"] == "signed=yes", "MP4 quality and signed headers")
        try expect(mp4.subtitles.count == 1 && mp4.resources.last?.optional == true, "MP4 English sidecar retained without blocking video")
        var kiss = source; kiss.master = vod; kiss.duration = 12; kiss.subtitles = direct.subtitles
        let withSidecar = try await DownloadPlanner().build(source: kiss)
        try expect(withSidecar.playlists[withSidecar.entry]?.contains("TYPE=SUBTITLES") == true && withSidecar.playlists["video.m3u8"] != nil, "wrap a media playlist for full-length external HLS captions")
        try expect(withSidecar.resources.first(where: { $0.kind == .sidecar })?.optional == false, "HLS package retains every referenced subtitle")
        let withoutSubs = try await planner.build(source: source, audioLanguage: "ja", subtitles: false)
        try expect(!(withoutSubs.playlists[withoutSubs.entry] ?? "").contains("SUBTITLES="), "disabled subtitles remove the rendition reference")

        for body in [vod.replacingOccurrences(of: "#EXT-X-ENDLIST", with: ""), vod.replacingOccurrences(of: "AES-128", with: "SAMPLE-AES"), vod.replacingOccurrences(of: "key.bin", with: "http://127.0.0.1/key")] {
            var invalid = source; invalid.master = body
            do { _ = try await DownloadPlanner().build(source: invalid); throw StreamFailure("accepted invalid HLS") }
            catch let e as StreamFailure { try expect(e.message != "accepted invalid HLS", "reject live, DRM and unsafe addresses") }
        }
        try expect(DownloadFiles.range("bytes=4-9", length: 20)?.count == 6, "closed range")
        try expect(DownloadFiles.range("bytes=18-99", length: 20)?.count == 2, "range clamped to EOF")
        try expect(DownloadFiles.range("bytes=-5", length: 20)?.start == 15, "suffix range")
        try expect(DownloadFiles.range("bytes=5-", length: 20)?.count == 15, "open range")
        for value in ["bytes=20-", "bytes=3-2", "bytes=0-1,4-5", "bytes=-0", "bytes=9999999999999999999999-"] {
            try expect(DownloadFiles.range(value, length: 20) == nil, "invalid range rejected")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["../secret", "/secret.mp4", "a/b.ts", "%2e%2e.mp4", "plan.json/anything"] {
            do { _ = try DownloadFiles.file(name, in: directory); throw StreamFailure("accepted traversal") }
            catch let e as StreamFailure { try expect(e.message != "accepted traversal", "path confinement") }
        }
        let escape = directory.appendingPathComponent("escape.mp4")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: directory.deletingLastPathComponent().appendingPathComponent("secret.mp4"))
        do { _ = try DownloadFiles.file("escape.mp4", in: directory); throw StreamFailure("accepted symlink") }
        catch let e as StreamFailure { try expect(e.message != "accepted symlink", "symlink confinement") }
        let file = try DownloadFiles.file("video.mp4", in: directory)
        let backing = Data((0..<256).map(UInt8.init))
        var ranged = ranges[0]; ranged.byteRange = .init(offset: 64, length: 100)
        try backing.write(to: file)
        try DownloadFiles.normalizeRange(file, resource: ranged, status: 200, contentRange: nil)
        let cropped = try Data(contentsOf: file)
        try expect(cropped == backing.subdata(in: 64..<164), "crop a server that ignores Range without keeping extra bytes")
        try DownloadFiles.normalizeRange(file, resource: ranged, status: 206, contentRange: "bytes 64-163/256")
        do { try DownloadFiles.normalizeRange(file, resource: ranged, status: 206, contentRange: "bytes 0-99/256"); throw StreamFailure("accepted wrong range") }
        catch let e as StreamFailure { try expect(e.message != "accepted wrong range", "reject mismatched 206") }
        let implicit = try DownloadRangePlaylist.prepare(vod.replacingOccurrences(of: "188@252", with: "188"), base: origin)
        try expect(implicit.references["https://media.example/media.mp4"]?.last?.range?.offset == 252, "implicit ranges follow the previous end")
        try Data([0, 0, 0, 24] + Array("ftypisom".utf8)).write(to: file)
        try DownloadFiles.validate(file, kind: .video)
        try Data("<!DOCTYPE html><html>expired</html>".utf8).write(to: file)
        do { try DownloadFiles.validate(file, kind: .segment); throw StreamFailure("accepted HTML") }
        catch let e as StreamFailure { try expect(e.message != "accepted HTML", "reject error pages") }
        try Data(repeating: 0x12, count: 16).write(to: file); try DownloadFiles.validate(file, kind: .key)
        try Data(repeating: 0x12, count: 17).write(to: file)
        do { try DownloadFiles.validate(file, kind: .key); throw StreamFailure("accepted invalid key") }
        catch let e as StreamFailure { try expect(e.message != "accepted invalid key", "AES key length") }
        let dialogue = (0..<12).map { "\($0 + 1)\n00:00:\(String(format: "%02d", $0)),000 --> 00:00:\(String(format: "%02d", $0 + 1)),000\nDialogue \($0)" }.joined(separator: "\n\n")
        try Data(dialogue.utf8).write(to: file); try DownloadFiles.validate(file, kind: .sidecar)
        let normalized = try String(contentsOf: file, encoding: .utf8)
        try expect(normalized.hasPrefix("WEBVTT"), "downloaded SRT converted to WebVTT")
        print("PASS: offline HLS graph, quality/audio/subtitles, AES and init maps, byte ranges, signed MP4 headers, persistence, path confinement, file validation")
    }
}
