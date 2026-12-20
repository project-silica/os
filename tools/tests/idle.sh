#!/usr/bin/env bash
# Exercise KVM sampling without a second VM. An unavailable counter must
# never be counted as zero, and the second sample must cover the same CPUs.
set -eu
source "$(dirname "$(readlink -f "$0")")/../lib/tests.sh"
sample='
{"QMP":{}}
{"id":"cap","return":{}}
{"id":"status","return":{"running":true,"status":"running"}}
{"event":"NIC_RX_FILTER_CHANGED"}
{"id":"halt","return":[
 {"provider":"kvm","qom-path":"/cpu/b","stats":[{"name":"halt_wakeup","value":7}]},
 {"provider":"kvm","qom-path":"/cpu/a","stats":[{"name":"halt_wakeup","value":0}]}
]}'
a=$(idle_counters 2 <<<"$sample")
b=$(idle_counters 2 <<<"${sample/value\":7/value\":8}")
[ "$(idle_delta "$a" "$a")" = 0 ]
[ "$(idle_delta "$a" "$b")" = 1 ]
refuse() {
  if "$@" >/dev/null 2>&1; then
    echo "ERROR: idle accepted invalid evidence ($1)"
    exit 1
  fi
}
refuse idle_delta "$b" "$a"
refuse idle_delta "$a" "${b/cpu\/a/cpu\/c}"
refuse idle_counters 2 </dev/null
refuse idle_counters 2 <<<"${sample%]*}"
refuse idle_counters 2 <<<"${sample/true/false}"
refuse idle_counters 2 <<<"${sample/kvm/other}"
refuse idle_counters 2 <<<"${sample/halt_wakeup/missing}"
refuse idle_counters 2 <<<"${sample/cpu\/a/cpu\/b}"
refuse idle_counters 2 <<<"${sample/value\":7/value\":null}"
refuse idle_counters 2 <<<"${sample/value\":7/value\":-1}"
refuse idle_counters 2 <<<"${sample/value\":7/value\":1.5}"
refuse idle_counters 1 <<<"$sample"
refuse idle_counters 3 <<<"$sample"
refuse idle_counters 2 <<<"$sample$sample"
refuse idle_counters 2 <<<"${sample/value\":7/value\":9007199254740992}"

dir=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/idle.XXXXXX")
trap 'rm -rf "${dir:?}"' EXIT
echo 'ERROR: qemu: could not open device' >"$dir/log.qemu"
[ "$(guest_start_error "$dir/log")" = 'ERROR: qemu: could not open device' ]
printf 'BOOT\r\nPANIC: guest failed\r\n' >"$dir/log"
[ "$(guest_start_error "$dir/log")" = 'PANIC: guest failed' ]
echo "IDLE: OK"
