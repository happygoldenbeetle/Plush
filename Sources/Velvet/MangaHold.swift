import SwiftUI
import UIKit

/// Manga saved to My List (its Manga tab), newest first, kept between launches.
@MainActor @Observable
final class MangaShelf {
    static let shared = MangaShelf()
    private static let key = "VelvetMangaShelf"

    private(set) var items: [Manga]

    private init() {
        items = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Manga].self, from: $0) } ?? []
    }

    func contains(_ manga: Manga) -> Bool { items.contains { $0.id == manga.id } }

    func toggle(_ manga: Manga) {
        if contains(manga) {
            items.removeAll { $0.id == manga.id }
        } else {
            items.insert(manga, at: 0)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }
}

extension EnvironmentValues {
    /// Pushes a manga's page; set by screens whose cards use `MangaHoldCard`.
    @Entry var openManga: (@MainActor (Manga) -> Void)? = nil
}

/// The chapter open in the reader, over every tab; each Read sets it.
@MainActor
@Observable
final class MangaReading {
    static let shared = MangaReading()
    var chapter: ReaderChapter?

    /// For now every Read opens the sample comic, until a source is connected.
    static func read(_ manga: Manga) {
        shared.chapter = SampleComic.chapter()
    }
}

/// Pepper&Carrot by David Revoy (CC BY 4.0, peppercarrot.com), a free comic with plain page
/// addresses: what every Read opens while the reader is worked on. Three episodes, one after
/// another, so Next Chapter has somewhere to go.
enum SampleComic {
    private static let episodes: [(number: Int, folder: String, name: String, pages: Int)] = [
        (2, "ep02_Rainbow-potions", "Rainbow Potions", 7),
        (3, "ep03_The-secret-ingredients", "The Secret Ingredients", 9),
        (6, "ep06_The-Potion-Contest", "The Potion Contest", 11),
    ]

    static func chapter(_ index: Int = 0) -> ReaderChapter {
        let episode = episodes[index]
        let number = String(format: "%02d", episode.number)
        let urls = (0..<episode.pages).compactMap { page in
            URL(string: "https://www.peppercarrot.com/0_sources/\(episode.folder)/low-res/en_Pepper-and-Carrot_by-David-Revoy_E\(number)P\(String(format: "%02d", page)).jpg")
        }
        let following = index + 1 < episodes.count ? index + 1 : nil
        return ReaderChapter(
            id: "sample-\(number)",
            title: "Episode \(episode.number): \(episode.name)",
            subtitle: "Pepper&Carrot by David Revoy (CC BY)",
            pages: { _ in urls },
            next: following.map { following in { @Sendable in chapter(following) } }
        )
    }
}

/// A manga's cover with Home's hold menu: tap it (or its preview) to open its page, hold it for a
/// preview with Read, My List and Share. UIKit's menu, as `HoldMenuCard`, since SwiftUI's can't
/// open on a tap of its preview.
struct MangaHoldCard<Card: View>: UIViewRepresentable {
    let manga: Manga
    /// Adds a red Remove to the menu.
    var remove: (@MainActor () -> Void)?
    @ViewBuilder let card: () -> Card

    @Environment(\.openManga) private var openManga

    init(manga: Manga, remove: (@MainActor () -> Void)? = nil, @ViewBuilder card: @escaping () -> Card) {
        self.manga = manga
        self.remove = remove
        self.card = card
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: AnyView(card()))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.tintColor = .white
        host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        host.view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        host.view.isAccessibilityElement = true
        host.view.accessibilityLabel = manga.title
        host.view.accessibilityTraits = .button
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = AnyView(card())
        view.accessibilityLabel = manga.title
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: MangaHoldCard
        var host: UIHostingController<AnyView>?

        init(parent: MangaHoldCard) { self.parent = parent }

        private var manga: Manga { parent.manga }

        @objc func tapped() {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            open()
        }

        private func open() { parent.openManga?(manga) }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil) { [manga] in
                let preview = UIHostingController(rootView: MangaPreview(manga: manga))
                preview.view.backgroundColor = .clear
                preview.preferredContentSize = preview.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
                return preview
            } actionProvider: { [weak self] _ in
                self?.menu()
            }
        }

        /// Tapping the preview grows it into the manga's page, as on Home.
        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
            animator: any UIContextMenuInteractionCommitAnimating
        ) {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            animator.preferredCommitStyle = .pop
            animator.addAnimations { [weak self] in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { self?.open() }
            }
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configuration: UIContextMenuConfiguration,
            highlightPreviewForItemWithIdentifier identifier: any NSCopying
        ) -> UITargetedPreview? {
            targetedPreview(for: interaction)
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configuration: UIContextMenuConfiguration,
            dismissalPreviewForItemWithIdentifier identifier: any NSCopying
        ) -> UITargetedPreview? {
            targetedPreview(for: interaction)
        }

        private func targetedPreview(for interaction: UIContextMenuInteraction) -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 8)
            return UITargetedPreview(view: view, parameters: parameters)
        }

        private func menu() -> UIMenu {
            let shelf = MangaShelf.shared
            let saved = shelf.contains(manga)
            let read = UIAction(title: "Read", image: UIImage(systemName: "book.fill")) { [weak self] _ in
                guard let self else { return }
                MangaReading.read(manga)
            }
            let toggle = UIAction(
                title: saved ? "Remove from My List" : "Add to My List",
                image: UIImage(systemName: saved ? "minus.circle" : "plus")
            ) { [weak self] _ in
                guard let self else { return }
                withAnimation { shelf.toggle(self.manga) }
            }
            let share = UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            }
            var actions: [UIMenuElement] = [read, toggle, share]
            if let remove = parent.remove {
                actions.append(UIAction(title: "Remove", image: UIImage(systemName: "xmark"), attributes: .destructive) { _ in
                    withAnimation(.smooth) { remove() }
                })
            }
            return UIMenu(children: actions)
        }

        private func share() {
            guard let source = host?.view, var presenter = source.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            let sheet = UIActivityViewController(activityItems: [manga.shareURL], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = source
            presenter.present(sheet, animated: true)
        }
    }
}

/// The card above a manga's hold menu, as Home's `MediaPreview`: its banner (or the top of its
/// cover) with the name on it, then its details and synopsis.
struct MangaPreview: View {
    let manga: Manga

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: manga.banner ?? manga.art ?? manga.cover)
                    .frame(width: 320, height: 180, alignment: .top)
                    .clipped()
                    .overlay {
                        // Soft shade so the name stays readable on bright artwork.
                        LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                    }
                Text(manga.title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.4), radius: 8)
                    .padding(14)
            }
            .frame(width: 320, height: 180)
            .clipped()

            VStack(alignment: .leading, spacing: 6) {
                MetadataLine(parts: [manga.year.map(String.init), manga.kindLabel].compactMap { $0 } + manga.genres.prefix(1),
                             rating: manga.rating)
                    .font(.caption)
                    .lineLimit(1)
                if let synopsis = manga.synopsis {
                    Text(synopsis)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(4)
                }
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Color.velvetCard)
        .environment(\.colorScheme, .dark)
    }
}
