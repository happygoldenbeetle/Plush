"""Exercise PlaybackScreen's actual provider handoff against controlled player/relay boundaries."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / "Sources/Plush/PlaybackView.swift").read_text()
start = source.index("private func switchProvider(to name: String)")
opening = source.index("{", start)
depth, end = 1, opening + 1
while depth:
    depth += (source[end] == "{") - (source[end] == "}")
    end += 1
method = source[start:end].replace("private func ", "func ", 1)

stub = r'''
import Foundation
@MainActor final class FakePlayer {
    var playCalls = 0
    func play() { playCalls += 1 }
}
@MainActor final class PlayerModel {
    struct Choices { var rate: Float = 1; var quality = 1080; var subtitle = "English" }
    var current: Double
    var duration: Double
    var isPlaying = true
    var choices: Choices
    let player = FakePlayer()
    var stopped = false
    init(url: URL, qualityURLs: [Int: URL], preferredAudioLanguage: String, startAt: Double,
         knownLength: Double, choices: Choices, diagnosticTitle: String, failed: @escaping @MainActor (String) -> Void) {
        current = startAt; duration = knownLength; self.choices = choices
    }
    func stop() { stopped = true }
}
struct Request { let title = "Carrie S1E1" }
@MainActor final class LocalPlayback {
    let url = URL(string: "https://cdn.example/video.m3u8")!
    let provider: String
    let qualityURLs: [Int: URL] = [:]
    let preferredAudioLanguage = "en"
    var media: StreamMedia? = nil
    var stopped = false
    init(_ name: String) { provider = name }
    func stop() { stopped = true }
    static var gate: Gate!
    static var prepares = 0
    static func resolve(_ request: Request, provider: String? = nil) async throws -> LocalPlayback {
        try await gate.resolve(provider!)
    }
    static func prepare(media: StreamMedia, source: StreamSource) async throws -> LocalPlayback {
        prepares += 1
        return LocalPlayback(source.provider)
    }
}
@MainActor final class Gate {
    var waiting: CheckedContinuation<Void, Never>?
    var names: [String] = []
    var shouldFail = false
    var result: LocalPlayback?
    func resolve(_ name: String) async throws -> LocalPlayback {
        names.append(name)
        await withCheckedContinuation { waiting = $0 }
        if shouldFail { throw StreamFailure() }
        let playback = LocalPlayback(name); result = playback; return playback
    }
    func release() { waiting?.resume(); waiting = nil }
}
@MainActor enum RemoteLog {
    static func info(_ category: String, _ message: String) {}
    static func error(_ category: String, _ message: String, details: String) {}
    static func warning(_ category: String, _ message: String, details: String) {}
}
@MainActor final class Harness {
    var providers = PlaybackProviders { name, _ in
        StreamSource(provider: name, url: URL(string: "https://cdn.example/master.m3u8")!, hls: true, headers: [:])
    }
    var switchingProvider: String? = "NetMirror"
    var selectedProvider: String?
    var switchFailure: String?
    var failure: String?
    var closing = false
    var resumeFrom: Double = 0
    var knownLength: Double = 0
    var choices = PlayerModel.Choices()
    let request = Request()
    var playback: LocalPlayback? = LocalPlayback("VixSrc")
    var model: PlayerModel?
    var saved = 0
    init() {
        model = PlayerModel(url: playback!.url, qualityURLs: [:], preferredAudioLanguage: "en", startAt: 450,
                            knownLength: 3600, choices: choices, diagnosticTitle: request.title, failed: { _ in })
        providers.configure(media: nil, current: "VixSrc")
    }
    func saveProgress(final: Bool) { saved += 1 }
'''

checks = r'''
}
@main struct Checks {
    @MainActor static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { print("FAIL: " + message); exit(1) }
    }
    @MainActor static func run(_ harness: Harness, failure: Bool = false, cancel: Bool = false, supersede: Bool = false) async {
        let gate = Gate(); gate.shouldFail = failure; LocalPlayback.gate = gate
        let originalModel = harness.model!, originalPlayback = harness.playback!
        let task = Task { await harness.switchProvider(to: "NetMirror") }
        while gate.waiting == nil { try? await Task.sleep(for: .milliseconds(5)) }
        expect(!originalModel.stopped && !originalPlayback.stopped && harness.model === originalModel, "current video was stopped before resolution")
        originalModel.current = 480
        if cancel { task.cancel() }
        if supersede { harness.switchingProvider = nil }
        gate.release()
        await task.value
        expect(gate.names == ["NetMirror"], "explicit selection silently used a different provider")
        if failure || cancel || supersede {
            expect(harness.model === originalModel && !originalModel.stopped && !originalPlayback.stopped, "failed/cancelled switch destroyed current playback")
            if failure { expect(harness.switchFailure != nil && harness.providers.statuses["NetMirror"] == .unverified, "failure was not retryable") }
            if cancel || supersede { expect(gate.result?.stopped == true && harness.switchFailure == nil, "cancelled replacement leaked its relay or showed an alert") }
        } else {
            expect(originalModel.stopped && originalPlayback.stopped, "successful switch leaked old player/relay")
            expect(harness.model?.current == 480 && harness.resumeFrom == 480 && harness.saved == 1, "switch used an outdated position")
            expect(harness.model?.choices.quality == 1080 && harness.model?.choices.subtitle == "English", "quality/track choices were lost")
            expect(harness.playback?.provider == "NetMirror" && harness.providers.current == "NetMirror" && harness.selectedProvider == "NetMirror", "current provider display/retry state was stale")
            expect(harness.model?.player.playCalls == (originalModel.isPlaying ? 1 : 0), "switch lost paused/playing state")
        }
    }
    @MainActor static func main() async {
        await run(Harness())
        await run(Harness(), failure: true)
        await run(Harness(), cancel: true)
        await run(Harness(), supersede: true)
        let paused = Harness(); paused.model?.isPlaying = false
        await run(paused)
        // Fresh verified sources are reused in memory instead of repeating resolution.
        let cached = Harness()
        let media = StreamMedia(type: "tv", id: 288673, title: "Carrie", aliases: ["Carrie"], year: 2026,
                                language: "en", countries: ["US"], anime: false, season: 1, episode: 1)
        cached.providers.configure(media: media, current: "VixSrc")
        await cached.providers.check()
        await cached.switchProvider(to: "NetMirror")
        expect(LocalPlayback.prepares == 1 && cached.playback?.provider == "NetMirror", "verified source was not reused")
        print("PASS: successful/cancelled/failed provider switches, late position capture, choices, paused state, old relay cleanup, current provider, verified cache reuse")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="plush-provider-switch-") as folder:
    swift = Path(folder) / "Switch.swift"
    binary = Path(folder) / "checks"
    swift.write_text(stub + method + checks)
    subprocess.run(["/opt/swift/usr/bin/swiftc", "-swift-version", "6", "-parse-as-library",
                    str(ROOT / "Sources/Plush/StreamSupport.swift"), str(ROOT / "Sources/Plush/PlaybackProviders.swift"),
                    str(swift), "-o", str(binary)], check=True)
    raise SystemExit(subprocess.run([str(binary)]).returncode)
