"""Run the actual PlayerModel seek/reload methods with deterministic AVPlayer boundaries.

No media is fetched. Linux cannot run AVFoundation; these checks control item readiness,
seek interruption, and delayed callbacks. The iOS build checks the real platform types.
Use --before to show that build 300's implementation fails the regression.
"""
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]
PATH = "Sources/Plush/PlayerView.swift"
current = (ROOT / PATH).read_text()
source = subprocess.check_output(["git", "show", "69e4bce:" + PATH], cwd=ROOT, text=True) if "--before" in sys.argv else current


def method(text, signature):
    start = text.index(signature)
    opening = text.index("{", start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return textwrap.dedent(text[start:end]).replace("private func ", "func ", 1)


methods = [method(source, "func seek(to seconds: Double)"),
           method(source, "private func install(_ asset:")]
if "private func seek(to seconds: Double, retriesLeft:" in source:
    methods.append(method(source, "private func seek(to seconds: Double, retriesLeft:"))
methods.append(method(current, "private func itemReady(_ item:"))

stub = r'''
import Foundation

struct CMTime { var seconds: Double; init(seconds: Double, preferredTimescale: Int) { self.seconds = seconds } }
@MainActor final class AVURLAsset {}
@MainActor final class Group {}
@MainActor final class Selection { func selectedMediaOption(in group: Group) -> Int? { nil } }
@MainActor final class AVPlayerItem {
    enum Status { case unknown, readyToPlay }
    let asset: AVURLAsset
    var status: Status = .unknown
    var seconds: Double = 0
    var preferredMaximumResolution = CGSize.zero
    let currentMediaSelection = Selection()
    init(asset: AVURLAsset) { self.asset = asset }
    func currentTime() -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    func select(_ option: Int?, in group: Group) {}
}
@MainActor final class FakePlayer {
    enum Status { case paused, playing, waiting }
    struct Seek { let item: AVPlayerItem; let target: Double; let completion: (Bool) -> Void }
    var currentItem: AVPlayerItem?
    var timeControlStatus: Status = .playing
    var requests: [Seek] = []
    var playCalls = 0
    func replaceCurrentItem(with item: AVPlayerItem) { currentItem = item; timeControlStatus = .paused }
    func play() { playCalls += 1; timeControlStatus = .playing }
    func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping (Bool) -> Void) {
        requests.append(Seek(item: currentItem!, target: time.seconds, completion: completionHandler))
    }
    func complete(_ index: Int, finished: Bool) {
        let request = requests[index]
        if finished { request.item.seconds = request.target }
        request.completion(finished)
    }
}
@MainActor enum RemoteLog {
    static func info(_ category: String, _ message: String) {}
    static func warning(_ category: String, _ message: String) {}
}
@MainActor final class Harness {
    struct Choices { var hasTracks = false }
    let player = FakePlayer()
    var current: Double = 0
    var duration: Double = 3600
    var resumeAt: Double?
    var startAt: Double?
    var seekTarget: Double?
    var seekID = 0
    var switchID = 0
    var pendingTracks: Choices?
    var playWhenReady = false
    var audioGroup: Group?
    var subtitleGroup: Group?
    let diagnosticTitle = "Carrie"
    static let seekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
    var failure: String?
    init(ready: Bool = true) {
        let item = AVPlayerItem(asset: AVURLAsset())
        item.status = ready ? .readyToPlay : .unknown
        player.currentItem = item
    }
    func observe(_ item: AVPlayerItem) {}
    func loadTracks(for item: AVPlayerItem) {}
    func streamBroke(_ message: String) { failure = message }
'''

checks = r'''
}
@main struct Checks {
    @MainActor static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { print("FAIL: " + message); exit(1) }
    }
    static func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
    @MainActor static func main() async throws {
        // Resume and a remembered 1080p lock race while the old item is still at zero.
        let model = Harness()
        model.seek(to: 615)
        model.install(AVURLAsset(), cap: nil, carrying: .init())
        try expect(model.current == 615 && model.startAt == 615, "quality reload lost the pending resume target")
        try expect(model.player.requests.count == 1, "replacement was sought before readyToPlay")
        model.player.complete(0, finished: false)
        await settle()
        try expect(model.startAt == 615 && model.player.requests.count == 1, "old item's cancellation changed the new target")
        model.player.currentItem!.status = .readyToPlay
        model.itemReady(model.player.currentItem!)
        try expect(model.player.requests.last!.target == 615, "ready replacement did not resume")
        try expect(model.player.playCalls == 1, "quality reload did not retain playback intent")
        model.player.complete(1, finished: true)
        await settle()
        try expect(model.player.currentItem!.seconds == 615 && model.seekTarget == nil && model.resumeAt == nil, "resume did not finish at the saved position")

        // A quality reload before the initial item even becomes ready retains startup resume.
        let startup = Harness(ready: false)
        startup.startAt = 900
        startup.current = 900
        startup.install(AVURLAsset(), cap: nil, carrying: .init())
        let superseded = startup.player.currentItem!
        startup.install(AVURLAsset(), cap: nil, carrying: .init())
        superseded.status = .readyToPlay
        startup.itemReady(superseded)
        try expect(startup.player.requests.isEmpty && startup.startAt == 900, "stale item readiness consumed resume")
        startup.player.currentItem!.status = .readyToPlay
        startup.itemReady(startup.player.currentItem!)
        try expect(startup.player.requests.last!.target == 900, "consecutive quality reloads lost startup resume")
        try expect(startup.player.playCalls == 1, "consecutive reloads lost playback intent")

        // A user seek made during replacement readiness takes precedence.
        let user = Harness()
        user.seek(to: 500)
        user.install(AVURLAsset(), cap: nil, carrying: .init())
        user.seek(to: 850)
        user.player.complete(0, finished: false)
        await settle()
        user.player.currentItem!.status = .readyToPlay
        user.itemReady(user.player.currentItem!)
        try expect(user.player.requests.last!.target == 850, "old callback overwrote newer user seek")

        // An interrupted seek on the current item retries the retained target.
        let interrupted = Harness()
        interrupted.seek(to: 720)
        interrupted.player.complete(0, finished: false)
        try? await Task.sleep(for: .milliseconds(220))
        try expect(interrupted.player.requests.count == 2 && interrupted.player.requests[1].target == 720, "interrupted seek was silently discarded")
        interrupted.player.complete(1, finished: true)
        await settle()
        try expect(interrupted.seekTarget == nil && interrupted.failure == nil, "retried seek did not complete")

        // Persistent failure is bounded and does not save a false zero position.
        let broken = Harness()
        broken.seek(to: 1100)
        for index in 0..<3 {
            broken.player.complete(index, finished: false)
            try? await Task.sleep(for: .milliseconds(220))
        }
        try expect(broken.player.requests.count == 3 && broken.failure != nil && broken.current == 1100, "failed resume was not retained or retry was unbounded")

        // A paused quality switch stays paused and normal playback uses its actual time.
        let paused = Harness()
        paused.player.timeControlStatus = .paused
        paused.player.currentItem!.seconds = 250
        paused.install(AVURLAsset(), cap: nil, carrying: .init())
        paused.player.currentItem!.status = .readyToPlay
        paused.itemReady(paused.player.currentItem!)
        try expect(paused.player.requests.last!.target == 250 && paused.player.playCalls == 0, "paused reload changed position or started playing")
        print("PASS: pending/startup resume, fixed quality reload, stale callbacks, user seeks, bounded interruption recovery, paused reload")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="plush-resume-") as folder:
    swift = Path(folder) / "Resume.swift"
    binary = Path(folder) / "checks"
    swift.write_text(stub + "\n".join(methods) + checks)
    subprocess.run(["/opt/swift/usr/bin/swiftc", "-swift-version", "6", "-parse-as-library", str(swift), "-o", str(binary)], check=True)
    raise SystemExit(subprocess.run([str(binary)]).returncode)
