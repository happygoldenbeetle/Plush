import SwiftUI
import AVFoundation
import Speech

struct SearchView: View {
    /// Bumped when the Search tab is tapped while already on Search.
    let reselected: Int
    @State private var path = NavigationPath()
    @FocusState private var searchFieldFocused: Bool
    @State private var query = ""
    @State private var results: [MediaItem] = []
    @State private var topSearches: [MediaItem] = []
    /// The query the current results (or error) are for. Until it matches what's typed, the
    /// search is still on its way, so the skeleton shows rather than "No results".
    @State private var searchedQuery: String?
    @State private var error: String?
    @State private var recents = RecentSearches.shared
    @State private var dictation = Dictation()

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if trimmedQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 28) {
                        if !recents.items.isEmpty { recentList }
                        topSearchList
                    }
                } else if searchedQuery != trimmedQuery && results.isEmpty {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(0..<9, id: \.self) { _ in
                            Color.clear
                                .aspectRatio(2 / 3, contentMode: .fit)
                                .overlay { SkeletonBlock(radius: 8) }
                        }
                    }
                    .padding(.horizontal)
                    .accessibilityElement()
                    .accessibilityLabel("Searching")
                } else if let error, searchedQuery == trimmedQuery {
                    ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark", description: Text(error))
                        .padding(.top, 80)
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .padding(.top, 80)
                } else {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(results) { item in
                            Button { open(item, remember: true) } label: { GridPoster(item: item) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .safeAreaInset(edge: .top, spacing: 12) { searchBar }
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("Search")
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            .task(id: query) { await search() }
            .task { await loadTopSearches() }
            .onChange(of: dictation.transcript) { _, text in
                if dictation.isListening, !text.isEmpty { query = text }
            }
        }
        // Tapping Search again jumps into the search field with the keyboard up, backing out of a
        // details page first if one is open.
        .onChange(of: reselected) {
            guard path.isEmpty else {
                path = NavigationPath()
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    searchFieldFocused = true
                }
                return
            }
            searchFieldFocused = true
        }
    }

    // MARK: - Search bar

    /// Pinned under the title, like Apple Music's: a rounded field with the microphone at its end.
    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Movies, shows, anime…", text: $query)
                    .focused($searchFieldFocused)
                    .submitLabel(.search)
                    .onSubmit { searchFieldFocused = false }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .foregroundStyle(.white)
                if !query.isEmpty, !dictation.isListening {
                    Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                } else {
                    Button(dictation.isListening ? "Stop Listening" : "Search by Voice",
                           systemImage: dictation.isListening ? "mic.fill" : "mic") {
                        if dictation.isListening {
                            dictation.stop()
                        } else {
                            searchFieldFocused = false
                            dictation.start()
                        }
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(dictation.isListening ? Color.velvetRed : .secondary)
                    .symbolEffect(.pulse, isActive: dictation.isListening)
                    .sensoryFeedback(.impact(flexibility: .soft), trigger: dictation.isListening)
                }
            }
            .font(.body)
            .padding(.horizontal, 14)
            .frame(height: 46)
            .glassEffect(.regular, in: .capsule)
            .contentShape(.capsule)
            .onTapGesture { searchFieldFocused = true }

            if searchFieldFocused || !query.isEmpty {
                Button("Cancel", systemImage: "xmark") {
                    dictation.stop()
                    query = ""
                    searchFieldFocused = false
                }
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .glassEffect(.regular.interactive(), in: .circle)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal)
        .animation(.smooth(duration: 0.25), value: searchFieldFocused || !query.isEmpty)
        .alert("Voice search is off", isPresented: $dictation.denied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Allow Velvet to use the microphone and speech recognition in Settings to search by voice.")
        }
    }

    // MARK: - Lists

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Recent Searches")
                Spacer()
                Button("Clear") {
                    withAnimation(.smooth) { recents.clear() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.velvetRed)
                .padding(.horizontal)
            }
            LazyVStack(spacing: 6) {
                ForEach(recents.items) { item in
                    titleRow(item, remember: true)
                        .contextMenu {
                            Button("Remove", systemImage: "xmark", role: .destructive) {
                                withAnimation(.smooth) { recents.remove(item) }
                            }
                        }
                }
            }
        }
    }

    private var topSearchList: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Top Searches")
            LazyVStack(spacing: 6) {
                if topSearches.isEmpty {
                    ForEach(0..<8, id: \.self) { _ in
                        HStack(spacing: 12) {
                            SkeletonBlock(width: 130, height: 73)
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonBlock(width: 140, height: 14, radius: 7)
                                SkeletonBlock(width: 90, height: 10, radius: 5)
                            }
                            Spacer()
                        }
                        .padding(.horizontal)
                    }
                }
                ForEach(topSearches) { item in
                    titleRow(item, remember: false)
                }
            }
        }
    }

    private func titleRow(_ item: MediaItem, remember: Bool) -> some View {
        Button { open(item, remember: remember) } label: {
            HStack(spacing: 12) {
                RemoteImage(url: TMDB.image(item.backdropPath, size: "w300"), fallbackText: item.title)
                    .frame(width: 130, height: 73)
                    .clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    MetadataLine(parts: [item.year, item.mediaType.label].compactMap { $0 }, rating: IMDb.shared.rating(for: item))
                        .font(.caption)
                        .loadsIMDbRating(for: item)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// Opens a title; ones picked from search results (or the recents) go to the top of the recents.
    private func open(_ item: MediaItem, remember: Bool) {
        searchFieldFocused = false
        if remember { recents.add(item) }
        path.append(item)
    }

    // MARK: - Loading

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            results = []
            error = nil
            searchedQuery = nil
            return
        }
        // Debounce: .task(id:) cancels this when the query changes again.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        do {
            let found = try await TMDB.search(text)
            guard !Task.isCancelled else { return }
            results = found.filter { $0.posterPath != nil }
            error = nil
            searchedQuery = text
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            searchedQuery = text
        }
    }

    private func loadTopSearches() async {
        guard topSearches.isEmpty else { return }
        topSearches = (try? await TMDB.list("/trending/all/day")) ?? []
    }
}

/// Titles opened from search, newest first, kept between launches.
@MainActor @Observable
final class RecentSearches {
    static let shared = RecentSearches()
    private static let key = "VelvetRecentSearches"
    private static let limit = 10

    private(set) var items: [MediaItem]

    private init() {
        items = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([MediaItem].self, from: $0) } ?? []
    }

    func add(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }

    func remove(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func clear() {
        items = []
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }
}

/// Speech to text for the search field's microphone. Listens until the speaker pauses for a
/// moment (or the microphone is tapped again), filling the field as the words come in.
@MainActor @Observable
final class Dictation {
    private(set) var isListening = false
    private(set) var transcript = ""
    /// Set when the microphone or speech recognition isn't allowed; shows an alert.
    var denied = false

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var silenceTimer: Task<Void, Never>?

    func start() {
        guard !isListening else { return }
        Task {
            guard await Self.authorized() else {
                denied = true
                return
            }
            begin()
        }
    }

    // The callbacks below run on audio and speech threads, so they're made outside the main actor
    // (closures written in a main-actor class are checked to run on the main thread, and crash).
    nonisolated private static func authorized() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request

        let input = engine.inputNode
        Self.feed(input, into: request)
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            return
        }

        transcript = ""
        isListening = true
        armSilenceTimer(seconds: 5)
        task = Self.recognize(request, with: recognizer) { [weak self] text, done in
            guard let self, self.isListening else { return }
            if let text, !text.isEmpty {
                self.transcript = text
                self.armSilenceTimer(seconds: 1.5)
            }
            if done { self.stop() }
        }
    }

    nonisolated private static func feed(_ input: AVAudioInputNode, into request: SFSpeechAudioBufferRecognitionRequest) {
        nonisolated(unsafe) let request = request
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            request.append(buffer)
        }
    }

    nonisolated private static func recognize(
        _ request: SFSpeechAudioBufferRecognitionRequest,
        with recognizer: SFSpeechRecognizer,
        update: @escaping @MainActor @Sendable (String?, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let done = error != nil || (result?.isFinal ?? false)
            Task { @MainActor in update(text, done) }
        }
    }

    /// Stops once nothing new has been heard for a moment.
    private func armSilenceTimer(seconds: Double) {
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        silenceTimer?.cancel()
        silenceTimer = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
