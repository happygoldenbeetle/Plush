import SwiftUI
import UIKit
import SwiftDraw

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
    /// SVG is only used when there's no PNG or it fails.
    @MainActor
    static func load(artwork: URL?, logo: LogoArt?) async -> LoadedArt {
        async let artData = fetch(artwork)
        async let pngData = fetch(logo?.png)
        let art = await decode(await artData)

        var loadedLogo: LoadedLogo?
        if let png = await decode(await pngData) {
            loadedLogo = .png(png)
        } else if let data = await fetch(logo?.svg), let svg = SVG(data: data) {
            loadedLogo = .svg(svg)
        }
        return LoadedArt(artwork: art, logo: loadedLogo)
    }

    /// One image, downloaded and decoded (posters, thumbnails), served from memory when it's been
    /// loaded before.
    static func image(_ url: URL?) async -> UIImage? {
        guard let url else { return nil }
        if let cached = ImageCache.image(for: url) { return cached }
        guard let image = await decode(await fetch(url)) else { return nil }
        ImageCache.insert(image, for: url)
        return image
    }

    private static func fetch(_ url: URL?) async -> Data? {
        guard let url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 200 == 200
        else { return nil }
        return data
    }

    /// Decodes off the main thread up front, so showing the image doesn't hitch.
    private static func decode(_ data: Data?) async -> UIImage? {
        guard let data, let image = UIImage(data: data) else { return nil }
        return await image.byPreparingForDisplay() ?? image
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

/// Decoded images kept in memory. Lazy rows throw away cards that scroll off screen, and
/// `AsyncImage` re-decodes (and fades in) every time one comes back; with this, a card that's
/// been shown before draws its image instantly. NSCache evicts on its own under memory pressure.
enum ImageCache {
    // NSCache is thread-safe.
    nonisolated(unsafe) private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 150 * 1024 * 1024
        return cache
    }()

    static func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func insert(_ image: UIImage, for url: URL) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        cache.setObject(image, forKey: url as NSURL, cost: Int(pixels) * 4)
    }
}

/// A title's signature colour, picked from its artwork for the details page background. Rather than
/// averaging every pixel (which turns teal-and-orange into brown), the pixels are grouped by hue and
/// the most vivid group wins; the result is darkened so white text stays readable on it.
enum AccentColor {
    static func of(_ image: UIImage) async -> Color? {
        guard let cgImage = image.cgImage else { return nil }
        return await Task.detached(priority: .userInitiated) { pick(cgImage) }.value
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
