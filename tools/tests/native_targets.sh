#!/usr/bin/env bash
# Reusing a result after a compiler or target library changed is a false pass.
set -euo pipefail
tools=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
WS=$(mktemp -d "${TMPDIR:-/tmp}/native-targets.XXXXXXXX")
trap 'rm -rf -- "${WS:?}"' EXIT
export SILICA_WS="$WS" SILICA_CONTAINED=1
unset SILICA_SYSROOT SILICA_CC
SILICA_LLVM_PREFIX=$WS/llvm
mkdir -p "$WS/kernel/targets" "$WS/os/tools/lib"
bad() { echo "ERROR: native targets: $*" >&2; exit 1; }
purity() { "$tools/check-target-purity.sh" >"$WS/results" 2>&1; }
purity || { cat "$WS/results"; exit 1; }
touch "$WS/kernel/targets/amd64-silica-user.json"
if purity; then bad 'a provisional user profile passed'; fi
grep -q 'amd64-silica-user.json' "$WS/results" || bad 'profile was not diagnosed'
unlink "$WS/kernel/targets/amd64-silica-user.json"
for spec in --target=amd64-silica.json --target=amd64-silica-user.json; do
  if CARGO_TARGET_DIR="$WS/cargo" "$tools/silica-cargo.sh" --freestanding build "$spec" >"$WS/results" 2>&1; then
    bad "accepted $spec"
  fi
  grep -q 'unsupported Silica target' "$WS/results" || bad "did not reject $spec before compilation"
done

# Only the kernel is built for a machine without a system, and only as itself.
none=$(. "$tools/lib/common.sh"; kernel_target amd64)
for mode in "--freestanding build --target $none" "build --target $none"; do
  # shellcheck disable=SC2086
  if CARGO_TARGET_DIR="$WS/cargo" "$tools/silica-cargo.sh" $mode >"$WS/results" 2>&1; then
    bad "built a program for $none"
  fi
  grep -q 'unsupported Silica target' "$WS/results" || bad "did not refuse $none for a program"
done
if CARGO_TARGET_DIR="$WS/cargo" "$tools/silica-cargo.sh" --kernel build --target amd64-projectsilica-silica >"$WS/results" 2>&1; then
  bad 'built a kernel for a program'"'"'s target'
fi
grep -q "not the kernel's" "$WS/results" || bad 'did not refuse a program'"'"'s target for the kernel'

# Exercise host_hash with a small, isolated installation.
OUTBASE=$WS/target
source "$tools/lib/evidence.sh"
rustc() { test "$*" = '+silica-native --print sysroot'; echo "$WS/compiler"; }
triple=amd64-projectsilica-silica
files=(
  compiler/bin/{rustc,clippy-driver,cargo-clippy,rust-lld}
  compiler/lib/{libLLVM.so.23.1,librustc_driver-abc.so}
  compiler/lib/rustlib/$triple/lib/libstd.rlib
  compiler/freestanding/lib/rustlib/$triple/lib/libcore.rlib
  llvm/bin/{clang,ld.lld,llvm-objcopy}
  llvm/lib/{libLLVM.so.23.1,libclang-cpp.so.23.1}
  target/sysroot-$triple/{include/runtime.h,lib/libc.a}
)
for file in "${files[@]}"; do
  mkdir -p "$WS/${file%/*}"
  printf 'initial\n' >"$WS/$file"
done
before=$(host_hash silica-amd64)
test "$before" = "$(host_hash silica-amd64)" || bad 'unstable compiler hash'
for file in "${files[@]}"; do
  printf 'changed\n' >"$WS/$file"
  after=$(host_hash silica-amd64)
  test "$after" != "$before" || bad "reused evidence across changes to $file"
  before=$after
done

# C in a program is compiled for Silica by Silica's compiler, and what a build
# script compiles for itself is not. Another compiler starts over.
mkdir -p "$WS/bin" "$WS/system" "$WS/compiler/lib/rustlib/$triple/lib/self-contained" "$WS/target/llvm-silica/bin"
echo 'channel = "1.0.0"' >"$WS/system/rust-toolchain.toml"
printf '#!/bin/sh\necho %q\n' "$WS/compiler" >"$WS/bin/rustc"
printf '#!/bin/sh\nenv\n' >"$WS/bin/cargo"
printf 'one\n' >"$WS/target/llvm-silica/bin/clang-23"
chmod +x "$WS/bin/rustc" "$WS/bin/cargo"
build() { PATH=$WS/bin:$PATH CARGO_TARGET_DIR="$WS/built" "$tools/silica-cargo.sh" build --target "$triple" >"$WS/results" 2>&1; }
build || { cat "$WS/results"; bad 'a program did not build'; }
grep -qx "CC_amd64_projectsilica_silica=$WS/target/llvm-silica/bin/clang" "$WS/results" || bad "C is not Silica's Clang's"
grep -q "^CFLAGS_amd64_projectsilica_silica=.*--target=$triple .*--sysroot=$WS/target/sysroot-$triple " "$WS/results" ||
  bad "C is not compiled for Silica"
if grep -q '^CC=\|^CFLAGS=\|^HOST_CC=' "$WS/results"; then bad 'the C compiler of the host was replaced'; fi
touch "$WS/built/$triple/kept"
build && [ -e "$WS/built/$triple/kept" ] || bad 'the same compiler started over'
printf 'two\n' >"$WS/target/llvm-silica/bin/clang-23"
build && [ ! -e "$WS/built/$triple/kept" ] || bad 'objects of another C compiler were kept'
echo 'native targets: ok'
