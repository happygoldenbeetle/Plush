import SwiftUI

/// Saves the tab bar accent color picked in Settings as an "r,g,b,a" string for @AppStorage.
enum TabBarColor {
    static let storageKey = "HGTabBarColor"
    /// Whether tab titles show under the icons (Settings → Appearance).
    static let showLabelsKey = "HGShowTabLabels"

    static func encode(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { String(format: "%.4f", Double($0)) }.joined(separator: ",")
    }

    static func decode(_ string: String) -> Color? {
        let parts = string.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4 else { return nil }
        return Color(.sRGB, red: parts[0], green: parts[1], blue: parts[2], opacity: parts[3])
    }
}
