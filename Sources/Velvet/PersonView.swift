import SwiftUI
import UIKit

/// People already looked up this session, so opening a page after its hold preview is instant.
@MainActor
enum PersonCache {
    private static var people: [Int: PersonDetails] = [:]

    static func details(_ id: Int) async throws -> PersonDetails {
        if let known = people[id] { return known }
        let details = try await TMDB.person(id)
        people[id] = details
        return details
    }
}

/// A cast or crew member's page: photo, who they are, a short biography, then everything they're
/// known for as a poster grid (hold a poster for its preview, tap to open it).
struct PersonView: View {
    let person: CastMember

    @State private var details: PersonDetails?
    @State private var loadError: String?
    @State private var expandedBio = false
    @State private var opened: MediaItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if let details {
                    if !details.biography.isEmpty { biography(details.biography) }
                    if !details.credits.isEmpty { knownFor(details.credits) }
                } else if let loadError {
                    ErrorState(message: loadError) { await load() }
                } else {
                    skeleton
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color.velvetBackground)
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: URL(string: "https://www.themoviedb.org/person/\(person.id)")!)
                    .labelStyle(.iconOnly)
                    .tint(.white)
            }
        }
        .navigationDestination(item: $opened) { DetailView(item: $0) }
        .task { await load() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            PersonPhoto(path: person.profilePath, size: "h632")
                .frame(width: 120, height: 180)
                .clipShape(.rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 6) {
                Text(person.name)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                if let department = details?.department {
                    Text(department == "Acting" ? "Actor" : department)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if let details {
                    PersonFacts(details: details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal)
    }

    private func biography(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(expandedBio ? nil : 5)
            Text(expandedBio ? "Less" : "More")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
        }
        .contentShape(.rect)
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { expandedBio.toggle() } }
        .padding(.horizontal)
    }

    private func knownFor(_ credits: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Known For")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(credits.prefix(30)) { item in
                    HoldMenuCard(item: item) { GridPoster(item: item) }
                }
            }
            .padding(.horizontal)
            .environment(\.openTitle) { opened = $0 }
        }
    }

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<4, id: \.self) { _ in SkeletonBlock(height: 12, radius: 6) }
            SkeletonBlock(width: 140, height: 20).padding(.top, 12)
            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { _ in
                    Color.clear
                        .aspectRatio(2 / 3, contentMode: .fit)
                        .overlay { SkeletonBlock(radius: 8) }
                }
            }
        }
        .padding(.horizontal)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    private func load() async {
        loadError = nil
        do {
            details = try await PersonCache.details(person.id)
        } catch {
            loadError = "Couldn't load this person. \(error.localizedDescription)"
        }
    }
}

/// "Born March 4, 1974 (age 51) · Los Angeles, California, USA", or with the death date.
private struct PersonFacts: View {
    let details: PersonDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let born = details.birthday {
                if let died = details.deathday {
                    Text("\(born.formatted(date: .long, time: .omitted)) – \(died.formatted(date: .long, time: .omitted))")
                } else {
                    Text("Born \(born.formatted(date: .long, time: .omitted)) (age \(age(born)))")
                }
            }
            if let place = details.placeOfBirth {
                Text(place).lineLimit(2)
            }
        }
    }

    private func age(_ born: Date) -> Int {
        Calendar.current.dateComponents([.year], from: born, to: .now).year ?? 0
    }
}

/// The card lifted when a cast member is held: their photo with name and role on it, then a few
/// facts and the start of their biography.
struct PersonPreview: View {
    let person: CastMember
    @State private var details: PersonDetails?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PersonPhoto(path: person.profilePath, size: "h632")
                .frame(width: 260, height: 300)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.name)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if !person.character.isEmpty {
                            Text(person.character)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                    .shadow(color: .black.opacity(0.4), radius: 8)
                    .padding(14)
                }
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                if let details {
                    PersonFacts(details: details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !details.biography.isEmpty {
                        Text(details.biography)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(4)
                    } else if !details.credits.isEmpty {
                        // No biography on TMDB (common for smaller roles): what they've been in
                        // instead, so the card isn't left blank.
                        Text("Known for \(ListFormatter.localizedString(byJoining: details.credits.prefix(3).map(\.title)))")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(4)
                    } else {
                        Text("TMDB has no details on them yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    SkeletonBlock(width: 160, height: 10, radius: 5)
                    SkeletonBlock(width: 220, height: 10, radius: 5)
                }
            }
            .padding(14)
            // Fixed height: the details arrive after the card has lifted, and a lifted preview
            // keeps the size it started with.
            .frame(width: 260, height: 150, alignment: .topLeading)
        }
        .background(Color.velvetCard)
        .environment(\.colorScheme, .dark)
        .task { details = try? await PersonCache.details(person.id) }
    }
}

extension CastMember {
    /// Alphabetical by name, ignoring case and accents.
    static func byName(_ a: CastMember, _ b: CastMember) -> Bool {
        a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}

/// Rounded-square photo with the name and role underneath, as in the cast row; the same shape as
/// the tiles in the full cast grid.
struct PersonCard: View {
    let member: CastMember

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if member.profilePath == nil {
                    PersonSilhouette()
                } else {
                    // Portrait photo, top-aligned in the square so the face shows rather than the chest.
                    RemoteImage(url: member.photoURL)
                        .frame(width: 76, height: 114)
                        .offset(y: -6)
                }
            }
            .frame(width: 76, height: 76, alignment: .top)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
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

/// Everyone in a title, as a grid in name order: the director (or a show's creators) first, then
/// the full cast. Tap a person for their page, hold for a preview.
struct CastListView: View {
    let title: String
    let creators: [CastMember]
    let cast: [CastMember]
    let isShow: Bool

    @State private var opened: CastMember?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !creators.isEmpty {
                    section(isShow ? "Created By" : "Directed By", creators.sorted(by: CastMember.byName))
                }
                section("Cast (\(cast.count))", cast.sorted(by: CastMember.byName))
            }
            .padding(.vertical, 12)
        }
        .background(Color.velvetBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { PersonView(person: $0) }
    }

    private func section(_ heading: String, _ people: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: heading)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(people) { member in
                    PersonHoldCard(person: member, cornerRadius: PersonTile.cornerRadius, open: { opened = member }) {
                        PersonTile(member: member)
                    }
                }
            }
            .padding(.horizontal)
        }
    }
}

/// Rounded-square photo with the name and role on it, like the lifted preview; used in the full
/// cast grid.
struct PersonTile: View {
    let member: CastMember
    static let cornerRadius: CGFloat = 16

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .top) {
                if member.profilePath == nil {
                    PersonSilhouette()
                } else {
                    // Photos are 2:3 portraits; show their upper part, where the face is, rather
                    // than the middle (which cut off heads).
                    GeometryReader { geo in
                        RemoteImage(url: TMDB.image(member.profilePath, size: "w185"))
                            .frame(width: geo.size.width, height: geo.size.width * 1.5)
                            .offset(y: -geo.size.width * 0.08)
                    }
                }
            }
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(member.name)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if !member.character.isEmpty {
                        Text(member.character)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .shadow(color: .black.opacity(0.4), radius: 6)
                .padding(8)
            }
            .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
    }
}

/// A person's photo, or a default head-and-shoulders silhouette when TMDB has none.
struct PersonPhoto: View {
    let path: String?
    let size: String

    var body: some View {
        if path == nil {
            PersonSilhouette()
        } else {
            RemoteImage(url: TMDB.image(path, size: size))
        }
    }
}

/// Default profile picture, like a contacts placeholder: a round head a little above the middle
/// and broad shoulders running off the bottom edge, scaled to whatever frame it's given.
struct PersonSilhouette: View {
    var body: some View {
        Color.velvetFill
            .overlay {
                GeometryReader { geo in
                    let w = geo.size.width, h = geo.size.height
                    let head = w * 0.38
                    let headY = h * 0.40
                    let shouldersWidth = w * 0.82
                    let shouldersTop = headY + head / 2 + w * 0.06
                    // A dome with straight sides, long enough to run off the bottom edge in any
                    // frame, so there's never a rounded bottom to the body.
                    let shouldersHeight = h - shouldersTop + shouldersWidth
                    ZStack {
                        Circle()
                            .frame(width: head, height: head)
                            .position(x: w / 2, y: headY)
                        UnevenRoundedRectangle(topLeadingRadius: shouldersWidth / 2, topTrailingRadius: shouldersWidth / 2)
                            .frame(width: shouldersWidth, height: shouldersHeight)
                            .position(x: w / 2, y: shouldersTop + shouldersHeight / 2)
                    }
                }
                .foregroundStyle(.white.opacity(0.28))
            }
            .clipped()
            .accessibilityHidden(true)
    }
}
