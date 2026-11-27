import SwiftUI
import AVKit
import UniformTypeIdentifiers
import MediaAccessibility

/// One rung of the stream's quality ladder, e.g. 1080p.
struct QualityOption: Hashable {
    let height: Int
    var label: String { "\(height)p" }
}

/// Playback state for the custom player: time, play/pause, speed, quality and audio/subtitle tracks.
@MainActor @Observable final class PlayerModel {
    /// What the viewer picked, carried over to the new player when Try Again reopens the stream.
    /// Tracks are matched by name, since the new stream's track objects are different ones.
    struct Choices {
        var rate: Float = 1
        var quality: QualityOption?
        var audio: String?
        /// nil means subtitles off.
        var subtitle: String?
        /// The tracks' languages ("en"), so "English", "English [CC]" and "CC" count as the same choice.
        var audioLanguage: String?
        var subtitleLanguage: String?
        /// False when the tracks hadn't loaded yet, so there's no audio/subtitle choice to restore.
        var hasTracks = false

        private static let savedKey = "PlushPlayerChoices"

        /// Quality, audio and subtitles as last left, for the next video. Speed starts at 1x.
        static var saved: Choices? {
            guard let stored = UserDefaults.standard.dictionary(forKey: savedKey) else { return nil }
            let height = stored["quality"] as? Int ?? 0
            return Choices(quality: height > 0 ? QualityOption(height: height) : nil,
                           audio: stored["audio"] as? String, subtitle: stored["subtitle"] as? String,
                           audioLanguage: stored["audioLanguage"] as? String, subtitleLanguage: stored["subtitleLanguage"] as? String,
                           hasTracks: true)
        }

        func save() {
            guard hasTracks else { return }
            var stored: [String: Any] = ["quality": quality?.height ?? 0]
            if let audio { stored["audio"] = audio }
            if let subtitle { stored["subtitle"] = subtitle }
            if let audioLanguage { stored["audioLanguage"] = audioLanguage }
            if let subtitleLanguage { stored["subtitleLanguage"] = subtitleLanguage }
            UserDefaults.standard.set(stored, forKey: Self.savedKey)
        }
    }

    var choices: Choices {
        Choices(rate: rate, quality: selectedQuality, audio: selectedAudio?.displayName,
                subtitle: selectedSubtitle?.displayName,
                audioLanguage: selectedAudio.flatMap(Self.language(of:)), subtitleLanguage: selectedSubtitle.flatMap(Self.language(of:)),
                hasTracks: audioGroup != nil || subtitleGroup != nil)
    }

    let player: AVPlayer
    private(set) var qualities: [QualityOption] = []
    /// `nil` means Auto: the player adapts to bandwidth.
    private(set) var selectedQuality: QualityOption?
    /// Height of the video currently on screen, shown next to Auto.
    private(set) var playingHeight = 0
    private(set) var current: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = true
    private(set) var rate: Float = 1
    private(set) var audioOptions: [AVMediaSelectionOption] = []
    private(set) var subtitleOptions: [AVMediaSelectionOption] = []
    private(set) var selectedAudio: AVMediaSelectionOption?
    private(set) var selectedSubtitle: AVMediaSelectionOption?
    var isScrubbing = false
    @ObservationIgnored private var audioGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var subtitleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var tracksTask: Task<Void, Never>?
    @ObservationIgnored private let failed: @MainActor (String) -> Void
    /// Set while a quality switch reloads the stream, so the playhead doesn't flash back to 0:00.
    @ObservationIgnored private var resumeAt: Double?
    /// Where to start once the stream is ready (picking up after Try Again, or a seek made before then).
    @ObservationIgnored private var startAt: Double?
    /// Where a seek is heading; the playhead stays there (instead of showing the old spot) until
    /// it lands.
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var seekID = 0
    /// Audio and subtitle choices waiting for the new stream's tracks to load.
    @ObservationIgnored private var pendingTracks: Choices?
    @ObservationIgnored private var brokeObserver: NSObjectProtocol?
    @ObservationIgnored private var stallTask: Task<Void, Never>?
    /// The stream as the server sent it, with every quality; Auto plays this.
    @ObservationIgnored private let originalAsset: AVURLAsset
    @ObservationIgnored private let qualityURLs: [Int: URL]
    /// The server's master playlist, fetched once the first time a quality is picked.
    @ObservationIgnored private var masterPlaylist: String?
    /// Serves the one-quality playlist for a picked quality (the resource loader holds it weakly).
    @ObservationIgnored private var variantLoader: VariantPlaylistLoader?
    @ObservationIgnored private var switchTask: Task<Void, Never>?
    /// A quality carried over by Try Again, locked once the new stream's qualities are known.
    @ObservationIgnored private var pendingLock: QualityOption?
    /// Set by a quality switch made while playing: the new item plays once it's ready.
    @ObservationIgnored private var playWhenReady = false
    @ObservationIgnored private let diagnosticTitle: String
    @ObservationIgnored private let handedToPlayer = Date.now
    @ObservationIgnored private var reportedPlaybackStart = false
    /// Where a partly downloaded video's saved part ends; 0 for anything whole.
    let savedUntil: Double
    /// Told the spot wanted and whether playback ran to the end; answers whether it reopens there.
    @ObservationIgnored var reachedSavedEnd: ((Double, Bool) -> Bool)?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    /// How long the player may sit buffering before it's treated as a lost connection.
    private static let stallLimit: Duration = .seconds(30)

    /// Seeks land on the nearest keyframe within this window instead of decoding to the exact
    /// frame, which is noticeably slower on streams. Half a second either way isn't visible.
    private static let seekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    /// The playhead is at (or within a second of) the end.
    var atEnd: Bool { duration > 0 && current >= duration - 1 }
    var hasAdaptiveQuality: Bool { originalAsset.url.pathExtension.lowercased() == "m3u8" }

    /// `knownLength` is the video's length when it's known ahead (resuming), so the time and the
    /// bar show from the first moment instead of "--:--".
    /// `savedUntil` is where a download still in progress stops being saved (0 when it's all
    /// there): the bar keeps the whole length, and playing or seeking past that point calls
    /// `reachedSavedEnd` with the spot wanted, so the stream can be reopened with more of it.
    init(url: URL, qualityURLs: [Int: URL] = [:], preferredAudioLanguage: String = "en", startAt: Double = 0, knownLength: Double = 0, savedUntil: Double = 0, choices: Choices? = nil, diagnosticTitle: String = "Video", failed: @escaping @MainActor (String) -> Void) {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        originalAsset = asset
        self.qualityURLs = qualityURLs
        player = AVPlayer(playerItem: item)
        // No AirPlay video: the picture always stays on the phone.
        player.allowsExternalPlayback = false
        self.failed = failed
        self.diagnosticTitle = diagnosticTitle
        self.savedUntil = savedUntil
        // Not past the saved part: a few seconds before its end at most.
        let startAt = savedUntil > 0 ? min(startAt, max(0, savedUntil - 3)) : startAt
        if startAt > 0 {
            self.startAt = startAt
            current = startAt
            Self.preseek(item, to: startAt)
        }
        if knownLength > 0 { duration = knownLength }
        if let choices {
            rate = choices.rate
            player.defaultRate = choices.rate
            if let quality = choices.quality {
                selectedQuality = quality
                item.preferredMaximumResolution = Self.cap(for: quality)
                pendingLock = quality
            }
            if choices.hasTracks { pendingTracks = choices }
        }
        player.setMediaSelectionCriteria(
            AVPlayerMediaSelectionCriteria(preferredLanguages: [preferredAudioLanguage], preferredMediaCharacteristics: nil),
            forMediaCharacteristic: .audible
        )
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        observations = [
            player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let status = player.timeControlStatus
                let reason = player.reasonForWaitingToPlay?.rawValue ?? "unknown"
                Task { @MainActor in
                    guard let self else { return }
                    self.isPlaying = status != .paused
                    self.isBuffering = status == .waitingToPlayAtSpecifiedRate
                    if status == .playing && !self.reportedPlaybackStart {
                        self.reportedPlaybackStart = true
                        RemoteLog.info("player", "\(self.diagnosticTitle): playback started \(String(format: "%.1f", Date.now.timeIntervalSince(self.handedToPlayer))) seconds after source handoff")
                    } else if status == .waitingToPlayAtSpecifiedRate {
                        RemoteLog.info("player", "\(self.diagnosticTitle): waiting for playback (\(reason))")
                    }
                    self.watchForStall()
                }
            },
        ]
        observe(item)
    }

    /// Buffering that never ends (the laptop went to sleep, Wi-Fi dropped) is reported as an error
    /// with Try Again, instead of a spinner that goes on forever.
    private func watchForStall() {
        stallTask?.cancel()
        guard isBuffering else { return }
        stallTask = Task { [weak self] in
            try? await Task.sleep(for: Self.stallLimit)
            guard !Task.isCancelled, let self, self.isBuffering else { return }
            self.streamBroke("The stream stopped loading. Check your internet connection and try again.")
        }
    }

    private func streamBroke(_ message: String) {
        stallTask?.cancel()
        player.pause()
        failed(message)
    }

    private func observe(_ item: AVPlayerItem) {
        // A stream that breaks partway through doesn't change the item's status; it posts this.
        if let brokeObserver { NotificationCenter.default.removeObserver(brokeObserver) }
        brokeObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = error?.localizedDescription ?? "The stream stopped partway through."
            MainActor.assumeIsolated { self?.streamBroke(message) }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if savedUntil > 0 {
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    _ = self.reachedSavedEnd?(max(self.current, self.savedUntil), true)
                }
            }
        }
        itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription ?? "This stream couldn't be played. Try again."
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if status == .failed {
                    // A failed quality switches to Auto visibly; retaining the old selection
                    // would claim 1080p even when the original stream is only 720p.
                    if item.asset !== self.originalAsset {
                        let attempted = self.selectedQuality?.label ?? "selected quality"
                        self.selectedQuality = nil
                        self.pendingLock = nil
                        RemoteLog.warning("player", "\(self.diagnosticTitle): \(attempted) failed; returning to Auto", details: message)
                        self.install(self.originalAsset, cap: nil, carrying: self.choices)
                    } else {
                        self.failed(message)
                    }
                }
                if status == .readyToPlay {
                    self.itemReady(item)
                }
            }
        }
    }

    /// Points a new item at `seconds` before it loads, so it buffers from there rather than from
    /// the beginning and then seeking (about 2 seconds more on a resume). Only the form without a
    /// completion handler is allowed before the item is ready; itemReady checks it took.
    private static func preseek(_ item: AVPlayerItem, to seconds: Double) {
        item.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                  toleranceBefore: Self.seekTolerance, toleranceAfter: Self.seekTolerance, completionHandler: nil)
    }

    private func itemReady(_ item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        if let start = startAt {
            startAt = nil
            let landed = item.currentTime().seconds
            if landed.isFinite, abs(landed - start) < 2 {
                current = landed
                RemoteLog.info("player", "\(diagnosticTitle): started at \(String(format: "%.1f", landed)) seconds without a seek")
            } else {
                seek(to: start)
            }
        }
        if playWhenReady {
            playWhenReady = false
            player.play()
        }
        loadTracks(for: item)
    }

    /// Play after the end starts the video over.
    func togglePlay() {
        playWhenReady = false
        if isPlaying {
            player.pause()
        } else {
            if atEnd { seek(to: 0) }
            player.play()
        }
    }

    func skip(_ seconds: Double) { seek(to: current + seconds) }

    func seek(to seconds: Double) {
        seek(to: seconds, retriesLeft: 2)
    }

    private func seek(to seconds: Double, retriesLeft: Int) {
        guard seconds.isFinite else { return }
        var wanted = min(max(seconds, 0), duration > 0 ? duration : seconds)
        if savedUntil > 0, wanted > savedUntil - 1 {
            // Nothing more saved yet: as far as it goes.
            if reachedSavedEnd?(wanted, false) == true { return }
            wanted = max(0, savedUntil - 2)
        }
        let target = wanted
        current = target
        resumeAt = nil
        seekID += 1
        let id = seekID
        // Before the stream is ready a seek would be lost (and the Try Again position would then
        // win), so it becomes the starting point instead.
        guard let item = player.currentItem, item.status == .readyToPlay else {
            startAt = target
            return
        }
        startAt = nil
        seekTarget = target
        RemoteLog.info("player", "\(diagnosticTitle): seeking to \(String(format: "%.1f", target)) seconds")
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: Self.seekTolerance, toleranceAfter: Self.seekTolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekID == id, self.player.currentItem === item else { return }
                if finished {
                    self.seekTarget = nil
                    RemoteLog.info("player", "\(self.diagnosticTitle): seek completed at \(String(format: "%.1f", item.currentTime().seconds)) seconds")
                } else if retriesLeft > 0 {
                    RemoteLog.warning("player", "\(self.diagnosticTitle): seek interrupted; retaining \(String(format: "%.1f", target)) seconds")
                    try? await Task.sleep(for: .milliseconds(150))
                    guard self.seekID == id, self.player.currentItem === item else { return }
                    self.seek(to: target, retriesLeft: retriesLeft - 1)
                } else {
                    self.streamBroke("The saved playback position could not be restored. Try again.")
                }
            }
        }
    }

    func setRate(_ value: Float) {
        rate = value
        player.defaultRate = value
        if isPlaying { player.rate = value }
    }

    /// Plays exactly `option`'s quality; `nil` returns to Auto. The player's own size limit is only
    /// a ceiling (on a slow start it happily stays at 480p under a 1080p limit), so a picked quality
    /// plays a copy of the stream's playlist that lists only that quality. The stream is reloaded
    /// at the same moment, as YouTube does, so the change shows within a second.
    func selectQuality(_ option: QualityOption?) {
        guard option != selectedQuality else { return }
        selectedQuality = option
        apply(option)
    }

    private func apply(_ option: QualityOption?) {
        guard let current = player.currentItem else { return }
        switchTask?.cancel()
        // Back to Auto on the full stream: just lift the limit and keep what's buffered.
        if option == nil, current.asset === originalAsset {
            current.preferredMaximumResolution = .zero
            return
        }
        let carried = choices
        switchTask = Task { [weak self] in
            var locked: AVURLAsset?
            if let option { locked = await self?.lockedAsset(for: option) }
            guard !Task.isCancelled, let self, self.selectedQuality == option else { return }
            // No playlist to narrow down (or no match): the full stream, limited to that quality.
            self.install(locked ?? self.originalAsset, cap: locked == nil ? option.map(Self.cap) : nil, carrying: carried)
        }
    }

    /// Swaps in a new item for `asset` at the current moment, keeping the audio and subtitles.
    private func install(_ asset: AVURLAsset, cap: CGSize?, carrying carried: Choices) {
        guard let old = player.currentItem else { return }
        // Mid-switch, the new item's own time isn't there yet; the moment we're heading to is.
        let seconds = startAt ?? seekTarget ?? resumeAt ?? old.currentTime().seconds
        let time = CMTime(seconds: seconds.isFinite ? seconds : current, preferredTimescale: 600)
        let item = AVPlayerItem(asset: asset)
        if let cap { item.preferredMaximumResolution = cap }
        if asset === old.asset {
            for group in [audioGroup, subtitleGroup].compactMap({ $0 }) {
                item.select(old.currentMediaSelection.selectedMediaOption(in: group), in: group)
            }
        } else if carried.hasTracks {
            // A different playlist has its own track objects: matched by name once they load.
            pendingTracks = carried
        }
        // A new item can come up paused (a stream that's slow to answer), so playing carries over.
        let wasPlaying = playWhenReady || player.timeControlStatus != .paused
        current = time.seconds
        resumeAt = time.seconds
        startAt = time.seconds
        seekTarget = nil
        seekID += 1
        RemoteLog.info("player", "\(diagnosticTitle): quality reload retains \(String(format: "%.1f", time.seconds)) seconds")
        playWhenReady = wasPlaying
        observe(item)
        player.replaceCurrentItem(with: item)
        Self.preseek(item, to: time.seconds)
        // The replacement has no playable timeline yet. itemReady performs the retained seek if
        // the early one didn't take.
    }

    /// The stream with only `option`'s quality in its playlist, or nil if that can't be made.
    private func lockedAsset(for option: QualityOption) async -> AVURLAsset? {
        if let url = qualityURLs[option.height] { return AVURLAsset(url: url) }
        let base = originalAsset.url
        guard base.pathExtension.lowercased() == "m3u8" else { return nil }
        if masterPlaylist == nil { masterPlaylist = await Self.fetchPlaylist(base) }
        guard let master = masterPlaylist,
              let single = VariantPlaylist.only(height: option.height, in: master, base: base) else { return nil }
        let loader = VariantPlaylistLoader(playlist: Data(single.utf8))
        let asset = AVURLAsset(url: URL(string: "\(VariantPlaylistLoader.scheme)://local/\(option.height)p-\(UUID().uuidString).m3u8")!)
        asset.resourceLoader.setDelegate(loader, queue: .global(qos: .userInitiated))
        variantLoader = loader
        return asset
    }

    private static func fetchPlaylist(_ url: URL) async -> String? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8),
              text.contains("#EXT-X-STREAM-INF") else { return nil }
        return text
    }

    /// Largest picture size allowed for `quality` (any width, up to that height).
    private static func cap(for quality: QualityOption) -> CGSize {
        CGSize(width: 100_000, height: Double(quality.height) + 1)
    }

    func selectAudio(_ option: AVMediaSelectionOption) {
        guard let audioGroup else { return }
        player.currentItem?.select(option, in: audioGroup)
        refreshSelection()
    }

    /// `nil` turns subtitles off.
    func selectSubtitle(_ option: AVMediaSelectionOption?) {
        guard let subtitleGroup else { return }
        player.currentItem?.select(option, in: subtitleGroup)
        refreshSelection()
    }

    func stop() {
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observations.forEach { $0.invalidate() }
        observations = []
        itemObservation?.invalidate()
        itemObservation = nil
        tracksTask?.cancel()
        tracksTask = nil
        switchTask?.cancel()
        switchTask = nil
        variantLoader = nil
        stallTask?.cancel()
        stallTask = nil
        if let brokeObserver { NotificationCenter.default.removeObserver(brokeObserver) }
        brokeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        reachedSavedEnd = nil
        player.replaceCurrentItem(with: nil)
    }

    private func tick(_ time: CMTime) {
        // Not while heading somewhere (a seek, a quality switch, the starting point): the player
        // still reports the old spot until it gets there.
        if !isScrubbing, resumeAt == nil, startAt == nil, seekTarget == nil, time.seconds.isFinite { current = time.seconds }
        guard let item = player.currentItem else { return }
        // The saved part of a download is shorter than the video; the bar keeps the whole length.
        if item.duration.seconds.isFinite, item.duration.seconds > 0 { duration = savedUntil > 0 ? max(duration, item.duration.seconds) : item.duration.seconds }
        let size = item.presentationSize.height
        let height = size.isFinite ? Int(size.rounded()) : 0
        if height != playingHeight {
            playingHeight = height
            if height > 0 {
                let width = item.presentationSize.width
                let selection = selectedQuality?.label ?? "Auto"
                let bitrate = item.accessLog()?.events.last?.indicatedBitrate ?? 0
                RemoteLog.info("player", "\(diagnosticTitle): video presentation \(width.isFinite ? Int(width.rounded()) : 0)x\(height), selected \(selection), indicated bitrate \(Int(max(0, bitrate.isFinite ? bitrate : 0))) bps")
            }
        }
    }

    /// Reads the audio, subtitle and quality lists. The model isn't held while the stream's
    /// metadata loads, and `stop()` cancels it, so a player closed mid-load is freed straight away
    /// instead of lingering until a slow server answers.
    private func loadTracks(for item: AVPlayerItem) {
        tracksTask?.cancel()
        let asset = item.asset
        tracksTask = Task { [weak self] in
            let audio = try? await asset.loadMediaSelectionGroup(for: .audible)
            let subtitles = try? await asset.loadMediaSelectionGroup(for: .legible)
            var heights: Set<Int> = []
            if let urlAsset = asset as? AVURLAsset, let variants = try? await urlAsset.load(.variants) {
                // Several variants can share a height (different codecs/audio); list each height once.
                heights = Set(variants.compactMap { variant -> Int? in
                    guard let size = variant.videoAttributes?.presentationSize, size.height > 0 else { return nil }
                    return Int(size.height.rounded())
                })
            }
            // Dropped if the player closed, or a quality switch replaced the item meanwhile.
            guard !Task.isCancelled, let self, self.player.currentItem === item else { return }
            self.audioGroup = audio
            self.subtitleGroup = subtitles
            if let wanted = self.pendingTracks {
                self.pendingTracks = nil
                if let audio, let match = Self.match(wanted.audio, wanted.audioLanguage, in: audio.options) {
                    item.select(match, in: audio)
                }
                if let subtitles {
                    let options = subtitles.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                    item.select(wanted.subtitle == nil ? nil : Self.match(wanted.subtitle, wanted.subtitleLanguage, in: options), in: subtitles)
                }
            }
            self.refreshSelection()
            // A locked stream lists just its one quality; the menu keeps the full stream's list.
            if asset === self.originalAsset {
                self.qualities = heights.union(self.qualityURLs.keys).map { QualityOption(height: $0) }.sorted { $0.height > $1.height }
                if let quality = self.pendingLock {
                    self.pendingLock = nil
                    if self.qualities.contains(quality) {
                        // The stream's only quality (as with most downloads) is already what's
                        // playing; locking it would reload the video just after it started.
                        if self.qualities.count > 1 { self.apply(quality) }
                    } else {
                        // A remembered quality this stream doesn't have: Auto instead.
                        self.selectedQuality = nil
                        item.preferredMaximumResolution = .zero
                    }
                }
            }
        }
    }

    /// The track with the same name, or failing that one in the same language.
    private static func match(_ name: String?, _ language: String?, in options: [AVMediaSelectionOption]) -> AVMediaSelectionOption? {
        if let name, let exact = options.first(where: { $0.displayName == name }) { return exact }
        guard let language else { return nil }
        return options.first { Self.language(of: $0) == language }
    }

    /// The track's base language, e.g. "en" for "en-US". A track with no language tag named "CC"
    /// or "SDH" is taken as English.
    private static func language(of option: AVMediaSelectionOption) -> String? {
        let tag = option.extendedLanguageTag ?? option.locale?.identifier
        if let tag, let base = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first, !base.isEmpty, base.lowercased() != "und" {
            return base.lowercased()
        }
        let name = option.displayName.uppercased()
        return name.contains("CC") || name.contains("SDH") || name.contains("ENGLISH") ? "en" : nil
    }

    private func refreshSelection() {
        guard let item = player.currentItem else { return }
        audioOptions = audioGroup?.options ?? []
        subtitleOptions = (subtitleGroup?.options ?? []).filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        selectedAudio = audioGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        selectedSubtitle = subtitleGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
    }
}

/// Narrows an HLS master playlist down to one quality. Everything else (audio and subtitle
/// renditions, keys) is kept, and every address is made absolute so the copy works from anywhere.
enum VariantPlaylist {
    static func only(height: Int, in master: String, base: URL) -> String? {
        var out: [String] = []
        var kept = 0
        let lines = master.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                // The variant's address is the next line that isn't blank.
                var next = index + 1
                while next < lines.count, lines[next].isEmpty { next += 1 }
                if next < lines.count, Self.height(of: line) == height {
                    out.append(Self.absoluteURIs(in: line, base: base))
                    out.append(Self.absolute(lines[next], base: base))
                    kept += 1
                }
                index = next + 1
                continue
            }
            if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") {
                // Trick-play variants aren't needed (and may be other qualities).
            } else if line.hasPrefix("#") {
                out.append(Self.absoluteURIs(in: line, base: base))
            } else if !line.isEmpty {
                out.append(Self.absolute(line, base: base))
            }
            index += 1
        }
        return kept > 0 ? out.joined(separator: "\n") + "\n" : nil
    }

    /// The height in `RESOLUTION=1920x1080`.
    private static func height(of tag: String) -> Int? {
        guard let range = tag.range(of: "RESOLUTION=") else { return nil }
        let value = tag[range.upperBound...].prefix { $0.isNumber || $0 == "x" }
        return value.split(separator: "x").last.flatMap { Int($0) }
    }

    private static func absolute(_ uri: String, base: URL) -> String {
        URL(string: uri, relativeTo: base)?.absoluteString ?? uri
    }

    /// Rewrites a tag's `URI="…"` attribute (audio and subtitle renditions, keys) to be absolute.
    private static func absoluteURIs(in tag: String, base: URL) -> String {
        guard let start = tag.range(of: "URI=\""),
              let end = tag[start.upperBound...].firstIndex(of: "\"") else { return tag }
        let uri = String(tag[start.upperBound..<end])
        return tag.replacingCharacters(in: start.upperBound..<end, with: absolute(uri, base: base))
    }
}

/// Hands AVFoundation the one-quality playlist from memory, under a made-up address scheme. The
/// video and audio segments it lists still load straight from the server.
final class VariantPlaylistLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "plush-variant"
    private let playlist: Data

    init(playlist: Data) { self.playlist = playlist }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.scheme else { return false }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = UTType.m3uPlaylist.identifier
            info.contentLength = Int64(playlist.count)
            info.isByteRangeAccessSupported = false
        }
        if let request = loadingRequest.dataRequest {
            let start = Int(request.requestedOffset)
            if start < playlist.count { request.respond(with: playlist.subdata(in: start..<playlist.count)) }
        }
        loadingRequest.finishLoading()
        return true
    }
}

/// Full-screen custom player: video plus Liquid Glass controls laid out like the system player.
/// Settings › Player › Show Video Source: names where the video comes from under the title.
enum PlayerSource {
    static let showKey = "PlushShowVideoSource"
}

struct PlayerView: View {
    let model: PlayerModel
    let title: String
    /// Where the video comes from ("VixSrc", "Downloaded"), shown when Settings asks for it.
    var source: String?
    /// The sources the gear menu offers: the one playing and those known to have this title, in
    /// the order they're tried.
    var sources: [String] = []
    /// Other sources are still being asked whether they have it.
    var checkingSources = false
    var switchingSource: String? = nil
    var selectSource: (String) -> Void = { _ in }
    /// The gear menu opened: a chance to start checking sources if that hasn't begun.
    var menuOpened: () -> Void = {}
    let landscape: Bool
    var rotating = false
    let rotate: () -> Void
    let close: () -> Void
    @State private var visible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrubValue: Double = 0
    @State private var fill = false
    @State private var menuOpen = false
    @State private var locked = false
    @State private var showUnlock = false
    @State private var width: CGFloat = 0
    /// Bumped by each skip, spinning that button's arrow as the system player does.
    @State private var backSpins = 0
    @State private var forwardSpins = 0
    /// With the controls hidden, a double tap shows just its skip button for a moment (true: ahead).
    @State private var skipFlash: Bool?
    @State private var flashTask: Task<Void, Never>?
    @State private var playTaps = 0
    @AppStorage(PlayerSource.showKey) private var showSource = false
    /// The system-wide subtitle style, mirrored here so the menu's tick follows a change.
    @State private var captionStyle = CaptionStyles.active

    private static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        ZStack {
            PlayerSurface(player: model.player, fill: fill)
                .ignoresSafeArea()
            // Catches taps and swipes on the video itself; controls sit above it.
            Color.clear
                .contentShape(.rect)
                .ignoresSafeArea()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                // Double tap the left or right third to go back or ahead 10 seconds.
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { doubleTap(at: $0.location.x) }
                        .exclusively(before: TapGesture().onEnded {
                            if locked { toggleUnlock() } else { visible ? hide() : poke() }
                        })
                )
                .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
                    // A clear, mostly vertical pull downwards closes the player.
                    let moved = drag.translation
                    if !locked, moved.height > 120, moved.height > abs(moved.width) * 2 { close() }
                })
                // Pinch to fill the screen (or back), allowed while locked too.
                .simultaneousGesture(MagnifyGesture().onEnded { fill = $0.magnification > 1 })
            if let skipFlash, !visible || locked {
                skipFlashView(forward: skipFlash)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            if locked {
                if model.isBuffering { ProgressView().controlSize(.large).tint(.white) }
                if showUnlock { unlockButton.transition(.opacity) }
            } else if visible {
                controls.transition(.opacity)
            } else if model.isBuffering {
                ProgressView().controlSize(.large).tint(.white)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: visible)
        .animation(.easeInOut(duration: 0.25), value: showUnlock)
        .animation(.easeInOut(duration: 0.25), value: fill)
        .animation(.easeInOut(duration: 0.2), value: skipFlash)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: backSpins + forwardSpins)
        .onAppear(perform: scheduleHide)
        .onChange(of: rotating) { _, inTransition in
            hideTask?.cancel()
            if !inTransition {
                if !model.isPlaying, !locked { visible = true }
                scheduleHide()
            }
        }
        .onChange(of: model.isPlaying) { _, playing in
            guard !rotating else { hideTask?.cancel(); return }
            // Paused video keeps its controls up, like the system player (unless the screen is locked).
            if playing { scheduleHide() } else if !locked { hideTask?.cancel(); visible = true }
        }
    }

    /// Skips 10 seconds on the sides, locked or not (the lock only keeps the controls away).
    private func doubleTap(at x: CGFloat) {
        let forward: Bool
        if x < width / 3 { forward = false } else if x > width * 2 / 3 { forward = true } else {
            // The middle has no skip: treat it as a single tap.
            if locked { toggleUnlock() } else { visible ? hide() : poke() }
            return
        }
        model.skip(forward ? 10 : -10)
        if forward { forwardSpins += 1 } else { backSpins += 1 }
        if visible {
            poke()
            return
        }
        skipFlash = forward
        flashTask?.cancel()
        flashTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            skipFlash = nil
        }
    }

    /// Just the one skip button, where it sits among the controls.
    private func skipFlashView(forward: Bool) -> some View {
        HStack(spacing: landscape ? 28 : 20) {
            ForEach([false, true], id: \.self) { side in
                if side == forward {
                    skipIcon(forward: side)
                        .frame(width: 60, height: 60)
                        .pressGlow(side ? forwardSpins : backSpins, in: .circle)
                } else {
                    Color.clear.frame(width: 60, height: 60)
                }
                if !side { Color.clear.frame(width: 80, height: 80) }
            }
        }
    }

    private func skipIcon(forward: Bool) -> some View {
        Image(systemName: forward ? "goforward.10" : "gobackward.10")
            .font(.system(size: 26, weight: .bold))
            .foregroundStyle(.white)
            .symbolEffect(forward ? .rotate.clockwise.byLayer : .rotate.counterClockwise.byLayer,
                          value: forward ? forwardSpins : backSpins)
    }

    /// While locked, a tap only reveals this; everything else ignores touches.
    private var unlockButton: some View {
        VStack {
            HStack {
                Spacer()
                glassCircle("lock.fill", label: "Unlock controls") {
                    locked = false
                    showUnlock = false
                    poke()
                }
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func lock() {
        locked = true
        visible = false
        flashUnlock()
    }

    /// While locked, a tap shows the unlock button and the next one hides it, like the controls.
    private func toggleUnlock() {
        if showUnlock {
            hideTask?.cancel()
            showUnlock = false
        } else {
            flashUnlock()
        }
    }

    private func flashUnlock() {
        showUnlock = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            showUnlock = false
        }
    }

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.5), .clear, .clear, .black.opacity(0.6)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            centerButtons
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            glassCircle("xmark", label: "Close", action: close)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                if showSource, let source {
                    Text(source)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .shadow(color: .black.opacity(0.5), radius: 4)
            Spacer(minLength: 0)
            glassCircle("lock.open", label: "Lock controls", action: lock)
        }
    }

    private var centerButtons: some View {
        HStack(spacing: landscape ? 28 : 20) {
            skipButton(forward: false)
            Button { playTaps += 1; model.togglePlay(); poke() } label: {
                ZStack {
                    if model.isBuffering {
                        ProgressView().controlSize(.large).tint(.white)
                    } else {
                        Image(systemName: model.isPlaying ? "pause.fill" : model.atEnd ? "arrow.counterclockwise" : "play.fill")
                            .font(.system(size: 34))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 80, height: 80)
                .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .pressGlow(playTaps, in: .circle)
            .accessibilityLabel(model.isPlaying ? "Pause" : model.atEnd ? "Play Again" : "Play")
            skipButton(forward: true)
        }
    }

    private func skipButton(forward: Bool) -> some View {
        Button {
            model.skip(forward ? 10 : -10)
            if forward { forwardSpins += 1 } else { backSpins += 1 }
            poke()
        } label: {
            skipIcon(forward: forward)
                .frame(width: 60, height: 60)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .pressGlow(forward ? forwardSpins : backSpins, in: .circle)
        .accessibilityLabel(forward ? "Forward 10 seconds" : "Back 10 seconds")
    }

    private var bottomBar: some View {
        VStack(alignment: .trailing, spacing: 10) {
            HStack(spacing: 10) {
                glassCircle(landscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate",
                            animatePress: false,
                            label: landscape ? "Rotate to portrait" : "Rotate to landscape") {
                    // Keep the same glass surfaces alive while UIKit rotates the window.
                    hideTask?.cancel()
                    rotate()
                }
                HStack(spacing: 0) {
                    speedMenu
                    if !model.subtitleOptions.isEmpty || model.audioOptions.count > 1 { subtitleMenu }
                    qualityMenu
                }
                .padding(.horizontal, 4)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            HStack(spacing: 12) {
                Text(clock(model.isScrubbing ? scrubValue : model.current))
                // Not draggable until the video's length is known (it has no range before then).
                // A length that isn't a number would make an invalid range, which crashes.
                Slider(value: scrubBinding, in: 0...(model.duration.isFinite ? max(model.duration, 1) : 1)) { editing in
                    if editing {
                        scrubValue = model.current
                        model.isScrubbing = true
                        hideTask?.cancel()
                    } else {
                        model.seek(to: scrubValue)
                        model.isScrubbing = false
                        poke()
                    }
                }
                .tint(.white)
                .disabled(model.duration <= 0)
                Text(model.duration > 0 ? "-" + clock(model.duration - (model.isScrubbing ? scrubValue : model.current)) : "--:--")
            }
            .font(.footnote.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 18)
            .frame(height: 48)
            .glassEffect(.regular, in: .capsule)
        }
    }

    private var qualityMenu: some View {
        let defaultName = model.hasAdaptiveQuality ? "Auto" : "Default"
        let auto = model.playingHeight > 0 ? "\(defaultName) (\(model.playingHeight)p)" : defaultName
        // A single rung would just repeat Auto, so it's only listed when there's a real choice.
        let qualityChoices = [PlayerMenuChoice(title: auto, selected: model.selectedQuality == nil) { model.selectQuality(nil) }]
            + (model.qualities.count > 1 ? model.qualities : []).map { option in
                PlayerMenuChoice(title: option.label, selected: model.selectedQuality == option) { model.selectQuality(option) }
            }
        // Downloads have no sources to switch to, so the gear stays a plain quality list for them.
        guard !sources.isEmpty else { return menu("gearshape", title: "Quality", [PlayerMenuSection(title: "", inline: true, qualityChoices)]) }
        let sourceChoices = sources.map { name in
            PlayerMenuChoice(title: name, selected: source == name, enabled: switchingSource == nil) { selectSource(name) }
        } + (checkingSources ? [PlayerMenuChoice(title: "Checking sources…", selected: false, enabled: false) {}] : [])
        return menu("gearshape", title: "Playback Settings", [
            PlayerMenuSection(title: "Quality", inline: true, qualityChoices),
            PlayerMenuSection(title: "Source", subtitle: switchingSource.map { "Opening \($0)…" } ?? source, inline: false, sourceChoices)
        ], onOpen: menuOpened)
    }

    private var speedMenu: some View {
        menu("gauge.with.needle", title: "Playback Speed", Self.speeds.map { speed in
            PlayerMenuChoice(title: speed == 1 ? "Normal" : "\(speed.formatted())×", selected: model.rate == speed) { model.setRate(speed) }
        })
    }

    /// Laid out like the system player's: the subtitle tracks, then Audio (when there's more than one
    /// language) and the system-wide subtitle Style, each opening its own list.
    private var subtitleMenu: some View {
        var sections: [PlayerMenuSection] = []
        if !model.subtitleOptions.isEmpty {
            sections.append(PlayerMenuSection(title: "Subtitles", inline: true,
                [PlayerMenuChoice(title: "Off", selected: model.selectedSubtitle == nil) { model.selectSubtitle(nil) }]
                + model.subtitleOptions.map { option in
                    PlayerMenuChoice(title: option.displayName, selected: model.selectedSubtitle == option) { model.selectSubtitle(option) }
                }))
        }
        if model.audioOptions.count > 1 {
            sections.append(PlayerMenuSection(title: "Audio", subtitle: model.selectedAudio?.displayName, inline: false,
                model.audioOptions.map { option in
                    PlayerMenuChoice(title: option.displayName, selected: model.selectedAudio == option) { model.selectAudio(option) }
                }))
        }
        let styles = CaptionStyles.all
        if !model.subtitleOptions.isEmpty, !styles.isEmpty {
            sections.append(PlayerMenuSection(title: "Style", subtitle: styles.first { $0.id == captionStyle }?.name, inline: false,
                styles.map { style in
                    PlayerMenuChoice(title: style.name, selected: style.id == captionStyle) {
                        CaptionStyles.activate(style.id)
                        captionStyle = style.id
                    }
                }))
        }
        return menu("captions.bubble", title: "", sections)
    }

    private var scrubBinding: Binding<Double> {
        Binding(get: { model.isScrubbing ? scrubValue : model.current }, set: { scrubValue = $0 })
    }

    /// Controls stay up while a menu is open and start their fade timer again once it closes.
    private func menu(_ symbol: String, title: String, _ choices: [PlayerMenuChoice]) -> some View {
        menu(symbol, title: title, [PlayerMenuSection(title: "", inline: true, choices)])
    }

    private func menu(_ symbol: String, title: String, _ sections: [PlayerMenuSection], onOpen: (() -> Void)? = nil) -> some View {
        PlayerMenuButton(symbol: symbol, title: title, sections: sections) { open in
            if open { captionStyle = CaptionStyles.active; onOpen?() }
            menuOpen = open
            if open { hideTask?.cancel(); visible = true } else { scheduleHide() }
        }
        .frame(width: 44, height: 44)
    }

    private func glassCircle(_ symbol: String, size: CGFloat = 44, font: Font = .body.weight(.semibold),
                             animatePress: Bool = true,
                             label: String, action: @escaping () -> Void) -> some View {
        GlassCircleButton(symbol: symbol, size: size, font: font, animatePress: animatePress, label: label, action: action)
    }

    private func clock(_ seconds: Double) -> String {
        // Int() crashes on a time that isn't a number (max(.nan, 0) is still .nan).
        let total = seconds.isFinite ? Int(max(seconds, 0)) : 0
        let hours = total / 3600, minutes = total / 60 % 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    /// Shows the controls and restarts the auto-hide timer.
    private func poke() {
        visible = true
        scheduleHide()
    }

    private func hide() {
        hideTask?.cancel()
        visible = false
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, model.isPlaying, !model.isScrubbing, !menuOpen else { return }
            visible = false
        }
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Bare video output; all controls are drawn in SwiftUI. Pinch toggles fit/fill.
private struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    let fill: Bool
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) {
        // Switching source brings a new player into the same surface; without this the picture
        // stayed on the old, stopped one while the new one's sound played.
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

struct PlayerMenuChoice {
    let title: String
    let selected: Bool
    var enabled = true
    let action: @MainActor () -> Void
}

/// A group of choices: shown in place under its title (`inline`), or as a row that opens its own
/// list, with the current choice written under it.
struct PlayerMenuSection {
    let title: String
    var subtitle: String?
    let inline: Bool
    let choices: [PlayerMenuChoice]

    init(title: String, subtitle: String? = nil, inline: Bool, _ choices: [PlayerMenuChoice]) {
        self.title = title
        self.subtitle = subtitle
        self.inline = inline
        self.choices = choices
    }
}

/// The subtitle styles set up in Settings › Accessibility › Subtitles & Captioning. Picking one
/// changes it system-wide, as the system player does, and AVPlayer draws subtitles with it.
enum CaptionStyles {
    struct Style {
        let id: String
        let name: String
    }

    static var all: [Style] {
        let ids = (MACaptionAppearanceCopyProfileIDs() as? [String]) ?? []
        return ids.map { Style(id: $0, name: MACaptionAppearanceCopyProfileName($0 as CFString) as String) }
    }

    static var active: String { MACaptionAppearanceCopyActiveProfileID() as String }

    static func activate(_ id: String) { MACaptionAppearanceSetActiveProfileID(id as CFString) }
}

/// The glass a control sits on, lit up for a moment after each tap the way the system player's
/// buttons are: it brightens and grows within a tenth of a second, holds, then fades back.
private struct PressGlow<S: Shape>: ViewModifier {
    let trigger: Int
    let shape: S
    @State private var lit = false
    @State private var fade: Task<Void, Never>?

    func body(content: Content) -> some View {
        // The glass itself never changes: animating its tint while the window rotated took down
        // the system's renderer. The light is a plain layer over it instead.
        content
            .background { shape.fill(.white.opacity(lit ? 0.3 : 0)) }
            .glassEffect(.regular.interactive(), in: shape)
            .scaleEffect(lit ? 1.1 : 1)
            .onChange(of: trigger) {
                fade?.cancel()
                withAnimation(.easeOut(duration: 0.12)) { lit = true }
                fade = Task {
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { lit = false }
                }
            }
    }
}

extension View {
    fileprivate func pressGlow<S: Shape>(_ trigger: Int, in shape: S) -> some View {
        modifier(PressGlow(trigger: trigger, shape: shape))
    }
}

/// A round glass button with the press glow.
private struct GlassCircleButton: View {
    let symbol: String
    let size: CGFloat
    let font: Font
    let animatePress: Bool
    let label: String
    let action: () -> Void
    @State private var taps = 0

    var body: some View {
        Button {
            if animatePress { taps += 1 }
            action()
        } label: {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .pressGlow(taps, in: .circle)
        .accessibilityLabel(label)
    }
}

/// A UIKit menu button, because SwiftUI's `Menu` can't report when it opens or closes.
private struct PlayerMenuButton: UIViewRepresentable {
    let symbol: String
    let title: String
    let sections: [PlayerMenuSection]
    let onOpenChange: @MainActor (Bool) -> Void

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        let config = UIImage.SymbolConfiguration(textStyle: .body).applying(UIImage.SymbolConfiguration(weight: .semibold))
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        button.tintColor = .white
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = title.isEmpty ? sections.first?.title : title
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.onOpenChange = onOpenChange
        // The view refreshes every half second with the playhead; only rebuild the menu when its
        // contents change so an open menu isn't disturbed.
        let signature = sections.flatMap { section in
            ["\(section.title)|\(section.subtitle ?? "")"] + section.choices.map { "\($0.title)|\($0.selected)|\($0.enabled)" }
        }
        guard signature != button.signature else { return }
        button.signature = signature
        let groups = sections.map { section in
            UIMenu(title: section.title, subtitle: section.subtitle,
                   identifier: UIMenu.Identifier("plush-player-\(title)-\(section.title)"),
                   options: section.inline ? [.displayInline, .singleSelection] : .singleSelection,
                   children: section.choices.map { choice in
                       UIAction(title: choice.title, attributes: choice.enabled ? [] : .disabled,
                                state: choice.selected ? .on : .off) { _ in choice.action() }
                   })
        }
        let menu = UIMenu(title: title, identifier: UIMenu.Identifier("plush-player-\(title)"), children: groups)
        button.menu = menu
        // Sources found while the menu is open show up in it straight away. Matched by title too:
        // the menu on screen can be UIKit's copy, without the identifier it was given.
        button.visibleInteraction?.updateVisibleMenu { visible in
            if visible.identifier == menu.identifier || visible.title == menu.title { return menu }
            return groups.first { $0.identifier == visible.identifier || (!$0.title.isEmpty && $0.title == visible.title) } ?? visible
        }
    }

    final class MenuButton: UIButton {
        var onOpenChange: (@MainActor (Bool) -> Void)?
        var signature: [String] = []
        weak var visibleInteraction: UIContextMenuInteraction?

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            visibleInteraction = interaction
            onOpenChange?(true)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            visibleInteraction = nil
            onOpenChange?(false)
        }
    }
}

