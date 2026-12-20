#!/usr/bin/env bash
# Cargo with Silica's toolchain, for what is built for Silica itself:
#
#   CARGO_TARGET_DIR=<dir> tools/silica-cargo.sh build --target x86_64-projectsilica-silica ...
#
# Cargo knows a compiler by its version alone, which a rebuild of ours keeps:
# it would link what an earlier standard library and C library gave with what
# these give. So what was built for Silica in <dir> is kept only as long as
# the standard library and the C headers are those it was built with.
set -euo pipefail

WS=${SILICA_WS:-$(cd "$(dirname "$0")/../.." && pwd)}
TARGET=x86_64-projectsilica-silica
: "${CARGO_TARGET_DIR:?the directory to build in}"

std=$(rustc +silica-native --print sysroot)/lib/rustlib/$TARGET/lib
headers=${SILICA_SYSROOT:-$WS/target/sysroot-$TARGET}/include
for d in "$std" "$headers"; do
  [ -d "$d" ] || { echo "error: $d is missing: run os/tools/toolchain.sh" >&2; exit 1; }
done
id=$( { find "$std" -maxdepth 1 -type f -print0; find "$headers" -type f -print0; } | sort -z | xargs -0 sha256sum | sha256sum)
built=$CARGO_TARGET_DIR/$TARGET
if [ "$(cat "$built/.built-with" 2>/dev/null)" != "$id" ]; then
  rm -rf "$built"
  mkdir -p "$built"
  echo "$id" >"$built/.built-with"
fi
export CARGO_TARGET_DIR
exec cargo +silica-native "$@"
