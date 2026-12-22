# kindle-newsletter-bridge

A single Cloudflare Worker that turns **inbound newsletter emails** into an
**Atom feed** the Kindle can read. Built for newsletters that publish no RSS —
for example the **1440 Daily Digest**.

You subscribe a newsletter to a Cloudflare Email Routing address
(e.g. `news@yourdomain`). Each delivered email is parsed and stored in KV; the
Worker then serves `/feed` (Atom) and `/feed.json` built from the stored
emails, newest first. Point The Daily at `/feed` and the newsletter shows up on
the Kindle.

```
newsletter  ──email──▶  news@yourdomain  ──routed──▶  this Worker.email()
                                                           │ store in KV (MAIL)
The Daily  ◀──Atom──  GET /feed  ◀──────────────────  this Worker.fetch()
```

## Two entry points (one Worker)

- **`email(message, env, ctx)`** — Email Routing handler. Parses the raw
  message with [`postal-mime`](https://www.npmjs.com/package/postal-mime) into
  text + HTML, then stores a JSON record in the `MAIL` KV namespace at key
  `mail:<epoch_ms>`. Best-effort prunes to the most recent ~50 on each write.
- **`fetch(request, env, ctx)`** — HTTP:
  - `GET /feed` → Atom 1.0 XML feed, newest first. One `<entry>` per email:
    `title` = subject, `updated` = received date, `author` = from,
    `<content type="html">` = the email HTML (falls back to the plain text
    wrapped in `<pre>`). `content-type: application/atom+xml`, cached ~5 min.
  - `GET /feed.json` → the same data as JSON.
  - `GET /health` → `ok`.
  - Optional: if the `FEED_TOKEN` secret is set, `/feed` and `/feed.json`
    require `?token=<FEED_TOKEN>`.

## KV storage scheme

- Binding: **`MAIL`**.
- Key: `mail:<epoch_ms>` (millisecond timestamp of receipt; lexical sort =
  chronological, so reverse-sort = newest first).
- Value (JSON): `{ id, from, subject, date, html, text }` where `date` is ISO
  8601 and `id` equals the key.
- Retention: best-effort prune on write keeps roughly the newest **50** emails.

## Prerequisites

- A domain in your Cloudflare account.
- **Email Routing requires the domain's MX records to point at Cloudflare.**
  Cloudflare adds these automatically when you enable Email Routing on a domain
  that uses Cloudflare DNS. (If the domain's DNS is elsewhere you must add
  Cloudflare's MX + SPF records manually, or move DNS to Cloudflare.)
- Node + npm, and `wrangler` (installed as a dev dependency below).

## Setup

### 1. Install dependencies

```bash
cd cloudflare/newsletter-bridge
npm install
```

### 2. Create the KV namespace and wire it up

```bash
npx wrangler kv namespace create MAIL
```

Copy the printed `id` into `wrangler.toml`, replacing
`REPLACE_WITH_KV_NAMESPACE_ID`:

```toml
[[kv_namespaces]]
binding = "MAIL"
id = "<the id wrangler printed>"
```

### 3. (Optional) protect the feed with a token

```bash
npx wrangler secret put FEED_TOKEN
# enter a random string; the feed then requires ?token=<that string>
```

### 4. Deploy

```bash
npx wrangler deploy
```

Note the deployed URL, e.g. `https://kindle-newsletter-bridge.<subdomain>.workers.dev`.

### 5. Enable Email Routing and create the address (Cloudflare dashboard)

1. Cloudflare dashboard → select your domain → **Email** → **Email Routing**.
2. Click **Enable Email Routing** / **Get started**. Cloudflare will add the
   required **MX** (and **SPF `TXT`**) records — accept them. Wait until Email
   Routing shows **Active** (DNS can take a few minutes).
3. Go to the **Routing rules** tab → **Custom addresses** → **Create address**.
   - Custom address: `news` (i.e. `news@yourdomain`).
   - Action: **Send to a Worker**.
   - Destination: select **`kindle-newsletter-bridge`**.
   - Save.

   (Alternatively, under **Settings** you can route the **catch-all** address
   to the Worker so every address on the domain is captured.)

### 6. Subscribe your newsletters

Sign up for the newsletter(s) using the new address, e.g. subscribe
`news@yourdomain` to the **1440 Daily Digest** at <https://join1440.com>. Any
newsletter works — point as many as you like at the same address; they all land
in the one feed. Confirm any double-opt-in email (it will arrive in the feed as
an entry; open the confirmation link from there if needed).

### 7. Point the Kindle at the feed

In **The Daily** config, add this feed to the **Top** section:

```
https://<worker>/feed
```

or, if you set `FEED_TOKEN`:

```
https://<worker>/feed?token=<FEED_TOKEN>
```

The next time The Daily refreshes, each stored newsletter email appears as an
article.

## Local notes

- Validate syntax: `npm run check` (`node --check src/index.js`).
- `wrangler dev` serves the `fetch` routes locally; the `email` handler is only
  invoked by real Email Routing delivery, so the easiest end-to-end test is to
  deploy and send the address a message.

## TODOs

- **No `email` handler test harness.** The inbound path only runs on real
  delivery. Consider a small `/debug/ingest` POST route (behind `FEED_TOKEN`)
  that accepts a raw RFC822 body and runs the same parse+store path, so you can
  test without sending real mail. Omitted here to keep the Worker minimal.
- **KV `list` is eventually consistent**, so a just-received email can take a
  moment to appear in `/feed`; the 5-min cache masks most of this.
- **HTML is passed through unsanitized** into `<content>`. The Kindle/KOReader
  renderer is the consumer, but if you ever render this feed in a browser you'd
  want to sanitize.
- **Prune is best-effort and count-based** (~50). If you want time-based
  retention, prune by comparing the `mail:<epoch_ms>` timestamp instead.
- **Per-sender feeds.** Currently all newsletters share one feed. Could add
  `/feed?from=<address>` filtering, or route different senders to different KV
  key prefixes.
- **`message.setReject()` / forwarding** is not used; every inbound message is
  accepted and stored. Add sender allow-listing in `email()` if the address
  starts getting spam.
