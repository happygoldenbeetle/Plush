import Foundation

/// A playback lease owns hard links, not the download attempt directory. Source refresh,
/// removal or cancellation cannot remove files already advertised to this player.
final class DownloadPlayback: @unchecked Sendable {
    struct FileState { let url: URL; let available: Int64; let total: Int64; let complete: Bool }
    let entry: String
    let hls: Bool
    private let plan: DownloadPlan
    private let directory: URL
    private let lock = NSLock()
    private var event: DownloadEvent
    private var documents: [String: Data] = [:]
    private var linked = Set<String>()
    private var ended = false
    private var closed = false
    private var frozen = false
    /// How far the player's copy goes, fixed by seal() before the player sees it.
    private var sealedSeconds: Double?
    private var available: Int64 = 0, total: Int64 = 0
    private static let cleanupPreviousLaunch: Void = {
        let temporary = FileManager.default.temporaryDirectory
        for url in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.lastPathComponent
            if name.hasPrefix("PlushPlayback-"), UUID(uuidString: String(name.dropFirst(15))) != nil {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }()
    init(plan: DownloadPlan, finished: Set<String>, source: URL) throws {
        self.plan = plan; entry = plan.entry; hls = plan.hls; event = DownloadEvent(plan: plan)
        _ = Self.cleanupPreviousLaunch
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PlushPlayback-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            for (name, text) in event.masters { documents[name] = Data(text.utf8) }
            _ = try update(plan: plan, finished: finished, source: source)
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func document(_ name: String) -> Data? { lock.withLock { closed ? nil : documents[name] } }
    func file(_ name: String) -> FileState? {
        lock.withLock {
            guard !closed, let url = try? DownloadFiles.file(name, in: directory) else { return nil }
            if hls {
                guard linked.contains(name) else { return nil }
                let bytes = DownloadFiles.size(url)
                return .init(url: url, available: bytes, total: bytes, complete: true)
            }
            guard name == entry, available > 0 else { return nil }
            return .init(url: url, available: available, total: total, complete: ended)
        }
    }
    @discardableResult func update(plan fresh: DownloadPlan, finished: Set<String>, source: URL) throws -> Bool {
        try lock.withLock {
            guard !closed, !ended else { return true }
            guard !frozen else { return true }
            guard plan.canReuseFiles(from: fresh) else { frozen = true; return false }
            if !hls {
                let valid = try updateMP4(finished: finished, source: source)
                if !valid { frozen = true }; return valid
            }
            for name in finished.subtracting(linked) {
                let from = try DownloadFiles.file(name, in: source), to = try DownloadFiles.file(name, in: directory)
                do { try FileManager.default.linkItem(at: from, to: to) } catch { try FileManager.default.copyItem(at: from, to: to) }
                linked.insert(name)
            }
            event.advance(finished: linked)
            return true
        }
    }
    /// All resources were linked by update before the manager marks the record completed.
    func finish() {
        lock.withLock {
            guard !closed, !ended, !frozen else { return }
            ended = true
        }
    }
    /// Gives the player the part saved so far as a finished video, so it opens at the start and
    /// can be scrubbed. A growing playlist is treated as live: the player jumps to its newest piece
    /// and, with audio and video saved to different points, waits there forever. Returns where the
    /// copy ends, or 0 when it's the whole video.
    func seal() -> Double {
        lock.withLock {
            if let sealedSeconds { return sealedSeconds }
            guard hls else { sealedSeconds = 0; return 0 }
            let whole = ended || event.media.indices.allSatisfy { event.counts[$0] == event.media[$0].segments.count }
            let cutoff = whole ? .infinity : event.playableSeconds
            for (i, media) in event.media.enumerated() {
                let pieces = media.segments.prefix(event.counts[i]).filter { $0.start < cutoff }
                documents[media.name] = Data((media.header + pieces.map(\.lines).joined() + "#EXT-X-ENDLIST\n").utf8)
            }
            let end = whole ? 0 : cutoff
            sealedSeconds = end
            return end
        }
    }
    func freeze() { lock.withLock { frozen = true } }
    func close() {
        lock.withLock { closed = true; documents.removeAll(); linked.removeAll() }
        try? FileManager.default.removeItem(at: directory)
    }
    private func updateMP4(finished: Set<String>, source: URL) throws -> Bool {
        guard let resource = plan.resources.first(where: { $0.kind == .video }) else { return false }
        let complete = finished.contains(resource.name)
        let from = try complete ? DownloadFiles.file(resource.name, in: source) : DownloadTransfer.partial(resource, directory: source)
        let bytes = DownloadFiles.size(from)
        guard bytes > 0 else { return false }
        let expected = complete ? bytes : Int64(try String(contentsOf: from.appendingPathExtension("size"), encoding: .utf8)) ?? 0
        guard expected >= bytes, expected > 0, (total == 0 || total == expected), bytes >= available else { return false }
        let to = try DownloadFiles.file(entry, in: directory)
        if available == 0 {
            guard DownloadFastStart.readable(from) else { return false }
            try FileManager.default.copyItem(at: from, to: to)
        } else if bytes > available {
            let input = try FileHandle(forReadingFrom: from), output = try FileHandle(forUpdating: to)
            defer { try? input.close(); try? output.close() }
            // A server returning 200 may replace the prefix. Freeze this lease if any
            // advertised byte changed; never splice two encodes into an active player.
            var checked: Int64 = 0
            while checked < available {
                let count = Int(min(65536, available - checked))
                guard let a = try input.read(upToCount: count), let b = try output.read(upToCount: count), a == b, a.count == count else { return false }
                checked += Int64(count)
            }
            var left = bytes - available
            while left > 0 {
                let data = try input.read(upToCount: Int(min(65536, left))) ?? Data()
                guard !data.isEmpty else { throw StreamFailure("The progressive download prefix was truncated.") }
                try output.write(contentsOf: data); left -= Int64(data.count)
            }
        }
        available = bytes; total = expected
        if complete { ended = true }
        return true
    }
}

struct WeakDownloadPlayback { weak var value: DownloadPlayback? }
