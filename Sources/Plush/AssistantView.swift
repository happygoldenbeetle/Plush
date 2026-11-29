import SwiftUI

/// One request to the assistant and how it went.
struct AssistantTurn: Identifiable {
    enum State {
        case working(String)
        case failed(String)
        /// A chat answer.
        case replied(String)
        case proposed(Proposal)
        /// Saved: how many, and where.
        case added(Proposal, count: Int, place: String)
    }

    let id = UUID()
    let request: String
    var state: State
}

/// The assistant's conversation, kept while the app runs so switching tabs doesn't lose it.
@MainActor
@Observable
final class AssistantSession {
    static let shared = AssistantSession()
    var turns: [AssistantTurn] = []
    private var running: Task<Void, Never>?

    var isWorking: Bool { running != nil }

    func send(_ request: String) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, running == nil else { return }
        let turn = AssistantTurn(request: request, state: .working("Thinking…"))
        turns.append(turn)
        run(turn.id, request)
    }

    func retry(_ id: UUID) {
        guard running == nil, let turn = turns.first(where: { $0.id == id }) else { return }
        update(id, .working("Thinking…"))
        run(id, turn.request)
    }

    func stop() {
        running?.cancel()
    }

    func clear() {
        running?.cancel()
        turns = []
    }

    func confirm(_ id: UUID, chosen: Set<String>, folder: String, into myList: MyList) {
        guard let turn = turns.first(where: { $0.id == id }), case .proposed(let proposal) = turn.state else { return }
        let items = proposal.entries.map(\.item).filter { chosen.contains($0.id) }
        guard !items.isEmpty else { return }
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        myList.addFromAssistant(items, folder: name)
        let place = name.isEmpty ? "Library" : name
        RemoteLog.info("Assistant", "Added \(items.count) titles to \(name.isEmpty ? "the Watchlist" : "folder \(name)")")
        update(id, .added(proposal, count: items.count, place: place))
    }

    /// The turns before this one, as the model should see them.
    private func history(before id: UUID) -> [Assistant.Message] {
        var messages: [Assistant.Message] = []
        for turn in turns {
            if turn.id == id { break }
            let answer: String? = switch turn.state {
            case .replied(let text): text
            case .proposed(let proposal): Self.summary(proposal, saved: nil)
            case .added(let proposal, let count, let place): Self.summary(proposal, saved: "Added \(count) to \(place).")
            case .working, .failed: nil
            }
            // A request with no answer (failed or stopped) is left out with it.
            guard let answer else { continue }
            messages.append(.init(role: .user, text: turn.request))
            messages.append(.init(role: .assistant, text: answer))
        }
        return messages
    }

    private static func summary(_ proposal: Proposal, saved: String?) -> String {
        let titles = proposal.entries.map { entry in
            entry.season.map { "\(entry.item.title) (season \($0))" } ?? entry.item.title
        }
        return [proposal.message,
                "Proposed \(titles.count) titles\(proposal.folder.map { " for folder \($0)" } ?? ""): \(titles.joined(separator: ", ")).",
                saved ?? "Not added yet."]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func run(_ id: UUID, _ request: String) {
        let history = history(before: id)
        running = Task {
            do {
                let outcome = try await Assistant.run(request, history: history) { [weak self] line in
                    self?.update(id, .working(line))
                }
                switch outcome {
                case .reply(let text): update(id, .replied(text))
                case .proposal(let proposal): update(id, .proposed(proposal))
                }
            } catch is CancellationError {
                update(id, .failed("Stopped."))
            } catch let error as URLError where error.code == .cancelled {
                update(id, .failed("Stopped."))
            } catch {
                RemoteLog.warning("Assistant", "Request failed", details: "\(error)")
                update(id, .failed(error.localizedDescription))
            }
            running = nil
        }
    }

    private func update(_ id: UUID, _ state: AssistantTurn.State) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[index].state = state
    }
}

/// The Assistant tab: ask for titles in plain words, check what it found, and add them to My List
/// (in a folder, if asked).
struct AssistantView: View {
    @State private var session = AssistantSession.shared
    @State private var draft = ""
    @State private var hasKey = Assistant.apiKey != nil
    @State private var keyDraft = ""
    @FocusState private var fieldFocused: Bool

    /// Short chips; tapping one puts its fuller request in the field to finish or send.
    private let examples: [(label: String, request: String)] = [
        ("Catch me up on the MCU", "Catch me up on the MCU before Avengers: Doomsday, in a folder called MCU. The last one I watched was "),
        ("Mission: Impossible in order", "Add every Mission: Impossible film in release order, in a folder called Mission Impossible."),
        ("Add Severance", "Add Severance to my list."),
    ]

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if !hasKey {
                            keySetup
                        } else if session.turns.isEmpty {
                            welcome
                        }
                        ForEach(session.turns) { turn in
                            TurnView(turn: turn, session: session)
                                .id(turn.id)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: session.turns.count) {
                    guard let last = session.turns.last else { return }
                    withAnimation { reader.scrollTo(last.id, anchor: .top) }
                }
            }
            .background(Color.plushBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("Plushie")
            .toolbar {
                if !session.turns.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Clear", systemImage: "trash") { session.clear() }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if hasKey { composer }
            }
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            // The key can be changed in Settings while this tab is open.
            .onAppear { hasKey = Assistant.apiKey != nil }
        }
    }

    /// Icon, a title, one line, and whatever goes under them, centred on the empty page.
    private func emptyPage<Content: View>(_ title: String, _ line: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 16) {
            Image(uiImage: TabIcon.assistant)
                .resizable()
                .frame(width: 44, height: 44)
                .foregroundStyle(.white)
            VStack(spacing: 6) {
                Text(title).font(.title2.bold())
                Text(line).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            content()
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
    }

    private var welcome: some View {
        emptyPage("Hi, I'm Plushie", "Tell me what to add to your list.") {
            VStack(spacing: 10) {
                ForEach(examples, id: \.label) { example in
                    Button(example.label) {
                        draft = example.request
                        fieldFocused = true
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }
        }
    }

    private var keySetup: some View {
        emptyPage("Set up Plushie", "Paste a free OpenRouter key.") {
            VStack(spacing: 12) {
                SecureField("sk-or-…", text: $keyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 16)
                    .frame(height: Self.composerHeight)
                    .glassEffect(.regular, in: .capsule)
                Button {
                    Assistant.setAPIKey(keyDraft)
                    keyDraft = ""
                    hasKey = Assistant.apiKey != nil
                } label: {
                    Text("Save").bold().frame(maxWidth: .infinity, minHeight: Self.composerHeight)
                }
                .foregroundStyle(.black)
                .background(.white, in: .capsule)
                .opacity(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty ? 0.4 : 1)
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Link("Get a key at openrouter.ai", destination: URL(string: "https://openrouter.ai/keys")!)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 320)
        }
    }

    /// Same height as the send button while it's one line, so the two sit as a pair.
    private static let composerHeight: CGFloat = 44

    private var composer: some View {
        let isEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask for titles, or just chat…", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($fieldFocused)
                .padding(.horizontal, 16)
                // Little padding of its own, so one line sits in the 44 pt minimum (centred)
                // instead of padding past it; longer text grows from there.
                .padding(.vertical, 6)
                .frame(minHeight: Self.composerHeight)
                .glassEffect(.regular, in: .rect(cornerRadius: Self.composerHeight / 2))
            if session.isWorking {
                Button("Stop", systemImage: "stop.fill") { session.stop() }
                    .labelStyle(.iconOnly)
                    .font(.body.bold())
                    .foregroundStyle(.black)
                    .frame(width: Self.composerHeight, height: Self.composerHeight)
                    .background(.white, in: .circle)
            } else {
                Button("Send", systemImage: "arrow.up") {
                    session.send(draft)
                    draft = ""
                    fieldFocused = false
                }
                .labelStyle(.iconOnly)
                .font(.title3.bold())
                // White when there's something to send; grey until then.
                .foregroundStyle(isEmpty ? Color(white: 0.55) : .black)
                .frame(width: Self.composerHeight, height: Self.composerHeight)
                .background(isEmpty ? Color(white: 0.25) : .white, in: .circle)
                .disabled(isEmpty)
                .animation(.easeOut(duration: 0.15), value: isEmpty)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

private struct TurnView: View {
    let turn: AssistantTurn
    let session: AssistantSession

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(turn.request)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .foregroundStyle(.black)
                .background(.white, in: .rect(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)

            switch turn.state {
            case .working(let status):
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(status)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .animation(.easeOut(duration: 0.2), value: status)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.secondary)
                    Button("Try Again", systemImage: "arrow.clockwise") { session.retry(turn.id) }
                        .buttonStyle(.glass)
                        .foregroundStyle(.white)
                        .tint(.white)
                        .disabled(session.isWorking)
                }
            case .replied(let text):
                Text(LocalizedStringKey(text))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            case .proposed(let proposal):
                ProposalView(proposal: proposal) { chosen, folder in
                    session.confirm(turn.id, chosen: chosen, folder: folder, into: MyList.shared)
                }
            case .added(let proposal, let count, let place):
                VStack(alignment: .leading, spacing: 8) {
                    if !proposal.message.isEmpty { Text(proposal.message) }
                    Label("Added \(count) \(count == 1 ? "title" : "titles") to \(place).", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
        }
    }
}

/// The titles found, ticked unless they're already watched or not out yet; each opens its details.
private struct ProposalView: View {
    let proposal: Proposal
    let confirm: (Set<String>, String) -> Void
    @Environment(MyList.self) private var myList
    @State private var chosen: Set<String>
    @State private var folder: String

    init(proposal: Proposal, confirm: @escaping (Set<String>, String) -> Void) {
        self.proposal = proposal
        self.confirm = confirm
        let watched = Set(MyList.shared.watched.map(\.id))
        _chosen = State(initialValue: Set(proposal.entries.filter { !$0.isUpcoming && !watched.contains($0.id) }.map(\.id)))
        _folder = State(initialValue: proposal.folder ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !proposal.message.isEmpty { Text(proposal.message) }

            HStack {
                Image(systemName: "folder.fill").foregroundStyle(.secondary)
                TextField("No folder", text: $folder)
                    .textInputAutocapitalization(.words)
            }
            .padding(12)
            .background(Color.plushCard, in: .rect(cornerRadius: 12))

            VStack(spacing: 0) {
                ForEach(Array(proposal.entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { Divider().padding(.leading, 66) }
                    row(entry)
                }
            }
            .background(Color.plushCard, in: .rect(cornerRadius: 14))

            if !proposal.missing.isEmpty {
                Text("Not found on TMDB: \(proposal.missing.joined(separator: ", "))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button {
                confirm(chosen, folder)
            } label: {
                Text(addLabel)
                    .bold()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(.black)
                    .background(.white, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .opacity(chosen.isEmpty ? 0.4 : 1)
            .disabled(chosen.isEmpty)
        }
    }

    private var addLabel: String {
        let count = chosen.count
        let place = folder.trimmingCharacters(in: .whitespaces)
        return "Add \(count) \(count == 1 ? "Title" : "Titles") to \(place.isEmpty ? "Library" : place)"
    }

    private func row(_ entry: Proposal.Entry) -> some View {
        let isChosen = chosen.contains(entry.id)
        return HStack(spacing: 12) {
            NavigationLink(value: entry.item) {
                HStack(spacing: 12) {
                    RemoteImage(url: entry.item.posterURL)
                        .frame(width: 42, height: 63)
                        .clipShape(.rect(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.item.title).font(.subheadline.bold()).lineLimit(2)
                        Text(details(entry)).font(.caption).foregroundStyle(.secondary)
                        if let note = note(entry) {
                            Text(note).font(.caption2.bold()).foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Button(isChosen ? "Leave out" : "Include", systemImage: isChosen ? "checkmark.circle.fill" : "circle") {
                if isChosen { chosen.remove(entry.id) } else { chosen.insert(entry.id) }
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(isChosen ? Color.white : Color.secondary)
            .sensoryFeedback(.selection, trigger: isChosen)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func details(_ entry: Proposal.Entry) -> String {
        var parts: [String] = []
        if let season = entry.season { parts.append("Season \(season)") }
        if let date = entry.date, date.count >= 4 { parts.append(String(date.prefix(4))) }
        parts.append(entry.item.mediaType.label)
        return parts.joined(separator: " · ")
    }

    private func note(_ entry: Proposal.Entry) -> String? {
        if myList.isWatched(entry.item) { return "Watched" }
        if myList.contains(entry.item) { return "Already on Library" }
        if entry.isUpcoming { return entry.date.map { "Not out yet (\($0))" } ?? "No release date yet" }
        return nil
    }
}

// MARK: - Saving

extension MyList {
    /// Saves the chosen titles, in the given order, and files them in `folder` when one is named:
    /// an existing folder with that name gets them on its end, otherwise a new one is made.
    /// Returns the folder they went into.
    @discardableResult
    func addFromAssistant(_ chosen: [MediaItem], folder: String?) -> UUID? {
        // Each save goes first on the Watchlist, so loose titles are saved last-first to keep the order.
        for item in chosen.reversed() where !contains(item) { toggle(item) }
        guard let folder = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty else { return nil }
        let ids = chosen.map(\.id)
        if let existing = folders.first(where: { $0.name.compare(folder, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) {
            for id in ids { move(id, into: existing.id) }
            return existing.id
        }
        return createFolder(named: folder, with: ids)
    }
}
