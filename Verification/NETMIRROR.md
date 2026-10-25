# NetMirror in Plush

## User initiated device verification

Settings > NetMirror > Verify NetMirror Session opens a dedicated verification sheet.
Only the user's Verify button starts the website flow. Launching the app, opening a player,
changing a title, and resuming the app do not open this sheet or begin a new challenge.

The current phone APK (version 3.1, package `app.netmirror.nmv2`) was inspected statically,
including its Hermes bundle and native WebView methods. Its main browser enables JavaScript
and DOM storage, uses the device WebView user agent with ` /OS.Gatu v3.1` appended, and sets
an empty `X-Requested-With` header. The website performs the bootstrap and verification;
the APK does not contain a separate session minting algorithm. Its native page-finish hook
flushes Android cookies to persistent storage. The APK was not executed on Android, so this
inspection does not prove its current runtime success.

Plush uses the corresponding WebKit behavior: the actual iPhone WebKit identity, persistent
website storage, and native access to HttpOnly cookies. On the Android mobile route it opens
the page-provided verification host inside the sheet and polls the first party endpoint. On the
iPhone route it follows the provider's web verification redirects inside the same sheet, watches
for the issued web session cookie, and validates using that origin's web API. Cloudflare's required
challenge frames remain permitted. New windows and navigation to advertising domains or external
apps are canceled. There is no Safari presentation or external URL opening in this flow.

Build 325 showed a blank verification view on the physical iPhone. Its logs did not record
navigation errors. A fresh bounded HTTP check on October 25 found that an iPhone user agent
received `net52.cc/mobile/home` -> `net77.cc/` -> `net77.cc/login_<address>` -> `net77.cc/verify2`
(Cloudflare challenge), while the Android APK user agent received the mobile bootstrap directly.
Build 325's navigation guard canceled the web redirect, and its session adapter assumed the mobile
API prefix. The correction admits only the required web routes and uses the web origin's own
cookies, referrer, and `/search.php`, `/post.php`, `/episodes.php`, `/playlist.php`, and `/hls/`
endpoints. Cookies never transfer between the mobile and web origins. Anonymous web API responses
confirmed search/playlist shapes and placeholder streams; those are not authenticated playback proof.

Navigation callbacks now report sanitized HTTP status and network/browser error codes, with no
full URLs, login addresses, cookies, or query strings. Load failures display an error instead of
waiting silently for the overall human verification timeout. A loading indicator accompanies
page navigation. The existing ad navigation restrictions remain in force.

An `All Done` response on mobile or an issued web `t_hash_t` are not sufficient for success. A fresh candidate must
resolve Se7en (1995) through exact title/year matching, obtain a genuine signed HLS root with
no placeholder links, and pass the existing bounded video validation before replacing the saved
session. The last accepted snapshot is kept if a new candidate fails. Snapshots use a separate
device-only Keychain account from the historical native/Worker session. Expiry is the earlier of
the issued cookie's expiry and twelve hours. NetMirror may reject it sooner.

After verification, the home document is replaced with a first party JSON document to end its
ad timers while retaining the browser context. Protected metadata and signed root requests stay
in this browser with its actual cookie jar. Only public catalog/HD preferences are set by the
app. Secret cookies are never attached to the player, CDN, logs, or Worker. Metadata fetches
have an eight-second abort timer and a maximum 512 KiB response. Closing or failing verification
replaces the remaining website documents with empty documents, retaining navigation guards
until their views are released.

Playback restores a saved browser context only when needed and reuses it without polling or
opening verification. Browser metadata refusal removes the accepted session rather than
silently renewing it. A WebKit cookie missing after restart, a changed browser identity, or an
expired snapshot requires explicit verification again. The accepted browser resolver races the
existing Cloudflare/device reconstruction. Either valid source can win; absent, rejected, or
slow browser state cannot delay a successful reconstruction. Provider order, the relay, and
download privacy settings are unchanged.

The device feature has passed fixtures and an iOS SDK compilation. It has **not** passed a
physical iPhone CAPTCHA or playback test. These checks do not establish faster initial buffering.
On the iPhone, verify that the checkbox appears, only the verification sheet opens, cancel stops
it, success requires real validation, a second title does not reopen verification, relaunch
reuses an unexpired session, and expiry/rejection preserves automatic playback fallback.

```bash
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/NetMirrorSessionStore.swift \
  Sources/Plush/NetMirrorVerificationPolicy.swift Sources/Plush/NetMirrorSessionBroker.swift \
  Sources/Plush/NetMirrorCDNProvider.swift Sources/Plush/NetMirrorCloudProvider.swift \
  Sources/Plush/NetMirrorStreamProvider.swift \
  Verification/NetMirrorBrowserChecks.swift -o .build/netmirror-browser-checks
.build/netmirror-browser-checks
bash build.sh
```

Fixtures cover iPhone verification redirects, web API prefixes and cookie isolation, navigation restrictions, required challenge frames, browser identity, persistence
only after playable validation, restart reuse without bootstrap, rejected/expired candidates,
preservation of the last accepted snapshot, session rejection without renewal, secret-free player
headers, the browser/reconstruction race, failure isolation, and cancellation. WebKit rendering
and live website acceptance require the phone test described above.

References: [current APK download page](https://netmirror.gg/10/en-pk),
[Android cookie persistence](https://developer.android.com/reference/android/webkit/CookieManager#flush()),
and [Cloudflare's WebView requirements](https://developers.cloudflare.com/turnstile/get-started/mobile-implementation/).

## Build 315 reconstruction with Cloudflare acceleration

The app uses build 315's `NetMirrorCDNProvider`, a native Swift
adaptation of [LooStream's extractor](https://github.com/Loo-stick/loostream/blob/main/src/scrapers/netmirror.ts).
Its MIT notice is bundled in `Plush_Plush.bundle/LooStream.txt`. Provider routing and UI stay
as configured in the current checkout. The provider is still named `NetMirror`.

The phone retains title matching and NewTV metadata requests because the current API returns
HTTP 403 to Cloudflare. It submits the matched content ID, catalog and original rendition
metadata to the existing Worker's `/v1/rebuild` endpoint. The Worker fetches audio and checks
video in bounded parallel batches, then returns the complete generated playlist graph. No
CAPTCHA, provider session, account credential or administrative key is used.

The existing device reconstruction remains available. Cloudflare gets a 750 ms head start;
then the device path can compete, with the first valid result canceling the other task. A
failed/unavailable cloud response starts the device path immediately. A blocked CDN skips
further cloud attempts for 60 seconds. Before accepting a cloud graph, the phone reads at most
1024 video bytes to confirm MPEG-TS from its own connection. Video streaming and downloads
still use the original device relay and private storage. No generated source is cached.

* Discover the NewTV API through `checknewtv.php`, with `https://tv.imgcdn.kim` as fallback.
* Use NewTV search, post and paginated episode metadata with the app headers and `Ott` catalog.
  Match the exact title aliases, media type and year. Explicit season and episode matching also
  handles NewTV's latest-season default and its `info: [E2, S1, ...]` episode format.
* Fetch `/newtv/hls/<ott>/<content-id>.m3u8` only for audio/subtitle metadata. Its guest video
  links are placeholders and are discarded. A returned `video_link` alone is not accepted.
* Real audio playlists under the actual content ID supply the segment prefix and timeline.
  Preserve both direct CDN paths and gateway paths such as `/<cdn-host>/files/<id>/...`.
* Probe real video segments with bounded 1 KiB Range reads and check MPEG-TS sync bytes.
  Only actual HTTP 404 means a missing segment; network failures, HTTP errors and HTML must
  not silently shorten a video. Probe the end independently of the audio segment count, then
  check a middle segment. Each offered quality must have the same verified end.
* Build finite video playlists and complete masters in memory. The existing phone-only relay
  serves generated children lazily and labels the disguised `.jpg`/`.js` transport streams as
  MPEG-TS. It starts with the highest available rendition at or below 720, falling back to the
  lowest. Manual quality entries keep their audio and subtitles.
* The download planner consumes the same generated graph, honoring requested quality/audio.
  Virtual `plush.invalid` playlist identifiers never require an upstream fetch. Downloads still
  use private app storage and native background transfers.
* No Worker session, browser, OTP, laptop playback server or GitLab job is used by this path.
  App activation does not start the old session handshake. The old implementation remains
  below for compatibility fixtures, and is not the production singleton's fallback.
* No cookies, signed URLs or API credentials are logged. Source-ready logs identify only the
  title and verified nominal quality choices. Cancellation propagates through metadata/probes.

The video timeline follows LooStream's average-audio-duration reconstruction. It is inferred,
not an original signed video manifest. Full-length synchronization, subtitles, seeking, quality
switches and resume still need physical iPhone validation. CDN quality names are nominal:
bounded Se7en samples decoded as 960x540 for `480p`, 1280x720 for `720p`, and 1920x1080 for
`1080p`. Do not present those labels as independent measurements for every title.

### Current checks

```bash
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/StreamPlaylist.swift \
  Sources/Plush/NetMirrorSessionStore.swift Sources/Plush/NetMirrorSessionBroker.swift \
  Sources/Plush/NetMirrorVerificationPolicy.swift \
  Sources/Plush/NetMirrorStreamProvider.swift Sources/Plush/NetMirrorCDNProvider.swift \
  Sources/Plush/NetMirrorCloudProvider.swift \
  Sources/Plush/DownloadSize.swift Sources/Plush/DownloadPlan.swift \
  Verification/NetMirrorCDNChecks.swift -o .build/netmirror-cdn-checks
.build/netmirror-cdn-checks
# Optional real API/CDN reads, with every video probe capped at 1024 bytes:
.build/netmirror-cdn-checks --live
# Full title matching with cloud reconstruction and the device fallback enabled:
.build/netmirror-cdn-checks --cloud-live
bash build.sh
```

Fixtures cover exact movie/year matching, requested TV season and pagination, CDN gateway
paths, embedded children, removal of dummy video URLs, real MPEG-TS bytes, independent
video end detection, rejection of HTML/HTTP failures and missing audio, all quality masters,
English/Hindi audio, subtitle language normalization, offline quality/audio selection, bounded
requests and cancellation. The production wrapper is checked without any cloud session call.

Cloud checks additionally cover graph decoding, wrong content IDs, private-address rejection,
credential-free bounded POSTs, device validation, per-CDN cooldown, cancellation, avoiding
local rebuilding when cloud is fast, and immediate/hedged device fallback when cloud fails
or stalls. Compile `Verification/NetMirrorCloudChecks.swift` with StreamSupport, the three
NetMirror provider files, NetMirrorSessionStore, NetMirrorVerificationPolicy and NetMirrorSessionBroker. The optional
`--live` flag contacts the deployed Worker and takes one bounded device-network video sample.
That live path passed in 2.55 seconds for the saved episode sample on October 25. This excludes
title/episode metadata requests and is not a measured iPhone playback startup time.
Full cloud-enabled live resolution also passed Se7en in 22.13 seconds and Wednesday S1E2
in 31.92 seconds in this run, with all three quality graphs validated. Those end-to-end
resolver timings include metadata and fallback work and do not establish 2–3 second startup.

Live Swift HTTP checks passed Se7en (5.43 seconds, 7,597-second inferred video timeline) and
Wednesday S1E2 (26.44 seconds, 2,921-second inferred timeline), both with the three nominal
quality paths. These timings describe this test connection, not iPhone startup. Separate
256 KiB Se7en samples established H.264 dimensions, and three 720p frames decoded with FFmpeg.

## Historical session implementation and measurements

The following describes the earlier session implementation. It is retained as history and
for its compatibility fixtures; the current app path is described above.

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

* A Cloudflare Worker prepares a session independently of the phone. Every 15 minutes it checks
  real playlist and HLS metadata, refreshing rejected sessions or those with less than six hours
  remaining. Newly issued sessions must pass validation before replacing stored cookies.
  Guests and signed-in users can import it through the read-only session endpoint
  when no valid Keychain session exists. Fetching has a four-second total deadline; unavailable,
  malformed, rate limited or rejected cloud sessions fall back to native preparation. The guest
  broker never reads account credentials or sends an account token. Firebase stays on Spark;
  no Cloud Functions or database-rule changes are used. See `backend/netmirror-worker/README.md`.

* Session preparation starts on app activation while the user browses, without waiting for Play.
  Session creation is shared across concurrent jobs. Cancelling a player does not cancel that
  app scoped preparation. Playback waiters remain independently cancellable.
* Automatic playback never waits on native verification: when selection reaches NetMirror, a ready
  session is tried; otherwise native preparation continues independently while source selection
  tries its next provider.
  Downloads and explicitly requested NetMirror resolution retain the option to await verification.
  A rejected saved session can fetch a newer Worker session, and a failed broker request no longer
  disables the Worker until relaunch. Retry requests are throttled for ten seconds and known
  rejected cookie values are not reimported. No cookies, signed URLs or credentials enter logs.
* Valid issued cookies are reused in memory and saved in the device's Keychain, excluded from
  iCloud synchronization and device migration/backups. Their origin, user agent, cookie domain
  and expiration are checked on restore. Expired/rejected sessions are removed and renewed.
  If Keychain is unavailable, playback still works with an in memory session.
* Native session creation still has the provider's roughly 35 to 40 second verification delay
  if no usable cloud session is available; it runs in the background during automatic playback.
  Restarting the app reuses the saved session until its expiration,
  capped at 12 hours. A live restored session probe resolved Se7en in 3.06 seconds on the test connection;
  this is HTTP resolution timing, not a physical iPhone startup measurement.
* The automatic source chain retains its 110 second overall deadline; NetMirror's native
  verification no longer holds up that chain.
  Explicitly selected older providers retain their 45 second deadline.
* Match title aliases, release year, and movie/series type before resolving playback.
  A show details response can contain its latest season by default; the adapter fetches
  the requested season instead of selecting the first listed episode.
* The source retains the provider's user agent, referer, and request header. The HTTP loader,
  relay, and download resource builder preserve explicit provider user agents and keep the
  existing default for other sources. Session cookies are not forwarded to unrelated CDN hosts.
* Only the selected quality master is fetched before playback. Unused quality roots load when
  selected in the existing quality menu, and the relay then attaches their audio and captions.
  Quality roots retain full HLS audio playlists and available captions. The existing quality
  menu receives 480p, 720p, and 1080p options when supplied by the provider. Initial selection
  follows the app's existing preference for at most 720p. Unknown Auto labels are not
  mislabeled as another 480p option.
* The relay builds each quality as HLS with captions, rather than serving a playlist as an
  MP4. English dialogue captions are prioritized within the relay's existing three sidecars.
* First-party quality roots retain the public `hd=on` preference required for FHD video;
  foreign CDN roots and child resources keep cookie-free headers. Failed quality switches
  return to Auto visibly, with actual presentation dimensions logged separately. See
  [the measured quality comparison](NETMIRROR-QUALITY.md) for the reproduced bug and samples.
* Successful resolution passes through the existing native player and resume tracking.
  Downloads use the same resolver, including provider recovery and request headers.

## Verification

### Verification shortcut investigation

On October 22, 2026, fresh HTTP clients tested the public alternative routes without
browser cookies or a saved NetMirror session. No working verification shortcut was found:

* The NewTV discovery endpoint resolved `https://tv.imgcdn.kim`. Search and title details
  worked immediately, but `newtv/player.php` returned `status: otp`; its HLS response
  contained `unknown::kp::t` video placeholders. A nonempty `video_link` is not proof of playback.
* The correct CDN video playlist without an issued token returned HTML stating
  `Only Valid Users Allowed. error: pk`, despite HTTP 200. The separate audio playlist
  remained accessible, which does not establish video availability.
* The legacy handshake parameter `a=2` still needed about 37 seconds to issue a session.
  The home page's commented `/v.php` route returned HTTP 404 and did not establish one.
* The public `net27.cc/api/embed-tmdb/807` endpoint reported no source for Se7en.
  Its Wednesday response used `hakunaymatata.com` and MovieBox-style subject IDs;
  it must not be presented as verified playback from the existing NetMirror CDN provider.

These probes did not change the app's provider order or UI and downloaded no video.
The existing session reuse remains necessary for the verified mobile route.

Run in WSL from `/mnt/d/ipa/Plush`:

```bash
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/NetMirrorSessionStore.swift \
  Sources/Plush/NetMirrorVerificationPolicy.swift \
  Sources/Plush/NetMirrorSessionBroker.swift \
  Sources/Plush/NetMirrorCDNProvider.swift \
  Sources/Plush/NetMirrorCloudProvider.swift \
  Sources/Plush/NetMirrorStreamProvider.swift \
  Verification/NetMirrorChecks.swift -o .build/netmirror-checks
.build/netmirror-checks
# Optional live HTTP probes: about one new session wait, then only 1 KiB of video per title.
.build/netmirror-checks --live
bash build.sh
```

Fixtures cover app scoped preparation, persisted session restoration after a new provider instance,
expired/rejected saved sessions, cancellation without restarting preparation, lazy quality roots,
concurrent session creation/reuse, placeholder renewal, catalog fallback,
rejected saved-session recovery through a new Worker session, retry after a broker failure in
the same launch, rejected-cloud replay prevention, and nonblocking automatic fallback,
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

Source-resolution logs now say `source ready` instead of claiming playback has started.
Player logs separately record the AVPlayer playing transition and its wait reason, so source
resolution and buffering can be distinguished. The playing transition is not a first-frame measurement.

On October 23, the Worker returned HTTP 200 with unexpired cookies that failed a client-side
playback probe. After refreshing through the updated Worker, guest-imported sessions resolved
Se7en in 2.96 seconds, Wednesday S1E2 in 2.32 seconds, and Carrie S1E1 in 2.32 seconds.
Device bootstrap was prohibited, and each title read at most 1,024 video bytes. This validates
HTTP resolution across networks, not iPhone playback latency. The fixture checks also cover
prompt fallback during an existing preparation job and later Worker retry in one provider instance.

Reference for the mobile protocol:
[NetMirror adapter source](https://github.com/salmanbappi/sb-extensions-source/blob/master/src/all/netmirror/src/eu/kanade/tachiyomi/animeextension/all/netmirror/NetMirror.kt).
