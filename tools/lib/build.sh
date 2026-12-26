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
  LD_LIBRARY_PATH="$STRIP_LIB${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$STRIP_TOOL" --strip-debug --discard-locals "$1" "$2.new.$BASHPID" >>"$3" 2>&1 && mv "$2.new.$BASHPID" "$2"
}

production() { [ "${IMAGE_PROFILE:-}" = server ] || [ "${IMAGE_PROFILE:-}" = desktop ]; }
art_dir() { local d; d=$(cache_of kernel)/artifacts/$1; production && d+=/production; mkdir -p "$d"; echo "$d"; }
target_of() { local d; d=$(cache_of "$1")/target; production && d+=-production; echo "$d"; }
harness_features() {
  local repo=$1 meta; shift
  production && return 0
  meta=$(cd "$(checkout_of "$repo")" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) || return 1
  jq -r --args '[.packages[] | select(.features.harness) | .name | select(($ARGS.positional | length) == 0 or (. as $n | $ARGS.positional | index($n)))]
    | if length > 0 then "--features=" + (map(. + "/harness") | join(",")) else empty end' "$@" <<<"$meta"
}
cargo_piece() {
  local repo=$1 log=$2 pkg=$3 feat; shift 3
  feat=$(harness_features "$repo" ${pkg:+"$pkg"}) || { echo "cargo metadata failed in $(checkout_of "$repo")" >"$log"; return 1; }
  local -a CARGO_ENV=("${CARGO_ENV[@]+"${CARGO_ENV[@]}"}" "CARGO_TARGET_DIR=$(target_of "$repo")"
    "RUSTC_WRAPPER=$TOOLS/lib/rustc.sh" "SILICA_PATHS=$(image_paths)")
  cargo_run "$repo" "$log" "$@" ${feat:+"$feat"}
}
image_paths() {
  local r
  for r in $(all_repos); do printf '%s=/silica/%s\n' "$(checkout_of "$r")" "$r"; done
  for r in $(all_repos); do printf '%s=/silica/cache/%s\n' "$(cache_of "$r")" "$r"; done
}
put() { cp "$1" "$2.new.$BASHPID" && mv "$2.new.$BASHPID" "$2"; }

build_kernel() {
  local arch=$1 log=$2 target out
  target=$(kernel_target "$arch") || return 1; out=$(art_dir "$arch")
  cargo_piece kernel "$log" kernel --kernel build --release --locked -p kernel --target "$target" || return 1
  local built=$(target_of kernel)/$target/release/kernel
  if ! { [ -f "$out/kernel.stripped" ] && cmp -s "$built" "$out/kernel.elf"; }; then
    strip_debug "$built" "$out/kernel.stripped" "$log" || return 1
    put "$built" "$out/kernel.elf" || return 1
  fi
  echo "$out/kernel.elf"
}

build_root() {
  local arch=$1 log=$2 target=$1-projectsilica-silica out
  out=$(art_dir "$arch")
  cargo_piece kernel "$log" roottest --freestanding build --release --locked -p roottest --target "$target" || return 1
  put "$(target_of kernel)/$target/release/roottest" "$out/root.debug.elf" || return 1
  strip_debug "$out/root.debug.elf" "$out/root.elf" "$log" || return 1
  echo "$out/root.elf"
}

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

build_hosted() {
  local arch=$1 log=$2 out=$3 s bin lib t target=$1-projectsilica-silica
  local -a march=()
  s=$(checkout_of system)
  [ -d "$s/hosted" ] || return 0
  if [ "$arch" = riscv64 ]; then return 0; fi
  cargo_piece system "$log.hosted" silica-hosted --freestanding build --release --locked -p silica-hosted --lib --target "$target" ||
    { cat "$log.hosted" >>"$log"; return 1; }
  bin=${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin
  lib=$(target_of system)/$target/release/libsilica_hosted.a
  t=$out/.hosted.$BASHPID; mkdir -p "$t" || return 1
  "$bin/ld.lld" -r --whole-archive "$lib" -o "$t/whole.o" >>"$log" 2>&1 || return 1
  "$bin/llvm-objcopy" -w \
    --keep-global-symbol='silica_*' --keep-global-symbol=_start \
    --keep-global-symbol=memcpy --keep-global-symbol=memmove --keep-global-symbol=memset \
    --keep-global-symbol=memcmp --keep-global-symbol=bcmp --keep-global-symbol=strlen \
    "$t/whole.o" "$t/silica.o" >>"$log" 2>&1 || return 1
  if ! cmp -s "$t/silica.o" "$out/silica.o"; then put "$t/silica.o" "$out/silica.o" || return 1; fi
  put "$s/hosted/include/silica.h" "$out/silica.h" || return 1
  local -a link=(-static --image-base=0x400000 -zmax-page-size=4096 -zseparate-loadable-segments --gc-sections -e _start)
  case $arch in
    aarch64) march=(-march=armv8-a -mno-outline-atomics); link+=(--fix-cortex-a53-843419) ;;
  esac
  "${SILICA_CC:-$bin/clang}" --target="$target" "${march[@]}" -ffreestanding -fno-stack-protector -fno-pic -fno-omit-frame-pointer \
    -O2 -Wall -Wextra -Werror -I "$s/hosted/include" -c "$s/hosted/programs/hosted-c/main.c" -o "$t/hosted-c.o" >>"$log" 2>&1 || return 1
  "$bin/ld.lld" "${link[@]}" "$t/hosted-c.o" "$out/silica.o" -o "$t/hosted-c.elf" >>"$log" 2>&1 || return 1
  local built; built=$(target_of system)-hosted/$target/release/hosted-std
  CARGO_TARGET_DIR="$(target_of system)-hosted" "$TOOLS/silica-cargo.sh" build --offline --locked --release \
    --manifest-path "$s/hosted/programs/hosted-std/Cargo.toml" --target "$target" >>"$log" 2>&1 || return 1
  strip_debug "$t/hosted-c.elf" "$out/hosted-c.elf" "$log" && put "$t/hosted-c.elf" "$out/hosted-c.debug.elf" || return 1
  strip_debug "$built" "$out/hosted-std.elf" "$log" && put "$built" "$out/hosted-std.debug.elf" || return 1
  rm -rf "$t"
}

build_system() {
  local arch=$1 log=$2 s out n target=$1-projectsilica-silica
  s=$(checkout_of system); out=$(art_dir "$arch")/system
  [ -f "$s/Cargo.toml" ] || { echo "no checkout of the system repository" >"$log"; return 1; }
  mkdir -p "$out"
  cargo_piece system "$log" "" --freestanding build --release --locked --workspace --bins --target "$target" || return 1
  local meta; meta=$(cd "$s" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) || { echo "cargo metadata failed in $s" >>"$log"; return 1; }
  local built
  for n in $(jq -r '.packages[].targets[] | select(.kind[] == "bin") | .name' <<<"$meta"); do
    built=$(target_of system)/$target/release/$n
    [ -f "$out/$n.elf" ] && cmp -s "$built" "$out/$n.debug.elf" && continue
    strip_debug "$built" "$out/$n.elf" "$log" || return 1
    put "$built" "$out/$n.debug.elf" || return 1
  done
  build_hosted "$arch" "$log" "$out" || return 1
  build_wasi_programs "$log" "$out" || return 1
  jq -r '.packages[] | select(.metadata.silica.drivers) | . as $p
    | ($p.targets[] | select(.kind[] == "bin") | .name) as $bin | $p.metadata.silica.drivers[]
    | "\(.) \($bin)" + (if $p.metadata.silica.config then " config=" + ($p.metadata.silica.config | join(",")) else "" end)
      + (if $p.metadata.silica.dma == false then " nodma" else "" end)' <<<"$meta" >"$out/drivers.list" || return 1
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
      + (if $s.deadline then ["deadline=\($s.deadline)"] else [] end)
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
  if [ "$(grep -cE 'needs=([^ ]*,)?silica\.device\.Manager:[^ ,]*\bblock\b' "$out/services.list")" -gt 8 ]; then
    echo "error: more than 8 services are given the device manager's block scope (a block driver has 8 shares)" >>"$log"
    return 1
  fi
  grep -E '(^| )start=boot( |$)' "$out/services.list" >"$out/services.server.list" || return 1
  { jq -r '.packages[] | select(.metadata.silica.drivers) | .targets[] | select(.kind[] == "bin") | .name' <<<"$meta"
    sed -E 's/^.* program=([^ ]+).*$/\1/' "$out/services.server.list"
    for n in $(sed -nE 's/^.* files=([^ ]+).*$/\1/p' "$out/services.server.list" | tr ',' ' '); do
      if [ -f "$out/$n.elf" ]; then echo "$n"; fi
    done; } | LC_ALL=C sort -u >"$out/server.programs" || return 1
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
  local log=$1 arch=${2:-amd64} out e name keys uefi t
  name=$(loader_path "$arch") || { echo "error: no UEFI loader for $arch" >>"$log"; return 1; }
  name=${name##*/}
  local rf=""; local -a keep=()
  for e in "${CARGO_ENV[@]+"${CARGO_ENV[@]}"}"; do
    case $e in RUSTFLAGS=*) rf=${e#RUSTFLAGS=} ;; *) keep+=("$e") ;; esac
  done
  keys=$(boot_keys "$log") || return 1
  out=$(art_dir "$arch")
  if [ "$arch" = riscv64 ]; then
    uefi=$(kernel_target riscv64) rf="${rf:+$rf }-C relocation-model=pie"
  else
    uefi=$(backend_arch "$arch")-unknown-uefi rf="${rf:+$rf }-C link-arg=/debug:none -C link-arg=/timestamp:1"
  fi
  local -a CARGO_ENV=("${keep[@]+"${keep[@]}"}" "RUSTFLAGS=$rf" "SILICA_BOOT_KEYS=$keys")
  cargo_piece kernel "$log" boot-uefi build --release -p boot-uefi --target "$uefi" || return 1
  if [ "$arch" = riscv64 ]; then
    t=$(build_image_tool "$log.tool") || { cat "$log.tool" >>"$log"; return 1; }
    "$t" --efi "$(target_of kernel)/$uefi/release/boot-uefi" "$out/$name" >>"$log" 2>&1 || return 1
  else
    put "$(target_of kernel)/$uefi/release/boot-uefi.efi" "$out/$name" || return 1
  fi
  echo "$out/$name"
}

build_image_tool() {
  local log=$1
  cargo_run os "$log" build --release -q -p silica-image || return 1
  echo "$(cache_of os)/target/release/silica-image"
}

host_tool() {
  cargo_run os "$2" build --release -q -p silica-host --bin "$1" || return 1
  echo "$(cache_of os)/target/release/$1"
}

run_pieces() {
  local kind=$1 arch=$2 log=$3 d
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
    elif has_root "$arch"; then
      r=$(build_root "$arch" "$log.root") || failed "$log.root"
      cp "$r" "$d/root.elf" || failed "$log"
    fi
    : >"$d/.ok"
  ) 9>"$OUTBASE/build.lock" || return 1
  echo "$d"
}

trusted_roots() {
  local from=$1/vendor/mozilla-roots
  grep -Eqx '[0-9a-f]{64}  cacert\.pem' "$from/SHA256SUMS" && (cd "$from" && sha256sum -c --quiet --strict SHA256SUMS) ||
    { echo "ERROR: $from/cacert.pem is not the published list of trusted roots"; return 1; }
  mkdir -p "$2" && cp "$from/cacert.pem" "$2/ca-certificates.pem"
}

build_system_image() {
  if [ -n "${PIECES_ONCE:-}" ]; then build_system_image_locked "$@"
  else ( flock 9; build_system_image_locked "$@" ) 9>"$OUTBASE/build.lock"; fi
}

build_system_image_locked() {
  local arch=$1 log=$2 cmdline=${3:-} root=${4:-init} k l t sys out f n lp tag p
  local LC_ALL=C GLOBSORT=name
  lp=$(loader_path "$arch") || { echo "no image layout for $arch (no UEFI loader)" >"$log"; return 1; }
  production && local UNATTENDED=1
  [ -z "${UNATTENDED:-}" ] && [ "$arch" != amd64 ] && cmdline="exit=semihosting${cmdline:+ $cmdline}"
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
    trusted_roots "$(checkout_of os)" "$stage/silica-certs" >"$log" 2>&1 || { rm -rf "$stage"; return 1; }
    sys_specs+=("silica-certs=$stage/silica-certs")
    mkdir -p "$stage/silica-fonts" || { rm -rf "$stage"; return 1; }
    cp "$(checkout_of system)"/desktop/ui/fonts/*.ttf "$(checkout_of os)"/assets/fonts/*.ttf "$stage/silica-fonts/" ||
      { rm -rf "$stage"; return 1; }
    if [ -n "$(ls -A "$stage/silica-fonts" 2>/dev/null)" ]; then
      sys_specs+=("silica-fonts=$stage/silica-fonts")
    fi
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
  if [ -z "$profile_name" ]; then
    for f in "$sys"/*.wasm; do
      [ -f "$f" ] && entries+=(--ramdisk-entry "$(basename "$f" .wasm)=$f")
    done
  fi
  local drivers=$sys/drivers.list
  if [ -n "${SYSTEM_DRIVERS:-}" ]; then
    [ -z "$profile_name" ] || { echo "a production image's drivers are its own: SYSTEM_DRIVERS is for test images" >"$log"; return 1; }
    drivers=$out/drivers-$(printf '%s' "$SYSTEM_DRIVERS" | cksum | cut -d' ' -f1).list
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
  for f in ${SYSTEM_FILES:-}; do entries+=(--ramdisk-entry "$f"); done
  if [ -n "$cmdline" ]; then
    printf '%s\n' "$cmdline" >"$out/SYSTEM-CMDLINE.TXT" || return 1
    extra=("SILICA/CMDLINE.TXT=$out/SYSTEM-CMDLINE.TXT")
  fi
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
  "$t" --out "$out/$n" --sign "$(boot_seed)" --epoch "${SILICA_BOOT_EPOCH:-0}" "${img_extra[@]}" ${SYSTEM_IMAGE_ARGS:-} "$lp=$l" "SILICA/KERNEL.ELF=$k" "${entries[@]}" "${extra[@]+"${extra[@]}"}" >"$log" 2>&1 || return 1
  if [ -n "${SILICA_KEEP_RUN:-}" ]; then
    (cd "$out" && sha256sum "$n") >"$log.sha256" || return 1
  fi
  printf '%s\n' "${entries[@]}" | grep -v '^--ramdisk-entry$' | sed 's/=.*//' >"$out/$n.entries" || return 1
  { printf '%s\n' "$l" "$k"; printf '%s\n' "${entries[@]}" | grep -v '^--ramdisk-entry$' | sed 's/^[^=]*=//'; } >"$out/$n.packed" || return 1
  if [ -n "$prod_progs" ]; then cp "$prod_progs" "$out/$n.programs" && cp "$services" "$out/$n.services" || return 1; fi
  echo "$out/$n"
}

build_server_image() {
  local arch=$1 log=$2 words=${3:-} img out
  img=$(IMAGE_PROFILE=server build_system_image "$arch" "$log" "checks=${words:+ $words}") || return 1
  [ -z "$words" ] || { echo "$img"; return 0; }
  out=$(art_dir "$arch")
  [ "$img" = "$out/server.img" ] || { put "$img" "$out/server.img" && put "$img.entries" "$out/server.img.entries" && put "$img.files" "$out/server.img.files" && put "$img.programs" "$out/server.img.programs" && put "$img.services" "$out/server.img.services" && put "$img.packed" "$out/server.img.packed"; } || return 1
  core_text "$out/server.img" "$out/core-text.bin" || return 1
  echo "$out/server.img"
}

build_desktop_image() {
  local arch=$1 log=$2 words=${3:-} img out
  img=$(IMAGE_PROFILE=desktop build_system_image "$arch" "$log" "checks=${words:+ $words}") || return 1
  [ -z "$words" ] || { echo "$img"; return 0; }
  out=$(art_dir "$arch")
  [ "$img" = "$out/desktop.img" ] || { put "$img" "$out/desktop.img" && put "$img.entries" "$out/desktop.img.entries" && put "$img.files" "$out/desktop.img.files" && put "$img.programs" "$out/desktop.img.programs" && put "$img.services" "$out/desktop.img.services" && put "$img.packed" "$out/desktop.img.packed"; } || return 1
  echo "$out/desktop.img"
}

core_text() {
  local img=$1 dst=$2 f n off size flags
  local -A core=([init]=1)
  for n in $(sed -E 's/^.* program=([^ ]+).*$/\1/' "$img.services") \
    $(sed -nE 's/^.* files=([^ ]+).*$/\1/p' "$img.services" | tr ',' ' '); do core[$n]=1; done
  : >"$dst.new.$BASHPID" || return 1
  while read -r f; do
    n=$(basename "$f"); n=${n%.elf}
    case $n in kernel.stripped) ;; *) [ -n "${core[$n]:-}" ] || continue ;; esac
    while read -r off size; do
      dd if="$f" of="$dst.new.$BASHPID" oflag=append conv=notrunc iflag=skip_bytes,count_bytes skip="$off" count="$size" bs=64K status=none || return 1
    done < <(readelf -lW "$f" | awk '$1 == "LOAD" && / E / { print strtonum($2), strtonum($5) }')
  done < <(sed -n '2,$p' "$img.packed")
  mv "$dst.new.$BASHPID" "$dst"
}

system_program() {
  local arch=$1 name=$2 log=$3 sys
  if [ -n "${PIECES_ONCE:-}" ]; then sys=$(run_pieces system "$arch" "$log")/system || return 1
  else sys=$(build_system "$arch" "$log") || return 1; fi
  [ -f "$sys/$name.elf" ] || { echo "the system repository has no program named $name" >>"$log"; return 1; }
  echo "$sys/$name.elf"
}

loader_path() {
  case $1 in amd64) echo EFI/BOOT/BOOTX64.EFI ;; aarch64) echo EFI/BOOT/BOOTAA64.EFI ;; riscv64) echo EFI/BOOT/BOOTRISCV64.EFI ;; *) return 1 ;; esac
}

build_image() {
  local arch=$1 log=$2 cmdline=${3:-} k l t r out lp p
  lp=$(loader_path "$arch") || { echo "no image layout for $arch (no UEFI loader)" >"$log"; return 1; }
  [ -z "${UNATTENDED:-}" ] && [ "$arch" != amd64 ] && cmdline="exit=semihosting${cmdline:+ $cmdline}"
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
    if has_root "$arch"; then
      r=$(build_root "$arch" "$log.root") || { cat "$log.root" >"$log"; return 1; }
      root=(--ramdisk-entry "root=$r")
    fi
    t=$(build_image_tool "$log.tool") || { cat "$log.tool" >"$log"; return 1; }
    k=${k%.elf}.stripped
  fi
  out=$out/disk.img
  if [ -n "${UNIT_DIR:-}" ]; then out=$UNIT_DIR/disk.img
  elif [ -n "$cmdline" ]; then out=${RUN:-$(art_dir "$arch")}/disk-cmdline.img; fi
  mkdir -p "$(dirname "$out")" || return 1
  if [ -n "$cmdline" ]; then
    printf '%s\n' "$cmdline" >"$(dirname "$out")/CMDLINE.TXT" || return 1
    extra=("SILICA/CMDLINE.TXT=$(dirname "$out")/CMDLINE.TXT")
  fi
  [ -n "${PIECES_ONCE:-}" ] || { cp "$t" "$(dirname "$out")/silica-image" || return 1; t=$(dirname "$out")/silica-image; }
  "$t" --out "$out" --sign "$(boot_seed)" --epoch "${SILICA_BOOT_EPOCH:-0}" ${SYSTEM_IMAGE_ARGS:-} "$lp=$l" "SILICA/KERNEL.ELF=$k" \
    "${root[@]+"${root[@]}"}" "${extra[@]+"${extra[@]}"}" >"$log" 2>&1 || return 1
  { printf '%s\n' "$l" "$k"; [ ${#root[@]} = 0 ] || printf '%s\n' "${root[1]#root=}"; } >"$out.packed" || return 1
  echo "$out"
}
