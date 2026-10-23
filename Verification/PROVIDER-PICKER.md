# Player provider picker

The gear menu keeps its quality choices and adds a Provider submenu. The current
provider is checked even when the separate Show Video Source preference is off.
No other page layouts or automatic source priorities change.

Availability is checked for the exact TMDB media type, ID, season, and episode using
the existing provider resolvers, title matching, manifests, headers, and bounded
stream samples. The menu only offers the existing category's candidate providers.
Opening the gear menu starts checks of alternatives sequentially, without stopping
the current video. There are no extra probes during initial playback resolution.

* Current identifies the active source.
* Not checked and Checking indicate pending discovery.
* Available means the resolver returned a verified source. It cannot guarantee
  future CDN availability or every device codec.
* Couldn't verify remains selectable and retryable: missing media, connectivity,
  verification, and token failures must not be conflated with permanent lack of support.
* Korean sources without native full English subtitles have an explicit caveat.
* Downloaded remains available after switching a local playback session online.

Each alternative probe has a 20 second deadline, uses the existing bounded network
loader, and does not create an AVPlayer. NetMirror checks use prepared sessions and
never wait for native verification. An explicit NetMirror selection may await session
preparation while the current video continues. Checks are canceled on close or selection.
Verified sources remain in memory for at most 60 seconds for immediate switching;
URLs and credentials are never persisted or logged. Results from a different episode
or a canceled check generation cannot populate the current menu. UIKit's
[visible menu update API](https://developer.apple.com/documentation/uikit/uicontextmenuinteraction/updatevisiblemenu(_:))
updates the status labels while the menu is open.

Explicit selection resolves only the chosen provider. Resolution or relay startup
failure leaves the original player and relay intact and presents a retryable alert.
After successful resolution, the new player takes the old player's latest position,
duration, paused state, speed, quality, and track choices. Old playback resources are
stopped at handoff. Quality and track choices unsupported by the new source follow
the player's existing fallback behavior. Cross-provider edits or intros may have
different timelines; seconds are carried over without an assumed scene alignment.
Try Again retains the chosen provider for this player session; a new session still
uses the configured automatic priority. AVPlayer errors after handoff use the existing
player error and Try Again flow.

Portable checks:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/PlaybackProviders.swift \
  Verification/PlaybackProvidersChecks.swift -o .build/playback-providers-checks
.build/playback-providers-checks
python3 Verification/ProviderSwitchFixture.py
python3 Verification/PlayerResumeFixture.py
```

The switching fixture executes the actual PlaybackScreen switch method with controlled
player and relay boundaries. It covers late position capture, cached source reuse,
success, failure, cancellation, choices, paused playback, display state, and cleanup.
The availability checks cover lazy exact-episode probes, retries, cache expiration,
stale generations, Korean subtitle caveats, and the local playback choice.

Physical validation: open Carrie, open gear then Provider, wait for statuses, switch
between working sources while playing and paused, confirm the provider display and
retained position, and close during discovery. Repeat with downloaded playback and
a Korean episode. Desktop resolver results do not establish iPhone codec or menu behavior.
