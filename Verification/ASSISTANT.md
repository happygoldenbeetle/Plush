# List assistant

The Assistant tab (between Home and My List) adds titles to My List from a plain request, in a
folder when one is named. Code: `Sources/Plush/Assistant.swift` (requests, Wikipedia, TMDB
matching, ordering) and `Sources/Plush/AssistantView.swift` (the tab and saving).

## How a request runs

1. **Plan:** the model names up to three English Wikipedia pages to read (or none). An unreadable
   reply skips this step.
2. **Read:** each page's best search hit is fetched as wikitext, with citations and comments
   stripped, capped at 24,000 characters.
3. **Pick:** the model returns JSON: folder, order, and titles with type, first-release year and,
   for a show needed only from a later season, the season.
4. **Match:** each title is searched on TMDB by type and year, then by type, then multi search,
   preferring the same normalized name. A show's season sorts by that season's first air date.
   Duplicates collapse to the first spot. Titles not found are listed as missing.
5. **Confirm:** the list shows with each title ticked unless it's watched or not out yet. The
   folder name can be edited or cleared. Nothing is saved until Add is tapped. An existing folder
   with the same name gets the titles on its end.

Both model calls are plain JSON replies (no tool calling), so small free models work. Each call
retries once, except for a bad key, no credit or a rate limit.

## Settings

Settings › Assistant holds the OpenRouter key (in the Keychain, never synced or logged) and the
model id. The default `openrouter/free` routes to whichever free model is available. Free models
have daily limits and can take a minute or two.

## Checks

Offline decoding and matching checks, plus an optional live run through OpenRouter, Wikipedia and
TMDB (needs `OPENROUTER_API_KEY`). In WSL:

```sh
/opt/swift/usr/bin/swiftc -swift-version 6 \
  Sources/Plush/Assistant.swift Verification/AssistantFixture.swift \
  Verification/AssistantChecks.swift -o temp/assistant-checks
./temp/assistant-checks            # offline
./temp/assistant-checks --live     # MCU example; or pass your own request last
```

Live run on 2026-11-07 (`openrouter/free`, 77 s): 15 MCU titles from Secret Invasion to
Spider-Man: Brand New Day, in release order, with Loki and What If...? placed at their season 2
dates.
