#!/usr/bin/env bash
# Model x.py replacing its build directory during a rebuild. The installed
# files must survive and an incomplete rebuild must never replace them.
set -euo pipefail
src=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
tmp=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/publication.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
export RUSTUP_HOME=$tmp/rustup
stage=$tmp/stage1
target=amd64-projectsilica-silica
mkdir -p "$stage/bin" "$stage/lib/rustlib/host/bin" "$tmp/llvm/lib"
lib=lib/rustlib/$target/lib
mkdir -p "$stage/$lib/self-contained"
cp /bin/true "$stage/bin/rustc"
cp /bin/true "$tmp/llvm/lld"
ln -s "$tmp/llvm/lld" "$stage/lib/rustlib/host/bin/rust-lld"
mkdir -p "$tmp/source/library/backtrace" "$stage/lib/rustlib"/{src,rustc-src}
echo 'library sources' >"$tmp/source/library/Cargo.toml"
echo 'gitdir: outside' >"$tmp/source/library/backtrace/.git"
ln -s "$tmp/source" "$stage/lib/rustlib/src/rust"
ln -s "$tmp/source" "$stage/lib/rustlib/rustc-src/rust"
echo first >"$stage/$lib/libstd-test.rlib"
echo runtime >"$stage/$lib/self-contained/libc.a"
publish() { "$src/lib/publish-rust.sh" "$stage" "$tmp/llvm" "$tmp/installed" host amd64; }
publish
first=$(readlink -f "$tmp/installed/current")
for destination in "$tmp/source" ../absent ../../outside; do
  ln -s "$destination" "$stage/bin/extra"
  if publish >/dev/null 2>&1; then
    echo 'ERROR: registered a broken or external link' >&2
    exit 1
  fi
  unlink "$stage/bin/extra"
  test "$first" = "$(readlink -f "$tmp/installed/current")"
done
test "$(cat "$first/$lib/libstd-test.rlib")" = first
test "$(rustup which --toolchain silica-native rustc)" -ef "$first/bin/rustc"
# A library that names the workshop it was built in is not what the same
# sources give elsewhere.
ws=$(cd "$src/../.." && pwd -P)
echo "assert $ws/mlibc/options/string.cpp" >"$stage/$lib/libnamed.rlib"
if said=$(publish 2>&1); then
  echo 'ERROR: installed a compiler that names its build directory' >&2
  exit 1
fi
grep -q 'name the directory.*libnamed.rlib' <<<"$said"
unlink "$stage/$lib/libnamed.rlib"
test "$first" = "$(readlink -f "$tmp/installed/current")"
echo second >"$stage/$lib/libstd-test.rlib"
mv "$stage/$lib/self-contained/libc.a" "$tmp/saved"
if publish >/dev/null 2>&1; then
  echo 'ERROR: installed an incomplete runtime' >&2
  exit 1
fi
test "$first" = "$(readlink -f "$tmp/installed/current")"
test "$(cat "$first/$lib/libstd-test.rlib")" = first
mv "$tmp/saved" "$stage/$lib/self-contained/libc.a"
publish
second=$(readlink -f "$tmp/installed/current")
test "$first" != "$second"
test "$(cat "$second/$lib/libstd-test.rlib")" = second
test "$(rustup which --toolchain silica-native rustc)" -ef "$second/bin/rustc"
# A generation with the right name but changed bytes must be rejected.
echo stale >"$first/$lib/libstd-test.rlib"
echo first >"$stage/$lib/libstd-test.rlib"
if publish >/dev/null 2>&1; then
  echo "ERROR: reused a corrupt installation" >&2
  exit 1
fi
test "$second" = "$(readlink -f "$tmp/installed/current")"
echo first >"$first/$lib/libstd-test.rlib"
touch "$first/$lib/stale.rlib"
if publish >/dev/null 2>&1; then
  echo "ERROR: reused a generation with an unlisted library" >&2
  exit 1
fi
unlink "$first/$lib/stale.rlib"
test "$second" = "$(readlink -f "$tmp/installed/current")"
mv "$stage" "$tmp/replaced"
mv "$tmp/llvm" "$tmp/rebuilt"
mv "$tmp/source" "$tmp/changed"
for release in "$first" "$second"; do
  test "$(cat "$release/lib/rustlib/src/rust/library/Cargo.toml")" = 'library sources'
  test ! -e "$release/lib/rustlib/src/rust/library/backtrace/.git"
  if grep -q $'\t/' "$release/SYMLINKS"; then
    echo 'ERROR: registered a link into a mutable build or source tree' >&2
    exit 1
  fi
  (cd "$release" && sha256sum --quiet -c SHA256SUMS)
  "$release/lib/rustlib/host/bin/rust-lld"
done
