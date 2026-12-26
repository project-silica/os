#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
. "$TOOLS/lib/evidence.sh"
. "$TOOLS/lib/tests.sh" || die "cannot load the guest tests"

unset SILICA_RELEASE
tier=fast arch_scope="" repo="" smoke="" old="" guests=() only=()
while [ $# -gt 0 ]; do
  case "$1" in
    --fast) tier=fast; shift ;;
    --full) tier=full; shift ;;
    --deep) tier=deep; shift ;;
    --release) tier=deep FRESH=1; export SILICA_RELEASE=1; shift ;;
    --arch)
      [ $# -ge 2 ] || die "--arch needs amd64 or all"
      case "$2" in amd64|all) arch_scope=$2 ;; *) die "unknown --arch $2 (expected amd64 or all)" ;; esac
      shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --only)
      [ $# -ge 2 ] || die "--only needs an axis (guests|aarch64|riscv64|formal|miri|loom|kani|fuzz|bench|tools)"
      case "$2" in
        guests|aarch64|riscv64|formal|miri|loom|kani|fuzz|bench|tools) only+=("$2") ;;
        *) die "unknown --only $2 (expected guests|aarch64|riscv64|formal|miri|loom|kani|fuzz|bench|tools)" ;;
      esac
      shift 2 ;;
    --fresh) FRESH=1; shift ;;
    --plan) PLAN=1; shift ;;
    --smoke) smoke=1; shift ;;
    --old) old=1; shift ;;
    --guest) [ $# -ge 2 ] || die "--guest needs a test name"; guests+=("$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
want_axis() {
  [ "${#only[@]}" -eq 0 ] && return 0
  local a
  for a in "${only[@]}"; do
    [ "$a" = "$1" ] && return 0
    if [ "$a" = formal ]; then
      case "$1" in miri|loom|kani) return 0 ;; esac
    fi
  done
  return 1
}
explicit_only() { [ "${#only[@]}" -gt 0 ]; }
if [ -z "$arch_scope" ]; then
  if explicit_only && { want_axis aarch64 || want_axis riscv64; }; then arch_scope=all
  else arch_scope=amd64; fi
fi
start=$(date +%s)
if [ "$tier" = fast ] && [ "${#guests[@]}" = 0 ]; then
  case "$repo" in
    system) [ "$SHARD_N" -lt 3 ] || SHARD_HOSTS=1 ;;
    "") [ "$SHARD_N" -lt 4 ] || SHARD_HOSTS=2 ;;
  esac
fi
new_run
RES=$RUN/results.tsv; : >"$RES"
PIECES_ONCE=1
evidence_init
[ "${#guests[@]}" = 0 ] || FRESH=1
[ "$PLAN" = 1 ] || { patch_config "${TMPDIR:-/tmp}/silica-patch.$$.toml"; PATCH_DONE=1; }

SYSTEM_TESTS=(remote remote_install boot_secret rogue_service_end remote_rogue ntp rogue_end secrets net_unplug_e1000e ntp_e1000e power console rogue_tcg rogue_amd rogue_amd_msi http
  system unconfined server_unconfined rogue rogue_net dhcp net_config http_quit entropy console_port shutdown shutdown_flush shutdown_flush_owner server_image typeahead nvme ahci net net_mac net_e1000e
  dhcp_e1000e dhcp_e1000e_slow_start http_e1000e net_recovery net_recovery_e1000e hotplug hotplug_cycle
  nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hostile_clients unstartable_driver entropy_broken_device hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces tpm volumes pkg installed installed_rollback system_update install hosted toolchain wasi xhci hda virtio_gpu virtio_gpu_venus gpu_e2e gpu_software virtio_sound input_pointer desktop udp_dns offline_loopback)
KNOWN_SYSTEM_TESTS=("${SYSTEM_TESTS[@]}")
QUIET_SYSTEM=" net_recovery net_recovery_e1000e remote hotplug_cycle svcload http_load http_load_e1000e http_restart "
SMOKE_TESTS=(system server_image recovery net_recovery rogue hostile_clients)
declare -A DECLARED_ON=()
if [ -z "$old" ]; then
  _declared=$("$TOOLS/guests.sh" --names) || die "the guest tests cannot be read: $(grep -m1 '^ERROR' <<<"$_declared")"
  while read -r _name _arches; do
    [ -n "$_name" ] && DECLARED_ON[$_name]=" ${_arches:-amd64} "
  done <<<"$_declared"
else
  [ "${#guests[@]}" -gt 0 ] || die "--old goes with --guest"
fi
is_declared() {
  [[ "${1:-}" =~ ^[A-Za-z0-9_.-]+$ ]] && [ -n "${DECLARED_ON[$1]:-}" ] || return 1
  [ -z "${2:-}" ] || [[ "${DECLARED_ON[$1]}" == *" $2 "* ]]
}
if [ -n "$smoke" ]; then
  [ "$tier" = fast ] || die "--smoke is for the fast tier"
  _small=() DECLARED_TESTS=()
  if { [ -z "$repo" ] || [ "$repo" = kernel ] || [ "$repo" = os ]; } && [ -d "$(checkout_of kernel)/kernel/arch/amd64" ] && is_declared boot_ok amd64; then
    DECLARED_TESTS+=(boot_ok)
  fi
  for _t in "${SMOKE_TESTS[@]}"; do
    if is_declared "$_t" amd64; then DECLARED_TESTS+=("$_t")
    elif [[ " ${SYSTEM_TESTS[*]} " == *[[:space:]]"$_t"[[:space:]]* ]]; then _small+=("$_t")
    else die "the small set names $_t, and no test has that name"; fi
  done
  SYSTEM_TESTS=("${_small[@]}")
elif [ -n "${SILICA_CHANGED_BASE:-}" ] && [ "$repo" = system ] && [ "$tier" = fast ] && [ "${#guests[@]}" -eq 0 ]; then
  _sdir=$(checkout_of system)
  if git -C "$_sdir" cat-file -e "$SILICA_CHANGED_BASE" 2>/dev/null; then
    _scoped=() _all=0 _moved=0
    while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      case "$_p" in
        *.md|LICENSE*) ;;
        storage/fs/*|storage/fskey/*|checks/fscheck/*|checks/fsbench/*) _scoped+=(installed install system_update) ;;
        storage/partitions/*|checks/partcheck/*) _moved=1 ;;
        storage/volumes/*|storage/volfs/*|storage/interop/*|checks/volcheck/*) _scoped+=(volumes) ;;
        pkgstore/*|storage/pkg/*|checks/pkgcheck/*) _scoped+=(pkg remote_install) ;;
        slots/*) _scoped+=(installed installed_rollback system_update install) ;;
        drivers/nvme/*|checks/blkload/*) _scoped+=(nvme nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces) ;;
        checks/blkcheck/*) _scoped+=(system ahci nvme nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces) ;;
        drivers/ahci/*) _scoped+=(ahci) ;;
        drivers/tpm2/*|checks/tpmcheck/*) _scoped+=(tpm) ;;
        drivers/e1000e/*) _scoped+=(net_e1000e dhcp_e1000e dhcp_e1000e_slow_start http_e1000e net_recovery_e1000e net_unplug_e1000e ntp_e1000e) ;;
        netd/*|inet/*|net/*) _scoped+=(net udp_dns offline_loopback net_mac dhcp net_config http http_quit net_recovery ntp rogue_net net_e1000e dhcp_e1000e http_e1000e net_recovery_e1000e net_unplug_e1000e ntp_e1000e remote remote_rogue) ;;
        httpd/*|checks/netcheck/*|checks/netload/*|checks/netfault/*|checks/tcphog/*) _scoped+=(net udp_dns offline_loopback net_mac dhcp net_config http http_quit net_recovery ntp rogue_net) ;;
        remote/*|checks/remote-rogue/*) _scoped+=(remote remote_install remote_rogue boot_secret secrets) ;;
        wasi/*|wasm/*|wasicheck/*) _scoped+=(wasi) ;;
        hosted/*|hostedcheck/*) _scoped+=(hosted) ;;
        console/*|shell/*|drivers/fbdisplay/*|drivers/virtio-console/*) _scoped+=(console console_port typeahead) ;;
        drivers/virtio-input/*) _scoped+=(console typeahead input_pointer) ;;
        drivers/xhci/*) _scoped+=(xhci) ;;
        drivers/hda/*) _scoped+=(hda) ;;
        drivers/virtio-gpu/*) _scoped+=(virtio_gpu virtio_gpu_venus) ;;
        drivers/virtio-sound/*) _scoped+=(virtio_sound) ;;
        audio/*) _scoped+=(hda virtio_sound) ;;
        input/*) _scoped+=(console typeahead xhci input_pointer) ;;
        checks/devcheck/*) _scoped+=(xhci hda virtio_gpu virtio_sound input_pointer) ;;
        tls/*) _scoped+=(wasi) ;;
        desktop/*|checks/desktopcheck/*) _scoped+=(desktop) ;;
        entropy/*|drivers/virtio-rng/*|checks/entropycheck/*) _scoped+=(entropy entropy_broken_device) ;;
        *) _all=1; break ;;
      esac
    done < <(git -C "$_sdir" diff --name-only --no-renames "$SILICA_CHANGED_BASE" HEAD)
    if [ "$_all" = 0 ] && [ $((${#_scoped[@]} + _moved)) -gt 0 ]; then
      mapfile -t SYSTEM_TESTS < <(for _t in "${_scoped[@]}"; do [ -n "$_t" ] && ! is_declared "$_t" amd64 && echo "$_t"; done | awk '!seen[$0]++')
      echo "test: impact-scoped PR guests (${#SYSTEM_TESTS[@]}): ${SYSTEM_TESTS[*]}"
    fi
  fi
fi
mapfile -t SYSTEM_TESTS < <(for _t in "${SYSTEM_TESTS[@]}"; do [ -z "$_t" ] || is_declared "$_t" amd64 || echo "$_t"; done)
PHASE=rest
unit() {
  local q=$1 id=$2 s=${2%%/*} name=${2#*/}
  is_declared "$name" "${s#*.}" && return 0
  [ "${s%%.*}" = systest ] && is_declared "systest.$name" "${s#*.}" && return 0
  shift
  if [ "$q" = quiet ]; then [ "$PHASE" != quiet ] || held "$@"
  else [ "$PHASE" != rest ] || held_bg "$@"; fi
  return 0
}

LIB=(path:os:tools/lib/common.sh path:os:tools/lib/build.sh)
NATIVE=(path:os:tools/silica-cargo.sh env:SILICA_CC env:SILICA_SYSROOT)
gin() {
  GIN=(repo+:kernel crate:os:silica-image "${LIB[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools "host:qemu-$1"
       env:SILICA_QEMU_TIMEOUT env:SILICA_FW_TIMEOUT env:SILICA_NO_KVM env:SILICA_REQUIRE_KVM)
  if has_root "$1"; then GIN+=("${NATIVE[@]}" "host:silica-$1"); fi
  [ -z "${2:-}" ] || GIN+=(repo+:system env:SILICA_SYSTEST_TIMEOUT)
}

panic_reset_unit() {
  if [ -f "$(checkout_of system)/Cargo.toml" ] && has_userspace "$1"; then gin "$1" system; fi
  unit any "inos.$1/panic_reset" "${GIN[@]}" -- run_panic_reset "$1" "inos.$1"
  gin "$1"
}

if [ -n "$repo" ]; then
  all_repos | grep -xF "$repo" >/dev/null || die "unknown repo $repo"
  [ -d "$(checkout_of "$repo")" ] || die "no checkout of $repo"
fi
in_scope() { [ -z "$repo" ] || [ "$repo" = "$1" ]; }

suite_fmt() {
  local r=$1 s="$1.fmt" log; log=$(logfile "$s" fmt)
  if cargo_run "$r" "$log" fmt --all --check; then record pass "$s" fmt
  else record fail "$s" fmt "cargo fmt --check: $(grep -m1 '^Diff in' "$log" | cut -c1-140)"; fi
}

suite_clippy() {
  local r=$1 s="$1.clippy" log; log=$(logfile "$s" clippy)
  local -a targets=(--all-targets)
  [ "$r" = system ] && targets=(--lib --tests --examples)
  if cargo_run "$r" "$log" clippy "${targets[@]}" -- -D warnings; then record pass "$s" clippy
  else record fail "$s" clippy "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  log=$(logfile "$s" docs)
  rm -rf "$(cache_of "$r")/target/doc"
  if RUSTDOCFLAGS="-D warnings" cargo_run "$r" "$log" doc --no-deps; then record pass "$s" docs
  else record fail "$s" docs "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  if [ "$r" = system ]; then
    log=$(logfile "$s" programs)
    if cargo_run system "$log" --freestanding clippy --locked --workspace --bins \
        --target amd64-projectsilica-silica -- -D warnings; then record pass "$s" programs
    else record fail "$s" programs "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  fi
}

suite_unsafe() {
  local s=unsafe log; log=$(logfile "$s" modules)
  if SILICA_WS=$WS "$TOOLS/dev" check-unsafe >"$log" 2>&1; then record pass "$s" modules
  else record fail "$s" modules "$(grep -m3 "^ERROR" "$log" | sed "s/^ERROR: check-unsafe: //" | cut -c1-140 | paste -sd" ")"; fi
}

own_files() {
  git -C "$1" ls-files --cached --others --exclude-standard 2>/dev/null | grep -vE '(^|/)vendor/'
}
suite_rules() {
  local s=rules log rule found rc=0; log=$(logfile "$s" rules)
  SILICA_WS=$WS "$TOOLS/dev" rules >"$log" 2>&1 || rc=$?
  if [ "$rc" != 0 ] && ! grep -qE "^ERROR: rules: (comments|interpreters): " "$log"; then
    record fail "$s" run "$(tail -n 1 "$log" | cut -c1-140)"
    return
  fi
  for rule in comments interpreters; do
    found=$(sed -n "s/^ERROR: rules: $rule: //p" "$log")
    if [ -z "$found" ]; then record pass "$s" "$rule"
    else record fail "$s" "$rule" "banned, $(wc -l <<<"$found") in all: $(head -n 3 <<<"$found" | cut -c1-100 | paste -sd" ")"; fi
  done
}

suite_arch_boundary() {
  local s=arch_boundary bad="" dir f
  dir=$(checkout_of kernel)
  if in_scope kernel && [ -d "$dir/kernel-core/src" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad kernel/$f"
    done < <(cd "$dir" && git ls-files --cached --others --exclude-standard \
      kernel-core/src abi/src formats/src accel/src 2>/dev/null | grep -E '\.rs$' |
      grep -vE '^formats/src/elf\.rs$|^accel/src/arch/' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  dir=$(checkout_of idl)
  if in_scope idl && [ -d "$dir" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad idl/$f"
    done < <(cd "$dir" && own_files "$dir" | grep -E '\.rs$' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  dir=$(checkout_of system)
  if in_scope system && [ -d "$dir" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad system/$f"
    done < <(cd "$dir" && own_files "$dir" | grep -E '\.rs$' |
      grep -vE '(^|/)arch/|^drivers/framework/src/dma\.rs$|^drivers/virtio-rogue/src/main\.rs$' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  if [ -z "$bad" ]; then record pass "$s" boundary
  else record fail "$s" boundary "target_arch outside HAL/arch allowlist:$bad"; fi
}

suite_hosted_non_posix() {
  local s=hosted_non_posix dir exported declared differ banned
  dir=$(checkout_of system)
  [ -d "$dir/hosted/src" ] || return 0
  exported=$(cd "$dir" && own_files "$dir" | grep -E '^hosted/src/.*\.rs$' | xargs -r cat |
    sed 's|//.*||' | grep -A2 no_mangle | grep -oE 'extern[[:space:]]+"C"[[:space:]]+fn[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(' |
    sed -E 's/[[:space:]]*\($//; s/.*[[:space:]]//' | sort -u)
  declared=$(sed -E 's|/\*.*\*/||; /\/\*/,/\*\//d' "$dir/hosted/include/silica.h" |
    grep -vE '^[[:space:]]*#' | grep -oE '^[A-Za-z_][^(]*\(' | sed -E 's/[[:space:]]*\($//; s/.*[^A-Za-z0-9_]//' | sort -u)
  differ=$(comm -3 <(echo "$exported") <(echo "$declared") | tr -s '\t\n' ' ')
  banned=$(grep -xE '(silica_)?(fork|vfork|execve|execv|execl|kill|sigaction|signal|chmod|chown|setuid|setgid|chroot|mount|umount|ptrace|mknod|symlink|link)' <<<"$declared" | tr '\n' ' ')
  if [ -z "$exported" ]; then
    record fail "$s" symbols "found no exported extern \"C\" function in system/hosted/src"
  elif [ -n "$banned" ]; then
    record fail "$s" symbols "banned POSIX function(s) in silica.h: $banned"
  elif [ -n "$differ" ]; then
    record fail "$s" symbols "silica.h and what system/hosted exports differ: $differ"
  else
    record pass "$s" symbols
  fi
}

host_tests() {
  local r=$1 n=$2 d=$3 s="$1.host" log rc got
  log=$(logfile "$s" "$d")
  cargo_run "$r" "$log" test -p "$n" --no-fail-fast; rc=$?
  got=$(parse_cargo_tests "$d" "$log")
  if [ -n "$got" ]; then
    while IFS=$'\t' read -r st id why; do
      case "$st" in ignored) st=skip ;; esac
      record "$st" "$s" "$id" "$why"
    done <<<"$got"
  fi
  if [ $rc != 0 ] && ! grep -q $'^fail\t' <<<"$got"; then
    record fail "$s" "$d" "cargo test failed: $(first_error "$log")"
  fi
}
suite_host() {
  local r=$1 n d def
  while IFS=$'\t' read -r n d def; do
    [ "$def" = 1 ] || continue
    host_tests "$r" "$n" "$d"
    [ "$n" = silica-accel ] && [ "$(uname -m)" = x86_64 ] || continue
    if grep -qw avx2 /proc/cpuinfo; then
      CARGO_ENV=(RUSTFLAGS=-Ctarget-cpu=x86-64-v3); host_tests "$r" "$n" "$d.shipped"; CARGO_ENV=()
    else record skip "$r.host" "$d.shipped" "this processor has no AVX2"; fi
  done < <(packages "$r")
}

suite_builds() {
  local p=${1:-} scope=${2:-amd64} s=kernel.build${1:+.$1} a log
  local arches=(amd64) loader_arches=(amd64)
  if [ "$scope" = all ]; then
    arches=(amd64 aarch64 riscv64)
    loader_arches=("${arches[@]}")
  fi
  for a in "${arches[@]}"; do
    log=$(logfile "$s" "$a")
    if IMAGE_PROFILE=$p build_kernel "$a" "$log" >/dev/null; then record pass "$s" "$a"
    else record fail "$s" "$a" "build failed: $(first_error "$log")"; fi
  done
  for a in "${loader_arches[@]}"; do
    log=$(logfile "$s" "loader.$a")
    if IMAGE_PROFILE=$p build_loader "$log" "$a" >/dev/null; then record pass "$s" "loader.$a"
    else record fail "$s" "loader.$a" "build failed: $(first_error "$log")"; fi
  done
}

inos_machine() {
  local o
  INOS_QEMU=() INOS_QUIET=any INOS_NAMED=""
  for o in $3; do
    case "$o" in
      smp=*) INOS_QEMU+=(--smp "${o#smp=}"); INOS_NAMED=1 ;;
      mem=*) INOS_QEMU+=(--mem "${o#mem=}"); INOS_NAMED=1 ;;
      progress) INOS_QEMU+=(--timeout 1800 --quiet 60) ;;
      quiet) INOS_QUIET=quiet ;;
      mce) INOS_QEMU+=(--on 'MACHINE CHECK READY=mce 1 1 0xb100000000000000 0x5 0 0') ;;
      nmi) INOS_QEMU+=(--on 'NMI READY=nmi') ;;
      *) record fail "inos.$1" "$2" "unknown option $o in $4"; return 1 ;;
    esac
  done
}
inos_on() {
  local a=$1 s=$2 t=$3 rc
  INOS_LABEL=$4; shift 4; INOS_QEMU=("$@")
  [ "$INOS_LABEL" != "$t" ] || INOS_LABEL=""
  run_inos "$a" "$s" "$t"; rc=$?
  INOS_QEMU=() INOS_LABEL=""
  return $rc
}
inos_manifest() {
  local a=$1 manifest name missing=""
  manifest="$(checkout_of kernel)/tests/inos-$a.txt"
  for name in $(awk -v arch="$(backend_arch "$a")" '/^const TESTS/ { on = 1 } on && /^\];/ { exit }
      on && /#\[cfg\(target_arch = "/ { only = $0; sub(/.*target_arch = "/, "", only); sub(/".*/, "", only); next }
      on { if (only == "" || only == arch) print; only = "" }' "$(checkout_of kernel)/roottest/src/main.rs" | grep -o '("[a-z0-9_]*",' | tr -d '(",'); do
    awk -v t="$name" '$1 == t { found = 1 } END { exit !found }' "$manifest" || missing="$missing $name"
  done
  if [ -n "$missing" ]; then record fail "inos.$a" manifest "roottest has tests tests/inos-$a.txt does not list, so they never run:$missing"
  else record pass "inos.$a" manifest; fi
}

suite_inos() {
  local a=$1 t opts manifest
  manifest="$(checkout_of kernel)/tests/inos-$a.txt"
  gin "$a"
  unit any "inos.$a/boot_ok" "${GIN[@]}" -- run_inos "$a" "inos.$a" boot_ok
  [ ! -f "$manifest" ] || [ "$PHASE" != rest ] || held "inos.$a/manifest" path:kernel:roottest/src/main.rs "path:kernel:tests/inos-$a.txt" -- inos_manifest "$a"
  if [ "$tier" != fast ] && [ -f "$manifest" ]; then
    while read -r t opts; do
      case "$t" in ""|"#"*|boot_ok) continue ;; esac
      [ "$PHASE" = rest ] || case " $opts " in *" quiet "*) ;; *) continue ;; esac
      inos_machine "$a" "$t" "$opts" "$manifest" || continue
      unit "$INOS_QUIET" "inos.$a/$t" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$t" "$t" "${INOS_QEMU[@]+"${INOS_QEMU[@]}"}"
      [ -n "$INOS_NAMED" ] || unit "$INOS_QUIET" "inos.$a/$t.smp4" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$t" "$t.smp4" --smp 4
    done <"$manifest"
    INOS_QEMU=()
  fi
}

suite_cpu_models() {
  local only=${1:-} base=EPYC,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1 intel=Haswell-noTSX,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1 label a model want
  while IFS='|' read -r label a model want; do
    [ -z "$only" ] || [ "$only" = "$label" ] || continue
    case "$a" in
      aarch64) [ "$arch_scope" = all ] && command -v qemu-system-aarch64 >/dev/null || continue ;;
      riscv64) [ "$arch_scope" = all ] && [ -n "$have_riscv64" ] || continue ;;
    esac
    gin "$a"
    unit any "inos.$a/$label" "${GIN[@]}" -- run_cpu "$a" "inos.$a" "$label" "$model" "$want"
  done <<EOF
cpu.baseline|amd64|$base|
cpu.armv8_0|aarch64|cortex-a72|
cpu.no_sstc|riscv64|rv64,sstc=off,svpbmt=off|
cpu.no_sv48|riscv64|max,sv48=off|ERROR: loader: this processor has no Sv48 page tables, which Silica requires
cpu.vectors|riscv64|max,vlen=512|fpu: with vectors of 512 bits
cpu.vectors_too_long|riscv64|max,vlen=1024|fpu: without vectors
cpu.no_avx|amd64|$base,-avx,-avx2,-fma,-f16c|ERROR: loader: this processor lacks AVX (AMD64 v3), which Silica requires
cpu.no_nx|amd64|$base,-nx|ERROR: loader: this processor lacks NX (no-execute pages), which Silica requires
cpu.meltdown|amd64|$intel|ERROR: kernel: this processor is affected by Meltdown
cpu.no_rng|amd64|$base,-rdrand,-rdseed|ERROR: kernel: the loader found no source of randomness it trusts
EOF
  if [ -z "$only" ] || [ "$only" = cpu.hotplug_slots ]; then
    gin amd64
    unit any inos.amd64/cpu.hotplug_slots "${GIN[@]}" -- inos_on amd64 inos.amd64 smp_run cpu.hotplug_slots --smp 4 --maxcpus 8
  fi
  if [ "$arch_scope" = all ] && [ -n "$have_riscv64" ]; then
    gin riscv64
    while read -r label model want; do
      [ -z "$only" ] || [ "$only" = "$label" ] || continue
      unit any "inos.riscv64/$label" "${GIN[@]}" -- inos_on riscv64 inos.riscv64 "$model" "$label" --smp 2 $want
    done <<EOF
cpu.messages irq
cpu.plic irq --plic
cpu.plic_follow irq_follow --plic
EOF
  fi
}

suite_systest() {
  local only=${1:-} label model features
  gin amd64 system
  [ -n "$only" ] && [ "$only" != systest ] || unit any systest.amd64/systest "${GIN[@]}" -- run_systest amd64 systest.amd64
  while IFS='|' read -r label model features; do
    [ -z "$only" ] || [ "$only" = "systest.$label" ] || continue
    unit any "systest.amd64/$label" "${GIN[@]}" -- run_systest amd64 systest.amd64 "$label" "$model" "$features"
  done <<EOF
no_sha|max,-sha-ni|Features(6)
no_clmul|max,-pclmulqdq|Features(1)
no_aes|max,-aes|Features(3)
EOF
}

suite_matrix() {
  local only=${1:-} c m phase
  gin amd64
  want() { [ -z "$only" ] || [ "$only" = "$1" ]; }
  for c in 1 2 8 64; do
    phase=any
    [ "$c" != 64 ] || phase=quiet
    for m in 256 16384; do
      want "boot_ok.smp$c.mem$m" && unit "$phase" "inos.amd64/boot_ok.smp$c.mem$m" "${GIN[@]}" -- inos_on amd64 inos.amd64 boot_ok "boot_ok.smp$c.mem$m" --smp "$c" --mem "$m"
    done
  done
  [ -n "$only" ] && [[ $only != cpu.* ]] || suite_cpu_models "$only"
  if [ -z "$only" ]; then
    unit any inos.amd64/panic_backtrace "${GIN[@]}" -- run_panic amd64 inos.amd64
    panic_reset_unit amd64
    unit any inos.amd64/null_object_faults "${GIN[@]}" -- run_panic amd64 inos.amd64 null
    unit any inos.amd64/stall_named "${GIN[@]}" -- run_panic amd64 inos.amd64 park
    unit any inos.amd64/panic_screen "${GIN[@]}" crate:os:silica-host -- run_panic_screen amd64 inos.amd64
  fi
  local e=inos.amd64 boot='EFI/BOOT/BOOTX64.EFI=$L'
  boot_error() { local label=$1; shift; want "$label" || return 0; unit any "$e/$label" "${GIN[@]}" -- run_boot_error amd64 $e "$label" "$@"; }
  boot_error error.no_kernel 'ERROR: loader: SILICA\KERNEL.ELF not found' "$boot"
  boot_error error.kernel_not_elf 'ERROR: loader: SILICA\KERNEL.ELF is not an amd64 ELF image' "$boot" 'SILICA/KERNEL.ELF=$L'
  boot_error error.kernel_not_ours 'ERROR: loader: kernel image is not position-independent at the kernel base' "$boot" 'SILICA/KERNEL.ELF=$R'
  boot_error error.no_ramdisk 'ERROR: kernel: no root task' "$boot" 'SILICA/KERNEL.ELF=$K'
  boot_error error.no_root_entry 'ERROR: kernel: no root task' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'other=$R'
  boot_error error.root_not_elf 'ERROR: kernel: cannot start the root task: Image(NotElf)' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'root=$L'
  local good="$boot SILICA/KERNEL.ELF=\$K --ramdisk-entry root=\$R"
  boot_error error.unsigned 'ERROR: loader: the boot volume has no boot signature of this loader'"'"'s format' $good --no-sign
  boot_error error.other_signer 'ERROR: loader: the boot signature is not by this loader'"'"'s keys' $good --sign '$S'
  boot_error error.kernel_replaced 'ERROR: loader: the kernel image is not the one that was signed' $good --unsigned 'SILICA/KERNEL.ELF=$R'
  boot_error error.archive_replaced 'ERROR: loader: the boot archive is not the one that was signed' $good --unsigned 'SILICA/RAMDISK.IMG=$R'
  boot_error error.cmdline_replaced 'ERROR: loader: the command line is not the one that was signed' $good --unsigned 'SILICA/CMDLINE.TXT=$C'
  want error.older_epoch && unit any "$e/error.older_epoch" "${GIN[@]}" -- run_boot_rollback amd64 $e
  boot_error error.archive_damaged 'ERROR: kernel: no root task: the boot archive is refused: its checksum does not match: it is damaged' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'root=$R' --damage-ramdisk 100
}

suite_arch_entry() {
  local a=$1 s="entry.$1" v log img
  log=$(logfile "$s" build)
  img=$(build_image "$a" "$log") || { record fail "$s" build "image build failed: $(first_error "$log")"; return; }
  record pass "$s" build
  for v in el1 el2; do
    log=$(logfile "$s" "$v")
    local -a at=(); [ "$v" = el2 ] && at=(--el2)
    "$TOOLS/qemu.sh" --arch "$a" --image "$img" --serial "$log.serial" --timeout 60 "${at[@]+"${at[@]}"}" >"$log" 2>&1
    if grep -aq "^silica: $a" "$log.serial" && ! grep -aq PANIC "$log.serial"; then record pass "$s" "$v"
    else record fail "$s" "$v" "no kernel report line, or a panic (serial: $log.serial)"; fi
  done
  return 0
}

suite_required_arch() {
  local a=$1
  [ ! -d "$(checkout_of kernel)/kernel/arch/$a" ] || return 0
  suite_inos "$a"
}

suite_kani() {
  local s=kernel.kani log dir; dir=$(checkout_of kernel); log=$(logfile "$s" kani)
  if ! command -v cargo-kani >/dev/null 2>&1; then
    record fail "$s" kani "Kani is not installed (cargo install --locked kani-verifier && cargo kani setup)"
    return 0
  fi
  (cd "$dir" && timeout 1800 cargo kani -p kernel-core --output-format terse) >"$log" 2>&1
  local n; n=$(grep -c 'VERIFICATION:- SUCCESSFUL' "$log")
  if grep -q '^Complete - [0-9]* successfully verified harnesses, 0 failures' "$log"; then record pass "$s" "proofs ($n)"
  else record fail "$s" proofs "a proof failed or did not finish (log: $log)"; fi
  return 0
}

suite_kani_build() {
  local s=kernel.kani log dir; dir=$(checkout_of kernel); log=$(logfile "$s" build)
  if ! command -v cargo-kani >/dev/null 2>&1; then
    record fail "$s" build "Kani is not installed (cargo install --locked kani-verifier && cargo kani setup)"
    return 0
  fi
  if (cd "$dir" && timeout 600 cargo kani -p kernel-core --only-codegen) >"$log" 2>&1; then record pass "$s" build
  else record fail "$s" build "the proofs do not build: $(first_error "$log")"; fi
  return 0
}

suite_size() {
  local s=size log; log=$(logfile "$s" size)
  "$TOOLS/size.sh" >"$log" 2>&1
  local rc=$? n=0
  while IFS= read -r l; do record fail "$s" "${l#ERROR: size: }" ""; n=$((n + 1)); done < <(grep '^ERROR:' "$log")
  if [ $rc != 0 ] && [ $n = 0 ]; then record fail "$s" size "size.sh failed (log: $log)"; fi
  [ $rc = 0 ] && record pass "$s" size
}

suite_tools() {
  local s=os.tools t
  local -a in
  for t in "$(checkout_of os)"/tools/tests/*.sh; do
    [ -f "$t" ] || continue
    in=(path:os:tools path:os:host-tools/src path:os:bench crate:os:silica-image)
    case "${t##*/}" in
      repro_real.sh) in+=(repo:os repo+:system repo+:kernel host:qemu-amd64 host:qemu-aarch64) ;;
    esac
    held_bg "$s/$(basename "$t")" "${in[@]}" -- tool_test "$(basename "$t")"
  done
}
tool_test() { (unset SILICA_RELEASE SILICA_EVIDENCE SILICA_FRESH; run_named os "tools/tests/$1" os.tools >/dev/null); }

miri_error() {
  local l; l=$(grep -m1 -E "Undefined Behavior|memory leaked|unsupported operation|panicked|^miri: ended" "$1" | cut -c1-160)
  if [ -n "$l" ]; then echo "$l"; else first_error "$1"; fi
}

suite_miri() {
  local s=kernel.miri log vend c tc sys got rc st id why
  log=$(logfile "$s" setup); vend=$(merged_vendor kernel); c=$(cache_of kernel)
  mkdir -p "$c/cargo-home" "$c/xdg" "$c/miri-setup"
  printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "%s"\n' "$vend" >"$c/cargo-home/config.toml"
  tc=$(nightly)
  sys=$(cd "$c/miri-setup" && env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" \
    ${tc:+RUSTUP_TOOLCHAIN="$tc"} cargo miri setup --print-sysroot 2>"$log" | tail -n 1)
  if [ "${sys#/}" = "$sys" ]; then
    record fail "$s" setup "miri sysroot setup failed: $(first_error "$log")"; return
  fi
  log=$(logfile "$s" kernel-core)
  CARGO_ENV=(CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"})
  cargo_run kernel "$log.build" miri test -p kernel-core --no-run; rc=$?
  CARGO_ENV=()
  local runner jobs dir=$RUN/miri
  runner=${SILICA_MIRI_RUNNER:-$(env ${tc:+RUSTUP_TOOLCHAIN="$tc"} rustup which cargo-miri 2>/dev/null)}
  mkdir -p "$dir"; : >"$log"
  if [ $rc = 0 ] && [ -x "$runner" ]; then
    jobs=${SILICA_MIRI_JOBS:-$(( $(nproc) > 4 ? $(nproc) / 2 : 2 ))}
    sed -n 's/^ *Executable \(.*\) (\(.*\))$/\1\t\2/p' "$log.build" | while IFS=$'\t' read -r kind exe; do
      env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"} \
        "$runner" runner "$exe" --list 2>/dev/null | sed -n 's/: test$//p' | while read -r name; do printf '%s\t%s\t%s\n' "$kind" "$exe" "$name"; done
    done | awk -v k="$SHARD_K" -v n="$SHARD_N" 'NR % n == k % n' >"$dir/tests"
    local times; times=$(ev_dir kernel.miri.times)/batches; mkdir -p "$(dirname "$times")"; [ -f "$times" ] || : >"$times"
    awk -F'\t' -v jobs="$jobs" -v map="$dir/map" '
      FILENAME == ARGV[1] { took[$1] = $2; next }
      {
        k = $1 "\t" $2
        if (!(k in seen_k)) { seen_k[k] = 1; keys[++nk] = k; kind_of[k] = $1; exe_of[k] = $2 }
        cnt[k]++
        test_of[k, cnt[k]] = $3
      }
      END {
        bid = 0
        for (ki = 1; ki <= nk; ki++) {
          k = keys[ki]; n = cnt[k]
          bsz = int((n + jobs - 1) / jobs)
          if (bsz < 4) bsz = 4
          nb = int((n + bsz - 1) / bsz)
          for (b = 0; b < nb; b++) {
            bid++
            bkey = kind_of[k] "#" b "/" nb
            names = ""; bc = 0
            for (i = b + 1; i <= n; i += nb) {
              t = test_of[k, i]
              names = (names == "" ? t : names "\t" t)
              bc++
              printf "%s\t%s\t%s\t%d\n", kind_of[k], exe_of[k], t, bid >map
            }
            w = (bkey in took) ? took[bkey] : (10000 + bc)
            printf "%d\t%d\t%s\t%s\t%s\t%s\n", w, bid, bkey, kind_of[k], exe_of[k], names
          }
        }
        close(map)
      }
    ' "$times" "$dir/tests" | sort -t$'\t' -k1,1nr -k2,2n | cut -f2- | tr '\n' '\0' |
      xargs -0 -P "$jobs" -I{} env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"} \
        bash -c '
          IFS=$(printf "\t") read -r bid bkey kind exe rest <<<"$1"
          IFS=$(printf "\t") read -r -a names <<<"$rest"
          "$2" runner "$exe" --exact "${names[@]}" >"$3/b.$bid.out" 2>&1; rc=$?
          case $rc in
            0|101) ;;
            *) printf "\nmiri: ended with exit %s in: %s\n" "$rc" "$(grep "^test " "$3/b.$bid.out" | tail -n 1)" >>"$3/b.$bid.out" ;;
          esac
          printf "%s\t%s\n" "$bkey" "$SECONDS" >"$3/b.$bid.time"
        ' _ {} "$runner" "$dir"
    cat "$dir"/b.*.time >"$times.new" 2>/dev/null && mv "$times.new" "$times"
    awk -F'\t' -v d="$dir" '
      {
        if ($1 != last) { printf "     Running %s (%s)\n", $1, $2; last = $1 }
        bid = $4
        if (!(bid in loaded)) {
          loaded[bid] = 1
          f = d "/b." bid ".out"
          while ((getline l < f) > 0) {
            print l
            if (index(l, "test ") == 1) {
              t = substr(l, 6); p = index(t, " ... ")
              if (p > 0) {
                nm = substr(t, 1, p - 1); sub(/ - should panic$/, "", nm)
                seen[bid SUBSEP nm] = 1
              }
            }
          }
          close(f)
        }
        if (!((bid SUBSEP $3) in seen)) printf "test %s ... FAILED\n", $3
      }
    ' "$dir/map" >"$log"
    grep -q '^test .* \.\.\. FAILED' "$log" && rc=1
  fi
  got=$(parse_cargo_tests kernel-core "$log")
  if [ -z "$got" ]; then
    record fail "$s" kernel-core "no Miri test ran: $(first_error "$log.build") (runner: ${runner:-none})"; return
  fi
  if [ -n "$got" ]; then
    while IFS=$'\t' read -r st id why; do
      case "$st" in ignored) st=skip ;; fail) why=$(miri_error "$log") ;; esac
      record "$st" "$s" "$id" "$why"
    done <<<"$got"
  fi
  if [ $rc != 0 ] && ! grep -q $'^fail\t' <<<"$got"; then
    record fail "$s" kernel-core "miri failed: $(miri_error "$log")"
  fi
}

suite_loom() {
  local s=kernel.loom n d def log plain withloom id name models=0
  while IFS=$'\t' read -r n d def; do
    [ "$def" = 1 ] || continue
    log=$(logfile "$s" "$d.plain")
    cargo_run kernel "$log" test -p "$n" -- --list || continue
    plain=$(parse_cargo_list "$d" "$log")
    log=$(logfile "$s" "$d")
    CARGO_ENV=(RUSTFLAGS="--cfg loom" ${LOOM_MAX_PREEMPTIONS:+LOOM_MAX_PREEMPTIONS="$LOOM_MAX_PREEMPTIONS"}
      ${LOOM_MAX_BRANCHES:+LOOM_MAX_BRANCHES="$LOOM_MAX_BRANCHES"})
    if ! cargo_run kernel "$log" test --release -p "$n" -- --list; then
      CARGO_ENV=()
      record fail "$s" "$d" "build failed under cfg(loom): $(first_error "$log")"; continue
    fi
    withloom=$(parse_cargo_list "$d" "$log")
    TEST_ARGS=(--release)
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      case "$id" in */doc::*) continue ;; esac
      grep -qxF -- "$id" <<<"$plain" && continue
      models=$((models + 1))
      name=$(printf '%s' "${id#*::}" | sed 's/::/./g' | tr -c 'A-Za-z0-9_.\n-' '_')
      run_named kernel "$id" "$s.$name" >/dev/null
    done <<<"$withloom"
    TEST_ARGS=(); CARGO_ENV=()
  done < <(packages kernel)
  if [ "$models" = 0 ] && ! grep -q "^fail"$'\t'"$s"$'\t' "$RES"; then
    record fail "$s" models "no loom models"
  fi
}

suite_fuzz_target() {
  [ -x "$TOOLS/fuzz.sh" ] || return 0
  local id=$1 s=fuzz log l why rest rc n=0
  log=$(logfile "$s" "$id")
  "$TOOLS/fuzz.sh" --target "$id" --time "${SILICA_FUZZ_TIME:-600}" >"$log" 2>&1; rc=$?
  while IFS= read -r l; do
    case "$l" in
      "fuzz: "*": ok "*) rest=${l#fuzz: }; record pass "$s" "${rest%%: ok *}"; n=$((n + 1)) ;;
      "ERROR: fuzz: "*)
        rest=${l#ERROR: fuzz: }; id=${rest%%: *}; why=${rest#*: }
        case "$id" in *::*) ;; *) id=run; why=$rest ;; esac
        record fail "$s" "$id" "$why"; n=$((n + 1)) ;;
    esac
  done <"$log"
  if [ $rc != 0 ] && [ $n = 0 ]; then record fail "$s" "$id" "fuzz.sh failed (log: $log)"; fi
}

schedule_fuzz() {
  [ -x "$TOOLS/fuzz.sh" ] || return 0
  local r id cpath cdir fuzz_rel pkg slug o
  local -a fin
  declare -A pkg_by_dir=()
  for r in $(all_repos); do
    in_scope "$r" || continue
    [ -d "$(checkout_of "$r")" ] || continue
    if [ -f "$(checkout_of "$r")/Cargo.toml" ]; then
      while IFS=$'\t' read -r pkg cdir _; do
        [ -n "$pkg" ] && pkg_by_dir["$r:$cdir"]=$pkg
      done < <(packages "$r")
    fi
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      cpath=${id%%::*}
      if [ "$cpath" = "$r" ]; then cdir=.; fuzz_rel=fuzz
      else cdir=${cpath#"$r"/}; fuzz_rel=$cdir/fuzz; fi
      fin=("${LIB[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools "path:$r:$fuzz_rel" "time:${SILICA_FUZZ_TIME:-600}" env:SILICA_FUZZ_UNIT_TIMEOUT)
      pkg=${pkg_by_dir["$r:$cdir"]:-}
      if [ -n "$pkg" ]; then
        fin+=("crate:$r:$pkg")
        for o in $(repo_deps "$r"); do fin+=("repo:$o"); done
      else
        fin+=("repo+:$r")
      fi
      slug=$(printf '%s' "$id" | tr '/:' '__')
      held_bg "fuzz.$slug" "${fin[@]}" -- suite_fuzz_target "$id"
    done < <("$TOOLS/fuzz.sh" --list --repo "$r" 2>/dev/null)
  done
}

suite_bench() {
  in_scope kernel || return 0
  if [ "$PLAN" = 1 ]; then
    printf 'plan\tbench/run\t- benchmark driver\n' >>"$RUN/units.tsv"
    return 0
  fi
  local s=bench log l rest id rc n=0
  local -a args=()
  [ "$FRESH" != 1 ] || args=(--fresh)
  if [ "${SILICA_BENCH_TIMED:-0}" != 1 ] && command -v loginctl >/dev/null; then
    local _s
    for _s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }'); do
      [ "$(loginctl show-session "$_s" -p Active --value 2>/dev/null)" = yes ] || continue
      case "$(loginctl show-session "$_s" -p Type --value 2>/dev/null)" in
        wayland|x11)
          if [ -n "${SILICA_RELEASE:-}" ]; then
            record fail "$s" timed "refusing to downgrade --deep benchmarks to --only insns while declaring a release on an active desktop session; run on a headless host or with SILICA_BENCH_TIMED=1"
            return 1
          fi
          args+=(--only insns); break ;;
      esac
    done
  fi
  log=$(logfile "$s" run)
  "$TOOLS/bench.sh" "${args[@]+"${args[@]}"}" >"$log" 2>&1; rc=$?
  while IFS= read -r l; do
    case "$l" in
      "bench: "*": silica "*) rest=${l#bench: }; record pass "$s" "${rest%%: *}"; n=$((n + 1)) ;;
      "SKIP: bench: "*) rest=${l#SKIP: bench: }; record skip "$s" "${rest%%: *}" "${rest#*: }"; n=$((n + 1)) ;;
      "OPEN: bench: "*) rest=${l#OPEN: bench: }; record skip "$s" "${rest%%: *}" "open gap: ${rest#*: }"; n=$((n + 1)) ;;
      "ERROR: bench::"*) rest=${l#ERROR: bench::}; record fail "$s" "${rest%%: *}" "${rest#*: }"; n=$((n + 1)) ;;
    esac
  done <"$log"
  if [ $rc != 0 ] && ! grep -q "^fail"$'\t'"$s"$'\t' "$RES"; then record fail "$s" run "bench.sh exited $rc (log: $log)"; fi
}

uses_host_tools() {
  local seen=" " todo=("$1") f body w
  while [ ${#todo[@]} -gt 0 ]; do
    f=${todo[0]}; todo=("${todo[@]:1}")
    case "$seen" in *" $f "*) continue ;; esac
    seen="$seen$f "
    body=$(declare -f "$f") || continue
    [[ ${body#*\{} == *host_tool* ]] && return 0
    for w in $(grep -oE '\brun_[a-z0-9_]+' <<<"$body" | sort -u); do
      [ "$w" != "$f" ] && declare -F "$w" >/dev/null && todo+=("$w")
    done
  done
  return 1
}

system_test() {
  local t=$1 a=${2:-amd64} q=any
  local -a host=()
  gin "$a" system
  case "$QUIET_SYSTEM" in *" $t "*) q=quiet ;; esac
  case "$t" in faults.*) ;; *) uses_host_tools "run_$t" && host=(crate:os:silica-host) ;; esac
  case "$t" in
    toolchain) host+=("file:$WS/mlibc/tests/silica" "file:$WS/llvm-project/silica/cmake" env:SILICA_CXX repo+:idl
                     path:os:host-tools/src/pkgmake.rs path:os:host-tools/src/sdk.rs) ;;
    gpu_e2e|gpu_software) host+=("file:$WS/target/gpu-dist") ;;
  esac
  case "$t" in
    faults.*) unit any "system.$a/$t" "${GIN[@]}" -- run_faults "$a" "system.$a" "${t#faults.}" ;;
    *) unit "$q" "system.$a/$t" "${GIN[@]}" "${host[@]+"${host[@]}"}" -- "run_$t" "$a" "system.$a" ;;
  esac
}
FAULT_DRIVERS=(virtio-blk nvme nvme_one_vector nvme_4k nvme_namespaces virtio-net e1000e)
repo_units() {
  local r=$1
  local -a lint=()
  if [ "$r" = system ]; then lint=("${NATIVE[@]}" host:silica-amd64); fi
  held "$r.fmt" "repo:$r" "${LIB[@]}" -- suite_fmt "$r"
  held "$r.clippy" "repo+:$r" "${LIB[@]}" "${lint[@]}" -- suite_clippy "$r"
  held "$r.host" "repo+:$r" "${LIB[@]}" -- suite_host "$r"
}
have_kernel=""; [ -d "$(checkout_of kernel)/kernel/arch/amd64" ] && have_kernel=1
have_system=""; [ -f "$(checkout_of system)/Cargo.toml" ] && have_system=1
have_aarch64=""; [ -d "$(checkout_of kernel)/kernel/arch/aarch64" ] && have_aarch64=1
have_riscv64=""; [ -d "$(checkout_of kernel)/kernel/arch/riscv64" ] && have_riscv64=1
guests() {
  local t
  if want_axis guests; then
    if { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
      suite_inos amd64
      [ "$tier" != fast ] && suite_matrix
    fi
    if { in_scope kernel || in_scope os || in_scope system; } && [ -n "$have_system" ]; then
      for t in "${SYSTEM_TESTS[@]}"; do system_test "$t"; done
      if [ "$tier" != fast ]; then
        for t in "${FAULT_DRIVERS[@]}"; do system_test "faults.$t"; done
        system_test desktop_virtio
        system_test browser_foundations
        system_test svcload
        system_test http_load
        system_test http_load_e1000e
        system_test interop
        system_test watchdog
        system_test idle
        system_test http_restart
        suite_systest
      fi
    fi
  fi
  if want_axis aarch64 && [ "$arch_scope" = all ] && { [ "$tier" != fast ] || explicit_only; }; then
    if { in_scope kernel || in_scope os || in_scope system; } && [ -n "$have_system" ] && has_userspace aarch64; then
      gin aarch64 system
      unit any system.aarch64/system "${GIN[@]}" -- run_system aarch64 system.aarch64
      unit any systest.aarch64/systest "${GIN[@]}" -- run_systest aarch64 systest.aarch64
      unit any system.aarch64/nvme "${GIN[@]}" -- run_nvme aarch64 system.aarch64
      system_test rogue_smmuv3 aarch64
      system_test hosted aarch64
      system_test toolchain aarch64
      unit any system.aarch64/wasi "${GIN[@]}" -- run_wasi aarch64 system.aarch64
    fi
    if { in_scope kernel || in_scope os; } && [ -n "$have_aarch64" ]; then
      gin aarch64
      unit any entry.aarch64/entry "${GIN[@]}" -- suite_arch_entry aarch64
      unit any inos.aarch64/panic_backtrace "${GIN[@]}" -- run_panic aarch64 inos.aarch64
      panic_reset_unit aarch64
      unit any inos.aarch64/panic_backtrace_secondary "${GIN[@]}" -- run_panic aarch64 inos.aarch64 secondary
      unit any inos.aarch64/null_object_faults "${GIN[@]}" -- run_panic aarch64 inos.aarch64 null
      suite_inos aarch64
    fi
    suite_required_arch aarch64
  fi
  if want_axis riscv64 && [ "$arch_scope" = all ] && { [ "$tier" != fast ] || explicit_only; } && { in_scope kernel || in_scope system || in_scope os; }; then
    if [ -n "$have_riscv64" ]; then
      gin riscv64
      unit any system.riscv64/system "${GIN[@]}" -- run_system riscv64 system.riscv64
      system_test rogue_riscv riscv64
      system_test rogue_riscv_msi riscv64
      unit any inos.riscv64/panic_backtrace "${GIN[@]}" -- run_panic riscv64 inos.riscv64
      unit any inos.riscv64/panic_backtrace_secondary "${GIN[@]}" -- run_panic riscv64 inos.riscv64 secondary
      unit any inos.riscv64/null_object_faults "${GIN[@]}" -- run_panic riscv64 inos.riscv64 null
      suite_inos riscv64
    fi
    suite_required_arch riscv64
  fi
}

declared_guests() {
  local rc=0
  local -a args=(--into "$RUN")
  [ "${#DECLARED_ON[@]}" -gt 0 ] && [ "$SHARD_K" -gt "$SHARD_HOSTS" ] || return 0
  [ "$FRESH" != 1 ] || args+=(--fresh)
  [ "$PLAN" != 1 ] || args+=(--plan)
  [ "$tier" = fast ] || args+=(--nightly)
  SILICA_SHARD=$((SHARD_K - SHARD_HOSTS))/$((SHARD_N - SHARD_HOSTS)) "$TOOLS/guests.sh" "${args[@]}" "$@" || rc=$?
  [ "$rc" = 0 ] || record fail guest run "the runner of the declared guest tests ended with status $rc"
}
declared_suite() {
  local a
  local -a which=(all) on=()
  in_scope kernel || in_scope os || in_scope system || return 0
  ! want_axis guests || on+=(--arch amd64)
  if [ "$arch_scope" = all ] && { [ "$tier" != fast ] || explicit_only; }; then
    for a in aarch64 riscv64; do ! want_axis "$a" || on+=(--arch "$a"); done
  fi
  [ "${#on[@]}" -gt 0 ] || return 0
  [ -z "$repo" ] || on+=(--repo "$repo")
  if [ -n "$smoke" ]; then
    [ "${#DECLARED_TESTS[@]}" -gt 0 ] || return 0
    which=("${DECLARED_TESTS[@]}")
  elif [ -n "${SILICA_CHANGED_BASE:-}" ] && [ -n "$repo" ] && [ "$tier" = fast ]; then which=(); fi
  declared_guests "${on[@]}" "${which[@]+"${which[@]}"}"
}
is_amd64_shell_guest() {
  case "$1" in
    hosted_aarch64 | toolchain_aarch64 | rogue_smmuv3 | rogue_riscv* | panic_backtrace_secondary) return 1 ;;
    cpu.armv8_0 | cpu.no_sstc | cpu.no_sv48 | cpu.vectors* | cpu.messages | cpu.plic*) return 1 ;;
    cpu.* | boot_ok* | error.* | fault_* | panic_backtrace | panic_reset | null_object_faults | panic_screen | stall_named) return 0 ;;
  esac
  case " ${KNOWN_SYSTEM_TESTS[*]} desktop_virtio browser_foundations faults systest svcload systest.no_sha systest.no_clmul systest.no_aes http_load http_load_e1000e http_restart idle interop watchdog " in
    *" $1 "*) return 0 ;;
  esac
  local m="$(checkout_of kernel)/tests/inos-amd64.txt"
  [ -f "$m" ] && awk -v t="$1" '$1 == t { found = 1; exit } END { exit !found }' "$m"
}

fn_hashes
if [ "${#guests[@]}" -gt 0 ]; then
  named=() arm=()
  for guest in "${guests[@]}"; do
    if [ "$guest" = faults ]; then
      for _t in "${FAULT_DRIVERS[@]}"; do is_declared "faults.$_t" amd64 && named+=("faults.$_t"); done
    elif { [ "$guest" = hosted_aarch64 ] || [ "$guest" = toolchain_aarch64 ]; } && is_declared "${guest%_aarch64}" aarch64; then
      arm+=("${guest%_aarch64}")
    elif [ "$arch_scope" = all ] && is_declared "$guest"; then
      named+=("$guest")
    elif is_declared "$guest" amd64; then
      named+=("$guest")
    elif is_declared "$guest" && ! is_amd64_shell_guest "$guest"; then
      named+=("$guest")
    fi
  done
  [ "$arch_scope" != all ] || [ "${#named[@]}" = 0 ] || named+=(--arch all)
  [ "${#named[@]}" = 0 ] || declared_guests "${named[@]}"
  [ "${#arm[@]}" = 0 ] || declared_guests --arch aarch64 "${arm[@]}"
  guest_arches=(amd64)
  if [ "$arch_scope" = all ] && [ -n "$have_aarch64" ]; then guest_arches+=(aarch64); fi
  if [ "$arch_scope" = all ] && [ -n "$have_riscv64" ]; then guest_arches+=(riscv64); fi
  for PHASE in quiet rest; do
    for guest in "${guests[@]}"; do
      if [[ $guest == fault_* ]]; then
        for driver in "${FAULT_DRIVERS[@]}"; do
          prefix=fault_${driver//-/_}_
          fault=${guest#"$prefix"}
          case "$fault" in
            garbage|stuck|spurious|missed|reset|broken|tiny|generation|short)
              gin amd64 system
              unit any "system.amd64/$guest" "${GIN[@]}" -- run_faults amd64 system.amd64 "$driver" "$fault"
              continue 2 ;;
          esac
        done
      fi
      case " ${KNOWN_SYSTEM_TESTS[*]} desktop_virtio browser_foundations faults systest svcload systest.no_sha systest.no_clmul systest.no_aes http_load http_load_e1000e http_restart idle interop watchdog toolchain_aarch64 hosted_aarch64 rogue_smmuv3 rogue_riscv rogue_riscv_msi " in
        *" $guest "*)
          if [ "$guest" = faults ]; then for t in "${FAULT_DRIVERS[@]}"; do system_test "faults.$t"; done
          elif [[ $guest == systest* ]]; then
            if [ "$PHASE" = rest ]; then
              suite_systest "$guest"
              if [ "$guest" = systest ] && [ "$arch_scope" = all ]; then
                gin aarch64 system
                unit any systest.aarch64/systest "${GIN[@]}" -- run_systest aarch64 systest.aarch64
              fi
            fi
          elif [ "$guest" = hosted_aarch64 ] || [ "$guest" = toolchain_aarch64 ]; then
            system_test "${guest%_aarch64}" aarch64
          elif [ "$guest" = rogue_smmuv3 ]; then system_test "$guest" aarch64
          elif [[ $guest == rogue_riscv* ]]; then system_test "$guest" riscv64
          else
            system_test "$guest"
            if [ "$arch_scope" = all ]; then
              case "$guest" in hosted|toolchain) system_test "$guest" aarch64 ;; esac
            fi
          fi
          continue ;;
      esac
      case "$guest" in
        cpu.* | boot_ok.* | error.*)
          suite_matrix "$guest"
          continue ;;
      esac
      case "$guest" in
        panic_backtrace_secondary)
          if [ "$PHASE" = rest ]; then
            gin aarch64
            unit any inos.aarch64/panic_backtrace_secondary "${GIN[@]}" -- run_panic aarch64 inos.aarch64 secondary
          fi
          continue ;;
        panic_backtrace | panic_reset | null_object_faults | panic_screen | stall_named)
          if [ "$PHASE" = rest ]; then
            gin amd64
            case "$guest" in
              panic_backtrace) unit any inos.amd64/panic_backtrace "${GIN[@]}" -- run_panic amd64 inos.amd64 ;;
              panic_reset)
                for a in "${guest_arches[@]}"; do
                  gin "$a"
                  panic_reset_unit "$a"
                done ;;
              null_object_faults) unit any inos.amd64/null_object_faults "${GIN[@]}" -- run_panic amd64 inos.amd64 null ;;
              stall_named) unit any inos.amd64/stall_named "${GIN[@]}" -- run_panic amd64 inos.amd64 park ;;
              panic_screen) unit any inos.amd64/panic_screen "${GIN[@]}" crate:os:silica-host -- run_panic_screen amd64 inos.amd64 ;;
            esac
          fi
          continue ;;
      esac
      found=""
      for a in "${guest_arches[@]}"; do
        manifest="$(checkout_of kernel)/tests/inos-$a.txt"
        opts=""
        if [ "$guest" != boot_ok ] && { [ "$a" != amd64 ] || [ -f "$manifest" ]; }; then
          opts=$(awk -v t="$guest" '$1 == t { $1 = ""; print; found = 1; exit } END { exit !found }' "$manifest") || continue
        fi
        found=1
        inos_machine "$a" "$guest" "$opts" "$manifest" || continue
        gin "$a"
        unit "$INOS_QUIET" "inos.$a/$guest" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$guest" "$guest" "${INOS_QEMU[@]+"${INOS_QEMU[@]}"}"
      done
      if [ -z "$found" ] && ! is_declared "$guest" && [ "$PHASE" = rest ]; then record fail inos "$guest" "unknown test for $arch_scope"; fi
    done
  done
  INOS_QEMU=()
  wait
else
  if want_axis guests && { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
    held "kernel.build.$arch_scope" repo+:kernel "${LIB[@]}" -- suite_builds "" "$arch_scope"
  fi
  PHASE=quiet; guests
  declared_suite
  PHASE=rest
  if [ "$tier" != fast ] || explicit_only; then
    if in_scope kernel; then
      want_axis miri && held_bg kernel.miri crate:kernel:kernel-core "${LIB[@]}" env:SILICA_MIRI_RUNNER env:SILICA_MIRI_JOBS "shard:$SHARD_K/$SHARD_N" -- suite_miri
      want_axis loom && held_bg kernel.loom repo+:kernel "${LIB[@]}" env:LOOM_MAX_PREEMPTIONS env:LOOM_MAX_BRANCHES -- suite_loom
    fi
    want_axis tools && in_scope os && suite_tools
  fi
  if want_axis guests; then
    for r in $(all_repos); do
      in_scope "$r" || continue
      [ -f "$(checkout_of "$r")/Cargo.toml" ] || continue
      repo_units "$r" &
    done
  fi
  guests
  if want_axis guests; then
    if { in_scope idl || in_scope os; } && [ -d "$(checkout_of idl)" ]; then
      held_bg idl.compat crate:idl:silica-idlc path:idl:protocols/silica ws:workspace.toml \
        path:os:tools/dev path:os:host-tools/src/dev repo:devtools -- run_named os tools/check-protocols.sh idl.compat
    fi
    in=(); for r in $(all_repos); do in+=("repo:$r"); done
    held_bg unsafe "${in[@]}" ws:spec/UNSAFE_MODULES.md path:os:tools/dev path:os:host-tools/src/dev repo:devtools -- suite_unsafe
    while IFS= read -r f; do in+=("ws:$f"); done < <(git -C "$WS" ls-files --cached --others --exclude-standard | grep -v "/$")
    held_bg rules "${in[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools -- suite_rules
    if [ -x "$TOOLS/check-docs.sh" ]; then
      held_bg docs "${in[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools -- run_named os tools/check-docs.sh docs
    fi
    if [ -x "$TOOLS/check-target-purity.sh" ]; then
      held_bg target_purity "${in[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools -- run_named os tools/check-target-purity.sh target_purity
    fi
    if { in_scope kernel || in_scope idl || in_scope system; } && { [ -d "$(checkout_of kernel)/kernel-core/src" ] || [ -f "$(checkout_of system)/Cargo.toml" ]; }; then
      ab_in=()
      for r in kernel idl system; do in_scope "$r" && [ -d "$(checkout_of "$r")" ] && ab_in+=("repo:$r"); done
      held_bg arch_boundary "${ab_in[@]}" -- suite_arch_boundary
    fi
    if { in_scope system || in_scope os; } && [ -d "$(checkout_of system)/hosted/src" ]; then
      held_bg hosted_non_posix path:system:hosted/src path:system:hosted/include -- suite_hosted_non_posix
    fi
    if { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
      [ "$tier" = fast ] || held_bg "kernel.build.server.$arch_scope" repo+:kernel "${LIB[@]}" -- suite_builds server "$arch_scope"
    fi
    if in_scope .github && [ -d "$(checkout_of .github)/tests" ]; then
      for t in "$(checkout_of .github)"/tests/*.sh; do
        checks=(repo:.github host:actionlint)
        if [ "${t##*/}" = nightly_fuzz.sh ]; then
          while read -r r; do checks+=("repo:$r"); done < <(all_repos)
        fi
        held_bg ".github.tests/${t##*/}" "${checks[@]}" -- run_named .github "tests/${t##*/}" .github.tests
      done
    fi
    if [ "$tier" = fast ] && { in_scope kernel || in_scope os || in_scope system; }; then
      held_bg size repo+:kernel repo+:system crate:os:silica-image "${LIB[@]}" "${NATIVE[@]}" host:silica-amd64 path:os:tools/dev path:os:host-tools/src/dev repo:devtools ws:spec/SPEC.md -- suite_size
    fi
  fi
  if { ! explicit_only || want_axis kani; } && { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
    in_scope kernel && held_bg kernel.kani/build crate:kernel:kernel-core host:kani -- suite_kani_build
  fi
  wait
  if want_axis guests && [ "$tier" != fast ] && { in_scope kernel || in_scope os || in_scope system; }; then
    held size repo+:kernel repo+:system crate:os:silica-image "${LIB[@]}" "${NATIVE[@]}" host:silica-amd64 path:os:tools/dev path:os:host-tools/src/dev repo:devtools ws:spec/SPEC.md -- suite_size
  fi
  if [ "$tier" = deep ] || explicit_only; then
    want_axis fuzz && schedule_fuzz
    if want_axis kani && { [ "$tier" = deep ] || explicit_only; }; then
      in_scope kernel && held_bg kernel.kani/proofs crate:kernel:kernel-core host:kani -- suite_kani
    fi
    wait
    if want_axis bench && { [ "$tier" = deep ] || explicit_only; }; then
      suite_bench
    fi
  fi
fi

if [ "$PLAN" = 1 ]; then
  plan_summary
  exit 0
fi
awk -F'\t' 'NF != 4 || $1 !~ /^(pass|fail|skip)$/ || $2 == "" || $3 == "" {
  print "ERROR: malformed test result at row " NR; bad = 1
} END { exit bad }' "$RES" || exit 1
awk -F'\t' '
  { s = $2; seen[s] = 1; if (!(s in order)) { order[s] = ++n; name[n] = s }
    if ($1 == "pass") p[s]++; else if ($1 == "fail") f[s]++; else k[s]++ }
  END { for (i = 1; i <= n; i++) { s = name[i]; printf "%s: pass=%d fail=%d skipped=%d\n", s, p[s], f[s], k[s] } }' "$RES" | sort
awk -F'\t' '$1 == "skip" { printf "SKIP: %s::%s: %s\n", $2, $3, ($4 == "" ? "no reason given" : $4) }' "$RES"
awk -F'\t' '$1 == "fail" { r = $4; if (r == "") r = "failed"; printf "ERROR: %s::%s: %s\n", $2, $3, r }' "$RES"
read -r P F K < <(awk -F'\t' '{ if ($1 == "pass") p++; else if ($1 == "fail") f++; else k++ } END { print p+0, f+0, k+0 }' "$RES")
units_summary
if [ "$F" = 0 ] && [ -z "${SILICA_KEEP_RUN:-}" ]; then
  find "$RUN" -type f \( -name '*.img' -o -name '*.vars' -o -name '*.fd' -o -name '*.disk' -o -name '*.bin' \) -delete 2>/dev/null || true
fi
if [ -n "${SILICA_RELEASE:-}" ] && [ "$K" != 0 ]; then
  echo "ERROR: test::release: cannot declare a release with $K skipped check(s) (spec/SPEC.md section 6.5)"
fi
echo "RESULT: pass=$P fail=$F skipped=$K time=$(($(date +%s) - start))"
[ "$F" = 0 ] && { [ -z "${SILICA_RELEASE:-}" ] || [ "$K" = 0 ]; }
