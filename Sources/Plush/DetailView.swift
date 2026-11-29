import SwiftUI

struct DetailView: View {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem

    @State private var details: TitleDetails?
    @State private var loadError: String?
    @State private var selectedSeason: Int?
    @State private var episodes: [Int: [Episode]] = [:]
    /// Seasons whose episodes failed to load; not cached, so the next visit tries again.
    @State private var failedSeasons: Set<Int> = []
    @State private var expandedOverview = false
    @State private var listTaps = 0
    /// The banner artwork and logo, downloaded together so they appear at the same moment (as in
    /// the hold preview). The artwork is also reused for the ambient glow.
    @State private var art: LoadedArt?
    /// The title's colour, filling the page below the banner instead of black.
    @State private var accent: Color?
    /// The soft top blur only appears once you scroll, so the banner stays crisp at rest.
    @State private var atTop = true
    /// How far past the top the user is pulling; the banner stretches by this much.
    @State private var stretch: CGFloat = 0
    /// A More Like This title opened by tapping its card or its hold-menu preview.
    @State private var opened: MediaItem?
    /// A cast or crew member opened from the cast row.
    @State private var openedPerson: CastMember?
    @State private var showsFullCast = false
    @State private var playback: PlaybackRequest?
    /// The banner's width over its height, for the wash behind the page.
    @State private var bannerAspect: CGFloat = 0.64

    init(item: MediaItem) {
        self.item = item
        // Art already seen (on Home, in the hold preview) shows on the first frame, colour and all.
        var seeded: LoadedArt?
        if case let .some(logo) = LogoChoice.known(for: item), let cover = Self.coverURL(item) {
            seeded = LoadedArt.cached(artwork: cover, logo: logo)
        }
        _art = State(initialValue: seeded)
        _accent = State(initialValue: seeded == nil ? nil : AccentColor.cached(for: Self.coverURL(item)))
    }

    /// As on Home's hero: the textless portrait poster, else the backdrop (cropped to the tall
    /// banner). Nil until it's known whether the title has such a poster.
    private static func coverURL(_ item: MediaItem) -> URL? {
        guard case let .some(poster) = PosterChoice.known(for: item) else { return nil }
        return poster.flatMap { TMDB.image($0, size: "w780") } ?? backdropURL(item)
    }

    private static func backdropURL(_ item: MediaItem) -> URL? {
        TMDB.image(CoverChoice.backdrop(for: item), size: "w1280") ?? item.posterURL
    }

    /// Shown right away from the row data, then replaced by the fuller details.
    private var shown: MediaItem { details?.item ?? item }
    private var backdrop: UIImage? { art?.artwork }

    var body: some View {
        // The reader respects the safe area, so it knows the status bar + nav bar height; the
        // scroll view inside runs under them so the artwork reaches the top edge.
        GeometryReader { _ in
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                VStack(alignment: .leading, spacing: 16) {
                    titleBlock
                    actionButtons
                    overview
                }
                .padding(.horizontal)

                if let details {
                    if !details.cast.isEmpty || !details.creators.isEmpty { castRow(details) }
                    if item.mediaType == .tv, !details.seasons.isEmpty { seasonSection(details) }
                    if !details.similar.isEmpty { moreLikeThis(details.similar) }
                } else if let loadError {
                    ErrorState(message: loadError) { await load() }
                } else {
                    detailsSkeleton
                }
            }
            .padding(.bottom, 32)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollEdgeEffectHidden(atTop, for: .top)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 12 } action: { _, top in
            withAnimation(.easeOut(duration: 0.2)) { atTop = top }
        }
        .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, pull in
            stretch = pull
        }
        .ignoresSafeArea(edges: .top)
        }
        .background { CoverWash(image: backdrop, aspect: bannerAspect, fallback: accent) }
        .animation(.easeInOut(duration: 0.5), value: accent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Trailer", systemImage: "film") {
                    if let url = details?.trailerURL { openURL(url) }
                }
                .labelStyle(.iconOnly)
                .tint(.white)
                // Faded until the details (and with them the trailer) arrive, or when there's none.
                .disabled(details?.trailerURL == nil)
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: item.shareURL)
                    .labelStyle(.iconOnly)
                    .tint(.white)
            }
        }
        .task { await load() }
        .task(id: item.id) { await loadArt() }
        // Play is likely from here: get NetMirror's browser ready if a session is saved.
        .onAppear { NetMirrorVerification.shared.warmUp() }
        .fullScreenCover(item: $playback) { PlaybackScreen(request: $0) }
        // More Like This cards offer Play in their hold menus.
        .environment(\.playTitle) { playback = $0 }
    }

    /// Same logo choice as Home and the preview, then the artwork and logo in one go, and the
    /// accent colour picked from the artwork before any of it shows.
    private func loadArt() async {
        if art != nil, accent != nil { return }
        if LogoChoice.known(for: item) == nil || PosterChoice.known(for: item) == nil {
            _ = try? await TMDB.heroArt(for: item)
        }
        let logo = LogoChoice.known(for: item) ?? nil
        // The lookup failing leaves the poster unknown: the backdrop, then.
        let cover = Self.coverURL(item) ?? Self.backdropURL(item)
        let loaded = await LoadedArt.load(artwork: cover, logo: logo)
        let colour = if let artwork = loaded.artwork { await AccentColor.of(artwork, for: cover) } else { Color?.none }
        art = loaded
        accent = colour
    }

    // MARK: Sections

    /// Tall artwork from the very top edge, under the Dynamic Island, like Home's hero: the same
    /// textless poster at the same height. A soft dark fade over its top keeps the clock and back
    /// button readable; its bottom frosts and fades into the wash. The logo sits on the lower part
    /// of the picture. Pulling down stretches it.
    private var header: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { height, _ in height * 0.72 }
            .onGeometryChange(for: CGFloat.self) { geo in
                geo.size.height > 0 ? (geo.size.width / geo.size.height * 100).rounded() / 100 : 0.64
            } action: { bannerAspect = $0 }
            .background {
                Group {
                    if let backdrop {
                        Image(uiImage: backdrop)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // Frosting over by degrees towards the bottom, into the wash behind.
                            .overlay { FrostedFade(image: backdrop, from: 0.62, to: 0.94, dimming: 0.2) }
                            .clipped()
                            .overlay(alignment: .top) {
                                LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: 90)
                            }
                            .mask { HeroBackdropFade() }
                            .transition(.opacity)
                    } else if art == nil {
                        Color.plushFill
                            .shimmer()
                            .mask { HeroBackdropFade() }
                            .transition(.opacity)
                    }
                }
                .padding(.top, -stretch)
            }
            .overlay(alignment: .bottom) {
                // Centred low on the picture, where it starts to fade into the page.
                Group {
                    if let art {
                        LogoImage(logo: art.logo, maxWidth: 300, height: 104, alignment: .bottom) {
                            titleText
                        }
                        .shadow(color: .black.opacity(0.45), radius: 12)
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 14)
            }
            .animation(.easeInOut(duration: 0.35), value: art != nil)
    }


    /// Centred under the logo: years, rating, age rating and seasons, then length and genres.
    private var titleBlock: some View {
        VStack(spacing: 6) {
            DotLine {
                if let years = details?.yearsText ?? shown.year { Text(years) }
                if let rating = IMDb.shared.rating(for: item) {
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill").imageScale(.small).foregroundStyle(Color.ratingYellow)
                        Text(rating)
                    }
                }
                if let certification = details?.certification {
                    Text(certification)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.7), lineWidth: 1))
                }
                if let seasons = details?.seasonsText { Text(seasons) }
            }
            .loadsIMDbRating(for: item)
            DotLine {
                if let length = details?.lengthText { Text(length) }
                ForEach(details?.genres.prefix(3) ?? [], id: \.self) { Text($0) }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.85))
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var titleText: some View {
        Text(shown.title)
            .font(.largeTitle.bold())
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
    }

    /// The Home hero's controls: Download on the left (a film, or a show's chosen season), a big
    /// white Play in the middle and My List on the right, as glass circles.
    private var actionButtons: some View {
        HStack(spacing: 30) {
            Group {
                if item.mediaType == .tv {
                    let season = selectedSeason ?? details?.seasons.first?.seasonNumber ?? 1
                    SeasonDownloadButton(item: item, season: season, episodes: episodes[season], diameter: 54)
                        // Faded until the details say which seasons there are.
                        .opacity(details == nil ? 0.4 : 1)
                        .disabled(details == nil)
                } else {
                    DownloadButton(request: PlaybackRequest(item: item), diameter: 54)
                }
            }
            .glassEffect(.regular.interactive(), in: .circle)

            Button {
                // A show carries on where it was left (or with the episode after a finished one);
                // never started, it begins at the first episode. Films resume on their own.
                if item.mediaType == .tv {
                    if let left = WatchProgress.shared.entry(for: item), let season = left.season, let episode = left.episode {
                        playback = PlaybackRequest(item: item, season: season, episode: episode)
                    } else {
                        let season = details?.seasons.first?.seasonNumber ?? 1
                        playback = PlaybackRequest(item: item, season: season, episode: episodes[season]?.first?.episodeNumber ?? 1)
                    }
                } else {
                    playback = PlaybackRequest(item: item)
                }
            } label: {
                Image(systemName: "play.fill")
                    .font(.title.bold())
                    .foregroundStyle(.black)
                    .frame(width: 78, height: 78)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.white).interactive(), in: .circle)
            .accessibilityLabel("Play \(shown.title)")

            ListToggle(item: shown, changed: { listTaps += 1 }) {
                Image(systemName: myList.contains(shown) ? "checkmark" : "plus")
                    .font(.title3.bold())
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(myList.contains(shown) ? "Remove from Watchlist" : "Add to Watchlist")
            .sensoryFeedback(.success, trigger: listTaps)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var overview: some View {
        if !shown.overview.isEmpty {
            Text(shown.overview)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(expandedOverview ? nil : 4)
                .onTapGesture { withAnimation { expandedOverview.toggle() } }
        }
    }


    /// Placeholder for the parts that arrive with the full details: genre chips, then a poster grid.
    private var detailsSkeleton: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 8) {
                ForEach([70, 90, 60], id: \.self) { width in
                    SkeletonBlock(shape: Capsule(), width: CGFloat(width), height: 30)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SkeletonBlock(width: 140, height: 20)
                HStack(spacing: 8) {
                    ForEach(0..<3, id: \.self) { _ in
                        Color.clear
                            .aspectRatio(2 / 3, contentMode: .fit)
                            .overlay { SkeletonBlock(radius: 8) }
                    }
                }
            }
        }
        .padding(.horizontal)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    private func seasonSection(_ details: TitleDetails) -> some View {
        let season = selectedSeason ?? details.seasons.first!.seasonNumber
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                // Never squeezed by a long season name: the dropdown shortens its name instead.
                Text("Episodes").font(.title3.bold())
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 16)
                // A single season has nothing to choose between: just say how many episodes.
                if details.seasons.count == 1, let only = details.seasons.first {
                    Text(only.episodeCount == 1 ? "1 episode" : "\(only.episodeCount.formatted()) episodes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Menu {
                        Picker("Season", selection: Binding(get: { season }, set: { selectedSeason = $0 })) {
                            ForEach(details.seasons) { s in
                                Text("\(s.name) · \(s.episodeCount) ep").tag(s.seasonNumber)
                            }
                        }
                    } label: {
                        DropdownLabel(title: details.seasons.first { $0.seasonNumber == season }?.name ?? "Season \(season)")
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            // Plain (not interactive) glass: the system glass button morphed into the
                            // menu and back, and scrolling during that flew it across the screen; the
                            // interactive one stretched past its capsule and got cut off at the sides.
                            .glassEffect(.regular, in: .capsule)
                            .contentShape(.capsule)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .sensoryFeedback(.selection, trigger: season)
                }
            }
            .padding(.horizontal)

            if let list = episodes[season] {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(list) { episode in
                        EpisodeRow(
                            item: item, episode: episode, showID: item.tmdbID, season: season,
                            artwork: CoverChoice.backdrop(for: item),
                            rating: IMDb.shared.rating(show: item, season: season, episode: episode.episodeNumber),
                            play: { playback = PlaybackRequest(item: item, season: season, episode: episode.episodeNumber) }
                        )
                    }
                }
                .padding(.horizontal)
            } else if failedSeasons.contains(season) {
                HStack {
                    Text("Couldn't load episodes.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") { Task { await loadSeason(season) } }
                        .font(.subheadline.weight(.semibold))
                        .tint(.white)
                }
                .padding(.horizontal)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 12) {
                            SkeletonBlock(width: 130, height: 73)
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonBlock(width: 150, height: 14, radius: 7)
                                SkeletonBlock(width: 90, height: 10, radius: 5)
                            }
                        }
                    }
                }
                .padding(.horizontal)
                .accessibilityElement()
                .accessibilityLabel("Loading episodes")
            }
        }
        .task(id: season) {
            async let ratings: Void = IMDb.shared.loadSeason(show: item, season: season)
            await loadSeason(season)
            await ratings
        }
    }

    /// Director (or a show's creators) first, a thin divider, then the cast.
    private func castRow(_ details: TitleDetails) -> some View {
        // The best-billed, in TMDB's billing order; View All has everyone.
        let shownCast = Array(details.cast.prefix(Self.castRowCount))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Cast")
                Spacer()
                if details.cast.count > Self.castRowCount {
                    Button("View All") { showsFullCast = true }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal)
                }
            }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    // Identified by person and role, not person alone: someone who directs and also
                    // acts (Ben Affleck in Animals) is in the row twice, and a shared ID left one
                    // of their cards blank.
                    ForEach(details.creators, id: \.self) { castCard($0) }
                    if !details.creators.isEmpty, !details.cast.isEmpty {
                        // See-through white, so it reads on black and on any title colour alike.
                        Capsule()
                            .fill(.white.opacity(0.2))
                            .frame(width: 1, height: 64)
                            .padding(.top, 6)
                    }
                    ForEach(shownCast, id: \.self) { castCard($0) }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
            // Let a held card grow past the row's edges while it lifts, instead of being cut off.
            .scrollClipDisabled()
            .navigationDestination(item: $openedPerson) { PersonView(person: $0) }
            .navigationDestination(isPresented: $showsFullCast) {
                CastListView(title: shown.title, creators: details.creators, cast: details.cast, isShow: item.mediaType == .tv)
            }
        }
    }

    private static let castRowCount = 20

    /// Tap for their page; hold for a preview of them.
    private func castCard(_ member: CastMember) -> some View {
        PersonHoldCard(person: member, open: { openedPerson = member }) {
            PersonCard(member: member)
        }
    }


    private func moreLikeThis(_ similar: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "More Like This")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(similar.prefix(12)) { other in
                    // Hold for the same preview menu as on Home; tap (card or preview) to open.
                    HoldMenuCard(item: other) { GridPoster(item: other) }
                }
            }
            .padding(.horizontal)
            // Pushed from here, so it works whichever tab's stack this page is on.
            .environment(\.openTitle) { opened = $0 }
            .navigationDestination(item: $opened) { DetailView(item: $0) }
        }
    }

    // MARK: Loading

    private func load() async {
        loadError = nil
        do {
            details = try await TMDB.details(item)
        } catch {
            loadError = "Couldn't load details. \(error.localizedDescription)"
        }
    }

    private func loadSeason(_ number: Int) async {
        guard episodes[number] == nil else { return }
        failedSeasons.remove(number)
        do {
            episodes[number] = try await TMDB.season(showID: item.tmdbID, number: number)
        } catch {
            // A cancelled load (the season was switched away) isn't a failure.
            if !Task.isCancelled { failedSeasons.insert(number) }
        }
    }
}

private struct EpisodeRow: View {
    let item: MediaItem
    let episode: Episode
    let showID: Int
    let season: Int
    /// The show's backdrop, used for episodes TMDB has no still for (common on long-running shows).
    let artwork: String?
    /// The episode's IMDb rating.
    let rating: String?
    let play: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            // Tap to play, hold for a bigger look with the rating and synopsis (tapping that plays too).
            EpisodeHoldCard(title: "Episode \(episode.episodeNumber), \(episode.name)", shareURL: shareURL, play: play) {
                HStack(spacing: 12) {
                    RemoteImage(url: TMDB.image(episode.stillPath ?? artwork, size: "w300"), fallbackText: "E\(episode.episodeNumber)")
                        .frame(width: 130, height: 73)
                        .clipShape(.rect(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(episode.episodeNumber). \(episode.name)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            if let runtimeText { Text(runtimeText) }
                            if let airDateText { Text(airDateText) }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            } preview: {
                preview
            }
            DownloadButton(request: PlaybackRequest(item: item, season: season, episode: episode.episodeNumber))
        }
    }

    private var runtimeText: String? {
        episode.runtime.flatMap { $0 > 0 ? "\($0)m" : nil }
    }

    private var airDateText: String? {
        guard let airDate = episode.airDate,
              let date = try? Date(airDate, strategy: .iso8601.year().month().day()) else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private var shareURL: URL {
        URL(string: "https://www.themoviedb.org/tv/\(showID)/season/\(season)/episode/\(episode.episodeNumber)")!
    }

    /// Same layout as a title's hold preview: the still with the episode's name on it, then its details.
    private var preview: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(url: TMDB.image(episode.stillPath ?? artwork, size: "w780"), fallbackText: "E\(episode.episodeNumber)")
                .frame(width: 320, height: 180)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Season \(season) · Episode \(episode.episodeNumber)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Text(episode.name)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .shadow(color: .black.opacity(0.4), radius: 8)
                    .padding(14)
                }
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                MetadataLine(parts: [runtimeText, airDateText].compactMap { $0 }, rating: rating)
                    .font(.caption)
                    .lineLimit(1)
                if !episode.overview.isEmpty {
                    Text(episode.overview)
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

/// Views in a row with a middle dot between each (as under Home's logo), centred; a row with nothing in it takes no space.
private struct DotLine<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        Group(subviews: content) { parts in
            if !parts.isEmpty {
                HStack(spacing: 7) {
                    ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                        if index > 0 { Text("·").foregroundStyle(.white.opacity(0.5)) }
                        part
                    }
                }
                .lineLimit(1)
            }
        }
    }
}

/// The cover's lower edge, blurred to a wash of its own colours behind the whole page: the banner
/// fades into it, so the picture's colours carry on down instead of turning into one flat colour.
private struct CoverWash: View {
    let image: UIImage?
    let aspect: CGFloat
    let fallback: Color?
    var body: some View {
        ZStack {
            fallback ?? Color.plushBackground
            if let wash = image.flatMap({ FrostedArt.wash($0, aspect: aspect) }) {
                Image(uiImage: wash).resizable().interpolation(.high)
                    .transition(.opacity)
            }
            // Darker further down, so text stays readable on bright covers.
            LinearGradient(stops: [.init(color: .black.opacity(0.2), location: 0), .init(color: .black.opacity(0.35), location: 0.4),
                                   .init(color: .black.opacity(0.6), location: 1)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.4), value: image != nil)
    }
}
