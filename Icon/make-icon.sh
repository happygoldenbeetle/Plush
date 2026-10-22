#!/usr/bin/env bash
# Compiles Icon/AppIcon.icon into Icon/Compiled (Assets.car + loose PNGs + IconInfo.plist).
# Run after changing the icon; publish.sh copies Icon/Compiled into the app.
set -euo pipefail
export PATH="/opt/swift/usr/bin:$PATH"
cd "$(dirname "$0")"

# AssetKit's Liquid Glass branch, with swift-png as a shallow local clone (the full repo is huge).
deps=~/.cache/plushicon
if [ ! -d "$deps/AssetKit" ]; then
  mkdir -p "$deps"
  git clone -q --depth 1 -b omarchy/alt-icons-glass https://github.com/joshuaswarren/AssetKit "$deps/AssetKit"
  tag=$(git ls-remote --tags --refs https://github.com/tayloraswift/swift-png | sed 's#.*/##' | grep -E '^4\.' | sort -V | tail -1)
  # Sources only: the repo's test images are hundreds of MB.
  git clone -q --depth 1 --filter=blob:none --sparse -b "$tag" https://github.com/tayloraswift/swift-png "$deps/swift-png"
  git -C "$deps/swift-png" sparse-checkout set --no-cone '/*' '!*.png'
  sed -i "s#.package(url: \"https://github.com/tayloraswift/swift-png\", from: \"4.5.0\")#.package(path: \"$deps/swift-png\")#" \
    "$deps/AssetKit/Package.swift"
fi

cp Tool/Patches/*.swift "$deps/AssetKit/Sources/AssetKit/IconComposer/"
# No baked-in edge rim on the pre-rendered copies; iOS draws its own on the live icon.
sed -i 's#^\( *\)applyRim(&canvas, uncovered: covered, dark: appearance == .dark, systemBackground: system)#\1_ = system // Plush: rim disabled#' \
  "$deps/AssetKit/Sources/AssetKit/IconComposer/GlassRender.swift"
swift build -c release --package-path Tool --scratch-path "$deps/build"
# Catalog.xcassets holds the launch screen's background color.
"$deps/build/release/plushicon" AppIcon.icon Compiled Catalog.xcassets
