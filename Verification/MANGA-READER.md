# Manga reader

`Sources/Velvet/MangaReader.swift` is a page-curl chapter reader that knows nothing about where
pages come from. It isn't opened from anywhere yet; connecting it is the source's job.

## Opening a chapter

```swift
@State private var chapter: ReaderChapter?

.fullScreenCover(item: $chapter) { MangaReaderView(chapter: $0) }

chapter = ReaderChapter(
    id: "stable-chapter-id",          // where the reader left off is saved under this
    title: "Chapter 12",
    subtitle: manga.title,
    pages: { refresh in try await /* page image URLs, in reading order */ },
    next: { try await /* the following ReaderChapter, or nil */ }
)
```

- `pages(false)` is called on open. If a page's image fails, the reader calls `pages(true)`
  once for all pages failing together, and at most once every 20 seconds. A refreshed list
  is used only if it has the same number of pages.
- File URLs and HTTP(S) URLs both work. Images are fetched with no auth headers and no disk
  cache, then decoded at a maximum of 3000 px. Up to 8 decoded pages are kept in memory, and
  the next two pages and the previous one are prefetched.
- `next` is optional. When it is set, the page after the last one shows "Next Chapter". When
  it returns nil, the reader closes.
- Leave `next` nil when there is no following chapter.

## Progress

`ReaderProgress.page(for: chapterID)` gives the last page shown, counted from 0.
`ReaderProgress.isFinished(chapterID)` is true once the end page was reached. A finished
chapter opens again at page 1.

## Behaviour

Right to left by default; left to right is in the ••• menu and remembered. Tap the outer
30% of either side to turn the page, and tap the middle to show or hide the controls. A
swipe curls the page. Pinch or double-tap to zoom; while zoomed, a drag pans the page
instead of turning it. The slider runs the same way as the pages.

## Source and credits

The reader shows a chapter title and a subtitle and nothing else. Any credits a source
requires belong in what opens the reader. Pages must come from a source the user has the
rights to read.
