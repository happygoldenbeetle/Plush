import Foundation
import PNG

// Copied into AssetKit by make-icon.sh: exposes the 1024 px renders that only exist inside Assets.car.
extension IconComposerCompiler {
    public static func previews(_ input: Input) throws -> [String: Data] {
        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: input.directory.appendingPathComponent("icon.json"))) as? [String: Any] ?? [:]
        let model = try parseModel(json)
        var images: [String: LoadedImage] = [:]
        for group in model.groups {
            for layer in group.layers {
                let url = input.directory.appendingPathComponent("Assets").appendingPathComponent(layer.imageName)
                images[layer.imageName] = try decodePNG(Data(contentsOf: url))
            }
        }
        var out: [String: Data] = [:]
        let looks: [(String, Appearance?)] = [("light", nil), ("dark", .dark), ("tinted", .tinted)]
        for (name, appearance) in looks {
            let bgra = render(model: model, images: images, appearance: appearance)
            let rgba = stride(from: 0, to: bgra.count, by: 4).map {
                PNG.RGBA(bgra[$0 + 2], bgra[$0 + 1], bgra[$0], bgra[$0 + 3])
            }
            let image = PNG.Image(
                packing: rgba, size: (canvasSide, canvasSide),
                layout: .init(format: .rgba8(palette: [], fill: nil)))
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("plushpreview-\(name).png").path
            try image.compress(path: path, level: 9)
            out[name] = try Data(contentsOf: URL(fileURLWithPath: path))
        }
        return out
    }
}
