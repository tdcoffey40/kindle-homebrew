# kindle-homebrew

Homebrew apps for a jailbroken **Kindle Paperwhite 3** (firmware 5.16.2.1.1,
"hdnext" jailbreak stack), plus an over-the-air update pipeline.

## What's here

| Path | What it is |
|---|---|
| `plugins/thedesk.koplugin/` | **The Desk** — a KOReader launcher: tiles for The Daily, notes, puzzles, library |
| `plugins/thedaily.koplugin/` | **The Daily** — compiles a clean dated "issue" from your RSS/Atom sources, with an optional AI brief |
| `scripts/kindle-update.sh` | runs **on the Kindle**: checks the latest release manifest over WiFi and installs what changed |
| `scripts/make-manifest.sh` | runs **in CI**: turns built files into `manifest.txt` (checksums + release URLs) |
| `components.tsv` | the list of shippable components |
| `Dockerfile`, `Makefile`, `build.sh`, `src/` | cross-compile toolchain for future **native** (C/GTK) apps |

Two app tracks:
- **KOReader plugins** (Lua) — no toolchain; packaged and shipped as `.zip`.
- **Native apps** (C) — cross-compiled for `arm-kindlepw2-linux-gnueabi` in the
  container built by `Dockerfile`.

## Release & update flow

1. Tag a release: `git tag v0.1.0 && git push --tags`.
2. GitHub Actions (`.github/workflows/release.yml`) packages the plugins,
   generates `manifest.txt`, and publishes a GitHub Release with the assets.
3. On the Kindle, run `scripts/kindle-update.sh` (WiFi on). It reads the
   manifest, downloads only changed components, verifies SHA-256, and installs:
   - `koplugin` → unzipped into `/mnt/us/koreader/plugins/`
   - `archive`  → extracted into its install dir
   - `file`     → copied into its install dir

CI can build and publish, but it can't push onto the Kindle — the device pulls.

## Installing on the device (first time)

1. Install KOReader: in the home-screen search bar, `;kpm update` then
   `;kpm install koreader`.
2. Either run `scripts/kindle-update.sh` on the device (set `KUP_REPO` if your
   repo differs), or copy the `.koplugin` folders into
   `/mnt/us/koreader/plugins/` over USB.
3. Restart KOReader. **The Desk** and **The Daily** appear under the Tools menu.

## The Daily config

On first run it writes a template to `/mnt/us/apps/thedaily/config.lua`. Edit it
over USB to set your feeds and (optionally) an OpenAI-compatible AI endpoint +
key. **The key stays on the device** — `config.lua` is git-ignored and never
shipped.
