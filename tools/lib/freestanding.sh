#!/usr/bin/env bash
# Build the libraries of a program without a C library or std (core, alloc,
# compiler_builtins) from the same sources as the stage 1 compiler.
#   freestanding.sh <stage 1 sysroot> <target> <build cache> static|pic
# static: <sysroot>/freestanding, for the system's own programs and the SDK's.
# pic: <sysroot>/freestanding-pic, for the part of libc.so that is in Rust.
set -euo pipefail
prefix=${1:?stage 1 sysroot}
target=${2:?Silica target}
cache=${3:?build cache}
model=${4:?static or pic}
case "$model" in
  static) root=$prefix/freestanding ;;
  pic) root=$prefix/freestanding-pic ;;
  *) echo "error: unsupported relocation model $model" >&2; exit 2 ;;
esac
case "$target" in
  amd64-projectsilica-silica|aarch64-projectsilica-silica) ;;
  *) echo "error: unsupported freestanding SDK target $target" >&2; exit 2 ;;
esac
ws=$(cd "$(dirname "$(readlink -f "$0")")/../../.." && pwd)
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$ws/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC="$prefix/bin/rustc" RUSTC_WRAPPER="" CARGO_TARGET_DIR="$cache-$model"
unset CARGO_ENCODED_RUSTFLAGS
# The standard library is part of the compiler: it is built, as Rust's own
# build does it, with what a stable compiler refuses to everything else.
export RUSTC_BOOTSTRAP=1
# Under the names the compiler's own libraries have (remap-debuginfo).
src=$prefix/lib/rustlib/src/rust commit=$("$RUSTC" -vV | sed -n 's/^commit-hash: //p')
named="--remap-path-prefix=$src=/rustc/$commit --remap-path-prefix=$(readlink -f "$src")=/rustc/$commit"
export RUSTFLAGS="$named -Cpanic=abort -Crelocation-model=$model -Cforce-frame-pointers=yes -Zforce-unstable-if-unmarked"
dest=$root/lib/rustlib/$target
mkdir -p "$dest"
tmp=$(mktemp -d "$dest/build.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
mkdir "$tmp/lib"
cargo "+$channel" build --frozen --profile dist --target "$target" \
  --manifest-path "$prefix/lib/rustlib/src/rust/library/Cargo.toml" \
  -p core -p alloc -p compiler_builtins --features alloc/compiler-builtins-mem \
  --message-format=json-render-diagnostics >"$tmp/artifacts"
# Consume only this invocation's reported outputs, never old cache entries.
# A library holds its metadata; the file with nothing else is left behind.
jq -rs -e '
  [ .[] | select(.reason == "compiler-artifact")
    | select(.target.name == "core" or .target.name == "alloc" or .target.name == "compiler_builtins")
    | .filenames[] | select(endswith(".rlib")) ] as $files
  | if ($files | map(split("/")[-1] | sub("-[0-9a-f]+\\."; ".")) | sort)
      == ["liballoc.rlib","libcompiler_builtins.rlib","libcore.rlib"]
    then $files[] else error("incomplete freestanding SDK libraries") end
' "$tmp/artifacts" >"$tmp/files"
while IFS= read -r file; do cp "$file" "$tmp/lib/"; done <"$tmp/files"
# Bootstrap normally recreates stage 1. On a rebuild exchange directories
# atomically so an interrupted install cannot leave a partial library set.
if [ -d "$dest/lib" ]; then
  mv -T --exchange "$tmp/lib" "$dest/lib"
else
  mv -T "$tmp/lib" "$dest/lib"
fi
