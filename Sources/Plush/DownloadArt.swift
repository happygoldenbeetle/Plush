import UIKit
import SwiftDraw

/// The pictures for downloaded titles (each cover's backdrop and logo, and the episodes' stills),
/// saved for good in Application Support and read into memory at launch. Without this, Downloads
/// depended on the image cache, which iOS can empty at any time, and a cover first waited on TMDB
/// to find its logo, so rows shimmered on opening the tab (or stayed blank offline).
@MainActor enum DownloadArt {
    private struct Saved: Codable {
        /// Each downloaded title's logo (nil: it has none), so its cover needn't ask TMDB.
        var logos: [String: SavedLogo?] = [:]
        /// Each downloaded title's picture addresses, so they go when the title is deleted.
        var pictures: [String: [URL]] = [:]
    }

    private struct SavedLogo: Codable {
        let svg: URL?
        let png: URL?
    }

    private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "DownloadArt", directoryHint: .isDirectory)
    private static var manifest: URL { folder.appending(path: "saved.json") }
    private static var saved = Saved()
    private static var saving = false

    /// A picture's file: its TMDB size and name ("w780-abc.jpg").
    private static func file(for url: URL) -> URL {
        folder.appending(path: url.pathComponents.suffix(2).joined(separator: "-"))
    }

    /// Reads the saved logos and pictures into memory, so covers show on their first frame.
    static func preload() async {
        guard let data = try? Data(contentsOf: manifest), let restored = try? JSONDecoder().decode(Saved.self, from: data)
        else { return }
        saved = restored
        for (id, logo) in restored.logos {
            LogoChoice.remember(id: id, logo.map { LogoArt(svg: $0.svg, png: $0.png) })
        }
        let urls = restored.pictures.values.flatMap { $0 }.map { ($0, file(for: $0)) }
        await Task.detached(priority: .userInitiated) {
            for (url, file) in urls {
                guard let data = try? Data(contentsOf: file) else { continue }
                remember(data, for: url)
            }
        }.value
    }

    /// Saves what's missing for these downloads (with episode details where known) and drops the
    /// pictures of titles no longer downloaded.
    static func save(for records: [DownloadRecord], episodes: [String: [String: String]] = EpisodeStills.saved) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        var wanted: [String: [URL]] = [:]
        var items: [String: MediaItem] = [:]
        for record in records where record.state != .cancelled {
            items[record.item.id] = record.item
            if let still = episodes[EpisodeStills.key(record)]?["still"], let url = TMDB.image(still, size: "w300") {
                wanted[record.item.id, default: []].append(url)
            }
        }
        for (id, item) in items {
            let logo: LogoArt?
            if let known = saved.logos[id] {
                logo = known.map { LogoArt(svg: $0.svg, png: $0.png) }
            } else {
                var found = LogoChoice.known(for: item)
                if found == nil, let art = try? await TMDB.heroArt(for: item) { found = .some(art.logo) }
                // Offline: try again next time.
                guard let found else { continue }
                logo = found
                saved.logos[id] = .some(found.map { SavedLogo(svg: $0.svg, png: $0.png) })
            }
            wanted[id, default: []] += [TMDB.image(CoverChoice.backdrop(for: item), size: "w780"), logo?.png, logo?.svg].compactMap { $0 }
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (id, urls) in wanted {
            for url in urls where !(saved.pictures[id] ?? []).contains(url) {
                guard let data = await ImageLoader.fetch(url) else { continue }
                let file = file(for: url)
                await Task.detached(priority: .utility) {
                    try? data.write(to: file, options: .atomic)
                    remember(data, for: url)
                }.value
                saved.pictures[id, default: []].append(url)
            }
        }
        // Deleted titles' pictures go with them.
        for id in saved.pictures.keys where items[id] == nil {
            for url in saved.pictures[id] ?? [] { try? FileManager.default.removeItem(at: file(for: url)) }
            saved.pictures[id] = nil
            saved.logos[id] = nil
        }
        for id in saved.logos.keys where items[id] == nil { saved.logos[id] = nil }
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: manifest, options: .atomic) }
    }

    /// Decodes a picture into the in-memory caches, under the address the views ask for.
    private nonisolated static func remember(_ data: Data, for url: URL) {
        if url.pathExtension.lowercased() == "svg" {
            if SVGCache.svg(for: url) == nil, let svg = SVG(data: data) { SVGCache.insert(svg, for: url) }
        } else if ImageCache.image(for: url) == nil, let image = ImageLoader.decode(data, maxPixel: nil) {
            ImageCache.insert(image, for: url)
        }
    }
}
