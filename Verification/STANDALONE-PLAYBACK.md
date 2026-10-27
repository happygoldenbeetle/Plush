# Standalone playback

Plush resolves sources on the iPhone using Swift HTTP requests. It no longer calls the
Consumet playback server or derives a playback address from the update server. JIT and
an embedded Node runtime are not required. App installation updates still use the existing
update server.

Every category tries NetMirror first. Most categories, including anime, then use VixSrc
and MovieBox. Korean titles use NetMirror, VixSrc, KissKH, then MovieBox. Supported South
Asian languages use NetMirror, MovieBox, then VixSrc. The player's gear menu can switch to
any of the title's sources while it plays.
VidSrc is the final fallback in every category. Its HTTP lookup, native stream decoder and
HLS verification are documented in [VIDSRC.md](VIDSRC.md); it does not open a web player.
NetMirror's native HTTP session flow, endpoints,
source display integration, quality handling and verification are documented in [NETMIRROR.md](NETMIRROR.md).
For Korean titles, usable native English subtitles are preferred: if NetMirror and VixSrc only
have non-English or forced-only tracks, try KissKH. If no provider has native English
subtitles, retain the first working video rather than rejecting an available episode.
Korean titles prefer their original audio language instead of an available Italian dub.
Exact title, media type, release year and anime/language checks protect against incorrect
MovieBox matches. TV season and episode numbers remain separate.

KissKH uses a temporary, nonpersistent WKWebView for its signed JSON response. WebKit
content rules block media resources, media URL requests and unrelated hosts before loading.
Document-start JavaScript also disables embedded play, MediaSource and media fetches.
The view closes after resolution, cancellation, a process failure or an 18 second timeout.
There is no embedded video fallback. Failed providers fall through to the next source.

AVPlayer receives a URL on 127.0.0.1. The relay binds only to loopback, exposes opaque
registered resources, forwards provider headers and byte ranges, and rewrites all HLS URI
forms. It streams binary responses with backpressure and bounded pending writes rather
than buffering a movie. Closing or retrying playback cancels its listener, clients and
upstream tasks. MovieBox MP4 quality URLs use the existing quality menu; Default means
the initially selected rendition, not adaptive streaming. KissKH English captions are
packaged into its HLS playlist. MovieBox external captions are not yet displayed by the
existing AVPlayer subtitle menu.

Run portable checks from WSL:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/StreamProviders.swift \
  Sources/Plush/StreamPlaylist.swift Verification/StandalonePlaybackChecks.swift \
  -o /tmp/plush-standalone-checks
/tmp/plush-standalone-checks
python3 Verification/HTTPFixture.py /tmp/plush-standalone-checks
node Verification/TokenPageChecks.cjs
```

Add `--live` to the checks executable for real Dangal, Solo Leveling and Inception
resolution and bounded media probes. This never starts an audio or video player.

Build the iOS application with `xtool dev build` using the configured Swift toolchain.
Actual iPhone validation is still required: repeat those titles and Queen of Tears with
the laptop playback server unavailable; seek, switch qualities, retry, cancel while
resolving and close/reopen several times. Verify KissKH WebKit token resolution and
English subtitles on device, and check memory returns after closing. Desktop browser
checks do not establish iOS WebKit compatibility or background playback behavior.
