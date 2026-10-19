import SwiftUI

struct DetailView: View {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem

    @State private var details: TitleDetails?
    @State private var loadError: String?
    @State private var selectedSeason: Int?
    @State private var episodes: [Int: [Episode]] = [:]
    @State private var expandedOverview = false
    @State private var listTaps = 0
    /// The banner artwork, decoded once so the ambient glow behind it can reuse it.
    @State private var backdrop: UIImage?
    @State private var backdropLoaded = false
    /// The soft top blur only appears once you scroll, so the banner stays crisp at rest.
    @State private var atTop = true
    /// How far past the top the user is pulling; the banner stretches by this much.
    @State private var stretch: CGFloat = 0

    /// Shown right away from the row data, then replaced by the fuller details.
    private var shown: MediaItem { details?.item ?? item }

    var body: some View {
        // The reader respects the safe area, so it knows the status bar + nav bar height; the
        // scroll view inside runs under them so the artwork reaches the top edge.
        GeometryReader { geo in
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header(topInset: geo.safeAreaInsets.top)
                VStack(alignment: .leading, spacing: 16) {
                    titleBlock
                    actionButtons
                    overview
                    credits
                }
                .padding(.horizontal)

                if let details {
                    if !details.genres.isEmpty { genreChips(details.genres) }
                    if item.mediaType == .tv, !details.seasons.isEmpty { seasonSection(details) }
                    if !details.cast.isEmpty { castRow(details.cast) }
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
        .background(Color.velvetBackground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: item.shareURL)
                    .labelStyle(.iconOnly)
                    .tint(.white)
            }
        }
        .task { await load() }
        .task(id: shown.backdropURL) {
            backdrop = await LoadedArt.image(shown.backdropURL ?? shown.posterURL)
            backdropLoaded = true
        }
    }

    // MARK: Sections

    /// Landscape artwork running up under the top bar, so the part below the Dynamic Island is
    /// still a full 16:9 picture. It fades at the bottom into a blurred glow of itself (as on Home),
    /// and stretches when pulled down.
    private func header(topInset: CGFloat) -> some View {
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .padding(.top, topInset)
            .background {
                if let backdrop {
                    Image(uiImage: backdrop)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .mask { bannerFade }
                        .padding(.top, -stretch)
                        .transition(.opacity)
                } else if !backdropLoaded {
                    Color.velvetCard
                        .shimmer()
                        .mask { bannerFade }
                        .padding(.top, -stretch)
                        .transition(.opacity)
                }
            }
            .background { AmbientGlow(image: backdrop) }
            .animation(.easeInOut(duration: 0.35), value: backdrop != nil)
    }

    /// Solid at the top, easing out at the bottom into the glow.
    private var bannerFade: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.55),
                .init(color: .black.opacity(0.6), location: 0.78),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Details (which include the logo path) load after the page opens; until then keep the space empty.
            TitleLogo(isResolved: details != nil || loadError != nil, logo: details?.logo) {
                titleText
            }

            HStack(spacing: 8) {
                MetadataLine(parts: [shown.year, details?.runtimeText].compactMap { $0 }, rating: shown.rating)
                if let certification = details?.certification {
                    Text(certification)
                        .font(.caption.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary))
                        .foregroundStyle(.secondary)
                }
            }

            if shown.voteCount > 0 {
                Text("\(shown.voteCount.formatted()) ratings on TMDB · \(item.mediaType.label)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var titleText: some View {
        Text(shown.title)
            .font(.largeTitle.bold())
            .foregroundStyle(.white)
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            // System Liquid Glass buttons: white for the main action, clear glass beside it.
            Button {
                if let url = details?.trailerURL { openURL(url) }
            } label: {
                Label("Trailer", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.black)
            }
            .buttonStyle(.glassProminent)
            .tint(.white)
            .disabled(details?.trailerURL == nil)

            Button {
                myList.toggle(shown)
                listTaps += 1
            } label: {
                Label(myList.contains(shown) ? "In My List" : "My List", systemImage: myList.contains(shown) ? "checkmark" : "plus")
                    .contentTransition(.symbolEffect(.replace))
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(.white)
            }
            .buttonStyle(.glass)
            .sensoryFeedback(.success, trigger: listTaps)
        }
        .font(.headline)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    @ViewBuilder
    private var overview: some View {
        if let tagline = details?.tagline {
            Text(tagline)
                .font(.subheadline.italic())
                .foregroundStyle(.secondary)
        }
        if !shown.overview.isEmpty {
            Text(shown.overview)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(expandedOverview ? nil : 4)
                .onTapGesture { withAnimation { expandedOverview.toggle() } }
        }
    }

    @ViewBuilder
    private var credits: some View {
        if let details {
            VStack(alignment: .leading, spacing: 4) {
                if !details.cast.isEmpty {
                    creditLine("Starring", details.cast.prefix(3).map(\.name))
                }
                if !details.creators.isEmpty {
                    creditLine(item.mediaType == .tv ? "Created by" : "Director", details.creators)
                }
                if let status = details.status, item.mediaType == .tv {
                    creditLine("Status", [status])
                }
            }
        }
    }

    private func creditLine(_ label: String, _ names: [String]) -> some View {
        (Text("\(label): ").foregroundStyle(.secondary) + Text(names.joined(separator: ", ")).foregroundStyle(.white.opacity(0.85)))
            .font(.caption)
    }

    private func genreChips(_ genres: [String]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(genres, id: \.self) { genre in
                    Text(genre)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.1), in: .capsule)
                }
            }
            .padding(.horizontal)
        }
        .scrollIndicators(.hidden)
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
                Text("Episodes").font(.title3.bold())
                Spacer()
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
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .sensoryFeedback(.selection, trigger: season)
            }
            .padding(.horizontal)

            if let list = episodes[season] {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(list) { EpisodeRow(episode: $0) }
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
        .task(id: season) { await loadSeason(season) }
    }

    private func castRow(_ cast: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Cast")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(cast) { member in
                        VStack(spacing: 6) {
                            RemoteImage(url: member.photoURL, fallbackText: String(member.name.prefix(1)))
                                .frame(width: 76, height: 76)
                                .clipShape(.circle)
                            Text(member.name)
                                .font(.caption.weight(.semibold))
                                .lineLimit(2)
                            Text(member.character)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .multilineTextAlignment(.center)
                        .frame(width: 86)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func moreLikeThis(_ similar: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "More Like This")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(similar.prefix(12)) { other in
                    NavigationLink(value: other) { GridPoster(item: other) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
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
        if let list = try? await TMDB.season(showID: item.tmdbID, number: number) {
            episodes[number] = list
        } else {
            episodes[number] = []
        }
    }
}

private struct EpisodeRow: View {
    let episode: Episode
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RemoteImage(url: episode.stillURL, fallbackText: "E\(episode.episodeNumber)")
                    .frame(width: 130, height: 73)
                    .clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(episode.episodeNumber). \(episode.name)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if let runtime = episode.runtime, runtime > 0 { Text("\(runtime)m") }
                        if let airDate = episode.airDate, let date = try? Date(airDate, strategy: .iso8601.year().month().day()) {
                            Text(date.formatted(date: .abbreviated, time: .omitted))
                        }
                        if episode.voteAverage > 0 {
                            Image(systemName: "star.fill").foregroundStyle(Color.ratingYellow)
                            Text(String(format: "%.1f", episode.voteAverage))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            if !episode.overview.isEmpty {
                Text(episode.overview)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(expanded ? nil : 3)
                    .onTapGesture { withAnimation { expanded.toggle() } }
            }
        }
    }
}
