#!/usr/bin/env bash
# Build the SDK library profile from the same sources as the stage 1 compiler.
set -euo pipefail
prefix=${1:?stage 1 sysroot}
target=${2:?Silica target}
cache=${3:?build cache}
case "$target" in
  amd64-projectsilica-silica|aarch64-projectsilica-silica) ;;
  *) echo "error: unsupported freestanding SDK target $target" >&2; exit 2 ;;
esac
ws=$(cd "$(dirname "$(readlink -f "$0")")/../../.." && pwd)
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$ws/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC="$prefix/bin/rustc" RUSTC_WRAPPER="" CARGO_TARGET_DIR="$cache"
unset CARGO_ENCODED_RUSTFLAGS
export RUSTFLAGS="-Cpanic=abort -Crelocation-model=static -Cforce-frame-pointers=yes -Zlink-native-libraries=no -Zforce-unstable-if-unmarked"
dest=$prefix/freestanding/lib/rustlib/$target
mkdir -p "$dest"
tmp=$(mktemp -d "$dest/build.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
mkdir "$tmp/lib"
cargo "+$channel" build --frozen --profile dist --target "$target" \
  --manifest-path "$prefix/lib/rustlib/src/rust/library/Cargo.toml" \
  -p core -p alloc -p compiler_builtins --features alloc/compiler-builtins-mem \
  --message-format=json-render-diagnostics >"$tmp/artifacts"
# Consume only this invocation's reported outputs, never old cache entries.
jq -rs -e '
  [ .[] | select(.reason == "compiler-artifact")
    | select(.target.name == "core" or .target.name == "alloc" or .target.name == "compiler_builtins")
    | .filenames[] | select(endswith(".rlib") or endswith(".rmeta")) ] as $files
  | if ($files | map(split("/")[-1] | sub("-[0-9a-f]+\\."; ".")) | sort)
      == ["liballoc.rlib","liballoc.rmeta","libcompiler_builtins.rlib","libcompiler_builtins.rmeta","libcore.rlib","libcore.rmeta"]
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
