#!/usr/bin/env bash
# Canonical single offline entrypoint to build and install the native Silica
# C/C++/Rust toolchain from sibling repositories:
#   1. project-silica/llvm-project -> target/llvm-silica (Triple::Silica)
#   2. compiler-rt builtins -> amd64-projectsilica-silica & aarch64-projectsilica-silica
#   3. project-silica/rust -> stage1 rustc + host and target libraries
#   4. project-silica/mlibc -> CRT, C and C++ runtimes using stage1
#
# Usage: ./tools/toolchain.sh [--arch amd64|aarch64|all] [--skip-llvm] [--skip-rust]
#        ./tools/toolchain.sh --stop-after llvm-core|llvm   the first stages of a
#                                   build that several machines share
#        ./tools/toolchain.sh --prebuilt   download the published one instead
set -euo pipefail

TOOLS=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$TOOLS/lib/common.sh"

ARCH=all
SKIP_LLVM=0
SKIP_RUST=0
STOP=

while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH=$2; shift 2 ;;
    --skip-llvm) SKIP_LLVM=1; shift ;;
    --skip-rust) SKIP_RUST=1; shift ;;
    --stop-after)
      STOP=${2:-}
      case "$STOP" in llvm-core|llvm) shift 2 ;; *) die "--stop-after takes llvm-core or llvm" ;; esac ;;
    --prebuilt) [ $# = 1 ] || die "--prebuilt takes nothing else"; . "$TOOLS/lib/prebuilt.sh"; exit 0 ;;
    -h|--help)
      echo "usage: $0 [--arch amd64|aarch64|all] [--skip-llvm] [--skip-rust] [--stop-after llvm-core|llvm] | --prebuilt"
      exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -z "$STOP" ] || [ "$SKIP_LLVM" = 0 ] || die "--stop-after stops the build --skip-llvm leaves out"

case "$ARCH" in
  amd64) ARCHES=(amd64) ;;
  aarch64) ARCHES=(aarch64) ;;
  all) ARCHES=(amd64 aarch64) ;;
  *) die "unsupported --arch '$ARCH' (expected amd64, aarch64, or all)" ;;
esac

LLVM_SRC="$WS/llvm-project"
MLIBC_SRC="$WS/mlibc"
RUST_SRC="$WS/rust"
LLVM_BUILD="$WS/target/llvm-build"
LLVM_PREFIX="${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}"
export SILICA_LLVM_BIN="$LLVM_PREFIX/bin"
RUST_BUILD="${SILICA_RUST_BUILD:-$WS/target/rust-build}"
HOST=$(rustc -vV | sed -n "s/^host: //p")
[ -n "$HOST" ] || die "cannot determine bootstrap host"
STAGE1="$RUST_BUILD/$HOST/stage1"
export SILICA_RUSTC="$STAGE1/bin/rustc"
JOBS=$(nproc 2>/dev/null || echo 8)

# Bootstrap and sysroot construction share their build trees. Readers use
# installed generations and never have to wait for the builder.
mkdir -p "$WS/target"
exec 8>>"$WS/target/toolchain.lock"
flock 8

# A published toolchain is never built into.
for d in "$LLVM_PREFIX" "$WS"/target/sysroot-*-projectsilica-silica; do
  if [ -L "$d" ]; then unlink "$d"; fi
done

[ -d "$LLVM_SRC/llvm" ] || die "missing $LLVM_SRC (clone project-silica/llvm-project)"
[ -d "$MLIBC_SRC/tools/build-sysroot" ] || die "missing $MLIBC_SRC (clone project-silica/mlibc)"
[ -d "$RUST_SRC/compiler" ] || die "missing $RUST_SRC (clone project-silica/rust)"

if [ "$SKIP_LLVM" = 0 ]; then
  echo "[toolchain] 1/4 building project-silica/llvm-project -> $LLVM_PREFIX"
  # Left to itself, LLVM links whatever optional libraries this machine has,
  # and then runs only where the same versions of them are. zlib and zstd are
  # required; the others stay out.
  cmake -G Ninja \
    -S "$LLVM_SRC/llvm" \
    -B "$LLVM_BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$LLVM_PREFIX" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="X86;AArch64;RISCV;WebAssembly" \
    -DLLVM_BUILD_LLVM_DYLIB=ON \
    -DLLVM_LINK_LLVM_DYLIB=ON \
    -DLLVM_ENABLE_ZLIB=FORCE_ON \
    -DLLVM_ENABLE_ZSTD=FORCE_ON \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF \
    -DLLVM_ENABLE_LIBPFM=OFF \
    -DLLVM_ENABLE_Z3_SOLVER=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_TESTS=ON \
    -DCLANG_INCLUDE_TESTS=ON \
    -DLLD_INCLUDE_TESTS=ON
  if [ "$STOP" = llvm-core ]; then exec ninja -C "$LLVM_BUILD" -j"$JOBS" LLVM; fi
  ninja -C "$LLVM_BUILD" -j"$JOBS" \
    install-clang install-clang-cpp install-clang-resource-headers install-lld \
    install-libclang install-libclang-headers \
    install-LLVM install-llvm-headers install-llvm-config \
    install-llvm-ar install-llvm-ranlib install-llvm-nm install-llvm-objcopy \
    install-llvm-objdump install-llvm-readelf install-llvm-readobj \
    install-llvm-strip install-llvm-symbolizer install-llvm-cov \
    install-llvm-profdata install-llvm-size install-llvm-as install-llvm-dis \
    install-llvm-link install-llc install-opt
  [ "$STOP" != llvm ] || exit 0
fi

CLANG_VER=$("$LLVM_PREFIX/bin/clang" -dumpversion | cut -d. -f1)
CLANG_RES="$LLVM_PREFIX/lib/clang/$CLANG_VER"

build_sysroot() {
  (
    cd "$MLIBC_SRC"
    CARGO_TARGET_DIR="$WS/target/mlibc-tools" \
      cargo run --release --offline --manifest-path tools/build-sysroot/Cargo.toml -- "$@"
  )
}

echo "[toolchain] 2/4 building native compiler-rt builtins"
for a in "${ARCHES[@]}"; do
  triple="$a-projectsilica-silica"
  build_sysroot --arch "$a" --headers-only
  case "$a" in
    amd64) march="-march=x86-64-v3" ;;
    aarch64) march="-march=armv8-a" ;;
  esac
  rt_build="$WS/target/compiler-rt-$triple"
  cmake --fresh -G Ninja \
    -S "$LLVM_SRC/compiler-rt/lib/builtins" \
    -B "$rt_build" \
    -DCMAKE_MODULE_PATH="$LLVM_SRC/silica/cmake" \
    -DCMAKE_SYSTEM_NAME=Silica \
    -DCMAKE_SYSTEM_PROCESSOR="$a" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_C_COMPILER="$LLVM_PREFIX/bin/clang" \
    -DCMAKE_CXX_COMPILER="$LLVM_PREFIX/bin/clang++" \
    -DCMAKE_ASM_COMPILER="$LLVM_PREFIX/bin/clang" \
    -DCMAKE_C_COMPILER_TARGET="$triple" \
    -DCMAKE_CXX_COMPILER_TARGET="$triple" \
    -DCMAKE_ASM_COMPILER_TARGET="$triple" \
    -DCMAKE_AR="$LLVM_PREFIX/bin/llvm-ar" \
    -DCMAKE_RANLIB="$LLVM_PREFIX/bin/llvm-ranlib" \
    -DCMAKE_NM="$LLVM_PREFIX/bin/llvm-nm" \
    -DCMAKE_SYSROOT="$WS/target/sysroot-$triple" \
    -DCMAKE_C_FLAGS="$march -O2 -fPIC -ffile-prefix-map=$WS=/silica" \
    -DCMAKE_ASM_FLAGS="$march -O2 -fPIC -ffile-prefix-map=$WS=/silica" \
    -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
    -DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=ON \
    -DCMAKE_INSTALL_PREFIX="$CLANG_RES"
  ninja -C "$rt_build" -j"$JOBS" install
done


if [ "$SKIP_RUST" = 0 ]; then
  echo "[toolchain] 3/4 building stage-1 rustc + std for Silica"
  RUST_CFG="$WS/target/rust-bootstrap.toml"
  TARGET_LIST="$HOST"
  for a in "${ARCHES[@]}"; do
    TARGET_LIST="$TARGET_LIST,$a-projectsilica-silica,$(kernel_target "$a")"
  done
  if [ "$ARCH" = all ]; then TARGET_LIST="$TARGET_LIST,$(kernel_target riscv64)"; fi
  cat >"$RUST_CFG" <<EOF
change-id = "ignore"

[build]
build-dir = "$RUST_BUILD"
host = ["$HOST"]
target = ["$HOST", "amd64-projectsilica-silica", "aarch64-projectsilica-silica"]
submodules = false
docs = false
compiler-docs = false
extended = false
sanitizers = false
profiler = false
locked-deps = true
optimized-compiler-builtins = false

[llvm]
download-ci-llvm = false
link-shared = true

[rust]
channel = "stable"
omit-git-hash = false
download-rustc = false
lld = false
optimize = true
debug = false
debuginfo-level = 0
# Its libraries name no directory of the machine that built them: the same
# sources give the same bytes wherever they are.
remap-debuginfo = true
incremental = true
backtrace = false
rpath = true

[target.amd64-projectsilica-silica]
cc = "$LLVM_PREFIX/bin/clang"
cxx = "$LLVM_PREFIX/bin/clang++"
ar = "$LLVM_PREFIX/bin/llvm-ar"
ranlib = "$LLVM_PREFIX/bin/llvm-ranlib"

[target.aarch64-projectsilica-silica]
cc = "$LLVM_PREFIX/bin/clang"
cxx = "$LLVM_PREFIX/bin/clang++"
ar = "$LLVM_PREFIX/bin/llvm-ar"
ranlib = "$LLVM_PREFIX/bin/llvm-ranlib"

$(for a in amd64 aarch64 riscv64; do
  # The kernel's core. Its memory routines are Rust; the bootstrap asks for a
  # C compiler of every target all the same.
  printf '[target.%s]\ncc = "%s"\nar = "%s"\nranlib = "%s"\n\n' "$(kernel_target "$a")" \
    "$LLVM_PREFIX/bin/clang" "$LLVM_PREFIX/bin/llvm-ar" "$LLVM_PREFIX/bin/llvm-ranlib"
done)
[target.$HOST]
llvm-config = "$LLVM_PREFIX/bin/llvm-config"
llvm-has-rust-patches = true
EOF

  (
    cd "$RUST_SRC"
    # Bootstrap runs the new compiler before its sysroot is complete.
    # Limit library discovery to that build, keeping absolute host paths
    # out of the installed compiler's dynamic search path.
    export LD_LIBRARY_PATH="$LLVM_PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    # Bootstrap recreates stage1 on each invocation. Preserve the core-only
    # target while building the other targets with their full libraries.
    if [ "$ARCH" = all ]; then
      rv=riscv64-projectsilica-silica
      ./x.py --config "$RUST_CFG" build --stage 1 library/core library/compiler-builtins/compiler-builtins --target "$rv"
      saved=$(mktemp -d "$RUST_BUILD/rv64.XXXXXX")
      trap 'rm -rf "${saved:?}"' EXIT
      mv "$STAGE1/lib/rustlib/$rv" "$saved/"
    fi
    ./x.py --config "$RUST_CFG" build --stage 1 compiler library/std library/proc_macro library/test src/tools/clippy --target "$TARGET_LIST"
    if [ "$ARCH" = all ]; then
      mv "$saved/$rv" "$STAGE1/lib/rustlib/"
    fi
  )

  mkdir -p "$STAGE1/lib/rustlib/$HOST/bin"
  ln -sf "$LLVM_PREFIX/bin/lld" "$STAGE1/lib/rustlib/$HOST/bin/rust-lld"
  cp -L --reflink=auto "$LLVM_PREFIX"/lib/libLLVM.so.* "$STAGE1/lib/"
  "$STAGE1/bin/rustc" -vV
  "$STAGE1/bin/clippy-driver" --version

  # Cargo tells compilers apart by what `rustc -vV` prints, which a change not
  # yet committed leaves as it was. What another compiler built is no use to
  # this one, so it goes when the compiler itself is another.
  built_by=$RUST_BUILD/built-by
  this=$(cat "$STAGE1"/lib/librustc_driver-*.so | sha256sum)
  if [ "$this" != "$(cat "$built_by" 2>/dev/null)" ]; then
    rm -rf "$RUST_BUILD"/freestanding-{static,pic} "$WS"/target/mlibc-build-*/rust-target
    echo "$this" >"$built_by"
  fi

  # The SDK's no_std binaries provide their own entry and heap. Keep their
  # aborting core, alloc and memory intrinsics separate from hosted std.
  for a in "${ARCHES[@]}"; do
    for model in static pic; do
      "$TOOLS/lib/freestanding.sh" "$STAGE1" "$a-projectsilica-silica" "$RUST_BUILD/freestanding" "$model"
    done
  done
fi

echo "[toolchain] 4/4 building native offline mlibc + libunwind + libc++abi + libc++ sysroots"
for a in "${ARCHES[@]}"; do
  build_sysroot --arch "$a" --with-cxx --check-abi "$RUST_SRC/library/std/src/sys/pal/silica/abi.rs"
done

# The C library Rust programs link is the toolchain's own copy of the
# sysroot's: it is replaced whenever the sysroot is built, with --skip-rust
# too, or they would go on linking the one from before.
if [ -d "$STAGE1/lib/rustlib" ]; then
  for a in "${ARCHES[@]}"; do
    sc="$STAGE1/lib/rustlib/$a-projectsilica-silica/lib/self-contained"
    [ -d "$STAGE1/lib/rustlib/$a-projectsilica-silica" ] || continue
    mkdir -p "$sc"
    rm -rf "${sc:?}"/*
    cp -a "$WS/target/sysroot-$a-projectsilica-silica/lib/"{crt1.o,rcrt1.o,Scrt1.o,crti.o,crtn.o,ld-silica.so,libc.a,libc.so,libunwind.a,libunwind.so*,libc++abi.a,libc++abi.so*,libc++.a,libc++.so*} "$sc/"
  done
fi

"$TOOLS/check-target-purity.sh"
# The self-contained runtime can change on --skip-rust as well. Refresh
# this workshop's existing installation, leaving other registrations alone.
installed=$WS/target/native-rust
if [ "$SKIP_RUST" = 0 ] ||
   [ "$(rustup which --toolchain silica-native rustc 2>/dev/null || :)" -ef "$installed/current/bin/rustc" ]; then
  if [ "$ARCH" = all ]; then
    (cd "$WS/toolchain" && cargo run --locked --offline -- \
      "$LLVM_PREFIX/bin/clang" "$LLVM_SRC" "$STAGE1/bin/rustc" "$RUST_SRC" --link)
  fi
  "$TOOLS/lib/publish-rust.sh" "$STAGE1" "$LLVM_PREFIX" "$installed" "$HOST" "${ARCHES[@]}"
fi
echo "[toolchain] SUCCESS: native Silica C/C++/Rust toolchain ready"
