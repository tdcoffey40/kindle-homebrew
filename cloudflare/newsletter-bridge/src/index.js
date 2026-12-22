// Kindle newsletter→feed bridge — turns inbound newsletter emails (e.g. the
// "1440 Daily Digest", which publishes no RSS) into an Atom feed the Kindle
// can read. One Worker, two entry points:
//
//   email(message, env, ctx)  -> Cloudflare Email Routing handler. Parses the
//                                incoming message and stores it in KV (MAIL).
//   fetch(request, env, ctx)   -> HTTP:
//     GET /health    -> "ok"
//     GET /feed      -> Atom 1.0 feed built from stored emails, newest first
//     GET /feed.json -> the same data as JSON
//
// Subscribe a newsletter to an Email Routing address that targets this Worker,
// then paste https://<worker>/feed into The Daily's Top section feeds.

import PostalMime from "postal-mime";

const FEED_TTL = 300;   // 5 min edge cache for /feed and /feed.json
const KEEP = 50;        // keep only the most recent N emails in KV
const KEY_PREFIX = "mail:";

export default {
  // ---- entry point 1: inbound email --------------------------------------
  async email(message, env, ctx) {
    // Parse the raw RFC822 message into text + html with postal-mime.
    const parsed = await PostalMime.parse(message.raw);

    const now = Date.now();
    const from = formatFrom(message, parsed);
    const record = {
      id: `${KEY_PREFIX}${now}`,
      from,
      subject: (parsed.subject || message.headers.get("subject") || "(no subject)").trim(),
      date: new Date(now).toISOString(),
      html: parsed.html || "",
      text: parsed.text || "",
    };

    await env.MAIL.put(record.id, JSON.stringify(record));
    // Best-effort prune so KV keeps roughly the most recent KEEP emails.
    ctx.waitUntil(prune(env));
  },

  // ---- entry point 2: HTTP -----------------------------------------------
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === "/health") return new Response("ok", { status: 200 });

    if (path === "/feed" || path === "/feed.json") {
      // optional shared-token gate on the feed
      if (env.FEED_TOKEN && url.searchParams.get("token") !== env.FEED_TOKEN) {
        return new Response("unauthorized", { status: 401 });
      }

      // edge cache keyed by the full request URL (includes ?token)
      const cache = caches.default;
      const cacheKey = new Request(request.url, { method: "GET" });
      const hit = await cache.match(cacheKey);
      if (hit) return hit;

      const emails = await loadEmails(env);
      const resp = path === "/feed.json"
        ? jsonFeed(emails, url)
        : atomFeed(emails, url);

      ctx.waitUntil(cache.put(cacheKey, resp.clone()));
      return resp;
    }

    return new Response("not found", { status: 404 });
  },
};

// ---- storage ---------------------------------------------------------------

// Load every stored email, newest first (keys sort lexically; the epoch-ms
// suffix is monotonic, so reverse-sorting the keys gives newest-first).
async function loadEmails(env) {
  const list = await env.MAIL.list({ prefix: KEY_PREFIX });
  const keys = list.keys.map((k) => k.name).sort().reverse();
  const out = [];
  for (const name of keys) {
    const v = await env.MAIL.get(name);
    if (v) {
      try { out.push(JSON.parse(v)); } catch { /* skip corrupt entry */ }
    }
  }
  return out;
}

// Delete the oldest entries beyond KEEP. Best-effort; failures are ignored.
async function prune(env) {
  const list = await env.MAIL.list({ prefix: KEY_PREFIX });
  const keys = list.keys.map((k) => k.name).sort(); // oldest first
  const excess = keys.length - KEEP;
  for (let i = 0; i < excess; i++) {
    await env.MAIL.delete(keys[i]);
  }
}

// ---- email helpers ---------------------------------------------------------

function formatFrom(message, parsed) {
  // Prefer the parsed From header (name + address); fall back to envelope.
  const f = parsed.from;
  if (f && f.address) return f.name ? `${f.name} <${f.address}>` : f.address;
  return message.from || "unknown";
}

// ---- feed rendering ---------------------------------------------------------

function jsonFeed(emails, url) {
  const body = {
    title: "Kindle Newsletter Bridge",
    home: `${url.origin}/feed`,
    count: emails.length,
    items: emails.map((e) => ({
      id: e.id,
      title: e.subject,
      author: e.from,
      updated: e.date,
      html: e.html || "",
      text: e.text || "",
    })),
  };
  return new Response(JSON.stringify(body, null, 2), {
    status: 200,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": `public, max-age=${FEED_TTL}`,
    },
  });
}

function atomFeed(emails, url) {
  const self = `${url.origin}/feed`;
  const updated = emails.length ? emails[0].date : new Date().toISOString();

  const entries = emails.map((e) => {
    // Prefer the HTML body; fall back to the plain text wrapped in <pre>.
    const content = e.html
      ? e.html
      : `<pre>${esc(e.text || "")}</pre>`;
    return [
      "  <entry>",
      `    <title>${esc(e.subject)}</title>`,
      `    <id>${esc(feedTag(url, e.id))}</id>`,
      `    <updated>${esc(e.date)}</updated>`,
      `    <author><name>${esc(e.from)}</name></author>`,
      `    <content type="html">${esc(content)}</content>`,
      "  </entry>",
    ].join("\n");
  });

  const xml =
    `<?xml version="1.0" encoding="utf-8"?>\n` +
    `<feed xmlns="http://www.w3.org/2005/Atom">\n` +
    `  <title>Kindle Newsletter Bridge</title>\n` +
    `  <id>${esc(self)}</id>\n` +
    `  <updated>${esc(updated)}</updated>\n` +
    `  <link rel="self" href="${esc(self)}"/>\n` +
    entries.join("\n") +
    (entries.length ? "\n" : "") +
    `</feed>\n`;

  return new Response(xml, {
    status: 200,
    headers: {
      "content-type": "application/atom+xml; charset=utf-8",
      "cache-control": `public, max-age=${FEED_TTL}`,
    },
  });
}

// Stable per-entry id (tag: URI style) from the worker origin + stored key.
function feedTag(url, id) {
  return `${url.origin}/${id}`;
}

// Escape text for inclusion in XML. For <content type="html"> the HTML is
// escaped so the markup travels as an escaped string, which Atom requires.
function esc(s) {
  return String(s == null ? "" : s)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}
