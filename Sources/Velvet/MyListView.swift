import SwiftUI
import UniformTypeIdentifiers

/// Saved titles in two tabs: what's to watch and what's been watched. Hold a poster for its preview
/// and actions. The Watchlist can be sorted into folders, and arranged by hand: hold on empty space
/// and the titles jiggle, as on the Home Screen, so they can be dragged around (onto a folder to
/// put them in it).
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
    @State private var creating = false
    @State private var dragging: ListSlot?
    @State private var folderTarget: UUID?
    @State private var pageHeight: CGFloat = 0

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
                // Fills the page, so all of the empty space below the titles can be held.
                .frame(maxWidth: .infinity, minHeight: pageHeight, alignment: .top)
                .background {
                    if tab == .watchlist && !isEmpty { EditSpace(editing: $editing) }
                }
                // A drag let go of somewhere other than a title ends here.
                .onDrop(of: [.text], isTargeted: nil) { _ in
                    dragging = nil
                    folderTarget = nil
                    return true
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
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
                            Button("Done") { withAnimation(.snappy) { editing = false } }
                                .fontWeight(.semibold)
                        } else {
                            Button("New Folder", systemImage: "folder.badge.plus") { creating = true }
                        }
                    }
                }
            }
            .labelStyle(.iconOnly)
            .tint(.white)
            .sheet(isPresented: $creating) { NewFolderSheet() }
            .sensoryFeedback(.impact(weight: .medium), trigger: editing) { _, now in now }
            .sensoryFeedback(.selection, trigger: folderTarget) { _, now in now != nil }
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
                    .editable(editing: editing, seed: index, dimmed: dragging == slot) {
                        withAnimation(.snappy) { remove(slot) }
                    }
                    .onDrag(if: editing) {
                        dragging = slot
                        return NSItemProvider(object: slot.id as NSString)
                    }
                    .onDrop(of: [.text], delegate: SlotDrop(slot: slot, list: myList, dragging: $dragging, folderTarget: $folderTarget))
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func tile(_ slot: ListSlot) -> some View {
        switch slot {
        case .title(let id):
            if let item = myList.item(withID: id) {
                if editing {
                    GridPoster(item: item)
                } else {
                    // Same hold preview and menu as Home (white items): My List,
                    // Mark as Watched/Unwatched, Play Trailer, Share. Tap to open.
                    HoldMenuCard(item: item) { GridPoster(item: item) }
                }
            }
        case .folder(let id):
            if let folder = myList.folder(id) {
                FolderTile(folder: folder, items: myList.items(in: folder), highlighted: folderTarget == id)
                    .onTapGesture { path.append(FolderRoute(id: id)) }
            }
        }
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
    @State private var dragging: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var pageHeight: CGFloat = 0

    private var folder: ListFolder? { myList.folder(id) }
    private var items: [MediaItem] { folder.map(myList.items(in:)) ?? [] }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: listColumns, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Group {
                        if editing {
                            GridPoster(item: item)
                        } else {
                            HoldMenuCard(item: item) { GridPoster(item: item) }
                        }
                    }
                    .editable(editing: editing, seed: index, dimmed: dragging == item.id) {
                        withAnimation(.snappy) { myList.takeOut(item.id, of: id) }
                    }
                    .onDrag(if: editing) {
                        dragging = item.id
                        return NSItemProvider(object: item.id as NSString)
                    }
                    .onDrop(of: [.text], delegate: FolderItemDrop(folderID: id, itemID: item.id, list: myList, dragging: $dragging))
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, minHeight: pageHeight, alignment: .top)
            .background {
                if !items.isEmpty { EditSpace(editing: $editing) }
            }
            .onDrop(of: [.text], isTargeted: nil) { _ in
                dragging = nil
                return true
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder",
                                       description: Text("Hold on empty space in My List and drag titles onto this folder."))
                    .allowsHitTesting(false)
            }
        }
        .background(Color.velvetBackground)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle(folder?.name ?? "")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if editing {
                    Button("Done") { withAnimation(.snappy) { editing = false } }
                        .fontWeight(.semibold)
                } else {
                    Menu("Folder", systemImage: "ellipsis") {
                        Button("Rename", systemImage: "pencil") {
                            newName = folder?.name ?? ""
                            renaming = true
                        }
                        // Not red: the titles stay in My List.
                        Button("Delete Folder", systemImage: "folder.badge.minus") {
                            myList.deleteFolder(id)
                        }
                    }
                }
            }
        }
        .labelStyle(.iconOnly)
        .tint(.white)
        .alert("Rename Folder", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { myList.rename(id, to: newName) }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: editing) { _, now in now }
        .onChange(of: items.isEmpty) { if items.isEmpty { editing = false } }
        // Deleted: back to My List.
        .onChange(of: folder == nil) { if folder == nil { dismiss() } }
    }
}

/// A folder on the Watchlist: up to four of its posters, with its name and count.
private struct FolderTile: View {
    let folder: ListFolder
    let items: [MediaItem]
    var highlighted = false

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
                    Text(folder.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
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
            .accessibilityElement(children: .ignore)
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

/// Folder name and the titles to put in it.
private struct NewFolderSheet: View {
    @Environment(MyList.self) private var myList
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var chosen: [String] = []
    @FocusState private var naming: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    TextField("Folder Name", text: $name)
                        .font(.title3.weight(.semibold))
                        .padding(14)
                        .background(.white.opacity(0.08), in: .rect(cornerRadius: 12))
                        .focused($naming)
                        .submitLabel(.done)

                    if !myList.items.isEmpty {
                        Text("Add Titles")
                            .font(.headline)
                        LazyVGrid(columns: listColumns, spacing: 8) {
                            ForEach(myList.items) { item in
                                let picked = chosen.contains(item.id)
                                Button {
                                    if picked { chosen.removeAll { $0 == item.id } } else { chosen.append(item.id) }
                                } label: {
                                    GridPoster(item: item)
                                        .opacity(picked ? 0.55 : 1)
                                        .overlay(alignment: .bottomTrailing) {
                                            Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                                .font(.title3)
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(picked ? .black : .white, .white)
                                                .shadow(radius: 2)
                                                .padding(6)
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(item.title)
                                .accessibilityAddTraits(picked ? .isSelected : [])
                            }
                        }
                        .sensoryFeedback(.selection, trigger: chosen)
                    }
                }
                .padding()
            }
            .background(Color.velvetBackground)
            .navigationTitle("New Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", systemImage: "checkmark") {
                        myList.createFolder(named: name, with: chosen)
                        dismiss()
                    }
                }
            }
            .labelStyle(.iconOnly)
            .tint(.white)
            .onAppear { naming = true }
        }
    }
}

/// The page's empty space: hold it to start arranging, tap it to stop.
private struct EditSpace: View {
    @Binding var editing: Bool

    var body: some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture {
                if editing { withAnimation(.snappy) { editing = false } }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                withAnimation(.snappy) { editing = true }
            }
    }
}

private extension View {
    /// While arranging: a jiggle, a minus to take the tile away, and faded while it's being dragged.
    func editable(editing: Bool, seed: Int, dimmed: Bool, remove: @escaping () -> Void) -> some View {
        modifier(Jiggle(active: editing, seed: seed))
            .opacity(editing && dimmed ? 0.35 : 1)
            .overlay(alignment: .topLeading) {
                if editing {
                    Button(action: remove) {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .glassEffect(.regular.tint(.gray.opacity(0.6)), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .offset(x: -7, y: -7)
                    .accessibilityLabel("Remove")
                    .transition(.scale.combined(with: .opacity))
                }
            }
    }

    @ViewBuilder
    func onDrag(if active: Bool, _ data: @escaping () -> NSItemProvider) -> some View {
        if active { onDrag(data) } else { self }
    }
}

/// The Home Screen wobble, each tile a little out of step with its neighbours.
private struct Jiggle: ViewModifier {
    let active: Bool
    let seed: Int

    func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([false, true]) { view, tilted in
                view.rotationEffect(.degrees(tilted ? 1.5 : -1.5))
            } animation: { _ in
                .easeInOut(duration: 0.12 + Double(seed % 4) * 0.013)
            }
        } else {
            content
        }
    }
}

/// Dragging over a Watchlist tile: titles and folders swap places, and a title held over a folder
/// goes into it when let go.
private struct SlotDrop: DropDelegate {
    let slot: ListSlot
    let list: MyList
    @Binding var dragging: ListSlot?
    @Binding var folderTarget: UUID?

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != slot else { return }
        if case .folder(let id) = slot, case .title = dragging {
            folderTarget = id
        } else {
            withAnimation(.snappy) { list.moveSlot(dragging, to: slot) }
        }
    }

    func dropExited(info: DropInfo) {
        if case .folder(let id) = slot, folderTarget == id { folderTarget = nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        if case .folder(let id) = slot, folderTarget == id, case .title(let title) = dragging {
            withAnimation(.snappy) { list.move(title, into: id) }
        }
        dragging = nil
        folderTarget = nil
        return true
    }
}

/// Dragging over a title inside a folder: they swap places.
private struct FolderItemDrop: DropDelegate {
    let folderID: UUID
    let itemID: String
    let list: MyList
    @Binding var dragging: String?

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != itemID else { return }
        withAnimation(.snappy) { list.moveInFolder(folderID, dragging, to: itemID) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
