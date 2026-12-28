#!/usr/bin/env bash
# Builds a new Plush build and publishes it to server/ for the in-app updater.
#   bash publish.sh "What changed"
# Bumps the build number, points the app at this laptop's current Wi-Fi IP,
# builds, packages server/<bundleID>.ipa and writes server/version.json.
# The .ipa is named after the bundle ID because SideStore's install-from-URL
# expects the file name (minus .ipa) to match the app's bundle ID.
set -euo pipefail
export PATH="/opt/swift/usr/bin:$PATH"
cd "$(dirname "$0")"

NOTES="${1:-}"
PORT=8080
BUNDLE_ID=$(sed -n 's/^bundleID: *//p' xtool.yml | tr -d '\r ')
IPA="$BUNDLE_ID.ipa"

# Windows' Wi-Fi/Ethernet IP (the phone can't reach WSL's internal IP directly).
IP=$(powershell.exe -NoProfile -Command \
  '(Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1).IPv4Address.IPAddress' \
  | tr -d '\r\n')
# Some networks report no default gateway; fall back to the Wi-Fi adapter's address.
[ -n "$IP" ] || IP=$(powershell.exe -NoProfile -Command \
  "(Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias 'Wi-Fi' -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress" \
  | tr -d '\r\n')
[ -n "$IP" ] || { echo "Could not detect the laptop's IP" >&2; exit 1; }

BUILD=$(python3 - "$IP" "$PORT" <<'EOF'
import plistlib, sys
ip, port = sys.argv[1], sys.argv[2]
with open("Info.plist", "rb") as f:
    info = plistlib.load(f)
build = int(info.get("CFBundleVersion", "0")) + 1
info["CFBundleVersion"] = str(build)
info["CFBundleShortVersionString"] = f"1.0.{build}"
info["HGUpdateServer"] = f"http://{ip}:{port}"
with open("Info.plist", "wb") as f:
    plistlib.dump(info, f)
print(build)
EOF
)
echo "==> Building build $BUILD (server http://$IP:$PORT)"

xtool dev build 2>&1 | grep -vE '^\[[0-9]+ / [0-9]+\]'

# Liquid Glass app icon: Icon/Compiled comes from Icon/make-icon.sh (AssetKit compile of AppIcon.icon).
if [ -f Icon/Compiled/Assets.car ]; then
  cp Icon/Compiled/Assets.car Icon/Compiled/*.png xtool/Plush.app/
  python3 - <<'EOF'
import plistlib
with open("Icon/Compiled/IconInfo.plist", "rb") as f:
    icon = plistlib.load(f)
with open("xtool/Plush.app/Info.plist", "rb") as f:
    info = plistlib.load(f)
info.update(icon)
with open("xtool/Plush.app/Info.plist", "wb") as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)
EOF
fi

# Siri's list of the app's actions, which Xcode would write (see SiriWatchlist.swift). The names in it
# must be in the app, or Siri would offer an action that isn't there.
for name in $(grep -oE '"5Plush[^"]+"' Siri/Metadata.appintents/extract.actionsdata | tr -d '"' | sort -u); do
  grep -qaF "\$s$name" xtool/Plush.app/Plush || { echo "Siri action $name is not in the app" >&2; exit 1; }
done
rm -rf xtool/Plush.app/Metadata.appintents
cp -r Siri/Metadata.appintents xtool/Plush.app/

mkdir -p server
rm -rf xtool/Payload
mkdir xtool/Payload
cp -r xtool/Plush.app xtool/Payload/
(cd xtool && python3 -c 'import shutil; shutil.make_archive("Plush", "zip", ".", "Payload")')
mv xtool/Plush.zip "server/$IPA"
find server -name '*.ipa' ! -name "$IPA" -delete
rm -rf xtool/Payload

python3 - "$BUILD" "$NOTES" "$IPA" <<'EOF'
import json, sys
build, notes, ipa = int(sys.argv[1]), sys.argv[2], sys.argv[3]
with open("server/version.json", "w") as f:
    json.dump({"build": build, "version": f"1.0.{build}", "notes": notes or None, "ipa": ipa}, f, indent=2)
EOF

echo "==> Published build $BUILD -> server/$IPA"
cat server/version.json
