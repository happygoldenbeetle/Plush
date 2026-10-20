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
* `progress` in 0...1, `bytesReceived`, optional `bytesExpected`, `filesCompleted`, `filesExpected`.
* `provider`, actual selected `height`, preferred `audioLanguage`, `duration`, `options`.
* Optional `error` and nonfatal `warnings`.
* `request`, ready to pass to the existing PlaybackScreen.

`downloads.record(for: request)` finds the latest matching movie/episode. Duplicate queued,
active, paused, or completed enqueue requests return the existing ID. Failed/cancelled
records can be retried with their original ID. Episode identities are independent.
`storageError` reports a metadata persistence problem; `isRestoring` describes startup recovery.

Opening PlaybackScreen with the same request automatically checks for a completed download
before any TMDB or provider request. MP4 plays from a file URL. Saved HLS plays through the
existing loopback server with disk reads only, including HTTP ranges and seek support.
`localURL(for:)` exposes the saved entry file, but an HLS file URL should not be given directly
to AVPlayer; use PlaybackScreen or `offlinePlayback(for:)`, and stop the returned lease when done.
`subtitleURLs(for:)` exposes saved sidecars for a custom subtitle renderer. MP4 sidecars are
saved but the existing native MP4 subtitle menu still does not display external captions.
HLS subtitle renditions are included in the saved playlists.

## Transfer behavior

* MovieBox: chosen MP4 plus optional English sidecar, with signed request headers preserved.
* VixSrc/KissKH: a finite VOD playlist graph, one quality, preferred audio, full English subtitle
  rendition when available, initialization files, segments, and AES-128 identity keys. Native
  caption files and byte ranges are retained. SAMPLE-AES/FairPlay and live streams are rejected.
* Original audio is preferred for films and Korean/Japanese shows unless the caller supplies
  another language. Other shows still prefer English. If unavailable, use the provider default/
  first rendition. Only one audio rendition and English subtitles are selected.
* Requested quality is a ceiling where possible; the lowest available rendition is the fallback
  when every rendition exceeds it. `height` is the actual selected quality, not the request.
* Downloads use an iOS background URLSession directly against the provider, never the playback
  relay. No player or media warmup is started. KissKH may still need its existing blocked-media
  token WebView while preparing a source.
* One title at a time, at most 32 queued background file tasks per active title and a four
  connection limit per host, Wi-Fi only by default. Never enqueue the whole HLS catalog.
  Transfer bodies go to disk. Offline serving uses one 64 KB chunk per socket write.
* Preparation/resolution requires the app to be running. iOS owns scheduled file transfers and
  can wake the app to commit files/schedule more segments. The app delegate reconnects the
  background session. iOS scheduling and force quitting can delay work until the next launch.
* Pause suspends scheduled tasks and preserves completed files. HTTP 408/429/5xx and transient
  networking errors receive three retries with 2/8/30 second minimum delays. Retry-After is
  honored up to five minutes; background tasks own the delay via earliestBeginDate.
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
* Progress for HLS is an approximation based on finished resources and active task fractions.
  A final byte total is available at completion. MP4 progress uses the server's content length
  when provided. Network/provider errors and insufficient storage surface in record errors.

## Verification

From WSL in the repository:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Verification/DownloadChecks.swift \
  -o .build/velvet-download-checks
.build/velvet-download-checks
```

The portable checks cover quality/language/subtitle selection, a closed local HLS graph,
AES keys, initialization maps, byte-range deduplication, signed MP4 headers, Codable plans,
range parsing, traversal/symlink rejection, invalid media responses, and SRT conversion.
Build the entire iOS app with `xtool dev build` as well.

For recovery policy and actual manager HTTP fault injection:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Velvet/StreamSupport.swift Sources/Velvet/StreamPlaylist.swift \
  Sources/Velvet/DownloadPlan.swift Sources/Velvet/DownloadRecovery.swift \
  Verification/DownloadRecoveryChecks.swift -o .build/velvet-download-recovery-checks
.build/velvet-download-recovery-checks
python3 Verification/DownloadManagerFixture.py
```

The manager fixture runs production recovery/delegate/file logic with small HTTP transfers,
substituting UIKit state, the storage root, provider resolution and the iOS-only background
transport. It verifies 503 recovery, 403 while backgrounded, relaunch, preserved segment request
counts, a 32-task cap, retry exhaustion/manual retry, and safe restart after AES key rotation.
It does not emulate iOS background scheduling or earliestBeginDate timing.

`DownloadLiveChecks.swift` is an opt-in HTTP-only compatibility check for VixSrc HLS and
MovieBox MP4. Compile it with StreamSupport, StreamProviders, StreamPlaylist and DownloadPlan;
it resolves fresh sources and checks the planned resource graph without full media downloads.

Physical iPhone verification remains necessary after attaching the UI: complete one MP4 and
one encrypted HLS download, background/lock and relaunch, pause/resume, cancel during preparation
and transfer, retry an expired link, delete, and play/seek in airplane mode. Verify Japanese or
Korean audio and English HLS captions. Do not infer physical device success from a build.
