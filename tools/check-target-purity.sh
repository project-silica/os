#!/usr/bin/env bash
# Mechanical target-purity CI gate for Silica userland builds (Phase 1).
#
# Fails closed on any foreign target masquerade, POSIX/Linux macro lie,
# Hermit shim, dummy archive stub, hardcoded host path, or build-time
# network fetch in Silica userland build scripts and target specs.
set -euo pipefail

TOOLS=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$TOOLS/lib/common.sh"

FAIL=0
fail() {
  echo "ERROR: target-purity: $*" >&2
  FAIL=1
}

scan_forbidden() {
  local label=$1 pattern=$2; shift 2
  local -a paths=()
  local p
  for p in "$@"; do
    [ -e "$p" ] && paths+=("$p")
  done
  [ "${#paths[@]}" -gt 0 ] || return 0
  local hits status=0
  hits=$(grep -rnE --exclude='check-target-purity.sh' -e "$pattern" -- "${paths[@]}") || status=$?
  # 1: nothing found. More: it did not look, which is not a pass.
  [ "$status" -le 1 ] || fail "$label: the search failed"
  if [ -n "$hits" ]; then
    fail "$label:"
    echo "$hits" >&2
  fi
}

K=$(checkout_of kernel)
S=$(checkout_of system)
O=$(checkout_of os)

USERLAND_TOOLS=(
  "$O/tools/lib/build.sh"
  "$O/tools/sdk.sh"
  "$O/tools/toolchain.sh"
  "$WS/mlibc/tools"
  "$WS/mlibc/sysdeps/silica"
  "$WS/llvm-project/silica"
  "$WS/rust/compiler/rustc_target/src/spec/base/silica.rs"
  "$WS/rust/compiler/rustc_target/src/spec/targets/x86_64_unknown_silica.rs"
  "$WS/rust/compiler/rustc_target/src/spec/targets/aarch64_unknown_silica.rs"
  "$WS/media/.cargo"
  "$WS/media/cmake"
  "$WS/media/crates"
  "$WS/media/patches"
  "$WS/gpu/.cargo"
  "$WS/gpu/crates"
  "$WS/gpu/include"
  "$WS/gpu/patches"
  "$WS/gpu/src"
  "$WS/gpu/tests"
  "$WS/gpu/tools"
  "$WS/servo/.cargo"
  "$WS/servo/cmake"
  "$WS/servo/tools"
  "$WS/servo/patches"
  "$WS/servo/ports/servoshell/silica"
  "$WS/servo/components/media/backends/silica"
  "$WS/servo/third_party/surfman/src/silica"
  "$WS/servo/third_party/ipc-channel/src/platform/silica"
)

# 1. No Hermit target masquerade anywhere in Silica targets or userland tooling.
scan_forbidden 'hermit target masquerade ("os": "hermit" / silica-hosted)' \
  '"os"[[:space:]]*:[[:space:]]*"hermit"|silica-hosted\.json' \
  "$K/targets" "${USERLAND_TOOLS[@]}"

# 2. No bare-metal *-unknown-none-elf or generic-gnu masquerades in userland C/C++/Rust tooling.
scan_forbidden 'bare-metal/generic target masquerade (unknown-none-elf / generic-gnu)' \
  'unknown-none-elf|generic-gnu' \
  "${USERLAND_TOOLS[@]}"

# 3. No CMake Generic/Linux platform masquerade in Silica cross builds.
scan_forbidden 'CMake Generic/Linux masquerade' \
  'CMAKE_SYSTEM_NAME=(Generic|Linux)|set\(CMAKE_SYSTEM_NAME[[:space:]]+(Generic|Linux)\)' \
  "${USERLAND_TOOLS[@]}"

# 4. No macro that says it is another system, or asks for another's extensions.
scan_forbidden 'another system'"'"'s macro (-D__linux__ / -D_*_SOURCE)' \
  '-D__linux__|-D__unix__|-D_(GNU|DEFAULT|BSD|XOPEN|POSIX_C)_SOURCE' \
  "${USERLAND_TOOLS[@]}"

# 4a2. No #define _GNU_SOURCE in Silica's own toolchain or C library sysdeps/builders.
scan_forbidden 'another system'"'"'s macro (#define _GNU_SOURCE)' \
  '#define[[:space:]]+_GNU_SOURCE' \
  "$O/tools/toolchain.sh" "$WS/mlibc/tools" "$WS/mlibc/sysdeps/silica" "$WS/llvm-project/silica"

# 4b. No baremetal compiler-rt workaround in Silica toolchain builds.
scan_forbidden 'baremetal compiler-rt workaround (COMPILER_RT_BAREMETAL_BUILD)' \
  'COMPILER_RT_BAREMETAL_BUILD' \
  "$O/tools/toolchain.sh" "$WS/llvm-project/silica"

# 4c. No ambient Linux/Unix device or config paths in Silica sysdeps or toolchain files.
scan_forbidden 'ambient Linux/Unix path in Silica sysdeps/toolchain' \
  '/etc/(hosts|resolv\.conf|passwd|group|protocols|services|localtime)|/dev/(urandom|ptmx|shm|tty|null)|/proc/self' \
  "$WS/mlibc/sysdeps/silica" "$WS/llvm-project/silica"

# 4a. Silica's C library has Silica's ABI: its headers are its own files.
borrowed=$(find "$WS/mlibc/sysdeps/silica/include" -type l -printf '%P -> %l\n' 2>/dev/null || true)
if [ -n "$borrowed" ]; then
  fail "the C library's headers are another system's:"
  echo "$borrowed" >&2
fi

# 5. No build-time network fetches in offline sysroot/toolchain builders.
scan_forbidden 'build-time network fetch (git clone / curl / wget)' \
  '\bgit[[:space:]]+clone\b|\bcurl\b|\bwget\b' \
  "$WS/mlibc/tools" "$O/tools/toolchain.sh" "$WS/gpu/tools" "$WS/servo/tools"

# 6. No hardcoded developer home paths in checked-in build drivers or target specs.
scan_forbidden 'hardcoded /home/ path' \
  '/home/[A-Za-z0-9._-]+/' \
  "$O/tools" "$WS/mlibc/tools" "$WS/llvm-project/silica" \
  "$WS/rust/compiler/rustc_target/src/spec/base/silica.rs" \
  "$WS/rust/compiler/rustc_target/src/spec/targets/x86_64_unknown_silica.rs" \
  "$WS/rust/compiler/rustc_target/src/spec/targets/aarch64_unknown_silica.rs" \
  "$WS/media/.cargo" "$WS/media/cmake" "$WS/media/crates" "$WS/media/patches" \
  "$WS/gpu/.cargo" "$WS/gpu/crates" "$WS/gpu/include" "$WS/gpu/patches" "$WS/gpu/src" "$WS/gpu/tests" "$WS/gpu/tools" \
  "$WS/servo/.cargo" "$WS/servo/cmake" "$WS/servo/tools" "$WS/servo/patches" \
  "$WS/servo/ports/servoshell/silica" "$WS/servo/components/media/backends/silica" \
  "$WS/servo/third_party/surfman/src/silica" "$WS/servo/third_party/ipc-channel/src/platform/silica"

# 7. Verify built sysroots contain zero dummy stub archives.
for arch in x86_64 aarch64; do
  libdir="$WS/target/sysroot-$arch-unknown-silica/lib"
  [ -d "$libdir" ] || continue
  for stub in libm.a libpthread.a librt.a libdl.a libutil.a libresolv.a libssp.a libssp_nonshared.a libstdc++.a crt0.o; do
    if [ -e "$libdir/$stub" ]; then
      fail "forbidden dummy stub archive present in $libdir/$stub"
    fi
  done
done

# 8. Verify no legacy *-silica-hosted.json target files remain.
for legacy in "$K/targets/x86_64-silica-hosted.json" "$K/targets/aarch64-silica-hosted.json"; do
  if [ -e "$legacy" ]; then
    fail "legacy hermit target spec still exists: $legacy"
  fi
done

if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
echo "target-purity: ok"
