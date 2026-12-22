# kindle-notes-sync

A single Cloudflare Worker that two-way-syncs plain-text / Markdown notes
between the Kindle and the cloud. Notes live in a Workers KV namespace; conflict
resolution is simple **Last-Writer-Wins per note**.

Runs on the Cloudflare Workers free tier. No runtime dependencies beyond the
Workers runtime.

## Storage model

One KV key per note, bound as `NOTES`:

```
key:   note:<id>
value: { "id": "<id>", "text": "<markdown>", "mtime": <epoch-ms>, "deleted": <bool> }
```

- `mtime` is epoch-millis of the last change to that note.
- `deleted: true` is a **tombstone**: the note is gone, but the record is kept
  and still returned by `/pull` so other devices learn it was removed.

## Conflict handling (Last-Writer-Wins)

On `/push`, a note is written only when its `mtime` is **strictly greater** than
the stored note's `mtime`. If the **same** note is edited on two devices, only
the edit with the newer `mtime` survives — the older one is silently dropped.
There is no field-level or text merge; distinct notes (distinct `id`s) never
conflict.

## Auth

Every request (except `/health`) requires:

```
Authorization: Bearer <SYNC_TOKEN>
```

`SYNC_TOKEN` is a Worker secret. Missing/wrong token → `401`.

## API

### `GET /health`
Returns `ok` (no auth). Liveness check.

### `GET /pull?since=<ms>`
Returns every note changed since `since` (compares `mtime > since`). `since`
defaults to `0`, which returns the full set (tombstones included). Store the
returned `now` and pass it back as `since` on the next pull.

```json
{ "now": 1735000000000,
  "notes": [ { "id": "abc", "text": "# Hi", "mtime": 1734999990000, "deleted": false } ] }
```

### `POST /push`
Body:

```json
{ "notes": [ { "id": "abc", "text": "# Hi", "mtime": 1734999990000, "deleted": false } ] }
```

Merges each note Last-Writer-Wins (see above). To delete a note, push it with
`"deleted": true` and a newer `mtime`. Returns the number actually written:

```json
{ "merged": 1, "now": 1735000000001 }
```

(At most 1000 notes per push.)

## Deploy

```sh
cd cloudflare/notes-sync
npm install

# 1. Create the KV namespace, then paste the printed id into wrangler.toml
#    (replace REPLACE_WITH_KV_NAMESPACE_ID under [[kv_namespaces]]).
wrangler kv namespace create NOTES

# 2. Set the shared auth token (you'll be prompted to paste a value).
wrangler secret put SYNC_TOKEN

# 3. Deploy.
wrangler deploy
```

After deploy the Worker is at `https://kindle-notes-sync.<your-subdomain>.workers.dev`.

### Example: push a note

```sh
TOKEN=your-sync-token
BASE=https://kindle-notes-sync.<your-subdomain>.workers.dev

curl -s -X POST "$BASE/push" \
  -H "Authorization: Bearer $TOKEN" \
  -H "content-type: application/json" \
  --data "{\"notes\":[{\"id\":\"groceries\",\"text\":\"# Groceries\\n- milk\\n- eggs\",\"mtime\":$(($(date +%s)*1000)),\"deleted\":false}]}"
# -> {"merged":1,"now":...}
```

### Example: pull everything (and then only changes)

```sh
# Full set:
curl -s "$BASE/pull?since=0" -H "Authorization: Bearer $TOKEN"
# -> {"now":1735000000000,"notes":[...]}

# Incremental: pass the `now` from the previous pull as `since`:
curl -s "$BASE/pull?since=1735000000000" -H "Authorization: Bearer $TOKEN"
```

### Example: delete (tombstone) a note

```sh
curl -s -X POST "$BASE/push" \
  -H "Authorization: Bearer $TOKEN" \
  -H "content-type: application/json" \
  --data "{\"notes\":[{\"id\":\"groceries\",\"text\":\"\",\"mtime\":$(($(date +%s)*1000)),\"deleted\":true}]}"
```

## Notes / TODOs

- `/pull` lists the whole `note:` prefix then filters by `mtime` in the Worker.
  Fine for a personal note count; it does not scale to many thousands of notes
  (every pull reads every key). A future optimization is a secondary index
  keyed by mtime, or moving to D1 with an `mtime` index.
- KV is **eventually consistent**: a just-pushed note can take a few seconds to
  appear from another edge location on `/pull`.
- `mtime` is client-supplied and trusted. A device with a badly skewed clock can
  make its edits always win (future mtime) or always lose. Keep device clocks
  roughly correct.
- No per-device auth or audit — a single shared `SYNC_TOKEN` grants full
  read/write. Rotate it with `wrangler secret put SYNC_TOKEN` if leaked.
- No pagination on `/pull` responses; the whole changed set comes back in one
  JSON body.
