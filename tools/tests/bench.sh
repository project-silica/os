#!/usr/bin/env bash
# Test for tools/bench.sh (hardware-limit & self-ratchet benchmarks).
# Runs a private copy of bench.sh in a disposable fake workshop whose
# tools/qemu.sh is a stub copying canned serial transcripts and host stamps,
# verifying medians, hardware-limit gates (min/max), self-ratchet regressions,
# open gaps, evidence caching, --only filtering, and results.json schema 3.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/benchtest.XXXX") || exit 2
FX=$(cd "$FX" && pwd -P)
trap 'rm -rf "${FX:?}"' EXIT
fails=0
bad() { echo "ERROR: bench-test: $1"; fails=$((fails + 1)); }
command -v jq >/dev/null || { echo "ERROR: bench-test: jq is not installed"; exit 2; }
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  [ -z "${SILICA_REQUIRE_KVM:-}" ] || { echo "ERROR: bench-test: lost access to required KVM"; exit 1; }
  echo "bench-test: no KVM on this host: gates are not enforced here, nothing to check"
  exit 0
fi

WS=$FX/ws; OS=$WS/os; SER=$FX/serials
mkdir -p "$OS/tools" "$OS/bench" "$SER"
echo x >"$WS/bootstrap.pins"
cp -r "$SRC/lib" "$SRC/bench.sh" "$OS/tools/"
printf '# fake manifest\n' >"$OS/manifest.toml"
: >"$FX/silica.img"
cat >"$OS/tools/qemu.sh" <<STUB
#!/usr/bin/env bash
img="" ser="" st=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --image) img=\$(basename "\$2") ;; --serial) ser=\$2 ;; --stamp) st=\$2 ;;
    --no-iommu|--no-exit-device|--el2) shift; continue ;;
  esac
  shift 2
done
n=\$(( \$(cat "$FX/count.\$img" 2>/dev/null || echo 0) + 1 )); echo \$n >"$FX/count.\$img"
echo "\$img" >>"$FX/calls"
f=$SER/\$img; [ -f "\$f.\$n" ] && f=\$f.\$n
cp "\$f" "\$ser" 2>/dev/null || : >"\$ser"
ms=\$(cat "$SER/\$img.boot" 2>/dev/null || echo 25)
printf '1000.000000 QEMU START\n1000.500000 BdsDxe: starting Boot0001\n%s BENCH MARK userspace\n' "\$(awk -v m=\$ms 'BEGIN { printf "%.6f", 1000.5 + m / 1000 }')" >"\$st"
exit 0
STUB
chmod +x "$OS/tools/qemu.sh"

transcript() {
  local f=$1; shift
  { echo "noise before"; echo "BENCH MARK userspace"
    while [ $# -gt 0 ]; do printf 'BENCH %s %s %s\r\n' "$1" "$2" "$3"; shift 3; done
    echo "BENCH DONE"; } >"$f"
}
GOOD=(ipc_roundtrip 400 ns ctx_switch 200 ns timer_overshoot_p99 4500 ns ipc_scaling 7.5 x page_fault 505 ns null_syscall 80 ns unmap_shared 600 ns
  ipc_roundtrip_p99 430 ns ctx_switch_p99 220 ns timer_overshoot 1200 ns ipc_cross_pairs1 950000 ops/s ipc_cross_pairs4 3900000 ops/s
  ipc_cross_scaling 3.8 x ipc_pairs1 2500000 ops/s ipc_pairs8 20000000 ops/s)

reset() {
  rm -f "$FX"/count.* "$FX/calls" "$SER"/* "$OS/bench/ratchet.tsv" "$OS/bench/roofline.tsv" "$OS/bench/open.tsv" "$WS/MILESTONE"
  rm -rf "$WS/target/evidence"; : >"$FX/silica.img"
  transcript "$SER/silica.img" "${GOOD[@]}"
  echo 22 >"$SER/silica.img.boot"
  printf 'insns_null_syscall 91.0 insns\ninsns_ipc_roundtrip 796.0 insns\ninsns_ctx_switch 343.0 insns\ninsns_page_fault 1538.0 insns\ninsns_notify_roundtrip 1297.0 insns\n' >"$FX/counts"
}
run() { kept "$@" --fresh; }
kept() {
  local m=$1; shift
  echo "$m" >"$WS/MILESTONE"
  OUT=$(SILICA_WS=$WS SILICA_BENCH_IMG=$FX/silica.img SILICA_BENCH_HOST=testhost SILICA_BENCH_CPUS=0 SILICA_BENCH_COUNTS=$FX/counts "$OS/tools/bench.sh" "$@" 2>&1); RC=$?
}
has() { grep -qE -- "$1" <<<"$OUT"; }
errs() { grep -c '^ERROR:' <<<"$OUT"; }

# ---- 1. clean run passes hardware-limit gates and writes schema 3 json --------
reset; run 2 --runs 2
[ "$RC" = 0 ] && [ "$(errs)" = 0 ] || bad "good run: exit $RC: $(grep "^ERROR:" <<<"$OUT"; echo "$OUT")"
has '^bench: ipc_roundtrip: silica 400 ns' || bad "good run: ipc line wrong: $OUT"
has '^bench: boot_userspace: silica 22 ms' || bad "good run: boot time must come from host stamps: $OUT"
has '^bench: ipc_scaling: silica 7\.5 x' || bad "good run: ipc_scaling line wrong: $OUT"
has '^RESULT: pass=21 fail=0 skipped=23 ' || bad "good run: RESULT wrong: $OUT"
jq -e '.schema == 3 and .metrics.ipc_roundtrip.silica == 400 and .metrics.ipc_scaling.silica == 7.5' "$WS/target/logs/bench/results.json" >/dev/null 2>&1 ||
  bad "good run: results.json schema 3 wrong"

# ---- 2. median and MAD over 3 runs --------------------------------------------
reset
transcript "$SER/silica.img.1" "${GOOD[@]/400/900}"; transcript "$SER/silica.img.3" "${GOOD[@]/400/100}"
run 2 --runs 3
has '^bench: ipc_roundtrip: silica 400 ns \(noise 300\)' || bad "median: want middle run and MAD: $OUT"

# ---- 3. hardware-limit gate miss fails at every milestone ---------------------
reset; transcript "$SER/silica.img" "${GOOD[@]/7.5/6.5}"
run 2 --runs 1
[ "$RC" = 1 ] && [ "$(errs)" = 1 ] || bad "missed min gate: want exit 1 and 1 ERROR: $OUT"
has '^ERROR: bench::ipc_scaling: .*gate: at least 7' || bad "missed min gate: message wrong: $OUT"
run 1 --runs 1
[ "$RC" = 1 ] && has '^ERROR: bench::ipc_scaling: .*gate: at least 7' || bad "missed gate before milestone must still fail: $OUT"

# ---- 4. self-ratchet regression on matching host & instruction counts ---------
reset
printf 'ipc_roundtrip\t400\tvalue\ttesthost\ninsns_null_syscall\t91.0\tvalue\t-\n' >"$OS/bench/ratchet.tsv"
transcript "$SER/silica.img" "${GOOD[@]/400/420}"
run 2 --runs 1
[ "$RC" = 1 ] && has '^ERROR: bench::ipc_roundtrip: regression: value 420 ns against its best 400 ns' || bad "timed ratchet regression missed: $OUT"

# Different host records SKIP (not PASS) for timed ratchet, fails when declaring a milestone,
# while host-independent insns still gates.
reset
printf 'ipc_roundtrip\t100\tvalue\totherhost\ninsns_null_syscall\t80.0\tvalue\t-\n' >"$OS/bench/ratchet.tsv"
run 2 --runs 1
[ "$RC" = 1 ] && [ "$(errs)" = 1 ] && has '^ERROR: bench::insns_null_syscall: regression' || bad "host-independent insns ratchet wrong: $OUT"
has '^SKIP: bench: ipc_roundtrip: .*ratchet host mismatch \(otherhost != testhost\)' || bad "host mismatch must record SKIP: $OUT"
has '^bench: ipc_roundtrip:' && bad "host mismatch must not record PASS: $OUT"
OUT=$(SILICA_MILESTONE=2 SILICA_WS=$WS SILICA_BENCH_IMG=$FX/silica.img SILICA_BENCH_HOST=testhost SILICA_BENCH_CPUS=0 SILICA_BENCH_COUNTS=$FX/counts "$OS/tools/bench.sh" --runs 1 --fresh --only ipc_roundtrip 2>&1); RC=$?
[ "$RC" = 1 ] && has '^ERROR: bench::ipc_roundtrip: .*ratchet host mismatch \(otherhost != testhost\)' || bad "host mismatch with SILICA_MILESTONE must fail: $OUT"

# Roofline hw_floor gap is printed alongside measured metrics.
reset
printf 'ipc_roundtrip\tns\t200\ttest floor\nipc_pairs1\tops/s\t5000000\ttest floor\n' >"$OS/bench/roofline.tsv"
run 2 --runs 1 --only ipc_roundtrip,ipc_pairs1
[ "$RC" = 0 ] && has '^bench: ipc_roundtrip: .*2\.00x hw_floor \(200\)' && has '^bench: ipc_pairs1: .*50\.0% of hw_floor \(5000000\)' ||
  bad "roofline hw_floor gap missing: $OUT"

# ---- 5. open gap allows regression within bound, blocked on milestone declare -
reset
printf 'ipc_roundtrip\t400\tvalue\ttesthost\n' >"$OS/bench/ratchet.tsv"
printf 'ipc_roundtrip\tratchet\t450\ttesthost\tknown work\n' >"$OS/bench/open.tsv"
transcript "$SER/silica.img" "${GOOD[@]/400/430}"
run 2 --runs 1
[ "$RC" = 0 ] && has '^OPEN: bench: ipc_roundtrip:' || bad "open gap within bound should be OPEN: $OUT"
OUT=$(SILICA_MILESTONE=2 SILICA_WS=$WS SILICA_BENCH_IMG=$FX/silica.img SILICA_BENCH_HOST=testhost SILICA_BENCH_CPUS=0 SILICA_BENCH_COUNTS=$FX/counts "$OS/tools/bench.sh" --runs 1 --fresh 2>&1); RC=$?
[ "$RC" = 1 ] && has '^ERROR: bench::ipc_roundtrip:' || bad "declaring milestone over open gap must fail: $OUT"

# ---- 6. --only filters metrics and reuses evidence ----------------------------
reset; kept 2 --runs 1 --only insns
[ "$RC" = 0 ] && has '^RESULT: pass=5 fail=0 skipped=0 ' || bad "--only insns failed: $OUT"
kept 2 --runs 1 --only insns
[ "$RC" = 0 ] && has 'not measured again' || bad "evidence cache not reused: $OUT"

if [ "$fails" = 0 ]; then echo "BENCH-TEST: PASS"; exit 0; else echo "BENCH-TEST: FAIL ($fails)"; exit 1; fi
