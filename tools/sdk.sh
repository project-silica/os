#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)"
export SILICA_ROOT="$ROOT"

if [ "${1:-}" = "build" ]; then
  shift
  [ $# -ge 1 ] || { echo "usage: sdk.sh build <app-dir> [--arch amd64|aarch64] [--debug]" >&2; exit 2; }
  APP_DIR="$1"
  shift
  PROFILE_FLAG="--release"
  arch=amd64
  while [ $# -gt 0 ]; do
    case "$1" in
      --debug) PROFILE_FLAG=""; shift ;;
      --arch)
        case "${2:-}" in
          amd64|aarch64) arch=$2; shift 2 ;;
          *) echo "error: expected --arch amd64 or aarch64" >&2; exit 2 ;;
        esac ;;
      *) break ;;
    esac
  done
  export SILICA_WS="$ROOT" CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$APP_DIR/target}"
  exec "$ROOT/os/tools/silica-cargo.sh" --freestanding build --manifest-path "$APP_DIR/Cargo.toml" \
    --offline ${PROFILE_FLAG:+$PROFILE_FLAG} --target "$arch-projectsilica-silica" \
    --config 'source.crates-io.replace-with="vendored-sources"' \
    --config "source.vendored-sources.directory=\"$ROOT/system/vendor\"" \
    "$@"
fi

TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target/host-tools}"
BIN="$TARGET_DIR/debug/silica-sdk"
if [ ! -x "$BIN" ] || [ -n "$(find "$ROOT/os/host-tools/src/sdk.rs" "$ROOT/os/host-tools/Cargo.toml" "$ROOT/system/storage/pkg/src" "$ROOT/idl/idlc/src" -newer "$BIN" -print -quit 2>/dev/null)" ]; then
  CARGO_TARGET_DIR="$TARGET_DIR" cargo build --manifest-path "$ROOT/os/host-tools/Cargo.toml" --bin silica-sdk --offline --quiet
fi
exec "$BIN" "$@"
