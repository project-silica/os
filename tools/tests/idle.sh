#!/usr/bin/env bash
# Exercise KVM sampling without a second VM. An unavailable counter must
# never be counted as zero, and the second sample must cover the same CPUs.
set -eu
source "$(dirname "$(readlink -f "$0")")/../lib/tests.sh"
sample='
{"QMP":{}}
{"id":"cap","return":{}}
{"id":"status","return":{"running":true,"status":"running"}}
{"id":"kvm","return":{"present":true,"enabled":true}}
{"id":"cpus","return":[{"cpu-index":0,"qom-path":"/cpu/a"},{"cpu-index":1,"qom-path":"/cpu/b"}]}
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
refuse idle_counters 2 <<<"${sample/\"enabled\":true/\"enabled\":false}"
refuse idle_counters 2 <<<"${sample/\"present\":true/\"present\":false}"
refuse idle_counters 2 <<<"${sample/\"id\":\"cpus\"/\"id\":\"missing\"}"
refuse idle_counters 2 <<<"${sample/\"cpu-index\":1/\"cpu-index\":0}"
refuse idle_counters 2 <<<"${sample/cpu\/a/cpu\/c}"
refuse idle_counters 2 <<<"$(jq -c 'if .id == "halt" then .return = [] else . end' <<<"$sample")"
refuse idle_counters 2 <<<'{"id":"halt","return":[]}'$'\n'"$sample"
refuse idle_counters 2 <<<"${sample/\"provider\":\"kvm\"/\"provider\":\"other\"}"
refuse idle_counters 2 <<<"${sample/halt_wakeup/missing}"
refuse idle_counters 2 <<<"${sample//cpu\/a/cpu\/b}"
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
