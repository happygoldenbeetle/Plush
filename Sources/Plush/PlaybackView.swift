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

/// Whether the player is up. The app behind it is hidden meanwhile: left drawn, Home (its glass
/// buttons and tab bar, its artwork) was turned along with every rotation, and that ran the
/// system's drawing process out of memory, dropping the phone to the lock screen.
@MainActor @Observable final class PlayerPresence {
    static let shared = PlayerPresence()
    var open = false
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

struct PlaybackScreen: View {
    let request: PlaybackRequest
    @Environment(\.dismiss) private var dismiss
    /// Remembered between titles so the player reopens the way it was last left.
    @AppStorage(PlayerOrientation.landscapeKey) private var landscape = false
    /// The way it was last left, read once on opening: the first layout is always portrait and
    /// overwrites `landscape` before the player has turned.
    @State private var opensLandscape = UserDefaults.standard.bool(forKey: PlayerOrientation.landscapeKey)
    /// Quality, speed and tracks to keep across Try Again.
    @State private var choices = PlayerModel.Choices.saved
    @State private var model: PlayerModel?
    @State private var playback: LocalPlayback?
    @State private var failure: String?
    @State private var attempt = 0
    /// Where the last player got to, kept across Try Again even if resolution fails.
    @State private var resumeFrom: Double = 0
    /// The video's length when already known (resuming, Try Again), shown before the stream loads.
    @State private var knownLength: Double = 0
    /// Where to reopen a partly downloaded video that was played or scrubbed past its saved part.
    @State private var continueFrom: Double?
    /// Set while closing so the rotation back to portrait isn't remembered as the user's choice.
    @State private var closing = false
    @State private var rotating = false
    /// The source picked from the gear menu while it opens; the current video keeps playing meanwhile.
    @State private var switchingSource: String?
    @State private var switchFailure: String?
    /// Which other sources have this film or episode, for the gear menu.
    @State private var availability = SourceAvailability()
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                PlayerView(model: model, title: request.title, source: playback?.provider,
                           sources: playback.flatMap { p in p.media.map { availability.listed($0, current: p.provider) } } ?? [],
                           checkingSources: playback?.media.map { availability.checking($0) } ?? false,
                           switchingSource: switchingSource, selectSource: selectSource, menuOpened: gearOpened,
                           landscape: landscape, rotating: rotating, rotate: rotate, close: close)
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
        .background(PlayerOrientationObserver(id: request.id, opensLandscape: opensLandscape, rotating: $rotating))
        .onAppear { PlayerPresence.shared.open = true }
        .task(id: attempt) { await load() }
        .task(id: switchingSource) {
            if let name = switchingSource { await switchSource(to: name) }
        }
        .alert("Couldn't switch source", isPresented: Binding(get: { switchFailure != nil }, set: { if !$0 { switchFailure = nil } })) {
            Button("OK") { switchFailure = nil }
        } message: { Text(switchFailure ?? "") }
        // What's already known is listed at once; the lookups wait a few seconds so they don't
        // compete with the video starting.
        .task(id: model.map(ObjectIdentifier.init)) {
            if model != nil, let playback, let media = playback.media { availability.showKnown(media, current: playback.provider) }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            checkSources()
        }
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
        .onDisappear {
            PlayerPresence.shared.open = false
            saveProgress(final: true)
            model?.choices.save()
            model?.stop()
            model = nil
            playback?.stop()
            playback = nil
            availability.cancel()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
    private func saveProgress(final: Bool) {
        guard let model, model.duration > 0 else { return }
        WatchProgress.shared.record(request, position: model.current, duration: model.duration, final: final, source: playback?.provider)
    }

    private func rotate() {
        guard !closing else { return }
        PlayerOrientation.force(landscape ? .portrait : .landscape, for: request.id)
    }
    private func close() {
        guard !closing else { return }
        closing = true
        // Back in portrait by now: the app shows again for the slide down.
        PlayerOrientation.close(for: request.id) {
            PlayerPresence.shared.open = false
            dismiss()
        }
    }
    /// Asks the other sources whether they have this film or episode. Answers already known are
    /// reused, so calling it again (opening the gear, a new source playing) costs nothing.
    private func checkSources() {
        guard !closing, let playback, let media = playback.media else { return }
        availability.check(media, current: playback.provider)
    }

    /// Opening the gear starts the checks if they haven't begun, and notes what it lists.
    private func gearOpened() {
        checkSources()
        guard let playback, let media = playback.media else { return }
        let listed = availability.listed(media, current: playback.provider)
        RemoteLog.info("sources", "\(request.title): gear opened listing \(listed.joined(separator: ", "))\(availability.checking(media) ? "; still checking" : "")")
    }

    private func selectSource(_ name: String) {
        guard switchingSource == nil, name != playback?.provider else {
            RemoteLog.info("sources", "\(request.title): picked \(name) but ignored (\(switchingSource.map { "already opening \($0)" } ?? "already playing it"))")
            return
        }
        RemoteLog.info("sources", "\(request.title): picked \(name); opening it")
        switchingSource = name
    }

    /// Keep the current player alive until the chosen source has a working stream, then carry on
    /// from the same point with the same quality, speed and tracks.
    private func switchSource(to name: String) async {
        do {
            let resolved = try await LocalPlayback.resolve(request, provider: name)
            guard !Task.isCancelled, !closing, let previous = model else {
                resolved.stop()
                RemoteLog.info("sources", "\(request.title): switch to \(name) dropped (\(Task.isCancelled ? "cancelled" : closing ? "player closing" : "no player"))")
                if !Task.isCancelled { switchingSource = nil }
                return
            }
            let position = previous.current
            let length = previous.duration
            let carried = previous.choices
            let playing = previous.isPlaying
            let next = PlayerModel(url: resolved.url, qualityURLs: resolved.qualityURLs, preferredAudioLanguage: resolved.preferredAudioLanguage, startAt: position, knownLength: length, choices: carried, diagnosticTitle: request.title) { [request] message in
                failure = message
                RemoteLog.error("playback", "\(request.title): stopped while playing", details: message)
            }
            previous.stop()
            playback?.stop()
            playback = resolved
            saveProgress(final: false)
            model = next
            resumeFrom = position
            knownLength = length
            choices = carried
            failure = nil
            if playing { next.player.play() }
            RemoteLog.info("playback", "\(request.title): switched to \(resolved.provider) at \(String(format: "%.1f", position)) seconds")
        } catch {
            guard !Task.isCancelled, !closing else {
                RemoteLog.info("sources", "\(request.title): switch to \(name) stopped (\(Task.isCancelled ? "cancelled" : "player closing"))")
                return
            }
            availability.markMissing(name)
            switchFailure = "\(name) couldn't play this title or episode. The current source is still playing."
            RemoteLog.warning("playback", "\(request.title): couldn't switch to \(name)", details: error.localizedDescription)
        }
        switchingSource = nil
    }

    /// Playing or seeking past the saved part of a download still arriving reopens it with
    /// whatever has been saved since, at `position` (or as close as is saved).
    private func continueSaved(from position: Double, savedUntil: Double, ended: Bool) -> Bool {
        guard !closing, failure == nil else { return true }
        let saved = DownloadManager.shared.savedSeconds(for: request) ?? 0
        guard saved > savedUntil + 5 else {
            guard ended else { return false }
            model?.player.pause()
            failure = "Only the first \(Int(savedUntil / 60)) min of this download is saved so far. Try again once more of it has downloaded."
            RemoteLog.info("playback", "\(request.title): reached the end of the saved part at \(String(format: "%.1f", savedUntil)) seconds; nothing more saved yet")
            return true
        }
        RemoteLog.info("playback", "\(request.title): past the saved part (\(String(format: "%.1f", savedUntil)) seconds); reopening at \(String(format: "%.1f", position)) with \(saved.isFinite ? String(format: "%.1f", saved) + " seconds" : "all of it") saved")
        continueFrom = position
        attempt += 1
        return true
    }

    private func load() async {
        switchingSource = nil
        // Opening a film or episode that was left part way through starts where it stopped.
        if model == nil, attempt == 0, resumeFrom == 0, let point = WatchProgress.shared.resumePoint(for: request) {
            resumeFrom = point
            knownLength = WatchProgress.shared.entry(for: request.item)?.duration ?? 0
        }
        // Try Again picks up where playback stopped rather than from the start.
        if let model {
            resumeFrom = continueFrom ?? model.current
            knownLength = model.duration
            choices = model.choices
        }
        continueFrom = nil
        model?.stop()
        model = nil
        playback?.stop()
        playback = nil
        failure = nil
        let started = ContinuousClock.now
        RemoteLog.info("playback", "Opening \(request.title); resume position \(String(format: "%.1f", resumeFrom)) seconds")
        do {
            // A title carries on from the source it last played from; Try Again uses the usual order.
            let remembered = attempt == 0 ? WatchProgress.shared.entry(for: request.item)?.source : nil
            let resolved = try await LocalPlayback.resolve(request, preferred: remembered)
            guard !Task.isCancelled, !closing else {
                resolved.stop()
                RemoteLog.info("playback", "\(request.title): closed before it started")
                return
            }
            let wait = (ContinuousClock.now - started).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
            RemoteLog.info("playback", "\(request.title): source ready from \(resolved.provider) after \(wait); handing stream to player")
            playback = resolved
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            // A download still arriving plays its saved part, so the bar uses the whole video's length.
            let next = PlayerModel(url: resolved.url, qualityURLs: resolved.qualityURLs, preferredAudioLanguage: resolved.preferredAudioLanguage, startAt: resumeFrom,
                                   knownLength: knownLength > 0 ? knownLength : resolved.length, savedUntil: resolved.savedUntil,
                                   choices: choices, diagnosticTitle: request.title) { [request] message in
                failure = message
                RemoteLog.error("playback", "\(request.title): stopped while playing", details: message)
            }
            if resolved.savedUntil > 0 {
                let savedUntil = resolved.savedUntil
                next.reachedSavedEnd = { position, ended in continueSaved(from: position, savedUntil: savedUntil, ended: ended) }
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
