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

    var body: some View {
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
            Button { myList.toggle(item); changed() } label: { label() }
        }
    }

    /// Saving swaps this menu for a plain ✓ button. Done while the menu was still shrinking back
    /// into its button, both showed for a moment (+ and ✓ on top of each other), so it waits for that.
    private func afterMenuCloses(_ save: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation { save() }
            changed()
        }
    }
}
