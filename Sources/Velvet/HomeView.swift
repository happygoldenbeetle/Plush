import SwiftUI

struct HomeView: View {
    @Environment(UpdateService.self) private var updates
    @Environment(HomeFeeds.self) private var feeds
    /// Owned by RootView so the sheet survives the tab bar being rebuilt.
    @Binding var showSettings: Bool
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
                    HeroSection(item: feed.hero, art: feed.heroArt, loading: feed.hero == nil && feed.error == nil, topInset: geo.safeAreaInsets.top, stretch: stretch, holdingButton: $holdingButton)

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
    }
}

/// Apple Music–style featured title: full-width artwork running under the top bar,
/// fading into an ambient glow, with the logo and round actions on top.
private struct HeroSection: View {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem?
    let art: LoadedArt?
    /// No hero yet but one is on its way: show the shimmering placeholder.
    let loading: Bool
    let topInset: CGFloat
    let stretch: CGFloat
    @Binding var holdingButton: Bool
    /// Bumped only when the user taps My List, so switching heroes doesn't buzz.
    @State private var listTaps = 0

    @State private var loadingTrailer = false
    @State private var noTrailer = false

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if let item {
                // Keyed by title so a new hero cross-fades in, rather than the old logo morphing into it.
                VStack(spacing: 14) {
                    NavigationLink(value: item) {
                        LogoImage(logo: art?.logo, maxWidth: 270, height: 110, alignment: .center) {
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
                .id(item.id)
                .transition(.opacity)

                actions(for: item)
            } else if loading {
                skeleton
            }
        }
        .padding(.horizontal)
        .padding(.top, topInset + 4)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.72 }
        .foregroundStyle(.white)
        .background {
            if let item, let artwork = art?.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .mask {
                        LinearGradient(
                            // Long eased fade at the bottom into the glow, then black.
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
                    // Apple Music-style stretchy header: pinned to the top edge while pulling,
                    // growing taller so the fill-scaled artwork zooms into the gap.
                    .padding(.top, -stretch)
                    .id(item.id)
                    .transition(.opacity)
            }
        }
        .background {
            AmbientGlow(image: art?.artwork)
                .id(item?.id)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.35), value: item?.id)
    }

    /// Placeholder in the hero's shape (logo, genre line, the three buttons) while it loads.
    private var skeleton: some View {
        VStack(spacing: 14) {
            SkeletonBlock(width: 230, height: 70, radius: 12)
            SkeletonBlock(width: 160, height: 12, radius: 6)
            HStack(spacing: 30) {
                SkeletonBlock(shape: Circle(), width: 54, height: 54)
                SkeletonBlock(shape: Circle(), width: 78, height: 78)
                SkeletonBlock(shape: Circle(), width: 54, height: 54)
            }
            .padding(.top, 6)
        }
        .transition(.opacity)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    private func actions(for item: MediaItem) -> some View {
        HStack(spacing: 30) {
            NavigationLink(value: item) {
                InfoGlyph()
                    .frame(width: 54, height: 54)
                    .contentShape(.circle)
            }
            .buttonStyle(PressReporting(isPressed: $holdingButton))
            .glassEffect(.regular.interactive(), in: .circle)

            Button {
                Task { await playTrailer(item) }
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
            .id(item.id)
            .sensoryFeedback(.success, trigger: listTaps)
        }
        .padding(.top, 6)
    }

    /// The play button opens the trailer on YouTube (details are fetched on demand to find it).
    private func playTrailer(_ item: MediaItem) async {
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
