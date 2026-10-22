# NetMirror in Plush

NetMirror is the first native HTTP provider in every category. Most titles fall back to
VixSrc then MovieBox; anime and supported South Asian languages fall back to MovieBox
then VixSrc; Korean titles fall back to VixSrc, KissKH, then MovieBox. There is no NetMirror
webview, browser session import, separate server, or embedded video player.

The provider sets `StreamSource.provider` to `NetMirror`. `LocalPlayback` carries that
name through the media relay, and `PlaybackView` passes it to `PlayerView`. The existing
Settings > Show Video Source toggle displays the name under the title. Its preference
key and UI are unchanged.

## Working endpoints

The tested mobile origin is **https://net52.cc**, even though the browser entrance supplied
by the user is https://net77.cc/home. Adding the browser home URL to a player is not enough.

1. `GET https://net52.cc/mobile/home?app=1` obtains the session bootstrap and its `addhash` cookie.
2. The page supplies its verification server and parameter name. A single HTTP handshake
   reaches that server. Advertising redirects are not followed or rendered.
3. `POST https://net52.cc/mobile/verify2.php` submits the bootstrap value, with bounded
   polling until the server returns `All Done` and issues `t_hash_t`.
4. `GET https://net52.cc/mobile/search.php?s=<title>&t=<timestamp>` searches titles.
5. `GET https://net52.cc/mobile/post.php?id=<title-id>&t=<timestamp>` verifies title,
   publication year, media type, and available seasons/episodes.
6. For a season not included in the initial details, use
   `/mobile/episodes.php?s=<season-id>&series=<series-id>&page=<page>&t=<timestamp>`.
   The adapter checks the requested season and episode separately, and follows pagination.
7. **`GET https://net52.cc/mobile/playlist.php?id=<movie-or-episode-id>&tm=<timestamp>`**
   returns the stream sources and captions. For Se7en, the movie ID is `950149`.

Prime Video and Hotstar catalogs use `/mobile/pv/` and `/mobile/hs/` respectively, with
the corresponding `ott` preference. Their identity and parsing paths have fixture coverage;
the live checks below exercise the Netflix catalog.

The playlist supplies signed HLS roots at `/mobile/hls/...`; those roots identify the
current CDN. Do not hardcode a CDN hostname or construct video paths from a catalog ID.
Anonymous requests previously returned `unknown::` placeholder links pointing to a dead
domain. The adapter rejects these, renews the issued session once, and retries.

## Playback behavior

* Session creation is shared across concurrent jobs. Waiters and session requests support
  cancellation. Issued cookies remain in memory until their expiration, capped at 12 hours.
  A fresh process normally needs approximately 35 to 40 seconds for the initial verification.
* The automatic source deadline is 110 seconds to allow the first NetMirror session.
  Explicitly selected older providers retain their 45 second deadline.
* Match title aliases, release year, and movie/series type before resolving playback.
  A show details response can contain its latest season by default; the adapter fetches
  the requested season instead of selecting the first listed episode.
* The source retains the provider's user agent, referer, and request header. The HTTP loader,
  relay, and download resource builder preserve explicit provider user agents and keep the
  existing default for other sources. Session cookies are not forwarded to unrelated CDN hosts.
* Quality roots retain full HLS audio playlists and available captions. The existing quality
  menu receives 480p, 720p, and 1080p options when supplied by the provider. Initial selection
  follows the app's existing preference for at most 720p. Unknown Auto labels are not
  mislabeled as another 480p option.
* The relay builds each quality as HLS with captions, rather than serving a playlist as an
  MP4. English dialogue captions are prioritized within the relay's existing three sidecars.
* Successful resolution passes through the existing native player and resume tracking.
  Downloads use the same resolver, including provider recovery and request headers.

## Verification

Run in WSL from `/mnt/d/ipa/Plush`:

```bash
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/NetMirrorStreamProvider.swift \
  Verification/NetMirrorChecks.swift -o .build/netmirror-checks
.build/netmirror-checks
# Optional live HTTP probes: about one new session wait, then only 1 KiB of video per title.
.build/netmirror-checks --live
bash build.sh
```

Fixtures cover concurrent session creation/reuse, placeholder renewal, catalog fallback,
title/year matching, TV season selection and pagination, cancellation, header propagation,
caption language, complete quality masters, and the provider name used by the player.
The existing HTTP fixture also checks provider user agents and no redirect following.
Existing download checks cover preservation of provider headers in download requests.

Live checks use Se7en (1995) and Wednesday (2022), season 1 episode 2. They validate HLS,
all returned quality roots, caption discovery, and a bounded 1024 byte media read per title.
Earlier standalone testing decoded approximately seven seconds of Se7en at 480p from a
256 KiB sample, using the direct HTTP session with no browser or webview.

An iPhone playback test is still needed for native playback, manual quality switching,
audio/subtitle selection, the Show Video Source toggle, seeking, and cancellation on device.
The live checks do not download a whole movie or establish physical device behavior.

Reference for the mobile protocol:
[NetMirror adapter source](https://github.com/salmanbappi/sb-extensions-source/blob/master/src/all/netmirror/src/eu/kanade/tachiyomi/animeextension/all/netmirror/NetMirror.kt).
