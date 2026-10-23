# Recover completed Documents downloads

The October 21 build 189 device logs record the migration of Spider-Man: Brand New Day,
True Beauty S1E1, and Doraemon S1E1 into Documents/Movies and Documents/Shows. Later builds
stopped decoding `DownloadRecord.savedLocation`, only searched the private transfer directory,
and rejected readable filenames. `offlinePlayback` marked a completed download failed and
returned nil, so `LocalPlayback.resolve` silently continued to an online provider. Build 296
logs show this exact sequence for True Beauty: missing file, then NetMirror resolution.

The Home Screen cache action only clears image/HTTP caches, in-memory metadata, and Caches/Feeds.
It does not target either permanent download location. There is no evidence it deleted the media.

## Recovery behavior

* Decode and preserve the original `savedLocation` format: relative folder components, entry
  filename, and a map of owned filenames to exact sizes. Absolute iOS container paths are not saved.
* If intermediate builds discarded that optional metadata, recover it from the existing private
  Downloads/<record UUID>/publication.json receipt, requiring the current attempt UUID to match.
* Validate every published file off the main thread before repairing completed or wrongly failed
  records. Persist the recovered location and restore completed status without contacting a provider.
* Use Documents for recovered HLS/MP4 playback and subtitle lookup, keeping new transfers in
  Application Support. This repair does not move, replace, or download media.
* Accept readable/Unicode entry filenames with path and symlink confinement, and decode escaped
  loopback request paths. Files sharing remains disabled at the user's request. Internal Documents
  access, offline recovery and deletion do not require public document sharing.
* A completed download that is genuinely missing throws an offline error. Repeated taps on the
  failed record do not silently stream it. An explicit download retry remains available.
* Explicit removal deletes only manifest-owned media and preserves unrelated Files content.

The compatibility receipt and existing bytes must still be present for automatic recovery if
the saved metadata was discarded. Files already deleted from the phone cannot be restored by
this change. The first launch logs each reconnection or why a location cannot be validated.

## Checks

Run under WSL from this project:

```sh
python3 Verification/DownloadManagerFixture.py --documents-only
python3 Verification/DownloadManagerFixture.py
```

The adapted actual manager fixture verifies receipt recovery after metadata loss, repair of a
failed completed download, persisted recovery across launches, HLS and MP4 local paths,
spaces/Unicode filenames, complete dependency validation, repeated missing-file errors without
provider resolution, stale-attempt receipt rejection, path/symlink protection, and removal that
preserves unrelated files. The full suite also covers background completion ordering, pause,
resume, partial playback, token refresh, encryption key changes, and HTTP ranges.

The Linux fixture adapts UIKit/background-session boundaries and stubs the player/relay;
the full iOS build checks the real implementation. A phone test must confirm actual byte
presence, reconnection logs, Files privacy, airplane-mode playback, subtitles and seeking.
