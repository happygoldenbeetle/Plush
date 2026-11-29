import SwiftUI
import CoreImage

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
    /// How far past the top the user is pulling; the hero artwork stretches by this much. Kept in
    /// an object Home's body never reads, so a pull redraws only the artwork, not every row.
    @State private var pull = HeroPull()
    /// True while a hero button is held, so dragging wobbles the glass instead of scrolling the page.
    @State private var holdingButton = false
    /// Lets the poster cards (and their hold-menu previews) push a title in code.
    @State private var path = NavigationPath()
    /// Playback started from a card's hold menu or Continue Watching.
    @Binding var cardPlayback: PlaybackRequest?

    private var feed: BrowseFeed { feeds.feed(for: category) }

    /// Dot on the gear when a new build is waiting.
    private var updateBadge: Int {
        if case .available = updates.status { 1 } else { 0 }
    }

    /// The first row shown at or after `index` in the category's list (an earlier one may be
    /// missing or still on its way).
    private func firstRow(from index: Int) -> Int? {
        feed.rows.first { $0.id >= index }?.id
    }

    var body: some View {
        NavigationStack(path: $path) {
            // The reader respects the safe area, so it knows the status bar + nav bar height;
            // the scroll view inside runs under them so the artwork reaches the top edge.
            GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HeroSection(category: category, heroes: feed.heroes, glow: feed.heroGlow, loading: feed.heroes.isEmpty && feed.error == nil, stillLoading: feed.isLoadingHero, topInset: geo.safeAreaInsets.top, pull: pull, holdingButton: $holdingButton)

                    if let error = feed.error, feed.rows.isEmpty {
                        ErrorState(message: error) { await feed.load() }
                    } else if feed.rows.isEmpty {
                        SkeletonRows()
                    } else {
                        ForEach(feed.rows) { row in
                            // As on Netflix: Continue Watching between the two Top 10s, then what's
                            // like the last thing watched. Placed by row, since rows arrive in any order.
                            if category == .all {
                                if row.id == firstRow(from: 1) { ContinueWatchingRow() }
                                if row.id == firstRow(from: 2) { BecauseYouWatchedRow() }
                            }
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
            .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, amount in
                pull.amount = amount
            }
            .ignoresSafeArea(edges: .top)
            }
            .background(Color.plushBackground)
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
            .environment(\.playTitle) { cardPlayback = $0 }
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
    let category: Category
    let heroes: [BrowseFeed.Hero]
    let glow: UIImage?
    let loading: Bool
    let stillLoading: Bool
    let topInset: CGFloat
    let pull: HeroPull
    @Binding var holdingButton: Bool

    var body: some View {
        // A fresh carousel per category: switching starts the new one on its first page,
        // cross-fading in, instead of the old position visibly scrolling back to the start. (Keyed
        // by category, not by first title, so the first title arriving doesn't swap the whole
        // carousel, which cross-faded the shimmer out and the hero in and dipped to black between.)
        ZStack {
            HeroCarousel(heroes: heroes, placeholders: BrowseFeed.heroCount, glow: glow, loading: loading,
                         stillLoading: stillLoading, pull: pull, holdingButton: $holdingButton) { hero in
                HeroPage(hero: hero, topInset: topInset, holdingButton: $holdingButton)
            } actions: { hero in
                HeroActions(item: hero.item, holdingButton: $holdingButton)
            }
                // Settles its own layout before fading in, rather than its contents flying into place.
                .geometryGroup()
                .id(category)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.35), value: category)
    }
}

/// What a hero page shows: a title with its artwork, downloaded before it appears. Home's films and
/// shows, and the Books page's manga.
protocol HeroContent: Identifiable where ID == String {
    var art: LoadedArt { get }
}

extension BrowseFeed.Hero: HeroContent {}

/// The swipeable hero, shared by Home and Books; each says what goes on a page and which buttons
/// float over it.
struct HeroCarousel<Hero: HeroContent, Page: View, Actions: View>: View {
    let heroes: [Hero]
    /// How many pages there are while titles are still on their way.
    let placeholders: Int
    /// Thumbnail glow shown while the first title's full artwork loads.
    let glow: UIImage?
    /// No hero yet but one is on its way: show the shimmering backdrop placeholder.
    let loading: Bool
    /// More titles are still on their way.
    let stillLoading: Bool
    let pull: HeroPull
    @Binding var holdingButton: Bool
    private let pageContent: (Hero) -> Page
    private let actions: (Hero) -> Actions

    init(heroes: [Hero], placeholders: Int, glow: UIImage?, loading: Bool, stillLoading: Bool, pull: HeroPull,
         holdingButton: Binding<Bool>, @ViewBuilder page: @escaping (Hero) -> Page, @ViewBuilder actions: @escaping (Hero) -> Actions) {
        self.heroes = heroes
        self.placeholders = placeholders
        self.glow = glow
        self.loading = loading
        self.stillLoading = stillLoading
        self.pull = pull
        _holdingButton = holdingButton
        pageContent = page
        self.actions = actions
    }
    /// The page in view, by position. Pinned to the first so the pager stays put as titles arrive.
    @State private var page: Int? = 0
    /// How far through the pages the swipe is (1.5 = halfway from the second to the third),
    /// which slides the artwork along with the pages.
    @State private var progress: CGFloat = 0
    /// True while the user is dragging or the pager is settling, so only real swipes buzz.
    @State private var swiping = false
    /// Width of the soft blend where one title's artwork meets the next.
    private let seam: CGFloat = 50
    /// The hero's width over its height: the part of each artwork on screen, whose bottom edge
    /// the glow carries on from.
    @State private var aspect: CGFloat?

    /// One page per title, counting the ones still on their way.
    private var pageCount: Int {
        stillLoading ? max(placeholders, heroes.count) : heroes.count
    }

    private var currentIndex: Int {
        min(max(page ?? 0, 0), max(pageCount - 1, 0))
    }

    private var current: Hero? {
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
                actions(current)
                    .id(current.id)
                    .transition(.opacity)
                    .padding(.bottom, HeroActions.bottomInset)
            }

            if pageCount > 1, loading || !heroes.isEmpty {
                PageDots(count: pageCount, current: currentIndex)
                    .padding(.bottom, 8)
                    // Placed instantly rather than sliding in with the hero's first appearance
                    // (the pill's own stretch between pages still animates).
                    .transaction { $0.animation = nil }
            }
        }
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.72 }
        .onGeometryChange(for: CGFloat?.self) { geo in
            geo.size.height > 0 ? (geo.size.width / geo.size.height * 100).rounded() / 100 : nil
        } action: { aspect = $0 }
        .background {
            if heroes.isEmpty && loading {
                // While the artwork and logo download: a grey shimmering backdrop, with the title's
                // glow fading in behind it once its thumbnail arrives.
                Color.plushCard
                    .shimmer()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .mask { HeroBackdropFade() }
                    .modifier(HeroStretch(pull: pull))
                    // Stays until the artwork has faded in over it, so there's no dark dip between.
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.2).delay(0.35))))
            } else {
                artwork
                    .transition(.opacity)
            }
        }
        .background {
            AmbientGlow(image: current?.art.artwork ?? heroes.first?.art.artwork ?? glow, dimming: 0.2, long: true, aspect: aspect)
                .id(current?.id)
                .transition(.opacity)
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
                ForEach(0..<pageCount, id: \.self) { index in
                    // The page is filled at the screen's width, so only the poster's shape decides
                    // the crop; the strip it reaches under its neighbour mirrors its own edge, which
                    // carries on seamlessly and only shows mid-swipe.
                    HStack(spacing: 0) {
                        heroPage(index, width: width, height: geo.size.height)
                        heroPage(index, width: width, height: geo.size.height)
                            .scaleEffect(x: -1, y: 1)
                            .frame(width: seam, alignment: .leading)
                            .clipped()
                    }
                    .frame(width: fullWidth, height: geo.size.height, alignment: .leading)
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
        .mask { HeroBackdropFade() }
        // Apple Music-style stretchy header: pinned to the top edge while pulling, zooming into
        // the gap.
        .modifier(HeroStretch(pull: pull))
    }

    /// One title's artwork, filled to `width` × `height`.
    private func heroPage(_ index: Int, width: CGFloat, height: CGFloat) -> some View {
        Group {
            if heroes.indices.contains(index), let artwork = heroes[index].art.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    // Sharp down most of the picture, then frosting over by degrees on the way down
                    // to the glow, so there's no line where the blur begins.
                    .overlay { FrostedFade(image: artwork, from: 0.62, to: 0.94, dimming: 0.2) }
            } else {
                // A title still on its way.
                Color.plushCard.shimmer()
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    private var pager: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Group {
                        if heroes.indices.contains(index) {
                            pageContent(heroes[index])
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
        // The first title arrives inside an animation, and the pager's first layout (page widths,
        // scroll offset) was animated with it, sliding the logo in from the right. Lay it out
        // instantly instead; the carousel still fades in as a whole.
        .transaction { $0.animation = nil }
    }
}

/// Small dots under the hero; the current page's dot stretches into a pill.
struct PageDots: View {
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

/// Long eased fade at the bottom of the backdrop into the glow, then black.
/// A small, heavily blurred copy of a hero's artwork, for the frosted lower part of the hero.
enum FrostedArt {
    private static let context = CIContext()

    /// Small copies of `image`, each blurred more than the last, for FrostedFade. Cached, and
    /// blurred small: far cheaper, and the blur hides the lost detail anyway.
    static func levels(_ image: UIImage) -> [UIImage] {
        if let cached = frostings.object(forKey: image) as? [UIImage] { return cached }
        let width: CGFloat = 240
        let size = CGSize(width: width, height: max((image.size.height * width / max(image.size.width, 1)).rounded(), 1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let input = CIImage(image: small) else { return [] }
        // Clamped first, so the edges blur into the picture's own colours rather than to clear.
        let levels = [1.5, 3.5, 7, 13].compactMap { sigma in
            context.createCGImage(input.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: input.extent),
                                  from: input.extent).map { UIImage(cgImage: $0) }
        }
        frostings.setObject(levels as NSArray, forKey: image)
        return levels
    }

    /// NSCache is thread-safe.
    nonisolated(unsafe) private static let glows = NSCache<UIImage, UIImage>()
    nonisolated(unsafe) private static let frostings = NSCache<UIImage, NSArray>()
    nonisolated(unsafe) private static let washes = NSCache<WashKey, UIImage>()

    /// The same artwork can be washed for the details banner and for Home's taller hero.
    private final class WashKey: NSObject {
        let image: UIImage
        let aspect: CGFloat
        init(_ image: UIImage, _ aspect: CGFloat) { self.image = image; self.aspect = aspect }
        override var hash: Int { image.hash ^ aspect.hashValue }
        override func isEqual(_ other: Any?) -> Bool {
            guard let other = other as? WashKey else { return false }
            return other.image === image && other.aspect == aspect
        }
    }

    /// The bottom strip of the part of `image` a banner of `aspect` (width / height) shows, fully
    /// blurred: stretched under the banner, its colours carry on down from the picture's lower edge.
    static func wash(_ image: UIImage, aspect: CGFloat) -> UIImage? {
        let key = WashKey(image, aspect)
        if let cached = washes.object(forKey: key) { return cached }
        guard let cg = image.cgImage else { return nil }
        let width = CGFloat(cg.width), height = CGFloat(cg.height)
        let shown = min(width, height * aspect)
        let band = max(1, (height * 0.28).rounded())
        guard let strip = cg.cropping(to: CGRect(x: ((width - shown) / 2).rounded(), y: height - band, width: shown.rounded(), height: band)),
              let wash = glow(UIImage(cgImage: strip)) else { return nil }
        washes.setObject(wash, forKey: key)
        return wash
    }

    /// A tiny, fully blurred copy for AmbientGlow, stretched to fill. A live blur over the glow's
    /// full size (well past the screen) made the system's drawing process render it off screen at
    /// 3x, several hundred MB, and rotating the player over Home ran it out of memory.
    static func glow(_ image: UIImage) -> UIImage? {
        if let cached = glows.object(forKey: image) { return cached }
        let width: CGFloat = 48
        let size = CGSize(width: width, height: max((image.size.height * width / max(image.size.width, 1)).rounded(), 1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let input = CIImage(image: small) else { return nil }
        let output = input.clampedToExtent().applyingGaussianBlur(sigma: 5).cropped(to: input.extent)
        guard let glow = context.createCGImage(output, from: input.extent).map({ UIImage(cgImage: $0) }) else { return nil }
        glows.setObject(glow, forKey: image)
        return glow
    }
}

/// Frosted glass over the lower part of a picture, as in Apple's apps: lightly blurred at `from`
/// (a fraction of the height), more and more blurred further down, fully frosted by `to`, so the
/// picture turns into the glow behind it without a visible line where the blur starts. Each
/// level is a pre-blurred copy fading in a little lower than the one before; blurring live
/// would redraw the blur every frame of a swipe or pull. Fill the same frame as the picture.
struct FrostedFade: View {
    let image: UIImage
    var from: CGFloat
    var to: CGFloat
    /// Darkening reached at `to`, matching the glow's.
    var dimming: Double = 0
    @State private var levels: [UIImage] = []

    var body: some View {
        ZStack {
            ForEach(levels.indices, id: \.self) { index in
                Image(uiImage: levels[index])
                    .resizable()
                    .scaledToFill()
                    // Clipped to the frame first, so the ramp runs down what's on screen.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .mask { ramp(index, of: levels.count) }
            }
            if !levels.isEmpty, dimming > 0 {
                Color.black.opacity(dimming).mask { ramp(0, of: 1) }
            }
        }
        .transition(.opacity)
        .allowsHitTesting(false)
        .task(id: ObjectIdentifier(image)) {
            let image = image
            let made = await Task.detached(priority: .userInitiated) { FrostedArt.levels(image) }.value
            withAnimation(.easeOut(duration: 0.25)) { levels = made }
        }
    }

    /// Level `index` of `count` fades in across its own overlapping stretch of `from`…`to`.
    private func ramp(_ index: Int, of count: Int) -> some View {
        let step = (to - from) / CGFloat(count)
        let start = from + step * CGFloat(index)
        let end = min(start + step * 2, to)
        return LinearGradient(stops: [
            .init(color: .clear, location: start),
            .init(color: .black.opacity(0.5), location: (start + end) / 2),
            .init(color: .black, location: end),
        ], startPoint: .top, endPoint: .bottom)
    }
}

/// How far past the top Home is being pulled.
@MainActor @Observable final class HeroPull {
    var amount: CGFloat = 0
}

/// Grows the hero's artwork up into the gap above it while Home is pulled down, keeping its
/// bottom edge in place. A scale rather than a taller frame, so each frame of the pull is only
/// drawn again, not laid out again (re-laying out the artwork and its masks made the
/// rubber-band stutter).
private struct HeroStretch: ViewModifier {
    let pull: HeroPull

    func body(content: Content) -> some View {
        let amount = pull.amount
        content.visualEffect { content, proxy in
            content.scaleEffect(1 + amount / max(proxy.size.height, 1), anchor: .bottom)
        }
    }
}

struct HeroBackdropFade: View {
    var body: some View {
        LinearGradient(
            stops: [
                // A long, eased tail, so the artwork thins into the glow with no visible edge.
                // Solid through most of the hero, so the cover keeps its height on screen.
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.62),
                .init(color: .black.opacity(0.82), location: 0.73),
                .init(color: .black.opacity(0.52), location: 0.83),
                .init(color: .black.opacity(0.24), location: 0.91),
                .init(color: .black.opacity(0.07), location: 0.97),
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
struct HeroActions: View {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem
    @Binding var holdingButton: Bool
    /// Bumped only when the user taps My List.
    @State private var listTaps = 0

    @State private var playback: PlaybackRequest?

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
                playback = PlaybackRequest(item: item, season: item.mediaType == .tv ? 1 : nil,
                    episode: item.mediaType == .tv ? 1 : nil)
            } label: {
                Group {
                    Image(systemName: "play.fill").font(.title.bold())
                }
                .foregroundStyle(.black)
                .frame(width: 78, height: 78)
                .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.tint(.white).interactive(), in: .circle)
            .accessibilityLabel("Play \(item.title)")

            ListToggle(item: item, changed: { listTaps += 1 }) {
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
        .fullScreenCover(item: $playback) { PlaybackScreen(request: $0) }
    }

}


/// Plain button style that reports when it's held, so the page can stop scrolling meanwhile.
struct PressReporting: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
    }
}

/// A sans "i" drawn from a dot and a rounded stem on one centre line, so it sits exactly centred
/// in its circle (the SF `info` glyph's serif flag makes it look off-centre). Matches the plus's weight.
/// Also used, scaled down, for the episode info buttons on the details page.
struct InfoGlyph: View {
    var scale: CGFloat = 1

    var body: some View {
        VStack(spacing: 2.6 * scale) {
            Circle().frame(width: 4.4 * scale, height: 4.4 * scale)
            Capsule().frame(width: 3.2 * scale, height: 12.5 * scale)
        }
    }
}

/// Heavily blurred copy of the hero artwork behind the hero. It reaches far above the page so
/// pulling down reveals the glow instead of a dark gap, and fades to black by the hero's bottom edge.
struct AmbientGlow: View {
    let image: UIImage?
    /// How much the glow is darkened.
    var dimming: Double = 0.35
    /// Home's: stronger, at full strength through the hero, and fading over the rows below it
    /// rather than inside the hero (where it had all but gone by the hero's bottom).
    var long = false
    /// Given the shown part's shape (width over height), the glow is the details page's wash:
    /// the bottom strip of what's on screen, blurred and stretched, so it carries on the colours
    /// at the artwork's lower edge instead of averaging the whole picture into one colour.
    var aspect: CGFloat? = nil
    private let overscroll: CGFloat = 800
    /// How far the glow keeps fading below the hero, behind the first row.
    private var tail: CGFloat { long ? 600 : 320 }

    private var fade: [Gradient.Stop] {
        long ? [
            .init(color: .black, location: 0),
            .init(color: .black, location: 0.5),
            .init(color: .black.opacity(0.85), location: 0.62),
            .init(color: .black.opacity(0.6), location: 0.74),
            .init(color: .black.opacity(0.32), location: 0.85),
            .init(color: .black.opacity(0.12), location: 0.94),
            .init(color: .clear, location: 1),
        ] : [
            .init(color: .black, location: 0),
            .init(color: .black.opacity(0.85), location: 0.4),
            .init(color: .black.opacity(0.55), location: 0.62),
            .init(color: .black.opacity(0.25), location: 0.8),
            .init(color: .black.opacity(0.08), location: 0.92),
            .init(color: .clear, location: 1),
        ]
    }

    var body: some View {
        Group {
            if let aspect, let wash = image.flatMap({ FrostedArt.wash($0, aspect: aspect) }) {
                Image(uiImage: wash).resizable().interpolation(.high)
            } else if let glow = image.flatMap(FrostedArt.glow) {
                Image(uiImage: glow).resizable().interpolation(.high).scaledToFill()
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(Color.black.opacity(dimming))
        .clipped()
        .mask {
            VStack(spacing: 0) {
                Color.black.frame(height: overscroll)
                LinearGradient(stops: fade, startPoint: .top, endPoint: .bottom)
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
                ForEach(Category.allCases) { Text($0.title).tag($0) }
            }
        } label: {
            DropdownLabel(title: selection.title)
                .padding(.horizontal, 6)
        }
        .sensoryFeedback(.selection, trigger: selection)
    }
}
