import SwiftUI
import AVKit
import Combine

extension PlaybackRequest {
    /// Playing a title from a card: a show carries on where it was left (or with the episode after
    /// a finished one) and otherwise starts at the first episode; a film resumes by itself.
    @MainActor static func resuming(_ item: MediaItem) -> PlaybackRequest {
        guard item.mediaType == .tv else { return PlaybackRequest(item: item) }
        if let left = WatchProgress.shared.entry(for: item), let season = left.season, let episode = left.episode {
            return PlaybackRequest(item: item, season: season, episode: episode)
        }
        return PlaybackRequest(item: item, season: 1, episode: 1)
    }
}

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let item: MediaItem
    var season: Int? = nil
    var episode: Int? = nil
    var title: String {
        if let season, let episode { return "\(item.title) · S\(season) E\(episode)" }
        return item.title
    }
}

/// The app is portrait-only; the player widens this while it's open. The app delegate reads `mask`.
@MainActor enum PlayerOrientation {
    static let landscapeKey = "VelvetPlayerLandscape"
    static var mask: UIInterfaceOrientationMask = .portrait

    private static var lastForced = Date.distantPast
    /// A rotation asked for too soon after the last one, made once that one has had time to land.
    private static var pendingMask: UIInterfaceOrientationMask?
    private static var pendingTask: Task<Void, Never>?
    private static let spacing: TimeInterval = 0.6

    /// Lets the system rotate on its own within `newMask` (used when the phone itself turns).
    /// No forced geometry request, so it never fights a rotation iOS is already animating.
    static func allow(_ newMask: UIInterfaceOrientationMask) {
        guard newMask != mask else { return }
        mask = newMask
        refreshSupportedOrientations()
    }

    /// Rotates to `newMask`, even with the system rotation lock on. Requests are kept at least a
    /// rotation animation apart (stacking them mid-rotation can crash SpringBoard): one that comes
    /// too soon waits its turn rather than being dropped, and only the latest waiting one is made.
    static func force(_ newMask: UIInterfaceOrientationMask) {
        pendingMask = newMask
        let wait = spacing - Date.now.timeIntervalSince(lastForced)
        guard wait > 0 else { return applyPending() }
        guard pendingTask == nil else { return }
        pendingTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            pendingTask = nil
            applyPending()
        }
    }

    /// Forgets a waiting rotation into landscape (the player closed before it was made).
    static func cancelPendingLandscape() {
        if pendingMask != .portrait { pendingMask = nil }
    }

    private static func applyPending() {
        guard let newMask = pendingMask else { return }
        pendingMask = nil
        lastForced = .now
        mask = newMask
        refreshSupportedOrientations()
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: newMask)) { _ in }
    }

    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private static func refreshSupportedOrientations() {
        // Only the topmost presented controller decides orientation.
        var controller = scene?.keyWindow?.rootViewController
        while let next = controller?.presentedViewController { controller = next }
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct PlaybackScreen: View {
    let request: PlaybackRequest
    @Environment(\.dismiss) private var dismiss
    /// Remembered between titles so the player reopens the way it was last left.
    @AppStorage(PlayerOrientation.landscapeKey) private var landscape = false
    /// The way it was last left, read once on opening: the first layout is always portrait and
    /// overwrites `landscape` before the player has turned.
    @State private var opensLandscape = UserDefaults.standard.bool(forKey: PlayerOrientation.landscapeKey)
    /// Quality, speed and tracks to keep across Try Again.
    @State private var choices: PlayerModel.Choices?
    @State private var model: PlayerModel?
    @State private var playback: LocalPlayback?
    @State private var failure: String?
    @State private var attempt = 0
    /// Where the last player got to, kept across Try Again even if resolution fails.
    @State private var resumeFrom: Double = 0
    /// The video's length when already known (resuming, Try Again), shown before the stream loads.
    @State private var knownLength: Double = 0
    /// Set while closing so the rotation back to portrait isn't remembered as the user's choice.
    @State private var closing = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                PlayerView(model: model, title: request.title, source: playback?.provider, landscape: landscape, rotate: rotate, close: close)
            }
            if let failure {
                VStack(spacing: 16) {
                    Text("Couldn't start playback").font(.title3.bold())
                    Text(failure).font(.subheadline).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("Close", action: close)
                            .buttonStyle(.bordered).tint(.white)
                        Button("Try Again") { attempt += 1 }
                            .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                    }
                }
                .padding(28)
                .background(.black.opacity(0.9), in: .rect(cornerRadius: 16))
                .padding()
            } else if model == nil {
                VStack(spacing: 14) {
                    ProgressView().tint(.white)
                    Text("Opening \(request.title)").font(.subheadline)
                    Button("Cancel", action: close)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.top, 6)
                }
            }
        }
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task(id: attempt) { await load() }
        // Note how far it's got every few seconds, so a crash or a killed app loses little.
        .task(id: model.map(ObjectIdentifier.init)) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                saveProgress(final: false)
            }
        }
        // The real window shape is the source of truth for the icon and the remembered choice.
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide in
            if !closing { landscape = isWide }
        }
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            if UIDevice.current.orientation.isLandscape {
                // Already holding the phone sideways means rotation lock is off: just follow it.
                PlayerOrientation.allow(.allButUpsideDown)
            } else {
                PlayerOrientation.force(opensLandscape ? .landscape : .portrait)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // Only arrives when rotation lock is off. Hand rotation back to iOS once and let it
            // follow the phone; further turns need nothing from us.
            let device = UIDevice.current.orientation
            guard !closing, device.isLandscape || device == .portrait else { return }
            PlayerOrientation.allow(.allButUpsideDown)
        }
        .onDisappear {
            saveProgress(final: true)
            model?.stop()
            model = nil
            playback?.stop()
            playback = nil
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            PlayerOrientation.cancelPendingLandscape()
            if PlayerOrientation.mask != .portrait { PlayerOrientation.allow(.portrait) }
        }
    }
    private func saveProgress(final: Bool) {
        guard let model, model.duration > 0 else { return }
        WatchProgress.shared.record(request, position: model.current, duration: model.duration, final: final)
    }

    private func rotate() {
        PlayerOrientation.force(landscape ? .portrait : .landscape)
    }
    private func close() {
        guard !closing else { return }
        closing = true
        guard landscape else {
            PlayerOrientation.allow(.portrait)
            dismiss()
            return
        }
        // Rotate back first and dismiss once that animation is done, rather than both at once.
        PlayerOrientation.force(.portrait)
        PlayerOrientation.allow(.portrait)
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            dismiss()
        }
    }
    private func load() async {
        // Opening a film or episode that was left part way through starts where it stopped.
        if model == nil, attempt == 0, resumeFrom == 0, let point = WatchProgress.shared.resumePoint(for: request) {
            resumeFrom = point
            knownLength = WatchProgress.shared.entry(for: request.item)?.duration ?? 0
        }
        // Try Again picks up where playback stopped rather than from the start.
        if let model {
            resumeFrom = model.current
            knownLength = model.duration
            choices = model.choices
        }
        model?.stop()
        model = nil
        playback?.stop()
        playback = nil
        failure = nil
        let started = ContinuousClock.now
        RemoteLog.info("playback", "Opening \(request.title)")
        do {
            let resolved = try await LocalPlayback.resolve(request)
            guard !Task.isCancelled, !closing else {
                resolved.stop()
                RemoteLog.info("playback", "\(request.title): closed before it started")
                return
            }
            let wait = (ContinuousClock.now - started).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
            RemoteLog.info("playback", "\(request.title): playing from \(resolved.provider) after \(wait)")
            playback = resolved
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            let next = PlayerModel(url: resolved.url, qualityURLs: resolved.qualityURLs, preferredAudioLanguage: resolved.preferredAudioLanguage, startAt: resumeFrom, knownLength: knownLength, choices: choices) { [request] message in
                failure = message
                RemoteLog.error("playback", "\(request.title): stopped while playing", details: message)
            }
            model = next
            next.player.play()
        } catch {
            playback?.stop()
            playback = nil
            guard !Task.isCancelled else {
                RemoteLog.info("playback", "\(request.title): closed before it started")
                return
            }
            RemoteLog.error("playback", "\(request.title): couldn't start", details: String(describing: error))
            if let error = error as? URLError, [.cannotConnectToHost, .timedOut, .notConnectedToInternet, .cannotFindHost].contains(error.code) {
                failure = "The video source could not be reached. Check your internet connection and try again."
            } else { failure = error.localizedDescription }
        }
    }
}
