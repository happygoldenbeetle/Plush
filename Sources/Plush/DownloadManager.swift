import Foundation
import Observation
import UIKit

enum DownloadQuality: Int, Codable, CaseIterable, Sendable {
    case p360 = 360, p480 = 480, p720 = 720, p1080 = 1080
}

struct DownloadOptions: Codable, Sendable {
    var quality: DownloadQuality = .p720
    /// nil prefers original audio for movies and Korean/Japanese shows, English otherwise.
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
    @DownloadEstimateFlag var bytesExpectedIsEstimate = false
    @DownloadReadySeconds fileprivate(set) var playableSeconds = 0.0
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
    var savedLocation: DownloadLocation?
    var savedEpisodeName: String?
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
/// One title at a time and a bounded batch of background tasks avoid unbounded daemon queues.
/// Preparation needs the app running; already scheduled transfers are owned by iOS.
@MainActor @Observable final class DownloadManager {
    static let shared = DownloadManager()
    static let sessionIdentifier = "com.plush.media-downloads.v1"
    private(set) var records: [DownloadRecord] = []
    private(set) var storageError: String?
    private(set) var isRestoring = true

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let documents: URL
    @ObservationIgnored private let bridge: DownloadDelegate
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var plans: [UUID: DownloadPlan] = [:]
    @ObservationIgnored private var finished: [UUID: [String: Int64]] = [:]
    @ObservationIgnored private var partialBytes: [UUID: [String: Int64]] = [:]
    @ObservationIgnored private var events: [UUID: DownloadEvent] = [:]
    @ObservationIgnored private var playbacks: [UUID: [WeakDownloadPlayback]] = [:]
    @ObservationIgnored private var skipped: [UUID: Set<String>] = [:]
    @ObservationIgnored private var active: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var metrics: [String: (Int64, Int64)] = [:]
    @ObservationIgnored private var recoveries: [UUID: DownloadRecovery] = [:]
    @ObservationIgnored private var sizingTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sizingTokens: [UUID: UUID] = [:]
    /// Downloads whose servers stopped giving lengths, so sizing isn't restarted on every batch.
    @ObservationIgnored private var sizingStalled: Set<UUID> = []
    /// Downloads whose files are still being measured; their rough total isn't shown meanwhile.
    private(set) var measuringSize: Set<UUID> = []
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var preparingID: UUID?
    @ObservationIgnored private var preparingAttempt: UUID?
    @ObservationIgnored private var restoration: Task<Void, Never>?
    @ObservationIgnored private var lastProgress: [UUID: Date] = [:]
    @ObservationIgnored private let backgroundEvents = DownloadBackgroundEvents()
    @ObservationIgnored private var refreshWake: Task<Void, Never>?
    private static let batchSize = 32
    private static let backgroundBatchSize = 500
    @ObservationIgnored private let lifecycle = DownloadLifecycleObservers()
    @ObservationIgnored private var backgroundDelivery = false
    @ObservationIgnored private var backgroundCompletions = 0
    @ObservationIgnored private var deliveredCompletions = 0
    @ObservationIgnored private var foregroundCatchUp: (started: Date, baseline: Int, fenceReached: Bool)?
    @ObservationIgnored private var dirtyProgress = Set<UUID>()
    @ObservationIgnored private var publishingDeliveryBatch = false
    @ObservationIgnored private var queueingBackgroundTasks = false
    @ObservationIgnored private var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var loadedRecords = true
    @ObservationIgnored private var lastCheckpoint = Date.distantPast

    private init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        bridge = DownloadDelegate(incoming: root.appendingPathComponent("Incoming", isDirectory: true), queue: queue)
        do {
            try Self.prepareDirectory(root)
            try Self.prepareDirectory(root.appendingPathComponent("Incoming", isDirectory: true))
            let url = root.appendingPathComponent("records.json")
            if FileManager.default.fileExists(atPath: url.path) { records = try JSONDecoder().decode([DownloadRecord].self, from: Data(contentsOf: url)) }
            for i in records.indices where records[i].state == .completed && records[i].playableSeconds == 0 { records[i].playableSeconds = records[i].duration }
            // Snapshot before the background session can deliver any new temporary files.
            let stale = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Incoming"), includingPropertiesForKeys: nil)) ?? []
            Task.detached(priority: .utility) { for file in stale { try? FileManager.default.removeItem(at: file) } }
        } catch { loadedRecords = false; storageError = "Download storage could not be opened: \(error.localizedDescription)" }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 4; config.httpCookieStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        bridge.owner = self
        session = URLSession(configuration: config, delegate: bridge, delegateQueue: queue)
        lifecycle.observe(UIApplication.willResignActiveNotification) { [weak self] in self?.prepareForBackground() }
        lifecycle.observe(UIApplication.didEnterBackgroundNotification) { [weak self] in
            guard let self else { return }
            self.prepareForBackground()
            RemoteLog.info("download", "app entering background: \(self.active.count) download tasks queued")
        }
        lifecycle.observe(UIApplication.willEnterForegroundNotification) { [weak self] in self?.beginForegroundCatchUp() }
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
    func processQueue() {
        if UIApplication.shared.applicationState != .background {
            for record in records where record.state == .queued && recoveries[record.id]?.waitingForForeground == true {
                recoveries[record.id]?.activate(); saveRecovery(record.id)
            }
        }
        pump()
    }

    func pause(_ id: UUID) {
        guard let i = index(id), [.queued, .preparing, .downloading].contains(records[i].state) else { return }
        records[i].state = .paused
        sizingTasks.removeValue(forKey: id)?.cancel()
        if preparingID == id { preparing?.cancel(); preparing = nil; preparingID = nil; preparingAttempt = nil }
        for (key, task) in active where key.hasPrefix(id.uuidString + "/") { task.suspend() }
        checkpoint(); pump()
    }

    func resume(_ id: UUID) {
        guard let i = index(id), records[i].state == .paused else { return }
        if UIApplication.shared.applicationState != .background { recoveries[id]?.activate(); saveRecovery(id) }
        records[i].state = .queued; records[i].error = nil
        checkpoint(); pump()
    }

    /// Explicit retry refreshes signed URLs and retains compatible, completed resources.
    func retry(_ id: UUID) {
        guard let i = index(id), [.failed, .cancelled].contains(records[i].state) else { return }
        stopTasks(id)
        if records[i].state == .failed, plans[id] != nil {
            recoveries[id] = DownloadRecovery(needsRefresh: true, waitingForForeground: UIApplication.shared.applicationState == .background)
            records[i].state = .queued; records[i].error = nil
            saveRecovery(id); checkpoint(); pump(); return
        }
        let old = directory(records[i])
        records[i].savedLocation = nil
        records[i].attempt = UUID(); records[i].state = .queued; records[i].error = nil
        records[i].progress = 0; records[i].bytesReceived = 0; records[i].bytesExpected = nil
        records[i].bytesExpectedIsEstimate = false
        records[i].playableSeconds = 0; events[id] = nil
        records[i].filesCompleted = 0; records[i].filesExpected = 0; records[i].warnings = []
        records[i].entry = nil; records[i].subtitles = []; records[i].completedAt = nil
        plans[id] = nil; finished[id] = nil; partialBytes[id] = nil; skipped[id] = nil
        recoveries[id] = nil
        checkpoint(); discard(old); pump()
    }

    func cancel(_ id: UUID) {
        guard let i = index(id), records[i].state != .completed else { return }
        records[i].state = .cancelled; records[i].error = nil
        records[i].playableSeconds = 0; events[id] = nil; playbacks[id] = nil
        stopTasks(id); plans[id] = nil; finished[id] = nil; partialBytes[id] = nil; skipped[id] = nil
        recoveries[id] = nil
        lastProgress[id] = nil; checkpoint(); discard(directory(records[i])); pump()
    }

    func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        stopTasks(id); plans[id] = nil; finished[id] = nil; partialBytes[id] = nil; skipped[id] = nil
        recoveries[id] = nil
        let dir = root.appendingPathComponent(records[i].id.uuidString, isDirectory: true)
        if let location = records[i].savedLocation {
            Task.detached(priority: .utility) { [documents] in DownloadStorage.remove(location, documents: documents) }
        }
        events[id] = nil; playbacks[id] = nil
        records.remove(at: i); lastProgress[id] = nil; checkpoint(); discard(dir); pump()
    }

    /// Also exposed for a custom subtitle renderer; MP4 sidecars aren't native AVPlayer tracks.
    func subtitleURLs(for id: UUID) -> [(subtitle: DownloadRecord.Subtitle, url: URL)] {
        guard let i = index(id), records[i].state == .completed else { return [] }
        let record = records[i]
        return record.subtitles.compactMap { sub in
            guard let folder = try? completedDirectory(record), let url = try? DownloadFiles.file(sub.filename, in: folder), DownloadFiles.size(url) > 0 else { return nil }
            return (sub, url)
        }
    }

    func localURL(for id: UUID) -> URL? {
        guard let i = index(id), records[i].state == .completed, let entry = records[i].entry,
              let folder = try? completedDirectory(records[i]),
              let url = try? DownloadFiles.file(entry, in: folder), DownloadFiles.size(url) > 0 else { return nil }
        return url
    }

    func offlinePlayback(for request: PlaybackRequest) async throws -> LocalPlayback? {
        await restoration?.value
        await recoverPublishedDownloads(request: request)
        let matching = records.filter { $0.matches(request) }
        if !matching.contains(where: { $0.state == .completed }), matching.contains(where: { $0.state == .failed && ($0.completedAt != nil || $0.savedLocation != nil || $0.error == DownloadStorage.missingMessage) }) {
            throw StreamFailure(DownloadStorage.missingMessage)
        }
        guard let record = matching.first(where: { $0.state == .completed }) ?? matching.first(where: { [.downloading, .paused].contains($0.state) }) else { return nil }
        if record.state != .completed {
            guard let plan = plans[record.id] else { return nil }
            if plan.hls, record.playableSeconds <= 0 { return nil }
            let saved = Set((finished[record.id] ?? [:]).keys), source = directory(record)
            let lease: DownloadPlayback
            do {
                lease = try await Task.detached(priority: .userInitiated) { try DownloadPlayback(plan: plan, finished: saved, source: source) }.value
            } catch {
                RemoteLog.warning("download", "\(record.title): partial playback is not ready", details: DownloadDiagnostics.error(error)); return nil
            }
            guard let i = index(record.id), records[i].attempt == record.attempt,
                  [.downloading, .paused, .completed].contains(records[i].state),
                  plan.hls || lease.file(plan.entry) != nil else { lease.close(); return nil }
            // Catch commits that happened while the initial hard links were being prepared.
            playbacks[record.id, default: []].removeAll { $0.value == nil }
            playbacks[record.id, default: []].append(.init(value: lease))
            do {
                _ = try await Task.detached { [done = Set((finished[record.id] ?? [:]).keys)] in
                    try lease.update(plan: plan, finished: done, source: source)
                }.value
            } catch { lease.close(); return nil }
            guard let current = index(record.id), records[current].attempt == record.attempt,
                  [.downloading, .paused, .completed].contains(records[current].state) else { lease.close(); return nil }
            if records[current].state == .completed { lease.finish() }
            let event = plan.hls ? events[record.id] ?? DownloadEvent(plan: plan) : nil
            let count = events[record.id] == nil ? event?.totalSegments : event?.readySegments
            let readySeconds = records[current].playableSeconds
            let relay = try MediaRelay(download: lease)
            do {
                let started = try await relay.start(); try Task.checkCancellation()
                let detail = plan.hls ? "\(count ?? 0) of \(event?.totalSegments ?? 0) segments, \(String(format: "%.1f", readySeconds / 60)) min ready" : "progressive MP4, \(lease.file(plan.entry)?.available ?? 0) bytes ready"
                RemoteLog.info("download", "\(record.title): playing partial download (\(detail))")
                return LocalPlayback(url: started.url, provider: "Downloaded", qualityURLs: [:], preferredAudioLanguage: record.audioLanguage, relay: relay)
            } catch { relay.stop(); throw error }
        }
        guard let url = localURL(for: record.id) else {
            fail(record.id, message: DownloadStorage.missingMessage,
                 details: "Saved entry: \(record.entry ?? "absent"); Documents location restored: \(record.savedLocation != nil); automatic streaming fallback blocked")
            throw StreamFailure(DownloadStorage.missingMessage)
        }
        if let location = record.savedLocation {
            do { try await Task.detached(priority: .userInitiated) { [documents] in try DownloadStorage.validate(location, documents: documents) }.value }
            catch {
                fail(record.id, message: DownloadStorage.missingMessage, details: DownloadDiagnostics.error(error))
                throw StreamFailure(DownloadStorage.missingMessage)
            }
        }
        if !record.hls {
            return LocalPlayback(url: url, provider: "Downloaded", qualityURLs: [:], preferredAudioLanguage: record.audioLanguage, relay: nil)
        }
        let relay = try MediaRelay(offlineDirectory: url.deletingLastPathComponent(), entry: url.lastPathComponent)
        do {
            let started = try await relay.start(); try Task.checkCancellation()
            return LocalPlayback(url: started.url, provider: "Downloaded", qualityURLs: [:], preferredAudioLanguage: record.audioLanguage, relay: relay)
        } catch { relay.stop(); throw error }
    }

    func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else { completion(); return }
        backgroundDelivery = true
        RemoteLog.info("download", "background wake: delivering download events (\(bridge.pendingCompletions) completions queued)")
        backgroundEvents.attach { [weak self] in self?.backgroundDelivery = false; completion() }
        pump(handlingWake: true)
        // Accessing shared recreates the original background session before handling its events.
    }

    private func prepareForBackground() {
        guard !isRestoring, records.contains(where: { $0.state == .downloading }), backgroundAssertion == .invalid else { return }
        // willResignActive runs before background discretionary scheduling applies. The
        // assertion only provides execution time; it does not change isDiscretionary rules.
        backgroundAssertion = UIApplication.shared.beginBackgroundTask(withName: "Queue download segments") { [weak self] in
            Task { @MainActor in self?.endBackgroundAssertion() }
        }
        guard backgroundAssertion != .invalid else {
            RemoteLog.warning("download", "background queue setup: execution time was not granted; \(active.count) tasks remain queued")
            return
        }
        queueingBackgroundTasks = true
        let before = active.count, deadline = Date.now.addingTimeInterval(2)
        for record in records where record.state == .downloading {
            schedule(record.id, limit: Self.backgroundBatchSize, deadline: deadline,
                     canComplete: !publishingDeliveryBatch && !backgroundDelivery && dirtyProgress.isEmpty)
        }
        queueingBackgroundTasks = false
        RemoteLog.info("download", "preparing background: \(active.count) download tasks queued (\(max(0, active.count - before)) added)")
        checkpoint(); endBackgroundAssertion()
    }
    private func endBackgroundAssertion() {
        guard backgroundAssertion != .invalid else { return }
        let identifier = backgroundAssertion; backgroundAssertion = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }
    private func beginForegroundCatchUp() {
        guard foregroundCatchUp == nil else { return }
        foregroundCatchUp = (.now, deliveredCompletions, false)
        bridge.fence { owner in
            owner.foregroundCatchUp?.fenceReached = true
            await owner.deliveriesDrained()
        }
    }

    private func restore() async {
        await recoverPublishedDownloads()
        let tasks = await session.allTasks
        guard storageError == nil else { for task in tasks { task.cancel() }; isRestoring = false; return }
        for record in records where [.queued, .preparing, .downloading, .paused, .failed].contains(record.state) {
            let dir = directory(record)
            if let state = try? await Task.detached(priority: .utility, operation: {
                let plan = try JSONDecoder().decode(DownloadPlan.self, from: Data(contentsOf: dir.appendingPathComponent("plan.json")))
                var done: [String: Int64] = [:], partial: [String: Int64] = [:], omitted = Set<String>()
                for r in plan.resources {
                    let file = try DownloadFiles.file(r.name, in: dir)
                    let size = DownloadFiles.size(file)
                    if size > 0 { done[r.name] = size }
                    if size == 0, let length = try? DownloadTransfer.savedLength(r, directory: dir), length > 0 {
                        partial[r.name] = length
                    }
                    if r.optional && FileManager.default.fileExists(atPath: file.appendingPathExtension("skip").path) { omitted.insert(r.name) }
                }
                let recovery = (try? JSONDecoder().decode(DownloadRecovery.self, from: Data(contentsOf: dir.appendingPathComponent("recovery.json")))) ?? DownloadRecovery()
                var event = DownloadEvent(plan: plan); event.advance(finished: Set(done.keys))
                return (plan, done, omitted, recovery, partial, event)
            }).value {
                guard let i = index(record.id), records[i].attempt == record.attempt,
                      [.queued, .preparing, .downloading, .paused, .failed].contains(records[i].state) else { continue }
                plans[record.id] = state.0; finished[record.id] = state.1; skipped[record.id] = state.2
                recoveries[record.id] = state.3
                partialBytes[record.id] = state.4
                events[record.id] = state.5; records[i].playableSeconds = state.0.hls ? state.5.playableSeconds : 0
            }
            if let i = index(record.id), [.queued, .preparing, .downloading].contains(records[i].state) { records[i].state = .queued }
        }
        let continuing = records.reversed().first { $0.state == .queued && plans[$0.id] != nil && recoveries[$0.id]?.needsRefresh != true && recoveries[$0.id]?.waitingForForeground != true }?.id
        for task in tasks {
            guard let task = task as? URLSessionDownloadTask, let token = task.taskDescription,
                  let (id, _, name) = identify(token), let i = index(id), plans[id] != nil,
                  finished[id]?[name] == nil, skipped[id]?.contains(name) != true,
                  [.queued, .paused].contains(records[i].state) else { task.cancel(); continue }
            guard recoveries[id]?.needsRefresh != true, recoveries[id]?.waitingForForeground != true else { task.cancel(); continue }
            active[token] = task
            // Don't suspend/restart the running batch simply because iOS relaunched the app.
            if (records[i].state == .paused || id != continuing), task.state == .running { task.suspend() }
        }
        isRestoring = false; checkpoint(); processQueue()
    }

    private func pump(deliveringBatch: Bool = false, handlingWake: Bool = false) {
        guard !isRestoring, storageError == nil, preparingID == nil else { return }
        guard !publishingDeliveryBatch || deliveringBatch else { return }
        guard !backgroundDelivery || deliveringBatch || handlingWake else { return }
        guard bridge.pendingCompletions == 0 || queueingBackgroundTasks else { return }
        if let record = records.first(where: { $0.state == .downloading }) { schedule(record.id); return }
        let background = UIApplication.shared.applicationState == .background
        guard let next = records.reversed().first(where: {
            $0.state == .queued && recoveries[$0.id]?.waitingForForeground != true && (!background || plans[$0.id] != nil && recoveries[$0.id]?.needsRefresh != true)
        }), let i = index(next.id) else { return }
        let recovering = recoveries[next.id]?.needsRefresh == true
        if plans[next.id] != nil && !recovering { records[i].state = .downloading; schedule(next.id); return }
        guard !background else { return }
        if let date = recoveries[next.id]?.refreshNotBefore, date > .now {
            refreshWake?.cancel()
            refreshWake = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) } catch { return }
                self?.pump()
            }
            return
        }
        let attempt = UUID(), previous = plans[next.id], saved = finished[next.id] ?? [:], omitted = skipped[next.id] ?? []
        let partial = partialBytes[next.id] ?? [:]
        let previousEvent = events[next.id]
        let oldRecovery = recoveries[next.id]
        records[i].state = .preparing; preparingID = next.id; preparingAttempt = attempt
        checkpoint()
        preparing = Task { [weak self] in
            guard let self else { return }
            var replacement = next; replacement.attempt = attempt
            let dir = self.directory(replacement), oldDirectory = self.directory(next)
            do {
                let (media, source) = try await LocalPlayback.resolveSource(next.request, provider: recovering ? next.provider : nil)
                try Task.checkCancellation()
                let language = recovering ? next.audioLanguage : DownloadRecovery.audioLanguage(type: media.type, original: media.language, override: next.options.audioLanguage)
                let rawPlan = try await DownloadPlanner().build(source: source, height: next.options.quality.rawValue, audioLanguage: language, subtitles: next.options.includeEnglishSubtitles)
                var sizedPlan = rawPlan
                if rawPlan.hls { sizedPlan.size = await DownloadSizer.measure(rawPlan, allowsCellular: next.options.allowsCellular) }
                let plan = sizedPlan
                try Task.checkCancellation()
                var reusable = recovering && source.provider == next.provider && previous.map { plan.canReuseFiles(from: $0) } == true
                if reusable { reusable = try await Self.keysUnchanged(plan: plan, saved: saved, directory: oldDirectory) }
                if previous != nil && !reusable {
                    let leases = (self.playbacks[next.id] ?? []).compactMap(\.value)
                    for lease in leases { lease.freeze() }
                    if !leases.isEmpty { RemoteLog.warning("download", "\(next.title): encoding or key changed; retaining the current player's saved prefix") }
                }
                let retained = reusable ? saved : [:], retainedSkipped = reusable ? omitted : []
                let retainedPartial = reusable ? partial : [:]
                let event = await Task.detached {
                    var event = DownloadEvent(plan: plan); event.advance(finished: Set(retained.keys)); return event
                }.value
                var recovery = self.recoveries[next.id] ?? DownloadRecovery()
                recovery.needsRefresh = false; recovery.waitingForForeground = false; recovery.refreshFailures = 0
                recovery.refreshNotBefore = nil; recovery.retries = [:]
                let savedRecovery = recovery
                try await Task.detached(priority: .utility) {
                    try Self.prepareDirectory(dir)
                    for name in retained.keys {
                        let old = try DownloadFiles.file(name, in: oldDirectory), new = try DownloadFiles.file(name, in: dir)
                        do { try FileManager.default.linkItem(at: old, to: new) } catch { try FileManager.default.copyItem(at: old, to: new) }
                    }
                    for resource in plan.resources where retainedPartial[resource.name] != nil {
                        let old = try DownloadTransfer.partial(resource, directory: oldDirectory)
                        let new = try DownloadTransfer.partial(resource, directory: dir)
                        do { try FileManager.default.linkItem(at: old, to: new) } catch { try FileManager.default.copyItem(at: old, to: new) }
                        try FileManager.default.copyItem(at: old.appendingPathExtension("size"), to: new.appendingPathExtension("size"))
                    }
                    for name in retainedSkipped { try Data().write(to: DownloadFiles.file(name, in: dir).appendingPathExtension("skip")) }
                    for (name, text) in plan.playlists { try Data(text.utf8).write(to: DownloadFiles.file(name, in: dir), options: .atomic) }
                    try JSONEncoder().encode(plan).write(to: dir.appendingPathComponent("plan.json"), options: .atomic)
                    try JSONEncoder().encode(savedRecovery).write(to: dir.appendingPathComponent("recovery.json"), options: .atomic)
                }.value
                try Task.checkCancellation()
                guard let i = self.index(next.id), self.records[i].attempt == next.attempt, self.preparingAttempt == attempt, self.records[i].state == .preparing else { self.discard(dir); return }
                self.plans[next.id] = plan; self.finished[next.id] = retained; self.skipped[next.id] = retainedSkipped; self.recoveries[next.id] = recovery
                self.partialBytes[next.id] = retainedPartial
                self.events[next.id] = event; self.records[i].playableSeconds = plan.hls ? event.playableSeconds : 0
                self.records[i].attempt = attempt
                self.records[i].state = .downloading; self.records[i].provider = source.provider
                self.records[i].height = plan.height; self.records[i].audioLanguage = language; self.records[i].duration = source.duration
                self.records[i].entry = plan.entry; self.records[i].hls = plan.hls; self.records[i].filesExpected = plan.resources.count
                self.records[i].bytesExpected = nil
                self.records[i].bytesExpectedIsEstimate = false
                self.records[i].subtitles = plan.subtitles.map { .init(filename: $0.name, language: $0.language, label: $0.label) }
                self.records[i].error = nil
                self.records[i].warnings.removeAll { $0.hasPrefix("Waiting for") }
                if recovering && !reusable && !saved.isEmpty { self.warn(next.id, "The source changed its encoding or encryption. Downloading the new version from the beginning.") }
                self.updateProgress(next.id, force: true)
                self.logSize(next.id)
                do { try self.persist() } catch {
                    self.records[i] = next; self.records[i].state = .preparing
                    self.plans[next.id] = previous; self.finished[next.id] = saved; self.skipped[next.id] = omitted; self.recoveries[next.id] = oldRecovery
                    self.partialBytes[next.id] = partial
                    self.events[next.id] = previousEvent
                    throw error
                }
                await self.refreshPlayback(next.id)
                self.discard(oldDirectory)
            } catch {
                self.discard(dir)
                if !Task.isCancelled, let i = self.index(next.id), self.preparingAttempt == attempt, self.records[i].state == .preparing {
                    let background = UIApplication.shared.applicationState == .background
                    if recovering || background {
                        RemoteLog.warning("download", "\(next.title): source refresh/preparation could not finish", details: DownloadDiagnostics.error(error))
                        self.recoveries[next.id, default: DownloadRecovery()].needsRefresh = recovering
                        self.recoveries[next.id, default: DownloadRecovery()].refreshFailures += 1
                        let count = self.recoveries[next.id]?.refreshFailures ?? 0
                        if background || count <= 3 {
                            self.records[i].state = .queued; self.records[i].error = nil
                            self.recoveries[next.id]?.waitingForForeground = background
                            self.recoveries[next.id]?.refreshNotBefore = Date.now.addingTimeInterval(min(30, pow(2, Double(count))))
                            if background { self.warn(next.id, "Waiting for Plush to reopen to refresh the download source.") }
                            self.saveRecovery(next.id); self.checkpoint()
                        } else { self.fail(next.id, message: Self.message(error), details: DownloadDiagnostics.error(error)) }
                    } else { self.fail(next.id, message: Self.message(error), details: DownloadDiagnostics.error(error)) }
                }
            }
            if self.preparingID == next.id, self.preparingAttempt == attempt { self.preparingID = nil; self.preparingAttempt = nil; self.preparing = nil }
            self.pump()
        }
    }

    private func schedule(_ id: UUID, limit: Int? = nil, deadline: Date? = nil, canComplete: Bool = true) {
        guard let i = index(id), records[i].state == .downloading, let plan = plans[id] else { return }
        ensureSize(id)
        let record = records[i]
        for (token, task) in active where token.hasPrefix(id.uuidString + "/") && task.state == .suspended { task.resume() }
        let done = finished[id] ?? [:], omitted = skipped[id] ?? []
        if plan.resources.allSatisfy({ done[$0.name] != nil || omitted.contains($0.name) }) {
            if canComplete { complete(id) }; return
        }
        let busy = Set(active.keys.compactMap { identify($0) }.filter { $0.0 == id }.map { $0.2 })
        let background = foregroundCatchUp == nil && UIApplication.shared.applicationState != .active && (UIApplication.shared.applicationState == .background || backgroundDelivery)
        let batch = limit ?? (background ? Self.backgroundBatchSize : Self.batchSize)
        var slots = batch - busy.count
        let ordered = (plan.hls ? events[id]?.orderedResources : nil) ?? plan.resources
        // A retry at the front must not let thousands of later segments race ahead.
        let window = ordered.drop(while: { done[$0.name] != nil || omitted.contains($0.name) }).prefix(batch)
        for resource in window where done[resource.name] == nil && !omitted.contains(resource.name) {
            if let deadline, Date.now >= deadline || UIApplication.shared.backgroundTimeRemaining < 1 { break }
            let token = token(record, resource.name)
            guard !busy.contains(resource.name) else { continue }; guard slots > 0 else { break }
            var request = resource.request(allowsCellular: record.options.allowsCellular)
            let saved = partialBytes[id]?[resource.name] ?? 0
            if saved > 0 {
                request.setValue(DownloadTransfer.requestRange(resource, saved: saved), forHTTPHeaderField: "Range")
            }
            let task = session.downloadTask(with: request); task.taskDescription = token
            task.earliestBeginDate = recoveries[id]?.retries[resource.name]?.notBefore
            active[token] = task; task.resume(); slots -= 1
            if saved > 0 { metrics[token] = (saved, resource.byteRange?.length ?? plan.size?.lengths[resource.name] ?? 0) }
        }
        updateProgress(id, force: true)
    }

    private func complete(_ id: UUID) {
        guard let i = index(id), let plan = plans[id] else { return }
        records[i].state = .completed; records[i].completedAt = .now; records[i].progress = 1
        records[i].bytesReceived = (finished[id] ?? [:]).values.reduce(0, +); records[i].bytesExpected = records[i].bytesReceived
        records[i].bytesExpectedIsEstimate = false
        records[i].playableSeconds = plan.hls ? events[id]?.playableSeconds ?? records[i].duration : records[i].duration
        for playback in playbacks[id] ?? [] { playback.value?.finish() }
        events[id] = nil; playbacks[id] = nil
        sizingTasks.removeValue(forKey: id)?.cancel()
        records[i].filesCompleted = plan.resources.count; records[i].error = nil
        let omitted = skipped[id] ?? []; records[i].subtitles.removeAll { omitted.contains($0.filename) }
        checkpoint()
        // Purge signed URLs/cookies as soon as the permanent metadata is committed.
        if storageError == nil {
            try? FileManager.default.removeItem(at: directory(records[i]).appendingPathComponent("plan.json"))
            try? FileManager.default.removeItem(at: directory(records[i]).appendingPathComponent("recovery.json"))
        }
        plans[id] = nil; finished[id] = nil; partialBytes[id] = nil; skipped[id] = nil
        recoveries[id] = nil
        lastProgress[id] = nil
        pump()
    }

    fileprivate func downloaded(token: String, file: URL, status: Int, retryAfter: TimeInterval? = nil, contentRange: String? = nil,
                                requestedRange: String? = nil, resumedOffset: Int64? = nil) async {
        await restoration?.value
        guard active[token] != nil, let (id, _, name) = identify(token), let i = index(id), let resource = plans[id]?.resources.first(where: { $0.name == name }),
              [.queued, .paused, .downloading].contains(records[i].state) else { discard(file); return }
        guard status == 200 || status == 206 else {
            discard(file); handleFailure(token: token, failure: DownloadFailure(status: status, retryAfter: retryAfter)); return
        }
        let attempt = records[i].attempt, target = directory(records[i])
        do {
            let result = try await Task.detached(priority: .utility) {
                let result = try DownloadTransfer.receive(file, resource: resource, directory: target, status: status,
                                                          contentRange: contentRange, requestedRange: requestedRange, resumedOffset: resumedOffset)
                if result.complete { try DownloadFiles.validate(file, kind: resource.kind) }
                return result
            }.value
            guard active[token] != nil, let i = index(id), records[i].attempt == attempt, ![.cancelled, .failed].contains(records[i].state) else { discard(file); return }
            if let offset = result.resumedFrom {
                RemoteLog.info("download", "\(records[i].title): resumed \(name) from byte offset \(offset); validated Content-Range \(contentRange ?? "")")
            } else if status == 200, (partialBytes[id]?[name] ?? 0) > 0 {
                RemoteLog.info("download", "\(records[i].title): restarted \(name) from byte offset 0; server returned full HTTP 200 body")
            }
            plans[id]?.size?.lengths[name] = result.expected
            if result.complete {
                let destination = try DownloadFiles.file(name, in: target)
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: file, to: destination)
                try? DownloadTransfer.removePartial(resource, directory: target)
                finished[id, default: [:]][name] = DownloadFiles.size(destination)
                partialBytes[id]?[name] = nil
                recoveries[id]?.succeeded(name)
            } else {
                partialBytes[id, default: [:]][name] = result.bytes
                discard(file)
            }
        } catch {
            discard(file)
            guard let i = index(id), records[i].attempt == attempt, ![.cancelled, .failed].contains(records[i].state) else { return }
            if resource.optional {
                skipped[id, default: []].insert(name)
                if let marker = try? DownloadFiles.file(name, in: target).appendingPathExtension("skip") { try? Data().write(to: marker) }
                records[i].warnings.append("English subtitles could not be saved.")
            } else { active[token] = nil; metrics[token] = nil; fail(id, message: Self.message(error), details: DownloadDiagnostics.error(error)); pump(); return }
        }
        active[token] = nil; metrics[token] = nil
        dirtyProgress.insert(id)
        updateProgress(id, force: true); checkpoint(force: false); pump()
    }

    fileprivate func transferFailed(token: String, failure: DownloadFailure) async {
        await restoration?.value
        handleFailure(token: token, failure: failure)
    }

    fileprivate func resumed(token: String, offset: Int64) {
        guard let (id, _, name) = identify(token), active[token] != nil, let i = index(id), offset > 0 else { return }
        RemoteLog.info("download", "\(records[i].title): URLSession resuming \(name) from byte offset \(offset)")
    }

    private func handleFailure(token: String, failure: DownloadFailure) {
        guard active[token] != nil, let (id, _, name) = identify(token), let i = index(id) else { return }
        active[token] = nil; metrics[token] = nil
        dirtyProgress.insert(id)
        guard ![.paused, .cancelled, .failed, .completed].contains(records[i].state) else { return }
        let optional = plans[id]?.resources.first(where: { $0.name == name })?.optional == true
        let background = UIApplication.shared.applicationState == .background
        let action = recoveries[id, default: DownloadRecovery()].receive(failure, resource: name, background: background)
        saveRecovery(id)
        if optional && (action == .fail || failure.expired) {
            skipped[id, default: []].insert(name)
            if let marker = try? DownloadFiles.file(name, in: directory(records[i])).appendingPathExtension("skip") { try? Data().write(to: marker) }
            // An optional caption failure doesn't require refreshing the movie's valid URL.
            recoveries[id]?.needsRefresh = false; recoveries[id]?.waitingForForeground = false
            warn(id, "English subtitles could not be saved.")
            saveRecovery(id)
            checkpoint(force: false); pump(); return
        }
        switch action {
        case .retry:
            let count = recoveries[id]?.retries[name]?.count ?? 0
            RemoteLog.warning("download", "\(records[i].title): retry \(count)/3 for \(name); \(failure.message)", details: failure.details)
            checkpoint(force: false)
        case .refresh, .waitForForeground:
            RemoteLog.warning("download", "\(records[i].title): \(failure.expired ? "expired link; refreshing source" : "transfer interrupted; waiting for foreground recovery")\(background ? " when Plush reopens" : "")", details: failure.details ?? failure.message)
            stopTasks(id)
            records[i].state = .queued; records[i].error = nil
            if background || action == .waitForForeground { warn(id, "Waiting for Plush to reopen or reconnect to continue the download.") }
            checkpoint()
        case .fail:
            fail(id, message: failure.message + " Automatic recovery could not finish. Retry to continue saved progress.", details: failure.details ?? failure.message)
        }
        pump()
    }

    fileprivate func progressed(token: String, received: Int64, expected: Int64, status: Int = 200, contentRange: String? = nil) {
        guard let (id, _, name) = identify(token), active[token] != nil else { return }
        let saved = status == 206 ? partialBytes[id]?[name] ?? 0 : 0
        if let range = plans[id]?.resources.first(where: { $0.name == name })?.byteRange {
            metrics[token] = (min(received + saved, range.length), range.length)
        } else {
            let length = status == 206 ? (try? DownloadTransfer.ContentRange(contentRange))?.total ?? expected : expected
            metrics[token] = (received + saved, length)
        }
        updateProgress(id)
    }

    fileprivate func finishedBackgroundEvents() async {
        await restoration?.value
        await publishDeliveredProgress(boundary: true)
        RemoteLog.info("download", "background wake: \(backgroundCompletions) completions delivered; \(active.count) download tasks queued")
        backgroundCompletions = 0
        checkpoint()
        backgroundEvents.didFinish()
    }

    fileprivate func completionDelivered() {
        deliveredCompletions += 1
        if backgroundDelivery || UIApplication.shared.applicationState == .background { backgroundCompletions += 1 }
    }
    fileprivate func deliveriesDrained() async {
        guard bridge.pendingCompletions == 0, !backgroundDelivery else { return }
        await publishDeliveredProgress()
    }
    private func publishDeliveredProgress(boundary: Bool = false) async {
        let ids = dirtyProgress
        publishingDeliveryBatch = true
        for id in ids {
            events[id]?.advance(finished: Set((finished[id] ?? [:]).keys))
            if let i = index(id) { records[i].playableSeconds = events[id]?.playableSeconds ?? 0 }
            await refreshPlayback(id)
        }
        publishingDeliveryBatch = false
        guard boundary || (bridge.pendingCompletions == 0 && (foregroundCatchUp?.fenceReached ?? true)) else { return }
        // Refill once at a delivery boundary; suppress schedule's own forced updates.
        publishingDeliveryBatch = true; pump(deliveringBatch: true); publishingDeliveryBatch = false
        let ready = dirtyProgress; dirtyProgress.removeAll()
        for id in ready { updateProgress(id, force: true, deliveredBatch: true) }
        if let catchUp = foregroundCatchUp, catchUp.fenceReached {
            let seconds = Date.now.timeIntervalSince(catchUp.started)
            RemoteLog.info("download", "returning to foreground: \(deliveredCompletions - catchUp.baseline) segment completions processed in \(String(format: "%.3f", seconds)) s")
            foregroundCatchUp = nil
        }
        if !ready.isEmpty { checkpoint() }
    }

    private func updateProgress(_ id: UUID, force: Bool = false, deliveredBatch: Bool = false) {
        guard let i = index(id), ![.completed, .cancelled, .failed].contains(records[i].state) else { return }
        if !deliveredBatch && (bridge.pendingCompletions > 0 || publishingDeliveryBatch || foregroundCatchUp != nil || backgroundDelivery) {
            dirtyProgress.insert(id); return
        }
        if !force, Date.now.timeIntervalSince(lastProgress[id] ?? .distantPast) < 0.25 { return }
        lastProgress[id] = .now
        let done = finished[id] ?? [:], omitted = skipped[id] ?? []
        let running = metrics.filter { $0.key.hasPrefix(id.uuidString + "/") }.map(\.value)
        let measured = Set(metrics.keys.compactMap { identify($0) }.filter { $0.0 == id }.map { $0.2 })
        let partial = (partialBytes[id] ?? [:]).filter { !measured.contains($0.key) && done[$0.key] == nil && !omitted.contains($0.key) }.values.reduce(0, +)
        records[i].bytesReceived = done.values.reduce(0, +) + partial + running.reduce(0) { $0 + $1.0 }
        records[i].filesCompleted = done.count + omitted.count
        if let plan = plans[id], plan.hls, let size = plan.size {
            let wasUnknown = records[i].bytesExpected == nil
            var observed = done
            for (key, metric) in metrics where metric.1 > 0 {
                if let (owner, _, name) = identify(key), owner == id, observed[name] == nil { observed[name] = metric.1 }
            }
            let total = size.total(plan: plan, observed: observed, skipped: omitted)
            records[i].bytesExpected = total.bytes
            records[i].bytesExpectedIsEstimate = total.estimate
            // A direct media playlist can lack both BANDWIDTH and HEAD lengths. Log once
            // when its first real response makes a total possible, not on each segment.
            if wasUnknown, total.bytes != nil, size.method == .observed { logSize(id) }
        }
        let videoName = plans[id]?.resources.first(where: { $0.kind == .video })?.name
        let videoMetrics = active.keys.first(where: { identify($0)?.0 == id && identify($0)?.2 == videoName }).flatMap { metrics[$0] }
        if plans[id]?.hls == false, let first = videoMetrics, first.1 > 0 {
            records[i].bytesExpected = first.1
            records[i].bytesExpectedIsEstimate = false
            records[i].progress = min(0.999, Double(first.0) / Double(first.1))
        } else if plans[id]?.hls == false, let video = plans[id]?.resources.first(where: { $0.kind == .video }), done[video.name] != nil {
            records[i].progress = 0.999
        } else {
            let partial = running.reduce(0.0) { $0 + ($1.1 > 0 ? min(0.99, Double($1.0) / Double($1.1)) : 0) }
            records[i].progress = min(0.999, (Double(done.count + omitted.count) + partial) / Double(max(1, records[i].filesExpected)))
        }
    }

    private func fail(_ id: UUID, message: String, details: String? = nil) {
        guard let i = index(id) else { return }
        RemoteLog.error("download", "\(records[i].title): \(message)", details: details ?? message)
        records[i].state = .failed; records[i].error = message; stopTasks(id); lastProgress[id] = nil; checkpoint()
    }
    private func stopTasks(_ id: UUID) {
        sizingTasks.removeValue(forKey: id)?.cancel()
        if preparingID == id { preparing?.cancel(); preparing = nil; preparingID = nil; preparingAttempt = nil }
        for key in Array(active.keys) where key.hasPrefix(id.uuidString + "/") { active.removeValue(forKey: key)?.cancel(); metrics[key] = nil }
    }
    private func token(_ record: DownloadRecord, _ name: String) -> String { "\(record.id.uuidString)/\(record.attempt.uuidString)/\(name)/\(UUID().uuidString)" }
    private func identify(_ token: String) -> (UUID, UUID, String)? {
        let parts = token.split(separator: "/"); guard [3, 4].contains(parts.count), let id = UUID(uuidString: String(parts[0])), let attempt = UUID(uuidString: String(parts[1])),
              let i = index(id), records[i].attempt == attempt else { return nil }
        return (id, attempt, String(parts[2]))
    }
    private func index(_ id: UUID) -> Int? { records.firstIndex { $0.id == id } }
    private func warn(_ id: UUID, _ message: String) {
        if let i = index(id), !records[i].warnings.contains(message) {
            records[i].warnings.append(message)
            RemoteLog.warning("download", "\(records[i].title): \(message)")
        }
    }
    private func refreshPlayback(_ id: UUID) async {
        playbacks[id]?.removeAll { $0.value == nil }
        let leases = (playbacks[id] ?? []).compactMap(\.value)
        guard !leases.isEmpty, let i = index(id), let plan = plans[id] else { return }
        let source = directory(records[i]), done = Set((finished[id] ?? [:]).keys), title = records[i].title
        do {
            let compatible = try await Task.detached(priority: .utility) {
                var compatible = true
                for lease in leases { if try !lease.update(plan: plan, finished: done, source: source) { compatible = false } }
                return compatible
            }.value
            if !compatible { RemoteLog.warning("download", "\(title): source changed; retaining the current player's saved prefix") }
        } catch { RemoteLog.warning("download", "\(title): partial playback update could not finish", details: DownloadDiagnostics.error(error)) }
    }
    private func ensureSize(_ id: UUID) {
        guard sizingTasks[id] == nil, !sizingStalled.contains(id), let plan = plans[id], plan.hls,
              plan.size.map({ !DownloadSizer.complete($0, plan: plan) }) ?? true, let i = index(id) else { return }
        let attempt = records[i].attempt, directory = directory(records[i]), cellular = records[i].options.allowsCellular
        let token = UUID(); sizingTokens[id] = token
        sizingTasks[id] = Task { [weak self] in
            guard let self else { return }
            self.measuringSize.insert(id)
            defer {
                if self.sizingTokens[id] == token { self.sizingTasks[id] = nil; self.sizingTokens[id] = nil; self.measuringSize.remove(id) }
            }
            // A quick first look gives a total at once; later rounds keep asking for the remaining
            // files' lengths until every one is known and the total is exact.
            var size = await DownloadSizer.measure(plan, allowsCellular: cellular, known: plan.size?.lengths ?? [:])
            var round = 0
            while true {
                guard !Task.isCancelled, let i = self.index(id), self.records[i].attempt == attempt,
                      self.plans[id] != nil, ![.completed, .failed, .cancelled].contains(self.records[i].state) else { return }
                var updated = self.plans[id] ?? plan; updated.size = size; self.plans[id] = updated
                self.updateProgress(id, force: true); self.checkpoint()
                let saved = updated
                try? await Task.detached(priority: .utility) {
                    try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("plan.json"), options: .atomic)
                }.value
                let complete = DownloadSizer.complete(size, plan: plan)
                if round == 0 || complete { self.logSize(id, found: size.lengths.count, of: plan.resources.count) }
                if complete { return }
                // Finished files count as known, so they aren't asked about again.
                let known = size.lengths.merging(self.finished[id] ?? [:]) { found, _ in found }
                if plan.resources.allSatisfy({ known[$0.name] != nil }) {
                    // Finished files cover the rest: the total is exact.
                    size = DownloadSize(method: .head, lengths: known); continue
                }
                let next = await DownloadSizer.measure(plan, allowsCellular: cellular, budget: 20, known: known)
                round += 1
                if next.lengths.count <= known.count {
                    // The server stopped answering; the bitrate estimate stands, refined as files finish.
                    self.sizingStalled.insert(id)
                    self.logSize(id, found: known.count, of: plan.resources.count)
                    return
                }
                size = next
            }
        }
    }
    private func logSize(_ id: UUID, found: Int? = nil, of total: Int? = nil) {
        guard let i = index(id), let size = plans[id]?.size else { return }
        let bytes = records[i].bytesExpected.map { $0.formatted(.byteCount(style: .file)) } ?? "unknown until response headers arrive"
        let counted = found.flatMap { found in total.map { "; lengths known for \(found) of \($0) files" } } ?? ""
        RemoteLog.info("download", "\(records[i].title): size \(bytes) via \(size.method.rawValue)\(records[i].bytesExpectedIsEstimate ? " (estimate)" : "")\(counted)")
    }
    private func saveRecovery(_ id: UUID) {
        guard let i = index(id), let recovery = recoveries[id] else { return }
        do {
            let dir = directory(records[i]); try Self.prepareDirectory(dir)
            try JSONEncoder().encode(recovery).write(to: dir.appendingPathComponent("recovery.json"), options: .atomic)
        } catch { storageError = "Download recovery state could not be saved. Check available storage." }
    }
    nonisolated private static func keysUnchanged(plan: DownloadPlan, saved: [String: Int64], directory: URL) async throws -> Bool {
        for key in plan.resources where key.kind == .key {
            guard saved[key.name] == 16 else { return false }
            var request = URLRequest(url: key.url); request.allHTTPHeaderFields = key.headers
            let (bytes, _) = try await StreamHTTP.load(request, limit: 32)
            guard bytes.count == 16, bytes == (try Data(contentsOf: DownloadFiles.file(key.name, in: directory))) else { return false }
        }
        return true
    }
    private func directory(_ record: DownloadRecord) -> URL { root.appendingPathComponent(record.id.uuidString, isDirectory: true).appendingPathComponent(record.attempt.uuidString, isDirectory: true) }
    private func completedDirectory(_ record: DownloadRecord) throws -> URL {
        if let location = record.savedLocation { return try DownloadStorage.directory(location.components, documents: documents) }
        return directory(record)
    }

    /// Build 189 moved completed files into Documents. Intermediate builds discarded the
    /// optional metadata, but the private per-download publication receipt still identifies them.
    private func recoverPublishedDownloads(request: PlaybackRequest? = nil) async {
        guard loadedRecords else { return }
        for snapshot in records where snapshot.state != .cancelled && (request == nil || snapshot.matches(request!)) {
            let receipt = root.appendingPathComponent(snapshot.id.uuidString).appendingPathComponent("publication.json")
            let documents = documents
            do {
                let location = try await Task.detached(priority: .utility) {
                    guard let location = snapshot.savedLocation ?? DownloadStorage.receipt(receipt, attempt: snapshot.attempt) else { return nil as DownloadLocation? }
                    try DownloadStorage.validate(location, documents: documents)
                    return location
                }.value
                guard let location else {
                    if snapshot.completedAt != nil || snapshot.state == .completed {
                        RemoteLog.info("download", "\(snapshot.title): no saved Documents location or matching publication receipt; checking private download storage")
                    }
                    continue
                }
                guard let i = index(snapshot.id), records[i].attempt == snapshot.attempt,
                      records[i].state == snapshot.state else { continue }
                guard records[i].savedLocation != location || records[i].state != .completed || records[i].error != nil else { continue }
                records[i].savedLocation = location; records[i].entry = location.entry
                records[i].state = .completed; records[i].progress = 1; records[i].error = nil
                records[i].completedAt = records[i].completedAt ?? .now; records[i].playableSeconds = records[i].duration
                records[i].bytesReceived = location.files.values.reduce(0, +)
                records[i].bytesExpected = records[i].bytesReceived; records[i].bytesExpectedIsEstimate = false
                checkpoint()
                RemoteLog.info("download", "\(snapshot.title): reconnected saved download in Documents/\(location.components.joined(separator: "/")); no network download")
            } catch {
                RemoteLog.warning("download", "\(snapshot.title): saved Documents download could not be validated", details: DownloadDiagnostics.error(error))
            }
        }
    }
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
    private var resumedOffsets: [Int: Int64] = [:]
    private let queue: OperationQueue
    private let completions = DownloadPendingCompletions()
    var pendingCompletions: Int { completions.count }
    init(incoming: URL, queue: OperationQueue) { self.incoming = incoming; self.queue = queue }
    func fence(_ action: @escaping @MainActor @Sendable (DownloadManager) async -> Void) {
        queue.addBarrierBlock { [self] in deliver(action) }
    }
    private func deliver(terminal: Bool = false, _ action: @escaping @MainActor @Sendable (DownloadManager) async -> Void) {
        if terminal { completions.add() }
        let previous = delivery
        delivery = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            if let owner = self.owner {
                await action(owner)
                if terminal {
                    owner.completionDelivered()
                    if self.completions.finish() { await owner.deliveriesDrained() }
                }
            } else if terminal { _ = self.completions.finish() }
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let token = downloadTask.taskDescription else { return }
        let stage = incoming.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: stage)
            let response = downloadTask.response as? HTTPURLResponse
            let status = response?.statusCode ?? 0
            let retryAfter = DownloadRecovery.retryAfter(response?.value(forHTTPHeaderField: "Retry-After"))
            let contentRange = response?.value(forHTTPHeaderField: "Content-Range")
            let requestedRange = downloadTask.originalRequest?.value(forHTTPHeaderField: "Range")
            let resumedOffset = resumedOffsets[downloadTask.taskIdentifier]
            deliver(terminal: true) { await $0.downloaded(token: token, file: stage, status: status, retryAfter: retryAfter, contentRange: contentRange,
                                          requestedRange: requestedRange, resumedOffset: resumedOffset) }
        } catch {
            var failure = DownloadFailure(error: error)
            failure.detail = "The downloaded file could not be saved. Check available storage."
            let captured = failure
            deliver(terminal: true) { await $0.transferFailed(token: token, failure: captured) }
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let token = downloadTask.taskDescription else { return }
        guard let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, [200, 206].contains(status) else { return }
        guard Date.now.timeIntervalSince(lastProgress[downloadTask.taskIdentifier] ?? .distantPast) >= 0.25 else { return }
        lastProgress[downloadTask.taskIdentifier] = .now
        let contentRange = (downloadTask.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")
        deliver { $0.progressed(token: token, received: totalBytesWritten, expected: totalBytesExpectedToWrite, status: status, contentRange: contentRange) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        resumedOffsets[downloadTask.taskIdentifier] = fileOffset
        guard let token = downloadTask.taskDescription else { return }
        deliver { $0.resumed(token: token, offset: fileOffset) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lastProgress[task.taskIdentifier] = nil
        resumedOffsets[task.taskIdentifier] = nil
        guard let error, let token = task.taskDescription else { return }
        let failure = DownloadFailure(error: error)
        deliver(terminal: true) { await $0.transferFailed(token: token, failure: failure) }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        deliver { await $0.finishedBackgroundEvents() }
    }
    /// Per-file timings, summed and logged every 30 seconds, to tell a slow server from a slow connection.
    private var speed = DownloadSpeedLog()
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last, let start = t.fetchStartDate, let first = t.responseStartDate,
              let end = t.responseEndDate, t.countOfResponseBodyBytesReceived > 0 else { return }
        if let line = speed.add(bytes: t.countOfResponseBodyBytesReceived, start: start, firstByte: first, end: end,
                                protocolName: t.networkProtocolName, reused: t.isReusedConnection) {
            Task { @MainActor in RemoteLog.info("download", line) }
        }
    }
}

/// Download speed over 30 seconds of finished files: what arrived in that time, and per file how
/// long the server took to start answering and how long the body then took.
struct DownloadSpeedLog {
    private var files = 0, bytes: Int64 = 0, waiting = 0.0, receiving = 0.0, reused = 0
    /// When the window began: the previous window's end, else the first file's start.
    private var first: Date?, last: Date?, protocols: Set<String> = []

    mutating func add(bytes size: Int64, start: Date, firstByte: Date, end: Date, protocolName: String?, reused wasReused: Bool) -> String? {
        if first == nil { first = start }
        last = max(last ?? end, end)
        files += 1; bytes += size
        waiting += max(0, firstByte.timeIntervalSince(start)); receiving += max(0, end.timeIntervalSince(firstByte))
        if wasReused { reused += 1 }
        if let protocolName { protocols.insert(protocolName) }
        guard let first, let last, last.timeIntervalSince(first) >= 30 else { return nil }
        let wall = last.timeIntervalSince(first), mb = Double(bytes) / 1_000_000
        let line = String(format: "speed: %d files, %.1f MB in %.0f s = %.2f MB/s overall; per file %.2f s waiting for the server, then %.1f s receiving; %@; %d%% on reused connections",
                          files, mb, wall, mb / wall, waiting / Double(files), receiving / Double(files),
                          protocols.sorted().joined(separator: "+"), reused * 100 / files)
        self = DownloadSpeedLog()
        // The next window counts from here, so each line covers its own 30 seconds.
        self.first = last
        return line
    }
}

/// File callbacks enqueue off the main actor, ahead of potentially slow validation/commits.
/// This counter lets the UI publish at the end of that delivery batch instead of per file.
private final class DownloadPendingCompletions: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    var count: Int { lock.withLock { pending } }
    func add() { lock.withLock { pending += 1 } }
    func finish() -> Bool { lock.withLock { pending -= 1; return pending == 0 } }
}

private final class DownloadLifecycleObservers: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []
    @MainActor func observe(_ name: Notification.Name, action: @escaping @MainActor @Sendable () -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        })
    }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}

private extension URLSession {
    var allTasks: [URLSessionTask] { get async { await withCheckedContinuation { continuation in getAllTasks { continuation.resume(returning: $0) } } } }
}
