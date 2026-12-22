// Kindle feed/article proxy — cleans + caches RSS/Atom and extracts readable
// article HTML server-side, so the old Paperwhite does far less work.
//
// Routes:
//   GET /health                      -> "ok"
//   GET /feed?url=<rss|atom url>      -> normalized JSON {title, items:[...]}
//   GET /article?url=<page url>       -> {title, byline, html, length}
// Optional shared token: set secret PROXY_TOKEN, pass ?token=... on each call.

import { Readability } from "@mozilla/readability";
import { parseHTML } from "linkedom";

const FEED_TTL = 900;      // 15 min
const ARTICLE_TTL = 86400; // 24 h
const MAX_BYTES = 5 * 1024 * 1024;
const UA = "KindleFeedProxy/0.1 (+https://github.com/tdcoffey40/kindle-homebrew)";

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === "/health") return new Response("ok", { status: 200 });

    // optional shared-token gate
    if (env.PROXY_TOKEN && url.searchParams.get("token") !== env.PROXY_TOKEN) {
      return json({ error: "unauthorized" }, 401);
    }

    const target = url.searchParams.get("url");
    if (!target) return json({ error: "missing ?url" }, 400);
    const guard = checkTarget(target);
    if (guard) return json({ error: guard }, 400);

    // edge cache keyed by the full request URL
    const cache = caches.default;
    const cacheKey = new Request(request.url, { method: "GET" });
    const hit = await cache.match(cacheKey);
    if (hit) return hit;

    try {
      let resp;
      if (path === "/feed") resp = await handleFeed(target);
      else if (path === "/article") resp = await handleArticle(target);
      else return json({ error: "not found" }, 404);

      // store a clone in the edge cache without blocking the response
      ctx.waitUntil(cache.put(cacheKey, resp.clone()));
      return resp;
    } catch (err) {
      return json({ error: String(err && err.message || err) }, 502);
    }
  },
};

// ---- helpers ---------------------------------------------------------------

function json(obj, status = 200, ttl = 0) {
  const headers = { "content-type": "application/json; charset=utf-8" };
  if (ttl > 0) headers["cache-control"] = `public, max-age=${ttl}`;
  return new Response(JSON.stringify(obj), { status, headers });
}

// crude SSRF guard: only http/https, no credentials, block obvious internal hosts
function checkTarget(target) {
  let u;
  try { u = new URL(target); } catch { return "bad url"; }
  if (u.protocol !== "http:" && u.protocol !== "https:") return "scheme not allowed";
  if (u.username || u.password) return "credentials not allowed";
  const h = u.hostname.toLowerCase();
  if (h === "localhost" || h.endsWith(".localhost") || h.endsWith(".internal")) return "host not allowed";
  // literal private / link-local / loopback IPs
  if (/^(127\.|10\.|192\.168\.|169\.254\.|0\.)/.test(h)) return "host not allowed";
  if (/^172\.(1[6-9]|2\d|3[01])\./.test(h)) return "host not allowed";
  if (h === "::1" || h.startsWith("fc") || h.startsWith("fd") || h.startsWith("fe80")) return "host not allowed";
  if (/\.(?:cluster\.local)$/.test(h)) return "host not allowed";
  return null;
}

async function fetchText(target) {
  const r = await fetch(target, {
    headers: { "user-agent": UA, "accept": "text/html,application/xhtml+xml,application/xml,application/rss+xml,*/*" },
    redirect: "follow",
    cf: { cacheTtl: 300, cacheEverything: true },
  });
  if (!r.ok) throw new Error(`upstream ${r.status}`);
  const buf = await r.arrayBuffer();
  if (buf.byteLength > MAX_BYTES) throw new Error("response too large");
  return new TextDecoder("utf-8").decode(buf);
}

function decodeEntities(s) {
  if (!s) return "";
  return s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function tag(xml, name) {
  const m = xml.match(new RegExp(`<${name}[^>]*>([\\s\\S]*?)</${name}>`, "i"));
  return m ? decodeEntities(m[1].trim()) : "";
}

// Parse RSS or Atom into a normalized JSON feed.
async function handleFeed(target) {
  const xml = await fetchText(target);
  const feedTitle = tag(xml, "title");
  const isAtom = /<feed[\s>]/i.test(xml) && /<entry[\s>]/i.test(xml);
  const blocks = isAtom
    ? xml.match(/<entry[\s\S]*?<\/entry>/gi) || []
    : xml.match(/<item[\s\S]*?<\/item>/gi) || [];

  const items = [];
  for (const b of blocks) {
    let link = "";
    if (isAtom) {
      const m = b.match(/<link[^>]*rel=["']?alternate["']?[^>]*href=["']([^"']+)["']/i)
             || b.match(/<link[^>]*href=["']([^"']+)["']/i);
      link = m ? m[1] : "";
    } else {
      link = tag(b, "link");
    }
    const content = tag(b, "content:encoded") || tag(b, "content") || tag(b, "description") || tag(b, "summary");
    items.push({
      title: tag(b, "title"),
      link: link,
      published: tag(b, "pubDate") || tag(b, "published") || tag(b, "updated") || tag(b, "dc:date"),
      summary: tag(b, "description") || tag(b, "summary"),
      content: content,
    });
  }
  return json({ title: feedTitle, count: items.length, items }, 200, FEED_TTL);
}

// Fetch a page and extract the readable article body.
async function handleArticle(target) {
  const html = await fetchText(target);
  const { document } = parseHTML(html);
  // Readability mutates the document; give it the page URL via <base> if absent.
  if (!document.querySelector("base")) {
    const base = document.createElement("base");
    base.setAttribute("href", target);
    (document.head || document.documentElement).appendChild(base);
  }
  const reader = new Readability(document, { charThreshold: 200 });
  const article = reader.parse();
  if (!article || !article.content) {
    return json({ title: "", byline: "", html: "<p><i>(could not extract article)</i></p>", length: 0 }, 200, ARTICLE_TTL);
  }
  return json({
    title: article.title || "",
    byline: article.byline || "",
    html: article.content,
    length: article.length || 0,
    excerpt: article.excerpt || "",
  }, 200, ARTICLE_TTL);
}
