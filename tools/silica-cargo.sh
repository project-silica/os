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
: "${CARGO_TARGET_DIR:?the directory to build in}"

# Bind the cache to the target Cargo will actually build. Never derive a
# removal path from an unchecked command-line argument.
target=
args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --) break ;;
    --target|--target=*)
      [ -z "$target" ] || { echo "error: multiple targets" >&2; exit 2; }
      if [ "$1" = --target ]; then
        shift
        target=${1:?missing target}
      else
        target=${1#--target=}
      fi
      case "$target" in
        x86_64-projectsilica-silica|aarch64-projectsilica-silica) ;;
        *) echo "error: unsupported Silica target $target" >&2; exit 2 ;;
      esac ;;
    --target-dir|--target-dir=*) echo "error: use CARGO_TARGET_DIR" >&2; exit 2 ;;
  esac
  shift
done
: "${target:?pass an explicit Silica --target}"

prefix=$(rustc +silica-native --print sysroot)
std=$prefix/lib/rustlib/$target/lib
sysroot=${SILICA_SYSROOT:-$WS/target/sysroot-$target}
for d in "$std/self-contained" "$sysroot/include" "$sysroot/lib"; do
  [ -d "$d" ] || { echo "error: $d is missing: run os/tools/toolchain.sh" >&2; exit 1; }
done
# Stage 1 provides rustc. Select the workshop's pinned host Cargo explicitly
# instead of letting rustup pick an arbitrary installed nightly.
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$WS/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC=$prefix/bin/rustc
# Host wrappers may inject host-only linker options (e.g. -fuse-ld=mold).
export RUSTC_WRAPPER=""
mkdir -p "$CARGO_TARGET_DIR"
exec 9>>"$CARGO_TARGET_DIR/.$target.lock"
flock 9
built=$CARGO_TARGET_DIR/$target
id=$(
  {
    sha256sum "$RUSTC"
    for f in "$prefix"/lib/librustc_driver*.so "$prefix"/lib/rustlib/*/bin/rust-lld; do
      [ ! -f "$f" ] || sha256sum "$f"
    done
    find -L "$std" "$sysroot/include" "$sysroot/lib" -type f -print0 |
      sort -z | xargs -0 -r sha256sum
  } | sha256sum
)
if [ "$(cat "$built/.built-with" 2>/dev/null)" != "$id" ]; then
  rm -rf "$built"
  mkdir -p "$built"
  echo "$id" >"$built/.built-with"
fi
exec cargo "+$channel" "${args[@]}"
