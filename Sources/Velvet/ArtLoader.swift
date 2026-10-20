import SwiftUI
import UIKit
import SwiftDraw
import ImageIO
import os

/// A title's logo, already downloaded and ready to draw.
enum LoadedLogo {
    case png(UIImage)
    case svg(SVG)
}

/// Artwork and logo downloaded together, so they appear at the same moment and read as one image
/// (with separate `AsyncImage`s the artwork usually showed up first and the logo popped in after).
struct LoadedArt {
    let artwork: UIImage?
    let logo: LoadedLogo?

    /// Fetches both in parallel and decodes them ready for display. The PNG logo is preferred; the
    /// SVG is only used when there's no PNG or it fails. Everything goes through the image caches,
    /// so art seen before (on Home, in a preview) comes straight from memory or disk.
    @MainActor
    static func load(artwork: URL?, logo: LogoArt?) async -> LoadedArt {
        async let art = image(artwork)
        async let png = image(logo?.png)
        let loadedArt = await art

        var loadedLogo: LoadedLogo?
        if let png = await png {
            loadedLogo = .png(png)
        } else if let svg = await svg(logo?.svg) {
            loadedLogo = .svg(svg)
        }
        return LoadedArt(artwork: loadedArt, logo: loadedLogo)
    }

    /// The same art, if every part of it is already decoded in memory; lets a view show it on its
    /// first frame instead of a shimmer. Nil when anything is missing.
    static func cached(artwork: URL?, logo: LogoArt?) -> LoadedArt? {
        guard let artwork, let image = ImageCache.image(for: artwork) else { return nil }
        guard let logo else { return LoadedArt(artwork: image, logo: nil) }
        if let png = logo.png.flatMap(ImageCache.image) { return LoadedArt(artwork: image, logo: .png(png)) }
        if let svg = logo.svg.flatMap(SVGCache.svg) { return LoadedArt(artwork: image, logo: .svg(svg)) }
        return nil
    }

    /// A title's cover (the same backdrop and logo as everywhere else) if it's all in memory already.
    /// Only once the logo has been looked up, since until then it isn't known whether there is one.
    static func cachedCover(for item: MediaItem, size: String, fallback: URL? = nil) -> LoadedArt? {
        guard case let .some(logo) = LogoChoice.known(for: item) else { return nil }
        return cached(artwork: TMDB.image(CoverChoice.backdrop(for: item), size: size) ?? fallback, logo: logo)
    }

    /// One image, downloaded (or read from the disk cache) and decoded, served from memory when
    /// it's been loaded before. `maxPixel` shrinks it while decoding, for small uses of big
    /// pictures; such copies are cached under their own key.
    static func image(_ url: URL?, maxPixel: Int? = nil) async -> UIImage? {
        guard let url else { return nil }
        let key = maxPixel.flatMap { URL(string: url.absoluteString + "#\($0)") } ?? url
        if let cached = ImageCache.image(for: key) { return cached }
        return await ImageLoader.shared.image(url, key: key, maxPixel: maxPixel)
    }

    private static func svg(_ url: URL?) async -> SVG? {
        guard let url else { return nil }
        if let cached = SVGCache.svg(for: url) { return cached }
        guard let data = await ImageLoader.fetch(url), let svg = SVG(data: data) else { return nil }
        SVGCache.insert(svg, for: url)
        return svg
    }
}

/// Downloads and decodes images, once each: when several views ask for the same picture at the
/// same moment (the hero, a preview and the details page often do), they share one download.
actor ImageLoader {
    static let shared = ImageLoader()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]

    /// Pictures go through their own session: TMDB image addresses never change, so a copy on disk
    /// is used without asking the server again, and nothing is held in memory twice (decoded
    /// images live in `ImageCache`). The disk copy is what makes images instant after a relaunch.
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Images", directoryHint: .isDirectory)
        config.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 400 * 1024 * 1024, directory: folder)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    func image(_ url: URL, key: URL, maxPixel: Int?) async -> UIImage? {
        if let cached = ImageCache.image(for: key) { return cached }
        if let running = inFlight[key] { return await running.value }
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = await Self.fetch(url), let image = Self.decode(data, maxPixel: maxPixel) else { return nil }
            ImageCache.insert(image, for: key)
            return image
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        return image
    }

    static func fetch(_ url: URL) async -> Data? {
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 200 == 200
        else { return nil }
        return data
    }

    /// Decodes up front (off the main thread), so drawing it later doesn't hitch, optionally
    /// shrinking it to `maxPixel` on its longer side as it's read.
    private static func decode(_ data: Data, maxPixel: Int?) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if let maxPixel { options[kCGImageSourceThumbnailMaxPixelSize] = maxPixel }
        else if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int {
            // Full size: the thumbnail call with the image's own size decodes it in one go.
            options[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Draws a loaded logo scaled to fit; shows `fallback` (the title text) when there's no logo.
struct LogoImage<Fallback: View>: View {
    let logo: LoadedLogo?
    var maxWidth: CGFloat
    var height: CGFloat
    var alignment: Alignment
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        switch logo {
        case .png(let image):
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: maxWidth, maxHeight: height, alignment: alignment)
        case .svg(let svg):
            SVGView(svg: svg)
                .resizable()
                .aspectRatio(svg.size, contentMode: .fit)
                .frame(maxWidth: maxWidth, maxHeight: height, alignment: alignment)
        case nil:
            fallback()
        }
    }
}

/// Decoded images kept in memory. Lazy rows throw away cards that scroll off screen; with this, a
/// card that's been shown before draws its image instantly. Kept to about 60 MB (a few hundred
/// posters): anything evicted comes back from the disk cache in a few milliseconds. NSCache also
/// empties itself under memory pressure.
enum ImageCache {
    // NSCache is thread-safe.
    nonisolated(unsafe) private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 60 * 1024 * 1024
        cache.countLimit = 300
        return cache
    }()

    static func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func insert(_ image: UIImage, for url: URL) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.scale * image.size.height * image.scale) * 4
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }

    static func removeAll() { cache.removeAllObjects() }
}

/// Parsed SVG logos (used when a title has no PNG logo), so they aren't fetched and parsed again.
enum SVGCache {
    private final class Box: @unchecked Sendable {
        let svg: SVG
        init(_ svg: SVG) { self.svg = svg }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 50
        return cache
    }()

    static func svg(for url: URL) -> SVG? { cache.object(forKey: url as NSURL)?.svg }
    static func insert(_ svg: SVG, for url: URL) { cache.setObject(Box(svg), forKey: url as NSURL) }
}

/// A title's signature colour, picked from its artwork for the details page background. Rather than
/// averaging every pixel (which turns teal-and-orange into brown), the pixels are grouped by hue and
/// the most vivid group wins; the result is darkened so white text stays readable on it.
enum AccentColor {
    private static let known = OSAllocatedUnfairLock<[URL: Color]>(initialState: [:])

    /// The colour already picked for this artwork, if any.
    static func cached(for url: URL?) -> Color? {
        guard let url else { return nil }
        return known.withLock { $0[url] }
    }

    static func of(_ image: UIImage, for url: URL? = nil) async -> Color? {
        if let cached = cached(for: url) { return cached }
        guard let cgImage = image.cgImage else { return nil }
        let colour = await Task.detached(priority: .userInitiated) { pick(cgImage) }.value
        if let url, let colour { known.withLock { $0[url] = colour } }
        return colour
    }

    private static func pick(_ cgImage: CGImage) -> Color? {
        let width = 40, height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        // 12 hue buckets, each pixel weighted by how colourful and bright it is.
        let bucketCount = 12
        var weight = [Double](repeating: 0, count: bucketCount)
        var sums = [(r: Double, g: Double, b: Double)](repeating: (0, 0, 0), count: bucketCount)
        var total = (r: 0.0, g: 0.0, b: 0.0)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            total.r += r; total.g += g; total.b += b
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
            // Near-grey and near-black pixels say little about the title's colour.
            guard saturation > 0.2, brightness > 0.15 else { continue }
            let w = Double(saturation * saturation * brightness)
            let bucket = min(Int(hue * CGFloat(bucketCount)), bucketCount - 1)
            weight[bucket] += w
            sums[bucket].r += r * w; sums[bucket].g += g * w; sums[bucket].b += b * w
        }

        let count = Double(pixels.count / 4)
        let base: UIColor
        if let best = weight.indices.max(by: { weight[$0] < weight[$1] }), weight[best] > count * 0.01 {
            let w = weight[best]
            base = UIColor(red: sums[best].r / w, green: sums[best].g / w, blue: sums[best].b / w, alpha: 1)
        } else {
            // A black-and-white or washed-out picture: a dark take on its overall tone.
            base = UIColor(red: total.r / count, green: total.g / count, blue: total.b / count, alpha: 1)
        }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        return Color(hue: hue, saturation: min(saturation, 0.6), brightness: min(max(brightness, 0.16), 0.24))
    }
}
