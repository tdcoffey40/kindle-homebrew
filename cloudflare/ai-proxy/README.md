# kindle-ai-proxy

Keeps your real Anthropic key off the Kindle. The device sends its normal
Anthropic-style request with `x-api-key: <CLIENT_TOKEN>`; the Worker validates
that token, substitutes the real key, and forwards to Anthropic.

## Deploy
```bash
cd cloudflare/ai-proxy
npm install
wrangler login                       # one-time, opens your browser
wrangler secret put ANTHROPIC_API_KEY   # paste your real sk-ant-... key
wrangler secret put CLIENT_TOKEN         # make up a long random string
wrangler deploy
```
Deploy prints a URL like `https://kindle-ai-proxy.<you>.workers.dev`.

## Point the device at it
In `/mnt/us/apps/thedaily/config.lua`, set the `ai` block to:
```lua
ai = {
    provider = "anthropic",
    endpoint = "https://kindle-ai-proxy.<you>.workers.dev/ai",
    api_key  = "<CLIENT_TOKEN>",   -- the token, NOT your real key
    model    = "claude-haiku-5-5",
},
```
Workout and Bible read the same `ai` block, so all three go through the proxy.
Your real `sk-ant-...` key can then be removed from the device entirely.

## Notes
- `max_tokens` is clamped to 4096 server-side as a safety cap.
- `/health` returns `ok`.
- The proxy forwards the Anthropic response verbatim, so the device parses
  `content[1].text` exactly as before.
