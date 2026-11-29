import SwiftUI
import UIKit

extension MyList {
    /// Saves a title (if it isn't saved yet) and, given a folder, files it there.
    func add(_ item: MediaItem, to folderID: UUID? = nil) {
        if !contains(item) { toggle(item) }
        if let folderID { move(item.id, into: folderID) }
    }

    /// The hold menu's save entry: Add to My List with no folders, otherwise an Add to submenu
    /// offering the List itself and each folder. A saved title offers Remove from My List.
    func menuElement(for item: MediaItem, changed: @escaping @MainActor () -> Void = {}) -> UIMenuElement {
        if contains(item) {
            return UIAction(title: "Remove from My List", image: UIImage(systemName: "minus.circle")) { [weak self] _ in
                withAnimation { self?.toggle(item) }
                changed()
            }
        }
        let list = UIAction(title: folders.isEmpty ? "Add to My List" : "List",
                            image: folders.isEmpty ? UIImage(systemName: "plus") : TabIcon.myListMenu) { [weak self] _ in
            withAnimation { self?.add(item) }
            changed()
        }
        guard !folders.isEmpty else { return list }
        let inFolders = folders.map { folder in
            UIAction(title: folder.name, image: UIImage(systemName: "folder")) { [weak self] _ in
                withAnimation { self?.add(item, to: folder.id) }
                changed()
            }
        }
        return UIMenu(title: "Add to", image: UIImage(systemName: "plus"), children: [list] + inFolders)
    }
}

/// The round add button on the details page, Home and New & Hot: a plain toggle, or, when saving a
/// title while folders exist, a menu asking where it goes (the List or a folder).
struct ListToggle<Label: View>: View {
    let item: MediaItem
    /// Called after the title is saved or removed (for the success buzz).
    var changed: () -> Void = {}
    @ViewBuilder let label: () -> Label
    @Environment(MyList.self) private var myList
    /// Counts saves, playing the add animation each time.
    @State private var added = 0

    var body: some View {
        toggle
            // A little bounce as the + turns into a ✓.
            .keyframeAnimator(initialValue: CGFloat(1), trigger: added) { content, scale in
                content.scaleEffect(scale)
            } keyframes: { _ in
                SpringKeyframe(0.82, duration: 0.1)
                SpringKeyframe(1.18, duration: 0.18)
                SpringKeyframe(1, duration: 0.3)
            }
            .overlay { AddBurst(trigger: added) }
    }

    @ViewBuilder
    private var toggle: some View {
        if !myList.contains(item) && !myList.folders.isEmpty {
            Menu {
                Section("Add to") {
                    // The bookmark of the My List tab.
                    Button { afterMenuCloses { myList.add(item) } } label: {
                        SwiftUI.Label { Text("List") } icon: { Image(uiImage: TabIcon.myListMenu).renderingMode(.template) }
                    }
                    ForEach(myList.folders) { folder in
                        Button(folder.name, systemImage: "folder") { afterMenuCloses { myList.add(item, to: folder.id) } }
                    }
                }
            } label: { label() }
            .menuStyle(.button)
            .tint(.white)
        } else {
            Button {
                let adding = !myList.contains(item)
                myList.toggle(item)
                if adding { added += 1 }
                changed()
            } label: { label() }
        }
    }

    /// Saving swaps this menu for a plain ✓ button. Animated, the two crossfaded (+ and ✓ on top
    /// of each other for a moment), so the swap is instant, once the menu has shrunk back into its
    /// button, and the add animation plays instead.
    private func afterMenuCloses(_ save: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { save() }
            added += 1
            changed()
        }
    }
}

/// Confetti dots bursting out from the button and fading, when a title is saved.
private struct AddBurst: View {
    let trigger: Int
    private static let colours: [Color] = [.white, .plushRed, .yellow, .cyan, .pink, .green]
    private static let count = 14

    var body: some View {
        Color.clear
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { _, progress in
                ZStack {
                    ForEach(0..<Self.count, id: \.self) { i in
                        // Evenly round the button, nudged so it doesn't look like a clock face.
                        let angle = (Double(i) + (i.isMultiple(of: 2) ? 0.15 : -0.1)) / Double(Self.count) * 2 * .pi
                        let reach = 24 + (i.isMultiple(of: 3) ? 30 : 22) * progress
                        Circle()
                            .fill(Self.colours[i % Self.colours.count])
                            .frame(width: i.isMultiple(of: 2) ? 6 : 4.5, height: i.isMultiple(of: 2) ? 6 : 4.5)
                            .scaleEffect(1 - 0.5 * progress)
                            .offset(x: cos(angle) * reach, y: sin(angle) * reach + 10 * progress * progress)
                            .opacity(progress < 1 ? 1 - Double(progress) * Double(progress) : 0)
                    }
                }
            } keyframes: { _ in
                LinearKeyframe(0, duration: 0.01)
                CubicKeyframe(1, duration: 0.7)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
