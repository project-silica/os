set -uo pipefail
umask 077

TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)
TOOL_NAME=$(basename "$0" .sh)
err() { echo "ERROR: $TOOL_NAME: $*"; }
die() { err "$*"; exit "${DIE_CODE:-2}"; }

find_ws() {
  if [ -n "${SILICA_WS:-}" ]; then (cd "$SILICA_WS" && pwd -P); return; fi
  local d=$TOOLS
  while [ "$d" != / ]; do
    if [ -f "$d/workspace.toml" ]; then echo "$d"; return; fi
    d=$(dirname "$d")
  done
  return 1
}
WS=$(find_ws) || die "cannot find the workshop root above $TOOLS"
export SILICA_WS=$WS
kernel_target() {
  case "$1" in
    amd64) echo x86_64-unknown-none ;;
    aarch64) echo aarch64-unknown-none-softfloat ;;
    riscv64) echo riscv64gc-unknown-none-elf ;;
    *) die "unsupported Silica architecture: $1" ;;
  esac
}
has_userspace() {
  case "$1" in amd64|aarch64) return 0 ;; *) return 1 ;; esac
}
has_root() {
  case "$1" in amd64|aarch64|riscv64) return 0 ;; *) return 1 ;; esac
}
backend_arch() {
  case "$1" in
    amd64) echo x86_64 ;;
    aarch64|riscv64) echo "$1" ;;
    *) return 1 ;;
  esac
}
QEMU_AMD64="qemu-system-$(backend_arch amd64)"
MANIFEST=$WS/workspace.toml
realdir() { (cd "$1" 2>/dev/null && pwd -P); }
serial_has() { local text; [ -e "$1" ] || return 1; text=$(tr -d '\r\0' <"$1"); shift; grep -aq "$@" <<<"$text"; }

if [ -z "${SILICA_CONTAINED:-}" ] && command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
  export SILICA_CONTAINED=1
  _mem_max=${SILICA_MEMORY_MAX:-$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
    END { m = t / 2; if (a - 8388608 < m) m = a - 8388608; if (m < 4194304) m = 4194304; printf "%dK", m }' /proc/meminfo)}
  exec systemd-run --user --scope --quiet --collect --unit="silica-$TOOL_NAME-$$" \
    -p MemoryMax="$_mem_max" -p MemorySwapMax=0 -- "$0" "$@"
fi

build_jobs() {
  local group cap mib n
  group=/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)
  mib=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
  cap=$(cat "$group/memory.max" 2>/dev/null) || cap=max
  if [[ $cap =~ ^[0-9]+$ ]] && [ $((cap >> 20)) -lt "$mib" ]; then mib=$((cap >> 20)); fi
  n=$((mib / $1))
  if [ "$n" -gt "$(nproc)" ]; then n=$(nproc); fi
  echo $((n > 0 ? n : 1))
}

export RUSTC_WRAPPER=

all_repos() {
  awk '/^\[repos\./ { name = $0; gsub(/^\[repos\.|"|\]$/, "", name); next }
    $1 == "group" && $3 == "\"core\"" { print name }' "$MANIFEST"
}
manifest_get() {
  awk -v r="$1" -v k="$2" '
    /^\[/ { s = $0; gsub(/^\[repos\.|"|\]$/, "", s); cur = s; next }
    cur == r && $1 == k { v = $0; sub(/^[^=]*= *"?/, "", v); sub(/"? *(#.*)?$/, "", v); print v; exit }' "$MANIFEST"
}
url_of() { local url; url=$(manifest_get "$1" url); echo "${url:-https://github.com/project-silica/$1}"; }
nightly() { sed -n 's/^nightly *= *"\([^"]*\)".*/\1/p' "$MANIFEST"; }
milestone() { if [ -n "${SILICA_MILESTONE:-}" ]; then echo "$SILICA_MILESTONE"; elif [ -f "$WS/MILESTONE" ]; then cat "$WS/MILESTONE"; else echo 0; fi; }

declare -A SRC=() CLONED_AT=()
while read -r _repo _path; do CLONED_AT[$_repo]=$_path; done < <(
  awk '/^\[repos\./ { name = $0; gsub(/^\[repos\.|"|\]$/, "", name) }
    $1 == "path" { gsub(/"/, "", $3); print name, $3 }' "$MANIFEST")
checkout_of() { echo "${SRC[$1]:-$WS/${CLONED_AT[$1]:-$1}}"; }

OUTBASE=$WS/target
if [ ! -w "$OUTBASE" ] && { [ -e "$OUTBASE" ] || [ ! -w "$WS" ]; }; then
  OUTBASE=${TMPDIR:-${XDG_CACHE_HOME:-$HOME/.cache}}/silica
fi
mkdir -p "$OUTBASE/logs" "$OUTBASE/runs" "$OUTBASE/cache" || die "cannot create build directories under $OUTBASE"
export TMPDIR=${TMPDIR:-$OUTBASE/tmp}
mkdir -p "$TMPDIR" || die "cannot create scratch directory $TMPDIR"
LOGS=$OUTBASE/logs
new_run() {
  find "$OUTBASE/runs" -mindepth 1 -maxdepth 1 -mmin +360 \
    -exec sh -c 'for r; do
      [ ! -e "$r/in-use" ] || flock -n "$r/in-use" true || continue
      chmod -R u+rwx "$r" 2>/dev/null; rm -rf "$r"
    done' sh {} + 2>/dev/null
  find "$TMPDIR" -maxdepth 1 -name 'silica-patch.*.toml' -mmin +60 -delete 2>/dev/null || true
  find /dev/shm -maxdepth 1 -name 'silica-recovery.*' -mmin +60 -delete 2>/dev/null || true
  RUN=$(mktemp -d "$OUTBASE/runs/$TOOL_NAME.$(date +%Y%m%dT%H%M%S).XXXX") || die "cannot create a run under $OUTBASE/runs"
  exec {RUN_HELD}>"$RUN/in-use" && flock "$RUN_HELD" || die "cannot hold $RUN"
  case "$TOOL_NAME" in
    test)
      LOGS=$OUTBASE/logs/${RUN##*/}
      mkdir -p "$LOGS" || die "cannot create private log directory" ;;
  esac
  export SILICA_RUN=$RUN
}
cache_of() {
  local d; d=$(checkout_of "$1")
  echo "$OUTBASE/cache/$1-$(printf '%s' "$d" | sha256sum | cut -c1-16)"
}

have_kvm() {
  [ -z "${SILICA_NO_KVM:-}" ] && [ -c /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]
}

host_3d() {
  local rc=0 why
  have_kvm || { echo "no KVM here"; return 1; }
  why=$(timeout 2 "$QEMU_AMD64" -machine q35 -accel kvm,honor-guest-pat=on -m 64M -display egl-headless \
    -device virtio-gpu-gl-pci,venus=on,blob=on,hostmem=64M -serial none -monitor none 2>&1) || rc=$?
  [ "$rc" = 0 ] || [ "$rc" = 124 ] || { echo "QEMU has no 3D GPU here: $(tail -n 1 <<<"$why")"; return 1; }
}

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
    mv -T -- "$stage" "$out" 2>/dev/null || [ -d "$out" ] || return 1
  fi
  printf '%s\n' "$out"
)
patch_config() {
  local f=$1 r d url
  : >"$f"
  for r in $(all_repos); do
    d=$(checkout_of "$r"); url=$(url_of "$r")
    [ -f "$d/Cargo.toml" ] || continue
    local pk
    pk=$(cd "$d" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null |
      jq -r '.packages[] | "\(.name)\t\(.manifest_path)"') || continue
    [ -n "$pk" ] || continue
    printf '[patch."%s"]\n' "$url" >>"$f"
    while IFS=$'\t' read -r n p; do printf '%s = { path = "%s" }\n' "$n" "$(dirname "$p")" >>"$f"; done <<<"$pk"
  done
}
CARGO_ENV=()
write_cargo_patch() {
  local repo=$1 dir cache tmp; dir=$(checkout_of "$repo"); cache=$(cache_of "$repo")
  mkdir -p "$cache"
  tmp=$(mktemp "$cache/.cargo-patch.XXXXXX") || return 1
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

firmware_of() {
  local f FW=${SILICA_FW_ROOT:-}
  case "$1:$2" in
    amd64:code) set -- /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/edk2/x64/OVMF_CODE.4m.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/edk2-ovmf/x64/OVMF_CODE.fd ;;
    amd64:vars) set -- /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/edk2/x64/OVMF_VARS.4m.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/edk2-ovmf/x64/OVMF_VARS.fd ;;
    aarch64:code) set -- /usr/share/AAVMF/AAVMF_CODE.fd /usr/share/edk2/aarch64/QEMU_EFI-pflash.raw /usr/share/qemu-efi-aarch64/QEMU_EFI.fd ;;
    aarch64:vars) set -- /usr/share/AAVMF/AAVMF_VARS.fd /usr/share/edk2/aarch64/vars-template-pflash.raw ;;
    riscv64:code) set -- /usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd /usr/share/edk2/riscv64/RISCV_VIRT_CODE.fd ;;
    riscv64:vars) set -- /usr/share/qemu-efi-riscv64/RISCV_VIRT_VARS.fd /usr/share/edk2/riscv64/RISCV_VIRT_VARS.fd ;;
    *) return 1 ;;
  esac
  for f in "$@"; do [ -f "$FW$f" ] && { echo "$FW$f"; return 0; }; done
  return 1
}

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

siblings_of() {
  local c s
  for c in $(echo "$1" | tr , ' '); do
    for s in $(tr ',-' '  ' <"/sys/devices/system/cpu/cpu$c/topology/thread_siblings_list" 2>/dev/null); do
      [ "$s" = "$c" ] || echo "$s"
    done
  done | sort -nu | paste -sd, -
}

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
  for f in $list; do [ -e "$f" ] && printf '%s %s\n' "$f" "$(cat "$f")" >>"$2"; done
  while read -r f _; do
    case $f in */scaling_governor|*/energy_performance_preference) v=performance ;; */boost) v=0 ;; *) v=1 ;; esac
    echo "$v" | sudo -n tee "$f" >/dev/null || return 1
  done <"$2"
}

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
  path=$root
  for d in $(echo "${self#/}" | tr / ' '); do
    if ! grep -qw cpuset "$path/cgroup.subtree_control"; then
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

host_restore() {
  local f v
  [ -s "$1" ] || return 0
  { grep scaling_governor "$1"; grep -v -e scaling_governor -e '^#cpuset-off ' "$1" | tac; } | while read -r f v; do echo "$v" | sudo -n tee "$f" >/dev/null 2>&1; done
  sed -n 's/^#cpuset-off //p' "$1" | while read -r top; do
    find "$top" -name cgroup.subtree_control 2>/dev/null | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2- |
      while read -r f; do grep -qw cpuset "$f" && echo -cpuset | sudo -n tee "$f" >/dev/null 2>&1; done
  done
  rm -f "$1"
}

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
