import Foundation
import Observation
import UIKit

enum DownloadQuality: Int, Codable, CaseIterable, Sendable {
    case p360 = 360, p480 = 480, p720 = 720, p1080 = 1080
}

struct DownloadOptions: Codable, Sendable {
    var quality: DownloadQuality = .p720
    /// nil prefers the original language for Korean/Japanese titles and English otherwise.
    var audioLanguage: String? = nil
    var includeEnglishSubtitles = true
    var allowsCellular = false
}

struct DownloadRecord: Identifiable, Codable, Sendable {
    enum State: String, Codable, Sendable {
        case queued, preparing, downloading, paused, completed, failed, cancelled
    }
    struct Subtitle: Codable, Sendable {
        let filename: String
        let language: String
        let label: String
    }
    let id: UUID
    let item: MediaItem
    let season: Int?
    let episode: Int?
    let createdAt: Date
    var options: DownloadOptions
    var state: State = .queued
    var provider: String?
    var height: Int?
    var audioLanguage = "en"
    var duration: Double = 0
    var progress: Double = 0
    var bytesReceived: Int64 = 0
    var bytesExpected: Int64?
    var filesCompleted = 0
    var filesExpected = 0
    var error: String?
    var warnings: [String] = []
    var completedAt: Date?
    /// Changes on retry, preventing late callbacks from reviving a deleted/cancelled attempt.
    var attempt = UUID()
    var entry: String?
    var hls = false
    var subtitles: [Subtitle] = []
    var title: String {
        if let season, let episode { return "\(item.title) · S\(season) E\(episode)" }; return item.title
    }
    var request: PlaybackRequest { PlaybackRequest(item: item, season: season, episode: episode) }
    func matches(_ request: PlaybackRequest) -> Bool {
        item.id == request.item.id && season == (item.mediaType == .tv ? request.season ?? 1 : nil)
            && episode == (item.mediaType == .tv ? request.episode ?? 1 : nil)
    }
}

/// UI contract: observe `records`, call enqueue/pause/resume/retry/cancel/remove.
/// One title at a time and four background file tasks keep memory and connections bounded.
/// Preparation needs the app running; already scheduled transfers are owned by iOS.
@MainActor @Observable final class DownloadManager {
    static let shared = DownloadManager()
    static let sessionIdentifier = "com.velvet.media-downloads.v1"
    private(set) var records: [DownloadRecord] = []
    private(set) var storageError: String?
    private(set) var isRestoring = true

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let bridge: DownloadDelegate
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var plans: [UUID: DownloadPlan] = [:]
    @ObservationIgnored private var finished: [UUID: [String: Int64]] = [:]
    @ObservationIgnored private var skipped: [UUID: Set<String>] = [:]
    @ObservationIgnored private var active: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var metrics: [String: (Int64, Int64)] = [:]
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var preparingID: UUID?
    @ObservationIgnored private var preparingAttempt: UUID?
    @ObservationIgnored private var restoration: Task<Void, Never>?
    @ObservationIgnored private var lastProgress: [UUID: Date] = [:]
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private var loadedRecords = true
    @ObservationIgnored private var lastCheckpoint = Date.distantPast

    private init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        bridge = DownloadDelegate(incoming: root.appendingPathComponent("Incoming", isDirectory: true))
        do {
            try Self.prepareDirectory(root)
            try Self.prepareDirectory(root.appendingPathComponent("Incoming", isDirectory: true))
            let url = root.appendingPathComponent("records.json")
            if FileManager.default.fileExists(atPath: url.path) { records = try JSONDecoder().decode([DownloadRecord].self, from: Data(contentsOf: url)) }
            // Snapshot before the background session can deliver any new temporary files.
            let stale = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Incoming"), includingPropertiesForKeys: nil)) ?? []
            Task.detached(priority: .utility) { for file in stale { try? FileManager.default.removeItem(at: file) } }
        } catch { loadedRecords = false; storageError = "Download storage could not be opened: \(error.localizedDescription)" }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 4; config.httpCookieStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        bridge.owner = self
        session = URLSession(configuration: config, delegate: bridge, delegateQueue: queue)
        restoration = Task { [weak self] in await self?.restore() }
    }

    @discardableResult func enqueue(_ request: PlaybackRequest, options: DownloadOptions = .init()) throws -> UUID {
        guard storageError == nil else { throw StreamFailure(storageError!) }
        guard request.item.mediaType != .tv || ((request.season ?? 1) >= 0 && (request.episode ?? 1) > 0) else { throw StreamFailure("Choose a valid episode to download.") }
        if let existing = records.first(where: { $0.matches(request) && ![.failed, .cancelled].contains($0.state) }) { return existing.id }
        let record = DownloadRecord(id: UUID(), item: request.item,
                                    season: request.item.mediaType == .tv ? request.season ?? 1 : nil,
                                    episode: request.item.mediaType == .tv ? request.episode ?? 1 : nil,
                                    createdAt: .now, options: options)
        records.insert(record, at: 0)
        do { try persist() } catch { records.removeAll { $0.id == record.id }; throw error }
        pump(); return record.id
    }

    func record(for request: PlaybackRequest) -> DownloadRecord? { records.first { $0.matches(request) && $0.state != .cancelled } }

    /// Called when the app becomes active; provider/WebView preparation waits for foreground.
    func processQueue() { pump() }

    func pause(_ id: UUID) {
        guard let i = index(id), [.queued, .preparing, .downloading].contains(records[i].state) else { return }
        records[i].state = .paused
        if preparingID == id { preparing?.cancel(); preparing = nil; preparingID = nil; preparingAttempt = nil }
        for (key, task) in active where key.hasPrefix(id.uuidString + "/") { task.suspend() }
        checkpoint(); pump()
    }

    func resume(_ id: UUID) {
        guard let i = index(id), records[i].state == .paused else { return }
        records[i].state = .queued; records[i].error = nil
        checkpoint(); pump()
    }

    /// Resolve new signed URLs. Old partial files are discarded rather than mixed with a new encode.
    func retry(_ id: UUID) {
        guard let i = index(id), [.failed, .cancelled].contains(records[i].state) else { return }
        stopTasks(id)
        let old = directory(records[i])
        records[i].attempt = UUID(); records[i].state = .queued; records[i].error = nil
        records[i].progress = 0; records[i].bytesReceived = 0; records[i].bytesExpected = nil
        records[i].filesCompleted = 0; records[i].filesExpected = 0; records[i].warnings = []
        records[i].entry = nil; records[i].subtitles = []; records[i].completedAt = nil
        plans[id] = nil; finished[id] = nil; skipped[id] = nil
        checkpoint(); discard(old); pump()
    }

    func cancel(_ id: UUID) {
        guard let i = index(id), records[i].state != .completed else { return }
        records[i].state = .cancelled; records[i].error = nil
        stopTasks(id); plans[id] = nil; finished[id] = nil; skipped[id] = nil
        lastProgress[id] = nil; checkpoint(); discard(directory(records[i])); pump()
    }

    func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        stopTasks(id); plans[id] = nil; finished[id] = nil; skipped[id] = nil
        let dir = root.appendingPathComponent(records[i].id.uuidString, isDirectory: true)
        records.remove(at: i); lastProgress[id] = nil; checkpoint(); discard(dir); pump()
    }

    /// Also exposed for a custom subtitle renderer; MP4 sidecars aren't native AVPlayer tracks.
    func subtitleURLs(for id: UUID) -> [(subtitle: DownloadRecord.Subtitle, url: URL)] {
        guard let i = index(id), records[i].state == .completed else { return [] }
        let record = records[i]
        return record.subtitles.compactMap { sub in
            guard let url = try? DownloadFiles.file(sub.filename, in: directory(record)), DownloadFiles.size(url) > 0 else { return nil }
            return (sub, url)
        }
    }

    func localURL(for id: UUID) -> URL? {
        guard let i = index(id), records[i].state == .completed, let entry = records[i].entry,
              let url = try? DownloadFiles.file(entry, in: directory(records[i])), DownloadFiles.size(url) > 0 else { return nil }
        return url
    }

    func offlinePlayback(for request: PlaybackRequest) async throws -> LocalPlayback? {
        await restoration?.value
        guard let record = records.first(where: { $0.matches(request) && $0.state == .completed }) else { return nil }
        guard let url = localURL(for: record.id) else {
            fail(record.id, message: "The downloaded file is missing. Download this title again."); return nil
        }
        if !record.hls {
            return LocalPlayback(url: url, provider: "Downloaded", qualityURLs: [:], preferredAudioLanguage: record.audioLanguage, relay: nil)
        }
        let relay = try MediaRelay(offlineDirectory: directory(record), entry: url.lastPathComponent)
        do {
            let started = try await relay.start(); try Task.checkCancellation()
            return LocalPlayback(url: started.url, provider: "Downloaded", qualityURLs: [:], preferredAudioLanguage: record.audioLanguage, relay: relay)
        } catch { relay.stop(); throw error }
    }

    func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else { completion(); return }
        backgroundCompletion = completion
        // Accessing shared recreates the original background session before handling its events.
    }

    private func restore() async {
        let tasks = await session.allTasks
        guard storageError == nil else { for task in tasks { task.cancel() }; isRestoring = false; return }
        for record in records where [.queued, .preparing, .downloading, .paused].contains(record.state) {
            let dir = directory(record)
            if let state = try? await Task.detached(priority: .utility, operation: {
                let plan = try JSONDecoder().decode(DownloadPlan.self, from: Data(contentsOf: dir.appendingPathComponent("plan.json")))
                var done: [String: Int64] = [:], omitted = Set<String>()
                for r in plan.resources {
                    let file = try DownloadFiles.file(r.name, in: dir)
                    let size = DownloadFiles.size(file)
                    if size > 0 { done[r.name] = size }
                    if r.optional && FileManager.default.fileExists(atPath: file.appendingPathExtension("skip").path) { omitted.insert(r.name) }
                }
                return (plan, done, omitted)
            }).value {
                guard let i = index(record.id), records[i].attempt == record.attempt,
                      [.queued, .preparing, .downloading, .paused].contains(records[i].state) else { continue }
                plans[record.id] = state.0; finished[record.id] = state.1; skipped[record.id] = state.2
            }
            if let i = index(record.id), [.queued, .preparing, .downloading].contains(records[i].state) { records[i].state = .queued }
        }
        for task in tasks {
            guard let task = task as? URLSessionDownloadTask, let token = task.taskDescription,
                  let (id, _, name) = identify(token), let i = index(id), plans[id] != nil,
                  finished[id]?[name] == nil, skipped[id]?.contains(name) != true,
                  [.queued, .paused].contains(records[i].state) else { task.cancel(); continue }
            active[token] = task
            // Choose one job after all old tasks have been reconciled.
            if task.state == .running { task.suspend() }
        }
        isRestoring = false; checkpoint(); pump()
    }

    private func pump() {
        guard !isRestoring, storageError == nil, preparingID == nil else { return }
        if let record = records.first(where: { $0.state == .downloading }) { schedule(record.id); return }
        guard let queued = records.reversed().first(where: { $0.state == .queued }), let i = index(queued.id) else { return }
        let next: DownloadRecord
        if plans[queued.id] == nil { records[i].attempt = UUID() }
        next = records[i]
        if plans[next.id] != nil { records[i].state = .downloading; schedule(next.id); return }
        guard UIApplication.shared.applicationState != .background else { return }
        records[i].state = .preparing; preparingID = next.id; preparingAttempt = next.attempt
        preparing = Task { [weak self] in
            guard let self else { return }
            do {
                let (media, source) = try await LocalPlayback.resolveSource(next.request)
                try Task.checkCancellation()
                let language = next.options.audioLanguage ?? (["ko", "ja"].contains(media.language) ? media.language : "en")
                let plan = try await DownloadPlanner().build(source: source, height: next.options.quality.rawValue, audioLanguage: language, subtitles: next.options.includeEnglishSubtitles)
                try Task.checkCancellation()
                let dir = self.directory(next)
                try await Task.detached(priority: .utility) {
                    try Self.prepareDirectory(dir)
                    for (name, text) in plan.playlists { try Data(text.utf8).write(to: DownloadFiles.file(name, in: dir), options: .atomic) }
                    try JSONEncoder().encode(plan).write(to: dir.appendingPathComponent("plan.json"), options: .atomic)
                }.value
                try Task.checkCancellation()
                guard let i = self.index(next.id), self.records[i].attempt == next.attempt, self.records[i].state == .preparing else { return }
                self.plans[next.id] = plan; self.finished[next.id] = [:]; self.skipped[next.id] = []
                self.records[i].state = .downloading; self.records[i].provider = source.provider
                self.records[i].height = plan.height; self.records[i].audioLanguage = language; self.records[i].duration = source.duration
                self.records[i].entry = plan.entry; self.records[i].hls = plan.hls; self.records[i].filesExpected = plan.resources.count
                self.records[i].subtitles = plan.subtitles.map { .init(filename: $0.name, language: $0.language, label: $0.label) }
                try self.persist()
            } catch {
                if Task.isCancelled { self.discard(self.directory(next)) }
                if !Task.isCancelled, self.records.first(where: { $0.id == next.id })?.state == .preparing { self.fail(next.id, message: Self.message(error)) }
            }
            if self.preparingID == next.id, self.preparingAttempt == next.attempt { self.preparingID = nil; self.preparingAttempt = nil; self.preparing = nil }
            self.pump()
        }
    }

    private func schedule(_ id: UUID) {
        guard let i = index(id), records[i].state == .downloading, let plan = plans[id] else { return }
        let record = records[i]
        for (token, task) in active where token.hasPrefix(id.uuidString + "/") && task.state == .suspended { task.resume() }
        let done = finished[id] ?? [:], omitted = skipped[id] ?? []
        if plan.resources.allSatisfy({ done[$0.name] != nil || omitted.contains($0.name) }) { complete(id); return }
        var slots = 4 - active.keys.filter { $0.hasPrefix(id.uuidString + "/") }.count
        for resource in plan.resources where done[resource.name] == nil && !omitted.contains(resource.name) {
            let token = token(record, resource.name)
            guard active[token] == nil else { continue }; guard slots > 0 else { break }
            var request = URLRequest(url: resource.url)
            request.allHTTPHeaderFields = resource.headers; request.allowsCellularAccess = record.options.allowsCellular
            request.setValue(StreamTools.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.downloadTask(with: request); task.taskDescription = token
            active[token] = task; task.resume(); slots -= 1
        }
        updateProgress(id, force: true)
    }

    private func complete(_ id: UUID) {
        guard let i = index(id), let plan = plans[id] else { return }
        records[i].state = .completed; records[i].completedAt = .now; records[i].progress = 1
        records[i].bytesReceived = (finished[id] ?? [:]).values.reduce(0, +); records[i].bytesExpected = records[i].bytesReceived
        records[i].filesCompleted = plan.resources.count; records[i].error = nil
        let omitted = skipped[id] ?? []; records[i].subtitles.removeAll { omitted.contains($0.filename) }
        checkpoint()
        // Purge signed URLs/cookies as soon as the permanent metadata is committed.
        if storageError == nil { try? FileManager.default.removeItem(at: directory(records[i]).appendingPathComponent("plan.json")) }
        plans[id] = nil; finished[id] = nil; skipped[id] = nil
        lastProgress[id] = nil
        pump()
    }

    fileprivate func downloaded(token: String, file: URL, status: Int) async {
        await restoration?.value
        guard let (id, _, name) = identify(token), let i = index(id), let resource = plans[id]?.resources.first(where: { $0.name == name }),
              [.queued, .paused, .downloading].contains(records[i].state) else { discard(file); return }
        let attempt = records[i].attempt, target = directory(records[i])
        do {
            guard status == 200 else { throw StreamFailure("The source rejected the download (HTTP \(status)). Retry to request a fresh link.") }
            let bytes = try await Task.detached(priority: .utility) {
                try DownloadFiles.validate(file, kind: resource.kind)
                return DownloadFiles.size(file)
            }.value
            guard let i = index(id), records[i].attempt == attempt, ![.cancelled, .failed].contains(records[i].state) else { discard(file); return }
            let destination = try DownloadFiles.file(name, in: target)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: file, to: destination)
            finished[id, default: [:]][name] = bytes
        } catch {
            discard(file)
            guard let i = index(id), records[i].attempt == attempt, ![.cancelled, .failed].contains(records[i].state) else { return }
            if resource.optional {
                skipped[id, default: []].insert(name)
                if let marker = try? DownloadFiles.file(name, in: target).appendingPathExtension("skip") { try? Data().write(to: marker) }
                records[i].warnings.append("English subtitles could not be saved.")
            } else { active[token] = nil; metrics[token] = nil; fail(id, message: Self.message(error)); pump(); return }
        }
        active[token] = nil; metrics[token] = nil
        updateProgress(id, force: true); checkpoint(force: false); pump()
    }

    fileprivate func transferFailed(token: String, message: String) async {
        await restoration?.value
        guard let (id, _, name) = identify(token), let i = index(id) else { return }
        active[token] = nil; metrics[token] = nil
        guard ![.paused, .cancelled, .failed, .completed].contains(records[i].state) else { return }
        if plans[id]?.resources.first(where: { $0.name == name })?.optional == true {
            skipped[id, default: []].insert(name)
            if let marker = try? DownloadFiles.file(name, in: directory(records[i])).appendingPathExtension("skip") { try? Data().write(to: marker) }
            records[i].warnings.append("English subtitles could not be saved.")
            checkpoint(force: false); pump(); return
        }
        fail(id, message: message); pump()
    }

    fileprivate func progressed(token: String, received: Int64, expected: Int64) {
        guard let (id, _, _) = identify(token), active[token] != nil else { return }
        metrics[token] = (received, expected); updateProgress(id)
    }

    fileprivate func finishedBackgroundEvents() async {
        await restoration?.value
        checkpoint()
        let completion = backgroundCompletion; backgroundCompletion = nil; completion?()
    }

    private func updateProgress(_ id: UUID, force: Bool = false) {
        guard let i = index(id), ![.completed, .cancelled, .failed].contains(records[i].state) else { return }
        if !force, Date.now.timeIntervalSince(lastProgress[id] ?? .distantPast) < 0.25 { return }
        lastProgress[id] = .now
        let done = finished[id] ?? [:], omitted = skipped[id] ?? []
        let running = metrics.filter { $0.key.hasPrefix(id.uuidString + "/") }.map(\.value)
        records[i].bytesReceived = done.values.reduce(0, +) + running.reduce(0) { $0 + $1.0 }
        records[i].filesCompleted = done.count + omitted.count
        let videoMetrics = plans[id]?.resources.first(where: { $0.kind == .video }).flatMap { metrics[token(records[i], $0.name)] }
        if plans[id]?.hls == false, let first = videoMetrics, first.1 > 0 {
            records[i].bytesExpected = first.1
            records[i].progress = min(0.999, Double(first.0) / Double(first.1))
        } else if plans[id]?.hls == false, let video = plans[id]?.resources.first(where: { $0.kind == .video }), done[video.name] != nil {
            records[i].progress = 0.999
        } else {
            let partial = running.reduce(0.0) { $0 + ($1.1 > 0 ? min(0.99, Double($1.0) / Double($1.1)) : 0) }
            records[i].progress = min(0.999, (Double(done.count + omitted.count) + partial) / Double(max(1, records[i].filesExpected)))
        }
    }

    private func fail(_ id: UUID, message: String) {
        guard let i = index(id) else { return }
        records[i].state = .failed; records[i].error = message; stopTasks(id); lastProgress[id] = nil; checkpoint()
    }
    private func stopTasks(_ id: UUID) {
        if preparingID == id { preparing?.cancel(); preparing = nil; preparingID = nil; preparingAttempt = nil }
        for key in Array(active.keys) where key.hasPrefix(id.uuidString + "/") { active.removeValue(forKey: key)?.cancel(); metrics[key] = nil }
    }
    private func token(_ record: DownloadRecord, _ name: String) -> String { "\(record.id.uuidString)/\(record.attempt.uuidString)/\(name)" }
    private func identify(_ token: String) -> (UUID, UUID, String)? {
        let parts = token.split(separator: "/"); guard parts.count == 3, let id = UUID(uuidString: String(parts[0])), let attempt = UUID(uuidString: String(parts[1])),
              let i = index(id), records[i].attempt == attempt else { return nil }
        return (id, attempt, String(parts[2]))
    }
    private func index(_ id: UUID) -> Int? { records.firstIndex { $0.id == id } }
    private func directory(_ record: DownloadRecord) -> URL { root.appendingPathComponent(record.id.uuidString, isDirectory: true).appendingPathComponent(record.attempt.uuidString, isDirectory: true) }
    private func persist() throws {
        guard loadedRecords else { throw StreamFailure(storageError ?? "Download metadata could not be read.") }
        try JSONEncoder().encode(records).write(to: root.appendingPathComponent("records.json"), options: .atomic)
    }
    private func checkpoint(force: Bool = true) {
        if !force, Date.now.timeIntervalSince(lastCheckpoint) < 2 { return }
        do { try persist(); storageError = nil; lastCheckpoint = .now } catch { storageError = "Download state could not be saved: \(error.localizedDescription)" }
    }
    private func discard(_ directory: URL) {
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
    }
    nonisolated private static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
    nonisolated private static func message(_ error: any Error) -> String {
        if let e = error as? StreamFailure { return e.message }
        if let e = error as? URLError, e.code == .cancelled { return "Download interrupted. Retry to request a fresh link." }
        if (error as NSError).code == NSFileWriteOutOfSpaceError { return "There is not enough storage for this download." }
        return "The download could not finish. Check your connection and storage, then retry."
    }
}

/// File callbacks run off the main thread. Move the temporary URL before returning to URLSession.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    @MainActor weak var owner: DownloadManager?
    private let incoming: URL
    /// Only accessed by the serial delegate queue. Completion waits for file validation/commit.
    private var delivery: Task<Void, Never>?
    private var lastProgress: [Int: Date] = [:]
    init(incoming: URL) { self.incoming = incoming }
    private func deliver(_ action: @escaping @MainActor @Sendable (DownloadManager) async -> Void) {
        let previous = delivery
        delivery = Task { @MainActor [weak self] in
            await previous?.value
            if let owner = self?.owner { await action(owner) }
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let token = downloadTask.taskDescription else { return }
        let stage = incoming.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: stage)
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            deliver { await $0.downloaded(token: token, file: stage, status: status) }
        } catch { deliver { await $0.transferFailed(token: token, message: "The downloaded file could not be saved. Check available storage.") } }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let token = downloadTask.taskDescription else { return }
        guard Date.now.timeIntervalSince(lastProgress[downloadTask.taskIdentifier] ?? .distantPast) >= 0.25 else { return }
        lastProgress[downloadTask.taskIdentifier] = .now
        deliver { $0.progressed(token: token, received: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lastProgress[task.taskIdentifier] = nil
        guard let error, let token = task.taskDescription else { return }
        let message = (error as? URLError)?.code == .notConnectedToInternet ? "No internet connection. Retry when connected." : "The transfer stopped. Retry to request a fresh download link."
        deliver { await $0.transferFailed(token: token, message: message) }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        deliver { await $0.finishedBackgroundEvents() }
    }
}

private extension URLSession {
    var allTasks: [URLSessionTask] { get async { await withCheckedContinuation { continuation in getAllTasks { continuation.resume(returning: $0) } } } }
}
