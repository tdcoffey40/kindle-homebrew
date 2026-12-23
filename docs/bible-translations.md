# Bible translations — how the Bible app sources text

The Bible app (`plugins/bible.koplugin`) reads passages two ways:

## 1. Free, public-domain translations (work out of the box)
Fetched live from **bible-api.com** and cached on-device. No keys, no hosting.

| Code | Translation        |
|------|--------------------|
| KJV  | King James Version |
| WEB  | World English Bible|
| ASV  | American Standard  |
| BBE  | Bible in Basic English |

## 2. Your own hosted translations (ESV, NIV, NIrV, …)
ESV/NIV/NIrV are copyrighted and have no free API, so the app reads them from
**JSON you host** (e.g. in `github.com/tdcoffey40/bible_study`). If you own a
licensed copy, drop it in this exact layout and the toggle "just works":

```
<source_base>/<CODE>/<bookId>/<chapter>.json
```

Each chapter file:
```json
{ "reference": "John 3", "verses": [ {"verse":1,"text":"…"}, {"verse":2,"text":"…"} ] }
```

- **`<source_base>`** — default `https://raw.githubusercontent.com/tdcoffey40/bible_study/main`
  (override in `/mnt/us/apps/bible/config.lua`).
- **`<CODE>`** — the translation code exactly: `ESV`, `NIV`, `NIRV`.
- **`<bookId>`** — lowercase, no spaces: `john`, `1corinthians`, `psalms`,
  `songofsolomon`, `2kings`, `revelation`. (Full id list is in the `BOOKS`
  table in `plugins/bible.koplugin/main.lua`.)
- **`<chapter>`** — plain integer, no zero-padding: `3.json` (not `03.json`).

If a chapter file is missing, the app says
`"<CODE> text isn't available yet — add <CODE>/<book>/<chapter>.json to your source repo"`
and doesn't crash — the free translations keep working.

## On-device config (optional)
`/mnt/us/apps/bible/config.lua` (auto-created with a documented starter) can set
`source_base`, `default` (starting translation code), and a custom `translations`
list. Fetched chapters cache under `/mnt/us/apps/bible/cache/<CODE>/<bookId>/<chapter>.json`.

## Populating `bible_study` with the public-domain set
The four free translations can be pre-exported into this same JSON layout (so the
whole app reads from one source and works offline). Ask Claude to generate and
push them — it needs your OK since it writes to your GitHub repo.
