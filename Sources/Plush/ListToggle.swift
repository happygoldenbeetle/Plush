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
            return UIAction(title: "Remove from Watchlist", image: UIImage(systemName: "minus.circle")) { [weak self] _ in
                withAnimation { self?.toggle(item) }
                changed()
            }
        }
        let list = UIAction(title: folders.isEmpty ? "Add to Watchlist" : "Watchlist",
                            image: folders.isEmpty ? UIImage(systemName: "plus") : TabIcon.libraryMenu) { [weak self] _ in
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

    /// The folder menu and the plain toggle both stay in place, showing the same + or ✓, and only
    /// the one in use shows. Swapping one for the other drew a + and a ✓ on top of each other for
    /// a moment; this way both turn + into ✓ together, as the button always did.
    var body: some View {
        let asks = !myList.contains(item) && !myList.folders.isEmpty
        ZStack {
            Menu {
                Section("Add to") {
                    // The stack icon of the Library tab.
                    Button { afterMenuCloses { myList.add(item) } } label: {
                        SwiftUI.Label { Text("Watchlist") } icon: { Image(uiImage: TabIcon.libraryMenu).renderingMode(.template) }
                    }
                    ForEach(myList.folders) { folder in
                        Button(folder.name, systemImage: "folder") { afterMenuCloses { myList.add(item, to: folder.id) } }
                    }
                }
            } label: { label() }
            .menuStyle(.button)
            .tint(.white)
            .opacity(asks ? 1 : 0)
            .allowsHitTesting(asks)
            .accessibilityHidden(!asks)

            Button { myList.toggle(item); changed() } label: { label() }
                .opacity(asks ? 0 : 1)
                .allowsHitTesting(!asks)
                .accessibilityHidden(asks)
        }
    }

    /// Saved once the menu has shrunk back into its button, so the + turns into a ✓ in view.
    private func afterMenuCloses(_ save: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation { save() }
            changed()
        }
    }
}
