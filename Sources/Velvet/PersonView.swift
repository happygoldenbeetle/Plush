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
            RemoteImage(url: TMDB.image(person.profilePath, size: "h632"), fallbackText: String(person.name.prefix(1)))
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
                    HoldMenuCard(item: item) { GridPoster(item: item, showsRating: false) }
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
            RemoteImage(url: TMDB.image(person.profilePath, size: "h632"), fallbackText: String(person.name.prefix(1)))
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
