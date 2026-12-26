#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
. "$TOOLS/lib/evidence.sh"
start=$SECONDS
export LC_ALL=C

METRICS='ipc_roundtrip ns lower none 0 2
ctx_switch ns lower none 0 2
boot_userspace ms lower none 0 2
timer_overshoot_p99 ns lower none 0 2 40
ipc_pairs1 ops/s higher none 0 2
ipc_pairs8 ops/s higher none 0 2
ipc_scaling x higher min 7 2
ipc_cross_pairs1 ops/s higher none 0 2
ipc_cross_pairs4 ops/s higher none 0 2
ipc_cross_scaling x higher min 3.5 2
page_fault ns lower none 0 2
null_syscall ns lower none 0 2
unmap_shared ns lower none 0 2
ipc_roundtrip_p99 ns lower none 0 2
ctx_switch_p99 ns lower none 0 2
timer_overshoot ns lower none 0 2 25
insns_null_syscall insns lower none 0 2
insns_ipc_roundtrip insns lower none 0 2
insns_ctx_switch insns lower none 0 2
insns_page_fault insns lower none 0 2
insns_notify_roundtrip insns lower none 0 2
blk_read4k_qd1 ns lower none 0 3
blk_read4k_qd1_p99 ns lower none 0 3
blk_read4k_qd32 ops/s higher none 0 3
blk_read4k_qd1_confined ns lower none 0 3
blk_read4k_qd1_p99_confined ns lower none 0 3
blk_read4k_qd32_confined ops/s higher none 0 3
net_rtt ns lower none 0 3
net_rtt_p99 ns lower none 0 3
net_tx frames/s higher none 0 3
net_rtt_confined ns lower none 0 3
net_rtt_p99_confined ns lower none 0 3
net_tx_confined frames/s higher none 0 3
spawn ns lower none 0 3
spawn_p99 ns lower none 0 3
sched_latency_p999 ns lower none 0 3 40
sched_latency_max ns lower none 0 3 40
http_p50 ns lower none 0 4
http_p99 ns lower none 0 4
tcp_cpu_gb ms lower none 0 4
boot_server ms lower none 0 4
fs_open_read_close ns lower max 2000 5
fs_write4k_sync_p99 ns lower none 0 5
fs_metadata_ops ops/s higher min 400000 5'

runs=5 out="" update=0 compare="" sweep="" only="" aa=0 steps=0 now=0
while [ $# -gt 0 ]; do
  case "$1" in
    --runs) [ $# -ge 2 ] || die "--runs needs a value"; runs=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || die "--out needs a file"; out=$2; shift 2 ;;
    --update-ratchet) update=1; shift ;;
    --only) [ $# -ge 2 ] || die "--only needs metric prefixes"; only=$2; shift 2 ;;
    --now) now=1; shift ;;
    --fresh) FRESH=1; shift ;;
    --compare) [ $# -ge 2 ] || die "--compare needs commits of the kernel repository, a range of them, or kernel checkouts"; compare=$2; shift 2 ;;
    --aa) aa=1; shift ;;
    --steps) steps=1; shift ;;
    --sweep) [ $# -ge 2 ] && [[ $2 =~ ^[A-Z_]+=[0-9]+(,[0-9]+)*$ ]] || die "--sweep needs NAME=value[,value...]"; sweep=$2; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
case "$runs" in ''|0|*[!0-9]*) die "--runs must be a positive number" ;; esac
command -v jq >/dev/null || die "jq is not installed (run tools/init.sh)"

OS=$(checkout_of os)
RATCHET=$OS/bench/ratchet.tsv
ROOFLINE=$OS/bench/roofline.tsv
OPEN=$OS/bench/open.tsv
ms=$(milestone)
mkdir -p "$LOGS/bench"
new_run
evidence_init
pass=0 fail=0 skipped=0
wanted() {
  local p
  [ -z "$only" ] && return 0
  for p in ${only//,/ }; do case "$1" in "$p"*) return 0 ;; esac; done
  return 1
}
group_of() { case "$1" in insns_*) echo counts ;; fs_*) echo fs ;; blk_*|net_*|spawn|spawn_*) echo io ;; http_*|tcp_*|boot_server) echo server ;; *) echo kernel ;; esac; }
accel=tcg; have_kvm && accel=kvm
SMP=${SILICA_BENCH_SMP:-8} MEM=${SILICA_BENCH_MEM:-512}

finish() {
  echo "RESULT: pass=$pass fail=$fail skipped=$skipped time=$((SECONDS - start))"
  [ "$fail" = 0 ] || exit 1
  exit 0
}
ok() { echo "bench: $1"; pass=$((pass + 1)); }
gated() { [ $accel = kvm ] || [ "${1#insns_}" != "$1" ]; }
enforce() {
  if [ "$ms" -ge "$2" ] && gated "$1"; then echo "ERROR: bench::$1: $3"; fail=$((fail + 1))
  else echo "SKIP: bench: $1: $3 (required from M$2 under KVM)"; skipped=$((skipped + 1)); fi
}
declare -A missed=()
miss() {
  missed[$1]=1
  if gated "$1"; then echo "ERROR: bench::$1: $2"; fail=$((fail + 1))
  else echo "SKIP: bench: $1: $2 (timings are gated under KVM only)"; skipped=$((skipped + 1)); fi
}
fmt() { awk -v x="$1" 'BEGIN { printf "%.4g", x }'; }

pin=${SILICA_BENCH_CPUS:-$(fastest_cpus "$SMP")}
tap=silica-bench0 netargs=() echo_pid=""
echo_cpu=$(fastest_cpus "$((SMP + 1))" | tr , '\n' | grep -vxF -f <(echo "$pin" | tr , '\n') | head -n 1)
pins=$(echo "$pin" | tr , '\n')
io_cpu=$(siblings_of "$(tail -n 1 <<<"$pins")")
net_cpu=$(siblings_of "$(tail -n 2 <<<"$pins" | head -n 1)")
rest=$(grep -vxF -f <(printf '%s\n' $pins $(siblings_of "$pin" | tr , ' ') "$echo_cpu") \
  <(ls -d /sys/devices/system/cpu/cpu[0-9]* | sed 's/.*cpu//' | sort -n) | paste -sd, -)
emu=${SILICA_BENCH_EMULATOR_CPUS:-$(echo "$io_cpu,$net_cpu,${rest:-$(siblings_of "$pin")}" | sed 's/^,*//; s/,,*/,/g; s/,$//')}
disk_props=event_idx=off
policy=$LOGS/bench/host-policy tuned=no
mkdir -p "$LOGS/bench"
host_restore "$policy"
[ -n "${SILICA_BENCH_IMG:-}" ] && tuned=stub
can_sudo=no; sudo -n true 2>/dev/null && can_sudo=yes
[ $accel = kvm ] && [ -n "$pin" ] && [ $tuned = no ] && [ $can_sudo = yes ] && tuned=yes
held_host=0
desk_in_use() {
  local s
  command -v loginctl >/dev/null || return 1
  for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }'); do
    [ "$(loginctl show-session "$s" -p Active --value 2>/dev/null)" = yes ] || continue
    case "$(loginctl show-session "$s" -p Type --value 2>/dev/null)" in wayland|x11) return 0 ;; esac
  done
  return 1
}
hold_host() {
  [ $held_host = 0 ] || return 0
  held_host=1
  if [ $tuned != stub ] && [ $now = 0 ] && desk_in_use; then
    err "a graphical desktop session is active on this machine, and timed boots take the machine over (turbo off, eight processors busy, a real-time echo): not started. Run on a headless host, or with --now if you explicitly want to disturb the desktop. (--only insns counts instructions and disturbs nobody.)"
    quit 2
  fi
  [ $tuned = yes ] || { [ $tuned = stub ] || echo "bench: host not tuned (needs KVM and passwordless sudo) so timings carry its power-saving policy"; return 0; }
  trap 'host_restore "$policy"; net_down' EXIT
  trap 'exit 130' INT TERM
  host_tune "$pin${echo_cpu:+,$echo_cpu}" "$policy" || { host_restore "$policy"; err "cannot hold the host still (host_tune failed)"; exit 2; }
  if [ "${SILICA_BENCH_SHIELD:-0}" = 1 ]; then
    host_shield "$pin${echo_cpu:+,$echo_cpu}" "$policy" || { host_restore "$policy"; err "cannot keep the host's other programs off the timed processors (host_shield failed)"; exit 2; }
  fi
}

net_ok=no; [ -z "${SILICA_BENCH_IMG:-}" ] && [ -n "$echo_cpu" ] && [ $can_sudo = yes ] && net_ok=yes
net_up() {
  [ $net_ok = yes ] || return 1
  [ -z "$echo_pid" ] || return 0
  gcc -O2 -Wall -o "$RUN/echo" "$OS/bench/net/echo.c" >>"$LOGS/bench/echo.log" 2>&1 || return 1
  ip link show "$tap" >/dev/null 2>&1 || sudo -n ip tuntap add dev "$tap" mode tap user "$(id -un)" || return 1
  sudo -n ip link set "$tap" up && sudo -n sysctl -q -w "net.ipv6.conf.$tap.disable_ipv6=1" || return 1
  sudo -n taskset -c "$echo_cpu" chrt -f 50 "$RUN/echo" "$tap" >>"$LOGS/bench/echo.log" 2>&1 &
  echo_pid=$!
}
net_down() { [ -z "$echo_pid" ] || sudo -n pkill -P "$echo_pid" 2>/dev/null; echo_pid=""; }
[ $net_ok = yes ] && netargs=(--net "tap:$tap")
quit() { echo "RESULT: pass=$pass fail=1 skipped=$skipped time=$((SECONDS - start))"; exit "$1"; }

busy_now() { awk '$1 == "cpu" { printf "%.2f", ($2 + $3 + $4 + $7 + $8 + $9) / 100; exit }' /proc/stat; }
ours_now() {
  local e=0
  [ -z "$echo_pid" ] || e=$(ps -o cputimes= --ppid "$echo_pid" 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
  times >"$RUN/times"
  ours=$(awk -v e="$e" '{ for (i = 1; i <= NF; i++) { split($i, a, /[ms]/); s += a[1] * 60 + a[2] } } END { printf "%.2f", s + e }' "$RUN/times")
}
watch_start() { ours_now; w_busy=$(busy_now) w_ours=$ours w_at=$EPOCHREALTIME; }
watch_end() {
  ours_now
  host_other=$(awk -v b0="$w_busy" -v b1="$(busy_now)" -v o0="$w_ours" -v o1="$ours" -v t0="$w_at" -v t1="$EPOCHREALTIME" \
    'BEGIN { d = t1 - t0; x = (d > 0) ? ((b1 - b0) - (o1 - o0)) / d : 0; printf "%.2f", (x > 0 ? x : 0) }')
}

boot() {
  local sys=$1 img=$2 i=$3 vals=${4:-$1} machine=${5:-iommu} keep=${6:-all} ser=$RUN/$1.$3.serial st=$RUN/$1.$3.stamp qlog=$LOGS/bench/$1.$3.log rc t0 t1
  local -a margs=()
  [ "$machine" = plain ] && margs=(--no-iommu)
  if [ "$keep" != all ] && [ "$net_ok" = no ]; then margs+=(--net user); fi
  "$TOOLS/qemu.sh" --image "$img" --serial "$ser" --stamp "$st" --timeout "${SILICA_BENCH_TIMEOUT:-300}" \
    --smp "$SMP" --mem "$MEM" ${pin:+--pin "$pin"} ${pin:+${emu:+--emulator "$emu"}} --disk-props "$disk_props" "${margs[@]+"${margs[@]}"}" "${netargs[@]+"${netargs[@]}"}" ${bootdisk:+--disk "$bootdisk"} ${SILICA_BENCH_MACHINE:-} >"$qlog" 2>&1
  rc=$?
  if [ $rc = 2 ]; then err "$sys: qemu.sh setup error: $(head -c 200 "$qlog" | tr '\n' ' ')"; quit 2; fi
  if ! serial_has "$ser" -x 'BENCH DONE'; then
    echo "ERROR: bench::$sys: run $i did not finish (qemu.sh exit $rc, no BENCH DONE; serial $ser)"
    quit 1
  fi
  tr -d '\r' <"$ser" | awk -v k="$keep" '$1 == "BENCH" && NF == 4 && $3 ~ /^[0-9]+([.][0-9]+)?$/ {
      if (k == "blk" && $2 !~ /^(blk_|net_|spawn($|_))/) next
      if (k == "confined" && $2 !~ /^(blk_|net_)/) next
      if (k == "fs" && $2 !~ /^fs_/) next
      print (k == "confined" ? $2 "_confined" : $2), $3, $4 }' >>"$RUN/$vals.values"
  [ "$keep" = all ] || return 0
  t0=$(tr -d '\r' <"$st" | awk '/BdsDxe: starting/ { print $1; exit }')
  tq=$(awk '$2 == "QEMU" && $3 == "START" { print $1; exit }' "$st")
  t1=$(tr -d '\r' <"$st" | awk '$2 == "BENCH" && $3 == "MARK" { print $1; exit }')
  [ -n "$t0" ] && [ -n "$t1" ] && awk -v a="$t0" -v b="$t1" 'BEGIN { printf "boot_userspace %.3f ms\n", (b - a) * 1000 }' >>"$RUN/$vals.values"
  [ -n "$tq" ] && [ -n "$t0" ] && awk -v a="$tq" -v b="$t0" 'BEGIN { printf "firmware %.3f ms\n", (b - a) * 1000 }' >>"$RUN/$vals.values"
}
srvtap=silica-srv0 srvhost=10.214.15.1 srvguest=10.214.15.2
srv_cpu=$(fastest_cpus "$((SMP + 2))" | tr , '\n' | grep -vxF -f <(printf '%s\n' $pins "$echo_cpu") | head -n 1)
boot_server() {
  local sys=$1 img=$2 i=$3 vals=$4 ser=$RUN/$1.$3.serial st=$RUN/$1.$3.stamp qlog=$LOGS/bench/$1.$3.log q qpid out t0 poll
  if ip link show "$srvtap" 2>/dev/null | grep -q LOWER_UP; then
    sudo -n ip link del "$srvtap" 2>/dev/null || true
  fi
  if ! ip link show "$srvtap" >/dev/null 2>&1; then
    sudo -n ip tuntap add dev "$srvtap" mode tap user "$(id -un)" && sudo -n ip addr add "$srvhost/24" dev "$srvtap" \
      && sudo -n sysctl -q -w "net.ipv6.conf.$srvtap.disable_ipv6=1" || { err "cannot make the server benchmarks' tap $srvtap"; quit 2; }
  fi
  sudo -n ip link set "$srvtap" up
  "$TOOLS/qemu.sh" --image "$img" --serial "$ser" --stamp "$st" --timeout "${SILICA_BENCH_TIMEOUT:-300}" \
    --smp "$SMP" --mem "$MEM" ${pin:+--pin "$pin"} ${pin:+${emu:+--emulator "$emu"}} --disk-props "$disk_props" \
    --net "tap:$srvtap" ${SILICA_BENCH_MACHINE:-} >"$qlog" 2>&1 &
  q=$!
  tb() { ${srv_cpu:+taskset -c "$srv_cpu"} "$tcpbench" "$srvguest:80" "$@"; }
  fail_run() {
    [ -n "${qpid:-}" ] || qpid=$(pgrep -f "$QEMU_AMD64.*$srvtap" | head -n 1)
    [ -z "${qpid:-}" ] || kill "$qpid" 2>/dev/null
    kill "$q" 2>/dev/null; wait "$q" 2>/dev/null
    echo "ERROR: bench::$sys: run $i: $1 (serial $ser)"; quit 1
  }
  out=$(tb ready 60) || fail_run "no first answer: $out"
  t0=$(tr -d '\r' <"$st" | awk '/BdsDxe: starting/ { print $1; exit }')
  [ -n "$t0" ] && awk -v a="$t0" -v b="${out#ready }" 'BEGIN { printf "boot_server %.3f ms\n", (b - a) * 1000 }' >>"$RUN/$vals.values"
  qpid=$(pgrep -f "$QEMU_AMD64.*$srvtap" | head -n 1)
  out=$(tb http 64 5000 10) || fail_run "$(grep -m1 ERROR <<<"$out")"
  awk '$1 == "BENCH" { print $2, $3, $4 }' <<<"$out" >>"$RUN/$vals.values"
  poll=$(cat /sys/module/kvm/parameters/halt_poll_ns)
  echo 0 | sudo -n tee /sys/module/kvm/parameters/halt_poll_ns >/dev/null
  out=$(tb bulk 1024 200 "$qpid"); rc=$?
  echo "$poll" | sudo -n tee /sys/module/kvm/parameters/halt_poll_ns >/dev/null
  [ $rc = 0 ] || fail_run "$(grep -m1 ERROR <<<"$out")"
  awk '$1 == "BENCH" { print $2, $3, $4 }' <<<"$out" >>"$RUN/$vals.values"
  { exec 3<>"/dev/tcp/$srvguest/80" && printf 'GET /quit HTTP/1.1\r\nHost: guest\r\n\r\n' >&3 && timeout 5 cat <&3 >/dev/null; exec 3>&-; } 2>/dev/null
  wait "$q"
}
COUNT_SPECS=("null null_syscall 22000 1" "ipc ipc_roundtrip 22000 1" "ctx ctx_switch 44000 1" "notify notify_roundtrip 22000 1" "fault page_fault 2048 16")
count_start() {
  local label=$1 spec b name per more n img
  [ -z "${SILICA_BENCH_COUNTS:-}" ] || return 0
  for spec in "${COUNT_SPECS[@]}"; do
    read -r b name per more <<<"$spec"
    for n in 1 $((1 + more)); do
      img=$(PIECES_ONCE=1 PIECES_DIR=$RUN/v.$label UNIT_DIR=$RUN/count.$label.$b.$n build_image amd64 "$LOGS/bench/count.$label.$b.$n.build.log" "bench=$b:$n") ||
        { err "cannot build the counting image of $label (log: $LOGS/bench/count.$label.$b.$n.build.log)"; quit 2; }
      while [ "$(jobs -rp | wc -l)" -ge "$(nproc)" ]; do wait -n 2>/dev/null || break; done
      "$TOOLS/profile.sh" --count --bench "$b" --times "$n" --image "$img" --out "$RUN/count.$label.$b.$n" >"$RUN/count.$label.$b.$n.out" 2>&1 &
    done
  done
}
count_finish() {
  local label=$1 to=$2 spec b name per more one two n failed=0
  : >"$to"
  for spec in "${COUNT_SPECS[@]}"; do
    read -r b name per more <<<"$spec"
    if [ -n "${SILICA_BENCH_COUNTS:-}" ]; then
      if ! awk -v key="insns_$name" '$1 == key && $2 ~ /^[0-9]+([.][0-9]+)?$/ && $3 == "insns" { print; found++ } END { exit found != 1 }' "$SILICA_BENCH_COUNTS" >>"$to"; then
        err "missing or invalid insns_$name for $label"; failed=1
      fi
      continue
    fi
    one=$(awk '$1 == "COUNT" { print $2 }' "$RUN/count.$label.$b.1.out" 2>/dev/null)
    two=$(awk '$1 == "COUNT" { print $2 }' "$RUN/count.$label.$b.$((1 + more)).out" 2>/dev/null)
    if [ -z "$one" ] || [ -z "$two" ]; then
      for n in 1 $((1 + more)); do cp "$RUN/count.$label.$b.$n.out" "$LOGS/bench/count.$label.$b.$n.log"; done
      err "no insns_$name for $label (logs $LOGS/bench/count.$label.$b.*.log)"; failed=1; continue
    fi
    awk -v a="$one" -v b="$two" -v p="$((per * more))" -v n="$name" 'BEGIN { printf "insns_%s %.1f insns\n", n, (b - a) / p }' >>"$to"
  done
  return "$failed"
}
LIB=(path:os:tools/lib/common.sh path:os:tools/lib/build.sh)
IN_COUNTS=(repo+:kernel crate:os:silica-image "${LIB[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools path:os:tools/profile host:qemu-amd64 fn:count_start fn:count_finish
  "specs:$(IFS='|'; echo "${COUNT_SPECS[*]}" | tr ' ' _)" "file:${SILICA_BENCH_COUNTS:-}")

if [ -z "$compare$sweep" ]; then
  stubbed=${SILICA_BENCH_IMG:+1}
  need_kernel=0 need_io=0 need_counts=0 need_server=0 need_fs=0
  while read -r name _; do
    wanted "$name" || continue
    eval "need_$(group_of "$name")=1"
  done <<<"$METRICS"
  [ -z "$stubbed" ] || { need_io=0; need_server=0; need_fs=0; }
  [ $((need_kernel + need_io + need_counts + need_server + need_fs)) -gt 0 ] || die "--only $only names no metric"
  MACHINE=("${LIB[@]}" path:os:tools/dev path:os:host-tools/src/dev repo:devtools host:qemu-amd64 host:cpu fn:boot env:SILICA_BENCH_MACHINE
    "machine:accel=$accel smp=$SMP mem=$MEM pin=$pin tuned=$tuned net=$net_ok"
    "tune:$(env | grep '^SILICA_TUNE_' | sort | paste -sd, -)")
  IN_KERNEL=(repo+:kernel crate:os:silica-image "${MACHINE[@]}" "runs:$runs" "file:${SILICA_BENCH_IMG:-}")
  IN_IO=(repo+:system repo+:kernel path:os:bench/net crate:os:silica-image "${MACHINE[@]}" "runs:$runs")
  do_kernel=0 do_io=0 do_counts=0 do_server=0 do_fs=0
  kept bench.kernel "${IN_KERNEL[@]}" || do_kernel=$need_kernel; f_kernel=$EV_FILE k_kernel=$EV_KEY t_kernel=$EV_TEXT
  kept bench.io "${IN_IO[@]}" || do_io=$need_io; f_io=$EV_FILE k_io=$EV_KEY t_io=$EV_TEXT
  IN_SERVER=(repo+:system repo+:kernel crate:os:silica-image crate:os:silica-host fn:boot_server "${MACHINE[@]}" "runs:$runs")
  kept bench.server "${IN_SERVER[@]}" || do_server=$need_server; f_server=$EV_FILE k_server=$EV_KEY t_server=$EV_TEXT
  IN_FS=(repo+:system repo+:kernel crate:os:silica-image crate:os:silica-host "${MACHINE[@]}" "runs:$runs")
  kept bench.fs "${IN_FS[@]}" || do_fs=$need_fs; f_fs=$EV_FILE k_fs=$EV_KEY t_fs=$EV_TEXT
  kept bench.counts "${IN_COUNTS[@]}" "tune:$(env | grep '^SILICA_TUNE_' | sort | paste -sd, -)" || do_counts=$need_counts; f_counts=$EV_FILE k_counts=$EV_KEY t_counts=$EV_TEXT

  silica="" silica_sys=""
  if [ $do_kernel = 1 ]; then
    log=$LOGS/bench/build.silica.log
    silica=${SILICA_BENCH_IMG:-$(build_image amd64 "$log" bench)} && [ -f "$silica" ] || { err "cannot build the Silica benchmark image (log: $log)"; quit 2; }
  fi
  if [ $do_io = 1 ]; then
    log=$LOGS/bench/build.silica-system.log
    silica_sys=$(build_system_image amd64 "$log" "checks=spawn,block,net off=netd bench") && [ -f "$silica_sys" ] || { err "cannot build the Silica system image (log: $log)"; quit 2; }
  fi
  if [ $do_server = 1 ]; then
    log=$LOGS/bench/build.silica-server.log
    silica_srv=$(build_system_image amd64 "$log" "checks=http httpd.quit=allowed netd.address=$srvguest/24 netd.router=$srvhost") && [ -f "$silica_srv" ] \
      || { err "cannot build the Silica server image (log: $log)"; quit 2; }
    tcpbench=$(host_tool tcpbench "$log") || { err "cannot build tcpbench (log: $log)"; quit 2; }
  fi
  if [ $do_fs = 1 ]; then
    log=$LOGS/bench/build.silica-fs.log
    silica_fs=$(build_system_image amd64 "$log" "checks=fsbench off=netd bench") && [ -f "$silica_fs" ] \
      || { err "cannot build the Silica filesystem image (log: $log)"; quit 2; }
    gptdisk=$(host_tool gptdisk "$log") || { err "cannot build gptdisk (log: $log)"; quit 2; }
  fi
  [ $do_counts = 0 ] || { count_start silica; wait; count_finish silica "$RUN/counts.values" || quit 1; keep bench.counts "$k_counts" "$t_counts" "$RUN/counts.values"; }
  if [ $((do_kernel + do_io + do_server + do_fs)) -gt 0 ]; then
    hold_host
    [ -n "$stubbed" ] || net_up || echo "bench: no network benchmarks (the tap and the host's echo need passwordless sudo and a spare processor)"
    watch_start
    for ((i = 1; i <= runs; i++)); do
      [ $do_kernel = 0 ] || boot silica "$silica" "$i" kernel
      if [ $do_io = 1 ]; then
        boot silica-system "$silica_sys" "$i" io plain blk
        boot silica-system-confined "$silica_sys" "$i" io iommu confined
      fi
      [ $do_server = 0 ] || boot_server silica-server "$silica_srv" "$i" server
      if [ $do_fs = 1 ]; then
        rm -f "$RUN/fs.disk" && "$gptdisk" "$RUN/fs.disk" data 256 >/dev/null || { err "gptdisk failed"; quit 2; }
        bootdisk=$RUN/fs.disk boot silica-fs "$silica_fs" "$i" fs plain fs
      fi
    done
    watch_end
    echo "bench: other programs kept $host_other of the host's processors busy during the timed boots"
    for part in kernel io server fs; do [ ! -s "$RUN/$part.values" ] || echo "host_other $host_other cpus" >>"$RUN/$part.values"; done
    [ $do_kernel = 0 ] || keep bench.kernel "$k_kernel" "$t_kernel" "$RUN/kernel.values"
    [ $do_io = 0 ] || keep bench.io "$k_io" "$t_io" "$RUN/io.values"
    [ $do_server = 0 ] || keep bench.server "$k_server" "$t_server" "$RUN/server.values"
    [ $do_fs = 0 ] || keep bench.fs "$k_fs" "$t_fs" "$RUN/fs.values"
  fi
  : >"$RUN/silica.values"; note=""
  for part in kernel io counts server fs; do
    eval "f=\$f_$part do=\$do_$part need=\$need_$part"
    [ "$need" = 1 ] || continue
    [ "$do" = 1 ] || { [ -f "$f" ] && grep -v '^#' "$f" >"$RUN/$part.values" && note="$note $part ($(kept_at "$f"))"; }
    cat "$RUN/$part.values" >>"$RUN/silica.values" 2>/dev/null
  done
  [ -z "$note" ] || echo "bench: not measured again, their inputs being what they were when measured -$note"
fi

stat() {
  awk -v m="$2" '$1 == m { print $2 }' "$RUN/$1.values" | sort -g | awk '
    { v[NR] = $1 }
    END { if (!NR) exit; med = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
      for (i = 1; i <= NR; i++) { d[i] = v[i] - med; if (d[i] < 0) d[i] = -d[i] }
      n = asort(d); mad = (n % 2) ? d[(n + 1) / 2] : (d[n / 2] + d[n / 2 + 1]) / 2
      print med, mad }'
}
if [ -n "$compare$sweep" ]; then
  labels=() vdirs=() vtunes=() legend=()
  add_variant() { labels+=("$1"); vdirs+=("$2"); vtunes+=("${3:-}"); }
  cmp_repo=kernel
  if [[ "$compare" == system:* ]]; then cmp_repo=system; compare=${compare#system:}; fi
  here=$(checkout_of "$cmp_repo")
  if [ -n "$compare" ]; then
    slot=0
    for ref in ${compare//,/ }; do
      ref=${ref#system:}
      if [ -d "$ref" ]; then
        d=$(realdir "$ref"); [ -f "$d/Cargo.toml" ] || die "--compare: $ref is not a $cmp_repo checkout"
        add_variant "$(basename "$(dirname "$d")")" "$d"; legend+=("${labels[-1]} is $cmp_repo in $d")
        continue
      fi
      case "$ref" in *..*) revs=$(git -C "$here" rev-list --reverse "$ref" 2>/dev/null) || die "--compare: $cmp_repo has no range $ref" ;;
        *) revs=$(git -C "$here" rev-parse --verify --quiet "$ref^{commit}") || die "--compare: $cmp_repo has no commit $ref" ;; esac
      for rev in $revs; do
        slot=$((slot + 1)); d=$OUTBASE/bench-variants/$slot/$cmp_repo
        if [ -d "$d" ]; then git -C "$d" checkout -q --detach "$rev"
        else mkdir -p "$(dirname "$d")" && git -C "$here" worktree add -q --detach "$d" "$rev"; fi || die "--compare: cannot check out $rev in $d"
        add_variant "${rev:0:7}" "$d"; legend+=("$(git -C "$here" log -1 --format='%h %s' "$rev" | cut -c1-110)")
      done
    done
    add_variant new ""; legend+=("new is the working tree")
  else
    for v in $(echo "${sweep#*=}" | tr , ' '); do add_variant "${sweep%%=*}-$v" "" "${sweep%%=*}=$v"; done
  fi
  [ $aa = 0 ] || { add_variant again "${vdirs[0]}" "${vtunes[0]}"; legend+=("again is ${labels[0]} measured a second time (what the instrument shows when nothing changed)"); }
  tree_here=${TREE[$cmp_repo]:-} objects_here=${EV_OBJECTS[$cmp_repo]:-}
  select_variant() {
    deselect_variant
    if [ -n "${vdirs[$1]}" ]; then
      SRC[$cmp_repo]=${vdirs[$1]}
      EV_OBJECTS[$cmp_repo]=$(git -C "${vdirs[$1]}" rev-parse --path-format=absolute --git-path objects)
      TREE[$cmp_repo]=$(tree_now "$cmp_repo")
    fi
    [ -z "${vtunes[$1]}" ] || export "SILICA_TUNE_${vtunes[$1]}"
  }
  deselect_variant() {
    local n
    unset "SRC[$cmp_repo]" "EV_MEMO[repo+:$cmp_repo]" "EV_MEMO[repo:$cmp_repo]"; EV_KEYS=()
    TREE[$cmp_repo]=$tree_here; EV_OBJECTS[$cmp_repo]=$objects_here
    for n in "${vtunes[@]}"; do [ -z "$n" ] || unset "SILICA_TUNE_${n%%=*}"; done
  }
  want_counts=0 want_timings=0 want_io=0 want_fs=0
  while read -r name _; do
    wanted "$name" || continue
    case "$name" in insns_*) want_counts=1 ;; blk_*|net_*) want_io=1 ;; fs_*) want_fs=1 ;; *) want_timings=1 ;; esac
  done <<<"$METRICS"
  [ $((want_counts + want_timings + want_io + want_fs)) -gt 0 ] || die "--only $only names no metric to measure"
  if [ $want_counts = 1 ]; then
    counting=() ckey=() ctext=()
    declare -A first_with=()
    for n in "${!labels[@]}"; do
      v=${labels[$n]}; select_variant "$n"
      if kept bench.counts "${IN_COUNTS[@]}" "tune:${vtunes[$n]}"; then grep -v '^#' "$EV_FILE" >"$RUN/$v.values"
      elif [ -n "${first_with[$EV_KEY]:-}" ] && [ "$v" != again ]; then ckey[$n]="same as ${first_with[$EV_KEY]}"
      else counting+=("$n"); ckey[$n]=$EV_KEY; ctext[$n]=$EV_TEXT; first_with[$EV_KEY]=$v; count_start "$v"; fi
    done
    deselect_variant
    wait
    for n in "${counting[@]+"${counting[@]}"}"; do
      v=${labels[$n]}
      count_finish "$v" "$RUN/$v.values" || quit 1
      keep bench.counts "${ckey[$n]}" "${ctext[$n]}" "$RUN/$v.values"
    done
    for n in "${!labels[@]}"; do
      case "${ckey[$n]:-}" in "same as "*) cp "$RUN/${ckey[$n]#same as }.values" "$RUN/${labels[$n]}.values" ;; esac
    done
    echo "bench: instruction counts of ${#labels[@]} kernels, ${#counting[@]} counted now and the rest kept from when they were"
  fi
  if [ $want_timings = 1 ]; then
    for n in "${!labels[@]}"; do
      v=${labels[$n]}; select_variant "$n"
      ( img=$(UNIT_DIR=$RUN/v.$v.image build_image amd64 "$LOGS/bench/build.$v.log" bench) && cp "$img" "$RUN/$v.img" ) &
      [ -n "${vdirs[$n]}" ] || wait
    done
    deselect_variant
    wait
    for v in "${labels[@]}"; do [ -f "$RUN/$v.img" ] || { err "cannot build the variant $v (log: $LOGS/bench/build.$v.log)"; exit 2; }; done
    hold_host
    [ $tuned = no ] && echo "bench: host not held still, so differences of a few percent mean nothing"
    for ((i = 1; i <= runs; i++)); do
      for ((j = 0; j < ${#labels[@]}; j++)); do v=${labels[$(((i - 1 + j) % ${#labels[@]}))]}; boot "$v" "$RUN/$v.img" "$i"; done
    done
  fi
  if [ $want_io = 1 ]; then
    for n in "${!labels[@]}"; do
      v=${labels[$n]}; select_variant "$n"
      ( img=$(UNIT_DIR=$RUN/v.$v.system build_system_image amd64 "$LOGS/bench/build.$v.system.log" "checks=block,net off=netd bench") && cp "$img" "$RUN/$v.system.img" ) &
      [ -n "${vdirs[$n]}" ] || wait
    done
    deselect_variant
    wait
    for v in "${labels[@]}"; do [ -f "$RUN/$v.system.img" ] || { err "cannot build the system image of $v (log: $LOGS/bench/build.$v.system.log)"; exit 2; }; done
    hold_host
    [ $tuned = no ] && echo "bench: host not held still, so differences of a few percent mean nothing"
    [ -n "${SILICA_BENCH_IMG:-}" ] || net_up || echo "bench: no network benchmarks (the tap and the host's echo need passwordless sudo and a spare processor)"
    for ((i = 1; i <= runs; i++)); do
      for ((j = 0; j < ${#labels[@]}; j++)); do
        v=${labels[$(((i - 1 + j) % ${#labels[@]}))]}
        boot "$v-system" "$RUN/$v.system.img" "$i" "$v" plain blk
        boot "$v-confined" "$RUN/$v.system.img" "$i" "$v" iommu confined
      done
    done
  fi
  if [ $want_fs = 1 ]; then
    gptdisk=$(host_tool gptdisk "$LOGS/bench/build.gptdisk.log") || { err "cannot build gptdisk"; exit 2; }
    for n in "${!labels[@]}"; do
      v=${labels[$n]}; select_variant "$n"
      ( img=$(UNIT_DIR=$RUN/v.$v.fs build_system_image amd64 "$LOGS/bench/build.$v.fs.log" "checks=fsbench off=netd bench") && cp "$img" "$RUN/$v.fs.img" ) &
      [ -n "${vdirs[$n]}" ] || wait
    done
    deselect_variant
    wait
    for v in "${labels[@]}"; do [ -f "$RUN/$v.fs.img" ] || { err "cannot build the fs image of $v (log: $LOGS/bench/build.$v.fs.log)"; exit 2; }; done
    hold_host
    [ $tuned = no ] && echo "bench: host not held still, so differences of a few percent mean nothing"
    for ((i = 1; i <= runs; i++)); do
      for ((j = 0; j < ${#labels[@]}; j++)); do
        v=${labels[$(((i - 1 + j) % ${#labels[@]}))]}
        rm -f "$RUN/fs.$v.disk" && "$gptdisk" "$RUN/fs.$v.disk" data 256 >/dev/null || { err "gptdisk failed"; exit 2; }
        bootdisk=$RUN/fs.$v.disk boot "$v-fs" "$RUN/$v.fs.img" "$i" "$v" plain fs
      done
    done
  fi
  for l in "${legend[@]}"; do echo "bench: $l"; done
  printf '%-22s %-6s' metric unit; for v in "${labels[@]}"; do printf ' %24s' "$v"; done; echo
  while read -r name unit better _; do
    wanted "$name" || continue
    line=$(printf '%-22s %-6s' "$name" "$unit") first="" fmad="" any=0
    for v in "${labels[@]}"; do
      read -r m mad <<<"$(stat "$v" "$name")"
      if [ -z "${m:-}" ]; then cell=-
      elif [ -z "$first" ]; then first=$m fmad=$mad any=1; cell=$(fmt "$m")
      else
        any=1
        cell=$(awk -v m="$m" -v d="$mad" -v f="$first" -v fd="$fmad" -v b="$better" -v u="$unit" 'BEGIN {
          c = (f != 0) ? (m - f) / f * 100 : 0; diff = m - f; if (diff < 0) diff = -diff
          tag = (diff <= 3 * (d + fd) + (u == "insns" ? 1 : 0)) ? "~" : (((b == "lower") == (m < f)) ? "better" : "worse")
          printf "%.5g (%+.1f%% %s)", m, c, tag }')
        [ $steps = 0 ] || { first=$m fmad=$mad; }
      fi
      line+=$(printf ' %24s' "$cell")
    done
    [ $any = 1 ] && echo "$line"
  done <<<"$METRICS"
  if [ -n "$out" ]; then
    cmp_rows=()
    while read -r name unit better _; do
      wanted "$name" || continue
      vals=()
      for v in "${labels[@]}"; do
        read -r m mad <<<"$(stat "$v" "$name")"
        vals+=("$(jq -cn --arg v "$v" --arg m "${m:-}" --arg d "${mad:-}" '{key: $v, value: (if $m == "" then null else {median: ($m | tonumber), noise: ($d | tonumber)} end)}')")
      done
      cmp_rows+=("$(printf '%s\n' "${vals[@]}" | jq -s --arg n "$name" --arg u "$unit" --arg b "$better" '{key: $n, value: {unit: $u, better: $b, variants: from_entries}}')")
    done <<<"$METRICS"
    printf '%s\n' "${cmp_rows[@]+"${cmp_rows[@]}"}" | jq -s --argjson ms "$ms" --arg accel "$accel" --argjson runs "$runs" '{schema: 2, mode: "compare", milestone: $ms, accel: $accel, runs: $runs, metrics: from_entries}' >"$out" 2>/dev/null ||
      echo "ERROR: bench: cannot write $out"
    echo "bench: results in $out"
  fi
  echo "RESULT: pass=1 fail=0 skipped=0 time=$((SECONDS - start))"
  [ -z "${SILICA_KEEP_RUN:-}" ] && rm -rf "$RUN"
  exit 0
fi

ratchet_row() { [ -f "$RATCHET" ] && awk -F'\t' -v m="$1" '$1 == m { print; exit }' "$RATCHET"; }
roofline_floor() { [ -f "$ROOFLINE" ] && awk -F'\t' -v m="$1" '$1 == m && $3 ~ /^[0-9]+([.][0-9]+)?$/ { print $3; exit }' "$ROOFLINE"; }
host=${SILICA_BENCH_HOST:-$(LC_ALL=C lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1 | tr -s ' ' '_')}
host=${host:-unknown}
[ "$tuned" = yes ] && host=$host+tuned
[ "$tuned" = yes ] && [ "${SILICA_BENCH_SHIELD:-0}" = 1 ] && host=$host+shielded

open_row() { [ -f "$OPEN" ] && awk -F'\t' -v m="$1" -v k="$2" '$1 == m && $2 == k { print $3, $4; exit }' "$OPEN"; }
declaring() { [ -n "${SILICA_MILESTONE:-}" ] && [ "$ms" -ge "$1" ]; }
declare -A open_now=() judged=()
opened() {
  echo "OPEN: bench: $1: $5 (open gap, bench/open.tsv: recorded at $(fmt "$4"))"
  open_now[$1,$2]=$3; skipped=$((skipped + 1)); openlist="$openlist $1"
}

openlist="" results=() newratchet=$RUN/ratchet.tsv
: >"$newratchet"
while read -r name unit better gate limit from repeat; do
  wanted "$name" || { ratchet_row "$name" >>"$newratchet"; continue; }
  read -r o omad <<<"$(stat silica "$name")"
  if [ -z "${o:-}" ]; then ratchet_row "$name" >>"$newratchet"; enforce "$name" "$from" "Silica reported no value"; continue; fi
  judged[$name]=1
  desc="silica $(fmt "$o") $unit (noise $(fmt "$omad"))"
  hw_floor=$(roofline_floor "$name")
  if [ -n "$hw_floor" ] && awk -v f="$hw_floor" 'BEGIN { exit !(f > 0) }'; then
    if [ "$better" = lower ]; then
      desc="$desc, $(awk -v o="$o" -v f="$hw_floor" 'BEGIN { printf "%.2fx hw_floor (%s)", o / f, f }')"
    else
      desc="$desc, $(awk -v o="$o" -v f="$hw_floor" 'BEGIN { printf "%.1f%% of hw_floor (%s)", o / f * 100, f }')"
    fi
  fi
  IFS=$'\t' read -r _ rbest rkind rhost _ <<<"$(ratchet_row "$name")"
  mhost=$host; [ "$unit" = insns ] || [ "$unit" = x ] && mhost="-"
  results+=("$(jq -cn --arg n "$name" --arg u "$unit" --argjson o "$o" --argjson mad "$omad" --arg r "${rbest:-}" \
    '{key: $n, value: {unit: $u, silica: $o, noise: $mad, ratchet: (if $r == "" then null else ($r | tonumber) end)}}')")
  good=1
  case "$gate" in
    min) awk -v o="$o" -v x="$limit" 'BEGIN { exit !(o >= x) }' || { miss "$name" "$desc, gate: at least $limit"; good=0; } ;;
    max) awk -v o="$o" -v x="$limit" 'BEGIN { exit !(o <= x) }' || { miss "$name" "$desc, gate: at most $limit"; good=0; } ;;
  esac
  floor() { awk -v e="$1" -v b="$2" -v u="$unit" -v p="${repeat:-1}" 'BEGIN { f = (u == "insns") ? 0 : b * p / 100; if (f < 0) f = -f; print (e > f ? e : f) }'; }
  vnoise=$(awk -v m="$omad" -v u="$unit" -v n="$name" 'BEGIN { print 3 * m + (u == "insns" ? (n == "insns_page_fault" ? 2 : 1) : 0) }')
  vworse=$([ "$better" = lower ] && echo higher || echo lower)
  worse_than() { awk -v n="$1" -v b="$2" -v e="$3" -v w="$4" 'BEGIN { exit !((w == "higher") ? (n > b + e) : (n < b - e)) }'; }
  better_than() { awk -v n="$1" -v b="$2" -v w="$3" 'BEGIN { exit !((w == "higher") ? (n < b) : (n > b)) }'; }
  regressed() {
    local obound ohost
    read -r obound ohost <<<"$(open_row "$name" ratchet)"
    if [ -n "${obound:-}" ] && { [ "$ohost" = - ] || [ "$ohost" = "$host" ]; } && ! declaring "$from" && gated "$name" && ! worse_than "$1" "$obound" "$(floor "$3" "$obound")" "$4"; then
      opened "$name" ratchet "$1" "$obound" "$5"
    else miss "$name" "$5${obound:+ (an open gap recorded at $(fmt "$obound"): now worse, on another host, or a milestone is being declared)}"; fi
  }
  keep=${rbest:-$o} keep_host=${rhost:-$mhost}
  ratchet_skipped=0
  if [ -n "$rbest" ] && { [ -z "$rhost" ] || [ "$rhost" = - ] || [ "$rhost" = "$host" ]; }; then
    e=$(floor "$vnoise" "$rbest")
    if worse_than "$o" "$rbest" "$e" "$vworse"; then
      [ $good = 0 ] || regressed "$o" "$rbest" "$vnoise" "$vworse" "regression: value $(fmt "$o") $unit against its best $(fmt "$rbest") $unit (noise $(fmt "$e")); $desc"; good=0
    elif better_than "$o" "$rbest" "$vworse"; then
      keep=$o; keep_host=$mhost; desc="$desc; better than its best $(fmt "$rbest")"
    fi
  elif [ -n "$rbest" ] && [ "$gate" = none ]; then
    ratchet_skipped=1
    if [ -n "${SILICA_MILESTONE:-}" ]; then
      [ $good = 0 ] || miss "$name" "$desc; ratchet host mismatch ($rhost != $host)"
      good=0
    else
      echo "SKIP: bench: $name: $desc; ratchet host mismatch ($rhost != $host)"
      skipped=$((skipped + 1))
    fi
  fi
  printf '%s\t%s\tvalue\t%s\n' "$name" "$keep" "$keep_host" >>"$newratchet"
  [ $good = 1 ] && [ $ratchet_skipped = 0 ] && ok "$name: $desc"
done <<<"$METRICS"

[ -z "$openlist" ] || echo "bench: open gaps, no worse than recorded (bench/open.tsv; each is owed a fix or a decision) -$openlist"
med() { awk -v m=firmware '$1 == m { print $2 }' "$1" 2>/dev/null | sort -g | awk '{ v[NR] = $1 } END { if (NR) printf "%.0f", (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2 }'; }
fs=$(med "$RUN/silica.values")
[ -n "$fs" ] && echo "bench: firmware before the boot option (not Silica's, not gated) $fs ms"
if [ $update = 1 ]; then
  if [ $accel = kvm ] && [ $tuned != no ]; then
    cp "$newratchet" "$RATCHET" && echo "bench: ratchet updated: $RATCHET"
    if [ -f "$OPEN" ]; then
      while IFS= read -r line; do
        IFS=$'\t' read -r m k b h why <<<"$line"
        case "$m" in ''|'#'*) printf '%s\n' "$line"; continue ;; esac
        [ -n "${judged[$m]:-}" ] || { printf '%s\n' "$line"; continue; }
        now=${open_now[$m,$k]:-}
        if [ -z "$now" ] && [ -n "${missed[$m]:-}" ]; then
          echo "bench: open gap worse than recorded, kept: $m ($k)" >&2; printf '%s\n' "$line"; continue
        fi
        [ -n "$now" ] || { echo "bench: open gap closed, $m ($k)" >&2; continue; }
        dir=$(awk -v m="$m" '$1 == m { print ($3 == "lower") ? "higher" : "lower" }' <<<"$METRICS")
        better_than "$now" "$b" "$dir" && b=$now
        printf '%s\t%s\t%s\t%s\t%s\n' "$m" "$k" "$b" "$h" "$why"
      done <"$OPEN" >"$RUN/open.tsv" && cp "$RUN/open.tsv" "$OPEN"
    fi
  else echo "bench: ratchet not updated (needs KVM and a host held still: host_tune)"; fi
fi
if [ -z "$out" ]; then
  if [ -n "$only" ]; then out=$LOGS/bench/results.${RUN##*.}.json
  else out=$LOGS/bench/results.json; fi
fi
printf '%s\n' "${results[@]+"${results[@]}"}" | jq -s --argjson ms "$ms" --arg accel "$accel" --argjson runs "$runs" --arg pin "$pin" --arg tuned "$tuned" \
  --arg held "${note# }" '{schema: 3, milestone: $ms, accel: $accel, runs: $runs, host_cpus: $pin, host_tuned: $tuned, not_measured_again: $held, metrics: from_entries}' >"$out" 2>/dev/null ||
  echo "ERROR: bench: cannot write $out"
echo "bench: results in $out"
[ "$fail" = 0 ] && [ -z "${SILICA_KEEP_RUN:-}" ] && rm -rf "$RUN"
finish
