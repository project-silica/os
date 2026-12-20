# Build helpers shared by test.sh, size.sh and qemu.sh. Sourced after common.sh.
#
# build_kernel <arch> <log>   kernel ELF for targets/<arch>-silica.json
# build_loader <log> [arch]   the UEFI loader (BOOTX64.EFI, BOOTAA64.EFI)
# build_root <arch> <log>     the root task (root.elf), packed into the ramdisk as "root"
# build_image <arch> <log> [cmdline]
#                             GPT disk image with the loader and kernel; a
#                             cmdline (kernel command line, one line) is stored
#                             as SILICA/CMDLINE.TXT and the image is disk-cmdline.img
# Each prints the artifact path on success. Artifacts live in the kernel
# checkout's private cache, never in a source tree.
#
# Two builds of everything. A test image is built with the `harness` feature
# of every package that defines one: what a test drives the system with (the
# kernel's and loader's `exit=` and `panic=` words, fault injection, check
# programs run at boot) exists only there. An image a machine runs
# (IMAGE_PROFILE=server: build_server_image) is built without it, in a target
# directory and an artifact directory of its own, so no hook is in any file
# of it and neither build rebuilds the other's. A package gains a hook by
# defining a feature named exactly `harness`; nothing here names packages.

BUILD_STD=(-Zbuild-std=core,compiler_builtins -Zbuild-std-features=compiler-builtins-mem)
# Programs have a heap (silica_rt::heap), so they also get Rust's alloc.
BUILD_STD_USER=(-Zbuild-std=core,alloc,compiler_builtins -Zbuild-std-features=compiler-builtins-mem)

# strip_debug <in> <out> <log>: the copy that goes into the image. The file
# with debug information stays beside it for symbolize.sh.
# The objcopy of the kernel's pinned toolchain (llvm-tools) reads every
# target; a distribution's binutils objcopy often reads only the host's.
# The objcopy is found once per shell (two rustc runs: found per file, they
# were most of a warm system build's 4 s, 2026-11-24).
STRIP_TOOL="" STRIP_LIB=""
strip_debug() {
  local t sysroot host
  if [ -z "$STRIP_TOOL" ]; then
    sysroot=$(cd "$(checkout_of kernel)" && rustc --print sysroot 2>/dev/null)
    host=$(cd "$(checkout_of kernel)" && rustc -vV 2>/dev/null | sed -n 's/^host: //p')
    for t in "$sysroot/lib/rustlib/$host/bin/rust-objcopy" llvm-objcopy; do
      command -v "$t" >/dev/null 2>&1 && { STRIP_TOOL=$t STRIP_LIB=$sysroot/lib; break; }
    done
    [ -n "$STRIP_TOOL" ] || { echo "error: no objcopy that reads every target: install the toolchain's llvm-tools component (rustup component add llvm-tools) or llvm-objcopy" >>"$3"; return 1; }
  fi
  # The toolchain's tools find its libLLVM only through the library path.
  # Written beside and moved into place: another tool reading the old file
  # meanwhile reads all of it.
  LD_LIBRARY_PATH="$STRIP_LIB${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$STRIP_TOOL" --strip-debug "$1" "$2.new.$BASHPID" >>"$3" 2>&1 && mv "$2.new.$BASHPID" "$2"
}

production() { [ "${IMAGE_PROFILE:-}" = server ] || [ "${IMAGE_PROFILE:-}" = desktop ]; }
art_dir() { local d; d=$(cache_of kernel)/artifacts/$1; production && d+=/production; mkdir -p "$d"; echo "$d"; }
# target_of <repo>: the Cargo target directory of this profile's build.
target_of() { local d; d=$(cache_of "$1")/target; production && d+=-production; echo "$d"; }
# harness_features <repo> [<package>...]: the Cargo arguments that turn the
# `harness` feature on in every package of <repo>'s workspace that defines
# one (of the packages named, when any are): one word, or nothing for a
# production build or when no package has it.
harness_features() {
  local repo=$1 meta; shift
  production && return 0
  meta=$(cd "$(checkout_of "$repo")" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) || return 1
  jq -r --args '[.packages[] | select(.features.harness) | .name | select(($ARGS.positional | length) == 0 or (. as $n | $ARGS.positional | index($n)))]
    | if length > 0 then "--features=" + (map(. + "/harness") | join(",")) else empty end' "$@" <<<"$meta"
}
# cargo_piece <repo> <log> <package or ""> <cargo arguments>: cargo_run for a
# piece of an image, in this profile's target directory and with this
# profile's features (of <package>, or of the whole workspace).
cargo_piece() {
  local repo=$1 log=$2 pkg=$3 feat; shift 3
  feat=$(harness_features "$repo" ${pkg:+"$pkg"}) || { echo "cargo metadata failed in $(checkout_of "$repo")" >"$log"; return 1; }
  local -a CARGO_ENV=("${CARGO_ENV[@]+"${CARGO_ENV[@]}"}" "CARGO_TARGET_DIR=$(target_of "$repo")")
  cargo_run "$repo" "$log" "$@" ${feat:+"$feat"}
}
# put <from> <to>: copy an artifact into place whole (see strip_debug).
put() { cp "$1" "$2.new.$BASHPID" && mv "$2.new.$BASHPID" "$2"; }

build_kernel() {
  local arch=$1 log=$2 dir vend out
  dir=$(checkout_of kernel); vend=$(merged_vendor kernel) || return 1; out=$(art_dir "$arch")
  [ -f "$dir/targets/$arch-silica.json" ] || { echo "no target spec targets/$arch-silica.json" >"$log"; return 1; }
  cargo_piece kernel "$log" kernel build --release -p kernel --target "$dir/targets/$arch-silica.json" \
    -Zjson-target-spec "${BUILD_STD[@]}" --config "source.vendored-sources.directory=\"$vend\"" || return 1
  # A kernel cargo did not rebuild is already in place, stripped. (The copy
  # with debug information goes last: when it matches, so does the other.)
  local built=$(target_of kernel)/$arch-silica/release/kernel
  if ! { [ -f "$out/kernel.stripped" ] && cmp -s "$built" "$out/kernel.elf"; }; then
    strip_debug "$built" "$out/kernel.stripped" "$log" || return 1
    put "$built" "$out/kernel.elf" || return 1
  fi
  echo "$out/kernel.elf"
}

build_root() { # the root task the kernel starts: the in-OS test program until the system repository exists
  local arch=$1 log=$2 dir vend out
  dir=$(checkout_of kernel); vend=$(merged_vendor kernel) || return 1; out=$(art_dir "$arch")
  [ -f "$dir/targets/$arch-silica-user.json" ] || { echo "no target spec targets/$arch-silica-user.json" >"$log"; return 1; }
  cargo_piece kernel "$log" roottest build --release -p roottest --target "$dir/targets/$arch-silica-user.json" \
    -Zjson-target-spec "${BUILD_STD[@]}" --config "source.vendored-sources.directory=\"$vend\"" || return 1
  put "$(target_of kernel)/$arch-silica-user/release/roottest" "$out/root.debug.elf" || return 1
  strip_debug "$out/root.debug.elf" "$out/root.elf" "$log" || return 1
  echo "$out/root.elf"
}

# build_wasi_programs <log> <out>: the WebAssembly test programs of the
# WASI host (system/wasi/programs/*.c, each built by clang for wasm32 with
# nothing but wasi.h, linked by rust-lld): $out/wasi-<name>.wasm, the boot
# archive's file wasi-<name>. The same bytes for every architecture; none
# is in a server image.
build_wasi_programs() {
  local log=$1 out=$2 s sysroot host bin cc=${SILICA_CC:-clang} t c n packer=""
  s=$(checkout_of system)
  [ -d "$s/wasi/programs" ] || return 0
  sysroot=$(cd "$s" && rustc --print sysroot) && host=$(cd "$s" && rustc -vV | sed -n 's/^host: //p') || return 1
  bin=$sysroot/lib/rustlib/$host/bin
  command -v "$cc" >/dev/null || { echo "error: no C compiler ($cc): install clang, or name one in SILICA_CC" >>"$log"; return 1; }
  t=$out/.wasi.$BASHPID; mkdir -p "$t" || return 1
  for c in "$s"/wasi/programs/*.c; do
    n=$(basename "$c" .c)
    "$cc" --target=wasm32 -O2 -fno-builtin -nostdlib -Wall -Wextra -Werror -I "$s/wasi/programs" -c "$c" -o "$t/$n.o" >>"$log" 2>&1 || return 1
    "$bin/rust-lld" -flavor wasm --no-entry --export-dynamic -o "$t/wasi-$n.core.wasm" "$t/$n.o" >>"$log" 2>&1 || return 1
    if [ "$n" = component ]; then
      [ -n "$packer" ] || packer=$(host_tool wasmpack "$log.wasmpack") || { cat "$log.wasmpack" >>"$log"; return 1; }
      "$packer" "$t/wasi-$n.core.wasm" "$t/wasi-$n.wasm" >>"$log" 2>&1 || return 1
    else
      mv "$t/wasi-$n.core.wasm" "$t/wasi-$n.wasm" || return 1
    fi
    cmp -s "$t/wasi-$n.wasm" "$out/wasi-$n.wasm" || put "$t/wasi-$n.wasm" "$out/wasi-$n.wasm" || return 1
  done
  rm -rf "$t"
}

# build_hosted <arch> <log> <out>: the hosted runtime (system/hosted) and the
# programs built on it. The runtime is one object, $out/silica.o, with
# silica.h beside it: what a Rust program built against Rust's own std
# (the <arch>-silica-hosted target, std's Hermit PAL) or a C program links
# with, and nothing else. It is the staticlib linked into one relocatable
# object whose only global symbols are the ABI (sys_*, silica_*, _start and
# the C library functions compilers call): the runtime's own copy of core
# and alloc stays inside it, so it never meets the program's std. Then the
# test programs: $out/hosted-std.elf (system/hosted/programs/hosted-std, a
# Rust program with no dependency but std) and $out/hosted-c.elf (a C
# program, built with clang, which targets every architecture). Neither
# is a boot service's file, so neither is in a server image.
build_hosted() {
  local arch=$1 log=$2 out=$3 k s vend bin lib sysroot host cc=${SILICA_CC:-clang} t
  local -a march=()
  k=$(checkout_of kernel); s=$(checkout_of system)
  [ -d "$s/hosted" ] || return 0
  vend=$(merged_vendor system) || return 1
  cargo_piece system "$log.hosted" silica-hosted build --release -p silica-hosted --lib --target "$k/targets/$arch-silica-user.json" \
    -Zjson-target-spec "${BUILD_STD_USER[@]}" --config "source.vendored-sources.directory=\"$vend\"" || { cat "$log.hosted" >>"$log"; return 1; }
  sysroot=$(cd "$s" && rustc --print sysroot) && host=$(cd "$s" && rustc -vV | sed -n 's/^host: //p') || return 1
  bin=$sysroot/lib/rustlib/$host/bin
  lib=$(target_of system)/$arch-silica-user/release/libsilica_hosted.a
  t=$out/.hosted.$BASHPID; mkdir -p "$t" || return 1
  "$bin/rust-lld" -flavor gnu -r --whole-archive "$lib" -o "$t/whole.o" >>"$log" 2>&1 || return 1
  LD_LIBRARY_PATH="$sysroot/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$bin/rust-objcopy" -w \
    --keep-global-symbol='sys_*' --keep-global-symbol='silica_*' --keep-global-symbol=_start \
    --keep-global-symbol=memcpy --keep-global-symbol=memmove --keep-global-symbol=memset \
    --keep-global-symbol=memcmp --keep-global-symbol=bcmp --keep-global-symbol=strlen \
    "$t/whole.o" "$t/silica.o" >>"$log" 2>&1 || return 1
  if ! cmp -s "$t/silica.o" "$out/silica.o"; then put "$t/silica.o" "$out/silica.o" || return 1; fi
  put "$s/hosted/include/silica.h" "$out/silica.h" || return 1
  local -a link=(-static --image-base=0x400000 -zmax-page-size=4096 -zseparate-loadable-segments --gc-sections -e _start)
  case $arch in
    amd64) march=(-march=x86-64-v3) ;;
    aarch64) march=(-march=armv8-a -mno-outline-atomics); link+=(--fix-cortex-a53-843419) ;;
  esac
  local silica_cc=${SILICA_CC:-${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/clang}
  if [ ! -x "$silica_cc" ] || ! rustup toolchain list 2>/dev/null | grep -q '^silica-native'; then
    echo "note: native Silica C/C++/Rust toolchain not installed; skipping hosted-c.elf and hosted-std.elf (run ./tools/toolchain.sh)" >>"$log"
    rm -rf "$t"
    return 0
  fi
  "$silica_cc" --target="$arch-projectsilica-silica" "${march[@]}" -ffreestanding -fno-stack-protector -fno-pic -fno-omit-frame-pointer \
    -O2 -Wall -Wextra -Werror -I "$s/hosted/include" -c "$s/hosted/programs/hosted-c/main.c" -o "$t/hosted-c.o" >>"$log" 2>&1 || return 1
  "$bin/rust-lld" -flavor gnu "${link[@]}" "$t/hosted-c.o" "$out/silica.o" -o "$t/hosted-c.elf" >>"$log" 2>&1 || return 1
  # Build hosted-std natively on the first-class <arch>-projectsilica-silica Rust + mlibc toolchain (zero hermit shim).
  local std_target="$arch-projectsilica-silica"
  local built; built=$(target_of system)-hosted/$std_target/release/hosted-std
  # Cargo takes the installed std and C library for part of the compiler and
  # sees a new one only by a new version, which a rebuild of ours is not.
  local std_lib; std_lib=$(rustc +silica-native --print sysroot 2>>"$log")/lib/rustlib/$std_target/lib
  [ -d "$std_lib" ] || { echo "error: the Silica toolchain has no std for $std_target: run ./tools/toolchain.sh" >>"$log"; return 1; }
  if [ -f "$built" ] && [ -n "$(find "$std_lib" -type f -newer "$built" -print -quit)" ]; then
    CARGO_TARGET_DIR="$(target_of system)-hosted" cargo +silica-native clean --release -p hosted-std \
      --manifest-path "$s/hosted/programs/hosted-std/Cargo.toml" --target "$std_target" >>"$log" 2>&1 || return 1
  fi
  RUSTC_WRAPPER="" CARGO_TARGET_DIR="$(target_of system)-hosted" cargo +silica-native build --offline --release \
    --manifest-path "$s/hosted/programs/hosted-std/Cargo.toml" --target "$std_target" >>"$log" 2>&1 || return 1
  strip_debug "$t/hosted-c.elf" "$out/hosted-c.elf" "$log" && put "$t/hosted-c.elf" "$out/hosted-c.debug.elf" || return 1
  strip_debug "$built" "$out/hosted-std.elf" "$log" && put "$built" "$out/hosted-std.debug.elf" || return 1
  rm -rf "$t"
}

# build_system <arch> <log>: the system repository's programs for the user
# target. Prints the directory holding one <name>.elf (stripped) per program,
# with <name>.debug.elf beside it. The root task is init.elf.
build_system() {
  local arch=$1 log=$2 k s vend out n
  k=$(checkout_of kernel); s=$(checkout_of system); out=$(art_dir "$arch")/system
  [ -f "$s/Cargo.toml" ] || { echo "no checkout of the system repository" >"$log"; return 1; }
  mkdir -p "$out"; vend=$(merged_vendor system) || return 1
  cargo_piece system "$log" "" build --release --workspace --bins --target "$k/targets/$arch-silica-user.json" \
    -Zjson-target-spec "${BUILD_STD_USER[@]}" --config "source.vendored-sources.directory=\"$vend\"" || return 1
  local meta; meta=$(cd "$s" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) || { echo "cargo metadata failed in $s" >>"$log"; return 1; }
  local built
  for n in $(jq -r '.packages[].targets[] | select(.kind[] == "bin") | .name' <<<"$meta"); do
    built=$(target_of system)/$arch-silica-user/release/$n
    # A program cargo did not rebuild is already in place, stripped. (The
    # copy with debug information goes last: when it matches, so does the
    # other.)
    [ -f "$out/$n.elf" ] && cmp -s "$built" "$out/$n.debug.elf" && continue
    strip_debug "$built" "$out/$n.elf" "$log" || return 1
    put "$built" "$out/$n.debug.elf" || return 1
  done
  build_hosted "$arch" "$log" "$out" || return 1
  build_wasi_programs "$log" "$out" || return 1
  # The drivers list the device manager reads: "<match> <program>" for each
  # match a package declares ([package.metadata.silica] drivers), its program
  # being the package's binary, then "config=<offset>:<bytes>:<value>,..." when
  # the package declares configuration writes (`config`, hexadecimal), then
  # "nodma" when it declares `dma = false` (its device is left without bus
  # mastering, and it starts where DMA cannot be confined).
  jq -r '.packages[] | select(.metadata.silica.drivers) | . as $p
    | ($p.targets[] | select(.kind[] == "bin") | .name) as $bin | $p.metadata.silica.drivers[]
    | "\(.) \($bin)" + (if $p.metadata.silica.config then " config=" + ($p.metadata.silica.config | join(",")) else "" end)
      + (if $p.metadata.silica.dma == false then " nodma" else "" end)' <<<"$meta" >"$out/drivers.list" || return 1
  # The services list the service manager reads (init's manifest module):
  # one line per package declaring [package.metadata.silica.service].
  jq -r '.packages[] | select(.metadata.silica.service) | . as $p | .metadata.silica.service as $s
    | ($p.targets[] | select(.kind[] == "bin") | .name) as $bin
    | [$p.name, "program=\($bin)"]
      + (if $s.memory then ["memory=\($s.memory)"] else [] end)
      + (if $s.provides then ["provides=\($s.provides)"] else [] end)
      + (if ($s.needs // []) != [] then ["needs=\($s.needs | join(","))"] else [] end)
      + (if $s.prefer_contiguous then ["prefer_contiguous"] else [] end)
      + (if $s.machine then ["machine"] else [] end)
      + (if $s.start then ["start=\($s.start)"] else [] end)
      + (if $s.restart then ["restart=\($s.restart)"] else [] end)
      + (if $s.cpu != null then ["cpu=\($s.cpu)"] else [] end)
      + (if $s.seed then ["seed"] else [] end)
      + (if $s.keeps then ["keeps"] else [] end)
      + (if $s.ends then ["ends"] else [] end)
      + (if $s.logs then ["logs=\($s.logs)"] else [] end)
      + (if $s.sets_time then ["sets_time"] else [] end)
      + (if $s.up then ["up"] else [] end)
      + (if $s.secrets then ["secrets"] else [] end)
      + (if ($s.files // []) != [] then ["files=\($s.files | join(","))"] else [] end)
      + (if ($s.controls // []) != [] then ["controls=\($s.controls | join(","))"] else [] end)
      + (if ($s.owners // []) != [] then ["owners=\($s.owners | join(","))"] else [] end)
      + (if $s.key then ["key"] else [] end)
    | join(" ")' <<<"$meta" >"$out/services.list" || return 1
  # A block driver's share of each program that may reach it is sized for at
  # most eight (silica_protocols::driver_badge::BLOCK_PROGRAMS): an image that
  # lets more reach one is not built (the service manager refuses it too).
  if [ "$(grep -cE 'needs=([^ ]*,)?silica\.device\.Manager:[^ ,]*\bblock\b' "$out/services.list")" -gt 8 ]; then
    echo "error: more than 8 services are given the device manager's block scope (a block driver has 8 shares)" >>"$log"
    return 1
  fi
  # A server image holds what a machine runs and nothing that tests it
  # (IMAGE_PROFILE=server, build_server_image): the services that start at
  # boot and the drivers, never a `check:` service, a test program or a
  # hostile driver, so none of them can be started on it (the 2026-11-24
  # audit: every image shipped them, startable through the service manager).
  grep -E '(^| )start=boot( |$)' "$out/services.list" >"$out/services.server.list" || return 1
  # A program one of those services is given as a file (`files=`: the
  # volumes service starts volfs for each volume) is part of it too.
  { jq -r '.packages[] | select(.metadata.silica.drivers) | .targets[] | select(.kind[] == "bin") | .name' <<<"$meta"
    sed -E 's/^.* program=([^ ]+).*$/\1/' "$out/services.server.list"
    for n in $(sed -nE 's/^.* files=([^ ]+).*$/\1/p' "$out/services.server.list" | tr ',' ' '); do
      if [ -f "$out/$n.elf" ]; then echo "$n"; fi
    done; } | LC_ALL=C sort -u >"$out/server.programs" || return 1
  # A desktop image (IMAGE_PROFILE=desktop, build_desktop_image) boots every
  # server service plus the M6 desktop services (`start=desktop` promoted to
  # `start=boot`), scoping `console` to `:port` so `compositor` exclusively
  # owns `display` + `input` while keeping the serial console alive.
  grep -E '(^| )start=(boot|desktop)( |$)' "$out/services.list" \
    | sed -E 's/(^| )start=desktop( |$)/\1start=boot\2/g; /^console /s/silica\.device\.Manager:input\+display\+port/silica.device.Manager:port/' \
    >"$out/services.desktop.list" || return 1
  { jq -r '.packages[] | select(.metadata.silica.drivers) | .targets[] | select(.kind[] == "bin") | .name' <<<"$meta"
    sed -E 's/^.* program=([^ ]+).*$/\1/' "$out/services.desktop.list"
    for n in $(sed -nE 's/^.* files=([^ ]+).*$/\1/p' "$out/services.desktop.list" | tr ',' ' '); do
      if [ -f "$out/$n.elf" ]; then echo "$n"; fi
    done; } | LC_ALL=C sort -u >"$out/desktop.programs" || return 1
  echo "$out"
}

# Images are signed at epoch $SILICA_BOOT_EPOCH (default 0): raised by
# whoever releases, when images before it must never boot again on a
# machine that has booted this one (a hole in them is known).
# boot_seed: the file of the seed images are signed with: $SILICA_BOOT_SEED
# (whoever releases images keeps theirs away from this tree), else this
# workshop's own, made the first time it is asked for (target/keys, the
# owner's alone). boot_keys <log>: the public keys of that seed, which the
# loader is built with: a loader boots only what its keys signed, so the
# loader and the images of one build go together.
boot_seed() { echo "${SILICA_BOOT_SEED:-$WS/target/keys/boot.seed}"; }
boot_keys() {
  local log=$1 t seed keys
  seed=$(boot_seed)
  keys=$WS/target/keys/boot-$(printf '%s' "$seed" | cksum | cut -d' ' -f1).keys
  mkdir -p "$WS/target/keys" && chmod 700 "$WS/target/keys" || return 1
  t=$(build_image_tool "$log.tool") || { cat "$log.tool" >>"$log"; return 1; }
  "$t" --boot-keys "$seed" "$keys" >>"$log" 2>&1 || return 1
  echo "$keys"
}
build_loader() {
  local log=$1 arch=${2:-amd64} vend out e name keys
  case $arch in amd64) name=BOOTX64.EFI ;; aarch64) name=BOOTAA64.EFI ;; *) echo "error: no UEFI loader for $arch" >>"$log"; return 1 ;; esac
  # lld-link stamps the PE header with the build time and, with debug info, a GUID
  # that differs between builds even for identical code: no debug directory, fixed
  # timestamp. Added to RUSTFLAGS from the caller's CARGO_ENV, if any.
  local rf=""; local -a keep=()
  for e in "${CARGO_ENV[@]+"${CARGO_ENV[@]}"}"; do
    case $e in RUSTFLAGS=*) rf=${e#RUSTFLAGS=} ;; *) keep+=("$e") ;; esac
  done
  keys=$(boot_keys "$log") || return 1
  local -a CARGO_ENV=("${keep[@]+"${keep[@]}"}" "RUSTFLAGS=${rf:+$rf }-C link-arg=/debug:none -C link-arg=/timestamp:1" "SILICA_BOOT_KEYS=$keys")
  vend=$(merged_vendor kernel) || return 1; out=$(art_dir "$arch")
  local uefi; uefi=$(backend_arch "$arch")-unknown-uefi || return 1
  cargo_piece kernel "$log" boot-uefi build --release -p boot-uefi --target "$uefi" \
    "${BUILD_STD[@]}" --config "source.vendored-sources.directory=\"$vend\"" || return 1
  put "$(target_of kernel)/$uefi/release/boot-uefi.efi" "$out/$name" || return 1
  echo "$out/$name"
}

build_image_tool() {
  local log=$1
  cargo_run os "$log" build --release -q -p silica-image || return 1
  echo "$(cache_of os)/target/release/silica-image"
}

# host_tool <name> <log>: the path of a program the tests run on the host
# beside a guest (os/host-tools: httpload, sntpd, screen), built if needed.
host_tool() {
  cargo_run os "$2" build --release -q -p silica-host --bin "$1" || return 1
  echo "$(cache_of os)/target/release/$1"
}

# run_pieces <kind> <arch> <log>: what a run's images are assembled from,
# built once per run, architecture and kind and copied into the run: the
# stripped kernel, the loader, the image tool, and the root task (kind
# "kernel") or the system repository's programs and lists (kind "system").
# Asked for by a tool that builds one set of sources for the whole run
# (PIECES_ONCE=1: test.sh; bench.sh builds several kernels in one run and
# does not). A warm build of the pieces still takes seconds, which every
# one of a run's hundreds of images paid; and with a copy of its own a run
# can assemble and boot its images at once, and a build another run starts
# meanwhile changes nothing under it. A build that failed fails every
# image of the run without being tried again. Prints the directory:
# kernel.stripped, loader.efi, silica-image, and root.elf or system/.
run_pieces() {
  local kind=$1 arch=$2 log=$3 d
  # ($PIECES_DIR: a tool that builds several kernels in one run, each for a
  # while, names a directory per kernel.)
  d=${PIECES_DIR:-$RUN}/pieces-$kind-$arch; production && d+=-production
  (
    flock 9
    [ -f "$d/.ok" ] && exit 0
    [ -f "$d/.failed" ] && { cat "$d/.failed" >"$log"; exit 1; }
    mkdir -p "$d" || exit 1
    failed() { cat "$1" >"$log"; cp "$log" "$d/.failed"; exit 1; }
    k=$(build_kernel "$arch" "$log.kernel") || failed "$log.kernel"
    l=$(build_loader "$log.loader" "$arch") || failed "$log.loader"
    t=$(build_image_tool "$log.tool") || failed "$log.tool"
    cp "${k%.elf}.stripped" "$d/kernel.stripped" && cp "$l" "$d/loader.efi" && cp "$t" "$d/silica-image" || failed "$log"
    if [ "$kind" = system ]; then
      sys=$(build_system "$arch" "$log.system") || failed "$log.system"
      mkdir -p "$d/system" && cp "$sys"/drivers.list "$sys"/services.list "$sys"/services.server.list "$sys"/server.programs "$sys"/services.desktop.list "$sys"/desktop.programs "$d/system/" || failed "$log"
      for f in "$sys"/*.elf; do case "$f" in *.debug.elf) ;; *) cp "$f" "$d/system/" || failed "$log" ;; esac; done
      for f in "$sys"/*.wasm; do [ ! -f "$f" ] || cp "$f" "$d/system/" || failed "$log"; done
    elif [ -f "$(checkout_of kernel)/targets/$arch-silica-user.json" ]; then
      # A kernel checkout with a user target spec has a root task to pack.
      r=$(build_root "$arch" "$log.root") || failed "$log.root"
      cp "$r" "$d/root.elf" || failed "$log"
    fi
    : >"$d/.ok"
  ) 9>"$OUTBASE/build.lock" || return 1
  echo "$d"
}

# build_system_image <arch> <log> [cmdline] [root]: the image whose root task
# is the system repository's program <root> (default: init), with every other
# program of that repository in the ramdisk under its own name. Prints the
# image path (system.img, or system-<root>.img for another root task). The
# image is the caller's own where it has a place for one ($UNIT_DIR, a test
# unit's scratch directory; with a command line, the run's directory), so
# guest tests can build and boot at once.
build_system_image() {
  if [ -n "${PIECES_ONCE:-}" ]; then build_system_image_locked "$@"
  else ( flock 9; build_system_image_locked "$@" ) 9>"$OUTBASE/build.lock"; fi   # one build at a time: they share their artifacts
}

build_system_image_locked() {
  local arch=$1 log=$2 cmdline=${3:-} root=${4:-init} k l t sys out f n lp tag p
  # The glob below determines archive offsets and the checksum of the image.
  local LC_ALL=C GLOBSORT=name
  lp=$(loader_path "$arch") || { echo "no image layout for $arch (no UEFI loader)" >"$log"; return 1; }
  # As for build_image: the harness hears the status through semihosting on
  # aarch64, through QEMU's debug-exit port on amd64.
  # UNATTENDED=1: no harness listens, as on a machine nobody watches (a panic resets it).
  # A server image is told of none: nothing in it knows the word.
  production && local UNATTENDED=1
  [ -z "${UNATTENDED:-}" ] && [ "$arch" = aarch64 ] && cmdline="exit=semihosting${cmdline:+ $cmdline}"
  [ -z "${UNATTENDED:-}" ] && [ "$arch" = amd64 ] && cmdline="exit=port${cmdline:+ $cmdline}"
  out=$(art_dir "$arch")
  if [ -n "${PIECES_ONCE:-}" ]; then
    p=$(run_pieces system "$arch" "$log") || return 1
    k=$p/kernel.stripped l=$p/loader.efi sys=$p/system t=$p/silica-image
  else
    k=$(build_kernel "$arch" "$log.kernel") || { cat "$log.kernel" >"$log"; return 1; }
    l=$(build_loader "$log.loader" "$arch") || { cat "$log.loader" >"$log"; return 1; }
    sys=$(build_system "$arch" "$log.system") || { cat "$log.system" >"$log"; return 1; }
    t=$(build_image_tool "$log.tool") || { cat "$log.tool" >"$log"; return 1; }
    k=${k%.elf}.stripped
    cp "$t" "$out/silica-image" || return 1; t=$out/silica-image
  fi
  [ -f "$sys/$root.elf" ] || { echo "the system repository has no program named $root" >"$log"; return 1; }
  local -a entries=(--ramdisk-entry "root=$sys/$root.elf") extra=()
  local services=$sys/services.list prod_progs="" profile_name=""
  if [ "${IMAGE_PROFILE:-}" = server ]; then
    profile_name=server; services=$sys/services.server.list; prod_progs=$sys/server.programs
  elif [ "${IMAGE_PROFILE:-}" = desktop ]; then
    profile_name=desktop; services=$sys/services.desktop.list; prod_progs=$sys/desktop.programs
  fi
  local is_desktop=0
  if [ "$profile_name" = desktop ]; then
    is_desktop=1
  elif [ -z "$profile_name" ]; then
    case " $cmdline " in
      *" checks=desktop "*|*" checks=desktop,"*|*",desktop "*|*",desktop,"*|*" checks=browser "*|*" checks=browser,"*|*",browser "*|*",browser,"*) is_desktop=1 ;;
    esac
  fi
  for f in "$sys"/*.elf; do
    n=$(basename "$f" .elf)
    case "$n" in "$root"|*.debug) continue ;; esac
    # Desktop apps with a silica-app.toml manifest ship inside signed `syspkgs`, never raw in ramdisk.
    [ -f "$(checkout_of system)/desktop/apps/$n/silica-app.toml" ] && continue
    if [ -z "$profile_name" ]; then
      case "$n" in
        compositor|sessiond|shelld|audiod|desktopcheck|browsercheck)
          [ "$is_desktop" = 1 ] || continue ;;
      esac
    fi
    [ -n "$prod_progs" ] && ! grep -qx "$n" "$prod_progs" && continue
    entries+=(--ramdisk-entry "$n=$f")
  done
  n=system.img; [ "$root" = init ] || n=system-$root.img; [ -n "$profile_name" ] && n=$profile_name.img
  tag=$(printf '%s %s %s %s %s' "$cmdline" "${SYSTEM_FILES:-}${SYSTEM_DRIVERS:+ drivers: $SYSTEM_DRIVERS}${SYSTEM_SERVICES_EXTRA:+ services: $SYSTEM_SERVICES_EXTRA}" "$profile_name" "${SYSTEM_IMAGE_ARGS:-}" "${SILICA_EXTRA_SYSPKGS:-}${SILICA_LEASE_CHECK:+ leasecheck=$SILICA_LEASE_CHECK}" | cksum | cut -d' ' -f1)
  if [ -n "${UNIT_DIR:-}" ]; then out=$UNIT_DIR/image-$tag
  elif [ -n "$cmdline" ] && [ -n "${RUN:-}" ]; then out=$RUN/image-$tag; fi
  mkdir -p "$out" || return 1
  if [ "$is_desktop" = 1 ]; then
    local pkgmake stage app_dir app_id
    local -a sys_specs=()
    pkgmake=$(host_tool pkgmake "$log.pkgmake") || { cat "$log.pkgmake" >>"$log"; return 1; }
    stage=$(mktemp -d "${TMPDIR:-/tmp}/syspkgs.XXXXXX") || return 1
    if [ -z "$profile_name" ] && [ "${SILICA_LEASE_CHECK:-}" = 1 ]; then
      mkdir -p "$stage/leasecheck/bin" &&
        cp "$sys/desktopcheck.elf" "$stage/leasecheck/bin/leasecheck" &&
        cp "$(checkout_of system)/checks/desktopcheck/leasecheck.toml" "$stage/leasecheck/silica-app.toml" ||
        { rm -rf "$stage"; return 1; }
      sys_specs+=("leasecheck=$stage/leasecheck")
    fi
    for m in "$(checkout_of system)"/desktop/apps/*/silica-app.toml; do
      [ -f "$m" ] || continue
      app_dir=$(dirname "$m")
      app_id=$(basename "$app_dir")
      [ -f "$sys/$app_id.elf" ] || { rm -rf "$stage"; echo "missing $app_id.elf for system app bundle" >"$log"; return 1; }
      mkdir -p "$stage/$app_id/bin" || { rm -rf "$stage"; return 1; }
      cp "$m" "$stage/$app_id/silica-app.toml" && cp "$sys/$app_id.elf" "$stage/$app_id/bin/$app_id" || { rm -rf "$stage"; return 1; }
      sys_specs+=("$app_id=$stage/$app_id")
    done
    # Signed OS WebPKI CA trust bundle (`silica-certs` -> granted via `certs:ro`).
    local certs_src="$(checkout_of os)/assets/certs/ca-certificates.pem"
    if [ -f "$certs_src" ]; then
      mkdir -p "$stage/silica-certs" && cp "$certs_src" "$stage/silica-certs/ca-certificates.pem" || { rm -rf "$stage"; return 1; }
      sys_specs+=("silica-certs=$stage/silica-certs")
    fi
    # Signed OS font bundle (`silica-fonts` -> granted via `fonts:ro`): the desktop's own
    # fonts, and those only documents need. What is in it does not depend on who builds it.
    mkdir -p "$stage/silica-fonts" || { rm -rf "$stage"; return 1; }
    cp "$(checkout_of system)"/desktop/ui/fonts/*.ttf "$(checkout_of os)"/assets/fonts/*.ttf "$stage/silica-fonts/" ||
      { rm -rf "$stage"; return 1; }
    if [ -n "$(ls -A "$stage/silica-fonts" 2>/dev/null)" ]; then
      sys_specs+=("silica-fonts=$stage/silica-fonts")
    fi
    # Signed capability-scoped dynamic runtime bundle (`silica-runtime`) when native sysroot is built.
    local rt_sysroot="$WS/target/sysroot-$arch-projectsilica-silica/lib"
    if [ -f "$rt_sysroot/ld-silica.so" ] && [ -f "$rt_sysroot/libc.so" ]; then
      mkdir -p "$stage/silica-runtime" || { rm -rf "$stage"; return 1; }
      for rlib in ld-silica.so libc.so libunwind.so.1 libc++abi.so.1 libc++.so.1; do
        [ -f "$rt_sysroot/$rlib" ] || continue
        strip_debug "$(readlink -f "$rt_sysroot/$rlib")" "$stage/silica-runtime/$rlib" "$log" || { rm -rf "$stage"; return 1; }
      done
      sys_specs+=("silica-runtime=$stage/silica-runtime")
    fi
    if [ -z "$profile_name" ] && [ -n "${SILICA_EXTRA_SYSPKGS:-}" ]; then
      local extra_pkg
      for extra_pkg in $SILICA_EXTRA_SYSPKGS; do
        sys_specs+=("$extra_pkg")
      done
    fi
    if [ ${#sys_specs[@]} -gt 0 ]; then
      "$pkgmake" syspack "$(boot_seed)" "$out/syspkgs" "$out/system.keys" "${sys_specs[@]}" >>"$log" 2>&1 || { rm -rf "$stage"; return 1; }
      entries+=(--ramdisk-entry "system.keys=$out/system.keys" --ramdisk-entry "syspkgs=$out/syspkgs")
    fi
    rm -rf "$stage"
  fi
  # WebAssembly programs (build_wasi_programs): files, not services; never
  # in a production image.
  if [ -z "$profile_name" ]; then
    for f in "$sys"/*.wasm; do
      [ -f "$f" ] && entries+=(--ramdisk-entry "$(basename "$f" .wasm)=$f")
    done
  fi
  # Which program drives a device is the archive's drivers list to say and
  # nothing else's (the device manager takes the first line that names a
  # device). An image built to put another program in a driver's place (a
  # test's hostile driver) says so there, ahead of the drivers' own lines:
  # $SYSTEM_DRIVERS, "<match> <program>" lines. Never a production image.
  local drivers=$sys/drivers.list
  if [ -n "${SYSTEM_DRIVERS:-}" ]; then
    [ -z "$profile_name" ] || { echo "a production image's drivers are its own: SYSTEM_DRIVERS is for test images" >"$log"; return 1; }
    drivers=$out/drivers-$(printf '%s' "$SYSTEM_DRIVERS" | cksum | cut -d' ' -f1).list
    # A file of this build's own first ($$ is the same in every unit a run
    # starts in parallel, and two units name the same drivers).
    local tmp; tmp=$(mktemp "$drivers.XXXXXX") || return 1
    { printf '%s\n' "$SYSTEM_DRIVERS"; cat "$sys/drivers.list"; } >"$tmp" && mv "$tmp" "$drivers" || { rm -f "$tmp"; return 1; }
  fi
  local services_out=$services
  if [ -n "${SYSTEM_SERVICES_EXTRA:-}" ]; then
    [ -z "$profile_name" ] || { echo "a production image's services are its own: SYSTEM_SERVICES_EXTRA is for test images" >"$log"; return 1; }
    services_out=$out/services-$(printf '%s' "$SYSTEM_SERVICES_EXTRA" | cksum | cut -d' ' -f1).list
    local tmp; tmp=$(mktemp "$services_out.XXXXXX") || return 1
    { cat "$services"; printf '%s\n' "$SYSTEM_SERVICES_EXTRA"; } >"$tmp" && mv "$tmp" "$services_out" || { rm -f "$tmp"; return 1; }
  fi
  entries+=(--ramdisk-entry "drivers=$drivers" --ramdisk-entry "services=$services_out")
  # Files provisioned for this machine ($SYSTEM_FILES: "<name>=<host file>"
  # words), as an installer would put them in its archive: a service
  # declared with `files=` is given them (the remote service's keys).
  for f in ${SYSTEM_FILES:-}; do entries+=(--ramdisk-entry "$f"); done
  if [ -n "$cmdline" ]; then
    printf '%s\n' "$cmdline" >"$out/SYSTEM-CMDLINE.TXT" || return 1
    extra=("SILICA/CMDLINE.TXT=$out/SYSTEM-CMDLINE.TXT")
  fi
  # $SYSTEM_IMAGE_ARGS: words for the image tool (`--installed`: an
  # installed disk, the system in a slot). Desktop images ship signed system
  # apps, OS fonts, WebPKI CA certs, and runtime libs under the 128 MiB ceiling.
  local -a img_extra=()
  n=system.img; [ "$root" = init ] || n=system-$root.img; [ -n "$profile_name" ] && n=$profile_name.img
  tag=$(printf '%s %s %s %s %s' "$cmdline" "${SYSTEM_FILES:-}${SYSTEM_DRIVERS:+ drivers: $SYSTEM_DRIVERS}${SYSTEM_SERVICES_EXTRA:+ services: $SYSTEM_SERVICES_EXTRA}" "$profile_name" "${SYSTEM_IMAGE_ARGS:-}" "${SILICA_EXTRA_SYSPKGS:-}${SILICA_LEASE_CHECK:+ leasecheck=$SILICA_LEASE_CHECK}" | cksum | cut -d' ' -f1)
  if [ -n "${UNIT_DIR:-}" ]; then out=$UNIT_DIR/image-$tag
  elif [ -n "$cmdline" ] && [ -n "${RUN:-}" ]; then out=$RUN/image-$tag; fi
  mkdir -p "$out" || return 1
  if [ "$is_desktop" = 1 ]; then
    case " ${SYSTEM_IMAGE_ARGS:-} " in
      *" --esp-mib "*) ;;
      *) img_extra=(--esp-mib 108) ;;
    esac
  fi
  # shellcheck disable=SC2086
  "$t" --out "$out/$n" --sign "$(boot_seed)" --epoch "${SILICA_BOOT_EPOCH:-0}" "${img_extra[@]}" ${SYSTEM_IMAGE_ARGS:-} "$lp=$l" "SILICA/KERNEL.ELF=$k" "${entries[@]}" "${extra[@]+"${extra[@]}"}" >"$log" 2>&1 || return 1
  # Record the exact signed bytes while the per-test image still exists.
  if [ -n "${SILICA_KEEP_RUN:-}" ]; then
    (cd "$out" && sha256sum "$n") >"$log.sha256" || return 1
  fi
  # The archive's entry names beside the image, for whoever checks what it
  # holds, and the files it was made of (the loader, the kernel and each
  # entry's; not the command line), for whoever reads them.
  printf '%s\n' "${entries[@]}" | grep -v '^--ramdisk-entry$' | sed 's/=.*//' >"$out/$n.entries" || return 1
  { printf '%s\n' "$l" "$k"; printf '%s\n' "${entries[@]}" | grep -v '^--ramdisk-entry$' | sed 's/^[^=]*=//'; } >"$out/$n.packed" || return 1
  if [ -n "$prod_progs" ]; then cp "$prod_progs" "$out/$n.programs" && cp "$services" "$out/$n.services" || return 1; fi
  echo "$out/$n"
}

# build_server_image <arch> <log> [words]: the minimal server image
# (ARCHITECTURE.md section 2's budget): init, the services that start at boot
# and the drivers, no checks run and none in it, every piece built without
# `harness` (above). Kept as server.img in the kernel's artifacts, where
# size.sh measures it. <words> go on its command line as well (a test that
# a machine's image obeys no test word); such an image is the caller's own
# and is not kept. Prints its path.
build_server_image() {
  local arch=$1 log=$2 words=${3:-} img out
  img=$(IMAGE_PROFILE=server build_system_image "$arch" "$log" "checks=${words:+ $words}") || return 1
  [ -z "$words" ] || { echo "$img"; return 0; }
  out=$(art_dir "$arch")
  [ "$img" = "$out/server.img" ] || { put "$img" "$out/server.img" && put "$img.entries" "$out/server.img.entries" && put "$img.files" "$out/server.img.files" && put "$img.programs" "$out/server.img.programs" && put "$img.services" "$out/server.img.services" && put "$img.packed" "$out/server.img.packed"; } || return 1
  core_text "$out/server.img" "$out/core-text.bin" || return 1
  echo "$out/server.img"
}

# build_desktop_image <arch> <log> [words]: the production M6 desktop image
# (zero `harness`, verified <= 128 MiB by tools/size.sh). Kept as desktop.img
# in the kernel's artifacts. Prints its path.
build_desktop_image() {
  local arch=$1 log=$2 words=${3:-} img out
  img=$(IMAGE_PROFILE=desktop build_system_image "$arch" "$log" "checks=${words:+ $words}") || return 1
  [ -z "$words" ] || { echo "$img"; return 0; }
  out=$(art_dir "$arch")
  [ "$img" = "$out/desktop.img" ] || { put "$img" "$out/desktop.img" && put "$img.entries" "$out/desktop.img.entries" && put "$img.files" "$out/desktop.img.files" && put "$img.programs" "$out/desktop.img.programs" && put "$img.services" "$out/desktop.img.services" && put "$img.packed" "$out/desktop.img.packed"; } || return 1
  echo "$out/desktop.img"
}

# core_text <image> <out file>: the code a machine started from the server
# <image> holds resident before any device is found (spec/INVARIANTS.md
# section 2, "kernel + core servers resident text"): the executable
# segments of the kernel, of init and of every program a service that
# starts at boot runs (its own, and the programs it is given as files,
# as the volumes service is volfs), in that order. A driver is not in it:
# which drivers run is the machine's hardware to say, and each is
# measured on its own. size.sh measures the file's length.
core_text() {
  local img=$1 dst=$2 f n off size flags
  local -A core=([init]=1)
  for n in $(sed -E 's/^.* program=([^ ]+).*$/\1/' "$img.services") \
    $(sed -nE 's/^.* files=([^ ]+).*$/\1/p' "$img.services" | tr ',' ' '); do core[$n]=1; done
  : >"$dst.new.$BASHPID" || return 1
  while read -r f; do
    n=$(basename "$f"); n=${n%.elf}
    case $n in kernel.stripped) ;; *) [ -n "${core[$n]:-}" ] || continue ;; esac
    # LOAD <offset> <vaddr> <paddr> <filesz> <memsz> <flags...>: the
    # segments that execute, as the file holds them.
    while read -r off size; do
      dd if="$f" of="$dst.new.$BASHPID" oflag=append conv=notrunc iflag=skip_bytes,count_bytes skip="$off" count="$size" bs=64K status=none || return 1
    done < <(readelf -lW "$f" | awk '$1 == "LOAD" && / E / { print strtonum($2), strtonum($5) }')
  done < <(sed -n '2,$p' "$img.packed")
  mv "$dst.new.$BASHPID" "$dst"
}

# system_program <arch> <name> <log>: the path of the system repository's
# program <name> as images pack it (stripped), built if needed.
system_program() {
  local arch=$1 name=$2 log=$3 sys
  if [ -n "${PIECES_ONCE:-}" ]; then sys=$(run_pieces system "$arch" "$log")/system || return 1
  else sys=$(build_system "$arch" "$log") || return 1; fi
  [ -f "$sys/$name.elf" ] || { echo "the system repository has no program named $name" >>"$log"; return 1; }
  echo "$sys/$name.elf"
}

# The UEFI removable-media path of the loader for an architecture.
loader_path() {
  case $1 in amd64) echo EFI/BOOT/BOOTX64.EFI ;; aarch64) echo EFI/BOOT/BOOTAA64.EFI ;; *) return 1 ;; esac
}

build_image() {
  local arch=$1 log=$2 cmdline=${3:-} k l t r out lp p
  lp=$(loader_path "$arch") || { echo "no image layout for $arch (no UEFI loader)" >"$log"; return 1; }
  # The test harness hears the exit status through semihosting on aarch64
  # and QEMU's debug-exit port on amd64, which the loader and kernel use
  # only when told to (on hardware without a debugger the semihosting call
  # is an exception, and port 0xF4 is nobody's to write).
  # UNATTENDED=1: no harness listens, as on a machine nobody watches (a panic resets it).
  [ -z "${UNATTENDED:-}" ] && [ "$arch" = aarch64 ] && cmdline="exit=semihosting${cmdline:+ $cmdline}"
  [ -z "${UNATTENDED:-}" ] && [ "$arch" = amd64 ] && cmdline="exit=port${cmdline:+ $cmdline}"
  out=$(art_dir "$arch")
  local -a root=() extra=()
  if [ -n "${PIECES_ONCE:-}" ]; then
    p=$(run_pieces kernel "$arch" "$log") || return 1
    k=$p/kernel.stripped l=$p/loader.efi t=$p/silica-image
    [ -f "$p/root.elf" ] && root=(--ramdisk-entry "root=$p/root.elf")
  else
    k=$(build_kernel "$arch" "$log.kernel") || { cat "$log.kernel" >"$log"; return 1; }
    l=$(build_loader "$log.loader" "$arch") || { cat "$log.loader" >"$log"; return 1; }
    # A kernel checkout with a user target spec has a root task to pack.
    if [ -f "$(checkout_of kernel)/targets/$arch-silica-user.json" ]; then
      r=$(build_root "$arch" "$log.root") || { cat "$log.root" >"$log"; return 1; }
      root=(--ramdisk-entry "root=$r")
    fi
    t=$(build_image_tool "$log.tool") || { cat "$log.tool" >"$log"; return 1; }
    k=${k%.elf}.stripped
  fi
  # An image is the caller's own where it has a place for one: a test
  # unit's scratch directory, or, with a command line, the run's (another
  # test with another command line may be building one at once).
  out=$out/disk.img
  if [ -n "${UNIT_DIR:-}" ]; then out=$UNIT_DIR/disk.img
  elif [ -n "$cmdline" ]; then out=${RUN:-$(art_dir "$arch")}/disk-cmdline.img; fi
  mkdir -p "$(dirname "$out")" || return 1
  if [ -n "$cmdline" ]; then
    printf '%s\n' "$cmdline" >"$(dirname "$out")/CMDLINE.TXT" || return 1
    extra=("SILICA/CMDLINE.TXT=$(dirname "$out")/CMDLINE.TXT")
  fi
  [ -n "${PIECES_ONCE:-}" ] || { cp "$t" "$(dirname "$out")/silica-image" || return 1; t=$(dirname "$out")/silica-image; }
  "$t" --out "$out" --sign "$(boot_seed)" --epoch "${SILICA_BOOT_EPOCH:-0}" "$lp=$l" "SILICA/KERNEL.ELF=$k" \
    "${root[@]+"${root[@]}"}" "${extra[@]+"${extra[@]}"}" >"$log" 2>&1 || return 1
  echo "$out"
}
