# Plush NetMirror session Worker

This Worker runs the existing anonymous HTTP verification flow ahead of playback. It stores
the issued session in a private Workers KV namespace and refreshes it every six hours.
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
There is no provider reorder, player replacement or UI change.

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
cookie scoping, redirect handling, issued expiry and preserving an existing session on failure.
Swift fixtures cover credential-free guest requests, the broker deadline, cloud import/persistence
and native recovery from invalid/rejected cloud data.

The Worker depends on NetMirror accepting cloud requests and reusing the session from another
network. The live checks establish that this worked on the test connection; they do not promise
that provider behavior, network restrictions or session lifetime will stay the same.
