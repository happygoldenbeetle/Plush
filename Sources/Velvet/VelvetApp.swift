import SwiftUI
import SwiftDraw

@main
struct VelvetApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var updates = UpdateService()
    @State private var myList = MyList.shared
    @State private var homeFeeds = HomeFeeds()
    @State private var mangaFeed = MangaFeed()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Only TMDB/OMDb answers use the shared cache now; pictures have their own disk cache
        // (`ImageLoader.session`), so this no longer needs to be big.
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 50 * 1024 * 1024)
        // Reattach background transfers on every launch, even before Downloads is opened.
        _ = DownloadManager.shared
        // Launches, playback, downloads and crash reports go to the laptop's logs.
        RemoteLog.shared.start()
        // Pictures cached by earlier builds sat in the shared cache: clear them out once.
        if !UserDefaults.standard.bool(forKey: "VelvetImageCacheMoved") {
            URLCache.shared.removeAllCachedResponses()
            UserDefaults.standard.set(true, forKey: "VelvetImageCacheMoved")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in ImageCache.removeAll() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(updates)
                .environment(myList)
                .environment(homeFeeds)
                .environment(mangaFeed)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // Send waiting logs before iOS suspends the app.
                    if phase == .background { Task { await RemoteLog.shared.flush() } }
                    // Look for a new build whenever the app comes to the foreground.
                    guard phase == .active else { return }
                    DownloadManager.shared.processQueue()
                    Task { await updates.checkForUpdates() }
                }
        }
    }
}

/// Keeps the app portrait while letting the player rotate on demand.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        DownloadManager.shared.handleBackgroundEvents(identifier: identifier, completion: completionHandler)
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        PlayerOrientation.mask
    }
}

struct RootView: View {
    enum TabID: Hashable { case home, manga, myList, downloads, search }

    @Environment(UpdateService.self) private var updates
    @AppStorage(TabBarColor.storageKey) private var tabBarColor = ""
    @AppStorage(TabBarColor.showLabelsKey) private var showTabLabels = true
    @AppStorage(MemoryUsage.showMeterKey) private var showMemoryMeter = false
    /// Kept outside the TabView so the selected tab survives the rebuild below.
    @State private var selectedTab: TabID = .home
    /// Build the user already answered the alert for, so it doesn't pop up again on every check.
    @State private var dismissedBuild: Int?
    @State private var showSettings = false
    @State private var reading = MangaReading.shared
    /// Bumped when the already-selected tab is tapped again (Home scrolls up, Search focuses its field).
    @State private var homeReselected = 0
    @State private var searchReselected = 0
    @State private var mangaReselected = 0

    /// Selection binding that also notices taps on the tab that's already showing.
    private var tabSelection: Binding<TabID> {
        Binding(
            get: { selectedTab },
            set: { tab in
                if tab == selectedTab {
                    switch tab {
                    case .home: homeReselected += 1
                    case .search: searchReselected += 1
                    case .manga: mangaReselected += 1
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
            Tab(value: .home) { HomeView(showSettings: $showSettings, reselected: homeReselected) } label: { tabLabel("Home", image: Image(uiImage: TabIcon.home)) }
            Tab(value: .manga) { MangaView(showSettings: $showSettings, reselected: mangaReselected) } label: { tabLabel("Manga", image: Image(uiImage: TabIcon.books)) }
            Tab(value: .myList) { MyListView() } label: { tabLabel("My List", image: Image(uiImage: TabIcon.myList)) }
            Tab(value: .downloads) { DownloadsView() } label: { tabLabel("Downloads", image: Image(uiImage: TabIcon.downloads)) }
                // How many are still on their way.
                .badge(DownloadManager.shared.records.filter(\.isActive).count)
            // A regular tab (not role: .search) so the search field sits at the top of the page.
            Tab(value: .search) { SearchView(reselected: searchReselected) } label: { tabLabel("Search", image: Image(uiImage: TabIcon.search)) }
        }
        // The system tab bar caches its items, so rebuild it when the label setting changes.
        .id(showTabLabels)
        .tint(TabBarColor.decode(tabBarColor) ?? .velvetRed)
        .tabBarMinimizeBehavior(.never)
        // Every Read, from any tab.
        .fullScreenCover(item: $reading.chapter) { MangaReaderView(chapter: $0) }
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
    private func tabLabel(_ title: String, image: Image) -> some View {
        if showTabLabels {
            Label { Text(title) } icon: { image }
        } else {
            image
                .accessibilityLabel(title)
        }
    }
}

/// Tab icons from Phosphor instead of SF Symbols (closer to Apple Music's), drawn from SVG once
/// and tinted by the tab bar like a symbol.
enum TabIcon {
    /// Phosphor's filled house (MIT licence), which the user preferred over SF's `house.fill`.
    static let home = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M224,120v96a8,8,0,0,1-8,8H160a8,8,0,0,1-8-8V164a4,4,0,0,0-4-4H108a4,4,0,0,0-4,4v52a8,8,0,0,1-8,8H40a8,8,0,0,1-8-8V120a16,16,0,0,1,4.69-11.31l80-80a16,16,0,0,1,22.62,0l80,80A16,16,0,0,1,224,120Z"/></svg>"#)

    /// Phosphor's filled books (MIT licence).
    static let books = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M231.65,194.55,198.46,36.75a16,16,0,0,0-19-12.39L132.65,34.42a16.08,16.08,0,0,0-12.3,19l33.19,157.8A16,16,0,0,0,169.16,224a16.25,16.25,0,0,0,3.38-.36l46.81-10.06A16.09,16.09,0,0,0,231.65,194.55ZM136,50.15c0-.06,0-.09,0-.09l46.8-10,3.33,15.87L139.33,66Zm10,47.38-3.35-15.9,46.82-10.06,3.34,15.9Zm70,100.41-46.8,10-3.33-15.87L212.67,182,216,197.85C216,197.91,216,197.94,216,197.94ZM104,32H56A16,16,0,0,0,40,48V208a16,16,0,0,0,16,16h48a16,16,0,0,0,16-16V48A16,16,0,0,0,104,32ZM56,48h48V64H56Zm48,160H56V192h48v16Z"/></svg>"#)

    /// Phosphor's bold arrow-down (MIT licence), the same stroke width as the search glass.
    static let downloads = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M208.49,152.49l-72,72a12,12,0,0,1-17,0l-72-72a12,12,0,0,1,17-17L116,187V40a12,12,0,0,1,24,0V187l51.51-51.52a12,12,0,0,1,17,17Z"/></svg>"#)

    /// Phosphor's bold magnifying-glass (MIT licence); the filled one has a solid lens.
    static let search = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M232.49,215.51,185,168a92.12,92.12,0,1,0-17,17l47.53,47.54a12,12,0,0,0,17-17ZM44,112a68,68,0,1,1,68,68A68.07,68.07,0,0,1,44,112Z"/></svg>"#)

    /// Phosphor's filled bookmark-simple (MIT licence).
    static let myList = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M184,32H72A16,16,0,0,0,56,48V224a8,8,0,0,0,12.24,6.78L128,193.43l59.77,37.35A8,8,0,0,0,200,224V48A16,16,0,0,0,184,32Z"/></svg>"#)

    /// 32 pt canvas; the glyph fills about 24 pt of it, matching the SF Symbols beside it.
    private static func make(_ svg: String) -> UIImage {
        guard let image = SVG(data: Data(svg.utf8))?.rasterize(size: CGSize(width: 32, height: 32)) else {
            return UIImage()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }
}
