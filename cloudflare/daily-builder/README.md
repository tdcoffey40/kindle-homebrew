# kindle-daily-builder

Builds a **curated** "The Daily" issue once a night and stores the finished HTML
so the Paperwhite downloads it in one fast request — no on-device feed crunching
or AI. This is the nightly engine behind The Daily; the device plugin just fetches
`/issue`.

## What a build does

1. Fetch every configured RSS/Atom section feed, collect items.
2. Fetch your **1440** kill-the-newsletter Atom feed, take the newest email, and
   have Claude split it into individual stories with neutral summaries. (1440's
   email HTML has no usable structure, and its "More" links carry a personal
   tracking id — so only the summarized text is kept; **no links leak**.)
3. Ask Claude, acting as your editor, to pick the front-page stories, write a
   one-line blurb for each, and a short **Editor's Brief**.
4. Fetch full readable text (Readability) for the front-page picks only.
   Everything else keeps its feed summary inline (the Kindle has no browser, so
   each readable item must carry its own text).
5. Render one navigable HTML issue: masthead · weather · brief · **Front Page**
   (full text, anchored, tap the contents to jump) · **More from today** grouped
   by section.
6. Store it in KV: `issue:latest`, `issue:latest.json`, `issue:<YYYY-MM-DD>`.

Two Claude calls per build (split + curate) — cheap. If the key or 1440 feed is
missing, it degrades gracefully (plain feeds, section-lead front page).

## HTTP

| Method | Path | Purpose |
|---|---|---|
| GET | `/health` | liveness |
| GET | `/issue?token=…` | latest issue HTML (what the Kindle fetches) |
| GET | `/issue.json?token=…` | latest issue, structured |
| GET | `/issue/<YYYY-MM-DD>?token=…` | a specific day |
| POST | `/build?token=…` | build now (for testing; cron does this nightly) |

## Setup

```sh
cd cloudflare/daily-builder
npm install

# KV for built issues — paste the returned id into wrangler.toml
wrangler kv namespace create ISSUES

# Secrets (never commit these)
wrangler secret put ANTHROPIC_API_KEY   # your real sk-ant-... key — stays on Cloudflare
wrangler secret put ISSUE_TOKEN          # any strong random string the Kindle will send
wrangler secret put KTN_FEED_URL         # your https://kill-the-newsletter.com/feeds/<id>.xml

wrangler deploy
```

Optional `[vars]` in `wrangler.toml`: `TITLE`, `MODEL`, `MAX_PER_FEED`,
`FRONT_SIZE`, `TZ_OFFSET_MIN`, and JSON overrides `LOCATIONS_JSON` /
`SECTIONS_JSON` (defaults mirror the device config).

Then on the device, in `/mnt/us/apps/thedaily/config.lua`:

```lua
builder = {
    url   = "https://kindle-daily-builder.<you>.workers.dev",
    token = "<the ISSUE_TOKEN you set>",
},
```

Test it before morning: `curl -X POST "https://…workers.dev/build?token=…"`,
then open The Daily on the device and choose **Get today's issue**.

## Cron

`triggers.crons = ["0 10 * * *"]` — 10:00 UTC ≈ 4am US Central. Change to taste;
Cloudflare cron is always UTC.
