# Native player rotation

The reported symptom is an iOS black screen with a spinner followed by the lock screen when
rotating playback opened from Continue Watching. This is consistent with a system interface
restart; the app's MetricKit data has not established an exact system crash signature.

## Changes

Continue Watching still uses the same card, request and resume point. Its presentation state
and full-screen cover are now owned by RootView above TabView, rather than HomeView's
navigation hierarchy, so Home/Continue Watching relayout does not own the active presentation.
Hero, details and download entry points retain their existing presentation and layout.

`PlayerOrientationObserver` supplies UIKit presentation and rotation lifecycle callbacks.
Initial geometry requests wait until the presented controller appears. The application's
supported orientation mask remains `allButUpsideDown` throughout that player presentation;
device orientation notifications no longer repeatedly change it during a rotation.

Manual scene requests use the player's own window scene, coalesce pending requests and wait
for active UIKit transitions. Closing requests portrait and dismisses after transition completion;
it no longer races a 450 ms dismissal against a 600 ms geometry queue. The portrait browsing
mask is restored after UIKit reports that the player disappeared. Stale controllers cannot
change the orientation of a newer player. Rejections and lifecycle transitions are logged under
the `rotation` category without provider URLs or credentials.

The existing glass controls stay present while rotating. Their auto-hide timer is suspended
during the transition and resumed afterward. The rotate button does not animate its press
scale/glow at the same time as the system geometry transition. Other controls keep their
existing appearance and behavior.

## Verification

The complete iOS target must compile with `bash build.sh`. Automated HTTP/provider checks
cannot reproduce a UIKit/SpringBoard rendering restart. Physical iPhone validation is required:

1. Resume a movie and an episode from Continue Watching; check the saved playback positions.
2. With rotation lock enabled, use the player's rotate button in both directions.
3. With rotation lock disabled, turn the phone in both directions.
4. Rotate and immediately close, then reopen from Continue Watching. Check portrait browsing
   and the remembered player orientation. Repeat rapid rotations without overlapping transitions.
5. Repeat from details, hero Play and an offline download, including a remembered landscape opening.
6. Keep a player open through several ten-second progress saves and a Continue Watching reorder.

Inspect `rotation` log entries for presentation, request, transition begin/end and dismissal.
A physical-device pass is still necessary before treating the system restart as resolved.
