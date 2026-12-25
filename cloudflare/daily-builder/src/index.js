// Kindle "The Daily" builder — compiles a curated morning issue once a night
// and stores the finished HTML so the Paperwhite can download it in one fast
// request (no on-device feed crunching or AI).
//
// What it does on a build (cron trigger, or POST /build):
//   1. Fetch every configured RSS/Atom section feed and collect items.
//   2. Fetch the 1440 "Kill the Newsletter" Atom feed, take the newest email,
//      and have Claude split it into clean, individual stories (1440's email
//      HTML has no usable structure, and its "More" links carry a personal
//      tracking id, so we keep only the summarized text — no links leak).
//   3. Ask Claude to act as editor: pick the ~10 front-page stories, write a
//      one-line blurb for each, and a short Editor's Brief.
//   4. Fetch full readable text (Readability) for the front-page picks only.
//      Everything else keeps its feed summary inline (the Kindle has no
//      browser, so every readable article must carry its own text).
//   5. Render one navigable HTML issue: masthead + weather + brief + curated
//      Front Page (full text, anchored) + the rest grouped by section.
//   6. Store it in KV: issue:latest(.json) and issue:<YYYY-MM-DD>.
//
// HTTP:
//   GET  /health                 -> "ok"
//   GET  /issue?token=...         -> latest issue HTML
//   GET  /issue.json?token=...    -> latest issue, structured
//   GET  /issue/<date>?token=...  -> a specific day's HTML (YYYY-MM-DD)
//   POST /build?token=...         -> build now, return a summary (for testing)
//
// Secrets / vars (set with wrangler; never commit):
//   wrangler secret put ANTHROPIC_API_KEY    # real sk-ant-... key (stays here)
//   wrangler secret put ISSUE_TOKEN          # shared token the Kindle sends
//   wrangler secret put KTN_FEED_URL         # your kill-the-newsletter Atom URL
//   [vars] TITLE, MODEL, LOCATIONS_JSON, SECTIONS_JSON, MAX_PER_FEED, FRONT_SIZE

import { Readability } from "@mozilla/readability";
import { parseHTML } from "linkedom";

const ANTHROPIC_URL = "https://api.anthropic.com/v1/messages";
const ANTHROPIC_VERSION = "2023-06-01";
const UA = "KindleDailyBuilder/0.1 (+https://github.com/tdcoffey40/kindle-homebrew)";
const MAX_BYTES = 5 * 1024 * 1024;
const KEEP_DAYS = 10; // keep roughly this many dated issues in KV

// Default sections — mirrors the device config defaults. Override per-deploy
// with the SECTIONS_JSON var. The 1440 feed is NOT listed here; it comes from
// KTN_FEED_URL and is summarized separately.
const DEFAULT_SECTIONS = [
  { name: "Top Stories", feeds: [{ name: "NPR Top", url: "https://feeds.npr.org/1001/rss.xml" }] },
  { name: "Politics", feeds: [{ name: "NPR Politics", url: "https://feeds.npr.org/1014/rss.xml" }] },
  { name: "Technology", feeds: [
    { name: "Ars Technica", url: "https://feeds.arstechnica.com/arstechnica/index" },
    { name: "The Verge", url: "https://www.theverge.com/rss/index.xml" },
    { name: "Hacker News", url: "https://hnrss.org/frontpage" },
    { name: "TechCrunch", url: "https://techcrunch.com/feed/" },
  ] },
  { name: "Business", feeds: [{ name: "NPR Business", url: "https://feeds.npr.org/1006/rss.xml" }] },
  { name: "Finance", feeds: [
    { name: "MarketWatch", url: "https://feeds.content.dowjones.io/public/rss/mw_topstories" },
    { name: "NPR Economy", url: "https://feeds.npr.org/1017/rss.xml" },
  ] },
  { name: "Retail", feeds: [{ name: "Retail Dive", url: "https://www.retaildive.com/feeds/news/" }] },
  { name: "Science & Health", feeds: [
    { name: "Quanta", url: "https://api.quantamagazine.org/feed/" },
    { name: "Ars Science", url: "https://feeds.arstechnica.com/arstechnica/science" },
    { name: "ScienceDaily", url: "https://www.sciencedaily.com/rss/top.xml" },
    { name: "NPR Health", url: "https://feeds.npr.org/1128/rss.xml" },
  ] },
  { name: "World", feeds: [
    { name: "NPR World", url: "https://feeds.npr.org/1004/rss.xml" },
    { name: "BBC World", url: "https://feeds.bbci.co.uk/news/world/rss.xml" },
  ] },
  { name: "NW Arkansas", feeds: [
    { name: "Arkansas Advocate", url: "https://arkansasadvocate.com/feed/" },
    { name: "NWA Homepage", url: "https://www.nwahomepage.com/feed/" },
  ] },
];

export default {
  async scheduled(event, env, ctx) {
    ctx.waitUntil(buildAndStore(env).then(
      (r) => console.log("build ok:", JSON.stringify(r)),
      (e) => console.error("build failed:", e && e.stack || e),
    ));
  },

  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === "/health") return new Response("ok", { status: 200 });

    // Everything else is token-gated.
    if (!env.ISSUE_TOKEN || url.searchParams.get("token") !== env.ISSUE_TOKEN) {
      return json({ error: "unauthorized" }, 401);
    }
    if (!env.ISSUES) return json({ error: "server missing ISSUES KV binding" }, 500);

    if (request.method === "POST" && path === "/build") {
      try {
        const summary = await buildAndStore(env);
        return json({ ok: true, ...summary });
      } catch (err) {
        return json({ ok: false, error: String(err && err.message || err) }, 500);
      }
    }

    if (request.method === "GET" && path === "/ai-check") {
      const cfg = loadConfig(env);
      if (!cfg.apiKey) return json({ keyPresent: false });
      try {
        const r = await fetch(ANTHROPIC_URL, {
          method: "POST",
          headers: {
            "content-type": "application/json",
            "x-api-key": cfg.apiKey,
            "anthropic-version": ANTHROPIC_VERSION,
          },
          body: JSON.stringify({
            model: cfg.model, max_tokens: 100,
            system: "Respond with JSON only. No markdown.",
            messages: [{ role: "user", content: 'Return exactly {"ok":true}' }],
          }),
        });
        const t = await r.text();
        let stop = null, textOut = null;
        try { const j = JSON.parse(t); stop = j.stop_reason; textOut = j.content && j.content[0] && j.content[0].text; } catch {}
        return json({
          keyPresent: true, keyLen: cfg.apiKey.length, model: cfg.model,
          status: r.status, ok: r.ok, stop_reason: stop,
          textHead: textOut ? textOut.slice(0, 200) : null,
          rawHead: t.slice(0, 300),
        });
      } catch (e) {
        return json({ keyPresent: true, keyLen: cfg.apiKey.length, error: String(e && e.message || e) });
      }
    }

    if (request.method === "GET" && path === "/issue") {
      const html = await env.ISSUES.get("issue:latest");
      if (!html) return htmlResponse(placeholderHtml(env), 200);
      return htmlResponse(html, 200);
    }
    if (request.method === "GET" && path === "/issue.json") {
      const j = await env.ISSUES.get("issue:latest.json");
      return new Response(j || JSON.stringify({ error: "no issue yet" }), {
        status: j ? 200 : 404,
        headers: { "content-type": "application/json; charset=utf-8" },
      });
    }
    const m = path.match(/^\/issue\/(\d{4}-\d{2}-\d{2})$/);
    if (request.method === "GET" && m) {
      const html = await env.ISSUES.get("issue:" + m[1]);
      if (!html) return json({ error: "no issue for " + m[1] }, 404);
      return htmlResponse(html, 200);
    }

    return json({ error: "not found" }, 404);
  },
};

// ---- build ------------------------------------------------------------------

async function buildAndStore(env) {
  const cfg = loadConfig(env);
  const result = await buildIssue(cfg, env);

  const today = isoDate(new Date(), cfg.tz);
  await env.ISSUES.put("issue:latest", result.html);
  await env.ISSUES.put("issue:latest.json", JSON.stringify(result.data));
  await env.ISSUES.put("issue:" + today, result.html, {
    expirationTtl: KEEP_DAYS * 86400,
  });

  return { date: today, articles: result.data.count, front: result.data.front.length, warnings: result.warnings };
}

function loadConfig(env) {
  const parse = (v, d) => { if (!v) return d; try { return JSON.parse(v); } catch { return d; } };
  return {
    title: env.TITLE || "The Morning Edition",
    model: env.MODEL || "claude-haiku-5-5",
    tz: env.TZ_OFFSET_MIN ? parseInt(env.TZ_OFFSET_MIN, 10) : -360, // default US Central (CST)
    locations: parse(env.LOCATIONS_JSON, []),
    sections: parse(env.SECTIONS_JSON, DEFAULT_SECTIONS),
    ktnUrl: env.KTN_FEED_URL || "",
    maxPerFeed: env.MAX_PER_FEED ? parseInt(env.MAX_PER_FEED, 10) : 4,
    frontSize: env.FRONT_SIZE ? parseInt(env.FRONT_SIZE, 10) : 10,
    apiKey: env.ANTHROPIC_API_KEY || "",
  };
}

async function buildIssue(cfg, env) {
  const warnings = [];
  const articles = []; // { id, section, source, title, link, summaryHtml, fullHtml }
  let id = 0;

  // 1) gather RSS/Atom sections
  for (const sec of cfg.sections) {
    for (const feed of sec.feeds || []) {
      let xml;
      try { xml = await fetchText(feed.url); }
      catch (e) { warnings.push(`feed ${feed.name}: ${e.message}`); continue; }
      const items = parseFeed(xml, cfg.maxPerFeed);
      for (const it of items) {
        articles.push({
          id: ++id, section: sec.name, source: feed.name || host(feed.url),
          title: it.title, link: it.link,
          summaryHtml: it.content || it.summary || "",
          fullHtml: null,
        });
      }
    }
  }

  // 2) 1440 -> individual stories (AI split), as their own Top section
  let ktnStories = [];
  if (cfg.ktnUrl && cfg.apiKey) {
    try {
      const text = await fetchKtnLatestText(cfg.ktnUrl);
      if (text) ktnStories = await splitNewsletter(cfg, text);
    } catch (e) { warnings.push(`1440: ${e.message}`); }
  }
  const ktnArticles = ktnStories.map((s) => ({
    id: ++id, section: "1440 Daily Digest", source: "1440",
    title: s.title, link: "",
    summaryHtml: `<p>${escapeHtml(s.summary)}</p>`,
    fullHtml: `<p>${escapeHtml(s.summary)}</p>`, // 1440 story IS its text
    isDigest: true,
  }));

  // 3) curate: brief + front-page picks
  let brief = "";
  let frontIds = [];
  const curatable = articles.concat(ktnArticles);
  if (cfg.apiKey && curatable.length > 0) {
    try {
      const c = await curate(cfg, curatable);
      brief = c.brief || "";
      frontIds = Array.isArray(c.front) ? c.front : [];
    } catch (e) { warnings.push(`curation: ${e.message}`); }
  }
  // Fallback if AI unavailable/failed: front = first story of each section.
  const byId = new Map(curatable.map((a) => [a.id, a]));
  let front = frontIds.map((f) => ({ a: byId.get(f.id), blurb: f.blurb || "" }))
    .filter((x) => x.a);
  if (front.length === 0) {
    const seen = new Set();
    for (const a of curatable) {
      if (!seen.has(a.section)) { seen.add(a.section); front.push({ a, blurb: "" }); }
      if (front.length >= cfg.frontSize) break;
    }
  }
  front = front.slice(0, cfg.frontSize);

  // 4) full text for front-page RSS picks (bounded)
  const toFetch = front.map((x) => x.a).filter((a) => a && !a.isDigest && a.link);
  await mapLimit(toFetch, 6, async (a) => {
    try {
      const full = await extractArticle(a.link);
      if (full && full.length > (a.summaryHtml || "").length) a.fullHtml = full;
    } catch (e) { /* keep summary */ }
  });
  for (const a of curatable) {
    if (!a.fullHtml) a.fullHtml = (a.summaryHtml && a.summaryHtml.length > 0)
      ? a.summaryHtml : "<p><i>(summary unavailable)</i></p>";
  }

  // 5) weather
  let weather = [];
  for (const loc of cfg.locations) {
    try { const w = await weatherLine(loc); if (w) weather.push(w); }
    catch (e) { /* skip */ }
  }

  // 6) assemble
  const date = humanDate(new Date(), cfg.tz);
  const sections = groupBySection(cfg, curatable, ktnArticles);
  const frontSet = new Set(front.map((x) => x.a.id));
  const html = renderHtml(cfg, { date, weather, brief, front, sections, frontSet, total: curatable.length });
  const frontBlurb = new Map(front.map((x) => [x.a.id, x.blurb || ""]));
  // A one-sentence standfirst per section, shown at the top of the section on
  // the device. Best-effort: a failure here must not sink the whole issue.
  let sectionSummaries = {};
  try { sectionSummaries = await summarizeSections(cfg, sections); }
  catch (e) { warnings.push(`section summaries: ${e.message}`); }
  const data = {
    title: cfg.title, date, count: curatable.length,
    brief, weather,
    front: front.map((x) => ({ id: x.a.id, title: x.a.title, source: x.a.source, section: x.a.section, blurb: x.blurb })),
    // Each section carries a one-sentence summary plus its articles' plain-text
    // bodies (and the blurb, if a front pick) so the device's navigable UI can
    // render stories from the JSON alone. The front list references these by id.
    sections: sections.map((s, i) => ({
      name: s.name,
      summary: sectionSummaries[i] || "",
      articles: s.articles.map((a) => ({
        id: a.id, title: a.title, source: a.source, link: a.link || "",
        blurb: frontBlurb.get(a.id) || "",
        text: htmlToText(a.fullHtml || a.summaryHtml || ""),
      })),
    })),
  };
  return { html, data, warnings };
}

// Strip HTML to readable plain text (paragraph breaks preserved) for the
// device's JSON-driven reader.
function htmlToText(h) {
  if (!h) return "";
  let s = String(h);
  s = s.replace(/<(script|style)[\s\S]*?<\/\1>/gi, " ");
  s = s.replace(/<\/(p|div|h[1-6]|li|tr|blockquote)>/gi, "\n\n");
  s = s.replace(/<br\s*\/?>/gi, "\n");
  s = s.replace(/<[^>]+>/g, "");
  s = decodeEntities(s);
  s = s.replace(/[ \t]+/g, " ").replace(/\n[ \t]+/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
  return s;
}

// ---- 1440 ingest ------------------------------------------------------------

// Fetch the KTN Atom feed, decode the newest entry's HTML to plain text.
async function fetchKtnLatestText(ktnUrl) {
  const xml = await fetchText(ktnUrl);
  const entry = (xml.match(/<entry[\s\S]*?<\/entry>/i) || [])[0];
  if (!entry) return "";
  const raw = (entry.match(/<content[^>]*>([\s\S]*?)<\/content>/i) || [])[1] || "";
  let h = decodeEntities(raw); // KTN double-escapes the email HTML
  h = (h.match(/<body[\s\S]*?<\/body>/i) || [h])[0];
  h = h.replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, " ");
  h = h.replace(/<\/(p|div|tr|td|table|h[1-6]|li|blockquote)>/gi, "\n");
  h = h.replace(/<br\s*\/?>/gi, "\n");
  h = h.replace(/<[^>]+>/g, " ");
  h = decodeEntities(h);
  h = h.replace(/[ \t]+/g, " ").replace(/\n[ \t]+/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
  return h.slice(0, 16000); // generous cap; 1440 emails run ~8-12k chars
}

async function splitNewsletter(cfg, text) {
  const sys = "You split a daily news-digest email (the '1440' newsletter) into "
    + "its individual news stories. Ignore sponsor/ad blocks, editor's notes, "
    + "housekeeping, 'reply to this email', podcast plugs, and topic-page promos. "
    + "Return ONLY the real news items. Each gets a short headline and a neutral "
    + "1-2 sentence summary in your own words. Respond with JSON only: "
    + '{\"stories\":[{\"title\":\"...\",\"summary\":\"...\"}]}. '
    + "At most 8 stories. No markdown, no commentary.";
  const out = await aiJson(cfg, sys, text, 1500);
  const arr = (out && Array.isArray(out.stories)) ? out.stories : [];
  return arr.filter((s) => s && s.title && s.summary).slice(0, 8);
}

// ---- curation ---------------------------------------------------------------

async function curate(cfg, articles) {
  const lines = articles.map((a) => `${a.id}\t[${a.section}] ${a.title} (${a.source})`).join("\n");
  const sys = "You are the editor of a personal single-reader morning newspaper. "
    + "From the day's headlines (each line is 'ID<TAB>[Section] Title (Source)'), "
    + "choose the " + cfg.frontSize + " most important and interesting stories for "
    + "the front page — a spread across topics, strongest first, no duplicates of "
    + "the same event. Write a vivid one-sentence blurb for each (your words). Also "
    + "write a warm ~110-word 'Editor's Brief' tying together what matters today. "
    + "Respond with JSON only: {\"brief\":\"...\",\"front\":[{\"id\":N,\"blurb\":\"...\"}]}. "
    + "Use only IDs from the list. No markdown.";
  const out = await aiJson(cfg, sys, lines, 1800);
  return {
    brief: (out && typeof out.brief === "string") ? out.brief : "",
    front: (out && Array.isArray(out.front)) ? out.front.filter((f) => f && typeof f.id === "number") : [],
  };
}

// One AI call -> a one-sentence "standfirst" for each section, keyed by index.
// Graceful: returns {} if AI is off or the call fails (no summaries shown).
async function summarizeSections(cfg, sections) {
  if (!cfg.apiKey || !Array.isArray(sections) || sections.length === 0) return {};
  const blocks = sections.map((s, i) =>
    `${i}\t${s.name}\n` +
    (s.articles || []).slice(0, 8).map((a) => `  - ${a.title}`).join("\n")
  ).join("\n\n");
  const sys = "You write the one-sentence standfirst printed under each section "
    + "heading of a personal morning newspaper. For each section below (format "
    + "'INDEX<TAB>Name' followed by its headlines), write ONE concise sentence "
    + "(max ~22 words) capturing what's happening in that section today — your own "
    + "words, neutral and specific, no lead-in like 'This section'. Respond with "
    + 'JSON only: {"sections":[{"i":N,"summary":"..."}]}. No markdown.';
  const out = await aiJson(cfg, sys, blocks, 1200);
  const arr = (out && Array.isArray(out.sections)) ? out.sections : [];
  const map = {};
  for (const o of arr) {
    if (o && typeof o.i === "number" && typeof o.summary === "string") map[o.i] = o.summary;
  }
  return map;
}

// ---- Anthropic --------------------------------------------------------------

async function aiJson(cfg, system, user, maxTokens) {
  const text = await aiText(cfg, system, user, maxTokens || 1500);
  if (!text) return null;
  const obj = parseLooseJson(text);
  if (!obj) throw new Error(`unparseable AI JSON: ${text.slice(0, 160)}`);
  return obj;
}

async function aiText(cfg, system, user, maxTokens) {
  if (!cfg.apiKey) return null;
  const body = JSON.stringify({
    model: cfg.model, max_tokens: maxTokens,
    system, messages: [{ role: "user", content: user }],
  });
  const r = await fetch(ANTHROPIC_URL, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-api-key": cfg.apiKey,
      "anthropic-version": ANTHROPIC_VERSION,
    },
    body,
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`anthropic ${r.status}: ${t.slice(0, 180)}`);
  let j; try { j = JSON.parse(t); } catch { throw new Error(`anthropic non-JSON body: ${t.slice(0, 160)}`); }
  // Newer models may emit a leading "thinking" block, so take the text block(s),
  // not content[0] blindly.
  const blocks = (j && Array.isArray(j.content)) ? j.content : [];
  const text = blocks
    .filter((b) => b && b.type === "text" && typeof b.text === "string")
    .map((b) => b.text)
    .join("");
  if (text) return text;
  throw new Error(`anthropic no text block (stop=${j && j.stop_reason}): ${JSON.stringify(j).slice(0, 160)}`);
}

// Claude sometimes wraps JSON in prose/fences; recover the object.
function parseLooseJson(s) {
  try { return JSON.parse(s); } catch {}
  const fence = s.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fence) { try { return JSON.parse(fence[1]); } catch {} }
  const a = s.indexOf("{"), b = s.lastIndexOf("}");
  if (a >= 0 && b > a) { try { return JSON.parse(s.slice(a, b + 1)); } catch {} }
  return null;
}

// ---- feed parsing (regex, same approach as feed-proxy) ----------------------

function parseFeed(xml, limit) {
  const isAtom = /<feed[\s>]/i.test(xml) && /<entry[\s>]/i.test(xml);
  const blocks = isAtom
    ? (xml.match(/<entry[\s\S]*?<\/entry>/gi) || [])
    : (xml.match(/<item[\s\S]*?<\/item>/gi) || []);
  const items = [];
  for (const b of blocks) {
    if (items.length >= limit) break;
    const title = toText(tag(b, "title"));
    if (!title) continue;
    let link = "";
    if (isAtom) {
      const mm = b.match(/<link[^>]*rel=["']?alternate["']?[^>]*href=["']([^"']+)["']/i)
              || b.match(/<link[^>]*href=["']([^"']+)["']/i);
      link = mm ? mm[1] : "";
    } else {
      link = toText(tag(b, "link"));
    }
    const content = tag(b, "content:encoded") || tag(b, "content");
    const summary = tag(b, "description") || tag(b, "summary");
    items.push({ title, link, content: cleanHtml(content), summary: cleanHtml(summary) });
  }
  return items;
}

function tag(xml, name) {
  const m = xml.match(new RegExp(`<${name}[^>]*>([\\s\\S]*?)</${name}>`, "i"));
  return m ? m[1].trim() : "";
}

// ---- article extraction (Readability) ---------------------------------------

async function extractArticle(link) {
  const html = await fetchText(link);
  const { document } = parseHTML(html);
  if (!document.querySelector("base")) {
    const base = document.createElement("base");
    base.setAttribute("href", link);
    (document.head || document.documentElement).appendChild(base);
  }
  const reader = new Readability(document, { charThreshold: 200 });
  const article = reader.parse();
  if (!article || !article.content) return null;
  return sanitizeHtml(article.content);
}

// ---- weather (Open-Meteo) ---------------------------------------------------

const WMO = {
  0: "Clear", 1: "Mainly clear", 2: "Partly cloudy", 3: "Overcast",
  45: "Fog", 48: "Rime fog", 51: "Light drizzle", 53: "Drizzle", 55: "Heavy drizzle",
  61: "Light rain", 63: "Rain", 65: "Heavy rain", 66: "Freezing rain", 67: "Freezing rain",
  71: "Light snow", 73: "Snow", 75: "Heavy snow", 77: "Snow grains",
  80: "Rain showers", 81: "Rain showers", 82: "Violent showers",
  85: "Snow showers", 86: "Snow showers", 95: "Thunderstorm", 96: "Thunderstorm", 99: "Thunderstorm",
};

async function weatherLine(loc) {
  if (!loc || loc.lat == null || loc.lon == null) return null;
  const url = `https://api.open-meteo.com/v1/forecast?latitude=${loc.lat}&longitude=${loc.lon}`
    + `&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min,weather_code`
    + `&temperature_unit=fahrenheit&timezone=auto`;
  const r = await fetch(url, { headers: { "user-agent": UA } });
  if (!r.ok) return null;
  const w = await r.json();
  if (!w || !w.current) return null;
  const cur = w.current;
  const desc = WMO[cur.weather_code] || "";
  let hi = "?", lo = "?";
  if (w.daily && w.daily.temperature_2m_max) {
    hi = Math.round(w.daily.temperature_2m_max[0]);
    lo = Math.round(w.daily.temperature_2m_min[0]);
  }
  return `${(loc.name && loc.name) || "Weather"} — now ${Math.round(cur.temperature_2m || 0)}°F, ${desc}. Today ${hi}°/${lo}°F.`;
}

// ---- rendering --------------------------------------------------------------

function groupBySection(cfg, articles, ktnArticles) {
  // Section order: 1440 first (if any), then configured section order.
  const order = [];
  if (ktnArticles.length > 0) order.push("1440 Daily Digest");
  for (const s of cfg.sections) order.push(s.name);
  const map = new Map();
  for (const a of articles) {
    if (!map.has(a.section)) map.set(a.section, []);
    map.get(a.section).push(a);
  }
  const out = [];
  for (const name of order) {
    const arts = map.get(name);
    if (arts && arts.length) out.push({ name, articles: arts });
  }
  return out;
}

function renderHtml(cfg, m) {
  const anchor = (id) => "a" + id;

  const weatherHtml = m.weather.length
    ? `<div style="border:1px solid #000;padding:6px;margin:8px 0;">${m.weather.map(escapeHtml).join("<br/>")}</div>`
    : "";

  const briefHtml = m.brief
    ? `<h2>Editor's Brief</h2><p>${escapeHtml(m.brief).replace(/\n/g, "<br/>")}</p>`
    : "";

  // Front page: curated picks, full text inline, each anchored.
  const frontToc = [];
  const frontBodies = [];
  for (const x of m.front) {
    const a = x.a;
    frontToc.push(`<li><a href="#${anchor(a.id)}">${escapeHtml(a.title)}</a> <small>— ${escapeHtml(a.source)}</small></li>`);
    const blurb = x.blurb ? `<p><b>${escapeHtml(x.blurb)}</b></p>` : "";
    const src = a.link ? `<p><small><a href="${escapeHtml(a.link)}">source</a></small></p>` : "";
    frontBodies.push(
      `<h3 id="${anchor(a.id)}">${escapeHtml(a.title)}</h3>`
      + `<p><small>${escapeHtml(a.section)} · ${escapeHtml(a.source)}</small></p>`
      + blurb + a.fullHtml + src + "<hr/>");
  }

  // The rest, grouped by section — feed summaries inline, anchored, skipping
  // anything already on the front page.
  const restToc = [];
  const restBodies = [];
  for (const sec of m.sections) {
    const rest = sec.articles.filter((a) => !m.frontSet.has(a.id));
    if (rest.length === 0) continue;
    restToc.push(`<li><b>${escapeHtml(sec.name)}</b><ul>`);
    restBodies.push(`<h2 style="border-bottom:2px solid #000;">${escapeHtml(sec.name)}</h2>`);
    for (const a of rest) {
      restToc.push(`<li><a href="#${anchor(a.id)}">${escapeHtml(a.title)}</a> <small>— ${escapeHtml(a.source)}</small></li>`);
      const src = a.link ? `<p><small><a href="${escapeHtml(a.link)}">source</a></small></p>` : "";
      restBodies.push(
        `<h3 id="${anchor(a.id)}">${escapeHtml(a.title)}</h3>`
        + `<p><small>${escapeHtml(a.source)}</small></p>`
        + a.fullHtml + src + "<hr/>");
    }
    restToc.push("</ul></li>");
  }

  return `<!DOCTYPE html>
<html><head><meta charset="utf-8"/><title>${escapeHtml(cfg.title)} — ${escapeHtml(m.date)}</title></head>
<body>
<h1>${escapeHtml(cfg.title)}</h1>
<p><i>${escapeHtml(m.date)} · ${m.total} stories</i></p>
${weatherHtml}
${briefHtml}
<h2 style="border-bottom:3px double #000;">Front Page</h2>
<ol>
${frontToc.join("\n")}
</ol>
${frontBodies.join("\n")}
<h2 style="border-bottom:3px double #000;">More from today</h2>
<ul>
${restToc.join("\n")}
</ul>
${restBodies.join("\n")}
</body></html>`;
}

function placeholderHtml(env) {
  return `<!DOCTYPE html><html><head><meta charset="utf-8"/><title>The Daily</title></head>`
    + `<body><h1>The Daily</h1><p>No issue has been built yet. The nightly build will `
    + `create one, or trigger one now with <code>POST /build</code>.</p></body></html>`;
}

// ---- small utils ------------------------------------------------------------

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

async function mapLimit(items, limit, fn) {
  const queue = items.slice();
  const workers = [];
  for (let i = 0; i < Math.min(limit, queue.length); i++) {
    workers.push((async () => { let it; while ((it = queue.shift()) !== undefined) await fn(it); })());
  }
  await Promise.all(workers);
}

function decodeEntities(s) {
  if (!s) return "";
  return s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&apos;/g, "'")
    .replace(/&#160;|&nbsp;/g, " ")
    .replace(/&#(\d+);/g, (_m, n) => { const c = parseInt(n, 10); return c ? String.fromCharCode(c) : ""; })
    .replace(/&amp;/g, "&");
}

function toText(s) {
  if (!s) return "";
  s = s.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1").replace(/<[^>]+>/g, "");
  return decodeEntities(s).replace(/\s+/g, " ").trim();
}

// Clean feed-provided HTML: unwrap CDATA/escaped HTML, drop noisy/dangerous tags.
function cleanHtml(s) {
  if (!s) return "";
  const cdata = s.match(/^\s*<!\[CDATA\[([\s\S]*?)\]\]>\s*$/);
  s = cdata ? cdata[1] : decodeEntities(s);
  return sanitizeHtml(s);
}

function sanitizeHtml(s) {
  if (!s) return "";
  for (const t of ["script", "style", "iframe", "noscript", "form", "svg"]) {
    s = s.replace(new RegExp(`<${t}[^>]*>[\\s\\S]*?</${t}>`, "gi"), "");
    s = s.replace(new RegExp(`<${t}[^>]*/?>`, "gi"), "");
  }
  s = s.replace(/<!--[\s\S]*?-->/g, "");
  s = s.replace(/\son\w+\s*=\s*"[^"]*"/gi, "");
  s = s.replace(/\son\w+\s*=\s*'[^']*'/gi, "");
  s = s.replace(/href\s*=\s*"javascript:[^"]*"/gi, 'href="#"');
  return s;
}

function escapeHtml(s) {
  return String(s == null ? "" : s)
    .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function host(u) { try { return new URL(u).hostname.replace(/^www\./, ""); } catch { return u; } }

function isoDate(d, tzMin) {
  const t = new Date(d.getTime() + (tzMin || 0) * 60000);
  return t.toISOString().slice(0, 10);
}

function humanDate(d, tzMin) {
  const t = new Date(d.getTime() + (tzMin || 0) * 60000);
  const days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  const months = ["January", "February", "March", "April", "May", "June", "July",
    "August", "September", "October", "November", "December"];
  return `${days[t.getUTCDay()]}, ${months[t.getUTCMonth()]} ${t.getUTCDate()}, ${t.getUTCFullYear()}`;
}

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status, headers: { "content-type": "application/json; charset=utf-8" },
  });
}

function htmlResponse(html, status = 200) {
  return new Response(html, {
    status, headers: { "content-type": "text/html; charset=utf-8", "cache-control": "public, max-age=300" },
  });
}
