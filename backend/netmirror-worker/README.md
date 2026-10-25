# Plush NetMirror Worker

## Playlist reconstruction

`POST /v1/rebuild` performs build 315's audio timeline and video segment reconstruction on
Cloudflare. The phone supplies `{id, catalog, master}` after its existing metadata/title matching.
On October 25, all working discovery hosts returned `tv.imgcdn.kim`, whose search, post and
HLS metadata endpoints returned HTTP 403 from a real Cloudflare preview. Some direct CDNs
also refused Cloudflare, while the tested My Demon gateway served valid audio/video bytes.
Consequently this is a cloud reconstruction adapter, not a cloud title search or session bypass.

The Worker fetches audio in parallel, probes video with at most 1024 bytes per sample, finds
the real video end, and returns complete masters, generated video playlists, audio, subtitles,
qualities and duration. It preserves build 315's inferred timing behavior. Full videos continue
to stream directly to the phone. Independent requests run through four slots; timeline binary
search still has sequential dependencies. No two-to-three-second latency is promised.

Input is limited to 128 KiB and validated before fetching. Only fixed HTTPS `freecdnN.top`
host patterns and matching content/audio paths can be requested; redirects are never followed.
No client cookies, authorization or arbitrary fetch URL are forwarded. Rebuilds have an
eight-second deadline, a 48-subrequest budget, bounded audio bodies, no response cache, and
a separate 12-request-per-minute IP limit. Errors return safe codes without media URLs.
The app must retain its existing device reconstruction when a cloud request is unavailable.

The JavaScript port retains LooStream's MIT attribution in `LICENSE-LooStream.txt`.

Nineteen Node checks passed. A real Cloudflare remote preview reconstructed the saved
`81257205` CDN sample with a 2921.83-second inferred duration and three checked qualities.
The initial implementation took 7.53 seconds cold and 0.52 seconds on repeat; after batching
neighboring end probes, another request completed in 1.92 seconds. These include the local
Wrangler preview connection, exclude phone metadata matching, and are not iPhone timings.

## Historical session service

This Worker runs the existing anonymous HTTP verification flow ahead of playback. It stores
the issued session in a private Workers KV namespace. Every 15 minutes it checks that
NetMirror still accepts the session using Se7en playlist/HLS metadata, with no video read.
It refreshes rejected sessions and sessions with less than six hours remaining, and validates
new cookies before replacing the stored session. Temporary upstream failures preserve existing data.
It never proxies video and does not deploy Firebase Cloud Functions or alter database rules.
The Firebase project remains on Spark; the Worker and KV use the Cloudflare free account.

## Client access

`GET /v1/session` is available without sign in. It only returns an already prepared anonymous
NetMirror session; guest requests cannot initiate verification, write KV or refresh a session.
Requests are limited to 60 per minute per connecting IP at each Cloudflare location to reduce
repeated reads. Responses are not cached. No Firebase account, ID token or anonymous account
creation is needed, and the Firebase account/library sync integration is independent.

Plush first reuses a valid Keychain session. If one is unavailable, all users can fetch the
Worker's prepared session with a four-second total deadline. The same origin, user agent,
cookie domain and expiration checks apply before saving it locally. Rate limited requests and
failed, rejected, missing or expired cloud sessions retain the native verification path.
Worker fetching can retry later in the same app launch; known rejected cookie values are never
reimported in that launch. Automatic playback continues to the next provider while native
verification runs independently in the background, including when app preparation is already
running. Explicit NetMirror requests and download resolution can still wait for preparation.
Provider priority and UI remain unchanged.

`GET /health` returns only service availability. Administrative preparation and session export
require the separately stored `ADMIN_KEY` Worker secret, which must never be placed in the
app, Firebase user documents or Git. The development key is in the ignored `.build/` folder.

## Operations

```powershell
npm.cmd test
wrangler deploy
# Authorize as the Cloudflare account first when needed:
wrangler login
```

The committed Wrangler file records the project account, KV binding, read request limit and
refresh schedule. It contains no credential. `wrangler secret put ADMIN_KEY` sets or rotates
administrative access. Use the existing deployment and namespace instead of recreating them.

## Verified on October 22, 2026

The initial Worker preparation completed in 38.2 seconds. A subsequent private KV-backed
session fetch completed in 0.13 seconds. A native Swift HTTP check imported that cloud-issued
session from the laptop's connection with device bootstrap explicitly prohibited:

* Se7en (1995): 2.47 seconds to validated HLS, 7,607-second duration.
* Wednesday season 1 episode 2: 3.09 seconds, 2,931-second duration.

Each check read only 1,024 bytes of video. These are HTTP resolver measurements, not timings
from an iPhone. Native phone testing must confirm the guest Worker request, initial
playback, and that logs report `Using a cloud prepared session` on a fresh session.

Guest access was also checked live without Authorization or Cookie headers: session retrieval
returned HTTP 200 in 0.51 seconds, while both administrative endpoints returned HTTP 401.
The returned guest session resolved Se7en in 2.58 seconds and Wednesday S1E2 in 3.41 seconds,
again prohibiting local verification and limiting video reads to 1,024 bytes per title.

Node fixtures cover guest reads, admin authentication denial, request limits, missing sessions,
cookie scoping, redirect handling, issued expiry, metadata validation, rejection despite valid
cookie expiry, renewal on the schedule and preserving an existing session on failure.
Swift fixtures cover credential-free guest requests, the broker deadline, cloud import/persistence
and native recovery from invalid/rejected cloud data, renewed Worker fetches after initial
failure, rejected Keychain recovery through the Worker, and prompt automatic fallback while
native verification continues without cancellation.

The Worker depends on NetMirror accepting cloud requests and reusing the session from another
network. The live checks establish that this worked on the test connection; they do not promise
that provider behavior, network restrictions or session lifetime will stay the same.

The 15 minute schedule performs 96 small metadata checks a day. Healthy sessions are retained
until six hours before expiry, avoiding a new verification on every check. A new schedule can
take up to 15 minutes to propagate according to [Cloudflare's Cron documentation](https://developers.cloudflare.com/workers/configuration/cron-triggers/).
The scheduled KV workload remains below the [free KV limits](https://developers.cloudflare.com/kv/platform/limits/),
even if every scheduled check must replace the session. Guest reads retain the existing request limit.
