import SwiftUI

struct SettingsView: View {
    @Environment(UpdateService.self) private var updates
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TabBarColor.storageKey) private var tabBarColor = ""
    @State private var storage: DeviceStorage?
    @State private var showingNetMirrorVerification = false
    @AppStorage(DownloadSettings.qualityKey) private var downloadQuality = DownloadQuality.p720.rawValue
    @AppStorage(DownloadSettings.cellularKey) private var downloadOnCellular = false
    @AppStorage(PlayerSource.showKey) private var showVideoSource = false
    @AppStorage(UpdateService.autoCheckKey) private var checkAutomatically = true
    /// Check for Updates was tapped here, so a new build is offered here (the app's own popup
    /// can't show over this sheet).
    @State private var checkedHere = false
    @State private var serverText = ""
    @State private var serverTextInvalid = false
    @FocusState private var serverFieldFocused: Bool

    private var pickedColor: Binding<Color> {
        Binding(
            get: { TabBarColor.decode(tabBarColor) ?? .plushRed },
            set: { tabBarColor = TabBarColor.encode($0) }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                AccountSection()

                AssistantSettingsSection(tint: pickedColor.wrappedValue)

                Section("Player") {
                    Toggle("Show Video Source", isOn: $showVideoSource)
                        .tint(pickedColor.wrappedValue)
                }

                Section {
                    Button("Verify NetMirror Session") { showingNetMirrorVerification = true }
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        if let expiry = NetMirrorVerification.shared.readyUntil, expiry > .now {
                            LabeledContent("Saved Until") { Text(expiry, style: .time) }
                        } else {
                            Text("No saved browser session").foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("NetMirror") } footer: {
                    Text("Open verification here when needed. A confirmed session is reused for playback until it expires or is rejected.")
                }

                Section("Downloads") {
                    Picker("Quality", selection: $downloadQuality) {
                        ForEach(DownloadQuality.allCases.reversed(), id: \.rawValue) { quality in
                            // Verbatim: a plain number, not "1,080".
                            Text(verbatim: "\(quality.rawValue)p").tag(quality.rawValue)
                        }
                    }
                    Toggle("Use Cellular Data", isOn: $downloadOnCellular)
                        .tint(pickedColor.wrappedValue)
                    if let storage {
                        StorageBar(storage: storage)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .task { storage = await DeviceStorage.read() }

                Section {
                    HStack {
                        TextField("192.168.1.6:8080", text: $serverText)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($serverFieldFocused)
                            .onSubmit(saveServer)
                            .onChange(of: serverText) { serverTextInvalid = false }
                        if serverFieldFocused {
                            Button("Save", action: saveServer)
                                .bold()
                        }
                    }
                    if updates.isUsingCustomServer, let defaultURL = updates.defaultServerURL {
                        Button("Use build default (\(UpdateService.displayAddress(defaultURL)))") {
                            Task {
                                await updates.setServer(nil)
                                syncServerText()
                            }
                        }
                    }
                } header: {
                    Text("Update server")
                } footer: {
                    if serverTextInvalid {
                        Text("That isn't a valid address. Use your laptop's IP, e.g. 192.168.1.6 or 192.168.1.6:8080.")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    LabeledContent("Version", value: updates.currentVersion)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        LabeledContent("Memory", value: MemoryUsage.summary)
                            .monospacedDigit()
                    }
                    Toggle("Check Automatically", isOn: $checkAutomatically)
                        .tint(pickedColor.wrappedValue)
                    Button {
                        checkedHere = true
                        Task { await updates.checkForUpdates(manual: true) }
                    } label: {
                        HStack {
                            Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if updates.status == .checking { ProgressView() }
                        }
                    }
                    .disabled(updates.status == .checking)

                    if case .available(let version, let build, _) = updates.status {
                        Button {
                            Task { await updates.installUpdate(build: build) }
                        } label: {
                            Label("Install \(version) with SideStore", systemImage: "arrow.down.app.fill")
                        }
                    }
                } header: {
                    Text("App")
                } footer: {
                    statusText
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.plushBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .onAppear(perform: syncServerText)
            .sheet(isPresented: $showingNetMirrorVerification) { NetMirrorVerificationView() }
            .alert(
                "Update available",
                isPresented: Binding(
                    get: { checkedHere && availableBuild != nil && availableBuild != updates.dismissedBuild },
                    set: { if !$0 { updates.dismissedBuild = availableBuild; checkedHere = false } }
                ),
                presenting: updates.status
            ) { status in
                if case .available(_, let build, _) = status {
                    Button("Install with SideStore") { Task { await updates.installUpdate(build: build) } }
                }
                Button("Later", role: .cancel) {}
            } message: { status in
                if case .available(let version, let build, let notes) = status {
                    Text("Version \(version) (build \(build)) is ready on your computer.\(notes.map { "\n\n\($0)" } ?? "")")
                }
            }
        }
    }

    @ViewBuilder
    private var statusText: some View {
        switch updates.status {
        case .idle, .checking: EmptyView()
        case .upToDate: Text("You're on the latest build.")
        case .available(let version, let build, _): Text("Version \(version) (build \(build)) is available.")
        case .failed(let error):
            VStack(alignment: .leading, spacing: 2) {
                Text(error.title).bold()
                Text(error.detail)
            }
            .foregroundStyle(.red)
        }
    }

    private var availableBuild: Int? {
        if case .available(_, let build, _) = updates.status { build } else { nil }
    }

    private func syncServerText() {
        serverText = updates.serverURL.map(UpdateService.displayAddress) ?? ""
    }

    private func saveServer() {
        guard UpdateService.parseAddress(serverText) != nil else {
            serverTextInvalid = true
            return
        }
        serverFieldFocused = false
        Task {
            await updates.setServer(serverText)
            syncServerText()
        }
    }

}

/// The assistant's OpenRouter key (kept in the Keychain) and model.
private struct AssistantSettingsSection: View {
    let tint: Color
    @AppStorage(Assistant.modelKey) private var model = ""
    @State private var hasKey = Assistant.apiKey != nil
    @State private var keyDraft = ""

    var body: some View {
        Section {
            if hasKey {
                LabeledContent("OpenRouter Key", value: "Saved")
                Button("Remove Key", role: .destructive) {
                    Assistant.setAPIKey(nil)
                    hasKey = false
                }
            } else {
                HStack {
                    SecureField("OpenRouter key (sk-or-…)", text: $keyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save") {
                        Assistant.setAPIKey(keyDraft)
                        keyDraft = ""
                        hasKey = Assistant.apiKey != nil
                    }
                    .bold()
                    .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            TextField(Assistant.defaultModel, text: $model)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .tint(tint)
        } header: {
            Text("Assistant")
        } footer: {
            Text("Get a key at openrouter.ai/keys. The model is an OpenRouter model id; \(Assistant.defaultModel) uses whichever free model is available. Free models have a daily limit and can be slow.")
        }
    }
}
