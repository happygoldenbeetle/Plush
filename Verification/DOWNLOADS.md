# Download integration

The download engine is independent of DownloadsView. Everything below is main actor isolated.

```swift
@State private var downloads = DownloadManager.shared

// One movie, or a specific TV episode. A TV request without numbers means S1 E1.
let request = PlaybackRequest(item: item, season: 1, episode: 3)
let id = try downloads.enqueue(request, options: DownloadOptions(
    quality: .p720,
    audioLanguage: nil,
    includeEnglishSubtitles: true,
    allowsCellular: false
))

downloads.pause(id)
downloads.resume(id)
downloads.cancel(id)  // Cancels transfers and deletes partial files; retains cancelled metadata.
downloads.retry(id)   // Failed/cancelled only; fresh source URLs, compatible partial files retained.
downloads.remove(id)  // Deletes metadata and all files, including completed downloads.
```

Observe `downloads.records` for the list. Each DownloadRecord has:

* `id`, `item`, `title`, `season`, `episode`, `createdAt`, `completedAt`.
* `state`: queued, preparing, downloading, paused, completed, failed, cancelled.
* `progress` in 0...1, `bytesReceived`, optional `bytesExpected`, `bytesExpectedIsEstimate`, `filesCompleted`, `filesExpected`.
  The estimate flag defaults to false when reading older records.
* `provider`, actual selected `height`, preferred `audioLanguage`, `duration`, `options`.
* Read-only `playableSeconds`: the contiguous saved HLS duration supported by video, selected
  audio, keys/maps and an initial selected subtitle segment. Missing values decode as zero.
  For a partial MP4 the exact ready duration is unknown (zero); completion uses its duration.
* Optional `error` and nonfatal `warnings`.
* `request`, ready to pass to the existing PlaybackScreen.

`downloads.record(for: request)` finds the latest matching movie/episode. Duplicate queued,
active, paused, or completed enqueue requests return the existing ID. Failed/cancelled
records can be retried with their original ID. Episode identities are independent.
`storageError` reports a metadata persistence problem; `isRestoring` describes startup recovery.

Opening PlaybackScreen with the same request automatically checks for a completed download,
then a playable downloading/paused record, before any TMDB or provider request. Completed
MP4 plays from a file URL. Saved HLS plays through the
existing loopback server with disk reads only, including HTTP ranges and seek support.
`localURL(for:)` exposes the saved entry file, but an HLS file URL should not be given directly
to AVPlayer; use PlaybackScreen or `offlinePlayback(for:)`, and stop the returned lease when done.
`subtitleURLs(for:)` exposes saved sidecars for a custom subtitle renderer. MP4 sidecars are
saved but the existing native MP4 subtitle menu still does not display external captions.
HLS subtitle renditions are included in the saved playlists.

For partial HLS, `offlinePlayback(for:)` returns a playback-scoped MediaRelay serving EVENT
playlists with only contiguous finished segments from the start. Missing segments, keys or
initialization files stop the prefix; out-of-order files are never advertised. Audio is
interleaved by presentation time and readiness uses the common audio/video duration. Selected
English captions remain in the local master. An initial empty selected rendition defers local
playback until it is usable. Media sequence, target duration, IVs, map ranges and discontinuities
are retained; EXT-X-START requests the beginning. Playlists only append, remain without ENDLIST
while downloading/paused, and receive ENDLIST at completion. Repeated reloads use no-store and
the same URL, allowing AVPlayer to buffer at the saved edge and resume when new files arrive.
Pausing does not resume the download automatically.

Each partial playback lease hard-links immutable saved resources into a temporary directory
(copies only if linking is unavailable), so compatible signed-URL refreshes, removal or
cancellation cannot invalidate already advertised media. The existing retry/key checks remain.
An incompatible encode/key freezes the old lease instead of splicing formats or rewriting its
EVENT; reopen playback to use the new encode. Closing the relay releases its temporary files.

Partial MP4 requires an accessible saved prefix, a fully saved moov atom before mdat, and initial
media bytes. The relay advertises the known total, serves saved bytes, and waits for more bytes
at the edge, including future range requests. New bytes append on the same playback file inode;
a changed prefix freezes the lease. Apple-owned in-flight temporary bytes are not exposed by
URLSession; if there is no saved prefix or fast-start metadata, return nil for online fallback.
RemoteLog records partial HLS segment counts/ready minutes or MP4 available bytes.

## Transfer behavior

* MovieBox: chosen MP4 plus optional English sidecar, with signed request headers preserved.
* VixSrc/KissKH: a finite VOD playlist graph, one quality, preferred audio, full English subtitle
  rendition when available, initialization files, segments, and AES-128 identity keys. Native
  caption files are retained. Byte ranges are fetched into separate files and local offsets
  rebased to zero. SAMPLE-AES/FairPlay and live streams are rejected.
* Original audio is preferred for films and Korean/Japanese shows unless the caller supplies
  another language. Other shows still prefer English. If unavailable, use the provider default/
  first rendition. Only one audio rendition and English subtitles are selected.
* Requested quality is a ceiling where possible; the lowest available rendition is the fallback
  when every rendition exceeds it. `height` is the actual selected quality, not the request.
* Downloads use an iOS background URLSession directly against the provider, never the playback
  relay. No player or media warmup is started. KissKH may still need its existing blocked-media
  token WebView while preparing a source.
* One title at a time, a 32-task ordered window in the foreground, and up to 500 queued file
  tasks when leaving the foreground or refilling during a background wake. The four connection
  limit per host and Wi-Fi default remain unchanged; queued tasks are not simultaneous sockets.
  Transfer bodies go to disk. Offline serving uses one 64 KB chunk per socket write.
  HLS requests interleave renditions from the start, with keys/maps before their segments. The
  foreground window remains anchored at the first unfinished resource while retries run.
  Already queued background tasks continue when the app returns; new foreground tasks use 32.
* DownloadManager observes willResignActive to prepare tasks before background discretionary
  scheduling applies, and didEnterBackground as a fallback. A short UIKit execution assertion
  surrounds queue creation, with a two-second deadline and a remaining-time check, then ends
  exactly once. If time is denied/exhausted, existing tasks remain intact. An assertion does
  not make transfers created in the background nondiscretionary; iOS still decides their timing.
* Preparation/resolution requires the app to be running. iOS owns scheduled file transfers and
  can wake the app to commit files/schedule more segments. The app delegate reconnects the
  background session. iOS scheduling and force quitting can delay work until the next launch.
* The delegate counts pending terminal callbacks before they reach the main actor. File
  validation/commit remains serial, but backlog progress, ready duration and playback snapshots
  publish at delivery boundaries rather than per segment. Foreground entry adds a barrier on
  the delegate queue and the main actor delivery chain. Background event delivery waits for
  its finish marker, refills a large batch, publishes/persists progress and only then calls
  UIKit's completion handler. Live foreground progress retains its normal throttling.
  RemoteLog reports background queue counts, wake completion counts and foreground drain time.
* Pause suspends scheduled tasks and preserves completed files. HTTP 408/429/5xx and transient
  networking errors receive three retries with 2/8/30 second minimum delays. Retry-After is
  honored up to five minutes; background tasks own the delay via earliestBeginDate.
* HTTP 206 succeeds for ordinary segments and playlist byte ranges. Content-Range must match
  the requested region, byte count, saved prefix and total. A raw tail is appended at its
  requested offset; a temporary file already assembled by URLSession is not appended twice.
  Incomplete ranges retain a private prefix and expected length, then request the remaining
  bytes. Prefixes survive pause/relaunch and compatible source refreshes. HTTP 200 replaces
  the partial file from zero (and crops a declared playlist range where necessary). Only
  complete, validated resources count as finished. RemoteLog includes segment names and
  resumed byte offsets, including URLSession's didResumeAtOffset notifications.
* HTTP 401/403/410 triggers source refresh with the same provider, quality and audio selection.
  A refresh that needs provider resolution waits in queued state while backgrounded and resumes
  automatically on processQueue when active. Temporary daemon disconnections and exhausted
  background transient retries also wait rather than becoming failed merely due to backgrounding.
* Refresh retains completed resources only if the local playlist graph, timeline, paths and
  rendition match, and freshly fetched AES keys match saved keys. Signing query fields may
  change. A changed encode/key restarts safely with a warning. Replacement files are linked into
  a new attempt directory before the metadata pointer is committed; late callbacks can't alter it.
  Explicit Retry follows the same preservation rules. Persistent failures remain bounded.
* Private recovery.json stores retry budgets, refresh intent and sanitized HTTP/network codes
  across relaunch. Completion handlers are dispatched once on the main actor after the serial
  delegate delivery pipeline finishes committing files. No signed URL appears in diagnostics.
* Files and metadata live in Application Support/Downloads, outside purgeable caches and excluded
  from backups. Files inherit protection available after the first device unlock. Signed plans
  are discarded on successful completion. Late attempt callbacks cannot revive removed jobs.
* HLS `bytesExpected` is populated before transfers where possible: sum exact declared byte
  ranges and AES keys, then HEAD remaining resources using the same headers/cellular policy.
  HEAD has at most eight concurrent probes and one three-second deadline. Missing lengths,
  unsupported HEAD, and probe failures never fail a record. Fall back to the chosen variant's
  AVERAGE-BANDWIDTH or BANDWIDTH multiplied by media duration / 8. An explicit separate audio
  rate is added; standard STREAM-INF aggregate rates already include audio. Missing subtitle
  and initialization sizes have conservative estimates. Exact HEAD/range sizes are retained
  and real GET lengths/completed file sizes refine remaining estimates per rendition. The flag
  is cleared once every resource has a real size, including at completion. A direct media
  playlist with neither HEAD lengths nor bandwidth stays unknown until real response sizes
  permit extrapolation. Private plan metadata persists sizing across relaunch.
* HLS `progress` remains based on finished resources and active task fractions; callers can
  display `bytesExpected` directly with its estimate flag. MP4 progress uses Content-Length.
  RemoteLog records the size method/total, retry and expired-source recovery warnings, and
  terminal failures with NSError details on the main actor. Signed query strings and
  credentials are redacted; per-segment progress and existing state logs are not duplicated.

## Verification

From WSL in the repository:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Sources/Velvet/DownloadSize.swift \
  Verification/DownloadChecks.swift \
  -o .build/velvet-download-checks
.build/velvet-download-checks
```

The portable checks cover quality/language/subtitle selection, a closed local HLS graph,
AES keys, initialization maps, exact byte-range requests/rebasing and ignored-Range cropping,
signed MP4 headers, Codable plans,
range parsing, traversal/symlink rejection, invalid media responses, and SRT conversion.
Build the entire iOS app with `xtool dev build` as well.

For recovery policy and actual manager HTTP fault injection:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Sources/Velvet/DownloadSize.swift \
  Sources/Velvet/DownloadDiagnostics.swift Sources/Velvet/DownloadRecovery.swift \
  Verification/DownloadRecoveryChecks.swift -o .build/velvet-download-recovery-checks
.build/velvet-download-recovery-checks
python3 Verification/DownloadManagerFixture.py
python3 Verification/DownloadSizeFixture.py
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Sources/Velvet/DownloadSize.swift \
  Sources/Velvet/DownloadTransfer.swift Verification/DownloadTransferChecks.swift \
  -o .build/velvet-transfer-checks
.build/velvet-transfer-checks
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Sources/Velvet/DownloadSize.swift \
  Sources/Velvet/DownloadTransfer.swift Sources/Velvet/DownloadEvent.swift \
  Sources/Velvet/DownloadPlayback.swift Verification/DownloadEventChecks.swift \
  -o .build/velvet-event-checks
.build/velvet-event-checks
```

The manager fixture runs production recovery/delegate/file logic with small HTTP transfers,
substituting UIKit state, the storage root, provider resolution and the iOS-only background
transport. It verifies 503 recovery, 403 while backgrounded, relaunch, preserved segment request
counts, the 32-task foreground window, retry exhaustion/manual retry, and safe restart after AES key rotation.
It also verifies early exact HEAD totals, legacy DownloadRecord decoding, persisted estimate
flags, exact completion sizes, and RemoteLog diagnostics. The HEAD-only size fixture checks
headers, eight-probe concurrency, timeout/cancellation, unsupported/missing HEAD lengths,
bandwidth/audio fallbacks, actual-size refinement, and legacy plan decoding.
Transfer checks cover byte-for-byte 206 assembly, saved prefix/total consistency, ordinary
and bounded-range daemon assembly, nested app/daemon resume without duplicated bytes, 200
restart, and malformed/missing Content-Range. The manager's HTTP fixture also covers ordinary
206 responses, ranged continuation, 200 restart, partial relaunch, partial reuse after 403
refresh, exact final bytes, and resumed-segment RemoteLog entries.
EVENT checks cover append-only growth, gaps, audio alignment, subtitles, rotating keys, maps,
source refresh, completion, pinned file lifetime, MP4 atom ordering and progressive append.
The manager fixture checks paused partial playback via the unchanged API, EVENT growth through
completion, default duration decoding, removal/cleanup, and front/tail-moov MP4 playback/fallback.
Its 700-segment case holds delivery while HTTP transfers finish, verifies 500 tasks prepared
before background, denied/exhausted execution time, balanced assertion release, a single progress
publication for 500 staged completions, restored foreground scheduling, large wake refill, lifecycle
logs and UIKit completion after file commits. The fixture uses Linux's local temporary filesystem
so Windows mount metadata latency does not dominate drain timing. It does not emulate Apple's
background daemon, discretion policies, actual suspension or earliestBeginDate timing.

`DownloadLiveChecks.swift` is an opt-in HTTP-only compatibility check for VixSrc HLS and
MovieBox MP4. Compile it with StreamSupport, StreamProviders, StreamPlaylist, DownloadPlan
and DownloadSize;
it resolves fresh sources and checks the planned resource graph without full media downloads.

Physical iPhone verification remains necessary after attaching the UI: complete one MP4 and
one encrypted HLS download, background/lock and relaunch, pause/resume, cancel during preparation
and transfer, retry an expired link, delete, and play/seek in airplane mode. Verify Japanese or
Korean audio and English HLS captions. Do not infer physical device success from a build.
Also play an active/paused download, reach the saved edge and resume downloading, complete it
without reopening the player, and verify audio/subtitles, seeking, PiP and relay cleanup.
For background throughput, leave during a long HLS download, confirm the queued-count log,
remain away beyond 32 segments, then reopen and check that progress jumps to committed bytes.
