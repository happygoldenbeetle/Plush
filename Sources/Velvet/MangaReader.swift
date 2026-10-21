import ImageIO
import SwiftUI
import UIKit

/// A chapter for the reader: its pages' pictures in reading order. The reader doesn't know or care
/// where they come from (files, a server); whatever supplies them makes one of these.
struct ReaderChapter: Identifiable, Sendable {
    /// Stable between launches: where the reader left off is kept under it.
    let id: String
    /// "Chapter 12".
    let title: String
    /// The manga's name, under the chapter's.
    let subtitle: String?
    /// The pages' pictures, in order. Asked again with `refresh` true when a picture won't load,
    /// for sources whose addresses expire.
    let pages: @Sendable (_ refresh: Bool) async throws -> [URL]
    /// The chapter after this one, offered on the last page; nil when there isn't one.
    var next: (@Sendable () async throws -> ReaderChapter?)? = nil
}

/// Where each chapter was left off, and which were read to the end, kept between launches.
@MainActor
enum ReaderProgress {
    private static let pagesKey = "VelvetReaderPages"
    private static let finishedKey = "VelvetReaderFinished"

    /// The page (from 0) the chapter was left on.
    static func page(for chapterID: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: pagesKey) as? [String: Int])?[chapterID]
    }

    static func isFinished(_ chapterID: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: finishedKey)?.contains(chapterID) == true
    }

    fileprivate static func save(page: Int, for chapterID: String) {
        var pages = UserDefaults.standard.dictionary(forKey: pagesKey) as? [String: Int] ?? [:]
        pages[chapterID] = page
        UserDefaults.standard.set(pages, forKey: pagesKey)
    }

    fileprivate static func finish(_ chapterID: String) {
        var finished = UserDefaults.standard.stringArray(forKey: finishedKey) ?? []
        guard !finished.contains(chapterID) else { return }
        finished.append(chapterID)
        UserDefaults.standard.set(finished, forKey: finishedKey)
    }
}

/// A chapter, read a page at a time with Books' page curl: right to left as manga is printed
/// (left to right as an option), pinch or double-tap to zoom, tap the sides to turn, tap the
/// middle for the controls. Show it full screen:
/// `.fullScreenCover(item: $chapter) { MangaReaderView(chapter: $0) }`.
struct MangaReaderView: View {
    @State private var model: ReaderModel
    @State private var chrome = true
    @AppStorage("VelvetReaderLeftToRight") private var leftToRight = false
    @Environment(\.dismiss) private var dismiss

    init(chapter: ReaderChapter) {
        _model = State(initialValue: ReaderModel(chapter: chapter))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.state {
            case .loading:
                ProgressView().tint(.white)
            case .failed(let message):
                ErrorState(message: message) { await model.load() }
            case .ready:
                PageCurlReader(model: model, rightToLeft: !leftToRight,
                               toggleChrome: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                               close: { dismiss() })
                    // A new book when the direction changes, so the pages are laid out again.
                    .id("\(model.chapter.id)-\(leftToRight)")
                    .ignoresSafeArea()
            }
            if chrome || model.state != .ready {
                controls
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!chrome)
        .persistentSystemOverlays(chrome ? .automatic : .hidden)
        .environment(\.colorScheme, .dark)
        .task(id: model.chapter.id) { await model.load() }
    }

    // MARK: Controls

    private var controls: some View {
        VStack {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Close")

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.chapter.title)
                        .font(.headline)
                    if let subtitle = model.chapter.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)

                Menu {
                    Picker("Reading Direction", selection: $leftToRight) {
                        Label("Right to Left", systemImage: "arrow.left").tag(false)
                        Label("Left to Right", systemImage: "arrow.right").tag(true)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Reading Direction")
            }
            .padding(.horizontal)

            Spacer()

            if model.state == .ready, model.urls.count > 1 {
                scrubber
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
        }
        .foregroundStyle(.white)
    }

    /// The page slider, running the way the pages do.
    private var scrubber: some View {
        let last = model.urls.count - 1
        return HStack(spacing: 14) {
            Slider(value: Binding(
                get: { Double(min(model.page, last)) },
                set: { model.page = Int($0.rounded()) }
            ), in: 0...Double(last), step: 1)
            .environment(\.layoutDirection, leftToRight ? .leftToRight : .rightToLeft)
            .tint(.white)

            Text(model.page > last ? "End" : "\(model.page + 1) / \(model.urls.count)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .frame(minWidth: 56, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }
}

/// The open chapter: its pages' addresses and which one is showing.
@MainActor
@Observable
final class ReaderModel {
    enum State: Equatable { case loading, failed(String), ready }

    private(set) var chapter: ReaderChapter
    private(set) var state = State.loading
    private(set) var urls: [URL] = []
    /// The page showing, from 0; `urls.count` is the end-of-chapter page.
    var page = 0 {
        didSet {
            guard page != oldValue, state == .ready else { return }
            if page >= urls.count {
                ReaderProgress.finish(chapter.id)
            } else {
                ReaderProgress.save(page: page, for: chapter.id)
            }
        }
    }
    private var refreshing: Task<[URL]?, Never>?
    private var lastRefresh: Date?

    init(chapter: ReaderChapter) { self.chapter = chapter }

    func load() async {
        state = .loading
        do {
            let found = try await chapter.pages(false)
            guard !found.isEmpty else {
                state = .failed("This chapter has no pages.")
                return
            }
            urls = found
            // Back where it was left, unless it was read to the end.
            let saved = ReaderProgress.isFinished(chapter.id) ? 0 : ReaderProgress.page(for: chapter.id) ?? 0
            page = min(saved, found.count - 1)
            state = .ready
        } catch is CancellationError {
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The next chapter, in place of this one.
    func goToNext() async -> Bool {
        guard let next = chapter.next else { return false }
        state = .loading
        do {
            guard let chapter = try await next() else { return false }
            self.chapter = chapter
            await load()
        } catch {
            state = .failed(error.localizedDescription)
        }
        return true
    }

    /// A newer address for a page whose picture wouldn't load, asking the source once for all the
    /// pages that fail together (and not again for a little while).
    func freshURL(at index: Int, replacing old: URL) async -> URL? {
        guard urls.indices.contains(index) else { return nil }
        if urls[index] != old { return urls[index] }
        if refreshing == nil {
            if let lastRefresh, Date.now.timeIntervalSince(lastRefresh) < 20 { return nil }
            let pages = chapter.pages
            refreshing = Task { try? await pages(true) }
        }
        let fresh = await refreshing?.value
        refreshing = nil
        lastRefresh = .now
        // Only the same pages, so the book's page numbers still hold.
        if let fresh, fresh.count == urls.count { urls = fresh }
        return urls.indices.contains(index) && urls[index] != old ? urls[index] : nil
    }
}

// MARK: - Page curl

/// The pages in UIKit's page-curl book, as Apple Books turns them. Right to left, the book is
/// reversed: the next page is "before" this one, so it curls in from the left.
private struct PageCurlReader: UIViewControllerRepresentable {
    let model: ReaderModel
    let rightToLeft: Bool
    let toggleChrome: () -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal,
                                         options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue])
        pager.isDoubleSided = false
        pager.view.backgroundColor = .black
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        // The pages' own taps turn them, so the middle can show the controls instead.
        for gesture in pager.gestureRecognizers where gesture is UITapGestureRecognizer {
            gesture.isEnabled = false
        }
        context.coordinator.pager = pager
        context.coordinator.show(model.page, animated: false)
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        // Moved with the slider.
        if model.page != context.coordinator.shown, !context.coordinator.turning {
            context.coordinator.show(model.page, animated: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlReader
        weak var pager: UIPageViewController?
        private(set) var shown = -1
        private(set) var turning = false

        init(parent: PageCurlReader) { self.parent = parent }

        private var model: ReaderModel { parent.model }

        /// A page, or the end of the chapter just after the last one.
        func controller(at index: Int) -> UIViewController? {
            if model.urls.indices.contains(index) {
                let page = ReaderPageController(index: index, model: model)
                page.onTap = { [weak self] point, width in self?.tapped(at: point, width: width) }
                page.onZoom = { [weak self] zoomed in self?.zoomed(zoomed) }
                return page
            }
            guard index == model.urls.count else { return nil }
            return ReaderEndController(index: index, card: ReaderEndCard(
                chapter: model.chapter,
                next: model.chapter.next == nil ? nil : { [weak self] in
                    guard let self else { return }
                    Task { if await !self.model.goToNext() { self.parent.close() } }
                },
                close: { [weak self] in self?.parent.close() }
            ))
        }

        func show(_ index: Int, animated: Bool, forward: Bool = true) {
            guard let pager, let page = controller(at: index) else { return }
            shown = index
            turning = animated
            pager.setViewControllers([page], direction: forward ? .forward : .reverse, animated: animated) { [weak self] _ in
                self?.turning = false
            }
            prefetch(around: index)
        }

        /// The next or previous page, by a tap at the side.
        private func turn(next: Bool) {
            guard !turning else { return }
            let target = shown + (next ? 1 : -1)
            guard target >= 0, target <= model.urls.count else { return }
            // Forward curls the right edge over; right to left, the next page comes from the left.
            show(target, animated: true, forward: next != parent.rightToLeft)
            model.page = target
        }

        private func tapped(at point: CGPoint, width: CGFloat) {
            switch point.x / max(width, 1) {
            case ..<0.3: turn(next: parent.rightToLeft)
            case 0.7...: turn(next: !parent.rightToLeft)
            default: parent.toggleChrome()
            }
        }

        /// A zoomed page pans instead of turning.
        private func zoomed(_ zoomed: Bool) {
            for gesture in pager?.gestureRecognizers ?? [] where gesture is UIPanGestureRecognizer {
                gesture.isEnabled = !zoomed
            }
        }

        /// The pages either side load ahead, so turning finds them ready.
        private func prefetch(around index: Int) {
            for neighbour in [index + 1, index + 2, index - 1] where model.urls.indices.contains(neighbour) {
                let url = model.urls[neighbour]
                Task { _ = try? await ReaderImages.shared.image(url) }
            }
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let index = (viewController as? ReaderIndexed)?.index else { return nil }
            return controller(at: parent.rightToLeft ? index + 1 : index - 1)
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let index = (viewController as? ReaderIndexed)?.index else { return nil }
            return controller(at: parent.rightToLeft ? index - 1 : index + 1)
        }

        func pageViewController(_ pager: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            turning = true
        }

        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            turning = false
            guard completed, let index = (pager.viewControllers?.first as? ReaderIndexed)?.index else { return }
            shown = index
            model.page = index
            prefetch(around: index)
        }
    }
}

/// A page of the book, knowing which.
@MainActor
private protocol ReaderIndexed: UIViewController {
    var index: Int { get }
}

/// One page's picture, fitted to the screen, zoomed with a pinch or a double tap.
private final class ReaderPageController: UIViewController, ReaderIndexed, UIScrollViewDelegate {
    let index: Int
    private let model: ReaderModel
    var onTap: ((CGPoint, CGFloat) -> Void)?
    var onZoom: ((Bool) -> Void)?

    private let scroll = UIScrollView()
    private let picture = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retry = UIButton(configuration: .gray())
    private var loading: Task<Void, Never>?

    init(index: Int, model: ReaderModel) {
        self.index = index
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { loading?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        // Unzoomed, a drag turns the page rather than nudging the picture.
        scroll.panGestureRecognizer.isEnabled = false
        view.addSubview(scroll)

        picture.frame = scroll.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.contentMode = .scaleAspectFit
        picture.isAccessibilityElement = true
        picture.accessibilityLabel = "Page \(index + 1)"
        scroll.addSubview(picture)

        spinner.color = .white
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        view.addSubview(spinner)

        retry.configuration?.title = "Try Again"
        retry.configuration?.image = UIImage(systemName: "arrow.clockwise")
        retry.configuration?.imagePadding = 6
        retry.configuration?.cornerStyle = .capsule
        retry.tintColor = .white
        retry.isHidden = true
        retry.addAction(UIAction { [weak self] _ in self?.load() }, for: .primaryActionTriggered)
        retry.sizeToFit()
        retry.center = spinner.center
        retry.autoresizingMask = spinner.autoresizingMask
        view.addSubview(retry)

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: double)
        scroll.addGestureRecognizer(single)

        load()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Turned away from: back to the whole page for next time.
        if scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: false) }
    }

    private func load() {
        guard model.urls.indices.contains(index) else { return }
        retry.isHidden = true
        spinner.startAnimating()
        let url = model.urls[index]
        loading?.cancel()
        loading = Task { [weak self] in
            var image = try? await ReaderImages.shared.image(url)
            // An address that's expired: ask the source for new ones, once.
            if image == nil, !Task.isCancelled, let self, let fresh = await self.model.freshURL(at: self.index, replacing: url) {
                image = try? await ReaderImages.shared.image(fresh)
            }
            guard let self, !Task.isCancelled else { return }
            spinner.stopAnimating()
            if let image {
                UIView.transition(with: picture, duration: 0.2, options: .transitionCrossDissolve) { self.picture.image = image }
            } else {
                retry.isHidden = false
            }
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        onTap?(gesture.location(in: view), view.bounds.width)
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: picture)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let zoomed = scrollView.zoomScale > 1.01
        guard zoomed != scroll.panGestureRecognizer.isEnabled else { return }
        scroll.panGestureRecognizer.isEnabled = zoomed
        onZoom?(zoomed)
    }
}

/// The page after the last: the chapter's done, and the next one if there is.
private final class ReaderEndController: UIHostingController<ReaderEndCard>, ReaderIndexed {
    let index: Int

    init(index: Int, card: ReaderEndCard) {
        self.index = index
        super.init(rootView: card)
        view.backgroundColor = .black
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private struct ReaderEndCard: View {
    let chapter: ReaderChapter
    let next: (() -> Void)?
    let close: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "book.closed.fill")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                Text("End of \(chapter.title)")
                    .font(.title3.weight(.bold))
                if let subtitle = chapter.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)

            VStack(spacing: 10) {
                if let next {
                    Button(action: next) {
                        Label("Next Chapter", systemImage: "book.fill")
                            .font(.headline)
                            .foregroundStyle(.black)
                            .frame(maxWidth: 260)
                            .frame(height: 50)
                            .background(.white, in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
                Button(action: close) {
                    Text("Close")
                        .font(.headline)
                        .frame(maxWidth: 260)
                        .frame(height: 50)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .padding(.top, 8)
        }
        .padding(32)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Pictures

/// The reader's pictures: downloaded and decoded at screen size, a few kept in memory around the
/// page being read, and nothing kept on disk (pages are big, and some sources' addresses expire).
actor ReaderImages {
    static let shared = ReaderImages()

    enum Failure: LocalizedError {
        case unavailable(Int)
        case undecodable

        var errorDescription: String? {
            switch self {
            case .unavailable(let status): "This page couldn't be loaded (\(status))."
            case .undecodable: "This page isn't a picture."
            }
        }
    }

    private let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 8
        return cache
    }()
    private var inFlight: [URL: Task<UIImage, any Error>] = [:]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    /// Big enough to zoom into on any iPhone, small enough that a chapter doesn't fill memory.
    private static let maxPixel = 3000

    func image(_ url: URL) async throws -> UIImage {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        if let running = inFlight[url] { return try await running.value }
        let task = Task.detached(priority: .userInitiated) { () throws -> UIImage in
            let (data, response) = try await Self.session.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw Failure.unavailable(http.statusCode)
            }
            guard let image = Self.decode(data) else { throw Failure.undecodable }
            return image
        }
        inFlight[url] = task
        defer { inFlight[url] = nil }
        let image = try await task.value
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    private static func decode(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image)
    }
}
