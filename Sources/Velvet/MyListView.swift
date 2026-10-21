import SwiftUI
import UniformTypeIdentifiers

/// Saved titles in two tabs: what's to watch and what's been watched. Hold a poster for its preview
/// and actions. The Watchlist can be sorted into folders, and arranged by hand: hold on empty space
/// and the titles jiggle, as on the Home Screen, so they can be dragged around: onto a folder to put
/// them in it, tapping others while dragging to take them along.
struct MyListView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case watchlist = "Watchlist"
        case watched = "Watched"
        var id: String { rawValue }
    }

    @Environment(MyList.self) private var myList
    @State private var tab: Tab = .watchlist
    @State private var path = NavigationPath()
    @State private var editing = false
    @State private var arranger = Arranger<ListSlot>()
    /// The new folder whose name is being typed.
    @State private var naming: UUID?

    private var isEmpty: Bool {
        switch tab {
        case .watchlist: myList.layout.isEmpty
        case .watched: myList.watched.isEmpty
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 20) {
                    Picker("Section", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .sensoryFeedback(.selection, trigger: tab)

                    if !isEmpty {
                        switch tab {
                        case .watchlist: watchlist
                        case .watched: watched
                        }
                    }
                }
                .padding(.bottom, 24)
                .fillsPage(editing: $editing, holdable: tab == .watchlist && !isEmpty)
                .coordinateSpace(.named(arrangeSpace))
                // The whole page is one drop target, so where the finger is decides what moves:
                // between tiles, past the last one or below them all too.
                .onDrop(of: [.text], delegate: ArrangeDrop(arranger: arranger, screen: listScreen, order: myList.layout) { slot in
                    if case .folder(let id) = slot { id } else { nil }
                } canFile: { slot in
                    if case .title = slot { true } else { false }
                } move: { slots, target in
                    myList.moveSlots(slots, over: target)
                } file: { slots, folderID in
                    for case .title(let id) in slots { myList.move(id, into: folderID) }
                } open: { folderID, slots in
                    // Held over a folder: it opens with the titles in it, still under the finger.
                    withAnimation(.snappy) { for case .title(let id) in slots { myList.move(id, into: folderID) } }
                    path.append(FolderRoute(id: folderID))
                })
            }
            // Empty: centred on the page, as on the Downloads page.
            .overlay {
                if isEmpty { empty.allowsHitTesting(false) }
            }
            .background(Color.velvetBackground)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .pageTitle("My List")
            .toolbar {
                if tab == .watchlist {
                    ToolbarItem(placement: .topBarTrailing) {
                        if editing {
                            Button("Done", systemImage: "checkmark") { withAnimation(.snappy) { editing = false } }
                        } else {
                            Button("New Folder", systemImage: "folder.badge.plus", action: newFolder)
                        }
                    }
                }
            }
            .labelStyle(.iconOnly)
            .tint(.white)
            .sensoryFeedback(.impact(weight: .medium), trigger: editing) { _, now in now }
            .sensoryFeedback(.selection, trigger: arranger.folderTarget) { _, now in now != nil }
            .onChange(of: tab) { editing = false }
            .onChange(of: isEmpty) { if isEmpty { editing = false } }
            .navigationDestination(for: MediaItem.self) { DetailView(item: $0) }
            // Arranging is one state across the Watchlist and its folders, and so is a drag.
            .navigationDestination(for: FolderRoute.self) { FolderView(id: $0.id, editing: $editing, arranger: arranger) }
        }
        // On the stack, so titles in folders open too.
        .environment(\.openTitle) { path.append($0) }
    }

    /// Titles and folders, in the order the user arranged them.
    private var watchlist: some View {
        LazyVGrid(columns: listColumns, spacing: 8) {
            ForEach(Array(myList.layout.enumerated()), id: \.element) { index, slot in
                tile(slot)
                    .overlay {
                        if editing {
                            DragSource(id: slot.id, picture: still(slot)) {
                                arranger.join(slot)
                            } letGo: {
                                arranger.letGo()
                            } land: {
                                arranger.land(slot)
                            } end: {
                                arranger.end()
                            } tap: {
                                if case .folder(let id) = slot, arranger.dragging.isEmpty { path.append(FolderRoute(id: id)) }
                            }
                        }
                    }
                    .editable(editing: editing, seed: index, dimmed: arranger.dragging.contains(slot)) {
                        withAnimation(.snappy) { remove(slot) }
                    }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(arrangeSpace)) } action: { arranger.grids[listScreen] = $0 }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func tile(_ slot: ListSlot) -> some View {
        switch slot {
        case .title(let id):
            if let item = myList.item(withID: id) {
                // Same hold preview and menu as Home (white items): My List, Mark as
                // Watched/Unwatched, Play Trailer, Share. Tap to open. Kept while arranging, so the
                // poster isn't redrawn (a flash); the drag layer over it takes the touches then.
                HoldMenuCard(item: item) { GridPoster(item: item) }
            }
        case .folder(let id):
            if let folder = myList.folder(id) {
                FolderTile(folder: folder, items: myList.items(in: folder), highlighted: arranger.folderTarget == id,
                           naming: naming == id) { name in
                    myList.rename(id, to: name)
                    naming = nil
                }
                .onTapGesture { if naming != id { path.append(FolderRoute(id: id)) } }
            }
        }
    }

    /// The tile as the finger carries it: upright, without its minus.
    private func still(_ slot: ListSlot) -> DragPicture {
        switch slot {
        case .title(let id):
            return .poster(myList.item(withID: id)?.posterURL)
        case .folder(let id):
            let folder = myList.folder(id)
            let items = folder.map(myList.items(in:)) ?? []
            return .folder(name: folder?.name ?? "", count: items.count, posters: items.prefix(4).map(\.posterURL))
        }
    }

    /// As in Files: the folder appears first with its name ready to type over.
    private func newFolder() {
        withAnimation(.snappy) { naming = myList.createFolder(named: "New Folder", with: []) }
    }

    /// A title leaves My List; a folder goes and its titles stay where it was.
    private func remove(_ slot: ListSlot) {
        switch slot {
        case .title(let id): if let item = myList.item(withID: id) { myList.toggle(item) }
        case .folder(let id): myList.deleteFolder(id)
        }
    }

    private var watched: some View {
        LazyVGrid(columns: listColumns, spacing: 8) {
            ForEach(myList.watched) { item in
                HoldMenuCard(item: item) { GridPoster(item: item) }
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private var empty: some View {
        switch tab {
        // The same bookmark as the My List tab in the tab bar.
        case .watchlist: emptyState("Nothing to watch yet", Image(uiImage: TabIcon.myList).renderingMode(.template))
        case .watched: emptyState("Nothing watched yet", Image(systemName: "checkmark.circle"))
        }
    }

    /// Every tab's icon gets the same box, so the title under it doesn't shift between tabs.
    private func emptyState(_ title: String, _ icon: Image) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                icon
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.medium)
                    .frame(width: 48, height: 48)
            }
        }
    }
}

private let listColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

/// The Watchlist's own grid, for `Arranger.grids` (folders' grids go by their ids).
private let listScreen = "watchlist"

/// Opens a folder of the Watchlist.
struct FolderRoute: Hashable {
    let id: UUID
}

/// One folder's titles. Hold on empty space to arrange them; the minus takes a title back out
/// onto the Watchlist, and so does dragging it off the page (up to the bar), which closes the folder
/// with the title still under the finger. Arranging here is arranging on the Watchlist too.
struct FolderView: View {
    let id: UUID
    @Binding var editing: Bool
    /// The Watchlist's, so a drag carries on across opening and closing the folder.
    let arranger: Arranger<ListSlot>
    @Environment(MyList.self) private var myList
    @Environment(\.dismiss) private var dismiss

    private var folder: ListFolder? { myList.folder(id) }
    private var items: [MediaItem] { folder.map(myList.items(in:)) ?? [] }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: listColumns, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let slot = ListSlot.title(item.id)
                    HoldMenuCard(item: item) { GridPoster(item: item) }
                        .overlay {
                            if editing {
                                DragSource(id: slot.id, picture: .poster(item.posterURL)) {
                                    arranger.join(slot)
                                } letGo: {
                                    arranger.letGo()
                                } land: {
                                    arranger.land(slot)
                                } end: {
                                    arranger.end()
                                } tap: {}
                            }
                        }
                        .editable(editing: editing, seed: index, dimmed: arranger.dragging.contains(slot)) {
                            withAnimation(.snappy) { myList.takeOut(item.id, of: id) }
                        }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(arrangeSpace)) } action: { arranger.grids[id] = $0 }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .fillsPage(editing: $editing, holdable: !items.isEmpty)
            .coordinateSpace(.named(arrangeSpace))
            .onDrop(of: [.text], delegate: ArrangeDrop(
                arranger: arranger, screen: id, order: (folder?.itemIDs ?? []).map(ListSlot.title)
            ) { _ in
                nil
            } canFile: { _ in
                false
            } move: { slots, target in
                myList.moveInFolder(id, Self.titles(slots), over: target.flatMap { Self.titles([$0]).first })
            } file: { _, _ in
            } leave: { slots in
                // Only those still here: the page can report leaving again as it closes.
                let ids = Self.titles(slots).filter { folder?.itemIDs.contains($0) == true }
                guard !ids.isEmpty else { return }
                // Reversed, as each goes just after the folder: they keep their order.
                withAnimation(.snappy) { for title in ids.reversed() { myList.takeOut(title, of: id) } }
                dismiss()
            })
        }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder",
                                       description: Text("Hold on empty space in My List and drag titles onto this folder."))
                    .allowsHitTesting(false)
            }
        }
        .background(Color.velvetBackground)
        .scrollEdgeEffectStyle(.soft, for: .all)
        // Renamed in place from the title's menu, as in Files.
        .navigationTitle(Binding { folder?.name ?? "" } set: { myList.rename(id, to: $0) })
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu {
            PencilRename()
            // Not red: the titles stay in My List.
            Button("Delete Folder", systemImage: "folder.badge.minus") {
                myList.deleteFolder(id)
            }
        }
        .toolbar {
            if editing {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", systemImage: "checkmark") { withAnimation(.snappy) { editing = false } }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .tint(.white)
        // Deleted: back to My List.
        .onChange(of: folder == nil) { if folder == nil { dismiss() } }
    }

    private static func titles(_ slots: [ListSlot]) -> [String] {
        slots.compactMap { if case .title(let id) = $0 { id } else { nil } }
    }
}

/// The title menu's Rename, with a pencil (`RenameButton` has no icon). Starts editing the title in
/// place, as `RenameButton` does.
private struct PencilRename: View {
    @Environment(\.rename) private var rename

    var body: some View {
        Button("Rename", systemImage: "pencil") { rename?() }
    }
}

/// A folder on the Watchlist: up to four of its posters, with its name and count.
private struct FolderTile: View {
    let folder: ListFolder
    let items: [MediaItem]
    var highlighted = false
    /// Just made: the name is a field, ready to type.
    var naming = false
    var named: (String) -> Void = { _ in }

    var body: some View {
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                    GridRow { mini(0); mini(1) }
                    GridRow { mini(2); mini(3) }
                }
                .padding(6)
                .padding(.bottom, 34)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 1) {
                    if naming {
                        FolderNameField(name: folder.name, done: named)
                    } else {
                        Text(folder.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Text(items.count == 1 ? "1 title" : "\(items.count) titles")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .background(.white.opacity(highlighted ? 0.24 : 0.1), in: .rect(cornerRadius: 8))
            .scaleEffect(highlighted ? 1.06 : 1)
            .animation(.snappy, value: highlighted)
            .contentShape(.rect)
            .accessibilityElement(children: naming ? .contain : .ignore)
            .accessibilityLabel("\(folder.name), folder, \(items.count) titles")
            .accessibilityAddTraits(.isButton)
    }

    private func mini(_ index: Int) -> some View {
        Color.white.opacity(0.06)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if index < items.count {
                    RemoteImage(url: items[index].posterURL, fallbackText: items[index].title)
                }
            }
            .clipShape(.rect(cornerRadius: 4))
    }
}

/// A new folder's name, all selected so typing replaces it, as in Files. Done, or tapping away,
/// keeps it.
private struct FolderNameField: View {
    let done: (String) -> Void
    @State private var text: String
    @State private var selection: TextSelection?
    @State private var finished = false
    @FocusState private var focused: Bool

    init(name: String, done: @escaping (String) -> Void) {
        _text = State(initialValue: name)
        self.done = done
    }

    var body: some View {
        TextField("Folder Name", text: $text, selection: $selection)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 3)
            .background(.white.opacity(0.14), in: .rect(cornerRadius: 4))
            .padding(.horizontal, -3)
            .submitLabel(.done)
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit(finish)
            .onChange(of: focused) { if !focused { finish() } }
            .onDisappear(perform: finish)
            .task {
                focused = true
                try? await Task.sleep(for: .milliseconds(80))
                selection = TextSelection(range: text.startIndex..<text.endIndex)
            }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        done(text)
    }
}

/// The page's empty space: hold it to start arranging, tap it to stop.
private struct EditSpace: View {
    @Binding var editing: Bool

    var body: some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture {
                // Also finishes a folder name being typed.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                if editing { withAnimation(.snappy) { editing = false } }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                withAnimation(.snappy) { editing = true }
            }
    }
}

private extension View {
    /// At least as tall as the page, so all of the empty space below the titles can be held. The
    /// page's height comes from the scroll view rather than being measured, which could feed back
    /// into the layout.
    func fillsPage(editing: Binding<Bool>, holdable: Bool) -> some View {
        ZStack(alignment: .top) {
            Color.clear.containerRelativeFrame(.vertical)
            frame(maxWidth: .infinity)
        }
        .background {
            if holdable { EditSpace(editing: editing) }
        }
    }

    /// While arranging: a jiggle and a minus to take the tile away. A tile being dragged leaves an
    /// empty gap, as on the Home Screen, until it's let go.
    func editable(editing: Bool, seed: Int, dimmed: Bool, remove: @escaping () -> Void) -> some View {
        modifier(Jiggle(active: editing, seed: seed, remove: remove))
            .opacity(editing && dimmed ? 0 : 1)
    }
}

/// The Home Screen wobble: a quick rock and a slight bob, worked out every frame from a sine wave so
/// it's continuous, each tile a little out of step with its neighbours. (iOS has no public jiggle.)
/// The glass minus isn't turned with the tile, as turning glass makes it seem to swell and shrink:
/// it stays upright and moves with the tile's corner.
private struct Jiggle: ViewModifier {
    let active: Bool
    let seed: Int
    let remove: () -> Void
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        let period = 0.25 + Double(seed % 3) * 0.02
        let phase = Double(seed) * 1.9
        // Always the same view, paused and still when not arranging: swapping views when it started
        // or stopped redrew the tile, which flashed.
        TimelineView(.animation(paused: !active)) { context in
            let t = context.date.timeIntervalSinceReferenceDate * 2 * .pi
            let angle = active ? 1.6 * sin(t / period + phase) * .pi / 180 : 0
            let bob = active ? 0.6 * sin(t / (period * 1.3) + phase) : 0
            // Where the top-left corner goes when the tile turns about its centre; the minus is
            // centred right on it, as on the Home Screen.
            let x = -size.width / 2, y = -size.height / 2
            let shiftX = x * cos(angle) - y * sin(angle) - x
            let shiftY = x * sin(angle) + y * cos(angle) - y + bob
            content
                .rotationEffect(.radians(angle))
                .offset(y: bob)
                .overlay(alignment: .topLeading) {
                    if active {
                        // Laid out in the tile's corner and moved out by its own half, so it sits
                        // centred on the corner; it grows and shrinks about that same point (its
                        // top-left as laid out), not about a point inside the poster.
                        minus
                            .offset(x: shiftX - 11, y: shiftY - 11)
                            .transition(.scale(scale: 0.01, anchor: .topLeading).combined(with: .opacity))
                    }
                }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }

    private var minus: some View {
        Button(action: remove) {
            Image(systemName: "minus")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .glassEffect(.regular.tint(.gray.opacity(0.6)), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove")
    }
}

private let arrangeSpace = "arrange"

/// Rearranging a grid by dragging, worked out from where the finger is, as on the Home Screen:
/// - over a tile, after resting there a moment, the dragged tiles take its place and the rest shift
///   along to make room (so passing quickly over tiles doesn't shuffle them);
/// - over the middle of a folder, titles go into it when let go (the folder lights up); over its
///   edge, it's rearranged like any tile;
/// - over the gap left by the dragged tiles, nothing moves;
/// - past the last tile, or below them all, the dragged tiles go to the end;
/// - above the grid (the tabs), nothing moves.
/// Several tiles gathered into one drag move together, in the order they were picked up.
/// Across screens, as on the Home Screen: titles held over a folder for a moment open it and go in,
/// and titles dragged off a folder's page close it and come back out, still under the finger.
@MainActor
@Observable
final class Arranger<Item: Hashable> {
    /// The tile picked up, then any tapped into the drag. Hidden in the grid, leaving gaps.
    private(set) var dragging: [Item] = []
    /// The folder the titles go into if let go now.
    var folderTarget: UUID?
    /// Where each screen's grid is on its page, to tell which tile the finger is over.
    @ObservationIgnored var grids: [AnyHashable: CGRect] = [:]
    /// Let go: the pictures are flying home, so nothing more moves or opens.
    @ObservationIgnored private var released = false
    @ObservationIgnored private var waiting: (spot: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var springing: Task<Void, Never>?
    @ObservationIgnored private var leaving: Task<Void, Never>?

    private static var columns: Int { 3 }
    private static var spacing: CGFloat { 8 }
    /// How long the finger rests over a spot before the tiles move.
    private static var dwell: Duration { .milliseconds(180) }
    /// How long titles rest over a folder before it opens.
    private static var springDelay: Duration { .milliseconds(650) }
    /// How long the finger stays off a folder's page before it closes (going back on keeps it open).
    private static var leaveDelay: Duration { .milliseconds(300) }

    func join(_ item: Item) {
        if dragging.isEmpty { released = false }
        if !dragging.contains(item) { dragging.append(item) }
    }

    func letGo() {
        released = true
        settle()
        springing?.cancel()
        leaving?.cancel()
    }

    /// Its picture has flown back into its spot: show the tile.
    func land(_ item: Item) {
        dragging.removeAll { $0 == item }
    }

    func end() {
        dragging = []
        folderTarget = nil
        released = false
        settle()
        springing?.cancel()
        leaving?.cancel()
    }

    func settle() {
        waiting?.task.cancel()
        waiting = nil
    }

    /// No folder is lit any more, and none opens.
    func unmarkFolder() {
        springing?.cancel()
        springing = nil
        if folderTarget != nil { withAnimation(.snappy) { folderTarget = nil } }
    }

    /// The finger left a folder's page: unless it comes back, the folder closes.
    func leaveSoon(_ leave: @escaping ([Item]) -> Void) {
        guard !dragging.isEmpty, !released else { return }
        leaving?.cancel()
        leaving = Task { [weak self] in
            try? await Task.sleep(for: Self.leaveDelay)
            guard let self, !Task.isCancelled, !self.dragging.isEmpty, !self.released else { return }
            self.leaving = nil
            self.settle()
            leave(self.dragging)
        }
    }

    /// The finger is on a page.
    func stay() {
        leaving?.cancel()
        leaving = nil
    }

    func hover(
        at point: CGPoint, on screen: AnyHashable, order: [Item], folder: (Item) -> UUID?, canFile: (Item) -> Bool,
        move: @escaping ([Item], Item?) -> Void, open: ((UUID, [Item]) -> Void)?
    ) {
        let grid = grids[screen] ?? .zero
        guard !dragging.isEmpty, !released, grid.width > 0 else { return }
        let spacing = Self.spacing, columns = Self.columns
        let width = (grid.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let rows = max(1, (order.count + columns - 1) / columns)
        let height = order.isEmpty ? width * 1.5 : (grid.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)
        let x = point.x - grid.minX, y = point.y - grid.minY
        // Above the grid: leave everything where it is.
        guard y >= -spacing else {
            unmarkFolder()
            settle()
            return
        }
        let column = min(max(Int(x / (width + spacing)), 0), columns - 1)
        let row = max(Int(y / (height + spacing)), 0)
        let spot = row * columns + column
        // Past the last tile or below them all: to the end.
        guard spot < order.count else {
            unmarkFolder()
            wait(at: Int.max) { move($0, nil) }
            return
        }
        let target = order[spot]
        // Over the gap the dragged tiles left: they're already there.
        guard !dragging.contains(target) else {
            unmarkFolder()
            settle()
            return
        }
        // Over a folder's middle: into it on letting go, or, after a moment, it opens with them in
        // it (only titles go in folders, so only a drag of nothing but titles opens one).
        let across = (x - CGFloat(column) * (width + spacing)) / width
        let down = (y - CGFloat(row) * (height + spacing)) / height
        if let id = folder(target), dragging.contains(where: canFile),
           (0.2...0.8).contains(across), (0.15...0.85).contains(down) {
            settle()
            if folderTarget != id {
                withAnimation(.snappy) { folderTarget = id }
                springing?.cancel()
                springing = nil
                if let open, dragging.allSatisfy(canFile) { spring(into: id, open) }
            }
            return
        }
        unmarkFolder()
        wait(at: spot) { move($0, target) }
    }

    private func spring(into id: UUID, _ open: @escaping (UUID, [Item]) -> Void) {
        springing = Task { [weak self] in
            try? await Task.sleep(for: Self.springDelay)
            guard let self, !Task.isCancelled, self.folderTarget == id, !self.dragging.isEmpty, !self.released else { return }
            self.springing = nil
            self.folderTarget = nil
            self.settle()
            open(id, self.dragging)
        }
    }

    /// Moves the tiles once the finger has rested on the same spot for a moment.
    private func wait(at spot: Int, then move: @escaping ([Item]) -> Void) {
        guard waiting?.spot != spot else { return }
        settle()
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.dwell)
            guard let self, !Task.isCancelled, !self.dragging.isEmpty else { return }
            self.waiting = nil
            withAnimation(.snappy) { move(self.dragging) }
        }
        waiting = (spot, task)
    }
}

/// The page as one drop target for `Arranger`. Rearranging happens as the finger moves, so letting
/// go isn't a drop (no green plus): the picture flies back into the tile's new spot (`DragSource`).
/// Only letting go over a folder is a real drop, the titles shrinking into it.
private struct ArrangeDrop<Item: Hashable>: DropDelegate {
    let arranger: Arranger<Item>
    /// Which grid this page is, in `Arranger.grids`.
    let screen: AnyHashable
    let order: [Item]
    let folder: (Item) -> UUID?
    let canFile: (Item) -> Bool
    let move: ([Item], Item?) -> Void
    let file: ([Item], UUID) -> Void
    /// Titles held over a folder: open it with them in it.
    var open: ((UUID, [Item]) -> Void)?
    /// The finger stayed off the page (a folder's): take the titles out and close it.
    var leave: (([Item]) -> Void)?

    func dropEntered(info: DropInfo) {
        arranger.stay()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        arranger.stay()
        arranger.hover(at: info.location, on: screen, order: order, folder: folder, canFile: canFile, move: move, open: open)
        return DropProposal(operation: arranger.folderTarget == nil ? .cancel : .move)
    }

    func dropExited(info: DropInfo) {
        arranger.settle()
        arranger.unmarkFolder()
        if let leave { arranger.leaveSoon(leave) }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let id = arranger.folderTarget else { return false }
        withAnimation(.snappy) { file(arranger.dragging, id) }
        arranger.folderTarget = nil
        return true
    }
}

/// A tile drawn for the drag, with UIKit (SwiftUI's `ImageRenderer` left the posters out, a grey card).
enum DragPicture {
    case poster(URL?)
    case folder(name: String, count: Int, posters: [URL?])

    func draw(size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { _ in
            let bounds = CGRect(origin: .zero, size: size)
            switch self {
            case .poster(let url):
                Self.fill(url, in: bounds, radius: 8)
            case .folder(let name, let count, let posters):
                // As `FolderTile`: four minis over the name and count.
                UIColor(white: 1, alpha: 0.1).setFill()
                UIBezierPath(roundedRect: bounds, cornerRadius: 8).fill()
                let cell = CGSize(width: (size.width - 16) / 2, height: (size.height - 50) / 2)
                for index in 0..<4 {
                    let origin = CGPoint(x: 6 + CGFloat(index % 2) * (cell.width + 4), y: 6 + CGFloat(index / 2) * (cell.height + 4))
                    Self.fill(index < posters.count ? posters[index] : nil, in: CGRect(origin: origin, size: cell), radius: 4)
                }
                let title: [NSAttributedString.Key: Any] = [.font: UIFont.preferredFont(forTextStyle: .caption1).withWeight(.semibold),
                                                            .foregroundColor: UIColor.white]
                let detail: [NSAttributedString.Key: Any] = [.font: UIFont.preferredFont(forTextStyle: .caption2),
                                                             .foregroundColor: UIColor.secondaryLabel]
                let width = size.width - 16
                (name as NSString).draw(with: CGRect(x: 8, y: size.height - 36, width: width, height: 16),
                                        options: .truncatesLastVisibleLine, attributes: title, context: nil)
                ((count == 1 ? "1 title" : "\(count) titles") as NSString).draw(
                    with: CGRect(x: 8, y: size.height - 20, width: width, height: 14),
                    options: .truncatesLastVisibleLine, attributes: detail, context: nil)
            }
        }
    }

    /// A poster filling the box (cropped to fit), on the grey placeholder if it isn't loaded.
    private static func fill(_ url: URL?, in box: CGRect, radius: CGFloat) {
        let shape = UIBezierPath(roundedRect: box, cornerRadius: radius)
        UIColor(white: 1, alpha: 0.06).setFill()
        shape.fill()
        guard let image = url.flatMap(ImageCache.image), image.size.width > 0, image.size.height > 0 else { return }
        let scale = max(box.width / image.size.width, box.height / image.size.height)
        let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        UIGraphicsGetCurrentContext()?.saveGState()
        shape.addClip()
        image.draw(in: CGRect(x: box.midX - drawn.width / 2, y: box.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
        UIGraphicsGetCurrentContext()?.restoreGState()
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}

/// Picks a tile up while arranging. UIKit's drag rather than SwiftUI's `onDrag`, so that, as on the
/// Home Screen, tapping other tiles mid-drag gathers them under the finger.
private struct DragSource: UIViewRepresentable {
    let id: String
    /// What's under the finger: the tile drawn on its own, upright and without its minus.
    let picture: DragPicture
    /// The tile was picked up, or tapped into a drag already going.
    let join: () -> Void
    /// The finger let go; the picture is about to fly home.
    let letGo: () -> Void
    /// Its picture has flown back into its spot.
    let land: () -> Void
    let end: () -> Void
    let tap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let drag = UIDragInteraction(delegate: context.coordinator)
        drag.isEnabled = true  // off by default on iPhone
        view.addInteraction(drag)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        Coordinator.tiles.setObject(view, forKey: id as NSString)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        Coordinator.tiles.setObject(view, forKey: id as NSString)
    }

    @MainActor
    final class Coordinator: NSObject, UIDragInteractionDelegate {
        var parent: DragSource

        init(parent: DragSource) { self.parent = parent }

        /// Each tile's drag layer by id, so a picture flies home to its tile wherever that is now: a
        /// title dragged into or out of a folder has a new tile on the other page, the one it was
        /// picked up from gone.
        static let tiles = NSMapTable<NSString, UIView>.strongToWeakObjects()

        /// The layers with titles in the drag, kept until it ends: a tile picked up in a folder and
        /// carried out (or the other way) is gone from the page, but its layer still hears how the
        /// drag ends and lands its picture.
        private static var carrying: Set<Coordinator> = []
        private var held: UIView?

        private func carry(_ interaction: UIDragInteraction) {
            held = interaction.view
            Self.carrying.insert(self)
        }

        @objc func tapped() { parent.tap() }

        /// Drawn as the tile is picked up, from the posters already in the image cache.
        private var picture: UIImage?

        private func item(_ interaction: UIDragInteraction) -> UIDragItem {
            if let view = interaction.view { picture = parent.picture.draw(size: view.bounds.size) }
            // No separate in-flight preview: the lifted picture is carried the whole way. Swapping to
            // another made it jump as the drag started, and made tiles tapped into the drag appear
            // at the finger instead of flying there.
            let item = UIDragItem(itemProvider: NSItemProvider(object: parent.id as NSString))
            item.localObject = parent.id
            return item
        }

        private static func pictureView(_ picture: UIImage) -> UIImageView {
            let view = UIImageView(image: picture)
            view.frame = CGRect(origin: .zero, size: picture.size)
            view.layer.cornerRadius = 8
            view.clipsToBounds = true
            return view
        }

        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
            let item = item(interaction)
            carry(interaction)
            parent.join()
            return [item]
        }

        func dragInteraction(
            _ interaction: UIDragInteraction,
            itemsForAddingTo session: any UIDragSession,
            withTouchAt point: CGPoint
        ) -> [UIDragItem] {
            guard !session.items.contains(where: { $0.localObject as? String == parent.id }) else { return [] }
            let item = item(interaction)
            carry(interaction)
            parent.join()
            return [item]
        }

        func dragInteraction(
            _ interaction: UIDragInteraction,
            previewForLifting item: UIDragItem,
            session: any UIDragSession
        ) -> UITargetedDragPreview? {
            guard let view = interaction.view, let window = view.window, let picture,
                  let target = Self.spot(of: view) else { return nil }
            let parameters = UIDragPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: picture.size), cornerRadius: 8)
            // The picture is put on screen over the tile (in the window: the tile itself is hidden
            // to leave a gap) and lifted from there. A picture that wasn't on screen lifted fine
            // for the first tile, but tiles tapped into the drag had nowhere to fly from and
            // appeared at the finger. It's taken away once the lift is done.
            let stand = Self.pictureView(picture)
            stand.center = target.center
            stand.transform = target.transform
            window.addSubview(stand)
            standIns.append(stand)
            return UITargetedDragPreview(view: stand, parameters: parameters)
        }

        /// Pictures on screen for lifts under way.
        private var standIns: [UIView] = []

        private func clearStandIns() {
            standIns.forEach { $0.removeFromSuperview() }
            standIns = []
        }

        /// Where the tile is in the window, tilted as far as its jiggle has it right now, so the
        /// picture starts and ends exactly over it.
        private static func spot(of view: UIView) -> UIDragPreviewTarget? {
            guard let window = view.window else { return nil }
            let centre = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
            let left = view.convert(CGPoint(x: 0, y: view.bounds.midY), to: window)
            let right = view.convert(CGPoint(x: view.bounds.width, y: view.bounds.midY), to: window)
            let angle = atan2(right.y - left.y, right.x - left.x)
            return UIDragPreviewTarget(container: window, center: centre, transform: CGAffineTransform(rotationAngle: angle))
        }

        /// Let go: the picture flies into the tile's spot (where it's been moved to) and the tile
        /// shows again as it lands.
        func dragInteraction(
            _ interaction: UIDragInteraction,
            previewForCancelling item: UIDragItem,
            withDefault defaultPreview: UITargetedDragPreview
        ) -> UITargetedDragPreview? {
            let home = (item.localObject as? String)
                .flatMap { Self.tiles.object(forKey: $0 as NSString) }
                .flatMap { $0.window == nil ? nil : $0 } ?? interaction.view
            guard let home, let target = Self.spot(of: home) else { return defaultPreview }
            return defaultPreview.retargetedPreview(with: target)
        }

        /// The tile shows the moment its picture lands, rather than when the whole drag has wound up
        /// (a beat later, which showed the picture sitting there without its minus).
        func dragInteraction(
            _ interaction: UIDragInteraction,
            item: UIDragItem,
            willAnimateCancelWith animator: any UIDragAnimating
        ) {
            parent.letGo()
            animator.addCompletion { [weak self] _ in self?.parent.land() }
        }

        func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating, session: any UIDragSession) {
            animator.addCompletion { [weak self] _ in self?.clearStandIns() }
        }

        func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation) {
            clearStandIns()
            parent.end()
            // Next turn, so pictures still landing finish first.
            DispatchQueue.main.async {
                Self.carrying.forEach { $0.held = nil }
                Self.carrying = []
            }
        }
    }
}
