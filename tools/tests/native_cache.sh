#!/usr/bin/env bash
# Simulate Cargo retaining a successful link. A changed installed libc with
# the same timestamp must invalidate just the matching architecture.
set -euo pipefail
src=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
tmp=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/native-cache.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
export SILICA_WS=$tmp CARGO_TARGET_DIR=$tmp/out PATH=$tmp/bin:$PATH
unset SILICA_SYSROOT
mkdir -p "$tmp/bin" "$tmp/system"
echo 'channel = "nightly-test"' >"$tmp/system/rust-toolchain.toml"
cat >"$tmp/bin/rustc" <<'SH'
#!/bin/sh
echo "$SILICA_WS/compiler"
SH
cat >"$tmp/bin/cargo" <<'SH'
#!/bin/sh
test "${RUSTC_WRAPPER-unset}" = "" || exit 1
test "$1" = "+nightly-test" || exit 1
exit 0
SH
mkdir -p "$tmp/compiler/bin"
cp "$tmp/bin/rustc" "$tmp/compiler/bin/rustc"
chmod +x "$tmp/bin/"*
for arch in x86_64 aarch64; do
  t=$arch-projectsilica-silica
  lib=$tmp/compiler/lib/rustlib/$t/lib/self-contained
  mkdir -p "$tmp/target/sysroot-$t/lib" "$lib" "$tmp/target/sysroot-$t/include"
  echo old >"$lib/libc.a"
  "$src/silica-cargo.sh" build --target "$t"
  mkdir -p "$CARGO_TARGET_DIR/$t"
  touch "$CARGO_TARGET_DIR/$t/probe"
done
t=x86_64-projectsilica-silica
"$src/silica-cargo.sh" build --target="$t"
test -f "$CARGO_TARGET_DIR/$t/probe"
lib=$tmp/compiler/lib/rustlib/$t/lib/self-contained/libc.a
echo new >"$lib"
touch -r "$CARGO_TARGET_DIR/$t/probe" "$lib"
"$src/silica-cargo.sh" build --target "$t"
if test -e "$CARGO_TARGET_DIR/$t/probe"; then
  echo "ERROR: changed self-contained libc did not invalidate the link" >&2
  exit 1
fi
test -f "$CARGO_TARGET_DIR/aarch64-projectsilica-silica/probe"
if "$src/silica-cargo.sh" build --target foreign 2>/dev/null; then
  echo "ERROR: accepted foreign target" >&2
  exit 1
fi
