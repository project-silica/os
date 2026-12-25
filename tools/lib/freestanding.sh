#!/usr/bin/env bash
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
  amd64-projectsilica-silica|aarch64-projectsilica-silica|riscv64-projectsilica-silica) ;;
  *) echo "error: unsupported freestanding SDK target $target" >&2; exit 2 ;;
esac
ws=$(cd "$(dirname "$(readlink -f "$0")")/../../.." && pwd)
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$ws/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC="$prefix/bin/rustc" RUSTC_WRAPPER="" CARGO_TARGET_DIR="$cache-$model"
unset CARGO_ENCODED_RUSTFLAGS
export RUSTC_BOOTSTRAP=1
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
jq -rs -e '
  [ .[] | select(.reason == "compiler-artifact")
    | select(.target.name == "core" or .target.name == "alloc" or .target.name == "compiler_builtins")
    | .filenames[] | select(endswith(".rlib")) ] as $files
  | if ($files | map(split("/")[-1] | sub("-[0-9a-f]+\\."; ".")) | sort)
      == ["liballoc.rlib","libcompiler_builtins.rlib","libcore.rlib"]
    then $files[] else error("incomplete freestanding SDK libraries") end
' "$tmp/artifacts" >"$tmp/files"
while IFS= read -r file; do cp "$file" "$tmp/lib/"; done <"$tmp/files"
if [ -d "$dest/lib" ]; then
  mv -T --exchange "$tmp/lib" "$dest/lib"
else
  mv -T "$tmp/lib" "$dest/lib"
fi
