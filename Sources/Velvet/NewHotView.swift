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
            .background(Color.velvetBackground)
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
            // About a quarter of the digits hides; the cover's soft upward shadow fades them into it
            // instead of a hard cut.
            VStack(alignment: .leading, spacing: -34) {
                if showDate, let date { dateHeader(date) }
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { RemoteImage(url: TMDB.image(item.backdropPath, size: "w780"), fallbackText: item.title) }
                    .clipShape(.rect(cornerRadius: 10))
                    .shadow(color: .black.opacity(showDate ? 0.8 : 0), radius: 10, y: -8)
            }

            HStack(alignment: .center) {
                Text(item.title)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Spacer()
                // Sized to the title's line, so it doesn't push the genres down.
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

            MetadataLine(parts: [item.mediaType.label] + Array(item.genreNames.prefix(2)), rating: IMDb.shared.rating(for: item))
                .font(.caption)
                .loadsIMDbRating(for: item)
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

    /// A huge outlined day, like the Top 10 ranks on Home, with the month and weekday beside it.
    /// Its lower part tucks behind the cover.
    private func dateHeader(_ date: Date) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(date.formatted(.dateTime.day()))
                .font(.system(size: 84, weight: .black, design: .rounded))
                .foregroundStyle(Color.velvetBackground)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: 1.5)
            VStack(alignment: .leading, spacing: 1) {
                Text(date.formatted(.dateTime.month(.abbreviated)).uppercased())
                    .font(.subheadline.weight(.heavy))
                    .foregroundStyle(.white)
                Text(date.formatted(.dateTime.weekday(.wide)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Level with the top of the digits rather than the top of the text's line box.
            .padding(.top, 23)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Coming \(date.formatted(date: .long, time: .omitted))")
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
                SkeletonBlock(width: 180, height: 22)
                Spacer()
                SkeletonBlock(shape: Circle(), width: 30, height: 30)
            }
            SkeletonBlock(width: 140, height: 12, radius: 6)
            SkeletonLines(count: 2)
        }
        .padding(.horizontal)
    }
}
