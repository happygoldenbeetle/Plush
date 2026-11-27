import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct DownloadByteRange: Codable, Equatable, Sendable {
    let offset: Int64
    let length: Int64
    var header: String { "bytes=\(offset)-\(offset + length - 1)" }
    static func parse(_ value: String, previousEnd: Int64?) throws -> Self {
        let fields = value.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let length = Int64(fields[0]), length > 0,
              let offset = fields.count == 2 ? Int64(fields[1]) : previousEnd, offset >= 0,
              !offset.addingReportingOverflow(length).overflow else { throw StreamFailure("Invalid HLS byte range.") }
        return .init(offset: offset, length: length)
    }
}

/// Keep each declared range in its own local file, with local offsets rebased to zero.
/// The ordered URI assignments mirror StreamPlaylist.rewrite's URI visitation order.
enum DownloadRangePlaylist {
    struct Reference: Sendable { var range: DownloadByteRange?; var duration: Double? }
    struct Prepared { var text: String; var references: [String: [Reference]] }
    static func prepare(_ text: String, base: URL) throws -> Prepared {
        let uri = try NSRegularExpression(pattern: #"URI="([^"]+)""#)
        var refs: [String: [Reference]] = [:], output: [String] = []
        var nextRange: String?, duration: Double?, previousURL: URL?, previousEnd: Int64?
        for input in text.components(separatedBy: .newlines) {
            var line = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-BYTERANGE:") { nextRange = String(line.dropFirst(17)); continue }
            if line.hasPrefix("#EXTINF:") { duration = Double(line.dropFirst(8).split(separator: ",").first ?? "") }
            if !line.isEmpty && !line.hasPrefix("#") {
                let url = try StreamTools.mediaURL(line, relativeTo: base)
                let range = try nextRange.map { try DownloadByteRange.parse($0, previousEnd: previousURL == url ? previousEnd : nil) }
                refs[url.absoluteString, default: []].append(.init(range: range, duration: duration))
                if let range { output.append("#EXT-X-BYTERANGE:\(range.length)@0") }
                previousURL = url; previousEnd = range.map { $0.offset + $0.length }
                nextRange = nil; duration = nil
            } else {
                for match in uri.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    guard let r = Range(match.range(at: 1), in: line) else { continue }
                    let url = try StreamTools.mediaURL(String(line[r]), relativeTo: base)
                    let value = line.hasPrefix("#EXT-X-MAP:") ? StreamTools.capture(#"BYTERANGE="([^"]+)""#, in: line) : nil
                    let range = try value.map { try DownloadByteRange.parse($0, previousEnd: 0) }
                    refs[url.absoluteString, default: []].append(.init(range: range, duration: nil))
                    if let range { line = line.replacingOccurrences(of: #"BYTERANGE="[^"]+""#, with: "BYTERANGE=\"\(range.length)@0\"", options: .regularExpression) }
                }
            }
            output.append(line)
        }
        guard nextRange == nil else { throw StreamFailure("An HLS byte range has no media segment.") }
        return .init(text: output.joined(separator: "\n"), references: refs)
    }
}

struct DownloadSize: Codable, Sendable {
    enum Method: String, Codable, Sendable {
        case byteRanges = "byte ranges", head = "HEAD", rangesAndHead = "byte ranges + HEAD"
        case bandwidth = "bandwidth", observed = "observed sizes"
    }
    var method: Method
    /// Exact resource lengths from declared ranges, AES keys or successful HEAD responses.
    var lengths: [String: Int64]

    func total(plan: DownloadPlan, observed: [String: Int64], skipped: Set<String> = []) -> (bytes: Int64?, estimate: Bool) {
        let resources = plan.resources.filter { !skipped.contains($0.name) }
        let actual = lengths.merging(observed.filter { $0.value > 0 }, uniquingKeysWith: { _, latest in latest })
        var sampleBytes: [DownloadPlan.Track: Double] = [:], sampleTime: [DownloadPlan.Track: Double] = [:]
        for resource in resources {
            let seconds = resource.duration ?? (resource.track == nil && resource.kind == .segment ? 1 : 0)
            if seconds > 0, let bytes = actual[resource.name] {
                let track = resource.track ?? .video
                sampleBytes[track, default: 0] += Double(bytes); sampleTime[track, default: 0] += seconds
            }
        }
        var total: Double = 0, estimated = false, unknown = false
        let variant = Double(plan.bandwidth ?? 0)
        // STREAM-INF rates normally include audio. Only add a separate rendition rate when
        // the provider explicitly supplies one; otherwise split the aggregate budget.
        let separateAudio = resources.contains { $0.track == .audio }
        let audioRate = Double(plan.audioBandwidth ?? 0)
        let audioShare = separateAudio && audioRate == 0 ? min(128_000, variant * 0.15) : audioRate
        for resource in resources {
            if let bytes = actual[resource.name] { total += Double(bytes); continue }
            estimated = true
            let track = resource.track ?? .video
            let measuredRate = (sampleTime[track] ?? 0) > 0 ? sampleBytes[track, default: 0] / sampleTime[track, default: 1] : 0
            let fallbackRate: Double = track == .audio ? audioShare / 8 : track == .subtitle ? 20 : max(0, variant - (audioRate == 0 ? audioShare : 0)) / 8
            let rate = measuredRate > 0 ? measuredRate : fallbackRate
            if let seconds = resource.duration, seconds > 0, rate > 0 { total += seconds * rate }
            else if resource.kind == .key { total += 16 }
            else if resource.kind == .sidecar || resource.kind == .subtitle { total += max(1024, (plan.duration ?? 0) * 20) }
            else if resource.duration == nil && resource.track == nil && resource.kind == .segment {
                if measuredRate > 0 { total += measuredRate } else { unknown = true }
            }
            else if resource.duration == nil { total += 4096 } // An initialization file lacking HEAD metadata.
            else { unknown = true }
        }
        guard !unknown, total.isFinite, total > 0, total < Double(Int64.max) else { return (nil, true) }
        return (Int64(total.rounded(.up)), estimated)
    }
}

enum DownloadSizer {
    static let parallel = 24
    /// Whether every file's length is known, so the total is exact.
    static func complete(_ size: DownloadSize, plan: DownloadPlan) -> Bool {
        plan.resources.allSatisfy { size.lengths[$0.name] != nil }
    }
    /// Up to `parallel` lookups in flight (each is headers only, so waiting on answers, not
    /// bandwidth, sets the pace), with one deadline for the entire operation. `known`
    /// carries lengths already found (earlier rounds, finished files), which aren't asked again.
    /// Missing lengths are soft failures; completed GET sizes refine the fallback later.
    static func measure(_ plan: DownloadPlan, allowsCellular: Bool, budget: TimeInterval = 3,
                        known initial: [String: Int64] = [:], parallel: Int = DownloadSizer.parallel) async -> DownloadSize {
        var known = initial
        for resource in plan.resources {
            if let range = resource.byteRange { known[resource.name] = range.length }
            else if resource.kind == .key { known[resource.name] = 16 }
        }
        let pending = plan.resources.filter { known[$0.name] == nil }
        if pending.isEmpty { return .init(method: .byteRanges, lengths: known) }
        let client = DownloadHeadProbe(timeout: budget)
        defer { client.close() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0.01, budget)))
        struct Result: Sendable { var name: String?; var host: String?; var length: Int64?; var headRejected = false }
        await withTaskGroup(of: Result.self) { group in
            // Hosts that refuse HEAD are asked with a one-byte ranged GET, whose Content-Range
            // still gives the whole file's length.
            var cursor = 0, remaining = 0, headless = Set<String>()
            func addNext() {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                guard cursor < pending.count else { return }
                let resource = pending[cursor]; cursor += 1; remaining += 1
                let head = !headless.contains(resource.url.host ?? "")
                group.addTask {
                    let result = await client.length(resource, allowsCellular: allowsCellular, head: head)
                    return Result(name: resource.name, host: resource.url.host, length: result.0, headRejected: result.1)
                }
            }
            for _ in 0..<min(parallel, pending.count) { addNext() }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(0.01, budget)))
                return Result()
            }
            while remaining > 0, let result = await group.next() {
                guard let name = result.name else { break }
                remaining -= 1
                if let bytes = result.length { known[name] = bytes }
                if result.headRejected, let host = result.host { headless.insert(host) }
                addNext()
            }
            group.cancelAll(); client.close()
        }
        let allKnown = plan.resources.allSatisfy { known[$0.name] != nil }
        let method: DownloadSize.Method = allKnown ? (plan.resources.contains { $0.byteRange != nil } ? .rangesAndHead : .head) : plan.bandwidth != nil ? .bandwidth : .observed
        return .init(method: method, lengths: known)
    }
}

/// Finish at the response headers. A misbehaving HEAD response never buffers media bodies.
private final class DownloadHeadProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Int: CheckedContinuation<(Int64?, Bool), Never>] = [:]
    private var session: URLSession!
    private var closed = false
    init(timeout: TimeInterval) {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = DownloadSizer.parallel
        // The task group owns the precise overall deadline. Some Foundation transports round
        // fractional URLSession timeouts down to zero, causing an immediate retry storm.
        config.timeoutIntervalForRequest = max(1, timeout); config.timeoutIntervalForResource = max(1, timeout)
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }
    /// The file's length, and whether its host turned down HEAD. A failed HEAD is retried as a
    /// one-byte ranged GET, which most media hosts answer with the full length in Content-Range.
    func length(_ resource: DownloadPlan.Resource, allowsCellular: Bool, head: Bool = true) async -> (Int64?, Bool) {
        if head {
            let viaHead = await probe(resource, allowsCellular: allowsCellular, head: true)
            if viaHead.0 != nil { return viaHead }
            return (await probe(resource, allowsCellular: allowsCellular, head: false).0, true)
        }
        return (await probe(resource, allowsCellular: allowsCellular, head: false).0, false)
    }
    private func probe(_ resource: DownloadPlan.Resource, allowsCellular: Bool, head: Bool) async -> (Int64?, Bool) {
        var request = resource.request(allowsCellular: allowsCellular)
        if head { request.httpMethod = "HEAD" } else { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                guard !closed, !Task.isCancelled else { lock.unlock(); continuation.resume(returning: (nil, false)); return }
                let task = session.dataTask(with: request)
                requests[task.taskIdentifier] = continuation
                lock.unlock(); task.resume()
            }
        } onCancel: { self.close() }
    }
    private func finish(_ id: Int, value: (Int64?, Bool)) {
        let continuation = lock.withLock { requests.removeValue(forKey: id) }
        continuation?.resume(returning: value)
    }
    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let continuations = Array(requests.values); requests.removeAll()
        lock.unlock()
        session.invalidateAndCancel()
        for continuation in continuations { continuation.resume(returning: (nil, false)) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        var length: Int64?
        if http?.statusCode == 206 {
            // "bytes 0-0/123456"
            length = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
        } else if http?.statusCode == 200 {
            length = http?.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        }
        if let value = length, value <= 0 { length = nil }
        finish(dataTask.taskIdentifier, value: (length, http.map { [405, 501].contains($0.statusCode) } ?? false))
        completionHandler(.cancel)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task.taskIdentifier, value: (nil, false))
    }
}
