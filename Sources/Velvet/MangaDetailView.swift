import SwiftUI

/// A manga's page: its cover over a blurred wash of itself, Read (where it's officially published),
/// what it's about, its facts, and More Like This.
struct MangaDetailView: View {
    let manga: Manga
    @Environment(\.openURL) private var openURL
    @State private var details: MangaDetails?
    @State private var error: String?
    @State private var expanded = false
    @State private var shelf = MangaShelf.shared
    @State private var listTaps = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                HStack(spacing: 12) {
                    read
                    // My List, as the hero's +.
                    Button {
                        shelf.toggle(manga)
                        listTaps += 1
                    } label: {
                        Image(systemName: shelf.contains(manga) ? "checkmark" : "plus")
                            .font(.title3.bold())
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 50, height: 50)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .sensoryFeedback(.success, trigger: listTaps)
                    .accessibilityLabel(shelf.contains(manga) ? "Remove from My List" : "Add to My List")
                }
                .padding(.horizontal)
                if let details {
                    about(details)
                } else if let error {
                    ErrorState(message: error) { await load() }
                } else {
                    SkeletonLines(count: 4)
                        .padding(.horizontal)
                }
            }
            .padding(.bottom, 32)
        }
        .background(Color.velvetBackground)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let page = details?.page {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: page) { Image(systemName: "square.and.arrow.up") }
                        .tint(.white)
                }
            }
        }
        .task { if details == nil { await load() } }
    }

    private func load() async {
        error = nil
        do {
            let loaded = try await Kitsu.details(manga)
            withAnimation(.easeOut(duration: 0.25)) { details = loaded }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 14) {
            RemoteImage(url: manga.cover, fallbackText: manga.title)
                .frame(width: 170, height: 255)
                .clipShape(.rect(cornerRadius: 10))
                .shadow(color: .black.opacity(0.5), radius: 18, y: 8)

            Text(manga.title)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            MetadataLine(parts: [manga.kindLabel, manga.year.map(String.init), manga.statusLabel].compactMap { $0 },
                         rating: manga.rating)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .foregroundStyle(.white)
        .background {
            // Runs up under the bar, fading into the page below the title.
            RemoteImage(url: manga.cover)
                .blur(radius: 40, opaque: true)
                .overlay(Color.black.opacity(0.35))
                .clipped()
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.6), location: 0.6),
                        .init(color: .clear, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .padding(.top, -300)
                .allowsHitTesting(false)
        }
    }

    // MARK: Read

    /// To where it's officially published: one button for one place, a menu for several.
    @ViewBuilder
    private var read: some View {
        if let details {
            let readers = details.readers
            if readers.count > 1 {
                Menu {
                    ForEach(readers, id: \.self) { link in
                        Button(link.language.map { "\(link.site) (\($0))" } ?? link.site) { openURL(link.url) }
                    }
                } label: {
                    readLabel("Read", icon: "book.fill")
                }
            } else if let link = readers.first {
                Button { openURL(link.url) } label: { readLabel("Read on \(link.site)", icon: "book.fill") }
            } else {
                // Where to read comes from AniList, which is sometimes switched off.
                readLabel(details.readersUnavailable ? "Reading Links Unavailable" : "No Official Reader Listed",
                          icon: "book.closed", muted: true)
            }
        } else {
            readLabel("Read", icon: "book.fill").redacted(reason: .placeholder).shimmer()
        }
    }

    private func readLabel(_ title: String, icon: String, muted: Bool = false) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .foregroundStyle(muted ? .secondary : Color.black)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(muted ? Color.velvetFill : .white, in: .capsule)
    }

    // MARK: About

    @ViewBuilder
    private func about(_ details: MangaDetails) -> some View {
        if let text = details.description, !text.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(expanded ? nil : 5)
                Button(expanded ? "Less" : "More") { withAnimation(.snappy) { expanded.toggle() } }
                    .font(.subheadline.weight(.semibold))
                    .tint(.white)
            }
            .padding(.horizontal)
        }

        if !details.manga.genres.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(details.manga.genres, id: \.self) { genre in
                        Text(genre)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.velvetFill, in: .capsule)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }

        facts(details)
            .padding(.horizontal)

        if !details.recommendations.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "More Like This")
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(details.recommendations) { other in
                        MangaHoldCard(manga: other) { MangaGridCover(manga: other) }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func facts(_ details: MangaDetails) -> some View {
        let rows: [(String, String)] = [
            ("Chapters", manga.chapters.map(String.init) ?? (manga.status == "RELEASING" ? "Ongoing" : "")),
            ("Volumes", manga.volumes.map(String.init) ?? ""),
            ("Status", manga.statusLabel ?? ""),
        ].filter { !$0.1.isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(rows, id: \.0) { label, value in
                HStack(alignment: .firstTextBaseline) {
                    Text(label).foregroundStyle(.secondary)
                    Spacer(minLength: 16)
                    Text(value).multilineTextAlignment(.trailing)
                }
                .font(.subheadline)
            }
        }
    }
}
