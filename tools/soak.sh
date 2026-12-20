#!/usr/bin/env bash
# Mixed-workload server soak harness (M4-05):
#   ./tools/soak.sh [--seconds N | --hours N] [--arch amd64]
#
# Boots the Silica server image (remote + httpd) under QEMU and continuously
# exercises HTTP load, remote status/net/logs/crash inspection, and periodic
# service restarts while checking for zero memory leaks and zero panics/errors.
set -euo pipefail

TOOLS=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$TOOLS/lib/common.sh"
# shellcheck source=lib/build.sh
source "$TOOLS/lib/build.sh"

host_ports() {
  local n=$1 low used p k
  read -r low _ </proc/sys/net/ipv4/ip_local_port_range
  used=" $(ss -Htanu 2>/dev/null | awk '{k=split($5,a,":"); printf "%s ", a[k]}') "
  for _ in $(seq 100); do
    p=$((10000 + (RANDOM * 32768 + RANDOM) % (low - 10000 - n)))
    for ((k = 0; k < n; k++)); do [[ $used == *" $((p + k)) "* ]] && continue 2; done
    echo "$p"; return 0
  done
  return 1
}

ARCH=amd64
DURATION=60
while [ $# -gt 0 ]; do
  case "$1" in
    --seconds) DURATION=$2; shift 2 ;;
    --hours)   DURATION=$(( $2 * 3600 )); shift 2 ;;
    --arch)    ARCH=$2; shift 2 ;;
    -h|--help)
      echo "usage: $0 [--seconds N | --hours N] [--arch amd64]"
      exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

RUN=$(mktemp -d "$WS/target/soak.XXXXXX")
qemu=""
iter=0
cleanup() {
  local rc=$? logs
  [ -n "$qemu" ] && kill "$qemu" 2>/dev/null || true
  [ -n "$qemu" ] && wait "$qemu" 2>/dev/null || true
  if [ "$rc" != 0 ]; then
    # Preserve diagnostics only. The temporary owner key and image must
    # never become part of the evidence directory.
    logs=$(mktemp -d "$OUTBASE/logs/soak.XXXXXX") && {
      for f in "$RUN"/*.log "$RUN"/build.log.*; do
        [ ! -f "$f" ] || cp "$f" "$logs/" || true
      done
      echo "ERROR: soak: exited $rc at iteration $iter (logs: $logs)" >&2
    }
  fi
  rm -rf "${RUN:?}"
}
trap cleanup EXIT

log="$RUN/build.log"
rmt=$(host_tool silica-remote "$log")
cli=$(host_tool silica "$log")
httpload=$(host_tool httpload "$log")

owner=$("$rmt" keygen "$RUN/owner.key")
printf '# soak owner\n%s soak-owner observe+control controls=* idle=120\n' "$owner" >"$RUN/owners"

img=$(SYSTEM_FILES="remote.owners=$RUN/owners" build_system_image "$ARCH" "$log" "checks=")
serial="$RUN/serial.log"
port=$(host_ports 2)
web=$((port + 1))

"$TOOLS/qemu.sh" --arch "$ARCH" --image "$img" --serial "$serial" --smp 2 \
  --timeout $((DURATION + 120)) --net "user:$port-22,$web-80" --nic virtio >"$RUN/qemu.log" 2>&1 &
qemu=$!

for _ in $(seq 600); do
  grep -qa '^remote: listening on port 22' "$serial" 2>/dev/null && break
  kill -0 "$qemu" 2>/dev/null || { echo "ERROR: soak: qemu exited early" >&2; exit 1; }
  sleep 0.1
done
machine=$(tr -d '\r' <"$serial" | sed -n 's/^remote: listening on port 22 .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1)
[ -n "$machine" ] || { echo "ERROR: soak: machine key not printed" >&2; exit 1; }

C() {
  local out rc
  out=$("$cli" --format json remote -i "$RUN/owner.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1) || {
    rc=$?
    printf 'ERROR: soak: remote %s failed at iteration %s: %s\n' "$*" "$iter" "$out" >&2
    return "$rc"
  }
  printf '%s\n' "$out"
}

# The management protocol acknowledges creation of the process. It has
# no listener capability and cannot attest that a port is bound. Consume
# a distinct post-listen event per generation, then require every HTTP
# request to succeed on the first attempt. The QEMU deadline bounds this
# external test. A guest exit or fault before readiness is a failure.
exec {events}< <(tail -n +1 --pid="$qemu" -f "$serial")
start_http() {
  local line
  C "$1" httpd >/dev/null
  while IFS= read -r -u "$events" line; do
    case ${line%$'\r'} in
      'httpd: listening on port 80') return 0 ;;
      'PANIC:'*|'ERROR: httpd:'*|'AUDIT: init crash service=httpd '*)
        echo "ERROR: soak: $line" >&2
        return 1 ;;
    esac
  done
  echo "ERROR: soak: no HTTP listener after $1" >&2
  return 1
}

start_http start
base_status=$(C status)
base_held=$(sed -n 's/.*"memory_held":\([0-9]*\).*/\1/p' <<<"$base_status")
base_free=$(sed -n 's/.*"memory_free":\([0-9]*\).*/\1/p' <<<"$base_status")
[ -n "$base_held" ] && [ -n "$base_free" ] || { echo "ERROR: soak: could not read baseline memory: $base_status" >&2; exit 1; }

# Server memory-budget gate: untyped reservations stay bounded and free RAM remains healthy.
MAX_IDLE_HELD=$((192 * 1024 * 1024))
if [ "$base_held" -gt "$MAX_IDLE_HELD" ]; then
  echo "ERROR: soak: idle held memory $base_held exceeds budget ($MAX_IDLE_HELD)" >&2
  exit 1
fi

start_ts=$(date +%s)
end_ts=$((start_ts + DURATION))

while [ "$(date +%s)" -lt "$end_ts" ]; do
  iter=$((iter + 1))
  kill -0 "$qemu" 2>/dev/null || { echo "ERROR: soak: qemu died at iteration $iter" >&2; exit 1; }
  "$httpload" "$web" 16 4 >"$RUN/http.log" 2>&1 || { cat "$RUN/http.log" >&2; exit 1; }
  st=$(C status)
  C net >/dev/null
  C --limit 8 logs >/dev/null
  C crash httpd >/dev/null
  if [ $((iter % 3)) -eq 0 ]; then
    start_http restart
  fi
  held=$(sed -n 's/.*"memory_held":\([0-9]*\).*/\1/p' <<<"$st")
  free_now=$(sed -n 's/.*"memory_free":\([0-9]*\).*/\1/p' <<<"$st")
  if [ -z "$held" ] || [ -z "$free_now" ]; then
    echo "ERROR: soak: missing memory counters at iteration $iter" >&2
    exit 1
  fi
  if [ "$held" -gt $((base_held + 1024 * 1024)) ]; then
    echo "ERROR: soak: memory_held grew from $base_held to $held at iteration $iter" >&2
    exit 1
  fi
  if [ "$free_now" -lt $((base_free - 1024 * 1024)) ]; then
    echo "ERROR: soak: memory_free shrank from $base_free to $free_now at iteration $iter" >&2
    exit 1
  fi
  if grep -qaE '^PANIC:' "$serial"; then
    echo "ERROR: soak: kernel panic seen on serial at iteration $iter" >&2
    exit 1
  fi
done

elapsed=$(( $(date +%s) - start_ts ))
echo "SOAK: PASS ($iter iterations, ${elapsed}s, held=${base_held}B, free=${base_free}B)"
