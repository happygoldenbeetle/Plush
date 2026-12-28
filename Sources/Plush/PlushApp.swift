import SwiftUI
import SwiftDraw

@main
struct PlushApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var updates: UpdateService
    @State private var myList: MyList
    @State private var homeFeeds: HomeFeeds
    /// The opening animation, once per launch.
    @State private var showSplash = true
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Saved settings and lists under the app's old name move over first, before anything
        // reads them.
        RenamedApp.migrate()
        _updates = State(initialValue: UpdateService())
        _myList = State(initialValue: MyList.shared)
        _homeFeeds = State(initialValue: HomeFeeds())
        // Only TMDB/OMDb answers use the shared cache now; pictures have their own disk cache
        // (`ImageLoader.session`), so this no longer needs to be big.
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 50 * 1024 * 1024)
        // Reattach background transfers on every launch, even before Downloads is opened.
        _ = DownloadManager.shared
        // Downloaded titles' covers and stills, into memory before Downloads is opened.
        Task { await DownloadArt.preload() }
        // Launches, playback, downloads and crash reports go to the laptop's logs.
        RemoteLog.shared.start()
        // Pictures cached by earlier builds sat in the shared cache: clear them out once.
        if !UserDefaults.standard.bool(forKey: "PlushImageCacheMoved") {
            URLCache.shared.removeAllCachedResponses()
            UserDefaults.standard.set(true, forKey: "PlushImageCacheMoved")
        }
        // iOS keeps a snapshot of the launch screen and goes on showing an old one after an
        // update. Bump this when the launch screen changes so the next launch draws it fresh.
        let launchScreenVersion = 3
        if UserDefaults.standard.integer(forKey: "PlushLaunchScreen") < launchScreenVersion {
            try? FileManager.default.removeItem(at: .libraryDirectory.appending(path: "SplashBoard"))
            UserDefaults.standard.set(launchScreenVersion, forKey: "PlushLaunchScreen")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in ImageCache.removeAll() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // Not drawn under the open player, so a rotation has nothing behind it to turn.
                .opacity(PlayerPresence.shared.open ? 0 : 1)
                .environment(updates)
                .environment(myList)
                .environment(homeFeeds)
                .preferredColorScheme(.dark)
                .overlay {
                    if showSplash { LaunchSplash { showSplash = false }.ignoresSafeArea() }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // Send waiting logs before iOS suspends the app.
                    if phase == .background { Task { await RemoteLog.shared.flush() } }
                    // Pick up another phone's changes on opening and listen for more while open;
                    // send this one's on leaving.
                    if phase == .active {
                        Task { await AccountSync.shared.sync() }
                        AccountSync.shared.listen()
                    } else if phase == .background {
                        AccountSync.shared.stopListening()
                        Task { await AccountSync.shared.sync() }
                    }
                    // Look for a new build whenever the app comes to the foreground, unless that's
                    // turned off in Settings (then only Check for Updates looks).
                    guard phase == .active else { return }
                    Task { await NetMirrorStreamProvider.shared.prepareSession() }
                    DownloadManager.shared.processQueue()
                    if UpdateService.checksAutomatically { Task { await updates.checkForUpdates() } }
                }
                .alert("Clear Cache?", isPresented: Binding(
                    get: { QuickActions.shared.confirmingClear },
                    set: { QuickActions.shared.confirmingClear = $0 }
                )) {
                    Button("Clear", role: .destructive) { QuickActions.shared.clearCache() }
                    Button("Cancel", role: .cancel) {}
                }
                // Clear Cache from the Home Screen icon: Home loads afresh.
                .onChange(of: QuickActions.shared.cacheCleared) {
                    for category in Category.allCases where !homeFeeds.feed(for: category).rows.isEmpty {
                        Task { await homeFeeds.feed(for: category).load() }
                    }
                }
        }
    }
}

/// Keeps the app portrait while letting the player rotate on demand.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        QuickActions.install()
        // Also what keeps SiriWatchlist.swift in the app: nothing else refers to it.
        SiriPhrases.updateAppShortcutParameters()
        return true
    }
    /// The scene delegate only hears the Home Screen's quick actions; SwiftUI still runs the window.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        DownloadManager.shared.handleBackgroundEvents(identifier: identifier, completion: completionHandler)
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        PlayerOrientation.mask
    }
}

struct RootView: View {
    enum TabID: Hashable { case home, assistant, myList, downloads, search }

    @Environment(UpdateService.self) private var updates
    @AppStorage(TabBarColor.storageKey) private var tabBarColor = ""
    @AppStorage(TabBarColor.showLabelsKey) private var showTabLabels = true
    /// Kept outside the TabView so the selected tab survives the rebuild below.
    @State private var selectedTab: TabID = .home
    /// Build the user already answered the alert for, so it doesn't pop up again on every check.
    @State private var showSettings = false
    /// The player remains above the TabView while Continue Watching and Home relayout.
    @State private var cardPlayback: PlaybackRequest?
    /// Bumped when the already-selected tab is tapped again (Home scrolls up, Search focuses its field).
    @State private var homeReselected = 0
    @State private var searchReselected = 0
    @State private var quickActions = QuickActions.shared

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
            Tab(value: .home) { HomeView(showSettings: $showSettings, reselected: homeReselected, cardPlayback: $cardPlayback) } label: { tabLabel("Home", image: Image(uiImage: TabIcon.home)) }
            Tab(value: .assistant) { AssistantView() } label: { tabLabel("Plushie", image: Image(uiImage: TabIcon.assistant)) }
            Tab(value: .myList) { MyListView() } label: { tabLabel("Library", image: Image(uiImage: TabIcon.library)) }
            Tab(value: .downloads) { DownloadsView() } label: { tabLabel("Downloads", image: Image(uiImage: TabIcon.downloads)) }
                // How many are still on their way.
                .badge(DownloadManager.shared.records.filter(\.isActive).count)
            // A regular tab (not role: .search) so the search field sits at the top of the page.
            Tab(value: .search) { SearchView(reselected: searchReselected) } label: { tabLabel("Search", image: Image(uiImage: TabIcon.search)) }
        }
        // The system tab bar caches its items, so rebuild it when the label setting changes.
        .id(showTabLabels)
        .tint(TabBarColor.decode(tabBarColor) ?? .plushRed)
        .tabBarMinimizeBehavior(.never)
        // A Home Screen quick action: its tab, with Search's field focused as a second tap does.
        .onChange(of: quickActions.requested, initial: true) {
            guard let tab = quickActions.requested else { return }
            quickActions.requested = nil
            selectedTab = tab
            if tab == .search { searchReselected += 1 }
        }
        .sensoryFeedback(.selection, trigger: selectedTab)
        .sheet(isPresented: $showSettings) { SettingsView() }
        .fullScreenCover(item: $cardPlayback) { PlaybackScreen(request: $0) }
        .alert(
            "Update available",
            isPresented: Binding(
                // Not while Settings is open: it asks itself, and this one, shown from behind the
                // sheet, would close Settings.
                get: { !showSettings && availableBuild != nil && availableBuild != updates.dismissedBuild },
                set: { if !$0 { updates.dismissedBuild = availableBuild } }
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


    /// Phosphor's filled sparkle (MIT licence), for the list assistant.
    static let assistant = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M208,144a15.78,15.78,0,0,1-10.42,14.94L146,178l-19,51.62a15.92,15.92,0,0,1-29.88,0L78,178l-51.62-19a15.92,15.92,0,0,1,0-29.88L78,110l19-51.62a15.92,15.92,0,0,1,29.88,0L146,110l51.62,19A15.78,15.78,0,0,1,208,144ZM152,48h16V64a8,8,0,0,0,16,0V48h16a8,8,0,0,0,0-16H184V16a8,8,0,0,0-16,0V32H152a8,8,0,0,0,0,16Zm88,32h-8V72a8,8,0,0,0-16,0v8h-8a8,8,0,0,0,0,16h8v8a8,8,0,0,0,16,0V96h8a8,8,0,0,0,0-16Z"/></svg>"#)

    /// Phosphor's bold arrow-down (MIT licence), the same stroke width as the search glass.
    static let downloads = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M208.49,152.49l-72,72a12,12,0,0,1-17,0l-72-72a12,12,0,0,1,17-17L116,187V40a12,12,0,0,1,24,0V187l51.51-51.52a12,12,0,0,1,17,17Z"/></svg>"#)

    /// Phosphor's bold magnifying-glass (MIT licence); the filled one has a solid lens.
    static let search = make(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><path fill="black" d="M232.49,215.51,185,168a92.12,92.12,0,1,0-17,17l47.53,47.54a12,12,0,0,0,17-17ZM44,112a68,68,0,1,1,68,68A68.07,68.07,0,0,1,44,112Z"/></svg>"#)

    /// The Library tab: SF's stacked rectangles, drawn on the same canvas as the icons beside it.
    static let library = symbol("rectangle.stack.fill")
    /// The same, outlined, for the "Add to" menu's Library item.
    static let libraryMenu = UIImage(systemName: "rectangle.stack") ?? UIImage()

    /// An SF Symbol on the 32 pt canvas. The stack's thin rectangles read smaller than the solid
    /// Phosphor glyphs beside it at the same width, so it spans 30.5 pt of the canvas: SF pads the glyph, so it lands at the Downloads arrow's 25 pt height.
    private static func symbol(_ name: String, span: CGFloat = 30.5) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: 64, weight: .semibold)
        guard let glyph = UIImage(systemName: name, withConfiguration: configuration) else { return UIImage() }
        let side: CGFloat = 32
        let scale = span / max(glyph.size.width, glyph.size.height)
        let width = glyph.size.width * scale, height = glyph.size.height * scale
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            glyph.withTintColor(.black, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// 32 pt canvas; the glyph fills about 24 pt of it, matching the SF Symbols beside it.
    private static func make(_ svg: String, size: CGFloat = 32) -> UIImage {
        guard let image = SVG(data: Data(svg.utf8))?.rasterize(size: CGSize(width: size, height: size)) else {
            return UIImage()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }
}
