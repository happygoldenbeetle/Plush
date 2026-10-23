# Resume through fixed quality changes

Carrie S1 E1 was reported to restart when VixSrc was selected with a fixed quality.
Build 300 phone logs show a VixSrc handoff followed by a 1080p item reload. The old
player code copied the old item's current time during that reload even when a resume
seek was still pending. That time could still be zero. It also sought the replacement
before readiness and ignored interrupted seek completion results.

The player now carries the pending resume or user seek into every replacement item,
waits for that item to become ready, and ignores callbacks from replaced items. A
current item's interrupted seek retries twice with a short delay; repeated failure
reports an error while retaining the position. Consecutive quality changes preserve
playback intent, and paused quality changes remain paused. Opening, reload, and seek
logs include positions to diagnose the device result. UI and provider routing are unchanged.

Apple documents that an interrupted seek reports `finished == false` in its
[seek completion handler](https://developer.apple.com/documentation/avfoundation/avplayeritem/seek(to:completionhandler:)).

Run the deterministic regression from WSL:

```sh
python3 Verification/PlayerResumeFixture.py
# Expected regression failure against build 300:
python3 Verification/PlayerResumeFixture.py --before
```

The fixture extracts the actual seek, item readiness, and replacement methods from
PlayerView.swift and supplies controlled AVPlayer boundaries. It covers a pending
resume at the old item's zero position, startup before readiness, successive quality
changes, stale callbacks, a newer user seek, bounded interruption recovery, and paused
reloads. It fetches no media. Against build 300's code it fails with
`quality reload lost the pending resume target`.

The iOS build verifies real AVFoundation types. Physical validation remains: leave
Carrie partway through, close it, reopen from Continue Watching with 1080p selected,
and confirm the logged completed seek and on-screen position. Repeat with Auto and
with a quality change while paused. A brief rewind of five seconds is intentional.
