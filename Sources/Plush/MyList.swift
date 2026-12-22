import Foundation
import Observation

/// A named group of saved titles on the Watchlist, like a Home Screen folder.
struct ListFolder: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    /// Saved titles' ids (`MediaItem.id`), in the folder's own order.
    var itemIDs: [String] = []
}

/// One spot on the Watchlist grid: a saved title or a folder.
enum ListSlot: Codable, Hashable, Identifiable, Sendable {
    case title(String)
    case folder(UUID)

    var id: String {
        switch self {
        case .title(let id): "title-" + id
        case .folder(let id): "folder-" + id.uuidString
        }
    }
}

/// The user's saved titles ("My List") and the ones they've watched, persisted on the phone.
/// Marking a title watched moves it out of the saved list, so each title is in one place.
@MainActor
@Observable
final class MyList {
    static let shared = MyList()
    private(set) var items: [MediaItem] = []
    private(set) var watched: [MediaItem] = []
    /// The Watchlist's folders, each holding saved titles.
    private(set) var folders: [ListFolder] = []
    /// The Watchlist as arranged by hand: titles outside folders, and the folders. New titles go first.
    private(set) var layout: [ListSlot] = []
    private static let key = "PlushMyList"
    private static let watchedKey = "PlushWatched"
    private static let foldersKey = "PlushListFolders"
    private static let layoutKey = "PlushListLayout"

    init() {
        items = Self.read(Self.key)
        watched = Self.read(Self.watchedKey)
        folders = Self.decode([ListFolder].self, Self.foldersKey) ?? []
        layout = Self.decode([ListSlot].self, Self.layoutKey) ?? []
        tidy()
    }


    func isWatched(_ item: MediaItem) -> Bool {
        watched.contains { $0.id == item.id }
    }

    /// Puts a title on Watched (and off the saved list) if it isn't there yet.
    func markWatched(_ item: MediaItem) {
        if !isWatched(item) { toggleWatched(item) }
    }

    /// Watched moves the title from the saved list to Watched; unwatched just takes it off Watched.
    func toggleWatched(_ item: MediaItem) {
        if let index = watched.firstIndex(where: { $0.id == item.id }) {
            watched.remove(at: index)
        } else {
            watched.insert(item, at: 0)
            items.removeAll { $0.id == item.id }
            save()
        }
        Self.write(watched, Self.watchedKey)
        arrange()
    }

    private static func read(_ key: String) -> [MediaItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode([MediaItem].self, from: data) else { return [] }
        return saved
    }

    private static func write(_ list: [MediaItem], _ key: String) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
        AccountSync.shared.noteChange()
    }

    func contains(_ item: MediaItem) -> Bool {
        items.contains { $0.id == item.id }
    }

    func toggle(_ item: MediaItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items.remove(at: index)
        } else {
            items.insert(item, at: 0)
            // Saving a watched title again (to rewatch) takes it off Watched.
            if isWatched(item) { toggleWatched(item) }
        }
        save()
        arrange()
    }

    /// Saves a title (if it isn't saved yet) and, given a folder, files it there.
    func add(_ item: MediaItem, to folderID: UUID? = nil) {
        if !contains(item) { toggle(item) }
        if let folderID { move(item.id, into: folderID) }
    }

    private func save() {
        Self.write(items, Self.key)
    }

    // MARK: Arranging the Watchlist

    func item(withID id: String) -> MediaItem? { items.first { $0.id == id } }

    func folder(_ id: UUID) -> ListFolder? { folders.first { $0.id == id } }

    func items(in folder: ListFolder) -> [MediaItem] { folder.itemIDs.compactMap(item(withID:)) }

    /// A new folder where the first chosen title was (else first), holding the chosen titles.
    @discardableResult
    func createFolder(named name: String, with ids: [String]) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = ListFolder(name: trimmed.isEmpty ? "New Folder" : trimmed)
        let spot = ids.lazy.compactMap { self.layout.firstIndex(of: .title($0)) }.first ?? 0
        folders.append(folder)
        layout.insert(.folder(folder.id), at: min(spot, layout.count))
        for id in ids { place(id, in: folder.id) }
        arrange()
        return folder.id
    }

    func rename(_ folderID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[i].name = trimmed
        arrange()
    }

    /// The folder goes; its titles stay on the Watchlist where it was.
    func deleteFolder(_ folderID: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let ids = folders[i].itemIDs
        folders.remove(at: i)
        let spot = layout.firstIndex(of: .folder(folderID)) ?? 0
        layout.removeAll { $0 == .folder(folderID) }
        layout.insert(contentsOf: ids.map(ListSlot.title), at: min(spot, layout.count))
        arrange()
    }

    func move(_ id: String, into folderID: UUID) {
        place(id, in: folderID)
        arrange()
    }

    /// Back onto the Watchlist, just after its folder.
    func takeOut(_ id: String, of folderID: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[i].itemIDs.removeAll { $0 == id }
        let spot = layout.firstIndex(of: .folder(folderID)).map { $0 + 1 } ?? 0
        layout.insert(.title(id), at: min(spot, layout.count))
        arrange()
    }

    /// Drag to rearrange: the dragged tiles take `target`'s place (or go to the end, for nil).
    func moveSlots(_ slots: [ListSlot], over target: ListSlot?) {
        let moved = Self.rearranged(layout, moving: slots, over: target)
        guard moved != layout else { return }
        layout = moved
        storeArrangement()
    }

    func moveInFolder(_ folderID: UUID, _ ids: [String], over target: String?) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let moved = Self.rearranged(folders[i].itemIDs, moving: ids, over: target)
        guard moved != folders[i].itemIDs else { return }
        folders[i].itemIDs = moved
        storeArrangement()
    }

    /// The dragged entries, together in the order they were picked up, take `target`'s place, as on
    /// the Home Screen: just after it when they came from before it (the others shift back), just
    /// before it when they came from after (the others shift on). With no target they go last.
    static func rearranged<T: Equatable>(_ list: [T], moving: [T], over target: T?) -> [T] {
        let group = moving.filter(list.contains)
        guard let first = group.first else { return list }
        var others = list.filter { !group.contains($0) }
        guard let target, let spot = others.firstIndex(of: target),
              let from = list.firstIndex(of: first), let to = list.firstIndex(of: target) else { return others + group }
        others.insert(contentsOf: group, at: from < to ? spot + 1 : spot)
        return others
    }

    /// Out of wherever it was and onto the end of the folder.
    private func place(_ id: String, in folderID: UUID) {
        for i in folders.indices { folders[i].itemIDs.removeAll { $0 == id } }
        layout.removeAll { $0 == .title(id) }
        if let i = folders.firstIndex(where: { $0.id == folderID }) { folders[i].itemIDs.append(id) }
    }

    private func arrange() {
        tidy()
        storeArrangement()
    }

    /// Keeps folders and the layout in step with the saved titles: removed titles drop out, each
    /// title is in one place, and newly saved ones go first.
    private func tidy() {
        let saved = Set(items.map(\.id))
        var inFolders = Set<String>()
        for i in folders.indices {
            folders[i].itemIDs = folders[i].itemIDs.filter { saved.contains($0) && inFolders.insert($0).inserted }
        }
        let folderIDs = Set(folders.map(\.id))
        var seen = Set<ListSlot>()
        var arranged = layout.filter { slot in
            guard seen.insert(slot).inserted else { return false }
            switch slot {
            case .title(let id): return saved.contains(id) && !inFolders.contains(id)
            case .folder(let id): return folderIDs.contains(id)
            }
        }
        let newcomers = items.map(\.id).filter { !inFolders.contains($0) && !seen.contains(.title($0)) }
        arranged.insert(contentsOf: newcomers.map(ListSlot.title), at: 0)
        arranged += folders.map { ListSlot.folder($0.id) }.filter { !seen.contains($0) }
        layout = arranged
    }

    private func storeArrangement() {
        if let data = try? JSONEncoder().encode(folders) { UserDefaults.standard.set(data, forKey: Self.foldersKey) }
        if let data = try? JSONEncoder().encode(layout) { UserDefaults.standard.set(data, forKey: Self.layoutKey) }
        AccountSync.shared.noteChange()
    }

    /// Puts a library from the account in place of this phone's.
    func replace(items: [MediaItem], watched: [MediaItem], folders: [ListFolder], layout: [ListSlot]) {
        self.items = items
        self.watched = watched
        self.folders = folders
        self.layout = layout
        save()
        Self.write(watched, Self.watchedKey)
        arrange()
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
