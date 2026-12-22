#!/usr/bin/env bash
# make-manifest.sh — runs in CI (or locally) to build manifest.txt for a release.
# Reads components.tsv (checked into the repo) describing each shippable app,
# resolves the matching built file in dist/, computes sha256, and writes the
# release URL. Output: dist/manifest.txt (what the device fetches).
#
# components.tsv columns (tab-separated):
#   id <TAB> type <TAB> version <TAB> dist_glob <TAB> install_dir
#
# Usage: REPO=owner/name TAG=v0.3.0 ./scripts/make-manifest.sh
set -euo pipefail

REPO="${REPO:?set REPO=owner/name}"
TAG="${TAG:?set TAG=vX.Y.Z}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPEC="$ROOT/components.tsv"
DIST="$ROOT/dist"
OUT="$DIST/manifest.txt"

[ -f "$SPEC" ] || { echo "missing $SPEC"; exit 1; }
mkdir -p "$DIST"

{
  echo "# manifest for $REPO $TAG — generated $(date -u +%FT%TZ)"
  echo "# id<TAB>type<TAB>version<TAB>url<TAB>sha256<TAB>install_dir"
} > "$OUT"

grep -vE '^[[:space:]]*(#|$)' "$SPEC" | while IFS=$'\t' read -r id type version glob install; do
  # find the built artifact
  file=$(ls $DIST/$glob 2>/dev/null | head -1 || true)
  [ -n "$file" ] || { echo "WARN: no dist file for '$id' (glob: $glob)" >&2; continue; }
  sum=$(sha256sum "$file" | cut -d' ' -f1)
  url="https://github.com/$REPO/releases/download/$TAG/$(basename "$file")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$type" "$version" "$url" "$sum" "$install" >> "$OUT"
  echo "added $id $version ($(basename "$file"))" >&2
done

echo "wrote $OUT" >&2
cat "$OUT" >&2
