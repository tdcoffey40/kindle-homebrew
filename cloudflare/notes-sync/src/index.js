// Kindle notes sync — two-way sync of plain-text / Markdown notes between the
// Kindle and the cloud, stored in Workers KV.
//
// Routes (all JSON, all require `Authorization: Bearer <SYNC_TOKEN>`):
//   GET  /health              -> "ok"
//   GET  /pull?since=<ms>      -> { now, notes:[ {id,text,mtime,deleted} ... changed since `since` ] }
//   POST /push  { notes:[...] } -> merge each note Last-Writer-Wins by mtime; { merged, now }
//
// Storage model: one KV key per note, `note:<id>`, holding JSON:
//   { id, text, mtime, deleted }
// `mtime` is epoch-millis. A note with `deleted:true` is a tombstone that is
// still returned by /pull (so other devices learn it was removed).
//
// Conflict handling is simple Last-Writer-Wins PER NOTE: on push, a stored note
// is overwritten only when the incoming mtime is strictly greater. If the SAME
// note is edited on two devices, only the edit with the newer mtime survives;
// the older one is silently dropped. There is no field-level or text merge.

const KEY_PREFIX = "note:";
const MAX_PUSH_NOTES = 1000; // sanity cap for a personal note collection

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === "/health") return new Response("ok", { status: 200 });

    // Bearer-token gate on every (non-health) request.
    if (!env.SYNC_TOKEN || !isAuthorized(request, env.SYNC_TOKEN)) {
      return json({ error: "unauthorized" }, 401);
    }

    if (!env.NOTES) return json({ error: "NOTES KV binding not configured" }, 500);

    try {
      if (path === "/pull" && request.method === "GET") {
        return await handlePull(url, env);
      }
      if (path === "/push" && request.method === "POST") {
        return await handlePush(request, env);
      }
      return json({ error: "not found" }, 404);
    } catch (err) {
      return json({ error: String((err && err.message) || err) }, 500);
    }
  },
};

// ---- helpers ---------------------------------------------------------------

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

// Constant-ish check of the `Authorization: Bearer <token>` header.
function isAuthorized(request, token) {
  const header = request.headers.get("authorization") || "";
  const m = header.match(/^Bearer\s+(.+)$/i);
  if (!m) return false;
  return timingSafeEqual(m[1], token);
}

// Length-independent string compare to avoid leaking the token via timing.
function timingSafeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const enc = new TextEncoder();
  const ba = enc.encode(a);
  const bb = enc.encode(b);
  if (ba.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ba.length; i++) diff |= ba[i] ^ bb[i];
  return diff === 0;
}

// Normalize an incoming note into a well-formed stored record, or null if it
// can't be used (missing id, etc.).
function normalize(note) {
  if (!note || typeof note !== "object") return null;
  const id = typeof note.id === "string" ? note.id.trim() : "";
  if (!id) return null;
  const mtime = Number(note.mtime);
  return {
    id,
    text: typeof note.text === "string" ? note.text : "",
    mtime: Number.isFinite(mtime) ? mtime : 0,
    deleted: note.deleted === true,
  };
}

// GET /pull?since=<ms>  -> notes changed (mtime > since). since defaults to 0.
async function handlePull(url, env) {
  const sinceRaw = Number(url.searchParams.get("since"));
  const since = Number.isFinite(sinceRaw) && sinceRaw > 0 ? sinceRaw : 0;
  const now = Date.now();

  const notes = [];
  let cursor;
  // KV list is paginated (max 1000 keys/page); walk all pages. Fine for a
  // personal note count.
  do {
    const listed = await env.NOTES.list({ prefix: KEY_PREFIX, cursor });
    for (const key of listed.keys) {
      const raw = await env.NOTES.get(key.name);
      if (!raw) continue;
      let rec;
      try { rec = JSON.parse(raw); } catch { continue; }
      if (typeof rec.mtime === "number" && rec.mtime > since) notes.push(rec);
    }
    cursor = listed.list_complete ? undefined : listed.cursor;
  } while (cursor);

  return json({ now, notes });
}

// POST /push  { notes:[ {id,text,mtime,deleted} ... ] }
// Merge each note Last-Writer-Wins: overwrite only if incoming mtime > stored.
async function handlePush(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ error: "invalid JSON body" }, 400); }

  const incoming = body && Array.isArray(body.notes) ? body.notes : null;
  if (!incoming) return json({ error: "body must be { notes: [...] }" }, 400);
  if (incoming.length > MAX_PUSH_NOTES) {
    return json({ error: `too many notes (max ${MAX_PUSH_NOTES})` }, 400);
  }

  let merged = 0;
  for (const raw of incoming) {
    const note = normalize(raw);
    if (!note) continue;

    const key = KEY_PREFIX + note.id;
    const existingRaw = await env.NOTES.get(key);
    if (existingRaw) {
      let existing;
      try { existing = JSON.parse(existingRaw); } catch { existing = null; }
      // Last-Writer-Wins: skip unless strictly newer than what we have.
      if (existing && typeof existing.mtime === "number" && note.mtime <= existing.mtime) {
        continue;
      }
    }
    await env.NOTES.put(key, JSON.stringify(note));
    merged++;
  }

  return json({ merged, now: Date.now() });
}
