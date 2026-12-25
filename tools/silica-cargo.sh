#!/usr/bin/env bash
# Cargo with Silica's toolchain, for what is built for Silica itself:
#
#   CARGO_TARGET_DIR=<dir> tools/silica-cargo.sh build --target amd64-projectsilica-silica ...
#
# --freestanding first: a program with no C library or std (the system's own).
# --kernel first: the kernel, which has no system below it and is built for
# Rust's own bare-metal targets (common.sh: kernel_target). Any stable Rust
# builds it; Silica's saves no registers on the ways into it (cpu.rs). A
# program is built for Silica and nothing else.
#
# A program's C and C++ are compiled by Silica's Clang against Silica's own
# headers. The host's compiler would take the host's, and the objects would
# link all the same.
#
# Cargo knows a compiler by its version alone, which a rebuild of ours keeps:
# it would link what an earlier standard library and C library gave with what
# these give. So what was built for Silica in <dir> is kept only as long as
# the standard library and the C headers are those it was built with.
set -euo pipefail

WS=${SILICA_WS:-$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd -P)}
: "${CARGO_TARGET_DIR:?the directory to build in}"

# Bind the cache to the target Cargo will actually build. Never derive a
# removal path from an unchecked command-line argument.
kind=hosted compiler=()
case "${1:-}" in --freestanding|--kernel) kind=${1#--}; shift ;; esac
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
        amd64-projectsilica-silica|aarch64-projectsilica-silica)
          [ "$kind" != kernel ] || { echo "error: $target is a program's target, not the kernel's" >&2; exit 2; } ;;
        *) [ "$kind" = kernel ] || { echo "error: unsupported Silica target $target" >&2; exit 2; } ;;
      esac ;;
    --target-dir|--target-dir=*) echo "error: use CARGO_TARGET_DIR" >&2; exit 2 ;;
  esac
  shift
done
: "${target:?pass an explicit Silica --target}"
# NASM otherwise defaults to flat binary for an unfamiliar triple.
if [ "$target" = amd64-projectsilica-silica ]; then export NASMENV=-felf64; fi

prefix=$(rustc +silica-native --print sysroot)
std=$prefix/lib/rustlib/$target/lib
sysroot=${SILICA_SYSROOT:-$WS/target/sysroot-$target}
case "$kind" in freestanding)
  # The compiler's hosted alloc can unwind and expects a C runtime.
  # Link only the aborting libraries built with compiler-builtins-mem.
  root=$prefix/freestanding
  inputs=("$root/lib/rustlib/$target/lib")
  flags=("--sysroot=$root" -Cpanic=abort -Crelocation-model=static -Cforce-frame-pointers=yes
         -Clink-self-contained=no -Clink-arg=--image-base=0x400000)
  if [ "$target" = aarch64-projectsilica-silica ]; then flags+=(-Clink-arg=--fix-cortex-a53-843419); fi
  printf -v CARGO_ENCODED_RUSTFLAGS '%s\037' "${flags[@]}"
  export CARGO_ENCODED_RUSTFLAGS=${CARGO_ENCODED_RUSTFLAGS%$'\037'} ;;
hosted)
  inputs=("$std" "$std/self-contained" "$sysroot/include" "$sysroot/lib")
  clang=${SILICA_CC:-$WS/target/llvm-silica/bin/clang}
  llvm=$(dirname "$clang")
  # The files alone say which compiler this is: its version stays.
  compiler=("$llvm"/clang-[0-9]* "$llvm"/../lib/libLLVM.so.* "$llvm"/../lib/libclang-cpp.so.*) ;;
kernel) inputs=("$std") ;;
esac
for d in "${inputs[@]}"; do
  [ -d "$d" ] || { echo "error: $d is missing: run os/tools/toolchain.sh" >&2; exit 1; }
done
# Stage 1 provides rustc, of the release the workshop pins; its Cargo is that
# release's own.
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$WS/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC=$prefix/bin/rustc
# No wrapper but this suite's own: one of the host's may add options for the
# host's linker (-fuse-ld=mold).
case "${RUSTC_WRAPPER:-}" in */tools/lib/rustc.sh) ;; *) export RUSTC_WRAPPER="" ;; esac
export SILICA_PATHS="${SILICA_PATHS:-}"$'\n'"$(realpath "$prefix")=/silica/toolchain"$'\n'"$prefix=/silica/toolchain"
if [ "$kind" = hosted ]; then
  cflags=(--target="$target" --sysroot="$sysroot")
  case "$target" in
    amd64-*) cflags+=(-march=x86-64-v3) ;;
    aarch64-*) cflags+=(-march=armv8-a) ;;
  esac
  while IFS= read -r path; do
    [ -z "$path" ] || cflags+=("-ffile-prefix-map=$path")
  done <<<"$SILICA_PATHS"
  # What build scripts read (the cc and cmake crates), for this target only.
  # What they build for the host is still the host's.
  t=${target//-/_}
  printf -v flags '%q ' "${cflags[@]}"
  export CC_SHELL_ESCAPED_FLAGS=1 \
    "CC_$t=$clang" "CXX_$t=$clang++" "AR_$t=$llvm/llvm-ar" "RANLIB_$t=$llvm/llvm-ranlib" \
    "CFLAGS_$t=$flags" "CXXFLAGS_$t=$flags"
fi
mkdir -p "$CARGO_TARGET_DIR"
exec 9>>"$CARGO_TARGET_DIR/.$target.lock"
flock 9
built=$CARGO_TARGET_DIR/$target
id=$(
  {
    sha256sum "$RUSTC"
    for f in "$prefix"/lib/librustc_driver*.so "$prefix"/lib/rustlib/*/bin/rust-lld "${compiler[@]}"; do
      [ ! -f "$f" ] || sha256sum "$f"
    done
    find -L "${inputs[@]}" -type f -print0 |
      sort -zu | xargs -0 -r sha256sum
  } | sha256sum
)
if [ "$(cat "$built/.built-with" 2>/dev/null)" != "$id" ]; then
  rm -rf "$built"
  mkdir -p "$built"
  echo "$id" >"$built/.built-with"
fi
if [ "${args[0]}" = clippy ]; then
  # A driver from the bootstrap host's nightly would load a different
  # compiler library and interpret a different set of target triples.
  CARGO=$(rustup which --toolchain "$channel" cargo)
  export CARGO
  exec "$prefix/bin/cargo-clippy" "${args[@]}"
fi
exec cargo "+$channel" "${args[@]}"
