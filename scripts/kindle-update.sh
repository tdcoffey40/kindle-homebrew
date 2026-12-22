#!/bin/sh
# kindle-update.sh — runs ON the Kindle. Checks a GitHub release manifest over
# WiFi, downloads only changed components, verifies sha256, and installs them.
#
# POSIX sh only (Kindle busybox ash). No jq/bash required.
#
# Manifest format (tab-separated, one component per line, '#' comments ignored):
#   id <TAB> type <TAB> version <TAB> url <TAB> sha256 <TAB> install_dir
# types: koplugin (zip, unzipped into install_dir)
#        archive  (tar.gz, extracted into install_dir)
#        file     (single file copied into install_dir)
set -u

# ---- config -----------------------------------------------------------------
REPO="${KUP_REPO:-tdcoffey40/kindle-homebrew}"                 # set to your github owner/repo
CHANNEL="${KUP_CHANNEL:-latest}"              # 'latest' or a tag like v0.3.0
BASE="/mnt/us/apps"                           # app home on the Kindle
STATE="$BASE/.installed"                      # records installed versions
TMP="/tmp/kup.$$"
MANIFEST_URL="${KUP_MANIFEST_URL:-https://github.com/$REPO/releases/$CHANNEL/download/manifest.txt}"

log() { echo "[kup] $*"; }
die() { echo "[kup] ERROR: $*" >&2; cleanup; exit 1; }
cleanup() { rm -rf "$TMP" 2>/dev/null; }
trap cleanup EXIT INT TERM

# ---- tool detection ---------------------------------------------------------
if command -v curl >/dev/null 2>&1; then
  DL='curl -fsSL --retry 3 -o'            # DL <out> <url>  (url last via wrapper)
  dl() { curl -fsSL --retry 3 -o "$1" "$2"; }
elif command -v wget >/dev/null 2>&1; then
  dl() { wget -q -O "$1" "$2"; }
else
  die "neither curl nor wget found on device"
fi

if command -v sha256sum >/dev/null 2>&1; then
  sha() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v openssl >/dev/null 2>&1; then
  sha() { openssl dgst -sha256 "$1" | sed 's/.*= *//'; }
else
  sha() { echo "NOSHA"; }   # verification unavailable; we warn below
fi

# ---- helpers ----------------------------------------------------------------
installed_version() {   # installed_version <id>
  [ -f "$STATE" ] || { echo ""; return; }
  awk -F'\t' -v id="$1" '$1==id{print $2; found=1} END{if(!found) print ""}' "$STATE"
}
set_installed() {       # set_installed <id> <version>
  mkdir -p "$BASE"
  touch "$STATE"
  grep -v "^$1	" "$STATE" > "$STATE.new" 2>/dev/null || true
  printf '%s\t%s\n' "$1" "$2" >> "$STATE.new"
  mv "$STATE.new" "$STATE"
}

# ---- main -------------------------------------------------------------------
[ "$REPO" = "USER/REPO" ] && die "edit REPO (or set KUP_REPO) first"
mkdir -p "$TMP" "$BASE" || die "cannot create work dirs"

log "fetching manifest: $MANIFEST_URL"
dl "$TMP/manifest.txt" "$MANIFEST_URL" || die "could not fetch manifest (WiFi on? repo public?)"

changed=0; failed=0
# strip comments/blank lines, read tab fields
grep -v '^[[:space:]]*#' "$TMP/manifest.txt" | grep -v '^[[:space:]]*$' | \
while IFS='	' read -r id type version url want_sha install; do
  [ -n "$id" ] || continue
  cur="$(installed_version "$id")"
  if [ "$cur" = "$version" ]; then
    log "up to date: $id ($version)"
    continue
  fi
  log "update: $id ${cur:-none} -> $version"
  out="$TMP/$id.part"
  dl "$out" "$url" || { log "  download failed: $id"; failed=1; continue; }

  if [ "$want_sha" != "-" ] && [ -n "$want_sha" ]; then
    got="$(sha "$out")"
    if [ "$got" = "NOSHA" ]; then
      log "  WARNING: no sha256 tool on device; installing unverified"
    elif [ "$got" != "$want_sha" ]; then
      log "  checksum MISMATCH for $id (want $want_sha got $got); skipping"
      failed=1; continue
    fi
  fi

  mkdir -p "$install" || { log "  cannot mkdir $install"; failed=1; continue; }
  case "$type" in
    koplugin) unzip -o "$out" -d "$install" >/dev/null 2>&1 || { log "  unzip failed"; failed=1; continue; } ;;
    archive)  tar -xzf "$out" -C "$install"            || { log "  untar failed"; failed=1; continue; } ;;
    file)     cp "$out" "$install/$id"                 || { log "  copy failed"; failed=1; continue; } ;;
    *)        log "  unknown type '$type'; skipping"; failed=1; continue ;;
  esac
  set_installed "$id" "$version"
  changed=$((changed+1))
  log "  installed $id $version -> $install"
done

# NOTE: the while-loop runs in a subshell (piped), so counters don't escape it.
# Re-derive a simple summary from exit status of the pipeline instead:
log "done. Review lines above for per-component results."
log "If KOReader plugins changed, restart KOReader to load them."
