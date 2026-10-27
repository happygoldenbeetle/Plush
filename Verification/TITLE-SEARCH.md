# Shared title search

NetMirror's verified mobile resolver and catalog/CDN resolver, MovieBox and KissKH now use
`StreamTitleSearch.queries` from `StreamSupport.swift`. VixSrc and VidSrc continue to use
TMDB IDs directly.

The builder retains the original name, adds readable punctuation variants and uses TMDB
aliases, then adds accent and width variants when needed. Apostrophes join letters while
separators become spaces. Meaningful letters and numbers are retained, including non Latin
titles. KissKH appends the requested season to each query.

Query deduplication folds only capitalization and whitespace. It does not use the more
aggressive result matching key: `(500) Days of Summer` and `500 Days of Summer` remain
distinct requests. At most three distinct supplied names produce eight queries per catalog.
Sequential providers stop after finding matching results. NetMirror's mobile catalog
searches remain concurrent within a catalog.

`StreamTitleSearch.matches` centralizes the existing exact normalized title/alias check.
MovieBox and NetMirror retain their existing year, media type, language and episode guards.
KissKH retains its explicit season, episode and country checks. Broader queries do not
authorize partial title matches, wrong numbered sequels or unrelated results.

A failed search query no longer stops all alternative queries. Cancellation still stops
immediately, and NetMirror session failures still enter its existing renewal path. If no
query finds a match and at least one request failed, the error is retained rather than
claiming confirmed absence.

Portable shared checks:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/StreamSupport.swift Sources/Plush/StreamProviders.swift \
  Verification/TitleSearchChecks.swift -o /tmp/title-search-checks
/tmp/title-search-checks
```

The existing `NetMirrorChecks` fixture now exercises both parenthesized and hyphenated
titles whose original query fails while the cleaned query succeeds. `NetMirrorCDNChecks`
also tests the cleaned catalog query. Use the commands in `NETMIRROR.md` to compile those
checks. Its optional `--search-live` flag verifies the correct 2009 Summer catalog entry
without requesting a movie stream or a session.

The shared checks cover accents, whitespace, apostrophes, colons, brackets, Unicode width,
original language names, alternate titles, meaningful numbers, KissKH season suffixes and
the request budget. Wrong year/type and numbered sequel checks remain covered.

Physical iPhone playback is a separate check: open the film with the existing verified
NetMirror session and confirm the logs resolve NetMirror before falling back. Live catalog
matching and successful compilation alone do not prove device playback.
