import AVFoundation
import UIKit

/// A flight recorder for crashes that take the app down without a word: the system's own UI
/// restarting (the phone dropping to the lock screen), being killed for memory, or a hard crash.
/// Every second, and on every rotation, lock, memory warning or player event, a line goes to a small
/// file on disk. If the app wasn't put away normally last time, the next launch sends the last
/// stretch of that file to the laptop.
@MainActor enum SessionTrail {
    private static let file = URL.applicationSupportDirectory.appending(path: "SessionTrail.txt")
    private static let crashFileURL = URL.applicationSupportDirectory.appending(path: "CrashTrace.txt")
    /// Set while the app is on screen; cleared when it goes to the background normally.
    private static let runningKey = "PlushTrailRunning"
    /// About 30 seconds of heartbeats plus the events between them.
    private static let keep = 80
    private static var lines: [String] = []
    private static var heartbeat: Timer?
    private static var observers: [NSObjectProtocol] = []
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    static func start() {
        let crash = (try? String(contentsOf: crashFileURL, encoding: .utf8)) ?? ""
        if UserDefaults.standard.bool(forKey: runningKey),
           let previous = try? String(contentsOf: file, encoding: .utf8), !previous.isEmpty {
            let last = previous.split(separator: "\n").suffix(4).joined(separator: " | ")
            let cause = crash.isEmpty
                ? "no crash recorded in the app (killed by the system)"
                : crash.split(separator: "\n").first.map(String.init) ?? "crash"
            RemoteLog.error("trail", "Previous run ended without warning: \(cause); last: \(last)",
                            details: crash.isEmpty ? previous : previous + "\n\n--- crash ---\n" + crash)
        }
        CrashCatcher.install(at: crashFileURL)
        lines = []
        running(true)
        note("launch")
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        observe()
        beat()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { beat() }
        }
    }

    /// Adds a line and writes the file straight away, so it's there even if the next instant is a crash.
    static func note(_ text: String) {
        lines.append("\(clock.string(from: .now)) \(text)")
        if lines.count > keep { lines.removeFirst(lines.count - keep) }
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Notes it and sends it to the laptop's log too.
    private static func event(_ text: String) {
        note(text)
        RemoteLog.info("trail", text)
    }

    private static func running(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: runningKey)
        UserDefaults.standard.synchronize()
    }

    private static func beat() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let size = scene?.effectiveGeometry.coordinateSpace.bounds.size ?? .zero
        let interface = scene.map { name($0.effectiveGeometry.interfaceOrientation) } ?? "none"
        let state = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        default: "background"
        }
        note("beat \(state) ui=\(interface) device=\(name(UIDevice.current.orientation)) window=\(Int(size.width))x\(Int(size.height)) "
            + "player=\(PlayerOrientation.mask == .portrait ? "closed" : "open") mem=\(MemoryUsage.summary) "
            + "thermal=\(name(ProcessInfo.processInfo.thermalState))")
    }

    private static func observe() {
        let center = NotificationCenter.default
        /// `detail` reads what's needed from the notification before hopping to the main actor.
        func on(_ name: Notification.Name, detail: @escaping @Sendable (Notification) -> String = { _ in "" },
                _ handle: @escaping @MainActor (String) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { notification in
                let text = detail(notification)
                MainActor.assumeIsolated { handle(text) }
            })
        }
        on(UIDevice.orientationDidChangeNotification) { _ in event("device turned \(name(UIDevice.current.orientation))") }
        on(UIApplication.didReceiveMemoryWarningNotification) { _ in event("memory warning, \(MemoryUsage.summary)") }
        on(ProcessInfo.thermalStateDidChangeNotification) { _ in event("thermal \(name(ProcessInfo.processInfo.thermalState))") }
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { _ in event("phone locking") }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { _ in event("phone unlocked") }
        on(UIApplication.willResignActiveNotification) { _ in event("resigning active") }
        on(UIApplication.didBecomeActiveNotification) { _ in
            running(true)
            event("active")
        }
        on(UIApplication.didEnterBackgroundNotification) { _ in
            event("background")
            running(false)
        }
        on(UIApplication.willTerminateNotification) { _ in
            note("terminating")
            running(false)
        }
        on(AVAudioSession.interruptionNotification, detail: { notification in
            (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
                ? "began" : "ended"
        }) { phase in event("audio interruption \(phase)") }
        on(AVAudioSession.mediaServicesWereResetNotification) { _ in event("media services reset") }
        on(AVPlayerItem.failedToPlayToEndTimeNotification, detail: { notification in
            (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error).map { String(describing: $0) } ?? "unknown"
        }) { error in event("player item failed: \(error)") }
        on(AVPlayerItem.playbackStalledNotification) { _ in event("playback stalled") }
    }

    /// The biggest layers on screen and how many there are. The system's drawing process ran out
    /// of memory (about 3.4 GB) during a rotation, so something being drawn is enormous.
    static func layers(_ moment: String) {
        var count = 0
        var biggest: [(area: CGFloat, text: String)] = []
        func visit(_ layer: CALayer, depth: Int) {
            count += 1
            let size = layer.bounds.size
            let area = size.width * size.height
            if area > 2_000_000 || size.width > 4000 || size.height > 4000 || !area.isFinite {
                let owner = layer.delegate.map { String(describing: type(of: $0)) } ?? String(describing: type(of: layer))
                biggest.append((area.isFinite ? area : .greatestFiniteMagnitude,
                                "\(owner) \(Int(min(size.width, 1e9)))x\(Int(min(size.height, 1e9))) @\(layer.contentsScale)x depth \(depth)"))
            }
            layer.sublayers?.forEach { visit($0, depth: depth + 1) }
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { visit(window.layer, depth: 0) }
        }
        let top = biggest.sorted { $0.area > $1.area }.prefix(6).map(\.text)
        note("layers \(moment): \(count) total" + (top.isEmpty ? ", none oversized" : "; big: " + top.joined(separator: " | ")))
    }

    private static func name(_ orientation: UIInterfaceOrientation) -> String {
        switch orientation {
        case .portrait: "portrait"
        case .portraitUpsideDown: "upsideDown"
        case .landscapeLeft: "landscapeLeft"
        case .landscapeRight: "landscapeRight"
        default: "unknown"
        }
    }

    private static func name(_ orientation: UIDeviceOrientation) -> String {
        switch orientation {
        case .portrait: "portrait"
        case .portraitUpsideDown: "upsideDown"
        case .landscapeLeft: "landscapeLeft"
        case .landscapeRight: "landscapeRight"
        case .faceUp: "faceUp"
        case .faceDown: "faceDown"
        default: "unknown"
        }
    }

    private static func name(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
