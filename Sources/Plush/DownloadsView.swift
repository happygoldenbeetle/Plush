import SwiftUI

/// Download choices from Settings › Downloads, handed to the download engine with each download.
enum DownloadSettings {
    static let qualityKey = "PlushDownloadQuality"
    static let cellularKey = "PlushDownloadCellular"

    static var options: DownloadOptions {
        var options = DownloadOptions()
        if let quality = DownloadQuality(rawValue: UserDefaults.standard.integer(forKey: qualityKey)) { options.quality = quality }
        options.allowsCellular = UserDefaults.standard.bool(forKey: cellularKey)
        return options
    }
}

/// The Downloads tab: one row per title. A film plays when tapped once it's saved; a show opens
/// its saved episodes. Swipe or hold a row for Pause, Resume, Try Again and Delete.
struct DownloadsView: View {
    @State private var downloads = DownloadManager.shared
    @State private var playback: PlaybackRequest?
    @State private var path: [MediaItem] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                let groups = DownloadGroup.make(from: downloads.records)
                if groups.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("No downloads yet")
                        } icon: {
                            // The same arrow as the tab in the tab bar, in My List's empty-state box.
                            Image(uiImage: TabIcon.downloads)
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 48, height: 48)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let movies = groups.filter { $0.item.mediaType != .tv }
                    let shows = groups.filter { $0.item.mediaType == .tv }
                    // Posters three across, as on My List, under Shows and Movies headings.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if !shows.isEmpty {
                                DownloadGridHeading(title: "Shows")
                                LazyVGrid(columns: downloadColumns, spacing: 12) {
                                    ForEach(shows) { group in
                                        ShowDownloadLink(group: group) { path.append(group.item) }
                                    }
                                }
                            }
                            if !movies.isEmpty {
                                DownloadGridHeading(title: "Movies")
                                    .padding(.top, shows.isEmpty ? 0 : 14)
                                LazyVGrid(columns: downloadColumns, spacing: 12) {
                                    ForEach(movies) { group in
                                        if let record = group.records.first {
                                            DownloadRecordRow(record: record, title: record.item.title, tile: true)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 24)
                    }
                    // Soft blur under the title, as on the other pages.
                    .scrollEdgeEffectStyle(.soft, for: .all)
                }
            }
            .background(Color.plushBackground)
            .pageTitle("Downloads")
            .navigationDestination(for: MediaItem.self) { ShowDownloadsView(item: $0) }
            // Keep every download's pictures saved on the phone (and drop deleted ones'), once the
            // list has been read back; before that it's empty, not deleted.
            .task(id: downloads.isRestoring ? nil : downloads.records.map(\.item.id)) {
                guard !downloads.isRestoring else { return }
                await DownloadArt.save(for: downloads.records)
            }
        }
        // On the stack itself, so a show's episode list (a pushed screen) can play too.
        .environment(\.playTitle) { playback = $0 }
        .fullScreenCover(item: $playback) { PlaybackScreen(request: $0) }
    }
}

/// Three posters a row, tops lined up, as on My List.
private let downloadColumns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3)

private struct DownloadGridHeading: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.white)
            .padding(.bottom, 4)
    }
}

/// A Downloads poster, with one short line under it and a thin bar while it's on its way.
private struct DownloadTile: View {
    let item: MediaItem
    let caption: String
    var failed = false
    /// 0...1 while downloading or paused; nil hides the bar.
    var progress: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            GridPoster(item: item)
                .overlay(alignment: .bottom) {
                    if let progress {
                        ProgressView(value: progress)
                            .tint(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                            .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8))
                    }
                }
            Text(caption)
                .font(.caption2)
                .foregroundStyle(failed ? Color.plushRed : .secondary)
                .lineLimit(1)
        }
        .contentShape(.rect)
    }
}

private struct DownloadSectionHeader: View {
    let title: String
    /// Space above: none for the first heading, a little between sections.
    var top: CGFloat = 0

    var body: some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.white)
            .textCase(nil)
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: 4, trailing: 16))
    }
}

extension View {
    /// Rows sit straight on the page background, without separators.
    fileprivate func downloadRowStyle() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 12))
    }
}

/// A title's downloads, kept together (a show's episodes).
struct DownloadGroup: Identifiable {
    let item: MediaItem
    let records: [DownloadRecord]
    var id: String { item.id }

    /// Newest title first; a show's episodes in order.
    static func make(from records: [DownloadRecord]) -> [DownloadGroup] {
        let visible = records.filter { $0.state != .cancelled }.sorted { $0.createdAt > $1.createdAt }
        var order: [String] = []
        var byTitle: [String: [DownloadRecord]] = [:]
        for record in visible {
            if byTitle[record.item.id] == nil { order.append(record.item.id) }
            byTitle[record.item.id, default: []].append(record)
        }
        return order.compactMap { id in
            guard let list = byTitle[id], let first = list.first else { return nil }
            let sorted = list.sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
            return DownloadGroup(item: first.item, records: sorted)
        }
    }
}

/// A show on the Downloads page, opening its episodes; holding offers to delete them all, after asking.
private struct ShowDownloadLink: View {
    let group: DownloadGroup
    let open: @MainActor () -> Void
    @State private var confirming = false

    var body: some View {
        // Tap, or hold for the title's preview (as on Home) and tap that, to see the episodes.
        DownloadHoldCard(title: group.item.title, open: open, menu: menu) {
            DownloadTile(item: group.item, caption: caption)
        } preview: {
            MediaPreview(item: group.item)
        }
            .confirmationDialog(question, isPresented: $confirming, titleVisibility: .visible) {
                Button(group.records.count == 1 ? "Delete Download" : "Delete Downloads", role: .destructive) {
                    withAnimation { group.records.forEach { DownloadManager.shared.remove($0.id) } }
                }
            }
            // White menus and question.
            .tint(.white)
    }

    private func menu() -> [UIMenuElement] {
        let title = group.records.count == 1 ? "Delete Download" : "Delete Downloads"
        return [UIAction(title: title, image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
            confirming = true
        }]
    }

    /// "3 episodes", or "2 downloading" while some are on their way.
    private var caption: String {
        let active = group.records.filter(\.isActive).count
        if active > 0 { return "\(active) downloading" }
        return group.records.count == 1 ? "1 episode" : "\(group.records.count) episodes"
    }

    private var question: String {
        let count = group.records.count
        return count == 1
            ? "Delete the downloaded episode of \(group.item.title)?"
            : "Delete all \(count) downloaded episodes of \(group.item.title)?"
    }
}

/// A show's saved episodes.
private struct ShowDownloadsView: View {
    let item: MediaItem
    @State private var downloads = DownloadManager.shared
    @State private var info = EpisodeStills.saved

    var body: some View {
        let records = DownloadGroup.make(from: downloads.records).first { $0.item.id == item.id }?.records ?? []
        let seasons = Array(Set(records.compactMap(\.season))).sorted()
        List {
            // Grouped by season (with headings once there's more than one), named as in the
            // details page's episode list: "1. The Errand Girls".
            ForEach(seasons, id: \.self) { season in
                Section {
                    ForEach(records.filter { $0.season == season }) { record in
                        DownloadRecordRow(record: record, title: title(record),
                                          episode: info[EpisodeStills.key(record)])
                    }
                    .downloadRowStyle()
                } header: {
                    if seasons.count > 1 { DownloadSectionHeader(title: "Season \(season)", top: season == seasons.first ? 0 : 14) }
                }
            }
        }
        // Room under the back button, which a single season (no heading) otherwise sits against.
        .contentMargins(.top, 14, for: .scrollContent)
        .task(id: Set(seasons)) {
            info = await EpisodeStills.load(for: item, seasons: Set(seasons))
            await DownloadArt.save(for: downloads.records, episodes: info)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .background(Color.plushBackground)
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func title(_ record: DownloadRecord) -> String {
        guard let episode = record.episode, let name = info[EpisodeStills.key(record)]?["name"], !name.isEmpty else {
            return record.episodeLabel
        }
        return "\(episode). \(name)"
    }
}

/// One saved film or episode: tap to play once it's saved; swipe or hold for the other actions.
private struct DownloadRecordRow: View {
    let record: DownloadRecord
    let title: String
    /// An episode's name, synopsis and still ("name", "overview", "still"), as in the details
    /// page's episode list.
    var episode: [String: String]?
    /// A poster in the Downloads grid rather than a row.
    var tile = false
    @Environment(\.playTitle) private var playTitle
    @State private var confirming = false

    var body: some View {
        if tile {
            // Hold for Pause, Resume, Try Again and Delete; tap to play once there's something saved.
            DownloadHoldCard(title: title, open: play, menu: movieMenu) {
                DownloadTile(item: record.item, caption: record.tileCaption, failed: record.state == .failed,
                             progress: record.isActive || record.state == .paused ? record.progress : nil)
            } preview: {
                MediaPreview(item: record.item)
            }
            .confirmingRemoval(of: record, name: title, isPresented: $confirming)
            .tint(.white)
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            if record.season != nil {
                // Like the details page's episodes: tap to play, hold for a bigger look (tapping
                // that plays too) with Play, Share and Delete Download.
                EpisodeHoldCard(title: title, shareURL: shareURL, play: play, delete: delete, buzz: false) {
                    content
                } preview: {
                    DownloadEpisodePreview(record: record, episode: episode)
                }
            } else {
                // Tap to play, or hold for the film's preview (as on Home) and tap that.
                DownloadHoldCard(title: title, open: play, menu: movieMenu) {
                    content
                } preview: {
                    MediaPreview(item: record.item)
                }
            }
            // Only while it's on its way: a saved one is deleted by swiping or holding.
            if record.state != .completed {
                DownloadButton(request: record.request)
            }
        }
        .confirmingRemoval(of: record, name: title, isPresented: $confirming)
        // White menus and question; the swipe, outside it, keeps its red.
        .tint(.white)
        // Red by tint rather than a destructive role, which would slide the row away before the
        // question is answered.
        .swipeActions {
            Button("Delete", systemImage: "trash", action: delete)
                .tint(.red)
        }
    }
}

extension DownloadRecordRow {
    private var content: some View {
        HStack(spacing: 12) {
            if record.season != nil {
                RemoteImage(url: TMDB.image(episode?["still"] ?? CoverChoice.backdrop(for: record.item), size: "w300"),
                            fallbackText: record.episode.map { "E\($0)" } ?? record.item.title)
                    .frame(width: 130, height: 73)
                    .clipShape(.rect(cornerRadius: 6))
            } else {
                DownloadCover(item: record.item)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(record.statusText)
                    .font(.caption)
                    .foregroundStyle(record.state == .failed ? Color.plushRed : .secondary)
                    .lineLimit(1)
                if record.isActive || record.state == .paused {
                    ProgressView(value: record.progress)
                        .tint(.white)
                        .frame(maxWidth: 160)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }

    /// Once saved, or while downloading: the saved part plays and the rest follows (or it streams
    /// if nothing is saved yet).
    private func play() {
        if record.canPlay { playTitle?(record.request) }
    }

    /// The film's menu for its state, as `DownloadActions`, with a red Delete or Cancel Download.
    private func movieMenu() -> [UIMenuElement] {
        let downloads = DownloadManager.shared, id = record.id
        var actions: [UIMenuElement] = []
        switch record.state {
        case .completed:
            if playTitle != nil {
                actions.append(UIAction(title: "Play", image: UIImage(systemName: "play.fill")) { _ in play() })
            }
        case .preparing, .downloading:
            if record.canPlay, playTitle != nil {
                actions.append(UIAction(title: "Play", image: UIImage(systemName: "play.fill")) { _ in play() })
            }
            actions.append(UIAction(title: "Pause", image: UIImage(systemName: "pause.fill")) { _ in downloads.pause(id) })
        case .paused:
            if playTitle != nil {
                actions.append(UIAction(title: "Play", image: UIImage(systemName: "play.fill")) { _ in play() })
            }
            actions.append(UIAction(title: "Resume", image: UIImage(systemName: "arrow.down")) { _ in downloads.resume(id) })
        case .failed:
            actions.append(UIAction(title: "Try Again", image: UIImage(systemName: "arrow.clockwise")) { _ in downloads.retry(id) })
        case .queued, .cancelled:
            break
        }
        let saved = record.state == .completed || record.state == .failed
        actions.append(UIAction(title: saved ? "Delete Download" : "Cancel Download",
                                image: UIImage(systemName: saved ? "trash" : "xmark"), attributes: .destructive) { _ in delete() })
        return actions
    }

    /// Asks first.
    private func delete() {
        confirming = true
    }

    private var shareURL: URL {
        URL(string: "https://www.themoviedb.org/tv/\(record.item.tmdbID)/season/\(record.season ?? 1)/episode/\(record.episode ?? 1)")!
    }
}

/// The card lifted when a downloaded episode is held, laid out like the details page's: the
/// still with the episode's name on it, then its length, size and quality and its synopsis.
private struct DownloadEpisodePreview: View {
    let record: DownloadRecord
    let episode: [String: String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(url: TMDB.image(episode?["still"] ?? CoverChoice.backdrop(for: record.item), size: "w780"),
                        fallbackText: record.episode.map { "E\($0)" } ?? record.item.title)
                .frame(width: 320, height: 180)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Season \(record.season ?? 1) · Episode \(record.episode ?? 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Text(episode?["name"] ?? record.item.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .shadow(color: .black.opacity(0.4), radius: 8)
                    .padding(14)
                }
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                Text(record.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let overview = episode?["overview"], !overview.isEmpty {
                    Text(overview)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(4)
                }
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 320, alignment: .leading)
        .background(Color.plushCard)
    }
}

/// A title's backdrop with its logo, small, for the Downloads rows.
private struct DownloadCover: View {
    let item: MediaItem

    var body: some View {
        ReleaseCover(item: item, logoWidth: 72, logoHeight: 24, inset: 7, radius: 6)
            .frame(width: 130, height: 73)
    }
}

/// Episode names and stills for a show's downloads, remembered so they still show offline (the
/// pictures themselves come from the image cache). Each entry has "name" and "still".
@MainActor enum EpisodeStills {
    private static let storageKey = "PlushDownloadEpisodes"

    static var saved: [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: storageKey) as? [String: [String: String]] ?? [:]
    }

    static func key(_ record: DownloadRecord) -> String {
        "\(record.item.id)-\(record.season ?? 0)-\(record.episode ?? 0)"
    }

    /// Looks the seasons up on TMDB and merges what it finds into the saved stills; offline, the
    /// saved ones are all there is.
    static func load(for item: MediaItem, seasons: Set<Int>) async -> [String: [String: String]] {
        var info = saved
        for season in seasons {
            guard let episodes = try? await TMDB.season(showID: item.tmdbID, number: season) else { continue }
            for episode in episodes {
                var entry = ["name": episode.name, "overview": episode.overview]
                if let path = episode.stillPath { entry["still"] = path }
                info["\(item.id)-\(season)-\(episode.episodeNumber)"] = entry
            }
        }
        UserDefaults.standard.set(info, forKey: storageKey)
        return info
    }
}

/// A destructive menu item's label with its icon red as well as its text, under a white tint.
private struct RedLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            // Drawn in its own colour, so the menu's tint can't turn it white.
            if let image = UIImage(systemName: systemImage)?.withTintColor(.systemRed, renderingMode: .alwaysOriginal) {
                Image(uiImage: image)
            }
        }
    }
}

/// The actions that fit a download's state, for its menus.
struct DownloadActions: View {
    let record: DownloadRecord
    /// Delete or Cancel Download: asks before removing it (see `confirmingRemoval`).
    let remove: () -> Void
    @Environment(\.playTitle) private var playTitle

    var body: some View {
        let downloads = DownloadManager.shared
        switch record.state {
        case .completed:
            if let playTitle {
                Button("Play", systemImage: "play.fill") { playTitle(record.request) }
            }
            Button(role: .destructive, action: remove) { RedLabel("Delete Download", systemImage: "trash") }
        case .queued, .preparing, .downloading:
            if record.canPlay, let playTitle {
                Button("Play", systemImage: "play.fill") { playTitle(record.request) }
            }
            if record.state != .queued {
                Button("Pause", systemImage: "pause.fill") { downloads.pause(record.id) }
            }
            Button(role: .destructive, action: remove) { RedLabel("Cancel Download", systemImage: "xmark") }
        case .paused:
            if let playTitle {
                Button("Play", systemImage: "play.fill") { playTitle(record.request) }
            }
            Button("Resume", systemImage: "arrow.down") { downloads.resume(record.id) }
            Button(role: .destructive, action: remove) { RedLabel("Cancel Download", systemImage: "xmark") }
        case .failed:
            Button("Try Again", systemImage: "arrow.clockwise") { downloads.retry(record.id) }
            Button(role: .destructive, action: remove) { RedLabel("Delete Download", systemImage: "trash") }
        case .cancelled:
            EmptyView()
        }
    }
}

/// The download control used on details pages, episode rows and the Downloads page, App Store
/// style: an arrow to start, a spinning ring while it gets ready, a filling ring with a stop
/// square while it downloads, and a tick once it's saved. Once started, tapping it opens a menu.
struct DownloadButton: View {
    let request: PlaybackRequest
    /// The tap area; the glyph stays the same size.
    var diameter: CGFloat = 40
    @State private var downloads = DownloadManager.shared
    @State private var failedToStart = 0
    @State private var started = 0
    @State private var confirming = false

    var body: some View {
        let record = downloads.record(for: request)
        Group {
            if let record {
                Menu {
                    Section(record.statusText) { DownloadActions(record: record) { confirming = true } }
                } label: {
                    // The whole tap area: the menu briefly shows its button cut to the label's
                    // size as it closes, which clipped the ring when the label was just the glyph.
                    DownloadGlyph(record: record)
                        .frame(width: diameter, height: diameter)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .confirmingRemoval(of: record, name: name(record), isPresented: $confirming)
            } else {
                Button {
                    do {
                        try downloads.enqueue(request, options: DownloadSettings.options)
                        started += 1
                    } catch {
                        failedToStart += 1
                    }
                } label: {
                    DownloadGlyph(record: nil)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: diameter, height: diameter)
        .contentShape(.rect)
        .tint(.white)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: started)
        .sensoryFeedback(.error, trigger: failedToStart)
        .sensoryFeedback(.success, trigger: record?.state == .completed) { _, done in done }
        .accessibilityLabel(record.map { "Download, \($0.statusText)" } ?? "Download")
    }

    private func name(_ record: DownloadRecord) -> String {
        guard let season = record.season, let episode = record.episode else { return record.item.title }
        return "\(record.item.title) S\(season) E\(episode)"
    }
}

extension View {
    /// The question before a download goes: Delete for a saved (or failed) one, Cancel for one
    /// that's still coming.
    fileprivate func confirmingRemoval(of record: DownloadRecord, name: String, isPresented: Binding<Bool>) -> some View {
        let saved = record.state == .completed || record.state == .failed
        return confirmationDialog(saved ? "Delete \(name) from this iPhone?" : "Stop downloading \(name)?",
                                  isPresented: isPresented, titleVisibility: .visible) {
            Button(saved ? "Delete Download" : "Cancel Download", role: .destructive) {
                withAnimation { DownloadManager.shared.remove(record.id) }
            }
            Button(saved ? "Cancel" : "Keep Downloading", role: .cancel) {}
        }
    }
}

private struct DownloadGlyph: View {
    let record: DownloadRecord?
    private let size: CGFloat = 22

    var body: some View {
        ZStack {
            switch record?.state {
            case nil, .cancelled:
                DownloadArrow()
            case .queued, .preparing:
                SpinningRing(size: size)
            case .downloading, .paused:
                // Inset by half the line, so the ring stays inside its frame.
                Circle().strokeBorder(.white.opacity(0.25), lineWidth: 2.5)
                Circle()
                    .inset(by: 1.25)
                    .trim(from: 0, to: max(record?.progress ?? 0, 0.02))
                    .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.3), value: record?.progress)
                if record?.state == .paused {
                    Image(systemName: "arrow.down").font(.system(size: 9, weight: .heavy))
                } else {
                    RoundedRectangle(cornerRadius: 1.5).frame(width: 7, height: 7)
                }
            case .completed:
                DownloadTick()
                    .transition(.scale.combined(with: .opacity))
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .resizable()
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(.white)
        .animation(.smooth(duration: 0.25), value: record?.state)
    }
}

/// The download arrow, as in the tab bar.
private struct DownloadArrow: View {
    var body: some View {
        Image(uiImage: TabIcon.downloads)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 20, height: 20)
    }
}

/// Saved: a plain tick the size of the arrow.
private struct DownloadTick: View {
    var body: some View {
        Image(systemName: "checkmark")
            .resizable()
            .scaledToFit()
            .fontWeight(.bold)
            .frame(width: 15, height: 15)
    }
}

/// A whole season to download: its aired episodes are queued first to last, and the queue brings
/// them down one at a time.
@MainActor enum SeasonDownload {
    static func aired(_ episodes: [Episode]) -> [Episode] {
        let today = Date.now.formatted(.iso8601.year().month().day())
        return episodes.filter { ($0.airDate ?? "9999") <= today }.sorted { $0.episodeNumber < $1.episodeNumber }
    }

    /// How many episodes were newly queued; nil when the season couldn't be looked up.
    @discardableResult
    static func start(_ season: Int, of item: MediaItem, episodes known: [Episode]? = nil) async -> Int? {
        let episodes: [Episode]
        if let known {
            episodes = known
        } else {
            guard let fetched = try? await TMDB.season(showID: item.tmdbID, number: season) else { return nil }
            episodes = fetched
        }
        var added = 0
        for episode in aired(episodes) {
            let request = PlaybackRequest(item: item, season: season, episode: episode.episodeNumber)
            guard DownloadManager.shared.record(for: request) == nil else { continue }
            if (try? DownloadManager.shared.enqueue(request, options: DownloadSettings.options)) != nil { added += 1 }
        }
        return added
    }
}

/// The details page's season download: an arrow, a spinning ring while its episodes come down, a
/// tick once every aired one is saved. Tapping queues whatever isn't saved or on its way yet.
struct SeasonDownloadButton: View {
    let item: MediaItem
    let season: Int
    /// The season's episodes once the details page has them; looked up on tap otherwise.
    let episodes: [Episode]?
    var diameter: CGFloat = 40
    @State private var downloads = DownloadManager.shared
    @State private var started = 0
    @State private var failed = 0

    var body: some View {
        let records = downloads.records.filter { $0.item.id == item.id && $0.season == season && $0.state != .cancelled }
        let aired = episodes.map { SeasonDownload.aired($0).count } ?? 0
        let saved = records.filter { $0.state == .completed }.count
        Button {
            Task {
                switch await SeasonDownload.start(season, of: item, episodes: episodes) {
                case nil: failed += 1
                case 0?: break
                case _?: started += 1
                }
            }
        } label: {
            ZStack {
                if records.contains(where: \.isActive) {
                    SpinningRing(size: 22)
                } else if aired > 0, saved >= aired {
                    DownloadTick()
                } else {
                    DownloadArrow()
                }
            }
            .frame(width: 22, height: 22)
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: started)
        .sensoryFeedback(.error, trigger: failed)
        .accessibilityLabel("Download Season \(season)")
    }
}

/// A three-quarter ring turning, for a download that's waiting or getting ready.
private struct SpinningRing: View {
    let size: CGFloat
    @State private var spinning = false

    var body: some View {
        Circle()
            .inset(by: 1.25)
            .trim(from: 0, to: 0.75)
            .stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
    }
}

/// Keeps a chunked download's estimated size from jumping about: chunks differ in size, so the
/// raw estimate shifts a few MB with each one. The shown figure is rounded and only moves when
/// the estimate has changed by more than 8%.
/// A rough size, for totals worked out from the stream's bitrate rather than measured.
enum SizeEstimate {
    /// "1.2 GB", or to the nearest 50 MB below a gigabyte.
    static func text(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        let mb = max((Double(bytes) / 1_000_000 / 50).rounded() * 50, 50)
        return "\(Int(mb)) MB"
    }
}

extension DownloadRecord {
    var isActive: Bool { [.queued, .preparing, .downloading].contains(state) }

    /// Saved, or partly saved: the saved part plays while the rest downloads.
    var canPlay: Bool { [.completed, .downloading, .paused].contains(state) }

    var episodeLabel: String {
        guard let season, let episode else { return item.title }
        return "Season \(season) · Episode \(episode)"
    }

    /// "45% · 540 MB of 1.2 GB": the total as the download worked it out, "of about 1.2 GB" when
    /// it only had the stream's bitrate to go on.
    @MainActor private var amount: String {
        let percent = "\(Int(progress * 100))%"
        guard bytesReceived > 0 else { return percent }
        let received = bytesReceived.formatted(.byteCount(style: .file))
        // While the real sizes are still being looked up (usually seconds), no rough total is shown.
        guard let expected = bytesExpected, expected > 0,
              !(bytesExpectedIsEstimate && DownloadManager.shared.measuringSize.contains(id)) else { return "\(percent) · \(received)" }
        let total = bytesExpectedIsEstimate ? "about " + SizeEstimate.text(expected) : expected.formatted(.byteCount(style: .file))
        return "\(percent) · \(received) of \(total)"
    }

    /// The short line under a Downloads poster: its size once saved, else how far it's got.
    @MainActor var tileCaption: String {
        switch state {
        case .completed: return bytesReceived > 0 ? bytesReceived.formatted(.byteCount(style: .file)) : "Downloaded"
        case .downloading: return "\(Int(progress * 100))%"
        case .paused: return "Paused · \(Int(progress * 100))%"
        case .preparing: return "Getting ready…"
        case .queued: return "Waiting"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    /// "1h 52m · 1.2 GB · 720p" once saved, "45% · 540 MB of 1.2 GB" while downloading.
    @MainActor var statusText: String {
        switch state {
        case .completed:
            var parts: [String] = []
            if duration > 0 {
                let minutes = Int(duration / 60)
                parts.append(minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(max(minutes, 1))m")
            }
            if bytesReceived > 0 { parts.append(bytesReceived.formatted(.byteCount(style: .file))) }
            if let height { parts.append("\(height)p") }
            return parts.isEmpty ? "Downloaded" : parts.joined(separator: " · ")
        case .downloading:
            return amount
        case .preparing: return "Getting ready…"
        case .queued: return "Waiting"
        case .paused: return "Paused · " + amount
        case .failed: return error ?? "Download failed"
        case .cancelled: return "Cancelled"
        }
    }
}
