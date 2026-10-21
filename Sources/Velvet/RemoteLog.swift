import Foundation
import MetricKit
import UIKit

/// Reports what happens in the app (launches, playback, downloads, failures, crash reports) to the
/// laptop's update server, which prints it and writes it to logs/ (serve.py). Entries wait on disk
/// while the laptop can't be reached and go up with the next batch.
@MainActor final class RemoteLog {
    static let shared = RemoteLog()

    enum Level: String, Codable { case debug, info, warning, error }

    struct Entry: Codable {
        let time: String
        let build: String
        let level: Level
        let category: String
        let message: String
        var details: String?
    }

    /// Oldest entries are dropped past this, so a long spell away from the laptop can't pile up.
    private static let limit = 1000
    private var pending: [Entry]
    private var flushTask: Task<Void, Never>?
    private let file = URL.applicationSupportDirectory.appending(path: "PendingLogs.json")
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private init() {
        pending = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))) ?? []
    }

    static func info(_ category: String, _ message: String, details: String? = nil) {
        shared.add(.info, category, message, details)
    }

    static func warning(_ category: String, _ message: String, details: String? = nil) {
        shared.add(.warning, category, message, details)
    }

    static func error(_ category: String, _ message: String, details: String? = nil) {
        shared.add(.error, category, message, details)
    }

    private func add(_ level: Level, _ category: String, _ message: String, _ details: String?) {
        pending.append(Entry(time: clock.string(from: .now), build: build, level: level,
                             category: category, message: message, details: details))
        if pending.count > Self.limit { pending.removeFirst(pending.count - Self.limit) }
        save()
        // Errors go up straight away; the rest are batched.
        scheduleFlush(after: level == .error ? .seconds(1) : .seconds(5))
    }

    private func scheduleFlush(after delay: Duration) {
        guard flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: delay)
            await flush()
            flushTask = nil
        }
    }

    /// Sends everything waiting; kept for next time if the laptop doesn't answer.
    func flush() async {
        guard !pending.isEmpty, let server = Self.serverURL, let body = try? JSONEncoder().encode(pending) else { return }
        let sent = pending.count
        var request = URLRequest(url: server.appending(path: "log"), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (_, response) = try? await URLSession.shared.upload(for: request, from: body),
              (response as? HTTPURLResponse)?.statusCode == 204 else { return }
        pending.removeFirst(min(sent, pending.count))
        save()
    }

    private func save() {
        try? JSONEncoder().encode(pending).write(to: file, options: .atomic)
    }

    /// The same laptop the updates come from (Settings › Update server, else the build's own).
    private static var serverURL: URL? {
        let address = UserDefaults.standard.string(forKey: UpdateService.serverKey)
            ?? Bundle.main.object(forInfoDictionaryKey: "HGUpdateServer") as? String
        return address.flatMap(URL.init(string:))
    }

    /// Called once at launch: the launch itself, download changes and earlier crash reports.
    func start() {
        let device = UIDevice.current
        Self.info("app", "Launched on \(device.model), iOS \(device.systemVersion)")
        DownloadLog.start()
        CrashReports.shared.start()
        HangWatch.start()
        Task {
            try? await Task.sleep(for: .seconds(15))
            Self.info("app", "Redraws in the first 15 s: My List \(RedrawCount.myList), folder tiles \(RedrawCount.folderTiles)")
        }
    }
}

/// Counts how often views redraw, to spot one stuck redrawing.
@MainActor enum RedrawCount {
    static var myList = 0
    static var folderTiles = 0
}

/// Notices the main thread freezing (the app not answering touches) and logs how long for.
enum HangWatch {
    static func start() {
        Thread.detachNewThread {
            let started = Date.now
            while true {
                let sent = Date.now
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 0.5) == .timedOut {
                    answered.wait()
                    let frozen = Date.now.timeIntervalSince(sent)
                    let since = sent.timeIntervalSince(started)
                    Task { @MainActor in
                        RemoteLog.warning("hang", String(format: "Main thread frozen for %.1f s, starting %.1f s after launch", frozen, since))
                    }
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }
}

/// Logs each download's changes of state (queued, downloading, saved, failed…), not its progress.
@MainActor enum DownloadLog {
    private static var states: [UUID: DownloadRecord.State] = [:]
    private static var labels: [UUID: String] = [:]

    static func start() {
        for record in DownloadManager.shared.records {
            states[record.id] = record.state
            labels[record.id] = label(record)
        }
        observe()
    }

    private static func observe() {
        withObservationTracking({
            _ = DownloadManager.shared.records.map(\.state)
        }, onChange: makeOnChange())
    }

    /// Built outside the main actor: observation calls it on whichever thread made the change.
    nonisolated private static func makeOnChange() -> @Sendable () -> Void {
        { Task { @MainActor in check(); observe() } }
    }

    private static func check() {
        let records = DownloadManager.shared.records
        for record in records where states[record.id] != record.state {
            states[record.id] = record.state
            labels[record.id] = label(record)
            let what = "\(label(record)): \(record.state.rawValue)"
            let source = record.provider.map { " via \($0)" } ?? ""
            switch record.state {
            case .failed:
                RemoteLog.error("download", what + source, details: record.error)
            case .completed:
                RemoteLog.info("download", what + source + ", \(record.bytesReceived.formatted(.byteCount(style: .file)))")
            default:
                RemoteLog.info("download", what + source)
            }
        }
        let current = Set(records.map(\.id))
        for id in states.keys where !current.contains(id) {
            RemoteLog.info("download", "\(labels[id] ?? id.uuidString): removed")
            states[id] = nil
            labels[id] = nil
        }
    }

    private static func label(_ record: DownloadRecord) -> String {
        guard let season = record.season, let episode = record.episode else { return record.item.title }
        return "\(record.item.title) S\(season)E\(episode)"
    }
}

/// Crash and hang reports iOS gathers about earlier runs, delivered by MetricKit on a later launch.
final class CrashReports: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = CrashReports()

    func start() { MXMetricManager.shared.add(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var reports: [(String, String)] = []
        for payload in payloads {
            let json = String(decoding: payload.jsonRepresentation(), as: UTF8.self)
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            let summary = [crashes > 0 ? "\(crashes) crash(es)" : nil, hangs > 0 ? "\(hangs) hang(s)" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            reports.append((summary.isEmpty ? "Diagnostics from an earlier run" : "Earlier run: " + summary, json))
        }
        let found = reports
        Task { @MainActor in
            for (message, json) in found { RemoteLog.error("crash", message, details: json) }
        }
    }
}
