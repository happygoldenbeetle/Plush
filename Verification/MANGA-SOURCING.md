# Manga sourcing and reader handoff

Kitsu remains the catalog and metadata provider. MangaDex provides chapter releases and
chapter image manifests directly to the native app through its public API. No proxy server,
API key, or MangaDex account is needed. This change adds no reader or UI changes.
The existing Read button still opens publication links until the reader is connected.

## Reader entry point

```swift
let details = try await Kitsu.details(manga)
guard let source = try await MangaDex.shared.resolve(details.sourceQuery) else {
    // No confidently matched MangaDex edition. Offer another title or a retry/search action.
    return
}
let feed = try await MangaDex.shared.chapters(mangaID: source.id)
guard let chapter = feed.chapters.first else {
    // This title has no hosted English chapters. Do not promise catalog chapter counts are available.
    return
}
let manifest = try await MangaDex.shared.pages(for: chapter)
// Render manifest.pages in their existing order. Each page has a URL and one based number.
```

For an entry point that has only a `Manga` card, use
`let query = try await Kitsu.sourceQuery(manga)` instead of fetching recommendations and
publication links through `details`. Both entry points use the same cached Kitsu document.
Keep the catalog's Kitsu ID for the shelf/history; store MangaDex manga/chapter UUIDs separately.

Matching checks MangaDex's `kt` Kitsu ID or slug, followed by its `mal` MyAnimeList mapping.
If cross references are missing, it accepts only a unique exact normalized title/alias with
no conflicting mapping or known publication year. It does not choose the first fuzzy
search result. `MangaSourceError.ambiguous([MangaDexTitle])` exposes edition choices for the
reader's selection UI. Network failures throw; only a completed search without a match
returns nil. Search tries up to four distinct Kitsu aliases and three result pages per alias.

## Chapters and pages

* `chapters(mangaID:language:offset:limit:includeExternal:refresh:)` fetches a page, with
  English as the default language. Limits are 1 through 500. Render an empty filtered page
  and still follow `nextOffset` if present; it advances by the raw API result count.
* `allChapters(mangaID:language:includeExternal:)` explicitly follows every feed page and
  propagates failures instead of returning an incomplete list. Prefer individual pages for
  large catalogs. The API supplies volume then chapter then publication order, ascending.
* Chapter UUIDs identify releases. Preserve alternate translations by different groups.
  `number` and `volume` are strings: fractions, specials, and missing values are valid.
* Future, unavailable, wrong language, and empty hosted chapters are excluded. External
  publisher chapters are excluded by default. Opt in with `includeExternal: true`, then open
  `chapter.externalURL` externally. `pages(for:)` throws `.externalChapter(URL)` for these.
* `pages(for:quality:refresh:)` resolves MangaDex@Home delivery URLs on demand, using
  `.dataSaver` by default. `.original` uses original images. Missing Data Saver variants
  fall back to originals. The manifest reports the actual quality chosen.
* URLs include the delivery server's signed path prefix. Never reconstruct these from
  a hardcoded host, sort their filenames, or persist them as permanent chapter URLs.
* Save progress using `chapter.id` plus `page.number`. Resolve again at `expiresAt` or on
  an image HTTP 403/404 with `pages(for: chapter, refresh: true)`. The service conservatively
  caches manifests for ten minutes, less than MangaDex's documented fifteen minute lease.
* Load images directly with URLSession/your image loader, without API authentication headers.
  Request only the visible pages plus a small prefetch window. This backend does not download
  every image when fetching a manifest.
* Use a cancellable `.task` for reader loading. The service is an actor, spaces API requests
  by 300 ms, caches searches for fifteen minutes and feeds for one minute, and surfaces
  HTTP 429 cooldowns as `.rateLimited(Date)`. Reuse `MangaDex.shared` in production.
* MangaDex searches/feeds request safe and suggestive content, matching the catalog's
  exclusion of adult titles. Kitsu metadata remains independent of MangaDex availability.

## Attribution for the reader

Display `MangaDex` linked to `source.url` as the source, and the release's `chapter.groups`
names linked to each group's `url`. The backend retains the group names/IDs for this purpose.
Honor content removal requests and do not substitute removed chapters with cached copies.
MangaDex's API use policy also prohibits ads and paid services. The existing UI is untouched;
the reader must display these credits when it is built.

Current primary references:

* [MangaDex API documentation](https://api.mangadex.org/docs/)
* [MangaDex OpenAPI specification](https://api.mangadex.org/docs/static/api.yaml)
* [MangaDex link keys, including Kitsu and MyAnimeList](https://gitlab.com/mangadex-pub/mangadex-api-docs/blob/main/3-enumerations.md)

## Verification

From WSL at `/mnt/d/ipa/Velvet`:

```bash
python3 Verification/MangaSourceFixture.py
python3 Verification/MangaSourceFixture.py --live
bash build.sh
```

The fixture compiles the real Swift 6 sourcing and Kitsu code against a local HTTP fixture.
It checks matching conflicts/ambiguity, search/feed pagination, duplicate releases,
language/date/availability filtering, attribution, external links, page ordering, signed
path prefixes, image quality fallback, expiration/refresh, service errors, and rate cooldowns.
The live check resolves Kitsu's Yotsuba title to MangaDex, fetches a small English chapter
feed and one image manifest, then sends HEAD for only its first image. It does not download
a full chapter. Network availability and MangaDex's catalog can change.

Verification passed with Kitsu ID `272`, MangaDex ID
`58be6aa6-06cb-4ca5-bd20-f1392ce451fb`, English chapter 1, 48 image URLs, first image HEAD 200.
Physical iPhone reader rendering remains for the reader implementation.
