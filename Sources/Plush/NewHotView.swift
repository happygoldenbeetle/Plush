import SwiftUI

/// "New & Hot": upcoming releases and what's trending this week.
struct NewHotView: View {
    enum Section: String, CaseIterable, Identifiable {
        case comingSoon = "Coming Soon"
        case trending = "Everyone's Watching"
        var id: String { rawValue }
    }

    @State private var section: Section = .comingSoon
    @State private var comingSoon: [MediaItem] = []
    @State private var trending: [MediaItem] = []
    @State private var error: String?

    private var items: [MediaItem] { section == .comingSoon ? comingSoon : trending }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Picker("Section", selection: $section) {
                        ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    if let error, items.isEmpty {
                        ErrorState(message: error) { await load() }
                    } else if items.isEmpty {
                        LazyVStack(spacing: 28) {
                            ForEach(0..<3, id: \.self) { _ in SkeletonReleaseCard() }
                        }
                        .accessibilityElement()
                        .accessibilityLabel("Loading")
                    } else {
                        LazyVStack(spacing: 28) {
                            ForEach(items) { item in
                                NavigationLink(value: item) {
                                    ReleaseCard(item: item, showDate: section == .comingSoon)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .background(Color.plushBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("New & Hot")
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            .task { if comingSoon.isEmpty || trending.isEmpty { await load() } }
        }
    }

    private func load() async {
        error = nil
        let today = TMDB.todayISO
        async let movies = TMDB.list("/discover/movie", [
            "primary_release_date.gte": today, "sort_by": "popularity.desc", "with_release_type": "2|3",
        ], type: .movie)
        async let shows = TMDB.list("/discover/tv", [
            "first_air_date.gte": today, "sort_by": "popularity.desc", "with_original_language": "en",
        ], type: .tv)
        async let hot = TMDB.list("/trending/all/week")

        // Each section fills in on its own, so one failing doesn't blank the other.
        var failure: Error?
        do {
            let upcoming = try await (movies + shows).filter { $0.backdropPath != nil && $0.releaseDate != nil }
            comingSoon = upcoming.sorted { ($0.releaseDate ?? "") < ($1.releaseDate ?? "") }
        } catch { failure = error }
        do {
            trending = try await hot.filter { $0.backdropPath != nil }
        } catch { failure = error }
        if let failure { self.error = "Couldn't load releases. \(failure.localizedDescription)" }
    }
}

private struct ReleaseCard: View {
    @Environment(MyList.self) private var myList
    let item: MediaItem
    let showDate: Bool
    /// Bumped only when the + is tapped, for its vibration.
    @State private var listTaps = 0

    private var date: Date? {
        item.releaseDate.flatMap { try? Date($0, strategy: .iso8601.year().month().day()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The cover is drawn after the date, so it sits over the date's lower part.
            // Just the bottom edge of the digits hides; the cover's soft upward shadow fades them
            // into it instead of a hard cut.
            VStack(alignment: .leading, spacing: -26) {
                if showDate, let date { dateHeader(date) }
                ReleaseCover(item: item)
                    .shadow(color: .black.opacity(showDate ? 0.8 : 0), radius: 10, y: -8)
            }

            // The name is on the cover (logo, or text when there's none), so this row is just the
            // genres with My List beside them.
            HStack(alignment: .center) {
                MetadataLine(parts: [item.mediaType.label] + Array(item.genreNames.prefix(2)), rating: IMDb.shared.rating(for: item))
                    .font(.caption)
                    .loadsIMDbRating(for: item)
                    .lineLimit(1)
                Spacer()
                Button {
                    myList.toggle(item)
                    listTaps += 1
                } label: {
                    Image(systemName: myList.contains(item) ? "checkmark" : "plus")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 30, height: 30)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(myList.contains(item) ? "Remove from My List" : "Add to My List")
                .sensoryFeedback(.success, trigger: listTaps)
            }
            if !item.overview.isEmpty {
                Text(item.overview)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(3)
            }
        }
        .padding(.horizontal)
        .contentShape(.rect)
    }

    /// A huge outlined day, like the Top 10 ranks on Home, with "OCT · Tuesday" beside it.
    /// Its lower part tucks behind the cover.
    private func dateHeader(_ date: Date) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            Text(date.formatted(.dateTime.day()))
                .font(.system(size: 84, weight: .black, design: .rounded))
                .foregroundStyle(Color.plushBackground)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: 1.5)
            // "OCT · Tuesday"
            (Text(date.formatted(.dateTime.month(.abbreviated)).uppercased())
                .font(.subheadline.weight(.heavy))
                .foregroundStyle(.white)
            + Text("  ·  \(date.formatted(.dateTime.weekday(.wide)))")
                .font(.subheadline)
                .foregroundStyle(.secondary))
                .lineLimit(1)
            // Resting just above the cover's top edge, which overlaps this row by 26 pt.
            .padding(.bottom, 32)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Coming \(date.formatted(date: .long, time: .omitted))")
    }
}

/// The cover with the title's logo on it. Artwork and logo are fetched together and appear at
/// once, like the hero and the hold preview; the same cover and logo as those, too. Until then an
/// opaque shimmer, so the date behind it doesn't show through.
/// A title's backdrop with its logo on it, both loaded together (also used by Continue Watching).
struct ReleaseCover: View {
    let item: MediaItem
    var logoWidth: CGFloat = 160
    var logoHeight: CGFloat = 52
    var inset: CGFloat = 14
    var radius: CGFloat = 10
    /// The title as text when there's no logo; off where the title is written beside the cover.
    var titleFallback = true
    @State private var art: LoadedArt?

    init(item: MediaItem, logoWidth: CGFloat = 160, logoHeight: CGFloat = 52, inset: CGFloat = 14, radius: CGFloat = 10, titleFallback: Bool = true) {
        self.item = item
        self.titleFallback = titleFallback
        self.logoWidth = logoWidth
        self.logoHeight = logoHeight
        self.inset = inset
        self.radius = radius
        // Seen before: shown on the first frame, without the shimmer.
        _art = State(initialValue: LoadedArt.cachedCover(for: item, size: "w780"))
    }

    var body: some View {
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                // Grey underneath, picture fading in on top (see RemoteImage).
                if art == nil { Color.plushCard.shimmer() } else { Color.plushCard }
            }
            .overlay {
                if let art {
                    Group {
                        if let artwork = art.artwork {
                            Image(uiImage: artwork).resizable().scaledToFill()
                        } else {
                            Color.plushCard
                        }
                    }
                    .overlay {
                        // Soft shade so a white logo stays readable on bright artwork.
                        LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom)
                    }
                    .overlay(alignment: .bottomLeading) {
                        LogoImage(logo: art.logo, maxWidth: logoWidth, height: logoHeight, alignment: .bottomLeading) {
                            if titleFallback {
                                Text(item.title)
                                    .font(logoHeight < 40 ? .subheadline.weight(.bold) : .title3.weight(.bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                            }
                        }
                            .shadow(color: .black.opacity(0.4), radius: 8)
                            .padding(inset)
                    }
                    .transition(.opacity)
                }
            }
            .clipShape(.rect(cornerRadius: radius))
            .task(id: item.id) {
                guard art == nil else { return }
                // A logo already chosen (or saved with a download) needn't wait on TMDB.
                var logo = LogoChoice.known(for: item)
                if logo == nil { logo = .some((try? await TMDB.heroArt(for: item))?.logo) }
                let loaded = await LoadedArt.load(artwork: TMDB.image(CoverChoice.backdrop(for: item), size: "w780"), logo: logo ?? nil)
                withAnimation(.easeOut(duration: 0.25)) { art = loaded }
            }
    }
}

/// Placeholder in the shape of a ReleaseCard while releases load.
private struct SkeletonReleaseCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { SkeletonBlock(radius: 10) }
            HStack {
                SkeletonBlock(width: 140, height: 12, radius: 6)
                Spacer()
                SkeletonBlock(shape: Circle(), width: 30, height: 30)
            }
            SkeletonLines(count: 2)
        }
        .padding(.horizontal)
    }
}
