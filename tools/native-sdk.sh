#!/usr/bin/env bash
set -euo pipefail

TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
source "$TOOLS/lib/common.sh"

arch=amd64 stop= skip=
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) arch=${2:-}; shift 2 || die "--arch takes amd64 or aarch64" ;;
    --stop-after) stop=${2:-}; shift 2 || die "--stop-after takes llvm" ;;
    --skip-llvm) skip=1; shift ;;
    -h|--help) echo "usage: $0 [--arch amd64|aarch64] [--stop-after llvm | --skip-llvm]"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
has_userspace "$arch" || die "no program runs on '$arch'"
case "$stop" in ""|llvm) ;; *) die "--stop-after takes llvm" ;; esac

target=$arch-projectsilica-silica
llvm=$(realpath -e "${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}") || die "no Clang here: run tools/toolchain.sh"
sysroot=$(realpath -e "$WS/target/sysroot-$target") || die "no C library for $target: run tools/toolchain.sh"
rust=$(realpath -e "$(rustc +silica-native --print sysroot)") || die "no Rust for Silica: run tools/toolchain.sh"
host=$(rustc -vV | sed -n 's/^host: //p')
cargo=$(realpath -e "$(rustup which --toolchain "$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$TOOLS/../rust-toolchain.toml")" cargo)") || die "no Cargo to build with"

head=$(git -C "$WS/rust" rev-parse HEAD)
built=$("$rust/bin/rustc" -vV | sed -n 's/^commit-hash: //p')
[ "$built" = "$head" ] || die "the installed compiler is of rust ${built:0:12}, the sources are at ${head:0:12}: run tools/toolchain.sh"

cxx_jobs=$(build_jobs 1024)
rust_jobs=$(build_jobs 2048)
export CARGO_BUILD_JOBS=$rust_jobs

mkdir -p "$WS/target/native-sdk"
exec 8>>"$WS/target/native-sdk/.$arch.lock"
flock 8
work=$WS/target/native-sdk-build/$arch
mkdir -p "$work"
export RUSTC_WRAPPER=

build_llvm() {
  local cmake_flags tblgen=() tool
  cmake_flags="-fPIC -ffile-prefix-map=$WS=/silica"
  if [ -x "$WS/target/llvm-build/bin/clang-tblgen" ]; then tblgen=(-DLLVM_NATIVE_TOOL_DIR="$WS/target/llvm-build/bin"); fi
  cmake -G Ninja -S "$WS/llvm-project/llvm" -B "$work/llvm" \
  -DCMAKE_TOOLCHAIN_FILE="$WS/llvm-project/silica/cmake/silica-$arch.cmake" \
  -DSILICA_LLVM_BIN="$llvm/bin" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$work/llvm-prefix" \
  -DCMAKE_C_FLAGS="$cmake_flags" -DCMAKE_CXX_FLAGS="$cmake_flags" -DCMAKE_ASM_FLAGS="$cmake_flags" \
  -DCMAKE_EXE_LINKER_FLAGS=-static-pie \
  -DLLVM_HOST_TRIPLE="$target" -DLLVM_DEFAULT_TARGET_TRIPLE="$target" "${tblgen[@]}" \
  -DLLVM_ENABLE_PROJECTS="clang;lld" -DLLVM_TARGETS_TO_BUILD="X86;AArch64;RISCV;WebAssembly" \
  -DLLVM_INCLUDE_{UTILS,TESTS,EXAMPLES,BENCHMARKS,DOCS}=OFF -DCLANG_INCLUDE_{TESTS,DOCS}=OFF \
  -DLLD_INCLUDE_TESTS=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF \
  -DLLVM_PARALLEL_LINK_JOBS=2 \
  -DLLVM_ENABLE_{ZLIB,ZSTD,LIBXML2,LIBEDIT,LIBPFM,CURL,HTTPLIB}=OFF >"$work/llvm.cmake.log" 2>&1 ||
  { tail -n 20 "$work/llvm.cmake.log"; die "cannot configure LLVM (log: $work/llvm.cmake.log)"; }
  ninja -C "$work/llvm" -j"$cxx_jobs" clang lld llvm-ar install-llvm-libraries install-llvm-headers
  mkdir -p "$work/llvm-prefix/bin"
  cp --reflink=auto "$llvm/bin/llvm-config" "$work/llvm-prefix/bin/"
  for tool in clang lld llvm-ar; do
    "$llvm/bin/llvm-strip" --strip-debug -o "$work/llvm-prefix/bin/$tool" "$(realpath -e "$work/llvm/bin/$tool")"
  done
}

if [ -n "$skip" ]; then
  [ -z "$stop" ] || die "--skip-llvm leaves nothing for --stop-after"
  [ -x "$work/llvm-prefix/bin/clang" ] || die "--skip-llvm: no LLVM in $work/llvm-prefix"
  echo "[native-sdk] 1/5 Clang, LLD and LLVM's libraries for $target are there"
else
  echo "[native-sdk] 1/5 Clang, LLD and LLVM's libraries for $target"
  build_llvm
fi
[ -z "$stop" ] || exit 0

echo "[native-sdk] 2/5 rustc for $target"
lock=$WS/rust/silica/Cargo.lock
"$TOOLS/patched-crates.sh" "$lock" "$work/crates"
{
  printf '[resolver]\nlockfile-path = "%s"\n' "$lock"
  cat "$work/crates/config.toml"
  printf 'libc.path = "%s"\n' "$WS/mlibc/crates/libc"
} >"$work/cargo.toml.new"
cmp -s "$work/cargo.toml.new" "$work/cargo.toml" || cp "$work/cargo.toml.new" "$work/cargo.toml"
cat >"$work/bootstrap.toml" <<EOF
change-id = "ignore"

[build]
build-dir = "$work/rust"
build = "$host"
host = ["$target"]
target = ["$target"]
rustc = "$rust/bin/rustc"
cargo = "$cargo"
local-rebuild = true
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

[rust]
channel = "stable"
omit-git-hash = false
download-rustc = false
lld = false
llvm-tools = false
optimize = true
debug = false
debuginfo-level = 0
remap-debuginfo = true
incremental = true
backtrace = false
rpath = false
deny-warnings = false

[target.$host]
llvm-config = "$llvm/bin/llvm-config"
llvm-has-rust-patches = true

[target.$target]
cc = "$llvm/bin/clang"
cxx = "$llvm/bin/clang++"
ar = "$llvm/bin/llvm-ar"
ranlib = "$llvm/bin/llvm-ranlib"
linker = "$llvm/bin/ld.lld"
llvm-config = "$work/llvm-prefix/bin/llvm-config"
llvm-has-rust-patches = true
crt-static = true
rustflags = ["-Lnative=$sysroot/lib"]
rustc-cargo-config = "$work/cargo.toml"
EOF
libc=$(sha256sum "$sysroot/lib/libc.a")
if [ "$libc" != "$(cat "$work/linked-with" 2>/dev/null)" ]; then
  find "$work/rust" -type d -path "*/$target/release/build/rustc-main" -prune -exec rm -rf {} + 2>/dev/null || :
fi
(
  cd "$WS/rust"
  export LD_LIBRARY_PATH="$llvm/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  "$TOOLS/lib/rust_build.sh" "$WS/rust" "$work/rust" "$work/bootstrap.toml" build -j "$rust_jobs" --stage 1 --host "$target" --target "$target" compiler/rustc
)
echo "$libc" >"$work/linked-with"

echo "[native-sdk] 3/5 Cargo for $target"
CARGO_TARGET_DIR=$work/cargo "$WS/rust/src/tools/cargo/silica/build.sh" "$arch"

echo "[native-sdk] 4/5 the Workbench and silica-sdk for $target"
program() {
  local paths="$work/programs=/silica/cache/programs" repo dir
  for repo in kernel idl system os; do
    dir=$(checkout_of "$repo")
    paths+=$'\n'"$dir=/silica/$repo"$'\n'"$(realpath "$dir")=/silica/$repo"
  done
  (cd "$1" && CARGO_TARGET_DIR=$work/programs RUSTC_WRAPPER=$TOOLS/lib/rustc.sh SILICA_PATHS=$paths \
    "$TOOLS/silica-cargo.sh" build --release --locked --offline --target "$target" --bin "$2")
}
program "$(checkout_of system)/hosted/programs/workbench" workbench
program "$(checkout_of os)/host-tools" silica-sdk

echo "[native-sdk] 5/5 putting them together"
sdk=$(mktemp -d "$WS/target/native-sdk/.new.XXXXXX")
trap 'rm -rf "${sdk:?}"' EXIT
chmod 755 "$sdk"
lib=$sdk/lib/rustlib/$target
mkdir -p "$sdk/bin" "$lib/bin" "$lib/lib/self-contained" "$sdk/lib/clang" "$sdk/sysroot"
strip() { "$llvm/bin/llvm-strip" --strip-debug -o "$2" "$1"; }
strip "$work/rust/$target/stage1/bin/rustc" "$sdk/bin/rustc"
strip "$work/cargo/$target/release/cargo" "$sdk/bin/cargo"
cp --reflink=auto "$work/llvm-prefix/bin/clang" "$sdk/bin/clang"
cp --reflink=auto "$work/llvm-prefix/bin/lld" "$sdk/bin/ld.lld"
cp --reflink=auto "$work/llvm-prefix/bin/llvm-ar" "$sdk/bin/llvm-ar"
for program in workbench silica-sdk; do strip "$work/programs/$target/release/$program" "$sdk/bin/$program"; done
cp "$(checkout_of system)/hosted/programs/workbench/silica-app.toml" "$sdk/"
cp --reflink=auto "$sdk/bin/clang" "$sdk/bin/clang++"
cp --reflink=auto "$sdk/bin/ld.lld" "$lib/bin/rust-lld"
find "$rust/lib/rustlib/$target/lib" -maxdepth 1 -type f -exec cp --reflink=auto -t "$lib/lib" {} +
case "$arch" in
  amd64) bare=x86_64-unknown-none ;;
  aarch64) bare=aarch64-unknown-none-softfloat ;;
esac
mkdir -p "$sdk/lib/rustlib/$bare/lib"
find "$rust/lib/rustlib/$bare/lib" -maxdepth 1 -type f -exec cp --reflink=auto -t "$sdk/lib/rustlib/$bare/lib" {} +
cp -L --reflink=auto "$sysroot"/lib/{crt1.o,rcrt1.o,Scrt1.o,crti.o,crtn.o,libc.a,libunwind.a,libc++abi.a,libc++.a} "$lib/lib/self-contained/"
version=$("$llvm/bin/clang" -dumpversion); version=${version%%.*}
mkdir -p "$sdk/lib/clang/$version/lib"
cp -r --reflink=auto "$llvm/lib/clang/$version/include" "$sdk/lib/clang/$version/"
cp -r --reflink=auto "$llvm/lib/clang/$version/lib/$target" "$sdk/lib/clang/$version/lib/"
cp -rL --reflink=auto "$sysroot" "$sdk/sysroot/$target"
mkdir -p "$sdk/freestanding/lib/rustlib"
cp -r --reflink=auto "$rust/freestanding/lib/rustlib/$target" "$sdk/freestanding/lib/rustlib/"
for repo in kernel idl system; do
  mkdir -p "$sdk/src/$repo"
  git -C "$(checkout_of "$repo")" ls-files -z --cached --others --exclude-standard -- . ':!:**/fuzz/corpus/**' |
    tar -C "$(checkout_of "$repo")" --null -T - -cf - | tar -C "$sdk/src/$repo" -xf -
done
if named=$(grep -rlaF -e "$WS/" -e "$HOME/" "$sdk"); then die "the SDK names the directories it was built in: ${named//$'\n'/ }"; fi
if [ -d "$WS/target/native-sdk/$arch" ]; then mv -T --exchange "$sdk" "$WS/target/native-sdk/$arch"
else mv -T "$sdk" "$WS/target/native-sdk/$arch"; fi
echo "[native-sdk] $WS/target/native-sdk/$arch: $(du -shL "$WS/target/native-sdk/$arch" | cut -f1)"
