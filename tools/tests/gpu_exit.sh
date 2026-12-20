#!/usr/bin/env bash
# Drive the actual result collector with controlled serial and emulator exits.
# A process can crash after printing PASS, or its VM can time out in shutdown.
set -eu
source "$(dirname "$(readlink -f "$0")")/../lib/tests.sh"
WS=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/gpu-exit.XXXXXX")
trap 'rm -rf "$WS"' EXIT
RUN=$WS/run TOOLS=$WS LOGS=$WS/logs OUTBASE=$WS RES=$WS/results SILICA_LLVM_PREFIX=$WS
dist=$WS/target/gpu-dist
mkdir -p "$dist/usr/local/lib"
touch "$dist/gpu-e2e-test" "$dist/usr/local/lib/"{libvulkan.so.1,libvulkan_silica.so,libEGL.so.1.0.0,libGLESv2.so.2.0.0,libgallium-25.3.6.so}
build_system_image() { echo "$WS/image"; }
host_tool() { echo true; }
cat >"$WS/qemu.sh" <<'QEMU'
#!/usr/bin/env bash
while [ "$1" != --serial ]; do shift; done
printf '%s\n' "$SERIAL" >"$2"
exit "$STATUS"
QEMU
chmod +x "$WS/qemu.sh"
check() {
  export SERIAL=$1 STATUS=$2
  : >"$RES"
  _run_gpu_e2e amd64 system.amd64 gpu_e2e libvulkan_silica.so "" "" || :
  if [ "$(grep -c "^$3"$'\t' "$RES")" != 3 ] || [ "$(wc -l <"$RES")" != 3 ]; then
    echo "ERROR: gpu exit: $4"
    cat "$RES"
    exit 1
  fi
}
app=$'TEST gpu.gles3 PASS\nTEST gpu.vulkan PASS\nTEST gpu.e2e PASS'
done_line="sessiond: app 'gpu-e2e' exited with status 0"
end=$'TEST desktop.gpu_e2e PASS\nDESKTOPCHECK OK\nBOOT OK'
good="$app
$done_line
$end"
check "$good" 0 pass success
check "$good" 124 fail timeout
check "${good/status 0/status 1}" 0 fail crash
check "${good/BOOT OK/}" 0 fail shutdown
check "$app
$end" 0 fail missing-exit
check "$app
$good" 0 fail duplicate
check "${good/TEST gpu.vulkan PASS/TEST gpu.vulkan FAIL}" 0 fail incomplete
