#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
self=$(readlink -f "$0")
stage=${1:?stage1} llvm=${2:?LLVM prefix} root=${3:?installation directory} host=${4:?host}
shift 4
[ "$#" -gt 0 ] || exit 2
mkdir -p "$root"
root=$(cd "$root" && pwd -P)
work=$(mktemp -d "$root/.candidate.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
candidate=$work/image
mkdir "$candidate"
cp -a --reflink=auto "$stage/." "$candidate/"
cd "$candidate"
test -x bin/rustc
for arch in "$@"; do
  case "$arch" in amd64|aarch64) ;; *) exit 2 ;; esac
  lib=lib/rustlib/$arch-projectsilica-silica/lib
  if ! compgen -G "$lib/libstd-*.rlib" >/dev/null || [ ! -s "$lib/self-contained/libc.a" ]; then
    echo "ERROR: refusing an incomplete $arch sysroot" >&2
    exit 1
  fi
done

linker=lib/rustlib/$host/bin/rust-lld
cp -L --reflink=auto "$linker" bin/rust-lld
ln -sfnT ../../../../bin/rust-lld "$linker"
for file in "$llvm"/lib/libLLVM.so.*; do
  [ -f "$file" ] || continue
  cp -L --reflink=auto "$file" lib/
done
sources=lib/rustlib/src/rust
if [ -L "$sources" ]; then
  src=$(readlink -e "$sources")
  test -f "$src/library/Cargo.toml"
  unlink "$sources"
  mkdir "$sources"
  tar -C "$src" --exclude=.git --exclude=target -cf - library | tar -C "$sources" -xf -
fi
if [ -L lib/rustlib/rustc-src/rust ]; then unlink lib/rustlib/rustc-src/rust; fi
find . -type l -print0 >"$work/links"
while IFS= read -r -d '' file; do
  if [[ $(readlink "$file") = /* || $(readlink -e "$file") != "$candidate/"* ]]; then
    echo "ERROR: compiler link does not resolve inside the installation: $file" >&2
    exit 1
  fi
done <"$work/links"
ws=$(cd "$(dirname "$self")/../../.." && pwd)
status=0
hits=$(grep -rlaF -e "$ws/" .) || status=$?
if [ "$status" != 1 ]; then
  echo "ERROR: compiler files name the directory they were built in, $ws: ${hits//$'\n'/ }" >&2
  exit 1
fi
bin/rustc -vV >/dev/null
"$linker" -flavor gnu --version >/dev/null
find . -type l -printf '%P\t%l\n' | sort >SYMLINKS
manifest() {
  find . -type f ! -path ./SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum
}
manifest >"$work/checks"
digest=$(sha256sum "$work/checks")
release=$root/${digest%% *}
mv "$work/checks" SHA256SUMS
cd "$root"
if [ -d "$release" ]; then
  cmp "$candidate/SHA256SUMS" "$release/SHA256SUMS"
else
  mv -T "$candidate" "$release"
fi
(cd "$release" && manifest | cmp - SHA256SUMS &&
  find . -type l -printf '%P\t%l\n' | sort | cmp - SYMLINKS)
ln -s "$release" "$work/current"
mv -Tf "$work/current" "$root/current"
if [ ! "$(rustup which --toolchain silica-native rustc 2>/dev/null || :)" -ef "$release/bin/rustc" ]; then
  rustup toolchain link silica-native "$root/current"
fi
echo "[toolchain] installed $release"
