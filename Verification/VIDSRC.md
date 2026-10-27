# VidSrc native playback

VidSrc is appended to each existing provider order. `LocalPlayback.resolveSource` uses the
same resolver for automatic playback, source changes and downloads. Availability uses
VidSrc's small `/info` lookup. Availability alone never proves playback.

Resolution uses bounded Swift HTTP requests on the device:

1. Request `vidsrc.sh/vs_src.php` with the TMDB ID and exact TV season and episode.
2. Read the landing page's `CFG` and same origin player page's `CONFIG` as JSON data.
   No page scripts, ads, media elements or WebViews run.
3. Use the fresh single use API token to request stream URLs. TV's `streamBase` is expanded
   with the requested episode; the player configuration must match that episode first.
4. Read the rotating decoder module's static masked key tables. Recognize its ChaCha20
   key loading layout and decrypt with Swift. The module is parsed as data, never executed.
   Unknown layouts fail the provider; keys and signed addresses are never logged.
5. Request the selected CDN's device IP bound token, apply it to the HLS address, then
   verify the master, a variant playlist and a bounded media sample. Try up to three
   returned sources, reusing a token only within that resolution and CDN host.

The existing relay supplies AVPlayer with its loopback HLS URL, carries provider headers
and discovers quality variants. Existing player state retains resume behavior. English
provider subtitle sidecars and HLS subtitle renditions use the existing native subtitle
path. Missing provider captions are not supplemented by a new external subtitle service.
The existing download planner receives the verified source and its headers.

The resolver has a 35 second deadline, observes cancellation, limits JSON/page reads to
512 KB and decoder modules to 128 KB. Captchas or unknown provider formats fail normally.

Run from the repository in WSL:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/VidSrcDecoder.swift \
  Sources/Plush/VidSrcStreamProvider.swift Verification/VidSrcChecks.swift \
  -o /tmp/vidsrc-checks
/tmp/vidsrc-checks
/tmp/vidsrc-checks --live
```

Fixtures cover the RFC 8439 zero key vector, rotating mask table positions, truncated and
oversized modules, malformed tokens, exact episode mapping, encrypted API responses,
subtitle preservation, CDN fallback, token reuse and cancellation. `--trace` prints only
request hosts and paths, never query parameters or credentials. An optional
`--captured PATH` compares Swift decoding with locally captured provider decoder output;
captures stay in ignored research storage and are not required by the normal tests.

Optional live download planning check, without downloading a full movie:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/StreamPlaylist.swift \
  Sources/Plush/VidSrcDecoder.swift Sources/Plush/VidSrcStreamProvider.swift \
  Sources/Plush/DownloadSize.swift Sources/Plush/DownloadPlan.swift \
  Verification/VidSrcDownloadChecks.swift -o /tmp/vidsrc-download-checks
/tmp/vidsrc-download-checks
```

On October 27, 2026, native Swift resolution and media probes passed for Inception,
Breaking Bad S1E1 and Solo Leveling S1E1. Observed HLS rendition heights were respectively
266/534/800, 360/720 and 360/720/1080. These are actual encoded heights, including cropped
movie frames. A small sample confirms media access, not measured sustained throughput.
The Inception download planning check also passed at an 800 pixel encoded height with
1,776 registered resources, local playlist references, retained provider headers and a
valid MPEG TS sample. It did not download a complete movie.

Physical iPhone checks remain: select VidSrc for a movie and episode, play, seek, change
quality, leave and resume, test subtitles where supplied, then complete an offline download.
Desktop HTTP probes and an iOS build do not establish physical device playback.
