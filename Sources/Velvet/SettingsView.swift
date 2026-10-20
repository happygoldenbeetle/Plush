import SwiftUI

struct SettingsView: View {
    @Environment(UpdateService.self) private var updates
    @Environment(MyList.self) private var myList
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TabBarColor.storageKey) private var tabBarColor = ""
    @AppStorage(TabBarColor.showLabelsKey) private var showTabLabels = true
    @AppStorage(MemoryUsage.showMeterKey) private var showMemoryMeter = false
    @State private var serverText = ""
    @State private var serverTextInvalid = false
    @AppStorage(PlaybackBackend.storageKey) private var playbackServer = ""
    @State private var playbackServerText = ""
    @State private var playbackServerInvalid = false
    @FocusState private var serverFieldFocused: Bool

    private var pickedColor: Binding<Color> {
        Binding(
            get: { TabBarColor.decode(tabBarColor) ?? .velvetRed },
            set: { tabBarColor = TabBarColor.encode($0) }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") {
                    ColorPicker("Tab bar color", selection: pickedColor, supportsOpacity: false)
                    Toggle("Show tab labels", isOn: $showTabLabels)
                        .tint(pickedColor.wrappedValue)
                }

                Section("Library") {
                    LabeledContent("Titles in My List", value: "\(myList.items.count)")
                }

                Section {
                    TextField("http://192.168.1.6:3000", text: $playbackServerText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(savePlaybackServer)
                        .onChange(of: playbackServerText) { playbackServerInvalid = false }
                    Button("Save playback address", action: savePlaybackServer)
                    if !playbackServer.isEmpty {
                        Button("Use the same lappy as app updates") {
                            playbackServer = ""
                            playbackServerText = PlaybackBackend.serverURL?.absoluteString ?? ""
                        }
                    }
                } header: {
                    Text("Playback server")
                } footer: {
                    Text(playbackServerInvalid ? "Enter a valid server address." : "Keep the backend running on your lappy and connect both devices to the same WiFi.")
                        .foregroundStyle(playbackServerInvalid ? Color.red : Color.secondary)
                }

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
                    LabeledContent("Build", value: "\(updates.currentBuild)")
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        LabeledContent("Memory", value: MemoryUsage.summary)
                            .monospacedDigit()
                    }
                    Toggle("Show memory meter", isOn: $showMemoryMeter)
                        .tint(pickedColor.wrappedValue)
                    Button {
                        Task { await updates.checkForUpdates() }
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
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .onAppear(perform: syncServerText)
            .onAppear { playbackServerText = PlaybackBackend.serverURL?.absoluteString ?? "" }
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

    private func savePlaybackServer() {
        guard let url = PlaybackBackend.parseAddress(playbackServerText) else {
            playbackServerInvalid = true
            return
        }
        playbackServer = url.absoluteString
        playbackServerText = url.absoluteString
        serverFieldFocused = false
    }
}
