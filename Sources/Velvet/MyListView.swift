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
                .fillsPage(editing: $editing, holdable: tab == .watchlist && !isEmpty, dragging: !arranger.dragging.isEmpty)
                .coordinateSpace(.named(arrangeSpace))
                // The whole page is one drop target, so where the finger is decides what moves:
                // between tiles, past the last one or below them all too.
                .onDrop(of: [.text], delegate: ArrangeDrop(arranger: arranger, order: myList.layout) { slot in
                    if case .folder(let id) = slot { id } else { nil }
                } canFile: { slot in
                    if case .title = slot { true } else { false }
                } move: { slots, target in
                    myList.moveSlots(slots, over: target)
                } file: { slots, folderID in
                    for case .title(let id) in slots { myList.move(id, into: folderID) }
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
                                .disabled(!arranger.dragging.isEmpty)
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
            .navigationDestination(for: FolderRoute.self) { FolderView(id: $0.id) }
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
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(arrangeSpace)) } action: { arranger.grid = $0 }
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

/// Opens a folder of the Watchlist.
struct FolderRoute: Hashable {
    let id: UUID
}

/// One folder's titles. Hold on empty space to arrange them; the minus takes a title back out
/// onto the Watchlist.
struct FolderView: View {
    let id: UUID
    @Environment(MyList.self) private var myList
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var arranger = Arranger<String>()

    private var folder: ListFolder? { myList.folder(id) }
    private var items: [MediaItem] { folder.map(myList.items(in:)) ?? [] }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: listColumns, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HoldMenuCard(item: item) { GridPoster(item: item) }
                        .overlay {
                            if editing {
                                DragSource(id: item.id, picture: .poster(item.posterURL)) {
                                    arranger.join(item.id)
                                } land: {
                                    arranger.land(item.id)
                                } end: {
                                    arranger.end()
                                } tap: {}
                            }
                        }
                        .editable(editing: editing, seed: index, dimmed: arranger.dragging.contains(item.id)) {
                            withAnimation(.snappy) { myList.takeOut(item.id, of: id) }
                        }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(arrangeSpace)) } action: { arranger.grid = $0 }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .fillsPage(editing: $editing, holdable: !items.isEmpty, dragging: !arranger.dragging.isEmpty)
            .coordinateSpace(.named(arrangeSpace))
            .onDrop(of: [.text], delegate: ArrangeDrop(arranger: arranger, order: folder?.itemIDs ?? []) { _ in
                nil
            } canFile: { _ in
                false
            } move: { ids, target in
                myList.moveInFolder(id, ids, over: target)
            } file: { _, _ in })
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
                        .disabled(!arranger.dragging.isEmpty)
                }
            }
        }
        .tint(.white)
        .sensoryFeedback(.impact(weight: .medium), trigger: editing) { _, now in now }
        .onChange(of: items.isEmpty) { if items.isEmpty { editing = false } }
        // Deleted: back to My List.
        .onChange(of: folder == nil) { if folder == nil { dismiss() } }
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
    /// Titles are being dragged: arranging can't end until they've landed.
    var dragging = false

    var body: some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture {
                // Also finishes a folder name being typed.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                if editing && !dragging { withAnimation(.snappy) { editing = false } }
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
    func fillsPage(editing: Binding<Bool>, holdable: Bool, dragging: Bool) -> some View {
        ZStack(alignment: .top) {
            Color.clear.containerRelativeFrame(.vertical)
            frame(maxWidth: .infinity)
        }
        .background {
            if holdable { EditSpace(editing: editing, dragging: dragging) }
        }
    }

    /// While arranging: a jiggle and a minus to take the tile away. A tile being dragged leaves an
    /// empty gap, as on the Home Screen, until it's let go.
    func editable(editing: Bool, seed: Int, dimmed: Bool, remove: @escaping () -> Void) -> some View {
        modifier(Jiggle(active: editing, seed: seed, remove: remove))
            .opacity(dimmed ? 0 : 1)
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
@MainActor
@Observable
final class Arranger<Item: Hashable> {
    /// The tile picked up, then any tapped into the drag. Hidden in the grid, leaving gaps.
    private(set) var dragging: [Item] = []
    /// The folder the titles go into if let go now.
    var folderTarget: UUID?
    /// Where the grid is on the page, to tell which tile the finger is over.
    @ObservationIgnored var grid: CGRect = .zero
    @ObservationIgnored private var waiting: (spot: Int, task: Task<Void, Never>)?

    private static var columns: Int { 3 }
    private static var spacing: CGFloat { 8 }
    /// How long the finger rests over a spot before the tiles move.
    private static var dwell: Duration { .milliseconds(180) }

    func join(_ item: Item) {
        if !dragging.contains(item) { dragging.append(item) }
    }

    /// Its picture has flown back into its spot: show the tile.
    func land(_ item: Item) {
        dragging.removeAll { $0 == item }
    }

    func end() {
        dragging = []
        folderTarget = nil
        settle()
    }

    func settle() {
        waiting?.task.cancel()
        waiting = nil
    }

    func hover(
        at point: CGPoint, order: [Item], folder: (Item) -> UUID?, canFile: (Item) -> Bool,
        move: @escaping ([Item], Item?) -> Void
    ) {
        guard !dragging.isEmpty, grid.width > 0 else { return }
        let spacing = Self.spacing, columns = Self.columns
        let width = (grid.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let rows = max(1, (order.count + columns - 1) / columns)
        let height = order.isEmpty ? width * 1.5 : (grid.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)
        let x = point.x - grid.minX, y = point.y - grid.minY
        // Above the grid: leave everything where it is.
        guard y >= -spacing else {
            folderTarget = nil
            settle()
            return
        }
        let column = min(max(Int(x / (width + spacing)), 0), columns - 1)
        let row = max(Int(y / (height + spacing)), 0)
        let spot = row * columns + column
        // Past the last tile or below them all: to the end.
        guard spot < order.count else {
            folderTarget = nil
            wait(at: Int.max) { move($0, nil) }
            return
        }
        let target = order[spot]
        // Over the gap the dragged tiles left: they're already there.
        guard !dragging.contains(target) else {
            folderTarget = nil
            settle()
            return
        }
        // Over a folder's middle: into it on letting go.
        let across = (x - CGFloat(column) * (width + spacing)) / width
        let down = (y - CGFloat(row) * (height + spacing)) / height
        if let id = folder(target), dragging.contains(where: canFile),
           (0.2...0.8).contains(across), (0.15...0.85).contains(down) {
            settle()
            if folderTarget != id { withAnimation(.snappy) { folderTarget = id } }
            return
        }
        if folderTarget != nil { withAnimation(.snappy) { folderTarget = nil } }
        wait(at: spot) { move($0, target) }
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
    let order: [Item]
    let folder: (Item) -> UUID?
    let canFile: (Item) -> Bool
    let move: ([Item], Item?) -> Void
    let file: ([Item], UUID) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        arranger.hover(at: info.location, order: order, folder: folder, canFile: canFile, move: move)
        return DropProposal(operation: arranger.folderTarget == nil ? .cancel : .move)
    }

    func dropExited(info: DropInfo) {
        arranger.settle()
        arranger.folderTarget = nil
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

/// Keeps a picture over the finger while it fades out, then removes it.
@MainActor
private final class FingerFollower: NSObject {
    private let view: UIView
    private let session: any UIDragSession
    private weak var window: UIWindow?
    private var link: CADisplayLink?
    private let started = CACurrentMediaTime()
    private static let fade: CFTimeInterval = 0.8
    /// Each one keeps itself alive until it's done.
    private static var running: Set<FingerFollower> = []

    init(_ view: UIView, session: any UIDragSession, window: UIWindow) {
        self.view = view
        self.session = session
        self.window = window
    }

    func start() {
        Self.running.insert(self)
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step() {
        let progress = min((CACurrentMediaTime() - started) / Self.fade, 1)
        if let window { view.center = session.location(in: window) }
        view.alpha = 1 - progress * progress
        guard progress >= 1 else { return }
        link?.invalidate()
        view.removeFromSuperview()
        Self.running.remove(self)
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
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIDragInteractionDelegate {
        var parent: DragSource

        init(parent: DragSource) { self.parent = parent }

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

        /// How big titles tapped into a drag are carried, against their size in the grid.
        private static let carriedScale: CGFloat = 0.6

        private static func pictureView(_ picture: UIImage, size: CGSize? = nil) -> UIImageView {
            let view = UIImageView(image: picture)
            view.contentMode = .scaleAspectFill
            view.frame = CGRect(origin: .zero, size: size ?? picture.size)
            view.layer.cornerRadius = 8
            view.clipsToBounds = true
            return view
        }

        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
            let item = item(interaction)
            joinedLater = false
            parent.join()
            return [item]
        }

        /// Tapped into a drag already going, rather than picked up.
        private var joinedLater = false

        func dragInteraction(
            _ interaction: UIDragInteraction,
            itemsForAddingTo session: any UIDragSession,
            withTouchAt point: CGPoint
        ) -> [UIDragItem] {
            guard !session.items.contains(where: { $0.localObject as? String == parent.id }) else { return [] }
            let item = item(interaction)
            joinedLater = true
            // UIKit puts a tile tapped into a drag straight at the finger, so the flight there is
            // ours: the picture flies from the tile to the finger, and its copy in the drag (blank
            // until then) shows as it arrives.
            if let view = interaction.view, let window = view.window, let picture, let start = Self.spot(of: view) {
                item.previewProvider = { UIDragPreview(view: Self.blank(picture.size)) }
                let flyer = Self.pictureView(picture)
                flyer.center = start.center
                flyer.transform = start.transform
                window.addSubview(flyer)
                let finger = session.location(in: window)
                // Shrinks to the size titles are carried at on the way, so it arrives that size
                // (arriving full size, it sat there big while UIKit shrank its copy afterwards).
                let carried = CGSize(width: picture.size.width * Self.carriedScale, height: picture.size.height * Self.carriedScale)
                UIView.animate(springDuration: 0.38, bounce: 0.12) {
                    flyer.center = finger
                    flyer.transform = CGAffineTransform(scaleX: Self.carriedScale, y: Self.carriedScale)
                } completion: { _ in
                    item.previewProvider = { UIDragPreview(view: Self.pictureView(picture, size: carried)) }
                    // UIKit fades its copy in slowly (it showed as a ghost for most of a second), so
                    // the picture stays over the finger and fades out at the same pace.
                    FingerFollower(flyer, session: session, window: window).start()
                }
            }
            parent.join()
            return [item]
        }

        private static func blank(_ size: CGSize) -> UIView {
            let view = UIView(frame: CGRect(origin: .zero, size: size))
            view.backgroundColor = .clear
            return view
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
            // A tile tapped into the drag makes its own flight (above): nothing to lift.
            if joinedLater {
                return UITargetedDragPreview(view: Self.blank(picture.size), parameters: parameters, target: target)
            }
            parameters.visiblePath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: picture.size), cornerRadius: 8)
            // The picture is put on screen over the tile (in the window: the tile itself is hidden
            // to leave a gap) and lifted from there; it's taken away once the lift is done.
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
            guard let view = interaction.view, let target = Self.spot(of: view) else { return defaultPreview }
            return defaultPreview.retargetedPreview(with: target)
        }

        /// The tile shows the moment its picture lands, rather than when the whole drag has wound up
        /// (a beat later, which showed the picture sitting there without its minus).
        func dragInteraction(
            _ interaction: UIDragInteraction,
            item: UIDragItem,
            willAnimateCancelWith animator: any UIDragAnimating
        ) {
            animator.addCompletion { [weak self] _ in self?.parent.land() }
        }

        func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating, session: any UIDragSession) {
            animator.addCompletion { [weak self] _ in self?.clearStandIns() }
        }

        func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation) {
            clearStandIns()
            parent.end()
        }
    }
}
