import SwiftUI
import UIKit
import SwiftDraw
import CoreImage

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

/// What the hero's artwork melts into, Apple Music style: a heavily blurred copy of the image and
/// the colour of its lower part.
struct BackdropParts {
    let blurred: UIImage?
    let tint: UIColor

    init(blurred: UIImage?, tint: UIColor) {
        self.blurred = blurred
        self.tint = tint
    }

    /// Worked on a 240 px copy, so it's quick: blurring the full image isn't needed once it's mush.
    init(image: UIImage) {
        guard let cgImage = image.cgImage else {
            self.init(blurred: nil, tint: .black)
            return
        }
        let source = CIImage(cgImage: cgImage)
        let scale = 240 / max(source.extent.width, 1)
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = BackdropParts.context

        let blur = small.clampedToExtent().applyingGaussianBlur(sigma: 14).cropped(to: small.extent)
        let blurred = context.createCGImage(blur, from: small.extent).map { UIImage(cgImage: $0) }

        // Average of the band where the artwork melts away (55-80% down), not the very bottom: some
        // posters end in a dark strip that turned teal art brown. Core Image's origin is bottom-left.
        let strip = CGRect(x: small.extent.minX, y: small.extent.minY + small.extent.height * 0.2,
                           width: small.extent.width, height: small.extent.height * 0.25)
        let average = small.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: strip)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: average.extent,
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let colour = UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                             blue: CGFloat(pixel[2]) / 255, alpha: 1)

        // Muted and kept dark enough for white text, like Apple Music's greyed tones.
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        colour.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let tint = UIColor(hue: hue, saturation: min(saturation, 0.5), brightness: min(brightness, 0.38), alpha: 1)
        self.init(blurred: blurred, tint: tint)
    }

    nonisolated(unsafe) private static let context = CIContext()
}
