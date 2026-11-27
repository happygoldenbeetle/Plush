import Foundation
import FoundationNetworking

@main struct SizeChecks {
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func plan(_ scenario: String, count: Int = 24, bandwidth: Int64? = 8000) -> DownloadPlan {
        var plan = DownloadPlan(entry: "index.m3u8", hls: true, bandwidth: bandwidth, duration: Double(count * 6))
        for i in 0..<count {
            plan.resources.append(.init(name: "\(i).ts", url: URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])/\(scenario)/\(i)")!,
                                        headers: ["Referer": "https://provider.example/", "Cookie": "token=fixture", "Origin": "https://provider.example"],
                                        kind: .segment, duration: 6, track: .video))
        }
        return plan
    }
    static func main() async throws {
        var ranged = plan("range", count: 2)
        ranged.resources[0].byteRange = .init(offset: 20, length: 100)
        ranged.resources[1].byteRange = .init(offset: 120, length: 200)
        let exact = await DownloadSizer.measure(ranged, allowsCellular: false)
        let rangeTotal = exact.total(plan: ranged, observed: [:])
        try require(exact.method == .byteRanges && rangeTotal.bytes == 300 && !rangeTotal.estimate, "byte ranges are exact without HEAD")
        let request = ranged.resources[0].request(allowsCellular: false)
        try require(request.value(forHTTPHeaderField: "Range") == "bytes=20-119" && !request.allowsCellularAccess, "range and cellular policy match transfer")

        let ordinary = plan("head")
        let head = await DownloadSizer.measure(ordinary, allowsCellular: true)
        let headTotal = head.total(plan: ordinary, observed: [:])
        try require(head.method == .head && headTotal.bytes == 24_000 && !headTotal.estimate, "HEAD sums exact lengths")
        let revised = head.total(plan: ordinary, observed: ["0.ts": 1300])
        try require(revised.bytes == 24_300 && !revised.estimate, "actual GET sizes override HEAD")

        let unsupported = plan("unsupported")
        let fallback = await DownloadSizer.measure(unsupported, allowsCellular: false)
        let estimate = fallback.total(plan: unsupported, observed: [:])
        try require(fallback.method == .bandwidth && estimate.bytes == 144_000 && estimate.estimate, "unsupported HEAD uses bandwidth times duration / 8")
        let observed = fallback.total(plan: unsupported, observed: ["0.ts": 1200])
        try require(observed.bytes == 28_800 && observed.estimate, "observed segment sizes refine the remainder")
        let real = Dictionary(uniqueKeysWithValues: unsupported.resources.map { ($0.name, Int64(1200)) })
        let finished = fallback.total(plan: unsupported, observed: real)
        try require(finished.bytes == 28_800 && !finished.estimate, "all real sizes clear the estimate flag")

        let rangeOnly = plan("rangeonly")
        let probed = await DownloadSizer.measure(rangeOnly, allowsCellular: false)
        let probedTotal = probed.total(plan: rangeOnly, observed: [:])
        try require(DownloadSizer.complete(probed, plan: rangeOnly) && probedTotal.bytes == 24_000 && !probedTotal.estimate,
                    "a host refusing HEAD is sized exactly from one-byte ranged GETs")
        let carried = await DownloadSizer.measure(rangeOnly, allowsCellular: false,
                                                  known: Dictionary(uniqueKeysWithValues: rangeOnly.resources.map { ($0.name, Int64(1000)) }))
        try require(DownloadSizer.complete(carried, plan: rangeOnly), "known lengths are kept and not asked again")

        var audio = plan("audio", count: 2)
        audio.resources[1].track = .audio
        audio.audioBandwidth = 2000
        let audioSize = DownloadSize(method: .bandwidth, lengths: [:]).total(plan: audio, observed: [:])
        try require(audioSize.bytes == 7500 && audioSize.estimate, "separate explicit audio rate is added")
        audio.audioBandwidth = nil
        let aggregate = DownloadSize(method: .bandwidth, lengths: [:]).total(plan: audio, observed: [:])
        try require(aggregate.bytes == 6000, "standard aggregate variant rate does not double count audio")

        let missing = plan("missing", count: 2)
        let noLength = await DownloadSizer.measure(missing, allowsCellular: false)
        try require(noLength.total(plan: missing, observed: [:]).estimate, "missing Content-Length remains a soft failure")
        let mixed = plan("mixed", count: 2)
        let mixedSize = await DownloadSizer.measure(mixed, allowsCellular: false)
        let mixedTotal = mixedSize.total(plan: mixed, observed: [:])
        try require(mixedTotal.bytes == 2000 && mixedTotal.estimate, "partial HEAD results inform missing sizes")

        let slow = plan("slow")
        let start = Date.now
        let timed = await DownloadSizer.measure(slow, allowsCellular: false, budget: 0.2)
        try require(Date.now.timeIntervalSince(start) < 1 && timed.total(plan: slow, observed: [:]).bytes == 144_000, "one deadline bounds all requests and preserves fallback")
        let cancelled = Task { await DownloadSizer.measure(slow, allowsCellular: false) }
        try await Task.sleep(for: .milliseconds(20)); cancelled.cancel()
        let cancelStart = Date.now
        _ = await cancelled.value
        try require(Date.now.timeIntervalSince(cancelStart) < 1, "cancellation promptly closes HEAD probes")

        let noRate = plan("unsupported", count: 2, bandwidth: nil)
        let unknown = await DownloadSizer.measure(noRate, allowsCellular: false)
        try require(unknown.total(plan: noRate, observed: [:]).bytes == nil, "unknown direct media playlist does not invent bandwidth")
        try require(unknown.total(plan: noRate, observed: ["0.ts": 1200]).bytes == 2400, "direct playlist becomes sized from first real response")
        let serialized = try JSONEncoder().encode(head)
        let restored = try JSONDecoder().decode(DownloadSize.self, from: serialized)
        try require(restored.lengths == head.lengths, "size metadata persists across relaunch")
        let legacyJSON = #"{"entry":"index.m3u8","hls":true,"playlists":{},"resources":[{"name":"0.ts","url":"https://example.com/0.ts","headers":{},"kind":"segment","optional":false}],"subtitles":[]}"#
        let legacyPlan = try JSONDecoder().decode(DownloadPlan.self, from: Data(legacyJSON.utf8))
        try require(legacyPlan.size == nil && legacyPlan.resources[0].byteRange == nil, "old plans decode without new metadata")
        let underlying = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [NSLocalizedDescriptionKey: "Timed out https://cdn.example/stream?token=secret"])
        let failure = NSError(domain: "fixture", code: 50, userInfo: [NSUnderlyingErrorKey: underlying, "Cookie": "private"])
        let diagnostic = DownloadDiagnostics.error(failure)
        try require(diagnostic.contains("-1001") && diagnostic.contains("fixture") && !diagnostic.contains("secret") && !diagnostic.contains("private"), "full error chain retained without signed credentials")
        print("PASS: exact ranges, HEAD totals, bandwidth/audio fallback, refinement, deadline, cancellation, legacy plans, and diagnostics")
    }
}
