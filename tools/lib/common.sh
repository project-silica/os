# Shared helpers for every tool in os/tools/. Sourced, never run.
#
#   . "$(dirname "$(readlink -f "$0")")/lib/common.sh"
#
set -uo pipefail
umask 077

TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)
TOOL_NAME=$(basename "$0" .sh)
err() { echo "ERROR: $TOOL_NAME: $*"; }
die() { err "$*"; exit "${DIE_CODE:-2}"; }

find_ws() { # workshop root: SILICA_WS, else the first ancestor of the tool suite with bootstrap.pins
  if [ -n "${SILICA_WS:-}" ]; then (cd "$SILICA_WS" && pwd -P); return; fi
  local d=$TOOLS
  while [ "$d" != / ]; do
    if [ -f "$d/bootstrap.pins" ]; then echo "$d"; return; fi
    d=$(dirname "$d")
  done
  return 1
}
WS=$(find_ws) || die "cannot find the workshop root above $TOOLS"
export SILICA_WS=$WS
# The kernel, a program with no system below it, is built for Rust's own
# bare-metal targets.
kernel_target() {
  case "$1" in
    amd64) echo x86_64-unknown-none ;;
    aarch64) echo aarch64-unknown-none-softfloat ;;
    riscv64) echo riscv64gc-unknown-none-elf ;;
    *) die "unsupported Silica architecture: $1" ;;
  esac
}
# The hosted runtime and the freestanding program libraries exist on
# these two ports. The RISC-V kernel currently has a core-only toolchain.
has_userspace() {
  case "$1" in amd64|aarch64) return 0 ;; *) return 1 ;; esac
}
# External tools use the backend ISA spelling for UEFI, cfg and QEMU.
backend_arch() {
  case "$1" in
    amd64) echo x86_64 ;;
    aarch64|riscv64) echo "$1" ;;
    *) return 1 ;;
  esac
}
QEMU_AMD64="qemu-system-$(backend_arch amd64)"
MANIFEST=$TOOLS/../manifest.toml
realdir() { (cd "$1" 2>/dev/null && pwd -P); }
# serial_has <file> <grep options and pattern>: whether the log has a line
# grep matches, carriage returns removed. No process writes to grep: grep
# stops at its first match (with -q, and also when its output is /dev/null),
# a writer piped into it then fails with a broken pipe, and under pipefail a
# check whose line is there fails (seen on CI, where SIGPIPE is ignored and
# uutils' tr writes a log in pieces).
# A log not written yet (a guest still starting) has no line.
serial_has() { local text; [ -e "$1" ] || return 1; text=$(tr -d '\r\0' <"$1"); shift; grep -aq "$@" <<<"$text"; }

# Every tool runs in a memory cgroup of its own, at most half the host's
# memory and none of its swap, so that a test which allocates without end
# (an unfinished TCP test reached 42 GB on 2026-11-23) is killed by the
# kernel within its own group in seconds and fails as a check, instead of
# swapping the host until systemd-oomd kills the whole terminal session it
# was started from (it did, twice, that day). The cap is what the host can
# spare when the tool starts: at most half its memory, and at most what is
# available then less 8 GiB for the desktop and whatever else runs there
# (other virtual machines grow later), but never under 4 GiB. A --fast
# --fresh run peaks at 2.5 GB, a --full at 4.4 GB. SILICA_MEMORY_MAX
# overrides it (systemd's syntax: 16G, infinity). Where there is no user
# service manager (CI runners, containers) the tool runs as it is.
if [ -z "${SILICA_CONTAINED:-}" ] && command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
  export SILICA_CONTAINED=1
  _mem_max=${SILICA_MEMORY_MAX:-$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
    END { m = t / 2; if (a - 8388608 < m) m = a - 8388608; if (m < 4194304) m = 4194304; printf "%dK", m }' /proc/meminfo)}
  exec systemd-run --user --scope --quiet --collect --unit="silica-$TOOL_NAME-$$" \
    -p MemoryMax="$_mem_max" -p MemorySwapMax=0 -- "$0" "$@"
fi

# Builds use the pinned toolchain and nothing from the developer's Cargo
# configuration: a rustc wrapper found in ~/.cargo/config.toml (its link
# arguments change the artifacts) is off.
export RUSTC_WRAPPER=

# ---- manifest -------------------------------------------------------------
manifest_repos() { # repo names pinned in the manifest, in file order
  sed -n 's/^\[repos\.\("\{0,1\}\)\([^]"]*\)\1\]$/\2/p' "$MANIFEST"
}
manifest_get() { # manifest_get <repo> <key>
  awk -v r="$1" -v k="$2" '
    /^\[/ { s = $0; gsub(/^\[repos\.|"|\]$/, "", s); cur = s; next }
    cur == r && $1 == k { v = $0; sub(/^[^=]*= *"?/, "", v); sub(/"? *(#.*)?$/, "", v); print v; exit }' "$MANIFEST"
}
all_repos() { manifest_repos; echo os; }
# The nightly compiler of the two checks that exist in no other: Miri, and the
# sanitizers of fuzzing. Everything else, and all that ships, is stable Rust.
nightly() { sed -n 's/^nightly *= *"\([^"]*\)".*/\1/p' "$MANIFEST"; }
# The milestone whose requirements apply: SILICA_MILESTONE overrides the MILESTONE file, so the
# next milestone's gates can be checked (SILICA_MILESTONE=2 tools/test.sh --full) before it is declared.
milestone() { if [ -n "${SILICA_MILESTONE:-}" ]; then echo "$SILICA_MILESTONE"; elif [ -f "$WS/MILESTONE" ]; then cat "$WS/MILESTONE"; else echo 0; fi; }

# Source tree of a repository. SRC[<repo>] names another copy (repro.sh builds the same tree from two directories).
declare -A SRC=()
checkout_of() { echo "${SRC[$1]:-$WS/$1}"; }

# ---- output directories (never inside a source checkout) ------------------
OUTBASE=$WS/target
if [ ! -w "$OUTBASE" ] && { [ -e "$OUTBASE" ] || [ ! -w "$WS" ]; }; then
  # A read-only workshop still needs room for Rust, disk images and QEMU.
  # Respect an explicit scratch directory; otherwise use the user's cache.
  OUTBASE=${TMPDIR:-${XDG_CACHE_HOME:-$HOME/.cache}}/silica
fi
mkdir -p "$OUTBASE/logs" "$OUTBASE/runs" "$OUTBASE/cache" || die "cannot create build directories under $OUTBASE"
export TMPDIR=${TMPDIR:-$OUTBASE/tmp}
mkdir -p "$TMPDIR" || die "cannot create scratch directory $TMPDIR"
LOGS=$OUTBASE/logs
new_run() { # private per-run directory
  # A run directory is a tool's working space; what is worth keeping of a run
  # is under logs/. Nothing removed them, and three days of work left 7,000.
  # Each new run removes run directories older than six hours so target/runs
  # cannot grow unbounded (soaks longer than that touch their directory).
  find "$OUTBASE/runs" -mindepth 1 -maxdepth 1 -mmin +360 \
    -exec sh -c 'chmod -R u+rwx "$@" 2>/dev/null; rm -rf "$@"' sh {} + 2>/dev/null
  find "$TMPDIR" -maxdepth 1 -name 'silica-patch.*.toml' -mmin +60 -delete 2>/dev/null || true
  # The disk of a recovery check that was killed (tests.sh: run_recovery).
  find /dev/shm -maxdepth 1 -name 'silica-recovery.*' -mmin +60 -delete 2>/dev/null || true
  RUN=$(mktemp -d "$OUTBASE/runs/$TOOL_NAME.$(date +%Y%m%dT%H%M%S).XXXX") || die "cannot create a run under $OUTBASE/runs"
  case "$TOOL_NAME" in
    test)
      LOGS=$OUTBASE/logs/${RUN##*/}
      mkdir -p "$LOGS" || die "cannot create private log directory" ;;
  esac
  export SILICA_RUN=$RUN
}
cache_of() { # build cache for one checkout of one repo (keyed by real path)
  local d; d=$(checkout_of "$1")
  echo "$OUTBASE/cache/$1-$(printf '%s' "$d" | sha256sum | cut -c1-16)"
}

# The emulator, evidence key and benchmark gates must agree on the
# accelerator for a default amd64 machine. QEMU opens the device read/write.
have_kvm() {
  [ -z "${SILICA_NO_KVM:-}" ] && [ -c /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]
}

# host_3d: whether QEMU here gives a guest a 3D GPU whose memory the guest
# maps as that GPU says it must be (a device made without
# honor-guest-pat shows the guest stale memory); else prints why not.
host_3d() {
  local rc=0 why
  have_kvm || { echo "no KVM here"; return 1; }
  why=$(timeout 2 "$QEMU_AMD64" -machine q35 -accel kvm,honor-guest-pat=on -m 64M -display egl-headless \
    -device virtio-gpu-gl-pci,venus=on,blob=on,hostmem=64M -serial none -monitor none 2>&1) || rc=$?
  [ "$rc" = 0 ] || [ "$rc" = 124 ] || { echo "QEMU has no 3D GPU here: $(tail -n 1 <<<"$why")"; return 1; }
}

# ---- cargo ----------------------------------------------------------------
# What Miri and cargo-fuzz build the standard library from: its own crates
# (the nightly compiler's rust-src) and the checkout's, which wins if it
# vendors the same one. A Cargo invocation keeps one immutable directory of
# links for its entire build.
SYSROOT_VENDOR() { local tc; tc=$(nightly); echo "$(cd "$1" && env ${tc:+RUSTUP_TOOLCHAIN="$tc"} rustc --print sysroot)/lib/rustlib/src/rust/library/vendor"; }
merged_vendor() (
  local dir cache sysroot crate name key out stage
  dir=$(checkout_of "$1"); cache=$(cache_of "$1")
  sysroot=$(SYSROOT_VENDOR "$dir") || return 1
  local -A links=()
  for crate in "$sysroot"/* "$dir"/vendor/*; do
    [ -f "$crate/.cargo-checksum.json" ] || continue
    links[${crate##*/}]=$crate
  done
  key=$(printf '%s\0' "${links[@]}" | LC_ALL=C sort -z | sha256sum) || return 1
  out=$cache/vendor-${key%% *}
  if [ ! -d "$out" ]; then
    mkdir -p "$cache" && stage=$(mktemp -d "$cache/.vendor.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    for name in "${!links[@]}"; do
      ln -s -- "${links[$name]}" "$stage/$name" || return 1
    done
    # Concurrent builders of this set of links publish identical directories.
    mv -T -- "$stage" "$out" 2>/dev/null || [ -d "$out" ] || return 1
  fi
  printf '%s\n' "$out"
)
patch_config() { # Cargo [patch] for every checkout in use, written to $1
  local f=$1 r d url
  : >"$f"
  for r in $(manifest_repos); do
    d=$(checkout_of "$r"); url=$(manifest_get "$r" url)
    [ -f "$d/Cargo.toml" ] || continue
    local pk
    pk=$(cd "$d" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null |
      jq -r '.packages[] | "\(.name)\t\(.manifest_path)"') || continue
    [ -n "$pk" ] || continue
    printf '[patch."%s"]\n' "$url" >>"$f"
    while IFS=$'\t' read -r n p; do printf '%s = { path = "%s" }\n' "$n" "$(dirname "$p")" >>"$f"; done <<<"$pk"
  done
}
# cargo_run <repo> <logfile> <cargo args...>: runs cargo in the checkout,
# offline, with a private target directory; output to logfile.
# CARGO_ENV (an array of NAME=value) adds variables to the environment.
CARGO_ENV=()
# write_cargo_patch <repo>: the Cargo [patch] config for the checkouts in use,
# restricted to the repositories this checkout refers to, into its cache
# (cargo-patch.toml). Generated once per tool run; prints the file name.
write_cargo_patch() {
  local repo=$1 dir cache tmp; dir=$(checkout_of "$repo"); cache=$(cache_of "$repo")
  mkdir -p "$cache"
  tmp=$(mktemp "$cache/.cargo-patch.XXXXXX") || return 1
  # Path overrides for the checkouts in use, generated once per tool run.
  # Only repositories this checkout refers to are patched, so Cargo.lock is
  # never rewritten for an unused patch.
  if [ -z "${PATCH_DONE:-}" ]; then patch_config "${TMPDIR:-/tmp}/silica-patch.$$.toml"; PATCH_DONE=1; fi
  awk -v dir="$dir" '
    /^\[patch\."/ { u = $0; sub(/^\[patch\."/, "", u); sub(/"\]$/, "", u)
      cmd = "grep -rqsF --include=Cargo.toml \"" u "\" \"" dir "\""; keep = (system(cmd) == 0) }
    keep { print }' "${TMPDIR:-/tmp}/silica-patch.$$.toml" >"$tmp"
  mv "$tmp" "$cache/cargo-patch.toml"
  echo "$cache/cargo-patch.toml"
}
cargo_run() {
  local repo=$1 log=$2; shift 2
  local -a driver=(cargo)
  case "${1:-}" in
    --freestanding|--kernel) driver=("$TOOLS/silica-cargo.sh" "$1" "$2"); shift 2 ;;
  esac
  local dir cache; dir=$(checkout_of "$repo"); cache=$(cache_of "$repo")
  mkdir -p "$cache" "$(dirname "$log")"
  write_cargo_patch "$repo" >/dev/null
  (cd "$dir" && env CARGO_TARGET_DIR="$cache/target" CARGO_TERM_COLOR=never CARGO_NET_OFFLINE=true \
    "${CARGO_ENV[@]+"${CARGO_ENV[@]}"}" "${driver[@]}" --config "$cache/cargo-patch.toml" "$@") >"$log" 2>&1
}

firmware_of() { # firmware_of <arch> <code|vars>: the UEFI firmware qemu.sh boots
  local f FW=${SILICA_FW_ROOT:-}
  case "$1:$2" in
    amd64:code) set -- /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/edk2/x64/OVMF_CODE.4m.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/edk2-ovmf/x64/OVMF_CODE.fd ;;
    amd64:vars) set -- /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/edk2/x64/OVMF_VARS.4m.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/edk2-ovmf/x64/OVMF_VARS.fd ;;
    aarch64:code) set -- /usr/share/AAVMF/AAVMF_CODE.fd /usr/share/edk2/aarch64/QEMU_EFI-pflash.raw /usr/share/qemu-efi-aarch64/QEMU_EFI.fd ;;
    aarch64:vars) set -- /usr/share/AAVMF/AAVMF_VARS.fd /usr/share/edk2/aarch64/vars-template-pflash.raw ;;
    *) return 1 ;;
  esac
  for f in "$@"; do [ -f "$FW$f" ] && { echo "$FW$f"; return 0; }; done
  return 1
}

# fastest_cpus <n>: a comma-separated list of host processors for a guest
# with <n> processors: one hardware thread of each of the <n> fastest cores
# (by maximum frequency; on a hybrid processor, the performance cores).
# Empty where the host does not say.
fastest_cpus() {
  [ -d /sys/devices/system/cpu/cpu0/topology ] || return 0
  local c first
  for c in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -r "$c/topology/thread_siblings_list" ] || continue
    first=$(cut -d, -f1 "$c/topology/thread_siblings_list" | cut -d- -f1)
    [ "${c##*cpu}" = "$first" ] || continue
    echo "$(cat "$c/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo 0) ${c##*cpu}"
  done | sort -k1,1nr -k2,2n | head -n "$1" | awk '{ print $2 }' | sort -n | paste -sd, -
}

# siblings_of <cpu list>: the other hardware threads of those processors'
# cores, comma-separated (empty where the host has none): where a
# benchmark's emulator threads go beside its virtual processors.
siblings_of() {
  local c s
  for c in $(echo "$1" | tr , ' '); do
    for s in $(tr ',-' '  ' <"/sys/devices/system/cpu/cpu$c/topology/thread_siblings_list" 2>/dev/null); do
      [ "$s" = "$c" ] || echo "$s"
    done
  done | sort -nu | paste -sd, -
}

# host_tune <cpu list> <state file>: hold those processors, and the other
# hardware threads of their cores, at one fixed policy while a benchmark
# runs: the "performance" frequency governor and preference (no ramp from a
# low frequency inside a sample), no idle state slower to leave than 20 us
# (a processor a guest wakes answers at once instead of after a deep sleep),
# and, for the whole machine, no turbo: with it a core's frequency depends
# on how many other cores happen to be awake, and the same kernel measured
# 53 ns in one boot and 55 ns in the next for a null system call; without
# it, 84 ns in five boots of five. Absolute timings are therefore at the
# processor's base frequency, for both systems; ratios are what carry.
# What everything was set to is recorded in <state file> first, for
# host_restore. Needs passwordless sudo; returns 1 without changing anything
# where there is none.
host_tune() {
  local cpu sib f s v list=""
  sudo -n true 2>/dev/null || return 1
  : >"$2" || return 1
  for f in /sys/devices/system/cpu/intel_pstate/no_turbo /sys/devices/system/cpu/cpufreq/boost; do
    [ -e "$f" ] && list="$list $f"
  done
  for cpu in $(echo "$1" | tr , ' '); do
    for sib in $(tr ',-' '  ' <"/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list"); do
      f=/sys/devices/system/cpu/cpu$sib
      list="$list $f/cpufreq/scaling_governor $f/cpufreq/energy_performance_preference"
      for s in "$f"/cpuidle/state[0-9]*; do
        [ "$(cat "$s/latency" 2>/dev/null || echo 0)" -gt 20 ] && list="$list $s/disable"
      done
    done
  done
  # Everything is recorded before anything changes: the "performance"
  # governor rewrites the preference beside it.
  for f in $list; do [ -e "$f" ] && printf '%s %s\n' "$f" "$(cat "$f")" >>"$2"; done
  while read -r f _; do
    case $f in */scaling_governor|*/energy_performance_preference) v=performance ;; */boost) v=0 ;; *) v=1 ;; esac
    echo "$v" | sudo -n tee "$f" >/dev/null || return 1
  done <"$2"
}

# host_shield <cpu list> <state file>: keep every other program on the host
# off the timed processors (and their SMT siblings) while the benchmark
# runs, cset-shield fashion: each cgroup not on this program's own path is
# confined to the other processors (cpuset.cpus), the cpuset controller
# enabled down that path as needed. Recorded in the state file for
# host_restore (on every exit, a killed run's included). Without it a
# browser on the host made the network round trip's slow tail vary
# twentyfold between runs of one tree (2026-11-24).
# cpu_list <list>: the processors of a kernel CPU list ("0-3,8,10-11"), one
# per word.
cpu_list() {
  local part
  for part in ${1//,/ }; do
    if [[ $part =~ ^([0-9]+)-([0-9]+)$ ]]; then seq "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    elif [[ $part =~ ^[0-9]+$ ]]; then echo "$part"
    else return 1; fi
  done
}

host_shield() {
  local root=/sys/fs/cgroup self keep others d cpu sib path child
  [ -f $root/cgroup.controllers ] && grep -qw cpuset $root/cgroup.controllers || return 0
  self=$(sed -n 's/^0:://p' /proc/self/cgroup)
  keep=" "
  for cpu in $(cpu_list "$1"); do
    for sib in $(cpu_list "$(cat "/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list")"); do keep="$keep$sib "; done
  done
  others=""
  for cpu in $(cpu_list "$(cat /sys/devices/system/cpu/online)"); do
    [[ $keep == *" $cpu "* ]] || others="${others:+$others,}$cpu"
  done
  [ -n "$others" ] || return 0
  # Down this program's path: the controller on, and every sibling off the
  # timed processors.
  path=$root
  for d in $(echo "${self#/}" | tr / ' '); do
    if ! grep -qw cpuset "$path/cgroup.subtree_control"; then
      # Off again from here down (host_restore): the kernel and systemd
      # carry an enabled controller into subtrees that delegate, so undoing
      # only these writes would leave it on below.
      grep -q "^#cpuset-off " "$2" || printf '#cpuset-off %s\n' "$path" >>"$2"
      echo +cpuset | sudo -n tee "$path/cgroup.subtree_control" >/dev/null || return 1
    fi
    for child in "$path"/*/; do
      child=${child%/}
      [ "$(basename "$child")" = "$d" ] && continue
      [ -f "$child/cpuset.cpus" ] || continue
      printf '%s %s\n' "$child/cpuset.cpus" "$(cat "$child/cpuset.cpus")" >>"$2"
      echo "$others" | sudo -n tee "$child/cpuset.cpus" >/dev/null || true
    done
    path=$path/$d
  done
}

# host_restore <state file>: put back what host_tune recorded (the governor
# first: the preference cannot be written under "performance").
host_restore() {
  local f v
  [ -s "$1" ] || return 0
  # The rest undone last change first: the shield turned the cpuset
  # controller on from the root down, and it goes off from the bottom up.
  { grep scaling_governor "$1"; grep -v -e scaling_governor -e '^#cpuset-off ' "$1" | tac; } | while read -r f v; do echo "$v" | sudo -n tee "$f" >/dev/null 2>&1; done
  # The shield's controller, off in every cgroup below where it was turned
  # on, the deepest first (a parent cannot drop it while a child uses it).
  sed -n 's/^#cpuset-off //p' "$1" | while read -r top; do
    find "$top" -name cgroup.subtree_control 2>/dev/null | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2- |
      while read -r f; do grep -qw cpuset "$f" && echo -cpuset | sudo -n tee "$f" >/dev/null 2>&1; done
  done
  rm -f "$1"
}

# host_ports <n>: the first of <n> consecutive host ports that no TCP or UDP
# socket holds now, below the kernel's ephemeral range, so that no outbound
# connection of the host's can take one before QEMU or a host tool binds it
# (drawn from 20000-39999, a run once failed with QEMU unable to forward a
# port inside that range, 2026-11-24). Random, so that runs in parallel
# rarely draw the same ones.
host_ports() {
  local n=$1 low used p i k
  read -r low _ </proc/sys/net/ipv4/ip_local_port_range
  used=" $(ss -Htanu 2>/dev/null | awk '{k=split($5,a,":"); printf "%s ", a[k]}') "
  for i in $(seq 100); do
    p=$((10000 + (RANDOM * 32768 + RANDOM) % (low - 10000 - n)))
    for ((k = 0; k < n; k++)); do [[ $used == *" $((p + k)) "* ]] && continue 2; done
    echo "$p"; return 0
  done
  return 1
}
