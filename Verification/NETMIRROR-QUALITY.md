# NetMirror and VixSrc quality comparison

Measured October 23, 2026, using The Good, the Bad and the Ugly, TMDB 429.
NetMirror's Prime catalog lists the same title as 1967 rather than TMDB's 1966.
The comparison probe explicitly matched that entry without the app's exact-year filter;
the production title/year matcher was not changed by this quality fix.

| Measurement | NetMirror FHD | VixSrc 1080p |
| --- | --- | --- |
| Playlist dimensions | 1920 x 1080 | 1920 x 1080 |
| Decoded video dimensions | 1920 x 816 | 1920 x 816 |
| Video codec and profile | H.264 High | H.264 High |
| Frame rate | 24000/1001, about 23.976 fps | 24000/1001, about 23.976 fps |
| Playlist BANDWIDTH | 1,000,000 bps | 4,500,000 bps |
| First video segment duration | 9.384 seconds | 8.008 seconds |
| Video segment bytes | 1,553,632 | 1,516,976 |
| Measured segment rate including container overhead | about 1.32 Mbps | about 1.52 Mbps |

The playlist bandwidth values are provider declarations, not measured whole-movie averages.
The opening segments contain different studio-logo sequences, so neither their bitrates nor
single frames establish a fair perceptual-quality ranking. Equal decoded dimensions also do
not imply equal detail, compression quality, transfer, or color treatment. The shorter active
height is the widescreen image; these measurements do not mean one provider is merely 720p.

The probe bounded video reads to at most 2 MiB per provider, downloaded about 3 MB total,
and saved video-only clips of approximately four seconds. FFprobe inspected locally saved
bytes, following its [stream and format inspection documentation](https://ffmpeg.org/ffprobe.html).
No full movie was downloaded, and no video was sent through the Worker. Test artifacts and
signed upstream manifests remain under ignored `.build/quality-comparison/`; signed URLs
and provider session credentials must not be committed.

## Confirmed FHD request bug

The first-party NetMirror FHD URL returned HTTP 200 and an HLS header but only audio
renditions when fetched without `Cookie: hd=on`. There was no video variant or segment.
The identical URL with that public preference cookie returned a 1920x1080 video variant,
whose actual media sample decoded to 1920x816. The preference is independent of the secret
session cookie; this check required no session cookie on the quality-root request.

The initial 720p root was fetched through the native provider's session-aware request, which
already included the preference. Unselected quality roots were loaded lazily through the relay
using cookie-free headers, causing the FHD-only regression.

The provider now attaches only `hd=on` to first-party quality-root headers. Session credentials
remain absent, and foreign CDN roots and child resources retain cookie-free source headers.
If a selected quality fails, the player returns to Auto and clears the selection rather than
continuing to label a fallback stream 1080p. Player diagnostics record actual presentation
dimensions and the indicated bitrate separately from the selected quality label.

Swift fixtures reproduce the audio-only response without the preference, validate the 1080p
variant with it, and check that foreign CDN quality headers receive no cookie. A physical
iPhone test still needs to confirm the 1080p switch, audio, subtitles, resume, and truthful Auto
fallback. Source priority, page layouts, and default starting quality are unchanged.
