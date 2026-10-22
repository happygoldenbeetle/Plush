import AssetKit
import Foundation

// plushicon <AppIcon.icon> <output dir> [catalog.xcassets]
// Writes Assets.car, the loose home-screen PNGs and IconInfo.plist (keys to merge into Info.plist).
let args = CommandLine.arguments
guard args.count == 3 || args.count == 4 else {
    print("usage: plushicon <AppIcon.icon> <output dir> [catalog.xcassets]")
    exit(2)
}
let icon = URL(fileURLWithPath: args[1])
let out = URL(fileURLWithPath: args[2])
let fm = FileManager.default

// The compiler wants a catalog; an empty one is enough when the icon is the only asset.
let emptyCatalog = fm.temporaryDirectory.appendingPathComponent("plushicon-\(UUID().uuidString).xcassets")
try fm.createDirectory(at: emptyCatalog, withIntermediateDirectories: true)
try Data(#"{"info":{"author":"xcode","version":1}}"#.utf8).write(to: emptyCatalog.appendingPathComponent("Contents.json"))
defer { try? fm.removeItem(at: emptyCatalog) }
let catalog = args.count == 4 ? URL(fileURLWithPath: args[3]) : emptyCatalog

let name = icon.deletingPathExtension().lastPathComponent
let result = try await XCAssetCompiler(deploymentTarget: "26.0").compile(
    catalog: catalog,
    iconComposer: IconComposerCompiler.Input(name: name, directory: icon, idioms: ["iphone"]))

try? fm.removeItem(at: out)
try fm.createDirectory(at: out, withIntermediateDirectories: true)
try result.carData.write(to: out.appendingPathComponent("Assets.car"))
guard let bundle = result.appIconBundle else {
    print("no app icon compiled")
    exit(1)
}
for file in bundle.looseFiles {
    try file.data.write(to: out.appendingPathComponent(file.name))
}
let plist = try PropertyListSerialization.data(
    fromPropertyList: bundle.infoPlistAdditions as [String: Any], format: .xml, options: 0)
try plist.write(to: out.appendingPathComponent("IconInfo.plist"))

// Full-size renders for looking at the icon (not shipped).
let preview = out.deletingLastPathComponent().appendingPathComponent("Preview")
try fm.createDirectory(at: preview, withIntermediateDirectories: true)
for (look, png) in try IconComposerCompiler.previews(IconComposerCompiler.Input(name: name, directory: icon, idioms: ["iphone"])) {
    try png.write(to: preview.appendingPathComponent("\(name)-\(look).png"))
}
print("compiled \(name):\(result.renditionCount) renditions, \(bundle.looseFiles.map(\.name))")
