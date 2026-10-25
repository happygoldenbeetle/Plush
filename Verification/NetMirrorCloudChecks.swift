import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main struct NetMirrorCloudChecks {
    static let id = "81257205", catalog = "nf"
    static let cdn = "https://f6.freecdn4.top/s26.freecdn51.top/files/81257205"
    static let root = "https://plush.invalid/netmirror/nf/81257205/"
    static let original = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",LANGUAGE=\"eng\",NAME=\"English\",DEFAULT=YES,URI=\"\(cdn)/a/0/0.m3u8\"\n"
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw StreamFailure("CHECK FAILED: " + message) }
    }
    actor Count {
        var reads = 0, checks = 0
        func read() { reads += 1 }; func check() { checks += 1 }
        func values() -> (Int, Int) { (reads, checks) }
    }
    static func payload() -> [String: Any] {
        let master = original + "#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,AUDIO=\"aac\"\n\(root)720-video.m3u8\n"
        let video = "#EXTM3U\n" + (0..<39).map { "#EXTINF:10,\n\(cdn)/720p/4196_\(String(format: "%03d", $0)).jpg" }.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
        let audio = "#EXTM3U\n" + (0..<40).map { "#EXTINF:10,\n4196_\(String(format: "%03d", $0)).js" }.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
        return ["version": 1, "id": id, "catalog": catalog, "duration": 390, "url": root + "master.m3u8", "master": master,
                "qualities": [["height": 720, "url": root + "720-master.m3u8", "master": master]],
                "playlists": [root + "720-video.m3u8": video, cdn + "/a/0/0.m3u8": audio]]
    }
    static func main() async throws {
        let data = try JSONSerialization.data(withJSONObject: payload())
        let count = Count()
        let cloud = NetMirrorCloudProvider(load: { request, limit, redirects in
            await count.read()
            try require(request.httpMethod == "POST" && !redirects && limit == 4 * 1024 * 1024, "bounded cloud POST without redirects")
            try require(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil, "no account or provider credential")
            let input = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            try require(input == ["id": id, "catalog": catalog, "master": original], "only matched manifest metadata sent")
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, verify: { source in await count.check(); return source })
        let source = try await cloud.resolve(id: id, catalog: catalog, master: original)
        try require(source?.provider == "NetMirror" && source?.qualities.map(\.height) == [720] && source?.duration == 390, "cloud graph converted to the existing source model")
        let totals = await count.values()
        try require(totals == (1, 1), "cloud result requires device media validation")
        for mode in 0..<3 {
            var invalid = payload()
            if mode == 0 { invalid["id"] = "wrong-episode" }
            if mode == 1 { invalid["playlists"] = [String: String]() }
            if mode == 2 { invalid["playlists"] = ["https://127.0.0.1/private.m3u8": "#EXTM3U\n#EXT-X-ENDLIST\n"] }
            do {
                _ = try NetMirrorCloudProvider.decode(JSONSerialization.data(withJSONObject: invalid), id: id, catalog: catalog)
                throw StreamFailure("accepted invalid cloud graph")
            } catch let error as StreamFailure { try require(error.message != "accepted invalid cloud graph", "wrong episode, missing graph and private addresses rejected") }
        }
        let failed = Count()
        let unavailable = NetMirrorCloudProvider(load: { request, _, _ in
            await failed.read()
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!)
        }, verify: { $0 })
        let a = try await unavailable.resolve(id: id, catalog: catalog, master: original)
        let b = try await unavailable.resolve(id: id, catalog: catalog, master: original)
        let failureCalls = await failed.values()
        try require(a == nil && b == nil && failureCalls.0 == 1, "blocked CDN skips repeated cloud requests during cooldown")
        let slow = NetMirrorCloudProvider(load: { _, _, _ in
            try await Task.sleep(for: .seconds(10)); throw StreamFailure()
        }, verify: { $0 })
        let pending = Task { try await slow.resolve(id: id, catalog: catalog, master: original) }
        try await Task.sleep(for: .milliseconds(20)); let canceled = Date.now; pending.cancel()
        do { _ = try await pending.value; throw StreamFailure("cloud cancellation ignored") } catch is CancellationError {}
        try require(Date.now.timeIntervalSince(canceled) < 0.5, "cancellation does not wait for cloud timeout")
        print("PASS: cloud graph, matched episode, bounded credential-free POST, device video validation, blocked-CDN cooldown and cancellation")
        if CommandLine.arguments.contains("--live") {
            let started = Date.now
            guard let live = try await NetMirrorCloudProvider().resolve(id: id, catalog: catalog, master: original) else { throw StreamFailure("Live cloud rebuild unavailable") }
            print("PASS LIVE: cloud rebuild plus device-network TS sample; \(String(format: "%.2f", Date.now.timeIntervalSince(started))) seconds, \(Int(live.duration)) seconds inferred media, qualities \(live.qualities.map(\.height)); no phone playback claim")
        }
    }
}
