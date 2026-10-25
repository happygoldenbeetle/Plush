import Foundation

/// A download comes from whichever source has the title at the highest video bitrate, rather than
/// the first one that answers. Every source is asked at once, and each one's bitrate is measured
/// from a handful of its video segments' sizes, since the bitrate a playlist declares can be off
/// (NetMirror declares 1 Mbps for files that measure 1.3).
enum DownloadSourceChoice {
    struct Candidate: Sendable {
        let media: StreamMedia
        let source: StreamSource
        let plan: DownloadPlan
        /// Bits per second of video; 0 when it couldn't be measured.
        let bitrate: Double
        var rank: Double { bitrate > 0 ? bitrate : Double(plan.bandwidth ?? 0) }
    }

    typealias Planner = @Sendable (StreamMedia, StreamSource) async throws -> DownloadPlan

    @MainActor static func best(_ request: PlaybackRequest, allowsCellular: Bool, plan: @escaping Planner) async throws -> Candidate {
        let started = ContinuousClock.now
        let found = await withTaskGroup(of: Candidate?.self) { group in
            for provider in LocalPlayback.streamSources {
                group.addTask {
                    await withTaskGroup(of: Candidate?.self) { race in
                        race.addTask { await candidate(request, provider: provider, allowsCellular: allowsCellular, plan: plan) }
                        // One slow source can't hold up the download for long.
                        race.addTask { try? await Task.sleep(for: .seconds(40)); return nil }
                        defer { race.cancelAll() }
                        return await race.next() ?? nil
                    }
                }
            }
            var found: [Candidate] = []
            for await candidate in group { if let candidate { found.append(candidate) } }
            return found
        }
        let summary = found.sorted { $0.rank > $1.rank }.map {
            "\($0.source.provider) \($0.plan.height.map { "\($0)p" } ?? "?") \($0.bitrate > 0 ? String(format: "%.2f Mbps", $0.bitrate / 1_000_000) : "unmeasured")"
        }
        let wait = (ContinuousClock.now - started).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
        RemoteLog.info("download", "\(request.title): compared sources in \(wait): \(summary.isEmpty ? "none had it" : summary.joined(separator: ", "))")
        guard let best = found.max(by: { $0.rank < $1.rank }) else { throw StreamFailure("No source could download this title.") }
        return best
    }

    private static func candidate(_ request: PlaybackRequest, provider: String, allowsCellular: Bool, plan: Planner) async -> Candidate? {
        do {
            let (media, source) = try await LocalPlayback.resolveSource(request, provider: provider, allowLocalVerification: false)
            let built = try await plan(media, source)
            return Candidate(media: media, source: source, plan: built, bitrate: await bitrate(of: built, allowsCellular: allowsCellular))
        } catch { return nil }
    }

    /// Video bits per second from the sizes of up to six segments spread through the title, or of
    /// the single file for a source that isn't HLS.
    static func bitrate(of plan: DownloadPlan, allowsCellular: Bool) async -> Double {
        if !plan.hls {
            guard let file = plan.resources.first(where: { $0.kind == .video }), let duration = plan.duration, duration > 0 else { return 0 }
            var sample = plan; sample.resources = [file]
            let size = await DownloadSizer.measure(sample, allowsCellular: allowsCellular)
            return size.lengths[file.name].map { Double($0) * 8 / duration } ?? 0
        }
        let video = plan.resources.filter { $0.kind == .segment && ($0.track ?? .video) == .video && ($0.duration ?? 0) > 0 }
        guard !video.isEmpty else { return 0 }
        let count = min(6, video.count)
        let picked = (0..<count).map { video[$0 * video.count / count] }
        var sample = plan; sample.resources = picked
        let size = await DownloadSizer.measure(sample, allowsCellular: allowsCellular)
        let measured = picked.filter { size.lengths[$0.name] != nil }
        let seconds = measured.reduce(0) { $0 + ($1.duration ?? 0) }
        guard seconds > 0 else { return 0 }
        return Double(measured.reduce(Int64(0)) { $0 + (size.lengths[$1.name] ?? 0) }) * 8 / seconds
    }
}
