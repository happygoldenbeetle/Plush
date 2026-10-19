import SwiftUI

@main
struct VelvetApp: App {
    @State private var updates = UpdateService()
    @State private var myList = MyList()
    @State private var homeFeeds = HomeFeeds()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Posters are reused across rows and pages; give AsyncImage a roomy cache.
        URLCache.shared = URLCache(memoryCapacity: 80 * 1024 * 1024, diskCapacity: 500 * 1024 * 1024)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(updates)
                .environment(myList)
                .environment(homeFeeds)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // Look for a new build whenever the app comes to the foreground.
                    guard phase == .active else { return }
                    Task { await updates.checkForUpdates() }
                }
        }
    }
}

struct RootView: View {
    enum TabID: Hashable { case home, newHot, myList, search }

    @Environment(UpdateService.self) private var updates
    @AppStorage(TabBarColor.storageKey) private var tabBarColor = ""
    @AppStorage(TabBarColor.showLabelsKey) private var showTabLabels = true
    @AppStorage(MemoryUsage.showMeterKey) private var showMemoryMeter = false
    /// Kept outside the TabView so the selected tab survives the rebuild below.
    @State private var selectedTab: TabID = .home
    /// Build the user already answered the alert for, so it doesn't pop up again on every check.
    @State private var dismissedBuild: Int?
    @State private var showSettings = false
    /// Bumped when the already-selected tab is tapped again (Home scrolls up, Search focuses its field).
    @State private var homeReselected = 0
    @State private var searchReselected = 0

    /// Selection binding that also notices taps on the tab that's already showing.
    private var tabSelection: Binding<TabID> {
        Binding(
            get: { selectedTab },
            set: { tab in
                if tab == selectedTab {
                    switch tab {
                    case .home: homeReselected += 1
                    case .search: searchReselected += 1
                    default: break
                    }
                }
                selectedTab = tab
            }
        )
    }

    private var availableBuild: Int? {
        if case .available(_, let build, _) = updates.status { build } else { nil }
    }

    var body: some View {
        TabView(selection: tabSelection) {
            Tab(value: .home) { HomeView(showSettings: $showSettings, reselected: homeReselected) } label: { tabLabel("Home", systemImage: "house.fill") }
            Tab(value: .newHot) { NewHotView() } label: { tabLabel("New & Hot", systemImage: "flame.fill") }
            Tab(value: .myList) { MyListView() } label: { tabLabel("My List", systemImage: "bookmark.fill") }
            // A regular tab (not role: .search) so the search field sits at the top of the page.
            Tab(value: .search) { SearchView(reselected: searchReselected) } label: { tabLabel("Search", systemImage: "magnifyingglass") }
        }
        // The system tab bar caches its items, so rebuild it when the label setting changes.
        .id(showTabLabels)
        .tint(TabBarColor.decode(tabBarColor) ?? .velvetRed)
        .tabBarMinimizeBehavior(.never)
        .overlay(alignment: .bottom) {
            // Debug readout (Settings → App), floating just above the tab bar on every tab.
            if showMemoryMeter {
                MemoryMeter().padding(.bottom, 92)
            }
        }
        .sensoryFeedback(.selection, trigger: selectedTab)
        .sheet(isPresented: $showSettings) { SettingsView() }
        .alert(
            "Update available",
            isPresented: Binding(
                get: { availableBuild != nil && availableBuild != dismissedBuild },
                set: { if !$0 { dismissedBuild = availableBuild } }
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
        .alert(
            updates.installError?.title ?? "",
            isPresented: Binding(
                get: { updates.installError != nil },
                set: { if !$0 { updates.installError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(updates.installError?.detail ?? "")
        }
    }

    /// Icon with its title underneath, or just the icon when labels are turned off in Settings.
    @ViewBuilder
    private func tabLabel(_ title: String, systemImage: String) -> some View {
        if showTabLabels {
            Label(title, systemImage: systemImage)
        } else {
            Image(systemName: systemImage)
                .accessibilityLabel(title)
        }
    }
}
