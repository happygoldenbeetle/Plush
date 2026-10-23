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
struct UIBackgroundTaskIdentifier: Hashable, Sendable {
    let rawValue: Int
    static let invalid = Self(rawValue: -1)
}
@MainActor final class UIApplication {
    enum State { case active, inactive, background }
    nonisolated static let willResignActiveNotification = Notification.Name("willResignActive")
    nonisolated static let didEnterBackgroundNotification = Notification.Name("didEnterBackground")
    nonisolated static let willEnterForegroundNotification = Notification.Name("willEnterForeground")
    static let shared = UIApplication()
    var applicationState = State.active
    var backgroundTimeRemaining: Double = 60
    var grantsBackgroundTime = true
    var backgroundTasksBegun = 0, backgroundTasksEnded = 0
    var assertions = Set<UIBackgroundTaskIdentifier>()
    func beginBackgroundTask(withName: String?, expirationHandler: (@Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
        guard grantsBackgroundTime else { return .invalid }
        backgroundTasksBegun += 1
        let id = UIBackgroundTaskIdentifier(rawValue: backgroundTasksBegun)
        assertions.insert(id); return id
    }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {
        precondition(assertions.remove(id) != nil, "background assertion ended twice")
        backgroundTasksEnded += 1
    }
}
struct LocalPlayback: Sendable {
    let url: URL; let provider: String; let qualityURLs: [Int: URL]; let preferredAudioLanguage: String; let relay: MediaRelay?
    @MainActor static func resolveSource(_ request: PlaybackRequest, provider: String? = nil) async throws -> (StreamMedia, StreamSource) {
        DownloadHarness.generation += 1
        let gen = DownloadHarness.generation, scenario = DownloadHarness.scenario
        let base = "https://fixture.example/"
        if scenario.hasPrefix("mp4-") {
            let media = StreamMedia(type: "movie", id: 1, title: request.item.title, aliases: [], year: 2020, language: "en", countries: [], anime: false, season: 1, episode: 1)
            return (media, StreamSource(provider: "Fixture", url: URL(string: base + "progressive.mp4?scenario=\(scenario)")!, hls: false, headers: [:], duration: 540))
        }
        var master = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(base)key.bin?scenario=\(scenario)&token=\(gen)\"\n"
        if scenario.hasPrefix("ranges") {
            let shared = "\(base)shared.mp4?scenario=\(scenario)&token=\(gen)"
            master += "#EXT-X-MAP:URI=\"\(shared)\",BYTERANGE=\"64@0\"\n#EXTINF:6,\n#EXT-X-BYTERANGE:188@64\n\(shared)\n#EXTINF:6,\n#EXT-X-BYTERANGE:188\n\(shared)\n"
        } else {
            let count = scenario == "prefill" ? 700 : (scenario == "transient" || scenario == "growing" ? 90 : 12)
            for i in 0..<count { master += "#EXTINF:6,\n\(base)seg\(i).ts?scenario=\(scenario)&token=\(gen)\n" }
        }
        master += "#EXT-X-ENDLIST\n"
        let media = StreamMedia(type: "movie", id: 1, title: request.item.title, aliases: [], year: 2020, language: "es", countries: [], anime: false, season: 1, episode: 1)
        return (media, StreamSource(provider: "Fixture", url: URL(string: base + "index.m3u8")!, hls: true, headers: [:], master: master, duration: 540))
    }
}
final class MediaRelay: @unchecked Sendable {
    struct Started { var url: URL }
    let download: DownloadPlayback?
    let offlineURL: URL?
    init(offlineDirectory: URL, entry: String) throws { download = nil; offlineURL = offlineDirectory.appendingPathComponent(entry) }
    init(download: DownloadPlayback) throws { self.download = download; offlineURL = nil }
    func start() async throws -> Started { Started(url: offlineURL ?? URL(fileURLWithPath: "/unused")) }
    func stop() { download?.close() }
}
@MainActor enum DownloadHarness {
    static var root = URL(fileURLWithPath: "/unused")
    static var scenario = ""
    static var generation = 0
    static var progressPublications = 0
    nonisolated static func route(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.scheme = "http"; parts.host = "127.0.0.1"; parts.port = Int(CommandLine.arguments[2])!
        return parts.url!
    }
}

@MainActor final class DownloadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting = false
    func wait() async { await withCheckedContinuation { continuation = $0; waiting = true } }
    func open() { continuation?.resume(); continuation = nil }
}

@main @MainActor struct ManagerChecks {
    static func require(_ value: Bool, _ message: String) throws { if !value { throw StreamFailure("CHECK FAILED: " + message) } }
    static func until(_ message: String, _ test: () -> Bool) async throws {
        for _ in 0..<2000 { if test() { return }; try await Task.sleep(for: .milliseconds(10)) }
        let details = RemoteLog.entries.suffix(15).map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        try? FileHandle.standardError.write(contentsOf: Data("Scenario: \(DownloadHarness.scenario)\n\(details)\n".utf8))
        throw StreamFailure("Timed out: " + message)
    }
    static func main() async throws {
        try await documentsRecoveryChecks()
        if CommandLine.arguments.contains("--documents-only") { return }
        for scenario in ["transient", "expiry", "rotated-key", "exhausted", "exhausted-relaunch", "relaunch", "ranges", "ranges-ignored", "complete206", "partial", "partial-restart", "partial-relaunch", "partial-expiry", "growing"] {
            DownloadHarness.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(scenario)
            DownloadHarness.scenario = scenario; DownloadHarness.generation = 0
            UIApplication.shared.applicationState = .active
            var manager: DownloadManager? = DownloadManager()
            try await until("restore") { manager?.isRestoring == false }
            let id = try manager!.enqueue(PlaybackRequest(item: MediaItem(tmdbID: 1, mediaType: .movie, title: scenario)))
            try await until("early exact HEAD total") { manager?.records.first?.bytesExpected != nil }
            let early = manager!.records[0]
            let expected = scenario.hasPrefix("ranges") ? 456 : (scenario == "transient" || scenario == "growing" ? 90 : 12) * 752 + 16
            try require(early.bytesExpected == Int64(expected) && !early.bytesExpectedIsEstimate, "exact total available before all segments finish")
            var encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(early)) as! [String: Any]
            encoded.removeValue(forKey: "bytesExpectedIsEstimate")
            encoded.removeValue(forKey: "playableSeconds")
            let legacy = try JSONDecoder().decode(DownloadRecord.self, from: JSONSerialization.data(withJSONObject: encoded))
            try require(!legacy.bytesExpectedIsEstimate, "old record defaults estimate flag to false")
            try require(legacy.playableSeconds == 0, "old record defaults playable seconds to zero")
            var estimated = early; estimated.bytesExpectedIsEstimate = true
            let restored = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(estimated))
            try require(restored.bytesExpectedIsEstimate, "estimate flag survives persistence")
            var partialPlayback: LocalPlayback?, initialPlaylist: Data?
            if scenario == "growing" {
                try await until("contiguous playable prefix") { (manager?.records[0].playableSeconds ?? 0) >= 6 }
                manager!.pause(id)
                partialPlayback = try await manager!.offlinePlayback(for: PlaybackRequest(item: early.item))
                let lease = partialPlayback?.relay?.download
                try require(lease != nil, "paused download supplies native partial playback")
                initialPlaylist = lease!.document("index.m3u8")
                let text = String(decoding: initialPlaylist!, as: UTF8.self)
                try require(text.contains("PLAYLIST-TYPE:EVENT") && !text.contains("ENDLIST"), "initial playlist grows and does not signal EOF")
                for line in text.split(separator: "\n") where !line.hasPrefix("#") {
                    try require(lease!.file(String(line)) != nil, "every advertised segment has a saved file")
                }
                manager!.resume(id)
            }
            if scenario == "partial-relaunch" {
                try await until("saved partial segment") { (manager?.partialBytesForChecks ?? 0) > 0 }
                manager!.pause(id); manager = nil
                manager = DownloadManager()
                try await until("partial restore") { manager?.isRestoring == false }
                try require(manager!.partialBytesForChecks == 376, "restore partial prefix on relaunch")
                manager!.resume(id)
            }
            if ["expiry", "rotated-key", "relaunch"].contains(scenario) {
                try await until("initial committed files") { (manager?.finishedCountForChecks ?? 0) >= 3 }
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
            if scenario == "growing" {
                let lease = partialPlayback!.relay!.download!
                let final = lease.document("index.m3u8")!
                try require(final.starts(with: initialPlaylist!) && String(decoding: final, as: UTF8.self).hasSuffix("#EXT-X-ENDLIST\n"), "same playback lease grows then receives ENDLIST")
                try require(manager!.records[0].playableSeconds == 540, "completed ready duration is persisted")
                let pinned = lease.file("file1.ts")!.url
                manager!.remove(id)
                try require(FileManager.default.fileExists(atPath: pinned.path), "active player keeps advertised files after record removal")
                partialPlayback!.relay!.stop()
                try require(!FileManager.default.fileExists(atPath: pinned.path), "closing playback releases linked files")
                print("PASS: actual DownloadManager paused playback, EVENT growth, completion, legacy duration, removal and cleanup")
                manager = nil; continue
            }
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
            try require(peak <= 32, "foreground batch stays bounded")
            print("PASS: actual DownloadManager \(scenario), resolutions=\(DownloadHarness.generation), peakQueued=\(peak), files=\(manager!.records[0].filesCompleted)")
            manager = nil
        }
        for scenario in ["mp4-front", "mp4-tail"] {
            DownloadHarness.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(scenario)
            DownloadHarness.scenario = scenario; DownloadHarness.generation = 0
            let manager = DownloadManager()
            try await until("MP4 restore") { !manager.isRestoring }
            let request = PlaybackRequest(item: MediaItem(tmdbID: 2, mediaType: .movie, title: scenario))
            let id = try manager.enqueue(request)
            try await until("MP4 saved prefix") { manager.partialBytesForChecks > 0 }
            manager.pause(id)
            let playback = try await manager.offlinePlayback(for: request)
            try require((playback != nil) == (scenario == "mp4-front"), "partial MP4 only plays with front moov")
            if let lease = playback?.relay?.download {
                let before = lease.file("file0.mp4")!
                try require(before.available < before.total && !before.complete, "partial MP4 relay advertises real total without EOF")
            }
            manager.resume(id)
            try await until("MP4 completed") { manager.records[0].state == .completed }
            if let lease = playback?.relay?.download {
                try require(lease.file("file0.mp4")!.complete && lease.file("file0.mp4")!.available == 1060, "active MP4 lease receives remaining bytes")
                playback!.relay!.stop()
            }
            print("PASS: actual DownloadManager \(scenario), safe progressive playback or online fallback")
        }
        DownloadHarness.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("prefill")
        DownloadHarness.scenario = "prefill"; DownloadHarness.generation = 0
        UIApplication.shared.applicationState = .active
        let manager = DownloadManager()
        try await until("prefill restore") { !manager.isRestoring }
        let id = try manager.enqueue(PlaybackRequest(item: MediaItem(tmdbID: 3, mediaType: .movie, title: "prefill")))
        try await until("foreground batch") { manager.records[0].state == .downloading }
        try require(manager.taskCountForChecks <= 32, "foreground starts with ordered 32-task window")
        let gate = DownloadGate(); manager.holdDeliveryForChecks(gate)
        try await until("hold delegate delivery") { gate.waiting }
        UIApplication.shared.applicationState = .inactive
        UIApplication.shared.grantsBackgroundTime = false
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try require(manager.taskCountForChecks <= 32 && UIApplication.shared.assertions.isEmpty, "denied background time preserves existing tasks")
        UIApplication.shared.grantsBackgroundTime = true
        UIApplication.shared.backgroundTimeRemaining = 0
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try require(manager.taskCountForChecks <= 32 && UIApplication.shared.assertions.isEmpty, "exhausted time stops prefill and ends the assertion")
        UIApplication.shared.backgroundTimeRemaining = 60
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try require(manager.taskCountForChecks == 500, "pre-suspension lifecycle queues 500 tasks before background")
        try require(UIApplication.shared.assertions.isEmpty && UIApplication.shared.backgroundTasksBegun == UIApplication.shared.backgroundTasksEnded, "background assertions end exactly once")
        UIApplication.shared.applicationState = .background
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await until("500 staged completions") { manager.pendingForChecks >= 500 }
        let before = manager.records[0].bytesReceived
        var backgroundFinished = 0, filesAtCompletion = 0
        manager.handleBackgroundEvents(identifier: DownloadManager.sessionIdentifier) {
            backgroundFinished += 1; filesAtCompletion = manager.finishedCountForChecks
        }
        DownloadHarness.progressPublications = 0
        let logStart = RemoteLog.entries.count
        UIApplication.shared.applicationState = .inactive
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        UIApplication.shared.applicationState = .active
        manager.processQueue()
        try require(manager.records[0].bytesReceived == before, "held backlog does not publish synthetic per-file progress")
        manager.finishBackgroundForChecks()
        gate.open()
        try await until("foreground batch published") { RemoteLog.entries.dropFirst(logStart).contains { $0.1.contains("returning to foreground:") } }
        try require(DownloadHarness.progressPublications == 1, "500 delivered completions publish progress once")
        try require(manager.records[0].filesCompleted >= 500 && manager.records[0].bytesReceived >= manager.committedBytesForChecks, "UI jumps to committed disk total")
        try require(manager.taskCountForChecks <= 32, "foreground refill returns to ordered 32-task window")
        try await until("UIKit completion after commits") { backgroundFinished == 1 }
        try require(filesAtCompletion >= 500 && backgroundFinished == 1, "background completion waits for committed files and fires once")
        try require(RemoteLog.entries.contains { $0.1.contains("background wake:") && $0.1.contains("500 completions delivered") }, "wake completion count logged")
        try require(RemoteLog.entries.contains { $0.1.contains("app entering background:") && $0.1.contains("500") }, "queued task count logged")
        UIApplication.shared.applicationState = .background
        var secondWakeFinished = false
        manager.handleBackgroundEvents(identifier: DownloadManager.sessionIdentifier) { secondWakeFinished = true }
        try require(manager.taskCountForChecks > 32 && manager.taskCountForChecks <= 500, "background wake fills a large batch in one go")
        manager.cancel(id)
        manager.finishBackgroundForChecks()
        try await until("second wake completion") { secondWakeFinished }
        print("PASS: 500-task foreground prefill, balanced execution assertions, staged backlog, single UI publication, foreground ordering, wake completion and lifecycle logs")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("via HEAD") }, "size method is logged")
        try require(RemoteLog.entries.contains { $0.0 == "warning" && $0.1.contains("retry 1/3") }, "retry warning is logged")
        try require(RemoteLog.entries.contains { $0.0 == "warning" && $0.1.contains("expired link") }, "expired source refresh is logged")
        try require(RemoteLog.entries.contains { $0.0 == "error" && $0.2 != nil }, "terminal failure includes diagnostics")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("resumed file9.ts from byte offset 376") }, "segment resume offset logged")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("restarted file9.ts from byte offset 0") }, "full-body restart logged")
        try require(RemoteLog.entries.contains { $0.0 == "info" && $0.1.contains("playing partial download (") && $0.1.contains("min ready") }, "partial playback readiness logged")
        print("PASS: early HEAD totals, legacy record decoding, exact completion, and RemoteLog diagnostics")
    }

    static func documentsRecoveryChecks() async throws {
        DownloadHarness.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("documents-recovery")
        DownloadHarness.scenario = "documents-recovery"; DownloadHarness.generation = 0
        let root = DownloadHarness.root, documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var records: [DownloadRecord] = [], locations: [DownloadLocation] = []
        for number in 0..<3 {
            let item = MediaItem(tmdbID: 101 + number, mediaType: .movie, title: "Saved title \(number)")
            var record = DownloadRecord(id: UUID(), item: item, season: nil, episode: nil, createdAt: .now, options: .init())
            record.state = number == 1 ? .failed : .completed
            record.error = number == 1 ? DownloadStorage.missingMessage : nil
            record.completedAt = .now; record.duration = 12
            let entry = number == 2 ? "Saved film 日本語.mp4" : "Saved title \(number).m3u8"
            record.entry = entry; record.hls = number != 2
            let components = ["Movies", "Saved title \(number) (2020)"]
            let folder = documents.appendingPathComponent(components.joined(separator: "/"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let contents: [String: String] = number == 2 ? [entry: "ftyp saved video"] :
                [entry: "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nvideo.m3u8\n",
                 "video.m3u8": "#EXTM3U\n#EXTINF:12,\nsegment.ts\n#EXT-X-ENDLIST\n", "segment.ts": "saved video"]
            for (name, text) in contents { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
            let location = DownloadLocation(components: components, entry: entry, files: contents.mapValues { Int64($0.utf8.count) })
            if number == 2 { record.savedLocation = location }
            let privateFolder = root.appendingPathComponent(record.id.uuidString)
            try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: true)
            try JSONEncoder().encode(DownloadPublication(attempt: record.attempt, location: location))
                .write(to: privateFolder.appendingPathComponent("publication.json"))
            records.append(record); locations.append(location)
        }
        try JSONEncoder().encode(records).write(to: root.appendingPathComponent("records.json"))
        let manager = DownloadManager()
        try await until("Documents receipt recovery") { !manager.isRestoring }
        try require(manager.records.allSatisfy { $0.state == .completed && $0.error == nil && $0.savedLocation != nil }, "completed and wrongly failed records reconnect to Documents")
        try require(DownloadHarness.generation == 0, "recovery never contacts a source or downloads media")
        for record in records {
            let url = manager.localURL(for: record.id)!
            try require(url.path.contains("/Documents/Movies/") && url.lastPathComponent == record.entry, "readable and Unicode entries use the published directory")
            let playback = try await manager.offlinePlayback(for: record.request)
            try require(playback?.provider == "Downloaded" && playback?.url == url, "HLS relay and MP4 playback use saved files")
        }
        let persisted = try JSONDecoder().decode([DownloadRecord].self, from: Data(contentsOf: root.appendingPathComponent("records.json")))
        try require(persisted.allSatisfy { $0.savedLocation != nil }, "recovered locations survive subsequent launches")
        try FileManager.default.removeItem(at: root.appendingPathComponent(records[2].id.uuidString).appendingPathComponent("publication.json"))
        let reopened = DownloadManager()
        try await until("reopen recovered locations") { !reopened.isRestoring }
        try require(reopened.localURL(for: records[2].id) == manager.localURL(for: records[2].id), "persisted location works after relaunch even without its recovery receipt")
        try require(DownloadHarness.generation == 0, "relaunch never resolves a provider")
        let receipt = root.appendingPathComponent(records[0].id.uuidString).appendingPathComponent("publication.json")
        try require(DownloadStorage.receipt(receipt, attempt: UUID()) == nil, "old receipts cannot revive a different retry attempt")
        let firstFolder = try DownloadStorage.directory(locations[0].components, documents: documents)
        try FileManager.default.removeItem(at: firstFolder.appendingPathComponent("segment.ts"))
        for _ in 0..<2 {
            do { _ = try await manager.offlinePlayback(for: records[0].request); throw StreamFailure("missing download silently fell back") }
            catch let error as StreamFailure { try require(error.message == DownloadStorage.missingMessage, "missing HLS dependency stays an offline error across repeated taps") }
        }
        let secondFolder = try DownloadStorage.directory(locations[1].components, documents: documents)
        let unrelated = secondFolder.appendingPathComponent("my-note.txt")
        try Data("preserve".utf8).write(to: unrelated)
        manager.remove(records[1].id)
        try await until("owned media removal") { !FileManager.default.fileExists(atPath: secondFolder.appendingPathComponent(locations[1].entry).path) }
        try require(FileManager.default.fileExists(atPath: unrelated.path), "deleting a recovered download preserves unrelated Files content")
        for components in [["Movies", ".."], ["Movies", "a/b"], ["Movies", "a\\b"], ["Movies", ""], ["Movies"]] {
            do { _ = try DownloadStorage.directory(components, documents: documents); throw StreamFailure("unsafe folder accepted") }
            catch let error as StreamFailure { try require(error.message != "unsafe folder accepted", "reject traversal in saved folders") }
        }
        let link = documents.appendingPathComponent("Movies/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        do { _ = try DownloadStorage.directory(["Movies", "link"], documents: documents); throw StreamFailure("symlink folder accepted") }
        catch let error as StreamFailure { try require(error.message != "symlink folder accepted", "reject a symlink Documents folder") }
        print("PASS: Documents receipt recovery, failed record repair, readable filenames, durable locations, no network fallback, owned-file removal and traversal protection")
    }
}
