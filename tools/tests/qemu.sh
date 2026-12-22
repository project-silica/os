#!/usr/bin/env bash
# Test for tools/qemu.sh (component A04). Runs a private copy of
# the tool suite in a disposable fake workshop with a fake firmware tree and a
# fake `qemu-system-x86_64` first on PATH, so every outcome (success, guest
# failure, silent exit, hang, screendump) is exercised without a guest. A last
# group runs the real QEMU with a non-bootable disk when it is installed.
# One "ERROR:" line per failed check.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/qemutest.XXXX") || exit 2
FX=$(cd "$FX" && pwd -P)
trap 'rm -rf "${FX:?}"' EXIT
fails=0
bad() { echo "ERROR: qemu-test: $1"; fails=$((fails + 1)); }

WS=$FX/ws; OS=$WS/os; BIN=$FX/bin; FW=$FX/fw
mkdir -p "$OS/tools" "$BIN"
echo x >"$WS/bootstrap.pins"
cp -r "$SRC/lib" "$SRC/qemu.sh" "$OS/tools/"
printf '# fake manifest\n' >"$OS/manifest.toml"
fw_files() { mkdir -p "$FW/usr/share/OVMF"; echo code >"$FW/usr/share/OVMF/OVMF_CODE_4M.fd"; echo vars >"$FW/usr/share/OVMF/OVMF_VARS_4M.fd"; }
fw_files
echo disk >"$FX/disk.img"

# The fake QEMU. FAKE_MODE: exit:<n> | silent | hang (after the firmware
# started the loader) | talk (started, a line every half second for 6 s,
# then silent) | fwhang (in the firmware) | exithang (after the loader
# started, until the monitor is asked something) | shot:<n> (serves one
# monitor "screendump <file>" command, then exits with <n>). It records its
# argument vector in $FAKE_ARGV and writes a line to the serial file.
cat >"$BIN/qemu-system-x86_64" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_ARGV"
echo $$ >"$FAKE_PID"
serial="" mon=""
while [ $# -gt 0 ]; do
  case "$1" in
    -serial) serial=${2#file:}; shift 2 ;;
    -monitor) mon=${2#unix:}; mon=${mon%%,*}; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$FAKE_MODE" = prompt ]; then
  [ "$serial" = stdio ] || exit 2
  printf 'silica: ready\r\n\0silica> '
  exec sleep 300
fi
echo "hello from the fake guest" >>"$serial"
case "$FAKE_MODE" in
  place:*)
    # A thread can be visible under its creator's name before QEMU
    # assigns its role. The first affinity change proves it was seen.
    IFS=: read -r _ main vcpu <<<"$FAKE_MODE"
    move_to() {
      printf '%s' "$1" >/proc/self/comm
      for _ in $(seq 150); do
        if awk -v want="$2" '$1=="Cpus_allowed_list:" && $2==want {ok=1} END {exit !ok}' "/proc/$$/status"; then
          echo "$1 $2" >>"$serial"; return
        fi
        sleep 0.02
      done
      echo "wrong placement for $1" >>"$serial"; exit 35
    }
    move_to worker "$main"
    move_to "CPU 0/TCG" "$vcpu"
    move_to "CPU 1/KVM" "$main"
    move_to "CPU 0/KVM" "$vcpu"
    exit 33 ;;
  exit:*) exit "${FAKE_MODE#exit:}" ;;
  silent) exit 0 ;;
  hang) echo "BdsDxe: starting Boot0001" >>"$serial"; exec sleep 300 ;;
  talk)
    echo "BdsDxe: starting Boot0001" >>"$serial"
    for i in $(seq 12); do echo "still going $i" >>"$serial"; sleep 0.5; done
    exec sleep 300 ;;
  fwhang) exec sleep 300 ;;
  exithang)
    echo "BdsDxe: starting Boot0001" >>"$serial"
    export FAKE_SERIAL=$serial
    exec socat "UNIX-LISTEN:$mon,fork" EXEC:monitor-command ;;
  trigger)
    export FAKE_SERIAL=$serial
    (while [ ! -S "$mon" ]; do sleep 0.01; done; echo 'silica: ready' >>"$serial") &
    exec socat -T10 "UNIX-LISTEN:$mon,fork" EXEC:monitor-command ;;
  shot:*)
    line=$(socat -T10 "UNIX-LISTEN:$mon" - 2>/dev/null | head -1)
    f=${line#screendump }
    printf 'P6\n1 1\n255\n\0\0\0' >"${f%$'\r'}"
    exit "${FAKE_MODE#shot:}" ;;
esac
FAKE
chmod +x "$BIN/qemu-system-x86_64"
cat >"$BIN/monitor-command" <<'MONITOR'
#!/usr/bin/env bash
read -r cmd
case "$cmd" in
  finish) echo done >>"$FAKE_SERIAL" ;;
  capture) echo captured >>"$FAKE_SERIAL" ;;
  p/x*) echo 'silica: ready' >>"$FAKE_SERIAL" ;;
  *) exit 1 ;;
esac
MONITOR
chmod +x "$BIN/monitor-command"

run() { # run <mode> <args...>: qemu.sh with the fake QEMU; output in $OUT, status in $RC, seconds in $SECS
  local mode=$1; shift
  local t0=$SECONDS
  : >"$FX/argv"
  OUT=$(cd "$FX" && env -i PATH="$BIN:${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" SILICA_WS="$WS" \
    SILICA_NO_KVM="${NO_KVM:-}" SILICA_REQUIRE_KVM="${REQUIRE_KVM:-}" \
    SILICA_FW_ROOT="$FW" SILICA_FW_TIMEOUT="${SILICA_FW_TIMEOUT:-}" FAKE_MODE="$mode" FAKE_ARGV="$FX/argv" FAKE_PID="$FX/pid" \
    bash "$OS/tools/qemu.sh" "$@" 2>&1)
  RC=$?; SECS=$((SECONDS - t0))
}
nerr() { printf '%s\n' "$OUT" | grep -c '^ERROR:'; }
# Inspect the recorded vector directly. With pipefail a successful grep -q
# can close a pipe before printf writes the last arguments. Check singletons
# together with their values: -display none must never satisfy -vga none.
option_is() {
  awk -v opt="$1" -v want="$2" '
    $0 == opt { count++; if ((getline) > 0 && $0 == want) matched++ }
    END { exit (count != 1 || matched != 1) }
  ' "$FX/argv"
}
expect() { # expect <name> <rc> <ERROR lines>
  [ "$RC" = "$2" ] || bad "$1: exit status $RC, expected $2 (output: $(printf '%s' "$OUT" | head -c 500))"
  [ "$(nerr)" = "$3" ] || bad "$1: $(nerr) ERROR lines, expected $3 (output: $(printf '%s' "$OUT" | head -c 500))"
}

# ---- outcomes ---------------------------------------------------------------
S=$FX/serial.log
# Console prompts wait for input without writing a newline. A stamped
# run must expose the same bytes to monitor rules before the guest exits.
run prompt --image "$FX/disk.img" --serial "$S" --timeout 3 --stamp "$FX/times" --until '^silica> $'
expect "stamped prompt" 0 0
cmp -s "$S" <(printf 'silica: ready\r\n\0silica> ') || bad "stamping changed the raw serial bytes"
grep -Eq '^[0-9]+\.[0-9]+ silica> $' "$FX/times" || bad "last partial line was not timed at EOF"
run exit:33 --image "$FX/disk.img" --serial "$S" --stamp "$S"
[ "$RC" != 0 ] && [ "$(nerr)" = 1 ] || bad "one file was allowed for both serial and timestamps"
echo "stale" >"$S"
run exit:33 --image "$FX/disk.img" --serial "$S" --timeout 20
expect "success (debug-exit 0x10)" 0 0
grep -qx 'hello from the fake guest' "$S" || bad "serial output not in the serial file"
grep -qx stale "$S" && bad "the serial file was not truncated at start"
[ -z "$OUT" ] || bad "success printed output: $OUT"
grep -qx -- -qmp "$FX/argv" && bad "ordinary boot exposed QMP"

# Select two CPUs available to this job, even in a sparse cpuset. Use
# real affinity operations on the private emulator process only.
read -r main vcpu < <(awk '/^Cpus_allowed_list:/ {
  split($2, masks, ","); split(masks[1], first, "-"); split(masks[2], second, "-")
  print first[1], (first[2]+0 > first[1]+0 ? first[1]+1 : second[1])
}' /proc/self/status)
if [ -n "$vcpu" ] && command -v taskset >/dev/null; then
  # Force the watcher to run before the launcher's taskset. The initial
  # mask must agree with the placement of an ordinary worker regardless
  # of which of the two acts first.
  ln -s "$(command -v taskset)" "$BIN/host-taskset"
  cat >"$BIN/taskset" <<'LAUNCH'
#!/usr/bin/env bash
if [ "$1" = -c ] && [ "$3" != true ] && [[ $FAKE_MODE = place:* ]]; then
  IFS=: read -r _ main _ <<<"$FAKE_MODE"
  for _ in $(seq 150); do
    if awk -v want="$main" '$1=="Cpus_allowed_list:" && $2==want {ok=1} END {exit !ok}' "/proc/$$/status"; then
      echo placed >"$FAKE_PID.early"
      break
    fi
    sleep 0.02
  done
fi
exec host-taskset "$@"
LAUNCH
  chmod +x "$BIN/taskset"
  run "place:$main:$vcpu" --image "$FX/disk.img" --serial "$S" --smp 2 --pin "$vcpu,$main" --emulator "$main"
  [ -s "$FX/pid.early" ] || bad "the watcher did not run before the launcher"
  expect "TCG and KVM thread affinity" 0 0
  grep -F 'wrong placement' "$S" && bad "thread failed to move"
  for role in "CPU 0/TCG $vcpu" "CPU 1/KVM $main" "CPU 0/KVM $vcpu"; do
    grep -Fxq "$role" "$S" || bad "never observed $role"
  done
  run exit:33 --image "$FX/disk.img" --serial "$S" --pin "$vcpu,invalid" --emulator "$main"
  expect "invalid virtual CPU placement" 2 1
  [ ! -s "$FX/argv" ] || bad "launched a guest with an invalid CPU assignment"
fi

run exit:33 --image "$FX/disk.img" --serial "$S" --qmp
expect "QMP without a ready file" 2 1
run exit:33 --image "$FX/disk.img" --serial "$S" --ready "$FX/ready" --qmp
expect "private machine monitor" 0 0
grep -qx -- -qmp "$FX/argv" && grep -Fxq 'unix:qmp.sock,server=on,wait=off' "$FX/argv" ||
  bad "QMP is not on the private socket"
grep -Fxq "pid=$(cat "$FX/pid")" "$FX/ready" || bad "wrong emulator PID"
mon=$(sed -n 's/^monitor=//p' "$FX/ready")
[ -n "$mon" ] && grep -Fxq "qmp=${mon%/*}/qmp.sock" "$FX/ready" || bad "wrong machine monitor path"
run exit:33 --image "$FX/disk.img" --serial "$S" --ready "$FX/ready"
expect "human monitor alone" 0 0
grep -q '^qmp=' "$FX/ready" && bad "stale machine monitor"

run exit:3 --image "$FX/disk.img" --serial "$S" --timeout 20
expect "guest failure (debug-exit 0x1)" 1 1
case "$OUT" in *"$S"*) ;; *) bad "guest failure ERROR does not name the serial file" ;; esac
case "$OUT" in *"exit status 3"*|*"code 1"*|*"0x1"*) ;; *) bad "guest failure ERROR does not give the exit status" ;; esac

run exit:35 --image "$FX/disk.img" --serial "$S" --timeout 20
expect "guest failure (debug-exit 0x11)" 1 1

run silent --image "$FX/disk.img" --serial "$S" --timeout 20
expect "qemu exited without the debug-exit device" 1 1

run exit:2 --image "$FX/disk.img" --serial "$S" --timeout 20
expect "qemu itself failed" 1 1

run hang --image "$FX/disk.img" --serial "$S" --timeout 2
expect "timeout" 124 1
case "$OUT" in *timeout*) ;; *) bad "timeout ERROR does not say timeout" ;; esac
case "$OUT" in *"booting once more"*) bad "a loader that hangs whoever looks was tried again" ;; esac
case "$OUT" in *"$S"*) ;; *) bad "timeout ERROR does not name the serial file" ;; esac
[ "$SECS" -ge 2 ] && [ "$SECS" -le 8 ] || bad "timeout took ${SECS}s for --timeout 2"
# --quiet: a guest that keeps talking is not ended by it; one that stops is,
# that many seconds after its last line, long before --timeout.
run talk --image "$FX/disk.img" --serial "$S" --timeout 60 --quiet 2
expect "silence" 124 1
case "$OUT" in *"no output for 2s"*) ;; *) bad "a silent guest must be reported as silent: $OUT" ;; esac
[ "$SECS" -ge 8 ] && [ "$SECS" -le 14 ] || bad "--quiet 2 ended a guest that talked for 6 s after ${SECS}s"
grep -qx 'still going 12' "$S" || bad "--quiet ended the guest while it was still talking"
if [ -f "$FX/pid" ] && kill -0 "$(cat "$FX/pid")" 2>/dev/null; then
  bad "the guest is still running after it was found silent"; kill -9 "$(cat "$FX/pid")" 2>/dev/null
fi
# The firmware has its own allowance, and its timeout says where it stopped.
SILICA_FW_TIMEOUT=2 run fwhang --image "$FX/disk.img" --serial "$S" --timeout 60
expect "firmware timeout" 124 1
case "$OUT" in *"timeout after 2s in the firmware"*) ;; *) bad "a firmware stall must be reported as one, after the firmware's allowance: $OUT" ;; esac
case "$OUT" in *"booting once more"*) ;; *) bad "a firmware stall must be tried once more before it fails: $OUT" ;; esac
[ "$SECS" -le 14 ] || bad "a firmware stall tried twice took ${SECS}s for an allowance of 2"
if [ -f "$FX/pid" ] && kill -0 "$(cat "$FX/pid")" 2>/dev/null; then
  bad "the guest is still running after the timeout"; kill -9 "$(cat "$FX/pid")" 2>/dev/null
fi
# It may stall when the loader has started, too: the kernel then starts as
# the monitor looks. (One that hangs whoever looks is not tried again: above.)
run exithang --image "$FX/disk.img" --serial "$S" --timeout 2
expect "a stall in the firmware's exit" 124 1
case "$OUT" in *"in the firmware's exit"*"booting once more"*"timeout after 2s in the firmware's exit"*) ;; *) bad "a stall the monitor ends must be tried once more, and reported if it comes again: $OUT" ;; esac
grep -qx 'hello from the fake guest' "$S" || bad "serial output lost on timeout"

# ---- default serial file, arguments handed to QEMU ----------------------------
# A run that needs KVM must not silently substitute an emulated CPU.
REQUIRE_KVM=1 NO_KVM=1 run exit:33 --image "$FX/disk.img"
expect "KVM required but disabled" 2 1
[ ! -s "$FX/argv" ] || bad "started a default machine without required KVM"
# CPU model tests explicitly request emulation, including inside that run.
REQUIRE_KVM=1 NO_KVM=1 run exit:33 --image "$FX/disk.img" --cpu max
expect "explicit processor emulation" 0 0
option_is -cpu max && option_is -machine q35 || bad "explicit CPU model did not use emulation"
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  REQUIRE_KVM=1 run exit:33 --image "$FX/disk.img"
  expect "KVM required" 0 0
  option_is -cpu host && option_is -machine q35,accel=kvm,kernel-irqchip=split || bad "required KVM not passed to QEMU"
fi
run exit:33 --image "$FX/disk.img" --timeout 20
expect "default serial file" 0 0
option_is -display none || bad "missing -display none"
for w in "-no-reboot" "isa-debug-exit,iobase=0xf4,iosize=0x04" "-nodefaults"; do
  grep -qxF -- "$w" "$FX/argv" || bad "qemu argument missing: $w"
done
grep -q '^file:.*' "$FX/argv" || bad "serial is not handed to qemu as a file"
option_is -vga none || bad "no -vga none without a screendump"
grep -qx 'std' "$FX/argv" && bad "-vga std without a screendump"
grep -q "file=$FX/disk.img.*snapshot=on" "$FX/argv" || bad "the image is not attached read-only (snapshot=on)"
run exit:33 --image "$FX/disk.img" --smp 3 --mem 512 --timeout 20
option_is -smp 3 || bad "--smp not passed"
option_is -m 512 || bad "--mem not passed"

m=$(grep -m1 '^unix:' "$FX/argv"); m=${m#unix:}; m=${m%%,*}
[ -n "$m" ] && [ "${#m}" -le 60 ] || bad "the monitor socket path '$m' is not short (unix socket paths are limited to about 100 bytes)"
# relative serial and image paths still work (the guest runs in its own directory)
(cd "$FX" && cp disk.img rel.img)
run exit:33 --image rel.img --serial rel-serial.log --timeout 20
expect "relative paths" 0 0
[ -s "$FX/rel-serial.log" ] || bad "a relative --serial path was not honoured"
grep -Fq "file=$FX/rel.img" "$FX/argv" || bad "a relative --image path was not made absolute"

# --memfd-share wires memory-backend-memfd for virtio-gpu-gl-pci Venus blob/hostmem
run exit:33 --image "$FX/disk.img" --serial "$S" --timeout 20 --mem 512 --memfd-share
expect "--memfd-share" 0 0
grep -q 'memory-backend=mem0' "$FX/argv" || bad "--memfd-share did not set memory-backend=mem0 on -machine"
grep -qx 'memory-backend-memfd,id=mem0,size=512M,share=on' "$FX/argv" || bad "--memfd-share did not add memory-backend-memfd object"
# --gpu-3d is the host's GPU with its memory shared, and what it says of how that is cached kept
run exit:33 --image "$FX/disk.img" --serial "$S" --timeout 20 --mem 512 --gpu-3d xres=1280
expect "--gpu-3d" 0 0
grep -q '^virtio-gpu-gl-pci,venus=on,.*,xres=1280$' "$FX/argv" || bad "--gpu-3d did not add the GPU"
grep -q 'memory-backend=mem0' "$FX/argv" || bad "--gpu-3d did not share the memory"
! grep -q 'accel=kvm' "$FX/argv" || bad "--gpu-3d left the guest's memory types ignored under KVM"

# ---- screendump ---------------------------------------------------------------
# A line can arrive after the first trigger was tested but before --until.
# Make the second monitor command deliver that line, independent of timing.
run trigger --image "$FX/disk.img" --serial "$S" --timeout 10 \
  --on '^done$=capture' --on '^silica: ready$=finish' --until '^done$'
expect "final serial trigger" 0 0
[ "$(grep -cx captured "$S")" = 1 ] || bad "the final line ended the run before its monitor command"

P=$FX/shot.ppm
run shot:33 --image "$FX/disk.img" --serial "$S" --timeout 20 --screendump "$P" --screendump-after 1
expect "screendump" 0 0
head -c 2 "$P" 2>/dev/null | grep -q P6 || bad "no screendump written"
option_is -vga std || bad "-vga std missing with --screendump"

rm -f "$P"
run exit:33 --image "$FX/disk.img" --serial "$S" --timeout 20 --screendump "$P" --screendump-after 30
[ "$SECS" -le 10 ] || bad "qemu.sh waited ${SECS}s for a screendump after the guest had exited"
[ "$(nerr)" = 1 ] || bad "a requested screendump that was never taken gave $(nerr) ERROR lines, expected 1"
[ "$RC" != 0 ] || bad "a requested screendump that was never taken still exited 0"

# ---- usage and setup errors -----------------------------------------------------
run exit:33 --timeout 5
expect "no --image" 2 1
run exit:33 --image "$FX/nonexistent.img"
expect "missing image" 2 1
run exit:33 --image "$FX/disk.img" --bogus
expect "unknown argument" 2 1
run exit:33 --image "$FX/disk.img" --arch sparc
expect "unsupported architecture" 2 1
run exit:33 --image "$FX/disk.img" --timeout abc
expect "non-numeric timeout" 2 1
run exit:33 --image "$FX/disk.img" --timeout
expect "option without a value" 2 1
run exit:33 --image "$FX/disk.img" --smp 0
expect "--smp 0" 2 1
rm -f "$FW/usr/share/OVMF/OVMF_VARS_4M.fd"
run exit:33 --image "$FX/disk.img"
expect "no firmware variable store" 2 1
rm -f "$FW/usr/share/OVMF/OVMF_CODE_4M.fd"
run exit:33 --image "$FX/disk.img"
expect "no firmware" 2 1
fw_files

# ---- real QEMU, when installed: a disk that cannot boot ---------------------------
fw=""
for f in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/edk2/x64/OVMF_CODE.4m.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/edk2-ovmf/x64/OVMF_CODE.fd; do
  [ -f "$f" ] && fw=$f
done
if command -v qemu-system-x86_64 >/dev/null && command -v socat >/dev/null && [ -n "$fw" ]; then
  head -c 1048576 /dev/zero >"$FX/blank.img"
  P=$FX/real.ppm
  OUT=$(cd "$FX" && env -i PATH="${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" SILICA_WS="$WS" SILICA_FW_TIMEOUT=12 SILICA_FW_RETRIED=1 \
    bash "$OS/tools/qemu.sh" --image "$FX/blank.img" --serial "$FX/real.log" --timeout 12 \
    --screendump "$P" --screendump-after 4 2>&1); RC=$?
  expect "real qemu, non-bootable disk" 124 1
  [ -f "$FX/real.log" ] || bad "real qemu: no serial file"
  head -c 2 "$P" 2>/dev/null | grep -q P6 || bad "real qemu: no PPM screendump"
  pgrep -f "$FX/blank.img" >/dev/null && bad "real qemu still running after the timeout"
fi

exit $((fails > 0 ? 1 : 0))
