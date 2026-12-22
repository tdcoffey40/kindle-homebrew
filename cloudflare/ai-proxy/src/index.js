// Kindle AI key proxy — keeps the real Anthropic key off the device.
//
// The Kindle posts an Anthropic-style request to /ai with header
//   x-api-key: <CLIENT_TOKEN>
// This Worker checks that token, swaps in the real ANTHROPIC_API_KEY, forwards
// to the Anthropic Messages API, and returns the response verbatim. The device
// keeps its exact existing call shape (The Daily / Workout / Bible aiText()).

const ANTHROPIC_URL = "https://api.anthropic.com/v1/messages";
const DEFAULT_VERSION = "2023-06-01";
const MAX_TOKENS_CAP = 4096; // clamp so a leaked client token can't run up a bill

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (url.pathname === "/health") return new Response("ok");
    if (request.method !== "POST" || url.pathname !== "/ai") {
      return json({ error: "POST /ai only" }, 405);
    }
    if (!env.ANTHROPIC_API_KEY) return json({ error: "server missing key" }, 500);

    // client auth: accept x-api-key (device reuses this) or Bearer
    const presented = request.headers.get("x-api-key")
      || (request.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    if (!env.CLIENT_TOKEN || presented !== env.CLIENT_TOKEN) {
      return json({ error: "unauthorized" }, 401);
    }

    let body;
    try { body = await request.json(); } catch { return json({ error: "bad json" }, 400); }
    if (!body || !Array.isArray(body.messages)) return json({ error: "messages required" }, 400);
    if (typeof body.max_tokens !== "number" || body.max_tokens > MAX_TOKENS_CAP) {
      body.max_tokens = Math.min(body.max_tokens || 1024, MAX_TOKENS_CAP);
    }

    const upstream = await fetch(ANTHROPIC_URL, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-api-key": env.ANTHROPIC_API_KEY,
        "anthropic-version": request.headers.get("anthropic-version") || DEFAULT_VERSION,
      },
      body: JSON.stringify(body),
    });

    // pass the response straight back (status + JSON body)
    const text = await upstream.text();
    return new Response(text, {
      status: upstream.status,
      headers: { "content-type": upstream.headers.get("content-type") || "application/json" },
    });
  },
};

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status, headers: { "content-type": "application/json; charset=utf-8" },
  });
}
