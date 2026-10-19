import SwiftUI

struct HomeView: View {
    @Environment(UpdateService.self) private var updates
    @Environment(HomeFeeds.self) private var feeds
    /// Owned by RootView so the sheet survives the tab bar being rebuilt.
    @Binding var showSettings: Bool
    /// Bumped when the Home tab is tapped while already on Home.
    let reselected: Int
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var category: Category = .all
    /// The soft top blur only appears once you scroll, so the pills stay crisp at rest.
    @State private var atTop = true
    /// How far past the top the user is pulling; the hero artwork stretches by this much.
    @State private var stretch: CGFloat = 0
    /// True while a hero button is held, so dragging wobbles the glass instead of scrolling the page.
    @State private var holdingButton = false
    /// Lets the poster cards (and their hold-menu previews) push a title in code.
    @State private var path = NavigationPath()

    private var feed: BrowseFeed { feeds.feed(for: category) }

    /// Dot on the gear when a new build is waiting.
    private var updateBadge: Int {
        if case .available = updates.status { 1 } else { 0 }
    }

    var body: some View {
        NavigationStack(path: $path) {
            // The reader respects the safe area, so it knows the status bar + nav bar height;
            // the scroll view inside runs under them so the artwork reaches the top edge.
            GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HeroSection(heroes: feed.heroes, glow: feed.heroGlow, loading: feed.heroes.isEmpty && feed.error == nil, stillLoading: feed.isLoadingHero, topInset: geo.safeAreaInsets.top, stretch: stretch, holdingButton: $holdingButton)

                    if let error = feed.error, feed.rows.isEmpty {
                        ErrorState(message: error) { await feed.load() }
                    } else if feed.rows.isEmpty {
                        SkeletonRows()
                    } else {
                        ForEach(feed.rows) { row in
                            MediaRow(title: row.title, items: row.items, ranked: row.ranked)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollPosition($scrollPosition)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollEdgeEffectHidden(atTop, for: .top)
            .scrollDisabled(holdingButton)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 12 } action: { _, top in
                withAnimation(.easeOut(duration: 0.2)) { atTop = top }
            }
            .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, pull in
                stretch = pull
            }
            .ignoresSafeArea(edges: .top)
            }
            .background(Color.velvetBackground)
            .task(id: category) { await feed.loadIfNeeded() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    CategoryMenu(selection: $category)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape.fill") { showSettings = true }
                        .tint(.white)
                        .badge(updateBadge)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            .environment(\.openTitle) { path.append($0) }
        }
        // Tapping Home again, like Apple's apps: back out of a details page first, then scroll to the top.
        .onChange(of: reselected) {
            if !path.isEmpty {
                path = NavigationPath()
            } else {
                withAnimation(.smooth) { scrollPosition.scrollTo(edge: .top) }
            }
        }
    }
}

/// Apple Music–style featured titles: full-width artwork running under the top bar, fading into an
/// ambient glow, with the logo and round actions on top. Swipe sideways between them; the dots
/// underneath show which one is in view, the current one stretched into a pill. Titles still on
/// their way already have a page (a shimmering placeholder), so the dots and swiping match.
private struct HeroSection: View {
    let heroes: [BrowseFeed.Hero]
    let glow: UIImage?
    let loading: Bool
    let stillLoading: Bool
    let topInset: CGFloat
    let stretch: CGFloat
    @Binding var holdingButton: Bool

    var body: some View {
        // A fresh carousel per set of titles: switching category starts the new one on its first
        // page, cross-fading in, instead of the old position visibly scrolling back to the start.
        ZStack {
            HeroCarousel(heroes: heroes, glow: glow, loading: loading, stillLoading: stillLoading,
                         topInset: topInset, stretch: stretch, holdingButton: $holdingButton)
                .id(heroes.first?.id)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.35), value: heroes.first?.id)
    }
}

private struct HeroCarousel: View {
    let heroes: [BrowseFeed.Hero]
    /// Thumbnail glow shown while the first title's full artwork loads.
    let glow: UIImage?
    /// No hero yet but one is on its way: show the shimmering backdrop placeholder.
    let loading: Bool
    /// More titles are still on their way.
    let stillLoading: Bool
    let topInset: CGFloat
    let stretch: CGFloat
    @Binding var holdingButton: Bool
    /// The page in view, by position. Pinned to the first so the pager stays put as titles arrive.
    @State private var page: Int? = 0
    /// How far through the pages the swipe is (1.5 = halfway from the second to the third),
    /// which slides the artwork along with the pages.
    @State private var progress: CGFloat = 0
    /// True while the user is dragging or the pager is settling, so only real swipes buzz.
    @State private var swiping = false
    /// Width of the soft blend where one title's artwork meets the next.
    private let seam: CGFloat = 50
    /// How far below the hero its colour carries on, fading to black, behind the first rows.
    private let tail: CGFloat = 300

    /// One page per title, counting the ones still on their way.
    private var pageCount: Int {
        stillLoading ? max(BrowseFeed.heroCount, heroes.count) : heroes.count
    }

    private var currentIndex: Int {
        min(max(page ?? 0, 0), max(pageCount - 1, 0))
    }

    private var current: BrowseFeed.Hero? {
        heroes.indices.contains(currentIndex) ? heroes[currentIndex] : nil
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if heroes.isEmpty {
                Color.clear
            } else {
                pager
            }

            // The buttons sit outside the swipeable pages, so pressing and dragging one only wobbles
            // its glass instead of also dragging the carousel. They cross-fade to each title's own.
            if let current {
                HeroActions(item: current.item, holdingButton: $holdingButton)
                    .id(current.id)
                    .transition(.opacity)
                    .padding(.bottom, HeroActions.bottomInset)
            }

            if pageCount > 1, loading || !heroes.isEmpty {
                PageDots(count: pageCount, current: currentIndex)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.72 }
        .background {
            if heroes.isEmpty && loading {
                // While the artwork and logo download: a grey shimmering backdrop, with the title's
                // glow fading in behind it once its thumbnail arrives.
                Color.velvetCard
                    .shimmer()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .mask { HeroBackdropFade() }
                    .padding(.top, -stretch)
                    .transition(.opacity)
            } else {
                artwork
            }
        }
        .background {
            // The thumbnail's glow behind the shimmer while loading; loaded artwork brings its own
            // blur and colour.
            if heroes.isEmpty {
                AmbientGlow(image: glow)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: current?.id)
        .animation(.easeInOut(duration: 0.35), value: heroes.count)
        // Loading ended with fewer titles than placeholders: don't sit on a page that's gone.
        .onChange(of: pageCount) {
            if let page, page >= pageCount { self.page = max(pageCount - 1, 0) }
        }
        .sensoryFeedback(trigger: page) { _, _ in swiping ? .selection : nil }
    }

    /// The titles' artwork, drawn behind the pager and slid along with it like a carousel. While
    /// swiping, each title reaches a little under the next one, which fades in across that strip,
    /// so neighbours blend softly instead of meeting at a hard edge. The strip grows from nothing
    /// at rest to `seam` halfway between pages, so a settled page shows only its own artwork.
    /// Past the first or last page the artwork stays put and only the logo and buttons move.
    private var artwork: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let shown = min(max(progress, 0), CGFloat(max(pageCount - 1, 0)))
            let blend = seam * sin(.pi * (shown - shown.rounded(.down)))
            // Laid out at a fixed size so the artwork doesn't zoom as the strip grows; the mask
            // decides how much of it shows.
            let fullWidth = width + seam
            ZStack(alignment: .leading) {
                // The colour stays put and blends between titles as you swipe, rather than
                // sliding along with each picture.
                let tint = blendedTint(at: shown)
                VStack(spacing: 0) {
                    tint
                    LinearGradient(
                        stops: [
                            .init(color: tint, location: 0),
                            .init(color: tint.opacity(0.55), location: 0.4),
                            .init(color: tint.opacity(0.18), location: 0.75),
                            .init(color: tint.opacity(0), location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: tail)
                }
                .frame(width: width)

                ForEach(0..<pageCount, id: \.self) { index in
                    Group {
                        if heroes.indices.contains(index), let artwork = heroes[index].art.artwork {
                            HeroBackdrop(hero: heroes[index], artwork: artwork, tail: tail)
                        } else {
                            // A title still on its way.
                            VStack(spacing: 0) {
                                Color.velvetCard.shimmer().mask { HeroBackdropFade() }
                                Color.clear.frame(height: tail)
                            }
                        }
                    }
                    .frame(width: fullWidth, height: geo.size.height)
                    .clipped()
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: index == 0 ? .black : .clear, location: 0),
                                .init(color: .black, location: blend / fullWidth),
                                .init(color: .black, location: (width + blend) / fullWidth),
                                .init(color: .clear, location: min((width + blend) / fullWidth + 0.0001, 1)),
                            ],
                            startPoint: .leading, endPoint: .trailing
                        )
                    }
                    .offset(x: (CGFloat(index) - shown) * width)
                    .transition(.opacity)
                }
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
        }
        // Runs on below the hero, behind the first rows, where its colour fades to black.
        .padding(.bottom, -tail)
        // Apple Music-style stretchy header: pinned to the top edge while pulling,
        // growing taller so the fill-scaled artwork zooms into the gap.
        .padding(.top, -stretch)
    }

    /// The titles' colours mixed by swipe position: 0.5 is halfway between the first and second.
    private func blendedTint(at position: CGFloat) -> Color {
        guard let fallback = heroes.first?.tint else { return .black }
        let tints = (0..<max(pageCount, 1)).map { heroes.indices.contains($0) ? heroes[$0].tint : heroes.last?.tint ?? fallback }
        let lower = min(max(Int(position.rounded(.down)), 0), tints.count - 1)
        let upper = min(lower + 1, tints.count - 1)
        let amount = position - CGFloat(lower)
        var from = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0))
        var to = from
        tints[lower].getRed(&from.r, green: &from.g, blue: &from.b, alpha: &from.a)
        tints[upper].getRed(&to.r, green: &to.g, blue: &to.b, alpha: &to.a)
        return Color(
            red: from.r + (to.r - from.r) * amount,
            green: from.g + (to.g - from.g) * amount,
            blue: from.b + (to.b - from.b) * amount
        )
    }

    private var pager: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Group {
                        if heroes.indices.contains(index) {
                            HeroPage(hero: heroes[index], topInset: topInset, holdingButton: $holdingButton)
                                .id(heroes[index].id)
                                .transition(.opacity)
                        } else {
                            Color.clear
                        }
                    }
                    .containerRelativeFrame(.horizontal)
                    .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .defaultScrollAnchor(.leading)
        .defaultScrollAnchor(.leading, for: .sizeChanges)
        .scrollIndicators(.hidden)
        .scrollDisabled(holdingButton)
        .onScrollPhaseChange { _, phase in swiping = phase.isScrolling }
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            (geo.contentOffset.x + geo.contentInsets.leading) / max(geo.containerSize.width, 1)
        } action: { _, value in
            progress = value
        }
    }
}

/// Small dots under the hero; the current page's dot stretches into a pill.
private struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(.white.opacity(index == current ? 0.95 : 0.4))
                    .frame(width: index == current ? 40 : 6, height: 6)
            }
        }
        .animation(.snappy, value: current)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Featured title \(current + 1) of \(count)")
    }
}

/// One title's artwork, the way Apple Music's artist pages do it: it goes soft towards the bottom
/// (a heavily blurred copy shows through as the sharp one fades) and melts away onto the colour
/// HeroCarousel draws behind it, which fades to black over `tail` below the hero.
private struct HeroBackdrop: View {
    let hero: BrowseFeed.Hero
    let artwork: UIImage
    let tail: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let blurred = hero.blurred {
                    fill(blurred)
                        .mask(fade(solidUntil: 0.8, goneBy: 0.98))
                }
                fill(artwork)
                    .mask(fade(solidUntil: 0.64, goneBy: 0.86))
            }
            Color.clear.frame(height: tail)
        }
    }

    private func fill(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }

    /// Opaque down to `solidUntil` (a fraction of the height), eased out to nothing by `goneBy`.
    private func fade(solidUntil: CGFloat, goneBy: CGFloat) -> LinearGradient {
        let middle = (solidUntil + goneBy) / 2
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: solidUntil),
                .init(color: .black.opacity(0.5), location: middle),
                .init(color: .clear, location: goneBy),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }
}

/// Long eased fade at the bottom of the loading shimmer into the glow, then black.
private struct HeroBackdropFade: View {
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.45),
                .init(color: .black.opacity(0.75), location: 0.65),
                .init(color: .black.opacity(0.35), location: 0.85),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }
}

/// One featured title's logo and genres (the artwork is drawn behind the pager, and the buttons
/// float above it in HeroActions).
private struct HeroPage: View {
    let hero: BrowseFeed.Hero
    let topInset: CGFloat
    @Binding var holdingButton: Bool

    private var item: MediaItem { hero.item }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            NavigationLink(value: item) {
                LogoImage(logo: hero.art.logo, maxWidth: 270, height: 110, alignment: .center) {
                    Text(item.title)
                        .font(.largeTitle.weight(.black))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                }
                .shadow(color: .black.opacity(0.35), radius: 12)
            }
            .buttonStyle(.plain)

            Text(([item.mediaType.label] + item.genreNames.prefix(2)).joined(separator: " · "))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal)
        .padding(.top, topInset + 4)
        // Room for the buttons and page dots underneath.
        .padding(.bottom, HeroActions.bottomInset + HeroActions.height + 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
    }
}

/// The hero's round Info / Play / My List buttons for the title in view.
private struct HeroActions: View {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem
    @Binding var holdingButton: Bool
    /// Bumped only when the user taps My List.
    @State private var listTaps = 0

    @State private var loadingTrailer = false
    @State private var noTrailer = false

    /// Tallest button plus the gap above it.
    static let height: CGFloat = 84
    /// Room for the page dots underneath.
    static let bottomInset: CGFloat = 44

    var body: some View {
        HStack(spacing: 30) {
            NavigationLink(value: item) {
                InfoGlyph()
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.interactive(), in: .circle)

            Button {
                Task { await playTrailer() }
            } label: {
                Group {
                    if loadingTrailer {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: "play.fill").font(.title.bold())
                    }
                }
                .foregroundStyle(.black)
                .frame(width: 78, height: 78)
                .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.tint(.white).interactive(), in: .circle)
            .sensoryFeedback(.error, trigger: noTrailer)

            Button {
                myList.toggle(item)
                listTaps += 1
            } label: {
                Image(systemName: myList.contains(item) ? "checkmark" : "plus")
                    .font(.title3.bold())
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.interactive(), in: .circle)
            .sensoryFeedback(.success, trigger: listTaps)
        }
        .padding(.top, 6)
        .foregroundStyle(.white)
    }

    /// The play button opens the trailer on YouTube (details are fetched on demand to find it).
    private func playTrailer() async {
        guard !loadingTrailer else { return }
        loadingTrailer = true
        defer { loadingTrailer = false }
        if let url = try? await TMDB.details(item).trailerURL {
            openURL(url)
        } else {
            noTrailer.toggle()
        }
    }
}


/// Plain button style that reports when it's held, so the page can stop scrolling meanwhile.
private struct PressReporting: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
    }
}

/// A sans "i" drawn from a dot and a rounded stem on one centre line, so it sits exactly centred
/// in its circle (the SF `info` glyph's serif flag makes it look off-centre). Matches the plus's weight.
private struct InfoGlyph: View {
    var body: some View {
        VStack(spacing: 2.6) {
            Circle().frame(width: 4.4, height: 4.4)
            Capsule().frame(width: 3.2, height: 12.5)
        }
    }
}

/// Heavily blurred copy of the hero artwork behind the hero. It reaches far above the page so
/// pulling down reveals the glow instead of a dark gap, and fades to black by the hero's bottom edge.
private struct AmbientGlow: View {
    let image: UIImage?
    private let overscroll: CGFloat = 800
    /// How far the glow keeps fading below the hero, behind the first row.
    private let tail: CGFloat = 320

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .blur(radius: 60, opaque: true)
        .overlay(Color.black.opacity(0.35))
        .clipped()
        .mask {
            VStack(spacing: 0) {
                Color.black.frame(height: overscroll)
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.85), location: 0.4),
                        .init(color: .black.opacity(0.55), location: 0.62),
                        .init(color: .black.opacity(0.25), location: 0.8),
                        .init(color: .black.opacity(0.08), location: 0.92),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
        .padding(.top, -overscroll)
        .padding(.bottom, -tail)
        .allowsHitTesting(false)
    }
}

/// All / Movies / Shows / Anime as a compact drop-down in the top bar, next to Settings.
private struct CategoryMenu: View {
    @Binding var selection: Category

    var body: some View {
        Menu {
            Picker("Category", selection: $selection.animation(.snappy)) {
                ForEach(Category.allCases) { Text($0.rawValue).tag($0) }
            }
        } label: {
            DropdownLabel(title: selection.rawValue)
                .padding(.horizontal, 6)
        }
        .sensoryFeedback(.selection, trigger: selection)
    }
}
