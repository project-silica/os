#!/usr/bin/env bash
# Silica Native Application SDK convenience wrapper (`os/host-tools/src/sdk.rs`).
#
# Usage:
#   ./tools/sdk.sh new <name> <dir>
#   ./tools/sdk.sh build <app-dir> [--debug]
#   ./tools/sdk.sh pack <app-dir> <out-dir> [--seed <seed-file>] [--bin <elf-path>]
#   ./tools/sdk.sh verify <bundle-dir> <keys-file>
#   ./tools/sdk.sh docs <out-dir> [--idl-dir <path>]
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)"
export SILICA_ROOT="$ROOT"

if [ "${1:-}" = "build" ]; then
  shift
  [ $# -ge 1 ] || { echo "usage: sdk.sh build <app-dir> [--debug]" >&2; exit 2; }
  APP_DIR="$1"
  shift
  PROFILE_FLAG="--release"
  if [ "${1:-}" = "--debug" ]; then
    PROFILE_FLAG=""
    shift
  fi
  TARGET_SPEC="$ROOT/kernel/targets/x86_64-silica-user.json"
  APP_TARGET_DIR="${CARGO_TARGET_DIR:-$APP_DIR/target}"
  TOOLCHAIN="$(sed -n 's/^channel = "\(.*\)"/\1/p' "$ROOT/system/rust-toolchain.toml")"
  SYSROOT_VENDOR="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc --print sysroot)/lib/rustlib/src/rust/library/vendor"
  MERGED_VENDOR="$APP_TARGET_DIR/merged-vendor"
  mkdir -p "$MERGED_VENDOR"
  for crate in "$SYSROOT_VENDOR"/* "$ROOT/system/vendor"/*; do
    [ -f "$crate/.cargo-checksum.json" ] || continue
    ln -sfn "$crate" "$MERGED_VENDOR/$(basename "$crate")"
  done
  exec env RUSTUP_TOOLCHAIN="$TOOLCHAIN" CARGO_TARGET_DIR="$APP_TARGET_DIR" RUSTC_WRAPPER="" cargo build \
    --manifest-path "$APP_DIR/Cargo.toml" \
    --offline \
    ${PROFILE_FLAG:+$PROFILE_FLAG} \
    --target "$TARGET_SPEC" \
    -Zjson-target-spec \
    -Zbuild-std=core,alloc,compiler_builtins \
    -Zbuild-std-features=compiler-builtins-mem \
    --config "source.crates-io.replace-with=\"vendored-sources\"" \
    --config "source.vendored-sources.directory=\"$MERGED_VENDOR\"" \
    "$@"
fi

TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target/host-tools}"
BIN="$TARGET_DIR/debug/silica-sdk"
if [ ! -x "$BIN" ] || [ -n "$(find "$ROOT/os/host-tools/src/sdk.rs" "$ROOT/os/host-tools/Cargo.toml" "$ROOT/system/storage/pkg/src" "$ROOT/idl/idlc/src" -newer "$BIN" -print -quit 2>/dev/null)" ]; then
  CARGO_TARGET_DIR="$TARGET_DIR" cargo build --manifest-path "$ROOT/os/host-tools/Cargo.toml" --bin silica-sdk --offline --quiet
fi
exec "$BIN" "$@"
