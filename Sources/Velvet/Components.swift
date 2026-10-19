import SwiftUI
import SwiftDraw
import UIKit

extension Color {
    static let velvetRed = Color(red: 229 / 255, green: 9 / 255, blue: 20 / 255)
    static let velvetBackground = Color.black
    static let velvetCard = Color(white: 0.13)
    static let ratingYellow = Color(red: 245 / 255, green: 197 / 255, blue: 24 / 255)
}

// MARK: - Skeleton loading

/// A soft highlight sweeping diagonally (top-left → bottom-right) across the view, for skeleton
/// placeholders. Static when Reduce Motion is on.
///
/// Driven by a clock rather than a repeating animation: a `repeatForever` started on appear also
/// captured the view's first layout, so the highlight's size kept animating and it overflowed.
/// The clock also keeps every placeholder on screen shining in sync.
struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sweep = 1.3   // seconds the highlight takes to cross
    private static let period = 1.8  // sweep plus a short pause

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    TimelineView(.animation) { timeline in
                        let phase = Self.phase(at: timeline.date)
                        // A diagonal gradient 3× the view's size (bright band across its middle), so the
                        // band always runs past every edge instead of ending mid-view. It's centred on
                        // the view and slid along the diagonal from fully above-left to fully below-right.
                        GeometryReader { geo in
                            let w = geo.size.width, h = geo.size.height
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.41),
                                    .init(color: .white.opacity(0.04), location: 0.5),
                                    .init(color: .clear, location: 0.59),
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                            .frame(width: w * 3, height: h * 3)
                            .position(x: w / 2 + phase * w, y: h / 2 + phase * h)
                        }
                    }
                    .clipped()
                    .mask(content)
                    .allowsHitTesting(false)
                }
            }
    }

    /// −1 (off the top-left) → 1 (off the bottom-right), eased, then held off-view for the pause.
    private static func phase(at date: Date) -> CGFloat {
        let t = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        guard t < sweep else { return 1 }
        let eased = (1 - cos(.pi * t / sweep)) / 2
        return CGFloat(eased * 2 - 1)
    }
}

extension View {
    func shimmer() -> some View { modifier(Shimmer()) }
}

/// A grey placeholder block in the shape of the content that's on its way.
struct SkeletonBlock<S: Shape>: View {
    var shape: S
    var width: CGFloat?
    var height: CGFloat?

    var body: some View {
        shape
            .fill(Color.velvetCard)
            .frame(width: width, height: height)
            .shimmer()
    }
}

extension SkeletonBlock where S == RoundedRectangle {
    init(width: CGFloat? = nil, height: CGFloat? = nil, radius: CGFloat = 6) {
        self.init(shape: RoundedRectangle(cornerRadius: radius), width: width, height: height)
    }
}

/// Placeholder Home rows: a heading bar over a strip of poster blocks.
struct SkeletonRows: View {
    var count = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    SkeletonBlock(width: 150, height: 20)
                        .padding(.horizontal)
                    HStack(spacing: 10) {
                        ForEach(0..<4, id: \.self) { _ in
                            SkeletonBlock(width: 112, height: 168, radius: 8)
                        }
                    }
                    .padding(.horizontal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

/// Placeholder text lines (last one shorter, like a paragraph).
struct SkeletonLines: View {
    var count = 3
    var height: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                SkeletonBlock(height: height, radius: height / 2)
                    .frame(maxWidth: index == count - 1 ? 200 : .infinity, alignment: .leading)
            }
        }
    }
}

/// Remote image with a dark placeholder; falls back to the title when there's no artwork.
struct RemoteImage: View {
    let url: URL?
    var fallbackText: String?

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            case .failure:
                placeholder
            case .empty:
                if url != nil {
                    Color.velvetCard.shimmer()
                } else {
                    placeholder
                }
            @unknown default:
                placeholder
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            Color.velvetCard
            if url == nil, let fallbackText {
                Text(fallbackText)
                    .font(.caption.bold())
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }
}

/// A title's logo artwork: the PNG (it looks more natural on the artwork), else — or if it fails — the
/// SVG. While we don't yet know whether there is a logo, or while it downloads, the space stays empty;
/// the plain-text title only shows when there's no logo or every version fails to load.
struct TitleLogo<Fallback: View>: View {
    /// False until the logo lookup has finished (nil `logo` then means "this title has no logo").
    let isResolved: Bool
    let logo: LogoArt?
    var maxWidth: CGFloat = 260
    var height: CGFloat = 90
    var alignment: Alignment = .leading
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if !isResolved {
            Color.clear.frame(height: height)
        } else if let url = logo?.png {
            AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit()
                        .frame(maxWidth: maxWidth, maxHeight: height, alignment: alignment)
                case .failure:
                    svg
                default:
                    Color.clear.frame(height: height)
                }
            }
        } else {
            svg
        }
    }

    @ViewBuilder
    private var svg: some View {
        if let url = logo?.svg {
            AsyncSVGView(url: url, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
                switch phase {
                case .success(let image):
                    SVGView(svg: image)
                        .resizable()
                        .aspectRatio(image.size, contentMode: .fit)
                        .frame(maxWidth: maxWidth, maxHeight: height, alignment: alignment)
                case .failure:
                    fallback()
                case .empty:
                    Color.clear.frame(height: height)
                }
            }
        } else {
            fallback()
        }
    }
}

struct RatingBadge: View {
    let rating: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "star.fill")
                .foregroundStyle(Color.ratingYellow)
            Text(rating)
                .foregroundStyle(.white)
        }
        .font(.caption2.bold())
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.black.opacity(0.65), in: .capsule)
    }
}

/// Clean portrait poster for the Home rows (no rating badge; the details page shows it).
struct PosterCard: View {
    let item: MediaItem
    var width: CGFloat = 112

    var body: some View {
        RemoteImage(url: item.posterURL, fallbackText: item.title)
            .frame(width: width, height: width * 1.5)
            .clipShape(.rect(cornerRadius: 8))
            .contentShape(.rect)
            .accessibilityLabel("\(item.title)\(item.rating.map { ", rated \($0)" } ?? "")")
    }
}

/// Poster that fills its grid cell (My List, search, "More Like This").
struct GridPoster: View {
    let item: MediaItem

    var body: some View {
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay { RemoteImage(url: item.posterURL, fallbackText: item.title) }
            .clipShape(.rect(cornerRadius: 8))
            .overlay(alignment: .bottomLeading) {
                if let rating = item.rating {
                    RatingBadge(rating: rating).padding(5)
                }
            }
            .contentShape(.rect)
    }
}

/// Netflix-style Top 10 card: big outlined rank number tucked behind the poster.
struct RankedCard: View {
    let item: MediaItem
    let rank: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: -22) {
            Text("\(rank)")
                .font(.system(size: 120, weight: .black, design: .rounded))
                .foregroundStyle(Color.velvetBackground)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .white.opacity(0.9), radius: 0, x: -1.5, y: 1.5)
                .frame(minWidth: 60)
                .offset(y: 18)
            PosterCard(item: item, width: 104)
        }
        .padding(.trailing, 4)
    }
}

struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.white)
            .padding(.horizontal)
    }
}

// MARK: - Hold menu

/// Long-press menu for a title: My List, trailer and share, over a preview card with the
/// backdrop, metadata and synopsis.
struct MediaContextMenu: ViewModifier {
    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    let item: MediaItem

    func body(content: Content) -> some View {
        content
            // Lift the card with the poster's rounded corners rather than a plain rectangle.
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 8))
            .contextMenu {
            let inList = myList.contains(item)
            Button {
                withAnimation { myList.toggle(item) }
            } label: {
                Label(inList ? "Remove from My List" : "Add to My List", systemImage: inList ? "minus.circle" : "plus")
            }

            Button("Play Trailer", systemImage: "play.rectangle", action: playTrailer)

            ShareLink(item: item.shareURL) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } preview: {
            MediaPreview(item: item)
        }
        // Menu items take the environment tint; keep them white rather than the accent colour.
        .tint(.white)
    }

    /// Details are fetched on demand to find the trailer; buzzes if there isn't one.
    private func playTrailer() {
        Task {
            if let url = try? await TMDB.details(item).trailerURL {
                openURL(url)
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }
}

extension View {
    func mediaContextMenu(_ item: MediaItem) -> some View { modifier(MediaContextMenu(item: item)) }
}

/// The card shown above the hold menu.
private struct MediaPreview: View {
    let item: MediaItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed size: context-menu previews are sized from the ideal size, and a bare aspect ratio
            // left the card taller than its content, with a gap above the artwork.
            RemoteImage(url: TMDB.image(item.backdropPath, size: "w780"), fallbackText: item.title)
                .frame(width: 320, height: 180)
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                MetadataLine(parts: [item.year, item.mediaType.label].compactMap { $0 } + item.genreNames.prefix(1), rating: item.rating)
                    .font(.caption)
                if !item.overview.isEmpty {
                    Text(item.overview)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(4)
                }
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Color.velvetCard)
        .environment(\.colorScheme, .dark)
    }
}

/// Titled horizontal row of posters; each opens the details page.
struct MediaRow: View {
    let title: String
    let items: [MediaItem]
    var ranked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: title)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        NavigationLink(value: item) {
                            if ranked {
                                RankedCard(item: item, rank: index + 1)
                            } else {
                                PosterCard(item: item)
                            }
                        }
                        .buttonStyle(.plain)
                        .mediaContextMenu(item)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
            // Let a held card grow past the row's edges while it lifts, instead of being cut off.
            .scrollClipDisabled()
        }
    }
}

/// "2024 • ★ 7.8 • Series" style line.
struct MetadataLine: View {
    let parts: [String]
    var rating: String?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 { Text("•").foregroundStyle(.tertiary) }
                Text(part)
            }
            if let rating {
                if !parts.isEmpty { Text("•").foregroundStyle(.tertiary) }
                Image(systemName: "star.fill").foregroundStyle(Color.ratingYellow)
                Text(rating)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

extension View {
    /// Tab page heading pinned top-left in the bar (same row as Home's wordmark, just under the
    /// Dynamic Island), instead of the large title that sits a row lower.
    func pageTitle(_ title: String) -> some View {
        navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(title)
                        .font(.largeTitle.bold())
                        .foregroundStyle(.white)
                        .fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .sharedBackgroundVisibility(.hidden)
            }
    }
}

/// "Title ⌄" label shared by the drop-down menus (categories, seasons).
struct DropdownLabel: View {
    let title: String

    var body: some View {
        // Baseline-aligned small symbol: iOS centres it optically on the text, like an inline symbol.
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down")
                .imageScale(.small)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
    }
}

struct ErrorState: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Nothing to show", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await retry() } }
                .buttonStyle(.borderedProminent)
                .tint(.velvetRed)
        }
    }
}
