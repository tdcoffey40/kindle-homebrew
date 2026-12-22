#!/usr/bin/env bash
# Runs the kindlepw2 toolchain container and builds the project.
# Mounts this directory into the container and discovers the gcc prefix.
set -euo pipefail
IMG="kindle-kox:kindlepw2"
docker run --rm -v "$PWD":/work -w /work "$IMG" bash -lc '
  set -e
  # Find the cross gcc the image ships (prefix like arm-kindlepw2-linux-gnueabi-gcc)
  GCC=$(ls /home/kox/x-tools/*/bin/*-gcc 2>/dev/null | head -1 || true)
  [ -z "$GCC" ] && GCC=$(command -v $(ls /home/kox/x-tools/*/bin/ 2>/dev/null | grep -m1 gcc) || true)
  if [ -z "$GCC" ]; then echo "ERROR: cross gcc not found in image"; ls -R /home/kox/x-tools 2>/dev/null | head; exit 1; fi
  BINDIR=$(dirname "$GCC")
  PREFIX=$(basename "$GCC" gcc)   # e.g. arm-kindlepw2-linux-gnueabi-
  export PATH="$BINDIR:$PATH"
  echo "Using: $GCC"
  make CROSS="$PREFIX"
  echo "--- file(out/hello):"; file out/hello
'
