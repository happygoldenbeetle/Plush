# Plush

Plush is an iOS app for browsing films and shows and watching them. It's written in SwiftUI
for iOS 26 and later, with Liquid Glass. Title details come from TMDB. The app finds video
streams itself, on the phone, and plays them in its own player. It's installed and updated
through SideStore, from a small server on the PC that builds it.

## What it does

- **Browse:** Home, New & Hot, Search and person pages, using TMDB with Netflix Top 10 rows.
- **Plushie:** the assistant tab. Chat, or ask in plain words for titles to add ("catch me up on the MCU before Avengers:
  Doomsday, I last watched Guardians 3, in a folder called MCU"). A model on OpenRouter (free by
  default) reads Wikipedia and lists the titles; the app matches them on TMDB, sorts them by
  release date and shows them for a yes before adding them. See
  [`Verification/ASSISTANT.md`](Verification/ASSISTANT.md).
- **Play:** finds a working stream for a film or episode and plays it through a local relay.
  You can pick the quality, speed, audio, subtitles and subtitle style. The gear menu can
  switch to another source while the video plays.
- **Download:** saves films and episodes, as HLS or MP4, to the Files app under
  `Movies/` and `Shows/`, for offline playback. A download can be played before it finishes.
- **My List, Watched and Continue Watching:** kept on the phone. With an optional account
  (Settings › Account), they also sync through Firebase Realtime Database, as one JSON
  document per account.
- **Updates:** the app checks the update server on the local network and installs newer
  builds through SideStore. It also uploads its logs to that server.

## Where videos come from

Sources are tried in order, and the first one that works plays.

| Titles | Order |
|---|---|
| Korean | NetMirror → VixSrc → KissKH → MovieBox → VidSrc |
| South Asian languages (hi, ur, ta, te, ml, kn, bn, mr, pa) | NetMirror → MovieBox → VixSrc → VidSrc |
| Everything else | NetMirror → VixSrc → MovieBox → VidSrc |

For Korean titles, a source with English dialogue subtitles is preferred. If none has them,
the first source that has video plays. A completed download always plays from the phone.
The order is set in `StreamMedia.providers` in
[`Sources/Plush/StreamSupport.swift`](Sources/Plush/StreamSupport.swift).

VidSrc resolves through native Swift HTTP requests and a native stream decoder. Its verified
HLS feeds the same player, quality controls, resume handling and download planner as other
sources. It never opens a WebView or embedded video player. See
[`Verification/VIDSRC.md`](Verification/VIDSRC.md) for checks and limitations.

NetMirror, MovieBox and KissKH share bounded title query variants for punctuation,
spacing, accents and alternate names. Result identity and provider guards remain separate
from search spelling. See [`Verification/TITLE-SEARCH.md`](Verification/TITLE-SEARCH.md).

## Requirements

- Windows with WSL (Ubuntu), where the Swift toolchain is installed at `/opt/swift` and
  [xtool](https://github.com/xtool-org/xtool) is set up with the iOS SDK.
- Python 3 on both Windows and WSL.
- An iPhone with SideStore, on the same Wi-Fi network as the PC.

## Building

To check that it compiles, run this in WSL:

```bash
bash build.sh
```

From PowerShell:

```powershell
wsl -e bash -lc 'cd /mnt/d/ipa/Plush && bash build.sh'
```

## Publishing a build

```bash
bash publish.sh "What changed"
```

`publish.sh` does the following:

1. Raises the build number in `Info.plist`.
2. Sets the update server address (`HGUpdateServer`) to this PC's current Wi-Fi address.
3. Builds the app and adds the compiled app icon.
4. Packages the build as `server/<bundle ID>.ipa`.
5. Writes `server/version.json`.

SideStore needs the `.ipa`'s file name to match the app's bundle ID.

**Keep the PC's address the same.** An installed build only looks for updates at the address
it was built with. If the PC's Wi-Fi address changes, install the next build from SideStore
once by hand. A DHCP reservation for the PC in your router stops this from happening.

## Update server

```powershell
powershell -ExecutionPolicy Bypass -File serve.ps1
```

`serve.ps1` runs `serve.py` on port 8080. It serves `server/` (`version.json` and the
`.ipa`) to the phone, and saves the logs the app sends to `logs/plush-<date>.log`.
`.claude/launch.json` starts the same server from Claude Code.

## App icon

The Liquid Glass icon's source is `Icon/AppIcon.icon`. To compile it into `Icon/Compiled`,
run `bash Icon/make-icon.sh`. `publish.sh` copies the compiled icon into each build.

## Project layout

| Path | Contents |
|---|---|
| `Sources/Plush/` | The app |
| `Verification/` | Notes and checks for downloads, playback, NetMirror, resume and rotation |
| `backend/netmirror-worker/` | Cloudflare Worker that prepares NetMirror sessions (see its README) |
| `Icon/` | App icon source and tools |
| `server/` | What the update server serves; the `.ipa` isn't in Git |
| `build.sh`, `publish.sh` | Build, and publish to `server/` |
| `serve.ps1`, `serve.py` | Update and log server |

## Checks

Each `.md` file in `Verification/` explains what it checks and how to run it. Most checks
are Python fixtures, for example:

```bash
python3 Verification/DownloadManagerFixture.py
```
