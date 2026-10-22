import SwiftUI
import UIKit

extension EnvironmentValues {
    /// Pushes a title's details page; set by screens whose cards use `HoldMenuCard`.
    @Entry var openTitle: (@MainActor (MediaItem) -> Void)? = nil
    /// Starts playback; set by screens that can play (Home, a details page). Hold menus offer Play
    /// only where it's set.
    @Entry var playTitle: (@MainActor (PlaybackRequest) -> Void)? = nil
}

/// A media card with a hold menu (My List, trailer, share over a preview card) whose preview opens
/// the title when tapped. Built on UIKit's context-menu API because SwiftUI's `contextMenu` can't
/// react to taps on its preview. A normal tap also opens the title.
struct HoldMenuCard<Card: View>: UIViewRepresentable {
    let item: MediaItem
    /// Tapping the card or its preview plays instead of opening the details (Continue Watching).
    var tapPlays = false
    /// Adds a red Remove to the menu.
    var remove: (@MainActor () -> Void)?
    /// Remove from My List goes last, in red, rather than first (in a folder, where every title
    /// is on My List and removing is the odd one out).
    var removeFromListLast = false
    @ViewBuilder let card: () -> Card

    @Environment(MyList.self) private var myList
    @Environment(\.openURL) private var openURL
    @Environment(\.openTitle) private var openTitle
    @Environment(\.playTitle) private var playTitle

    init(item: MediaItem, tapPlays: Bool = false, remove: (@MainActor () -> Void)? = nil, removeFromListLast: Bool = false,
         @ViewBuilder card: @escaping () -> Card) {
        self.item = item
        self.tapPlays = tapPlays
        self.remove = remove
        self.removeFromListLast = removeFromListLast
        self.card = card
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: AnyView(card()))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        // Menu items take the source view's tint; keep them white rather than the accent colour.
        host.view.tintColor = .white
        host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        host.view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        host.view.isAccessibilityElement = true
        host.view.accessibilityLabel = item.title
        host.view.accessibilityTraits = .button
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = AnyView(card())
        view.accessibilityLabel = item.title
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: HoldMenuCard
        var host: UIHostingController<AnyView>?

        init(parent: HoldMenuCard) { self.parent = parent }

        private var item: MediaItem { parent.item }

        @objc func tapped() {
            if parent.tapPlays {
                play()
            } else {
                // The same soft tap as opening from the preview.
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                open()
            }
        }

        private func open() { parent.openTitle?(item) }

        private func play() {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            parent.playTitle?(.resuming(item))
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil) { [item] in
                let preview = UIHostingController(rootView: MediaPreview(item: item))
                preview.view.backgroundColor = .clear
                preview.preferredContentSize = preview.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
                return preview
            } actionProvider: { [weak self] _ in
                self?.menu()
            }
        }

        /// Tapping the preview (like WhatsApp or Safari): a soft tap, then the preview grows to fill the
        /// screen and becomes the details page. The page is pushed without its slide animation so the
        /// expanding preview flows straight into it.
        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
            animator: any UIContextMenuInteractionCommitAnimating
        ) {
            if parent.tapPlays {
                animator.preferredCommitStyle = .dismiss
                animator.addCompletion { [weak self] in self?.play() }
                return
            }
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            animator.preferredCommitStyle = .pop
            animator.addAnimations { [weak self] in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { self?.open() }
            }
        }

        /// Lift the card with the poster's rounded corners.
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
            let inList = parent.myList.contains(item)
            let toggle = UIAction(
                title: inList ? "Remove from My List" : "Add to My List",
                image: UIImage(systemName: inList ? "minus.circle" : "plus")
            ) { [weak self] _ in
                guard let self else { return }
                withAnimation { self.parent.myList.toggle(self.item) }
            }
            let seen = parent.myList.isWatched(item)
            let watched = UIAction(
                title: seen ? "Mark as Unwatched" : "Mark as Watched",
                image: UIImage(systemName: seen ? "arrow.uturn.backward.circle" : "checkmark.circle")
            ) { [weak self] _ in
                guard let self else { return }
                withAnimation { self.parent.myList.toggleWatched(self.item) }
            }
            let trailer = UIAction(title: "Play Trailer", image: UIImage(systemName: "play.rectangle")) { [weak self] _ in
                self?.playTrailer()
            }
            let share = UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            }
            var actions: [UIMenuElement] = []
            if parent.playTitle != nil {
                actions.append(UIAction(title: "Play", image: UIImage(systemName: "play.fill")) { [weak self] _ in
                    self?.play()
                })
            }
            // Cards that play on tap (Continue Watching) open the details from here instead.
            if parent.tapPlays {
                actions.append(UIAction(title: "Show Info", image: UIImage(systemName: "info")) { [weak self] _ in
                    self?.open()
                })
            }
            if parent.removeFromListLast, inList {
                actions += [watched, trailer, download(), share]
                actions.append(UIAction(title: "Remove from My List", image: UIImage(systemName: "minus.circle"),
                                        attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    withAnimation { self.parent.myList.toggle(self.item) }
                })
            } else {
                actions += [toggle, watched, trailer, download(), share]
            }
            if let remove = parent.remove {
                actions.append(UIAction(title: "Remove", image: UIImage(systemName: "xmark"), attributes: .destructive) { _ in
                    withAnimation(.smooth) { remove() }
                })
            }
            return UIMenu(children: actions)
        }

        /// A film downloads; a show downloads a whole season, one episode at a time. Its seasons are
        /// looked up as the menu opens: one is a plain item, several a Download submenu (like the
        /// player's Subtitles).
        private func download() -> UIMenuElement {
            let item = item
            let image = UIImage(systemName: "arrow.down")
            if item.mediaType == .tv {
                return UIDeferredMenuElement.uncached { completion in
                    Task { @MainActor in
                        let seasons = (try? await TMDB.details(item))?.seasons ?? []
                        let actions = seasons.map { season in
                            UIAction(title: seasons.count == 1 ? "Download Season" : season.name,
                                     image: seasons.count == 1 ? image : nil) { _ in
                                Self.downloadSeason(season.seasonNumber, of: item)
                            }
                        }
                        if actions.isEmpty {
                            completion([UIAction(title: "Download", image: image, attributes: .disabled) { _ in }])
                        } else if actions.count == 1 {
                            completion(actions)
                        } else {
                            completion([UIMenu(title: "Download", image: image, children: actions)])
                        }
                    }
                }
            }
            let request = PlaybackRequest(item: item)
            if let record = DownloadManager.shared.record(for: request), record.state != .failed {
                let saved = record.state == .completed
                return UIAction(title: saved ? "Downloaded" : "Downloading", image: UIImage(systemName: saved ? "checkmark" : "arrow.down"),
                                attributes: .disabled) { _ in }
            }
            return UIAction(title: "Download", image: image) { _ in
                if (try? DownloadManager.shared.enqueue(request, options: DownloadSettings.options)) != nil {
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }

        private static func downloadSeason(_ season: Int, of item: MediaItem) {
            Task {
                if await SeasonDownload.start(season, of: item) == nil {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                } else {
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                }
            }
        }

        /// Details are fetched on demand to find the trailer; buzzes if there isn't one.
        private func playTrailer() {
            let item = item, openURL = parent.openURL
            Task {
                if let url = try? await TMDB.details(item).trailerURL {
                    openURL(url)
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }

        private func share() {
            guard let source = host?.view, var presenter = source.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            let sheet = UIActivityViewController(activityItems: [item.shareURL], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = source
            presenter.present(sheet, animated: true)
        }
    }
}

/// The card shown above the hold menu: artwork with the title's logo on it, then metadata and synopsis.
struct MediaPreview: View {
    let item: MediaItem
    /// Artwork and logo, downloaded together; nil (shimmer) until both are ready.
    @State private var art: LoadedArt?

    init(item: MediaItem) {
        self.item = item
        _art = State(initialValue: LoadedArt.cachedCover(for: item, size: "w780"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed size: previews are sized from the ideal size, and a bare aspect ratio left the
            // card taller than its content, with a gap above the artwork.
            ZStack(alignment: .bottomLeading) {
                if let art {
                    Group {
                        if let artwork = art.artwork {
                            Image(uiImage: artwork).resizable().scaledToFill()
                        } else {
                            Color.velvetCard
                        }
                    }
                    .overlay {
                        // Soft shade so a white logo stays readable on bright artwork.
                        LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    }

                    LogoImage(logo: art.logo, maxWidth: 170, height: 56, alignment: .bottomLeading) {
                        Text(item.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .shadow(color: .black.opacity(0.4), radius: 8)
                    .padding(14)
                } else {
                    // Fade the placeholder's lower part into the card so the shimmer has no hard bottom edge.
                    Color.velvetCard.shimmer()
                        .mask {
                            LinearGradient(
                                stops: [.init(color: .black, location: 0.5), .init(color: .clear, location: 1)],
                                startPoint: .top, endPoint: .bottom
                            )
                        }
                }
            }
            .frame(width: 320, height: 180)
            .clipped()
            .task {
                guard art == nil else { return }
                let meta = try? await TMDB.heroArt(for: item)
                let loaded = await LoadedArt.load(artwork: TMDB.image(CoverChoice.backdrop(for: item), size: "w780"), logo: meta?.logo)
                withAnimation(.easeOut(duration: 0.25)) { art = loaded }
            }

            VStack(alignment: .leading, spacing: 6) {
                MetadataLine(parts: [item.year, item.mediaType.label].compactMap { $0 } + item.genreNames.prefix(1), rating: IMDb.shared.rating(for: item))
                    .font(.caption)
                    .loadsIMDbRating(for: item)
                    // One line: a long genre ("Sci-Fi & Fantasy") truncates instead of wrapping.
                    .lineLimit(1)
                if !item.overview.isEmpty {
                    Text(item.overview)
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


/// A Downloads page row (a film, or a show's saved episodes) with a hold menu over a preview of the
/// title: tapping the row or its preview opens it (plays the film, shows the episodes). UIKit's
/// menu rather than SwiftUI's `contextMenu`, which adds an Ask Siri item and can't open on a tap
/// of its preview.
struct DownloadHoldCard<Card: View, Preview: View>: UIViewRepresentable {
    let title: String
    let open: @MainActor () -> Void
    /// Built as the menu opens, so it fits the download's state at that moment.
    let menu: @MainActor () -> [UIMenuElement]
    @ViewBuilder let card: () -> Card
    @ViewBuilder let preview: () -> Preview

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: AnyView(card()))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.tintColor = .white
        host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        host.view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        host.view.isAccessibilityElement = true
        host.view.accessibilityLabel = title
        host.view.accessibilityTraits = .button
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = AnyView(card())
        view.accessibilityLabel = title
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: DownloadHoldCard
        var host: UIHostingController<AnyView>?

        init(parent: DownloadHoldCard) { self.parent = parent }

        @objc func tapped() {
            parent.open()
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            let content = AnyView(parent.preview())
            return UIContextMenuConfiguration(identifier: nil) {
                let preview = UIHostingController(rootView: content)
                preview.view.backgroundColor = .clear
                preview.preferredContentSize = preview.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
                return preview
            } actionProvider: { [weak self] _ in
                UIMenu(children: self?.parent.menu() ?? [])
            }
        }

        /// Tapping the preview opens the title, as tapping the row does.
        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
            animator: any UIContextMenuInteractionCommitAnimating
        ) {
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in self?.parent.open() }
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
            targetedPreview(for: interaction, aboveList: true)
        }

        /// Closing, the preview shrinks back over the window rather than inside its list row,
        /// where the row below would cut off its lower part.
        private func targetedPreview(for interaction: UIContextMenuInteraction, aboveList: Bool = false) -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 6)
            if aboveList, let window = view.window {
                let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
                return UITargetedPreview(view: view, parameters: parameters, target: UIPreviewTarget(container: window, center: center))
            }
            return UITargetedPreview(view: view, parameters: parameters)
        }
    }
}

/// A cast member's card with a hold menu (View Profile, Share) over a preview of them; tapping the
/// card or the preview opens their page. Same UIKit context menu as `HoldMenuCard`.
/// An episode row with a hold menu: tapping it or its preview plays the episode, with a soft tap
/// felt either way.
struct EpisodeHoldCard<Card: View, Preview: View>: UIViewRepresentable {
    let title: String
    let shareURL: URL
    let play: @MainActor () -> Void
    /// Adds a red Delete Download to the menu (on the Downloads page).
    var delete: (@MainActor () -> Void)? = nil
    /// A soft tap felt when playing (the details page; not the Downloads page).
    var buzz = true
    @ViewBuilder let card: () -> Card
    @ViewBuilder let preview: () -> Preview

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: AnyView(card()))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.tintColor = .white
        host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        host.view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        host.view.isAccessibilityElement = true
        host.view.accessibilityLabel = title
        host.view.accessibilityTraits = .button
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = AnyView(card())
        view.accessibilityLabel = title
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: EpisodeHoldCard
        var host: UIHostingController<AnyView>?

        init(parent: EpisodeHoldCard) { self.parent = parent }

        @objc func tapped() {
            if parent.buzz { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
            parent.play()
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            let content = AnyView(parent.preview())
            return UIContextMenuConfiguration(identifier: nil) {
                let preview = UIHostingController(rootView: content)
                preview.view.backgroundColor = .clear
                preview.preferredContentSize = preview.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
                return preview
            } actionProvider: { [weak self] _ in
                self?.menu()
            }
        }

        /// Tapping the preview plays the episode, as tapping the row does.
        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
            animator: any UIContextMenuInteractionCommitAnimating
        ) {
            if parent.buzz { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in self?.parent.play() }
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
            targetedPreview(for: interaction, aboveList: true)
        }

        /// Closing, the preview shrinks back over the window rather than inside its list row,
        /// where the row below would cut off its lower part.
        private func targetedPreview(for interaction: UIContextMenuInteraction, aboveList: Bool = false) -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 6)
            if aboveList, let window = view.window {
                let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
                return UITargetedPreview(view: view, parameters: parameters, target: UIPreviewTarget(container: window, center: center))
            }
            return UITargetedPreview(view: view, parameters: parameters)
        }

        private func menu() -> UIMenu {
            let play = UIAction(title: "Play Episode", image: UIImage(systemName: "play.fill")) { [weak self] _ in
                self?.parent.play()
            }
            let share = UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            }
            var actions = [play, share]
            if let delete = parent.delete {
                actions.append(UIAction(title: "Delete Download", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    withAnimation { delete() }
                })
            }
            return UIMenu(children: actions)
        }

        private func share() {
            guard let source = host?.view, var presenter = source.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            let sheet = UIActivityViewController(activityItems: [parent.shareURL], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = source
            presenter.present(sheet, animated: true)
        }
    }
}

struct PersonHoldCard<Card: View>: UIViewRepresentable {
    let person: CastMember
    /// Corner radius of the card as it lifts.
    var cornerRadius: CGFloat = 12
    let open: @MainActor () -> Void
    @ViewBuilder let card: () -> Card

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: AnyView(card()))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        // Menu items take the source view's tint; keep them white rather than the accent colour.
        host.view.tintColor = .white
        host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        host.view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        host.view.isAccessibilityElement = true
        host.view.accessibilityLabel = person.name
        host.view.accessibilityTraits = .button
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = AnyView(card())
        view.accessibilityLabel = person.name
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: PersonHoldCard
        var host: UIHostingController<AnyView>?

        init(parent: PersonHoldCard) { self.parent = parent }

        @objc func tapped() { parent.open() }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            let person = parent.person
            return UIContextMenuConfiguration(identifier: nil) {
                let preview = UIHostingController(rootView: PersonPreview(person: person))
                preview.view.backgroundColor = .clear
                preview.preferredContentSize = preview.sizeThatFits(in: CGSize(width: 260, height: CGFloat.greatestFiniteMagnitude))
                return preview
            } actionProvider: { [weak self] _ in
                self?.menu()
            }
        }

        /// Tapping the preview grows it into the person's page, as with titles.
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
                withTransaction(transaction) { self?.parent.open() }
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
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: parent.cornerRadius)
            return UITargetedPreview(view: view, parameters: parameters)
        }

        private func menu() -> UIMenu {
            let profile = UIAction(title: "View Profile", image: UIImage(systemName: "person.crop.circle")) { [weak self] _ in
                self?.parent.open()
            }
            let share = UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            }
            return UIMenu(children: [profile, share])
        }

        private func share() {
            guard let source = host?.view, var presenter = source.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            let url = URL(string: "https://www.themoviedb.org/person/\(parent.person.id)")!
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = source
            presenter.present(sheet, animated: true)
        }
    }
}
