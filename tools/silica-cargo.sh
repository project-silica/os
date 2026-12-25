#!/usr/bin/env bash
set -euo pipefail

WS=${SILICA_WS:-$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd -P)}
: "${CARGO_TARGET_DIR:?the directory to build in}"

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
        riscv64-projectsilica-silica)
          [ "$kind" = freestanding ] || { echo "error: $target has the kernel's own programs only" >&2; exit 2; } ;;
        *) [ "$kind" = kernel ] || { echo "error: unsupported Silica target $target" >&2; exit 2; } ;;
      esac ;;
    --target-dir|--target-dir=*) echo "error: use CARGO_TARGET_DIR" >&2; exit 2 ;;
  esac
  shift
done
: "${target:?pass an explicit Silica --target}"
if [ "$target" = amd64-projectsilica-silica ]; then export NASMENV=-felf64; fi

prefix=$(rustc +silica-native --print sysroot)
std=$prefix/lib/rustlib/$target/lib
sysroot=${SILICA_SYSROOT:-$WS/target/sysroot-$target}
case "$kind" in freestanding)
  root=$prefix/freestanding
  inputs=("$root/lib/rustlib/$target/lib")
  flags=("--sysroot=$root")
  while read -r for flag; do
    case "$for" in all | "${target%%-*}") flags+=("$flag") ;; esac
  done <"$(dirname "$(readlink -f "$0")")/lib/freestanding.flags"
  printf -v CARGO_ENCODED_RUSTFLAGS '%s\037' "${flags[@]}"
  export CARGO_ENCODED_RUSTFLAGS=${CARGO_ENCODED_RUSTFLAGS%$'\037'} ;;
hosted)
  inputs=("$std" "$std/self-contained" "$sysroot/include" "$sysroot/lib")
  clang=${SILICA_CC:-$WS/target/llvm-silica/bin/clang}
  llvm=$(dirname "$clang")
  compiler=("$llvm"/clang-[0-9]* "$llvm"/../lib/libLLVM.so.* "$llvm"/../lib/libclang-cpp.so.*) ;;
kernel) inputs=("$std") ;;
esac
for d in "${inputs[@]}"; do
  [ -d "$d" ] || { echo "error: $d is missing: run os/tools/toolchain.sh" >&2; exit 1; }
done
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$WS/system/rust-toolchain.toml")
: "${channel:?missing workspace Cargo version}"
export RUSTC=$prefix/bin/rustc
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
  CARGO=$(rustup which --toolchain "$channel" cargo)
  export CARGO
  exec "$prefix/bin/cargo-clippy" "${args[@]}"
fi
exec cargo "+$channel" "${args[@]}"
