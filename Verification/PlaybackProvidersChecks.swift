import Foundation

@main struct PlaybackProvidersChecks {
    struct CheckFailure: Error { let message: String }
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1000)
        func read() -> Date { lock.withLock { value } }
        func advance(_ seconds: Double) { lock.withLock { value.addTimeInterval(seconds) } }
    }
    actor Resolver {
        struct Call: Sendable { let provider: String; let id: Int; let season: Int; let episode: Int }
        var calls: [Call] = []
        var hold = false
        var waiter: CheckedContinuation<Void, Never>?
        func suspendNext() { hold = true }
        func release() { waiter?.resume(); waiter = nil }
        var waiting: Bool { waiter != nil }
        func resolve(_ name: String, _ media: StreamMedia) async throws -> StreamSource {
            calls.append(Call(provider: name, id: media.id, season: media.season, episode: media.episode))
            if hold { hold = false; await withCheckedContinuation { waiter = $0 } }
            if name == "MovieBox" { throw URLError(.timedOut) }
            return StreamSource(provider: name, url: URL(string: "https://cdn.example/\(media.id)/\(media.episode).m3u8")!, hls: true, headers: [:])
        }
    }
    @MainActor static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw CheckFailure(message: message) }
    }
    @MainActor static func main() async throws {
        let clock = Clock()
        let resolver = Resolver()
        let options = PlaybackProviders(now: { clock.read() }) { try await resolver.resolve($0, $1) }
        var media = StreamMedia(type: "tv", id: 288673, title: "Carrie", aliases: ["Carrie"], year: 2026,
                                language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
        options.configure(media: media, current: "VixSrc")
        let initial = await resolver.calls
        try expect(initial.isEmpty && options.statuses["NetMirror"] == nil, "configuration must not start network probes")
        try expect(options.options.map(\.name) == ["VixSrc", "NetMirror", "MovieBox"], "candidate order")
        await options.check()
        let first = await resolver.calls
        try expect(first.map(\.provider) == ["NetMirror", "MovieBox"], "probe alternatives without rechecking the active stream")
        try expect(first.allSatisfy { $0.id == media.id && $0.season == 1 && $0.episode == 1 }, "probe the exact episode")
        try expect(options.statuses["NetMirror"] == .available && options.cached("NetMirror") != nil, "successful source is available and cached")
        try expect(options.statuses["MovieBox"] == .unverified && options.cached("MovieBox") == nil, "network error must not mean unsupported")
        await options.check()
        let repeatCalls = await resolver.calls
        try expect(repeatCalls.map(\.provider) == ["NetMirror", "MovieBox", "MovieBox"], "reuse fresh successes but allow failed checks to retry")
        clock.advance(61)
        try expect(options.cached("NetMirror") == nil, "signed source cache expires")
        await options.check()
        let expiredCalls = await resolver.calls
        try expect(expiredCalls.suffix(2).map(\.provider) == ["NetMirror", "MovieBox"], "expired results are checked again")

        media.episode = 2
        options.configure(media: media, current: "VixSrc")
        try expect(options.cached("NetMirror") == nil && options.statuses["NetMirror"] == nil, "availability must not leak into another episode")
        await options.check()
        try expect(options.cached("NetMirror")?.media.episode == 2, "new episode cache")
        options.invalidate("NetMirror")
        try expect(options.cached("NetMirror") == nil && options.statuses["NetMirror"] == .unverified, "switch failure invalidates the cached signed source")

        // A late result from a previous generation cannot mark a different episode available.
        await resolver.suspendNext()
        let scan = Task { await options.check() }
        while !(await resolver.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        media.episode = 3
        options.configure(media: media, current: "VixSrc")
        scan.cancel()
        await resolver.release()
        await scan.value
        try expect(options.cached("NetMirror") == nil && !options.checking && options.statuses["NetMirror"] == nil, "cancelled stale result must be discarded")

        media.language = "ko"
        media.countries = ["KR"]
        media.id = 999
        options.configure(media: media, current: "VixSrc")
        await options.check()
        try expect(options.options.map(\.name) == ["VixSrc", "NetMirror", "KissKH", "MovieBox"], "Korean candidates")
        try expect(options.options.first { $0.name == "NetMirror" }?.detail.contains("no native English subtitles") == true, "report missing English subtitles without rejecting working video")
        options.configure(media: nil, current: "Downloaded")
        try expect(options.options.first?.name == "Downloaded", "retain local playback as a choice")
        options.configure(media: nil, current: "VixSrc")
        try expect(options.options.first?.name == "Downloaded", "local playback remains selectable after switching online")
        print("PASS: exact episode availability, current provider, lazy sequential probes, retryable failures, cache expiry, stale cancellation, Korean subtitle caveat, offline choice")
    }
}
