import SwiftUI
import UIKit

/// The actions on the Home Screen icon's long-press menu. Plush borrows Spotify's bundle ID, and
/// iOS keeps quick actions per bundle ID, so without these the menu showed the real Spotify's
/// ("Recently Played", "Search"), which did nothing here. Set afresh at every launch.
@MainActor
@Observable
final class QuickActions {
    static let shared = QuickActions()

    /// The tab an action asked for, until RootView switches to it.
    var requested: RootView.TabID?
    /// Clear Cache was picked; the app asks before doing it.
    var confirmingClear = false
    /// Bumped once the cache is cleared, so Home reloads what it's showing.
    var cacheCleared = 0
    private static let clearCacheType = "plush.clearCache"

    static func install() {
        UIApplication.shared.shortcutItems = [
            item(.search, "Search", symbol: "magnifyingglass"),
            item(.myList, "Library", symbol: "rectangle.stack"),
            item(.downloads, "Downloads", symbol: "arrow.down.circle"),
            UIApplicationShortcutItem(type: clearCacheType, localizedTitle: "Clear Cache", localizedSubtitle: nil,
                                      icon: UIApplicationShortcutIcon(systemImageName: "trash")),
        ]
    }

    private static func item(_ tab: RootView.TabID, _ title: String, symbol: String) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: "plush.\(tab)", localizedTitle: title, localizedSubtitle: nil,
                                  icon: UIApplicationShortcutIcon(systemImageName: symbol))
    }

    /// False for an action that isn't Plush's (one of Spotify's, from before these replaced them).
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        if item.type == Self.clearCacheType {
            confirmingClear = true
            return true
        }
        let tabs: [RootView.TabID] = [.search, .myList, .downloads]
        guard let tab = tabs.first(where: { item.type == "plush.\($0)" }) else { return false }
        requested = tab
        return true
    }

    /// Pictures, TMDB answers and saved Home rows. Downloads, My List, progress and settings stay.
    func clearCache() {
        Self.removeCaches()
        cacheCleared += 1
    }

    private static func removeCaches() {
        ImageLoader.session.configuration.urlCache?.removeAllCachedResponses()
        URLCache.shared.removeAllCachedResponses()
        ImageCache.removeAll()
        PersonCache.removeAll()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: caches.appending(path: "Feeds", directoryHint: .isDirectory))
        RemoteLog.info("cache", "Cleared from the Home Screen")
    }
}

/// Hands quick actions to `QuickActions`: one that launches the app arrives with the scene, one
/// tapped while it's running arrives on its own.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { _ = QuickActions.shared.handle(item) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickActions.shared.handle(shortcutItem))
    }
}
