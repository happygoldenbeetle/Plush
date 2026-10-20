import Foundation
import FoundationNetworking

@MainActor enum RemoteLog {
    static var entries: [(String, String, String?)] = []
    static func info(_ category: String, _ message: String, details: String? = nil) { entries.append(("info", message, details)) }
    static func warning(_ category: String, _ message: String, details: String? = nil) { entries.append(("warning", message, details)) }
    static func error(_ category: String, _ message: String, details: String? = nil) { entries.append(("error", message, details)) }
}

// Linux-only boundaries used by DownloadManagerFixture.py. The manager itself is the actual
// production source; UIKit state, provider resolution and transport destination are substituted.
enum MediaType: String, Codable, Sendable { case movie, tv }
struct MediaItem: Codable, Sendable {
    let tmdbID: Int; let mediaType: MediaType; let title: String
    var id: String { "\(mediaType.rawValue)-\(tmdbID)" }
}
struct PlaybackRequest { let item: MediaItem; var season: Int? = nil; var episode: Int? = nil }
@MainActor final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState = State.active
}
struct LocalPlayback: Sendable {
    let url: URL; let provider: String; let qualityURLs: [Int: URL]; let preferredAudioLanguage: String; let relay: MediaRelay?
    @MainActor static func resolveSource(_ request: PlaybackRequest, provider: String? = nil) async throws -> (StreamMedia, StreamSource) {
        DownloadHarness.generation += 1
        let gen = DownloadHarness.generation, scenario = DownloadHarness.scenario
        let base = "https://fixture.example/"
        var master = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(base)key.bin?scenario=\(scenario)&token=\(gen)\"\n"
        if scenario.hasPrefix("ranges") {
            let shared = "\(base)shared.mp4?scenario=\(scenario)&token=\(gen)"
            master += "#EXT-X-MAP:URI=\"\(shared)\",BYTERANGE=\"64@0\"\n#EXTINF:6,\n#EXT-X-BYTERANGE:188@64\n\(shared)\n#EXTINF:6,\n#EXT-X-BYTERANGE:188\n\(shared)\n"
        } else {
            for i in 0..<(scenario == "transient" ? 90 : 12) { master += "#EXTINF:6,\n\(base)seg\(i).ts?scenario=\(scenario)&token=\(gen)\n" }
        }
        master += "#EXT-X-ENDLIST\n"
        let media = StreamMedia(type: "movie", id: 1, title: request.item.title, aliases: [], year: 2020, language: "es", countries: [], anime: false, season: 1, episode: 1)
        return (media, StreamSource(provider: "Fixture", url: URL(string: base + "index.m3u8")!, hls: true, headers: [:], master: master, duration: 540))
    }
}
final class MediaRelay: @unchecked Sendable {
    struct Started { var url: URL }
    init(offlineDirectory: URL, entry: String) throws { }
    func start() async throws -> Started { Started(url: URL(fileURLWithPath: "/unused")) }
    func stop() { }
}
@MainActor enum DownloadHarness {
    static var root = URL(fileURLWithPath: "/unused")
    static var scenario = ""
    static var generation = 0
    nonisolated static func route(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.scheme = "http"; parts.host = "127.0.0.1"; parts.port = Int(CommandLine.arguments[2])!
        return parts.url!
    }
}

@main @MainActor struct ManagerChecks {
    static func require(_ value: Bool, _ message: String) throws { if !value { throw StreamFailure("CHECK FAILED: " + message) } }
    static func until(_ message: String, _ test: () -> Bool) async throws {
        for _ in 0..<2000 { if test() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw StreamFailure("Timed out: " + message)
    }
    static func main() async throws {
        for scenario in ["transient", "expiry", "rotated-key", "exhausted", "exhausted-relaunch", "relaunch", "ranges", "ranges-ignored", "complete206", "partial", "partial-restart", "partial-relaunch", "partial-expiry"] {
            DownloadHarness.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(scenario)
            DownloadHarness.scenario = scenario; DownloadHarness.generation = 0
            UIApplication.shared.applicationState = .active
            var manager: DownloadManager? = DownloadManager()
            try await until("restore") { manager?.isRestoring == false }
            let id = try manager!.enqueue(PlaybackRequest(item: MediaItem(tmdbID: 1, mediaType: .movie, title: scenario)))
            try await until("early exact HEAD total") { manager?.records.first?.bytesExpected != nil }
            let early = manager!.records[0]
            let expected = scenario.hasPrefix("ranges") ? 456 : (scenario == "transient" ? 90 : 12) * 752 + 16
            try require(early.bytesExpected == Int64(expected) && !early.bytesExpectedIsEstimate, "exact total available before all segments finish")
            var encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(early)) as! [String: Any]
            encoded.removeValue(forKey: "bytesExpectedIsEstimate")
            let legacy = try JSONDecoder().decode(DownloadRecord.self, from: JSONSerialization.data(withJSONObject: encoded))
            try require(!legacy.bytesExpectedIsEstimate, "old record defaults estimate flag to false")
            var estimated = early; estimated.bytesExpectedIsEstimate = true
            let restored = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(estimated))
            try require(restored.bytesExpectedIsEstimate, "estimate flag survives persistence")
            if scenario == "partial-relaunch" {
                try await until("saved partial segment") { (manager?.partialBytesForChecks ?? 0) > 0 }
                manager!.pause(id); manager = nil
                manager = DownloadManager()
                try await until("partial restore") { manager?.isRestoring == false }
                try require(manager!.partialBytesForChecks == 376, "restore partial prefix on relaunch")
                manager!.resume(id)
            }
            if ["expiry", "rotated-key", "relaunch"].contains(scenario) {
                try await until("initial partial progress") { (manager?.records.first?.filesCompleted ?? 0) >= 3 }
                UIApplication.shared.applicationState = .background
                try await until("parked expired link") { manager?.records.first?.state == .queued }
                try require(manager!.records[0].filesCompleted > 0 && manager!.records[0].error == nil, "background auth expiry keeps partial progress without failed state")
                if scenario == "relaunch" {
                    manager = nil
                    UIApplication.shared.applicationState = .active
                    manager = DownloadManager()
                } else {
                    UIApplication.shared.applicationState = .active
                    manager!.processQueue()
                }
            }
            if scenario.hasPrefix("exhausted") {
                try await until("retry exhaustion") { manager?.records.first?.state == .failed }
                try require(manager!.records[0].filesCompleted > 0, "failure must preserve completed resources")
                if scenario == "exhausted-relaunch" {
                    manager = nil; manager = DownloadManager()
                    try await until("failed record restore") { manager?.isRestoring == false }
                }
                let url = DownloadHarness.route(URL(string: "https://fixture.example/control?scenario=\(scenario)")!)
                _ = try await StreamHTTP.load(URLRequest(url: url))
                manager!.retry(id)
            }
            var peak = 0
            for _ in 0..<2000 {
                peak = max(peak, manager!.taskCountForChecks)
                if manager!.records[0].state == .completed { break }
                if manager!.records[0].state == .failed { throw StreamFailure(manager!.records[0].error ?? "failed") }
                try await Task.sleep(for: .milliseconds(10))
            }
            try require(manager!.records[0].state == .completed, "\(scenario) completes")
            try require(manager!.records[0].bytesExpected == manager!.records[0].bytesReceived && !manager!.records[0].bytesExpectedIsEstimate, "completed total is exact")
            if scenario.hasPrefix("ranges") {
                try require(manager!.records[0].bytesReceived == 456, "saved byte ranges contain only declared bytes")
                let record = manager!.records[0]
                let directory = DownloadHarness.root.appendingPathComponent(id.uuidString).appendingPathComponent(record.attempt.uuidString)
                let body = try Data(contentsOf: directory.appendingPathComponent("file3.mp4"))
                try require(body == Data((252..<440).map { UInt8($0 % 256) }), "implicit byte range fetched and rebased correctly")
            }
            if scenario.hasPrefix("partial") || scenario == "complete206" {
                let record = manager!.records[0]
                let directory = DownloadHarness.root.appendingPathComponent(id.uuidString).appendingPathComponent(record.attempt.uuidString)
                let body = try Data(contentsOf: directory.appendingPathComponent("file9.ts"))
                let expected = scenario == "partial-restart" ? Data(repeating: 0x66, count: 752) : Data((0..<752).map { UInt8($0 % 256) })
                try require(body == expected, "resumed segment has exactly the expected bytes")
                try require(manager!.partialBytesForChecks == 0, "completed resource clears partial state")
            }
            try require(manager!.records[0].progress == 1 && manager!.records[0].audioLanguage == "es", "completion progress and original film audio")
            try require(peak <= 32, "batch stays bounded")
            print("PASS: actual DownloadManager \(scenario), resolutions=\(DownloadHarness.generation), peakQueued=\(peak), files=\(manager!.records[0].filesCompleted)")
            manager = nil
        }
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("via HEAD") }, "size method is logged")
        try require(RemoteLog.entries.contains { $0.0 == "warning" && $0.1.contains("retry 1/3") }, "retry warning is logged")
        try require(RemoteLog.entries.contains { $0.0 == "warning" && $0.1.contains("expired link") }, "expired source refresh is logged")
        try require(RemoteLog.entries.contains { $0.0 == "error" && $0.2 != nil }, "terminal failure includes diagnostics")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("resumed file9.ts from byte offset 376") }, "segment resume offset logged")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("restarted file9.ts from byte offset 0") }, "full-body restart logged")
        print("PASS: early HEAD totals, legacy record decoding, exact completion, and RemoteLog diagnostics")
    }
}
