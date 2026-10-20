import Foundation

@main struct EventChecks {
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw StreamFailure("CHECK FAILED: " + message) } }
    static func atom(_ type: String, _ data: Data) -> Data {
        let size = UInt32(data.count + 8)
        return Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)]) + Data(type.utf8) + data
    }
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let refreshed = directory.appendingPathComponent("refresh")
        try FileManager.default.createDirectory(at: refreshed, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var plan = DownloadPlan(entry: "index.m3u8", hls: true)
        plan.playlists = [
            "index.m3u8": "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",LANGUAGE=\"ja\",DEFAULT=YES,URI=\"audio.m3u8\"\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",LANGUAGE=\"en\",URI=\"sub.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=8000,AUDIO=\"a\",SUBTITLES=\"s\"\nvideo.m3u8\n",
            "video.m3u8": "#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:5\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-KEY:METHOD=AES-128,URI=\"key0.key\",IV=0x01\n#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"64@0\"\n#EXTINF:6,\nv0.ts\n#EXTINF:6,\nv1.ts\n#EXT-X-DISCONTINUITY\n#EXT-X-KEY:METHOD=AES-128,URI=\"key1.key\",IV=0x02\n#EXTINF:6,\nv2.ts\n#EXT-X-ENDLIST\n",
            "audio.m3u8": "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:4,\na0.aac\n#EXTINF:4,\na1.aac\n#EXTINF:4,\na2.aac\n#EXTINF:6,\na3.aac\n#EXT-X-ENDLIST\n",
            "sub.m3u8": "#EXTM3U\n#EXT-X-TARGETDURATION:18\n#EXTINF:18,\nen.vtt\n#EXT-X-ENDLIST\n"
        ]
        let names = ["key0.key", "init.mp4", "v0.ts", "v1.ts", "v2.ts", "key1.key", "a0.aac", "a1.aac", "a2.aac", "a3.aac", "en.vtt"]
        plan.resources = names.map { .init(name: $0, url: URL(string: "https://example.com/\($0)?token=old")!, headers: [:], kind: $0.hasSuffix("key") ? .key : .segment) }
        for name in names {
            try Data(repeating: 0x47, count: name.hasSuffix("key") ? 16 : 64).write(to: directory.appendingPathComponent(name))
            try FileManager.default.copyItem(at: directory.appendingPathComponent(name), to: refreshed.appendingPathComponent(name))
        }
        var event = DownloadEvent(plan: plan)
        var done: Set<String> = ["init.mp4", "v0.ts", "v2.ts", "a0.aac", "en.vtt"]
        event.advance(finished: done)
        try require(event.playableSeconds == 0, "missing initial encryption key blocks readiness")
        done.insert("key0.key"); event.advance(finished: done)
        try require(event.playableSeconds == 4 && event.readySegments == 1 && event.totalSegments == 3, "readiness follows the common video/audio prefix")
        let order = event.orderedResources.map(\.name)
        try require(order.firstIndex(of: "a0.aac")! < order.firstIndex(of: "v1.ts")!, "audio starts before later video")
        try require(order.firstIndex(of: "key1.key")! > order.firstIndex(of: "v1.ts")!, "future rotating keys do not delay first segments")
        let lease = try DownloadPlayback(plan: plan, finished: done, source: directory)
        defer { lease.close() }
        let initial = lease.document("video.m3u8")!
        let text = String(decoding: initial, as: UTF8.self)
        try require(text.contains("PLAYLIST-TYPE:EVENT") && !text.contains("VOD") && !text.contains("ENDLIST"), "growing EVENT, not finite VOD")
        try require(text.contains("MEDIA-SEQUENCE:5") && text.contains("TIME-OFFSET=0") && text.contains("IV=0x01") && text.contains("BYTERANGE=\"64@0\""), "preserve timeline, start, encryption and map ranges")
        try require(text.contains("v0.ts") && !text.contains("v1.ts") && !text.contains("v2.ts") && !text.contains("0x02"), "never advertise past a gap or emit a future key")
        try require(String(decoding: lease.document("index.m3u8")!, as: UTF8.self).contains("LANGUAGE=\"en\""), "retain selected English captions and original audio")
        done.formUnion(["v1.ts", "a1.aac", "a2.aac"])
        event.advance(finished: done); _ = try lease.update(plan: plan, finished: done, source: directory)
        try require(event.playableSeconds == 12 && event.readySegments == 2, "missing rotating key holds video at second segment")
        try require(lease.document("video.m3u8")!.starts(with: initial), "EVENT updates are append only")
        var fresh = plan
        fresh.resources = fresh.resources.map { old in var copy = old; copy = .init(name: old.name, url: URL(string: old.url.absoluteString.replacingOccurrences(of: "token=old", with: "token=fresh"))!, headers: old.headers, kind: old.kind); return copy }
        done.formUnion(names)
        _ = try lease.update(plan: fresh, finished: done, source: refreshed)
        lease.finish()
        let final = String(decoding: lease.document("video.m3u8")!, as: UTF8.self)
        try require(final.hasSuffix("#EXT-X-ENDLIST\n") && final.contains("DISCONTINUITY") && final.contains("IV=0x02"), "completion and rotating keys append correctly after source refresh")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("v0.ts"))
        try require(lease.file("v0.ts") != nil && (try Data(contentsOf: lease.file("v0.ts")!.url)).count == 64, "hard links preserve advertised media after attempt deletion")
        let frozen = try DownloadPlayback(plan: plan, finished: ["key0.key", "init.mp4", "v1.ts"], source: directory)
        var incompatible = plan; incompatible.height = 1080
        try require(try !frozen.update(plan: incompatible, finished: done, source: refreshed), "do not splice an incompatible encode")
        frozen.finish()
        try require(!String(decoding: frozen.document("video.m3u8")!, as: UTF8.self).contains("ENDLIST"), "incompatible source remains a buffering EVENT")
        frozen.close()

        let ftyp = atom("ftyp", Data("isom".utf8)), moov = atom("moov", Data(repeating: 1, count: 8))
        let full = ftyp + moov + atom("mdat", Data(repeating: 2, count: 100))
        let partial = full.prefix(ftyp.count + moov.count + 12)
        let mp4File = directory.appendingPathComponent("probe.mp4")
        try partial.write(to: mp4File)
        try require(DownloadFastStart.readable(mp4File), "complete front moov plus initial media is progressively readable")
        try (ftyp + atom("mdat", Data(repeating: 2, count: 100)) + moov).write(to: mp4File)
        try require(!DownloadFastStart.readable(mp4File), "moov at the end falls back online")
        try (ftyp + moov.prefix(10)).write(to: mp4File)
        try require(!DownloadFastStart.readable(mp4File), "incomplete moov is not playable")
        let video = DownloadPlan.Resource(name: "movie.mp4", url: URL(string: "https://example.com/movie.mp4")!, headers: [:], kind: .video)
        let mp4Plan = DownloadPlan(entry: video.name, hls: false, resources: [video])
        let prefix = try DownloadTransfer.partial(video, directory: directory)
        try partial.write(to: prefix); try Data(String(full.count).utf8).write(to: prefix.appendingPathExtension("size"))
        let progressive = try DownloadPlayback(plan: mp4Plan, finished: [], source: directory)
        defer { progressive.close() }
        let state = progressive.file(video.name)!
        try require(state.available == partial.count && state.total == full.count && !state.complete, "progressive relay knows full total and available prefix")
        let reader = try FileHandle(forReadingFrom: state.url); defer { try? reader.close() }
        try full.write(to: directory.appendingPathComponent(video.name))
        _ = try progressive.update(plan: mp4Plan, finished: [video.name], source: directory)
        try require(progressive.file(video.name)!.complete && (try reader.readToEnd()) == full, "append on the same inode for an already open progressive reader")
        let pinned = state.url; progressive.close()
        try require(!FileManager.default.fileExists(atPath: pinned.path), "playback lease cleanup removes temporary links")
        print("PASS: EVENT append-only growth, gaps, audio, subtitles, keys/maps, source refresh, hard links, completion, MP4 fast start, progressive append and cleanup")
    }
}
