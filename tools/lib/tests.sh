# Test ids:
#   <crate dir>/<target source>::<test path>   a Rust test, for example
#       kernel-core/tests/stub.rs::banner_is_boot_ok   (integration test file)
#       kernel-core/src/lib.rs::cap::tests::derive     (unit test in the lib)
#   inos/<arch>::<name>                          an in-OS test booted in QEMU
#   tools/tests/<name>.sh                        a tool self-test script in os
# Paths are relative to the root of the test's repository.

# Results are appended to $RES as "<status>\t<suite>\t<test>\t<reason>",
# status one of pass, fail, skip.
record() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$RES"; }
logfile() {
  local suite=$1 filename link_dir
  filename="$(printf '%s' "$2" | tr '/: ' '___').log"
  mkdir -p "$LOGS/$suite"
  if [ "$LOGS" != "$OUTBASE/logs" ]; then
    # Stable path to the latest log; each run also keeps its own private copy.
    link_dir=$OUTBASE/logs/$suite
    mkdir -p "$link_dir"
    ln -sfnT "$LOGS/$suite/$filename" "$link_dir/$filename"
  fi
  echo "$LOGS/$suite/$filename"
}

# Cargo packages of a checkout: "<name>\t<crate dir relative to repo>\t<default member 0|1>"
packages() {
  local dir; dir=$(checkout_of "$1")
  (cd "$dir" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) | jq -r --arg root "$dir/" '
    (.workspace_default_members // .workspace_members) as $def
    | .packages[] | [.name, (.manifest_path | ltrimstr($root) | rtrimstr("/Cargo.toml") | if . == "Cargo.toml" then "." else . end),
      (if (.id as $i | $def | index($i)) then 1 else 0 end)] | @tsv'
}

# Parse `cargo test` output: "<status>\t<id>\t<reason>" per test.
parse_cargo_tests() { # parse_cargo_tests <crate dir> <log>
  awk -v cd="$1" '
    /^ *Running unittests / { t = $3; next }
    /^ *Running / { t = $2; next }
    /^ *Doc-tests / { t = "doc"; next }
    /^test .* \.\.\. / {
      line = $0; sub(/^test /, "", line); res = line; sub(/.* \.\.\. /, "", res); name = line; sub(/ \.\.\. .*/, "", name)
      sub(/ - should panic$/, "", name)
      id = cd "/" t "::" name
      if (res ~ /^ok/) print "pass\t" id "\t"
      else if (res ~ /^ignored/) print "ignored\t" id "\tignored"
      else print "fail\t" id "\tfailed"
    }' "$2"
}

# Parse `cargo test -- --list` output: one test id per line, ids as in parse_cargo_tests.
parse_cargo_list() { # parse_cargo_list <crate dir> <log>
  awk -v cd="$1" '
    /^ *Running unittests / { t = $3; next }
    /^ *Running / { t = $2; next }
    /^ *Doc-tests / { t = "doc"; next }
    /: test$/ { name = $0; sub(/: test$/, "", name); print cd "/" t "::" name }' "$2"
}

# The first line of a log that says what failed; failing that, its last line.
first_error() {
  local l
  l=$(grep -m1 -E '^(error|ERROR)|panicked|assertion' "$1")
  [ -n "$l" ] || l=$(grep -v '^[[:space:]]*$' "$1" | tail -n 1)
  printf '%s\n' "$l" | cut -c1-160
}

# TEST_ARGS: extra `cargo test` arguments for run_named (loom models run with --release).
TEST_ARGS=()

# run_named <repo> <test id> <suite> [expect-fail]
# Records the outcome; returns 0 pass, 1 fail, 3 missing, 4 ignored.
run_named() {
  local repo=$1 id=$2 suite=$3 log path name dir crate rel pkg sel
  log=$(logfile "$suite" "$id")
  case "$id" in
    inos/*::*)
      local arch=${id%%::*}; arch=${arch#inos/}; name=${id#*::}
      run_inos "$arch" "$suite" "$name"; return $? ;;
    *.sh)
      dir=$(checkout_of "$repo")
      [ -f "$dir/$id" ] || { record fail "$suite" "$id" "missing"; return 3; }
      # A scratch directory of its own: scripts run at once.
      name=$RUN/named/$(basename "$id" .sh); mkdir -p "$name"
      (cd "$dir" && env SILICA_WS="$WS" SILICA_RUN="$name" bash "$dir/$id") >"$log" 2>&1
      if [ $? = 0 ]; then record pass "$suite" "$id"; return 0; fi
      record fail "$suite" "$id" "$(first_error "$log")"; return 1 ;;
  esac
  path=${id%%::*}; name=${id#*::}
  [ "$path" != "$id" ] && [ -n "$name" ] || { record fail "$suite" "$id" "malformed test id"; return 3; }
  dir=$(checkout_of "$repo")
  [ -f "$dir/$path" ] || { record fail "$suite" "$id" "missing: no file $path"; return 3; }
  # The crate is the deepest package directory that contains the file.
  local best="" bestlen=-1 n d _
  while IFS=$'\t' read -r n d _; do
    if [ "$d" = . ] || [ "${path#"$d"/}" != "$path" ]; then
      [ ${#d} -gt $bestlen ] && { best=$n; crate=$d; bestlen=${#d}; }
    fi
  done < <(packages "$repo")
  [ -n "$best" ] || { record fail "$suite" "$id" "missing: no crate contains $path"; return 3; }
  pkg=$best; rel=${path#"$crate"/}; [ "$crate" = . ] && rel=$path
  case "$rel" in
    tests/*.rs) sel=(--test "$(basename "$rel" .rs)") ;;
    src/lib.rs) sel=(--lib) ;;
    src/main.rs) sel=(--bin "$pkg") ;;
    src/bin/*.rs) sel=(--bin "$(basename "$rel" .rs)") ;;
    *) record fail "$suite" "$id" "unsupported test path $rel"; return 3 ;;
  esac
  cargo_run "$repo" "$log" test "${TEST_ARGS[@]+"${TEST_ARGS[@]}"}" -p "$pkg" "${sel[@]}" -- --exact "$name"
  local out; out=$(parse_cargo_tests "$crate" "$log" | awk -F'\t' -v id="$id" '$2 == id')
  case "$out" in
    pass*) record pass "$suite" "$id"; return 0 ;;
    ignored*) record skip "$suite" "$id" "ignored"; return 4 ;;
    fail*) record fail "$suite" "$id" "$(grep -m1 -E 'panicked|assert' "$log" | cut -c1-160)"; return 1 ;;
  esac
  if grep -q 'could not compile' "$log"; then record fail "$suite" "$id" "build failed: $(first_error "$log")"; return 1; fi
  record fail "$suite" "$id" "missing: no test named $name"; return 3
}

# run_inos <arch> <suite> [name]: boots the image and records one result.
# boot_ok is the plain boot: the stub writes BOOT OK and exits through the
# debug-exit device. Any other name is an in-OS test: the kernel command line
# (SILICA/CMDLINE.TXT on the ESP) carries test=<name>, the kernel prints one
# line "TEST <name> PASS" or "TEST <name> FAIL <reason>" on serial and exits
# through the debug-exit device. A name that is empty or has a character
# outside A-Za-z0-9_.:- never boots. A missing line, a line for another name,
# both PASS and FAIL, a PASS with a failing exit status, or a timeout is a failure.
# INOS_QEMU (array) adds qemu.sh arguments (--smp, --mem); INOS_LABEL, when
# set, is the name the result is recorded under (the same test on another machine).
INOS_QEMU=() INOS_LABEL=""
run_inos() {
  local arch=$1 suite=$2 name=${3-boot_ok} log img serial cmdline="" rc label
  case "$name" in ''|*[!A-Za-z0-9_.:-]*) record fail "$suite" "$name" "malformed in-OS test name"; return 3 ;; esac
  [ "$name" = boot_ok ] || cmdline="test=$name"
  label=${INOS_LABEL:-$name}
  log=$(logfile "$suite" "build.$label")
  img=$(build_image "$arch" "$log" "$cmdline") || { record fail "$suite" "$label" "image build failed (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$label")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    "${INOS_QEMU[@]+"${INOS_QEMU[@]}"}" >"$serial.qemu" 2>&1
  rc=$?
  local lines npass nfail nother why
  lines=$(tr -d '\r' <"$serial" 2>/dev/null)
  # Firmware can advertise a processor that never comes online. Even a
  # successful test then exercised a different machine. Check the actual
  # launch arguments, including named cases without a shape in the label.
  if [ "$rc" = 0 ]; then
    local i requested started
    for ((i=0; i<${#INOS_QEMU[@]}; i++)); do
      [ "${INOS_QEMU[i]}" = --smp ] || continue
      requested=${INOS_QEMU[i+1]}
      started=$(sed -nE 's/^kernel: boot: (loader .*, )?([0-9]+) processors started in [0-9]+ us$/\2/p' <<<"$lines" | paste -sd, -)
      if [ "$started" != "$requested" ]; then
        record fail "$suite" "$label" "kernel processor count ${started:-missing}, expected $requested (serial: $serial)"
        return 1
      fi
    done
  fi
  if [ "$name" = boot_ok ]; then
    if [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$lines"; then record pass "$suite" "$label"; return 0; fi
  else
    npass=$(grep -cxF "TEST $name PASS" <<<"$lines")
    nfail=$(grep -cE "^TEST ${name//./\\.} FAIL( .*)?\$" <<<"$lines")
    nother=$(grep -E '^TEST ' <<<"$lines" | grep -vcE "^TEST ${name//./\\.} (PASS|FAIL( .*)?)\$")
    if [ $rc = 0 ] && [ "$npass" = 1 ] && [ "$nfail" = 0 ] && [ "$nother" = 0 ]; then record pass "$suite" "$label"; return 0; fi
  fi
  # The log of a failed boot, decoded against the kernel ELF just booted.
  [ -x "$TOOLS/symbolize.sh" ] && "$TOOLS/symbolize.sh" --arch "$arch" "$serial" >"$serial.symbolized" 2>&1
  if [ $rc = 124 ]; then record fail "$suite" "$label" "timeout (serial: $serial)"; return 1; fi
  if [ "$name" = boot_ok ]; then
    record fail "$suite" "$label" "no BOOT OK or bad exit status $rc (serial: $serial)"; return 1
  fi
  if [ "$nfail" -gt 0 ]; then
    why=$(grep -m1 -E "^TEST ${name//./\\.} FAIL" <<<"$lines" | sed "s/^TEST [^ ]* FAIL *//" | cut -c1-140)
    [ "$npass" = 0 ] && [ "$nfail" = 1 ] || why="both PASS and FAIL lines or repeated: $why"
    record fail "$suite" "$label" "${why:-failed} (serial: $serial)"
  elif [ "$nother" -gt 0 ]; then record fail "$suite" "$label" "TEST line for another test (serial: $serial)"
  elif [ "$npass" -gt 1 ]; then record fail "$suite" "$label" "TEST $name PASS printed $npass times (serial: $serial)"
  elif [ "$npass" = 1 ]; then record fail "$suite" "$label" "TEST $name PASS but bad exit status $rc (serial: $serial)"
  else record fail "$suite" "$label" "no TEST $name PASS/FAIL line, exit status $rc (serial: $serial)"; fi
  return 1
}

# run_panic_reset <arch> <suite>: a panic on a machine nobody watches (no
# harness listens for the status). Before, every processor halted for ever and
# the panic was lost with the machine; now the kernel writes a crash record into
# memory the loader keeps across a warm reset, resets, and the next boot says
# the record whole (the panic and its backtrace) before going on. That boot
# does not panic again (`panic=test` is once: a boot with a record goes on),
# and its root task is given the record: where there is a system checkout the
# root task is init, which must say it too, as text (before, nothing read
# what the kernel handed over, and an owner reading the services' log never
# learnt that the machine had reset itself).
run_panic_reset() {
  local arch=$1 suite=$2 log img serial rc rec said="" until='^kernel: end of the last boot.s record'
  log=$(logfile "$suite" build.panic_reset)
  if [ -f "$(checkout_of system)/Cargo.toml" ] && has_userspace "$arch"; then
    said=1 until='^init: end of the last boot.s panic record'
    img=$(UNATTENDED=1 build_system_image "$arch" "$log" "checks= panic=test") || { record fail "$suite" panic_reset "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  else
    img=$(UNATTENDED=1 build_image "$arch" "$log" "panic=test") || { record fail "$suite" panic_reset "image build failed (log: $log)"; return 1; }
  fi
  serial=$(logfile "$suite" panic_reset)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --reboot --no-exit-device --timeout "${SILICA_QEMU_TIMEOUT:-120}" \
    --until "$until" >"$serial.qemu" 2>&1
  rc=$?
  rec=$(tr -d '\r' <"$serial" | sed -n '/^kernel: the last boot (boot [0-9]*) ended in a panic; its record:/,/^kernel: end of the last boot.s record/p')
  if ! grep -aq '^kernel: resetting the machine' <(tr -d '\r' <"$serial"); then
    record fail "$suite" panic_reset "the panic did not reset the machine (exit status $rc; serial: $serial)"
  elif [ -z "$rec" ]; then
    record fail "$suite" panic_reset "the boot after the panic did not report its crash record (exit status $rc; serial: $serial)"
  elif ! grep -q '^PANIC: deliberate panic' <<<"$rec" || ! grep -qE '^#[0-9]+ 0x[0-9a-f]{16}$' <<<"$rec"; then
    record fail "$suite" panic_reset "the crash record lacks the panic or its backtrace (serial: $serial)"
  elif [ -n "$said" ] && ! tr -d '\r' <"$serial" | sed -n '/^init: the last boot ended in a kernel panic/,/^init: end of the last boot.s panic record/p' | grep -q '^init: | PANIC: deliberate panic'; then
    record fail "$suite" panic_reset "the service manager did not say the last boot's panic record (serial: $serial)"
  else record pass "$suite" panic_reset; fi
}

# run_panic <arch> <suite>: the kernel is asked to panic (panic=test). The
# boot must fail through the debug-exit device, the serial log must carry the
# panic message and a backtrace, and symbolize.sh must decode the frame of the
# function that panicked to a function name, a source file and a line.
run_panic() {
  local arch=$1 suite=$2 mode=${3:-test} label=panic_backtrace cpus=1 log img serial rc sym want=deliberate_panic
  if [ "$mode" = secondary ]; then label=panic_backtrace_secondary; cpus=4; fi
  # panic=null: the kernel reaches an object through the null address,
  # which must fault (physical page 0 is never mapped for it).
  if [ "$mode" = null ]; then label=null_object_faults; want=deliberate_null_access; fi
  # panic=park: processor 1 keeps its lock with interrupts off; the next
  # entry that takes every lock must stop the machine naming processor 1
  # within its bound, not hang (the 2026-11-25 kernel review).
  if [ "$mode" = park ]; then label=stall_named; cpus=2; want=stalled; fi
  log=$(logfile "$suite" "build.$label")
  local extra=; [ "$mode" = park ] && extra=" test=caps"   # capability calls: entries that take every lock
  img=$(build_image "$arch" "$log" "panic=$mode$extra") || { record fail "$suite" "$label" "image build failed (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$label")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp "$cpus" --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  rc=$?
  sym=$serial.symbolized
  "$TOOLS/symbolize.sh" --arch "$arch" "$serial" >"$sym" 2>&1
  if [ $rc != 1 ] || ! grep -q 'guest exit code 17' "$serial.qemu"; then
    record fail "$suite" "$label" "a panicking kernel did not leave with the failure code (exit status $rc)"; return 1
  fi
  if [ "$mode" = park ]; then
    if ! grep -aq '^PANIC: processor 1 has not let go of its lock in 10 s' "$serial"; then
      record fail "$suite" "$label" "a processor holding its lock for good was not named: $(grep -am1 '^PANIC' "$serial" | cut -c1-120) (serial: $serial)"; return 1
    fi
  elif [ "$mode" = null ]; then
    if ! grep -aq '^PANIC: kernel exception' "$serial"; then
      record fail "$suite" "$label" "a null object address did not fault: $(grep -am1 '^PANIC' "$serial" | cut -c1-120) (serial: $serial)"; return 1
    fi
  elif ! grep -aq '^PANIC: deliberate panic' "$serial"; then
    record fail "$suite" "$label" "no panic message on the serial port (serial: $serial)"; return 1
  fi
  if [ "$mode" = secondary ] && ! grep -aq '^PANIC: deliberate panic on processor 1' "$serial"; then
    record fail "$suite" "$label" "the secondary processor did not report its panic (serial: $serial)"; return 1
  fi
  # The other processors stop with it (the boot processor, still starting
  # them with interrupts masked, may not: at least one of the three must).
  if [ "$mode" = secondary ] && ! grep -aqE '^kernel: [1-3] of 3 other processors stopped' "$serial"; then
    record fail "$suite" "$label" "the other processors were not stopped: $(grep -am1 ' other processors stopped' "$serial") (serial: $serial)"; return 1
  fi
  if ! grep -aqE "$want at .+\.rs:[1-9][0-9]*" "$sym"; then
    record fail "$suite" "$label" "the backtrace does not decode to function, file and line (see $sym)"; return 1
  fi
  record pass "$suite" "$label"
}

# run_panic_screen <arch> <suite>: a kernel panic is on the screen (C30),
# for a machine whose serial port nobody reads. The machine has a display
# and no debug-exit device, so it stays up after panic=test; once the
# panic's last line is on the serial port the host takes a screendump, and
# the cells of the screen's second text row must be, pixel for pixel, the
# font's glyphs of "PANIC: deliberate panic" in white on black.
run_panic_screen() {
  local arch=$1 suite=$2 log img serial rc shot bad
  log=$(logfile "$suite" build.panic_screen)
  img=$(build_image "$arch" "$log" "panic=test") || { record fail "$suite" panic_screen "image build failed (log: $log)"; return 1; }
  serial=$(logfile "$suite" panic_screen)
  shot=$(cd "$(dirname "$serial")" && pwd)/panic_screen.ppm
  rm -f "$shot"
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 1 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --no-exit-device \
    --vga std --on "^  kernel slide=screendump $shot" --until '^  kernel slide' >"$serial.qemu" 2>&1
  rc=$?
  if [ $rc != 0 ] || [ ! -s "$shot" ]; then record fail "$suite" panic_screen "no screen taken after the panic (exit status $rc; serial: $serial)"; return 1; fi
  local screen
  screen=$(host_tool screen "$log") || { record fail "$suite" panic_screen "the screen check did not build: $(first_error "$log") (log: $log)"; return 1; }
  if bad=$("$screen" text "$shot" "$(checkout_of kernel)/formats/src/font.rs" 1 'PANIC: deliberate panic'); then record pass "$suite" panic_screen
  else record fail "$suite" panic_screen "${bad:-the screen check failed with no reason} (screen: $shot)"; fi
}

# run_boot_error <arch> <suite> <label> <expected text> <silica-image arguments...>
# A boot that cannot succeed must say why on the serial port and leave with
# the failure code. The image is built from the given ESP contents; $K, $L and
# $R in them stand for the stripped kernel, the loader and the root task.
run_boot_error() {
  local arch=$1 suite=$2 label=$3 want=$4 log dir serial rc a; shift 4
  log=$(logfile "$suite" "build.$label")
  build_image "$arch" "$log" >/dev/null || { record fail "$suite" "$label" "image build failed (log: $log)"; return 1; }
  # The pieces build_image just assembled: this run's copy, or the artifacts.
  local k l r tool out
  dir=$(art_dir "$arch"); k=$dir/kernel.stripped l=$dir/BOOTX64.EFI r=$dir/root.elf tool=$dir/silica-image
  if [ -n "${PIECES_ONCE:-}" ]; then dir=${PIECES_DIR:-$RUN}/pieces-kernel-$arch; k=$dir/kernel.stripped l=$dir/loader.efi r=$dir/root.elf tool=$dir/silica-image; fi
  out=${UNIT_DIR:-$dir}/error.img
  # The harness says it listens (QEMU's debug-exit device), as every test
  # image does: the loader and the kernel write the port only when told.
  printf 'exit=port\n' >"${UNIT_DIR:-$dir}/error-cmdline.txt" || return 1
  # Signed like every image, by this build's seed, unless the test is of
  # the signature (--no-sign: none; --sign $S: another signer's). $C is
  # another command line, for a test that changes it after signing.
  local c=${UNIT_DIR:-$dir}/error-other-cmdline.txt s=${UNIT_DIR:-$dir}/error-other.seed signed=1
  printf 'exit=port iommu=off
' >"$c" && printf 'another signer of thirty-two bytes' | head -c 32 >"$s" || return 1
  local -a args=("SILICA/CMDLINE.TXT=${UNIT_DIR:-$dir}/error-cmdline.txt")
  for a in "$@"; do
    case "$a" in --no-sign) signed=""; continue ;; --sign) signed="" ;; esac
    a=${a//\$K/$k}; a=${a//\$L/$l}; a=${a//\$R/$r}; a=${a//\$C/$c}; a=${a//\$S/$s}
    args+=("$a")
  done
  [ -z "$signed" ] || args+=(--sign "$(boot_seed)")
  "$tool" --out "$out" "${args[@]}" >"$log" 2>&1 || { record fail "$suite" "$label" "image build failed (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$label")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$out" --serial "$serial" --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  rc=$?
  if [ $rc != 1 ] || ! grep -q 'guest exit code 17' "$serial.qemu"; then
    record fail "$suite" "$label" "a boot that cannot succeed did not leave with the failure code (exit status $rc; serial: $serial)"; return 1
  fi
  if ! grep -aqF -- "$want" "$serial"; then
    record fail "$suite" "$label" "the serial log does not say: $want (serial: $serial)"; return 1
  fi
  record pass "$suite" "$label"
}

# No going back: a machine that has booted an image of one epoch boots
# none of an epoch below it, validly signed as it is (before: any image
# ever released booted for ever, its known holes with it). Images of
# epochs 4, 5 and 6 on one machine (its firmware's variables kept between
# boots), then the oldest on another.
run_boot_rollback() {
  local arch=$1 suite=$2 label=error.older_epoch log dir img e serial step epoch vars want rc n=0
  dir=${UNIT_DIR:-$RUN}/rollback; rm -rf "$dir"; mkdir -p "$dir" || return 1
  for e in 4 5 6; do
    log=$(logfile "$suite" "build.$label.$e")
    img=$(SILICA_BOOT_EPOCH=$e build_image "$arch" "$log") && cp "$img" "$dir/epoch$e.img" \
      || { record fail "$suite" "$label" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  done
  for step in "5 a boots" "4 a 5" "5 a boots" "6 a boots" "5 a 6" "4 a 6" "6 a boots" "4 b boots"; do
    read -r epoch vars want <<<"$step"; n=$((n + 1))
    serial=$(logfile "$suite" "$label.$n")
    "$TOOLS/qemu.sh" --arch "$arch" --image "$dir/epoch$epoch.img" --serial "$serial" --vars "$dir/vars-$vars.fd" \
      --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
    rc=$?
    if [ "$want" = boots ]; then
      [ $rc = 0 ] || { record fail "$suite" "$label" "step $n: epoch $epoch did not boot on machine $vars (exit status $rc; serial: $serial)"; return 1; }
    elif [ $rc = 0 ] || ! grep -aqF "ERROR: loader: this image is of epoch $epoch, and this machine has booted epoch $want" "$serial"; then
      record fail "$suite" "$label" "step $n: epoch $epoch was not refused on a machine that has booted epoch $want (exit status $rc; serial: $serial)"; return 1
    fi
  done
  rm -f "$dir"/epoch*.img
  record pass "$suite" "$label"
}

# run_cpu <arch> <suite> <label> <cpu model> [<refusal message>]: the test
# image on two emulated processors of that model (TCG). With a message, a
# processor Silica must refuse: the boot leaves with the failure code and
# says why. Without, one it must run on: the in-OS `fpu` test passes there
# (system calls, switches and the vector state, through a user program
# built for the baseline). One it must run on is booted with the owner's
# consent to run without a trusted entropy source (`entropy=accept`): an
# emulated Armv8.0 core has no RNDR, and the refusal without consent is
# cpu.no_rng's to show, not this test's.
run_cpu() {
  local arch=$1 suite=$2 label=$3 model=$4 want=${5:-} log img serial rc
  log=$(logfile "$suite" "build.$label")
  img=$(build_image "$arch" "$log" "$([ -n "$want" ] || echo test=fpu entropy=accept)") || { record fail "$suite" "$label" "image build failed (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$label")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --cpu "$model" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-120}" >"$serial.qemu" 2>&1
  rc=$?
  if [ -n "$want" ]; then
    if [ $rc != 1 ] || ! grep -q 'guest exit code 17' "$serial.qemu"; then
      record fail "$suite" "$label" "a processor Silica cannot run on was not refused with the failure code (exit status $rc; serial: $serial)"; return 1
    fi
    grep -aqF -- "$want" "$serial" || { record fail "$suite" "$label" "the serial log does not say: $want (serial: $serial)"; return 1; }
  elif [ $rc != 0 ] || ! grep -aqx 'TEST fpu PASS' <(tr -d '\r' <"$serial"); then
    record fail "$suite" "$label" "the fpu test did not pass on $model (exit status $rc; serial: $serial)"; return 1
  fi
  record pass "$suite" "$label"
}

# run_system <arch> <suite>: the system image (root task: the system
# repository's init) boots on two processors, starts its programs and
# reports BOOT OK through the debug-exit device.
run_system() {
  local arch=$1 suite=$2 log img serial rc t0 t1 wall at
  log=$(logfile "$suite" build.boot)
  img=$(build_system_image "$arch" "$log") || { record fail "$suite" boot "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" boot)
  t0=$(date -u +%s)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  rc=$?
  t1=$(date -u +%s)
  # The wall clock from the hardware clock, before any network (M4): the
  # emulator's clock is the host's, so the system's must fall within the
  # boot (2 s either way: the firmware's clock counts whole seconds).
  wall=$(tr -d '\r' <"$serial" | sed -n "s/^init: the wall clock is \([0-9T:-]*Z\) (the firmware's)$/\1/p" | head -1)
  at=$( [ -n "$wall" ] && date -u -d "$wall" +%s 2>/dev/null)
  if [ -n "$at" ] && [ "$at" -ge $((t0 - 2)) ] && [ "$at" -le $((t1 + 2)) ]; then record pass "$suite" wall_clock
  else record fail "$suite" wall_clock "the wall clock at boot was '${wall:-not said}', the host's between $(date -u -d @$t0 +%H:%M:%S) and $(date -u -d @$t1 +%H:%M:%S) (serial: $serial)"; fi
  if [ $rc = 0 ] && serial_has "$serial" -x 'BOOT OK'; then
    # The amd64 machine has an IOMMU: the system must not call itself unconfined there.
    if [ "$arch" = amd64 ] && grep -aq '^devmgr: this machine cannot confine DMA' "$serial"; then
      record fail "$suite" boot "the device manager says it cannot confine DMA on a machine with an IOMMU (serial: $serial)"; return 1
    fi
    record pass "$suite" boot; return 0
  fi
  [ -x "$TOOLS/symbolize.sh" ] && "$TOOLS/symbolize.sh" --arch "$arch" "$serial" >"$serial.symbolized" 2>&1
  record fail "$suite" boot "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"
  return 1
}

# run_unconfined <arch> <suite>: the same image on a machine without an
# IOMMU (spec/SPEC.md section 7, M3). The device manager must say
# that every driver it starts is trusted with all of memory, the drivers
# must still work (blkcheck's five checks on the disk), the system must come
# up, and nothing may say ERROR.
run_unconfined() {
  local arch=$1 suite=$2 log img serial rc text bad=""
  log=$(logfile "$suite" build.unconfined)
  img=$(build_system_image "$arch" "$log") || { record fail "$suite" unconfined "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" unconfined)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --no-iommu >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  { [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text"; } || bad="the system did not come up (exit status $rc)"
  [ -n "$bad" ] || grep -q '^devmgr: this machine cannot confine DMA: every driver started here is trusted with all of memory$' <<<"$text" ||
    bad="the device manager did not say that the drivers are unconfined"
  [ -n "$bad" ] || [ "$(grep -c '^TEST virtio-blk\.[a-z_]* PASS$' <<<"$text")" = 5 ] || bad="blkcheck did not pass every check on the disk"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" unconfined
  else record fail "$suite" unconfined "$bad (serial: $serial)"; fi
}

# nvme_machine <config> <image>: an NVMe controller the NVMe driver is
# tested on (spec/SPEC.md section 5.3), its namespaces snapshots of
# <image> (a system image: a GPT disk). Sets NVME_MACHINE (qemu.sh
# arguments), NVME_SAYS (extended expressions the serial log must match:
# what the driver found, so a configuration QEMU ignored fails the test),
# and for the same controller hot-added at port hp0, NVME_HOT (monitor
# commands; its namespace 1 the drive `hot`), NVME_HOT_MACHINE (qemu.sh
# arguments it needs beside --hotplug) and NVME_HOT_SAYS.
#   ""          one namespace of 512-byte blocks, a vector per queue
#   one_vector  one MSI-X vector, both queues interrupting on it
#   4k          a namespace of 4 KiB blocks
#   namespaces  namespace 1's format carries metadata (not served), 2 is
#               served, 3 has 4 KiB blocks (not served: one disk per
#               controller). Hot-added: namespace 1 is served and a second
#               is added while the driver starts (seen when next started).
nvme_machine() {
  local config=$1 img=$2 dev="nvme,id=hotdisk,bus=hp0,drive=hot,serial=silica-hot" k4=logical_block_size=4096,physical_block_size=4096
  local served='^nvme: [^:]*: namespace 1, [0-9]+ blocks of 512 bytes, [0-9]+ I/O entries, MSI-X 0 and 1,'
  NVME_MACHINE=(--nvme "$img") NVME_SAYS=("$served") NVME_HOT=("device_add $dev") NVME_HOT_MACHINE=() NVME_HOT_SAYS=("$served")
  case "$config" in
    "") ;;
    one_vector)
      NVME_MACHINE+=(--nvme-props msix_qsize=1) NVME_HOT=("device_add $dev,msix_qsize=1")
      NVME_SAYS=('^nvme: [^:]*: namespace 1, [0-9]+ blocks of 512 bytes, [0-9]+ I/O entries, MSI-X 0 only,') NVME_HOT_SAYS=("${NVME_SAYS[@]}") ;;
    4k)
      NVME_MACHINE+=(--nvme-props "$k4") NVME_HOT=("device_add $dev,$k4")
      NVME_SAYS=('^nvme: [^:]*: namespace 1, [0-9]+ blocks of 4096 bytes, [0-9]+ I/O entries, MSI-X 0 and 1,') NVME_HOT_SAYS=("${NVME_SAYS[@]}") ;;
    namespaces)
      NVME_MACHINE=(--drive "ns1=$img" --nvme-ns drive=ns1,nsid=1,ms=8 --drive "ns2=$img" --nvme-ns drive=ns2,nsid=2
        --drive "ns3=$img" --nvme-ns "drive=ns3,nsid=3,$k4")
      NVME_SAYS=('^nvme: namespace 1: not served: its format carries metadata$'
        '^nvme: namespace 3: [0-9]+ blocks of 4096 bytes, served$'
        '^nvme: [^:]*: namespace 2, [0-9]+ blocks of 512 bytes, ')
      NVME_HOT+=("device_add nvme-ns,bus=hotdisk,drive=hot2,nsid=2,$k4") NVME_HOT_MACHINE=(--drive "hot2=$img") ;;
    *) die "nvme_machine: no configuration $config" ;;
  esac
}

# run_nvme <arch> <suite> [config]: the second block driver, written from
# the class protocol's documentation alone (spec/SPEC.md section 7, M3). The
# system image boots with an NVMe controller beside the virtio disk (one of
# nvme_machine's configurations), and blkcheck runs the same checks on each
# disk: every one of NVMe's must pass, the driver must say it found the
# controller as configured, and the system must come up.
run_nvme() {
  local arch=$1 suite=$2 config=${3:-} test=nvme${3:+_$3} log img serial rc text check say bad=""
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  nvme_machine "$config" "$img"
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" "${NVME_MACHINE[@]}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for check in block_read block_write_read_back block_refusals block_in_flight block_many_pages; do
    if grep -qx "TEST nvme.$check PASS" <<<"$text"; then record pass "$suite" "$test.$check"
    else record fail "$suite" "$test.$check" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
  for say in "${NVME_SAYS[@]}"; do [ -n "$bad" ] || grep -qE "$say" <<<"$text" || bad="the driver never said: $say"; done
  [ -n "$bad" ] || { [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text"; } || bad="the system did not come up (exit status $rc)"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$bad (serial: $serial)"; fi
}

# run_ahci <arch> <suite>: SATA AHCI 1.3.1 controller driver (M5-01). Boots
# with a SATA disk attached to q35's ICH9 AHCI controller and verifies every
# blkcheck check passes over ahci.
run_ahci() {
  local arch=$1 suite=$2 log img serial rc text check bad=""
  log=$(logfile "$suite" build.ahci)
  img=$(build_system_image "$arch" "$log") || { record fail "$suite" ahci "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" ahci)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --drive "sata0=$img" --device "ide-hd,drive=sata0,bus=ide.0" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for check in block_read block_write_read_back block_refusals block_in_flight block_many_pages; do
    if grep -qx "TEST ahci.$check PASS" <<<"$text"; then record pass "$suite" "ahci.$check"
    else record fail "$suite" "ahci.$check" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
  grep -qE '^ahci: port [0-9]+: .*, ([2-9]|[1-3][0-9]) slots \(NCQ\)' <<<"$text" || bad="ahci did not bring up an active multi-slot NCQ SATA port"
  [ -n "$bad" ] || { [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text"; } || bad="the system did not come up (exit status $rc)"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" ahci
  else record fail "$suite" ahci "$bad (serial: $serial)"; fi
}
# run_nvme_unservable <arch> <suite>: an NVMe controller with no namespace
# the driver can serve (its only one's format carries metadata). The driver
# must say why and end well (status 0), the device manager must leave the
# controller alone rather than start the driver again, and the system must
# stay up: once the driver has ended the host presses the power button, and
# the system shuts down with nothing saying ERROR.
run_nvme_unservable() {
  local arch=$1 suite=$2 test=nvme_unservable log img serial rc text bad="" want
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --drive "ns1=$img" --nvme-ns drive=ns1,nsid=1,ms=8 \
    --on '^devmgr: nvme for 00:02\.0 ended with status 0$=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  [ $rc = 0 ] || bad="the machine was not turned off (exit status $rc)"
  for want in '^nvme: namespace 1: not served: its format carries metadata$' '^nvme: no namespace this driver can serve; leaving the controller alone$' \
              '^devmgr: nvme for 00:02\.0 ended with status 0$' '^init: shutting down'; do
    [ -n "$bad" ] || grep -qE "$want" <<<"$text" || bad="the serial log has no line matching: $want"
  done
  [ -n "$bad" ] || ! grep -q '^devmgr: nvme for .* started again' <<<"$text" || bad="the driver was started again"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$bad (serial: $serial)"; fi
}
run_nvme_one_vector() { run_nvme "$1" "$2" one_vector; }
run_nvme_4k() { run_nvme "$1" "$2" 4k; }
run_nvme_namespaces() { run_nvme "$1" "$2" namespaces; }

# run_net <arch> <suite>: the network interface's driver and data path
# (spec/SPEC.md section 7, M3). The system image boots with a virtio network
# device on QEMU's user-mode network (behind the IOMMU) and netcheck runs:
# an ARP request for the gateway must be answered, then 200 pings, with
# frames built by hand and sent from, and received into, the program's own
# memory. The system must come up and nothing may report an error.
# run_net_e1000e: the same over an Intel 82574 (M4: "runs the same tests
# over an e1000e interface"), its driver e1000e.
run_net_e1000e() { run_net "$1" "$2" e1000e; }

# run_net <arch> <suite> [nic]: the interface's checks (netcheck, the stack
# off): its link cycled, ARP and a ping; on virtio-net, in the same boot, a
# client at full queue depth while its link changes (netcheck.crowd): every
# completion must arrive and the link's news after them (the 2026-11-24
# audit: the news took the completion ring's place of a transmit's
# completion, which was lost). One boot for both: they need the same image.
run_net() {
  local arch=$1 suite=$2 nic=${3:-virtio} log img serial rc text name driver=virtio-net test=net crowd=() words="" names
  [ "$nic" = e1000e ] && driver=e1000e test=net_e1000e
  [ "$nic" = virtio ] && words=" netcheck.crowd=1" crowd=(--on '^netcheck: crowd: ready for the link to change$=set_link net0 off' --on '^netcheck: crowd: [0-9]+ transmits in flight$=set_link net0 on')
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=net off=netd netcheck.link=cycle$words") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --nic "$nic" \
    --on '^netcheck: ready for link down$=set_link net0 off' --on '^netcheck: confirmed link down$=set_link net0 on' "${crowd[@]}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  names=("$driver.link_cycle" "$driver.arp" "$driver.ping")
  [ "$nic" = virtio ] && names+=(crowd)
  for name in "${names[@]}"; do
    if grep -qx "TEST $name PASS" <<<"$text"; then record pass "$suite" "$name"
    else record fail "$suite" "$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
  if [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_udp_dns <arch> <suite>: capability-scoped UDP sockets and async DNS
# resolver in netd (`checks=net netcheck.udp_dns=1` with netd running).
run_udp_dns() {
  local arch=$1 suite=$2 log img serial rc text name test=udp_dns
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=net netcheck.udp_dns=1") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for name in udp_dns.scope_denied udp_dns.port_scope udp_dns.send_scope udp_dns.dns_isolation udp_dns.udp_roundtrip udp_dns.dns_resolver udp_dns.udp_starvation udp_dns.loopback_scope udp_dns.live_revoke udp_dns.delegates_go udp_dns.ipv6_stack; do
    if grep -qx "TEST $name PASS" <<<"$text"; then record pass "$suite" "$name"
    else record fail "$suite" "$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
  if [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_offline_loopback <arch> <suite>: IPv4+IPv6 TCP/UDP loopback & localhost DNS
# working in netd with zero NIC attached (`--net none`).
run_offline_loopback() {
  local arch=$1 suite=$2 log img serial rc text test=offline_loopback
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=net netcheck.offline=1") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if grep -qx "TEST offline_loopback PASS" <<<"$text"; then record pass "$suite" offline_loopback.loopback
  else record fail "$suite" offline_loopback.loopback "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  if [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_net_mac <arch> <suite>: a virtio NIC that reports a multicast address
# (QEMU's `mac=01:00:5e:00:00:01`). The driver must not take it as the
# interface's own: it says so and uses a locally administered one, with which
# the gateway answers ARP.
run_net_mac() {
  local arch=$1 suite=$2 log img serial rc text test=net_mac
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=net off=netd") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user \
    --nic virtio,mac=01:00:5e:00:00:01 >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if [ $rc != 0 ] || ! grep -qx 'TEST virtio-net.arp PASS' <<<"$text"; then
    record fail "$suite" "$test" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
  elif ! grep -q "^virtio-net: the device's address 01:00:5e:00:00:01 is multicast or zero" <<<"$text"; then
    record fail "$suite" "$test" "the driver took a multicast address for the interface's own (serial: $serial)"
  else record pass "$suite" "$test"; fi
}

# run_net_unplug_e1000e <arch> <suite>: the cable pulled during traffic on an
# Intel 82574 whose device holds transmits while its link is down, as the
# real one does (`devmgr.inject=e1000e:unplugged@1`; QEMU's model would send them
# nowhere at once). netcheck sends eight frames with the link down and waits
# past the driver's transmit limit: every one must be answered, the driver
# must not be started again or say ERROR, and the gateway must answer once
# the link is back.
run_net_unplug_e1000e() {
  local arch=$1 suite=$2 log img serial rc text test=net_unplug_e1000e
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=net off=netd netcheck.unplug=1 devmgr.inject=e1000e:unplugged@1") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" --net user --nic e1000e \
    --on '^netcheck: ready for unplug$=set_link net0 off' --on '^netcheck: ready for link up$=set_link net0 on' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if [ $rc != 0 ] || ! grep -qx 'TEST e1000e.unplug PASS' <<<"$text"; then
    record fail "$suite" "$test" "$(grep -m1 -aE '^(ERROR|PANIC)|^netcheck: unplugged' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
  elif ! grep -Fxq 'inject: Unplugged committed' <<<"$text"; then record fail "$suite" "$test" "the device never held transmits (serial: $serial)"
  elif grep -q '^devmgr: e1000e for .* started again' <<<"$text"; then record fail "$suite" "$test" "the driver was started again: a pulled cable was taken for a dead device (serial: $serial)"
  elif grep -q '^ERROR' <<<"$text"; then record fail "$suite" "$test" "$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140) (serial: $serial)"
  else record pass "$suite" "$test"; fi
}

# run_net_recovery <arch> <suite>: the network interface's driver
# restarted under load (spec/SPEC.md section 7, M3). netload pings the user-mode
# gateway with eight requests in flight while the device manager restarts
# virtio-net every 200 ms for 3 s: no transmit may fail, no recovery may
# take over 250 ms, and once the restarts stop every ping must be answered.
# net_recovery_e1000e: the same with an Intel 82574 and its driver.
run_net_recovery_e1000e() { NIC=e1000e run_net_recovery "$@"; }
run_net_recovery() {
  local arch=$1 suite=$2 log img serial rc text nic=${NIC:-virtio} name=net_recovery
  [ "$nic" = virtio ] || name=net_recovery_$nic
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=netload off=netd") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --nic "$nic" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if [ $rc = 0 ] && grep -qx 'NETLOAD OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_hotplug <arch> <suite> [nvme[_config]]: a disk put in while the
# system runs, used, and taken out (spec/SPEC.md section 7, M3). The machine has
# an empty PCI Express root port with native hot-plug (qemu.sh --hotplug)
# and a keyboard; once the device manager has armed the port the host adds
# a disk there (a virtio disk, or one of nvme_machine's NVMe controllers;
# a copy of the system image, so it has a partition table), types `start
# blkcheck` when the device manager says it arrived (blkcheck checks every
# disk: both must pass all five checks), and takes the disk out again once
# blkcheck has ended. The device manager must give it addresses and a
# driver, and end the driver when the disk is asked out; an NVMe driver must
# say it found the controller as configured; nothing may say ERROR.
run_hotplug() {
  local arch=$1 suite=$2 kind=${3:-virtio-blk} test=hotplug${3:+_$3} log img serial rc text hot bad="" driver id say cmd config want
  local -a add=() machine=() says=()
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  hot=$(dirname "$serial")/$test.img
  cp "$img" "$hot" || { record fail "$suite" "$test" "cannot copy the image to $hot"; return 1; }
  case "$kind" in
    virtio-blk) driver=virtio-blk id='1af4:1042 class 01\.00\.00'
      add=('device_add virtio-blk-pci,id=hotdisk,bus=hp0,drive=hot,disable-legacy=on,iommu_platform=on') ;;
    nvme|nvme_*) driver=nvme id='1b36:0010 class 01\.08\.02'
      config=${kind#nvme}; nvme_machine "${config#_}" "$img"
      add=("${NVME_HOT[@]}") machine=("${NVME_HOT_MACHINE[@]+"${NVME_HOT_MACHINE[@]}"}") says=("${NVME_HOT_SAYS[@]}") ;;
    *) die "run_hotplug: no disk $kind" ;;
  esac
  for cmd in "${add[@]}"; do machine+=(--on "^devmgr: 00:02\.0 takes devices while the system runs\$=$cmd"); done
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --hotplug "$hot" --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on "${machine[@]}" \
    --type "^devmgr: 01:00\\.0 $id arrived: $driver\$=start blkcheck\\n" \
    --on '^init: blkcheck ended$=device_del hotdisk' \
    --until "^devmgr: 01:00\\.0 was taken out; $driver ended\$" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  [ $rc = 0 ] || bad="the disk was not taken out (exit status $rc)"
  # Five checks on the boot disk (virtio) and five on the disk put in.
  want=5; [ $driver = virtio-blk ] && want=10
  [ -n "$bad" ] || { [ "$(grep -c '^TEST virtio-blk\.[a-z_]* PASS$' <<<"$text")" = $want ] && [ "$(grep -c "^TEST $driver\.[a-z_]* PASS\$" <<<"$text")" = $want ]; } \
    || bad="blkcheck did not pass every check on both disks"
  [ -n "$bad" ] || grep -q "^blkcheck: disk 0x100, driven by $driver\$" <<<"$text" || bad="blkcheck did not check the disk put in"
  for say in "${says[@]+"${says[@]}"}"; do [ -n "$bad" ] || grep -qE "$say" <<<"$text" || bad="the driver never said: $say"; done
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$bad (serial: $serial)"; fi
}
run_hotplug_nvme_one_vector() { run_hotplug "$1" "$2" nvme_one_vector; }

# run_hotplug_cycle <arch> <suite>: one slot, three devices in one boot: a
# virtio disk put in and taken out, then an NVMe controller (registers laid
# out otherwise), then a virtio disk again. Each must be driven, the third
# must get the interrupt lines the first had, and the machine must have as
# many lines free after the last departure as after the first (the
# 2026-11-24 audit: interrupt lines never came back, a slot worked once for
# each line the machine had, and the frames of one device's registers
# blocked a device laid out otherwise in the same slot).
run_hotplug_cycle() {
  local arch=$1 suite=$2 test=hotplug_cycle log img serial rc text bad="" d2 d3 l1 l3 f1 f3 vb t
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  d2=$(dirname "$serial")/$test.2.img; d3=$(dirname "$serial")/$test.3.img
  cp "$img" "$(dirname "$serial")/$test.img" && cp "$img" "$d2" && cp "$img" "$d3" || { record fail "$suite" "$test" "cannot copy the disks"; return 1; }
  vb='disable-legacy=on,iommu_platform=on'
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" \
    --hotplug "$(dirname "$serial")/$test.img" \
    --on "^devmgr: the power button is armed\$=drive_add 0 if=none,id=hot2,format=raw,file=$d2" \
    --on "^devmgr: 00:02\\.0 [0-9a-f]{4}:[0-9a-f]{4} class 06\\.04\\.00=drive_add 0 if=none,id=hot3,format=raw,file=$d3" \
    --on "^devmgr: 00:02\\.0 takes devices while the system runs\$=device_add virtio-blk-pci,id=hot1,bus=hp0,drive=hot,$vb" \
    --on "^devmgr: 00:02\\.0: arrival 1 in the slot=device_del hot1" \
    --on "^devmgr: 00:02\\.0: departure 1 from the slot=device_add nvme,id=hot2dev,bus=hp0,drive=hot2,serial=hot2" \
    --on "^devmgr: 00:02\\.0: arrival 2 in the slot=device_del hot2dev" \
    --on "^devmgr: 00:02\\.0: departure 2 from the slot=device_add virtio-blk-pci,id=hot3dev,bus=hp0,drive=hot3,$vb" \
    --on "^devmgr: 00:02\\.0: arrival 3 in the slot=device_del hot3dev" \
    --until '^devmgr: 00:02\.0: departure 3 from the slot' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  [ $rc = 0 ] || bad="three devices did not come and go (exit status $rc; the last slot line: $(grep -a 'devmgr: 00:02\.0' <<<"$text" | tail -1 | cut -c1-120))"
  [ -n "$bad" ] || [ "$(grep -c '^devmgr: 01:00\.0 1af4:1042 class 01\.00\.00 arrived: virtio-blk$' <<<"$text")" = 2 ] || bad="the virtio disk was not found and driven both times"
  [ -n "$bad" ] || grep -q '^devmgr: 01:00\.0 1b36:0010 class 01\.08\.02 arrived: nvme$' <<<"$text" || bad="the NVMe controller put in after the virtio disk was not found"
  [ -n "$bad" ] || ! grep -q 'is not driven' <<<"$text" || bad="$(grep -m1 'is not driven' <<<"$text" | cut -c1-140)"
  l1=$(sed -nE 's/^devmgr: 00:02\.0: arrival 1 in the slot, (interrupt lines [0-9]+ to [0-9]+),.*/\1/p' <<<"$text")
  l3=$(sed -nE 's/^devmgr: 00:02\.0: arrival 3 in the slot, (interrupt lines [0-9]+ to [0-9]+),.*/\1/p' <<<"$text")
  [ -n "$bad" ] || { [ -n "$l1" ] && [ "$l1" = "$l3" ]; } || bad="the third device got $l3, the first $l1: lines were not given back"
  f1=$(sed -nE 's/^devmgr: 00:02\.0: departure 1 from the slot, ([0-9]+) lines free.*/\1/p' <<<"$text")
  f3=$(sed -nE 's/^devmgr: 00:02\.0: departure 3 from the slot, ([0-9]+) lines free.*/\1/p' <<<"$text")
  [ -n "$bad" ] || { [ -n "$f1" ] && [ "$f1" = "$f3" ]; } || bad="$f1 lines were free after the first departure, $f3 after the third"
  # The device manager serves while a slot's device comes up (its link,
  # then 100 ms): no turn of its loop may hold it 50 ms (before, it spun
  # through the wait, up to 1.1 s, with every client and fault report).
  t=$(sed -nE 's/^devmgr: 00:02\.0: departure 3 from the slot, .*longest turn ([0-9]+) ms$/\1/p' <<<"$text")
  [ -n "$bad" ] || { [ -n "$t" ] && [ "$t" -lt 50 ]; } || bad="the device manager went ${t:-?} ms without listening while devices came and went"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$test"
  else record fail "$suite" "$test" "$bad (serial: $serial)"; fi
}
run_hotplug_nvme_4k() { run_hotplug "$1" "$2" nvme_4k; }
run_hotplug_nvme_namespaces() { run_hotplug "$1" "$2" nvme_namespaces; }

# run_partitions <arch> <suite>: the block server (spec/SPEC.md section 7, M3).
# partcheck opens the boot disk's first partition through it, as a disk of
# its own (a capability the driver narrowed to the partition), and checks
# its size, that its block 0 is the disk's block where it starts, that
# nothing past its end is reached, and that a write lands in the right
# place on the disk.
run_partitions() {
  local arch=$1 suite=$2 log img serial rc text name
  log=$(logfile "$suite" build.partitions)
  img=$(build_system_image "$arch" "$log" "checks=partitions") || { record fail "$suite" partitions "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" partitions)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for name in listed_whole size offset confined write scopes opens_bounded narrowing_bounded flush_bounded holders_apart windows_kept connections_bounded reclaimed_with_inner device_list; do
    if grep -qx "TEST partitions.$name PASS" <<<"$text"; then record pass "$suite" "partitions_$name"
    else record fail "$suite" "partitions_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
}

# run_partitions_peers <arch> <suite>: two programs holding partitions of
# one disk through the block server, each its own at the driver. partcheck,
# after its checks, opens one partition with a notice of its driver's end,
# then holds all of the disk its share allows (partcheck.hold); the shell's
# `trace`, typed at the console port, opens a partition of the same disk,
# connects, reads and asks for the trace; the shell starts the disk's driver
# again (`restart-driver`), and partcheck must hear of it; then the machine
# is turned off. Before, every client of the block server was the block
# server's at the driver: one holding 16 connected partitions left every
# other no connection, and each client's notice of its driver's end was
# replaced by the next client's open.
run_partitions_peers() {
  local arch=$1 suite=$2 name=partitions_peers log img serial port text
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=partitions partcheck.hold=1") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  port=$serial.port
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" \
    --console-port "$port" --port-type '^partcheck: holding [0-9]+ partitions=trace\rrestart-driver 00:01.0\r' \
    --port-type "^partcheck: heard its partition's driver end=shutdown\r" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  if ! grep -q '^partcheck: holding [0-9]* partitions' <<<"$text"; then
    record fail "$suite" "$name" "partcheck did not hold the disk: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-140) (serial: $serial)"
  elif ! tr -d '\r' <"$port" 2>/dev/null | grep -aq 'accepted by the device'; then
    record fail "$suite" "$name" "the shell's trace of a partition failed while another program held its share: $(tr -d '\r' <"$port" 2>/dev/null | grep -am1 '^trace' | cut -c1-120) (port: $port)"
  elif ! grep -q "^partcheck: heard its partition's driver end" <<<"$text"; then
    record fail "$suite" "$name" "partcheck did not hear its partition's driver end after another program opened the disk (serial: $serial)"
  else
    record pass "$suite" "$name"
  fi
}

# run_partitions_delegator <arch> <suite>: a block server that abuses
# `delegate` (a test image's hook, partitions.hostile_delegate) opens the
# disk for 40 clients it makes up and holds every connection and frame it is
# let; partcheck (partcheck.direct) then opens the disk through the device
# manager, its own share, connects, registers memory and reads. Before,
# each made-up client was a share of its own and they filled the driver's
# capability space for every program.
run_partitions_delegator() {
  local arch=$1 suite=$2 name=partitions_delegator log img serial text
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=partitions partitions.hostile_delegate=1 partcheck.direct=1") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  if ! grep -q '^partitions: a hostile delegator holds' <<<"$text"; then
    record fail "$suite" "$name" "the hostile block server did not run (serial: $serial)"
  elif grep -qx "TEST partitions.direct PASS" <<<"$text"; then
    record pass "$suite" "$name"
  else
    record fail "$suite" "$name" "$(grep -m1 -aE "^(ERROR|PANIC|partitions: a hostile)" <<<"$text" | cut -c1-160) (serial: $serial)"
  fi
}


# run_partitions_full_table <arch> <suite>: a second disk whose GPT is full
# (128 partitions, host-tools' gptdisk). The block server's list is answered
# a part at a time, so every caller gets all 129 partitions of the machine
# (the 2026-11-24 audit: one full table made the list too long for a message,
# refused to everyone: partcheck said "the block server does not answer").
run_partitions_full_table() {
  local arch=$1 suite=$2 name=partitions_full_table log img serial disk gptdisk text
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=partitions partcheck.partitions=129") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" "$name" "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  disk=${serial%.log}.gpt128.img
  "$gptdisk" "$disk" 128 || { record fail "$suite" "$name" "gptdisk failed"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  if grep -q '^partitions: disk 0x[0-9a-f]*: 128 partitions$' <<<"$text" && grep -qx "TEST partitions.listed_whole PASS" <<<"$text" \
      && grep -q '^partcheck: 129 partitions listed, in [2-9] parts$' <<<"$text"; then
    record pass "$suite" "$name"
  else
    record fail "$suite" "$name" "not every partition of a full table was listed: $(grep -m1 -aE "^(ERROR|PANIC|partcheck: [0-9])" <<<"$text" | cut -c1-140) (serial: $serial)"
  fi
  rm -f "$disk"
}

# run_partitions_backup_gpt <arch> <suite>: a disk (host-tools' gptdisk,
# four partitions) whose primary GPT header is damaged (its checksum zeroed),
# put in while the system runs (the firmware repairs a primary GPT it finds
# at boot, from the backup: only a disk that arrives later shows what the
# block server does). It reads the backup at the disk's last block and lists
# all four, saying so. Before, it read the primary alone and offered the
# disk whole, its partitions unreachable.
run_partitions_backup_gpt() {
  local arch=$1 suite=$2 name=partitions_backup_gpt log img serial disk gptdisk text
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" "$name" "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  disk=${serial%.log}.gpt4.img
  "$gptdisk" "$disk" 4 || { record fail "$suite" "$name" "gptdisk failed"; return 1; }
  # The primary header's CRC32 (block 1, offset 16) zeroed.
  dd if=/dev/zero of="$disk" bs=1 count=4 seek=$((512 + 16)) conv=notrunc status=none || { record fail "$suite" "$name" "cannot damage the disk"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --hotplug "$disk" \
    --on '^devmgr: 00:02\.0 takes devices while the system runs$=device_add virtio-blk-pci,id=hotdisk,bus=hp0,drive=hot,disable-legacy=on,iommu_platform=on' \
    --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on --type '^devmgr: 01:00\.0 1af4:1042 class 01\.00\.00 arrived: virtio-blk$=trace\n' \
    --until '^partitions: disk 0x100: [0-9]+ partitions$' >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  if grep -q '^partitions: disk 0x100: its GPT header.s checksum is wrong; its backup GPT is used$' <<<"$text" \
      && grep -q '^partitions: disk 0x100: 4 partitions$' <<<"$text"; then
    record pass "$suite" "$name"
  else
    record fail "$suite" "$name" "a disk whose primary GPT is damaged did not list its partitions from the backup: $(grep -m1 -aE "^(ERROR|PANIC|partitions: disk 0x100)" <<<"$text" | cut -c1-140) (serial: $serial)"
  fi
  rm -f "$disk"
}

# run_fs <arch> <suite>: the filesystem service on a data partition
# (spec/SPEC.md section 7, M5), over boots of one image with one data disk
# (host-tools' gptdisk: one empty partition of the Silica data type).
# 1. fscheck finds a new volume: files, frames, a long listing, renames;
#    then what an attacker tries (names that lead out, scopes widened,
#    rename into what it may not add to, a forged badge, frames it does not
#    own all of, a revoked capability); then records committed one by one
#    with fsd restarted under them, the volume checked whole after each,
#    until the emulator is ended at a record: power lost.
# 2. The host reads the disk: none of what was written is there to read.
# 3. A copy of the disk in another machine (another secret): fsd says the
#    volume is sealed to another key and writes nothing.
# 4. The first machine again: what was left is there, every record said
#    committed before the power went is there, the volume checks out, fills
#    to a clean refusal and has its room back after.
run_fs() {
  local arch=$1 suite=$2 log img serial dir disk gptdisk text name last found why=""
  log=$(logfile "$suite" build.fs)
  img=$(build_system_image "$arch" "$log" "checks=fs") || { record fail "$suite" fs "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" fs "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/fs; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" fs "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" fs)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-120}" --until '^fscheck: committed 450$' >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in volume files frames listing rename names_confined scopes rename_target_checked badge_unforgeable frames_confined revoked removed_is_gone watch locks mapped restart_under_load; do
    if grep -qx "TEST fs.$name PASS" <<<"$text"; then record pass "$suite" "fs_$name"
    else record fail "$suite" "fs_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial)"; fi
  done
  # The emulator is ended while the guest writes, so the serial log can stop
  # partway through a line ("fscheck: committed 53" of 530): only lines the
  # guest finished count as said.
  local said=$text
  [ -z "$(tail -c 1 "$serial")" ] || said=${text%$'\n'*}
  last=$(sed -n 's/^fscheck: committed \([0-9]*\)$/\1/p' <<<"$said" | tail -n 1)
  [ "${last:-0}" -ge 450 ] || { record fail "$suite" fs_power_cut "the first boot did not reach the record the power is cut at: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial)"; return 1; }

  # At rest: no file's bytes and no name.
  if LC_ALL=C grep -qa -e 'what was written is what is read' -e 'file-with-a-name' -e 'fscheck' "$disk"; then
    record fail "$suite" fs_sealed_at_rest "the data disk holds a file's bytes or a name in the clear ($disk)"
  else record pass "$suite" fs_sealed_at_rest; fi

  # Another machine.
  cp "$disk" "$dir/taken.img"
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial.taken" --disk "$dir/taken.img" --vars "$dir/other-vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-60}" --until '^fsd: (no volume: the volume|new volume|volume mounted)' >"$serial.taken.qemu" 2>&1
  if serial_has "$serial.taken" '^fsd: no volume: the volume on the data partition is sealed to another key; it is left as it is$' && cmp -s "$disk" "$dir/taken.img"; then
    record pass "$suite" fs_sealed_to_machine
  else
    record fail "$suite" fs_sealed_to_machine "a machine with another secret did not refuse the volume and leave it alone: $(tr -d '\r' <"$serial.taken" | grep -m1 -aE '^(fsd:|ERROR|PANIC)' | cut -c1-160) (serial: $serial.taken)"
  fi
  rm -f "$dir/taken.img"

  # The first machine, after the power cut.
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial.second" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-180}" >"$serial.second.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial.second")
  found=$(sed -n 's/^fscheck: found \([0-9]*\) records$/\1/p' <<<"$text")
  if [ -n "$found" ] && [ "$found" -gt "$last" ]; then record pass "$suite" fs_power_cut
  else record fail "$suite" fs_power_cut "records 0 to $last were committed when the power was cut; the next boot found ${found:-none}: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial.second)"; fi
  for name in kept_across_boots full_volume; do
    if grep -qx "TEST fs.$name PASS" <<<"$text"; then record pass "$suite" "fs_$name"
    else record fail "$suite" "fs_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial.second)"; fi
  done
  if grep -qx 'FSCHECK OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" fs
  else record fail "$suite" fs "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (serial: $serial.second)"; fi
  rm -f "$disk"
}

# run_hosted <arch> <suite>: programs built as programs are built for other
# systems (spec/SPEC.md section 7, M5): hosted-std, a Rust program that
# depends on nothing but Rust's own std, and hosted-c, a C program written
# against silica.h, each linked with the hosted runtime (system/hosted)
# alone. hostedcheck starts each in a sandbox of two directories on the
# data volume, one read-only; each checks files, directories, threads,
# locks, thread-local data, time and its options, and that nothing beyond
# its two directories can be named (`..`, absolute paths, the read-only
# one written); then the sandbox's writable directory is revoked while it
# runs, and every later use of it must fail. hosted-std also holds the
# network stack, to listen on port 7 only: it must be refused another
# port and connecting out, and serve the line this host sends it (through
# QEMU's user network) back in capitals.
run_hosted() {
  local arch=$1 suite=$2 log img gptdisk dir disk serial text name port qemu i reply=""
  local silica_cc=${SILICA_CC:-${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/clang}
  if [ ! -x "$silica_cc" ] || ! rustup toolchain list 2>/dev/null | grep -q '^silica-native'; then
    # A hosted runner has no Silica toolchain and cannot build one in its
    # time; anywhere else nothing would say that std is not tested.
    if [ -z "${CI:-}" ]; then
      record fail "$suite" hosted "native Silica C/C++/Rust toolchain not installed (run ./tools/toolchain.sh)"
      return 1
    fi
    record skip "$suite" hosted "native Silica C/C++/Rust toolchain not installed (run ./tools/toolchain.sh)"
    return 0
  fi
  log=$(logfile "$suite" build.hosted)
  img=$(build_system_image "$arch" "$log" "checks=hosted") || { record fail "$suite" hosted "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" hosted "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/hosted; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" hosted "gptdisk failed"; return 1; }
  port=$(host_ports 1) || { record fail "$suite" hosted "no free host port below the ephemeral range"; return 1; }
  serial=$(logfile "$suite" hosted)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --net "user:$port-7" --nic virtio --timeout "${SILICA_QEMU_TIMEOUT:-180}" --until '^hostedcheck: done$' >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^hosted-std: listening on port 7$' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  # The guest may not have its address yet: QEMU takes the connection and
  # ends it when it cannot reach the guest, and the host tries again.
  if serial_has "$serial" '^hosted-std: listening on port 7$'; then
    for i in $(seq 100); do
      reply=$({ exec 3<>"/dev/tcp/127.0.0.1/$port" && printf 'hello from the host\n' >&3 && timeout 10 head -n 1 <&3; } 2>/dev/null)
      [ -n "$reply" ] && break
      sleep 0.2
    done
  fi
  wait $qemu
  text=$(tr -d '\r\0' <"$serial")
  if [ "$reply" = "HELLO FROM THE HOST" ]; then record pass "$suite" hosted_std_net
  else record fail "$suite" hosted_std_net "the host sent a line to port 7 and got back '${reply}': $(grep -m1 -aE "^(ERROR|PANIC|hosted-std: (FAILED|listening))" <<<"$text" | cut -c1-200) (serial: $serial)"; fi
  for name in std c net fault.declined fault.inherited fault.breakpoint; do
    if grep -qx "TEST hosted.$name PASS" <<<"$text"; then record pass "$suite" "hosted_$name"
    else record fail "$suite" "hosted_$name" "$(grep -m1 -aE "^(ERROR|PANIC|hosted-$name: (FAILED|it returned))" <<<"$text" | cut -c1-200) (serial: $serial)"; fi
  done
  rm -rf "$dir"
}

# Little-endian binary integer emitters for packing test bundles without
# disallowed host scripting runtimes.
tc_le32() {
  local v=$1
  printf "\\x$(printf '%02x' $((v & 255)))\\x$(printf '%02x' $(((v >> 8) & 255)))\\x$(printf '%02x' $(((v >> 16) & 255)))\\x$(printf '%02x' $(((v >> 24) & 255)))"
}
tc_le64() {
  local v=$1
  tc_le32 $((v & 0xffffffff))
  tc_le32 $(((v >> 32) & 0xffffffff))
}
tc_pack_bundle() {
  local out=$1; shift
  {
    tc_le32 $#
    local spec name path sz
    for spec in "$@"; do
      name=${spec%%=*}
      path=${spec#*=}
      sz=$(stat -c %s "$path") || return 1
      tc_le32 "${#name}"
      printf '%s' "$name"
      tc_le64 "$sz"
      cat "$path" || return 1
    done
  } >"$out"
}

# run_toolchain <arch> <suite>: end-to-end verification of Silica's first-class
# C and C++ toolchain (Clang, LLD, compiler-rt, libunwind, libc++abi, libc++,
# ld-silica.so, mlibc, and CMake). Runs host identity/search-path/CMake/ELF
# checks, then boots unmodified Silica in QEMU to execute Dynamic PIE C++20,
# Static PIE C11, and zero-capability C++ programs against live FS grants +
# revocation, silica.pkg.Loader + dlopen + W^X rejection, TCP/UDP/DNS, JIT
# RW->RX, threads, TLS, C++ exceptions, and Silica fault handling. The
# native Rust IDL compiler regenerates the protocol tree in the guest.
run_toolchain() {
  local arch=$1 suite=$2 log dir sysroot cc cxx readelf strip tsrc
  cc=${SILICA_CC:-${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/clang}
  cxx=${SILICA_CXX:-${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/clang++}
  readelf=${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/llvm-readelf
  strip=${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/llvm-strip
  sysroot=$WS/target/sysroot-$arch-projectsilica-silica
  tsrc=$WS/mlibc/tests/silica
  local required
  for required in "$cc" "$cxx" "$readelf" "$strip"; do
    if [ ! -x "$required" ]; then
      record fail "$suite" toolchain "missing compiler tool $required (run ./tools/toolchain.sh --arch all)"
      return 1
    fi
  done
  for required in "$sysroot/lib" "$tsrc" "$WS/llvm-project/silica/cmake/silica-$arch.cmake"; do
    if [ ! -e "$required" ]; then
      record fail "$suite" toolchain "missing $required (run ./bootstrap.sh --toolchain and ./tools/toolchain.sh --arch all)"
      return 1
    fi
  done

  log=$(logfile "$suite" build.toolchain)
  : >"$log"
  dir=${UNIT_DIR:-$RUN}/toolchain-$arch; rm -rf "$dir"; mkdir -p "$dir"

  # 1. Predefined macro purity across all Silica triples (C and C++).
  local m_ok=1 ta lang defs
  for ta in amd64 aarch64 riscv64; do
    for lang in c c++; do
      local tool=$cc; [ "$lang" = c++ ] && tool=$cxx
      defs=$("$tool" --target="$ta-projectsilica-silica" -dM -E -x "$lang" /dev/null 2>>"$log") || { m_ok=0; break 2; }
      grep -qx '#define __silica__ 1' <<<"$defs" || { echo "missing __silica__ ($ta $lang)" >>"$log"; m_ok=0; break 2; }
      grep -qx '#define __ELF__ 1' <<<"$defs" || { echo "missing __ELF__ ($ta $lang)" >>"$log"; m_ok=0; break 2; }
      if grep -qE '^#define (__linux__|linux|__linux|__gnu_linux__|__unix__|unix|__unix|_GNU_SOURCE)\b' <<<"$defs"; then
        echo "forbidden macro ($ta $lang): $(grep -E '^#define (__linux__|linux|__linux|__gnu_linux__|__unix__|unix|__unix|_GNU_SOURCE)\b' <<<"$defs")" >>"$log"
        m_ok=0; break 2
      fi
    done
  done
  if [ "$m_ok" = 1 ]; then record pass "$suite" toolchain_macros
  else record fail "$suite" toolchain_macros "predefined macro purity failed (log: $log)"; fi

  # 2. Header search path purity (no /usr/* or host LLVM include fallback).
  local sp
  sp=$("$cxx" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -E -v -x c++ /dev/null 2>&1 >/dev/null)
  if grep -qF "$sysroot/include/c++/v1" <<<"$sp" \
     && grep -qF "$sysroot/include" <<<"$sp" \
     && ! grep -qE '^[[:space:]]+/usr/' <<<"$sp" \
     && ! grep -qF "${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/include" <<<"$sp"; then
    record pass "$suite" toolchain_search_paths
  else
    printf '%s\n' "$sp" >>"$log"
    record fail "$suite" toolchain_search_paths "header search path leak or missing sysroot path (log: $log)"
  fi

  # 3. CMake cross-configure + build using llvm-project/silica/cmake/silica-$arch.cmake.
  local cm_ok=0
  if command -v cmake >/dev/null 2>&1 && [ -f "$WS/llvm-project/silica/cmake/silica-$arch.cmake" ]; then
    mkdir -p "$dir/cm-src" "$dir/cm-bld"
    cat >"$dir/cm-src/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.20)
project(silica_cmake_probe LANGUAGES C CXX)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Silica")
  message(FATAL_ERROR "CMAKE_SYSTEM_NAME=${CMAKE_SYSTEM_NAME}, expected Silica")
endif()
if(NOT SILICA)
  message(FATAL_ERROR "SILICA variable is not set")
endif()
if(UNIX)
  message(FATAL_ERROR "UNIX must not be true on Silica")
endif()
if(LINUX)
  message(FATAL_ERROR "LINUX must not be true on Silica")
endif()
add_executable(probe main.cpp)
EOF
    cat >"$dir/cm-src/main.cpp" <<'EOF'
#if !defined(__silica__) || defined(__linux__) || defined(__unix__)
#error "bad macros"
#endif
#include <iostream>
int main() { std::cout << "ok\n"; return 0; }
EOF
    if cmake -S "$dir/cm-src" -B "$dir/cm-bld" -G Ninja \
         -DCMAKE_TOOLCHAIN_FILE="$WS/llvm-project/silica/cmake/silica-$arch.cmake" \
         -DSILICA_LLVM_BIN="${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin" \
         -DSILICA_SYSROOT="$sysroot" >>"$log" 2>&1 \
       && cmake --build "$dir/cm-bld" >>"$log" 2>&1 \
       && [ -f "$dir/cm-bld/probe" ]; then
      cm_ok=1
    fi
  fi
  if [ "$cm_ok" = 1 ]; then record pass "$suite" toolchain_cmake
  else record fail "$suite" toolchain_cmake "CMake Silica cross-build failed (log: $log)"; fi

  # 4. Compile guest test suite directly to <arch>-projectsilica-silica.
  local b_ok=1
  "$cxx" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c++20 -O2 -shared -fPIC \
    "$tsrc/libplugin.cpp" -o "$dir/libplugin.so" >>"$log" 2>&1 || b_ok=0
  "$cc" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c11 -O2 -shared -fPIC \
    "$tsrc/libdirplugin.c" -o "$dir/libdirplugin.so" >>"$log" 2>&1 || b_ok=0
  "$cxx" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c++20 -O2 \
    "$tsrc/test_cxx20.cpp" -o "$dir/test-cxx-dyn" >>"$log" 2>&1 || b_ok=0
  "$cc" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c11 -O2 -static-pie \
    "$tsrc/test_c11.c" -o "$dir/test-c-static-pie" >>"$log" 2>&1 || b_ok=0
  "$cxx" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c++20 -O2 -static-pie \
    "$tsrc/test_zero_cap.cpp" -o "$dir/test-zero-cap" >>"$log" 2>&1 || b_ok=0
  "$cxx" --target="$arch-projectsilica-silica" --sysroot="$sysroot" -std=c++20 -O2 -static-pie \
    "$tsrc/toolchaincheck.cpp" -o "$dir/toolchaincheck" >>"$log" 2>&1 || b_ok=0
  if [ "$b_ok" != 1 ]; then
    record fail "$suite" toolchain_build "compiling Silica C/C++ test suite failed: $(first_error "$log") (log: $log)"
    rm -rf "$dir"
    return 1
  fi
  record pass "$suite" toolchain_build

  # Build the same unmodified IDL compiler for the bootstrap host and
  # the guest. Only the parent gets the reference modules.
  local idl cache target="$arch-projectsilica-silica" source module LC_ALL=C
  idl=$(checkout_of idl)
  cache=$(cache_of idl)/toolchain-$arch
  local -a sources=("$idl"/protocols/silica/*/*.idl) idl_bundle=()
  if ! (cd "$idl" &&
        CARGO_TARGET_DIR="$cache/host" cargo build --locked --offline --release -p silica-idlc &&
        CARGO_TARGET_DIR="$cache/native" "$TOOLS/silica-cargo.sh" build --locked --offline --release -p silica-idlc --target "$target" &&
        cp "$cache/native/$target/release/silica-idlc" "$dir/silica-idlc" &&
        mkdir "$dir/expected" &&
        "$cache/host/release/silica-idlc" rust "$dir/expected" "${sources[@]}") >>"$log" 2>&1; then
    record fail "$suite" toolchain_idlc "IDL compiler or reference build failed (log: $log)"
    return 1
  fi
  for source in "${sources[@]}"; do idl_bundle+=("${source#"$idl/protocols/"}=$source"); done
  for module in "$dir"/expected/*.rs; do idl_bundle+=("expected/${module##*/}=$module"); done
  if [ "${#idl_bundle[@]}" -ne "$((2 * ${#sources[@]}))" ]; then
    record fail "$suite" toolchain_idlc "expected one module per protocol (log: $log)"
    return 1
  fi

  if ! rustc +silica-native --target "$target" --edition 2024 -O "$tsrc/test_process.rs" -o "$dir/test-process" >>"$log" 2>&1; then
    record fail "$suite" toolchain_process "process test build failed (log: $log)"
    return 1
  fi

  # The guest signs its generated modules with a public test fixture.
  # Only the parent compares against the independent bootstrap outputs.
  local pkg_cache pkgmake
  pkg_cache=$(cache_of os)/pkgmake-$arch
  if ! pkgmake=$(host_tool pkgmake "$log.pkgmake") ||
      ! (cd "$(checkout_of os)" &&
         CARGO_TARGET_DIR="$pkg_cache" "$TOOLS/silica-cargo.sh" build --locked --offline --release --target "$target" --bin pkgmake --bin silica-sdk &&
         cp "$pkg_cache/$target/release/"{pkgmake,silica-sdk} "$dir/" &&
         head -c 32 /dev/zero >"$dir/test.seed" &&
         "$pkgmake" keys "$dir/test.seed" "$dir/package.keys" &&
         "$pkgmake" bundle "$dir/test.seed" protocols "$dir/expected" "$dir/package.manifest" "$dir/package.signature" &&
         "$pkgmake" verify "$dir/package.keys" protocols "$dir/expected" "$dir/package.manifest" "$dir/package.signature") >>"$log" 2>&1; then
    record fail "$suite" toolchain_pkgmake "package tool or reference build failed (log: $log)"
    return 1
  fi

  # 5. ELF identity & security hardening verification.
  local elf_ok=1 f h l d
  for f in "$dir/test-cxx-dyn" "$dir/test-c-static-pie" "$dir/libplugin.so" "$dir/silica-idlc" "$dir/test-process" "$dir/pkgmake" "$dir/silica-sdk"; do
    if ! h=$("$readelf" -h "$f" 2>>"$log") ||
       ! l=$("$readelf" -lW "$f" 2>>"$log") ||
       ! d=$("$readelf" -d "$f" 2>>"$log"); then
      echo "$f: llvm-readelf failed" >>"$log"
      elf_ok=0
      continue
    fi
    # Check the completed dump. A grep -q pipeline can SIGPIPE the reader.
    printf '%s\n%s\n%s\n%s\n' "$f" "$h" "$l" "$d" >>"$log"
    if [ "$f" = "$dir/test-cxx-dyn" ]; then
      grep -Eq '^[[:space:]]*\[Requesting program interpreter: ld-silica\.so\][[:space:]]*$' <<<"$l" ||
        { echo "$f: bad PT_INTERP" >>"$log"; elf_ok=0; }
    elif grep -q 'INTERP' <<<"$l"; then
      echo "$f: unexpected PT_INTERP" >>"$log"
      elf_ok=0
    fi
    grep -q 'OS/ABI:[[:space:]]*UNIX - System V' <<<"$h" || { echo "$f: bad OS/ABI" >>"$log"; elf_ok=0; }
    grep -q 'Class:[[:space:]]*ELF64' <<<"$h" || { echo "$f: expected ELF64" >>"$log"; elf_ok=0; }
    grep -q 'Type:[[:space:]]*DYN' <<<"$h" || { echo "$f: not DYN/PIE" >>"$log"; elf_ok=0; }
    if [[ "$f" != "$dir/test-cxx-dyn" && "$f" != "$dir/libplugin.so" ]] && grep -q '(NEEDED)' <<<"$d"; then
      echo "$f: static tool has runtime dependencies" >>"$log"; elf_ok=0
    fi
    grep -q 'GNU_RELRO' <<<"$l" || { echo "$f: missing GNU_RELRO" >>"$log"; elf_ok=0; }
    if [ "$f" != "$dir/test-c-static-pie" ]; then
      grep -q 'BIND_NOW' <<<"$d" || { echo "$f: missing BIND_NOW" >>"$log"; elf_ok=0; }
    fi
    if grep -qE 'LOAD.*RWE' <<<"$l"; then echo "$f: W+X LOAD segment" >>"$log"; elf_ok=0; fi
    if grep -qE 'GNU_STACK.*E' <<<"$l"; then echo "$f: executable GNU_STACK" >>"$log"; elf_ok=0; fi
    if grep -qE '\(NEEDED\).*lib(m|pthread|dl|rt|atomic)\.so' <<<"$d"; then
      echo "$f: dummy NEEDED library" >>"$log"; elf_ok=0
    fi
  done
  if [ "$elf_ok" = 1 ]; then record pass "$suite" toolchain_elf
  else record fail "$suite" toolchain_elf "ELF identity/hardening verification failed (log: $log)"; fi

  # 6. Strip artifacts, pack bundle, build test image (zero OS changes), boot QEMU.
  mkdir -p "$dir/strip"
  local bin input
  for bin in test-cxx-dyn test-c-static-pie test-zero-cap libplugin.so libdirplugin.so toolchaincheck silica-idlc test-process pkgmake silica-sdk \
             ld-silica.so libc.so libunwind.so.1 libc++abi.so.1 libc++.so.1; do
    input=$dir/$bin
    if [ ! -f "$input" ]; then input=$sysroot/lib/$bin; fi
    if ! "$strip" --strip-debug -o "$dir/strip/$bin" "$input" >>"$log" 2>&1; then
      record fail "$suite" toolchain "failed to strip $bin (log: $log)"
      return 1
    fi
  done
  local sdk sdk_id
  mkdir -p "$dir/app"
  cat >"$dir/app/silica-app.toml" <<'EOF'
[app]
id = "silica-idlc"
name = "Silica IDL Compiler"
version = "0.0.0"
bin = "bin/silica-idlc"
memory_bits = 25
caps = []
EOF
  if ! sdk=$(host_tool silica-sdk "$log.sdk") ||
     ! sdk_id=$("$sdk" pack "$dir/app" "$dir/reference" --bin "$dir/strip/silica-idlc" --seed "$dir/test.seed" 2>>"$log") ||
     ! [[ "$sdk_id" =~ ^[0-9a-f]{64}$ ]] ||
     ! "$sdk" verify "$dir/reference" "$dir/package.keys" >>"$log" 2>&1; then
    record fail "$suite" toolchain_sdk "SDK reference bundle failed (log: $log)"
    return 1
  fi
  tc_pack_bundle "$dir/toolchain-bundle" \
    "test-cxx-dyn=$dir/strip/test-cxx-dyn" \
    "test-c-static-pie=$dir/strip/test-c-static-pie" \
    "test-zero-cap=$dir/strip/test-zero-cap" \
    "test-process=$dir/strip/test-process" \
    "pkgmake=$dir/strip/pkgmake" "package.keys=$dir/package.keys" \
    "silica-sdk=$dir/strip/silica-sdk" "silica-app.toml=$dir/app/silica-app.toml" \
    "package.manifest=$dir/package.manifest" "package.signature=$dir/package.signature" \
    "silica-idlc=$dir/strip/silica-idlc" "${idl_bundle[@]}" \
    "ld-silica.so=$dir/strip/ld-silica.so" \
    "libc.so=$dir/strip/libc.so" \
    "libunwind.so.1=$dir/strip/libunwind.so.1" \
    "libc++abi.so.1=$dir/strip/libc++abi.so.1" \
    "libc++.so.1=$dir/strip/libc++.so.1" \
    "libplugin.so=$dir/strip/libplugin.so" \
    "libdirplugin.so=$dir/strip/libdirplugin.so" || {
      record fail "$suite" toolchain "failed to pack toolchain-bundle"
      rm -rf "$dir"
      return 1
    }

  local img gptdisk disk serial text name svc_line
  svc_line="toolchaincheck program=toolchaincheck memory=27 needs=silica.fs.Directory:read+write+create+delete,silica.net.Tcp:loopback-listen+connect+udp+dns start=check:toolchain files=toolchain-bundle"
  img=$(SYSTEM_SERVICES_EXTRA="$svc_line" \
        SYSTEM_FILES="toolchaincheck=$dir/strip/toolchaincheck toolchain-bundle=$dir/toolchain-bundle" \
        build_system_image "$arch" "$log.img" "checks=toolchain toolchaincheck.dirs=work:0") || {
    record fail "$suite" toolchain "image build failed: $(first_error "$log.img") (log: $log.img)"
    rm -rf "$dir"
    return 1
  }
  gptdisk=$(host_tool gptdisk "$log.gpt") || {
    record fail "$suite" toolchain "gptdisk did not build: $(first_error "$log.gpt")"
    rm -rf "$dir"
    return 1
  }
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" toolchain "gptdisk failed"; rm -rf "$dir"; return 1; }
  serial=$(logfile "$suite" toolchain)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" \
    --smp 2 --mem 512 --net user --nic virtio --timeout "${SILICA_QEMU_TIMEOUT:-180}" \
    --until '^toolchaincheck: done$' >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in cxx_dyn c_static_pie zero_cap idlc process pkgmake sdk; do
    if [ "$name" = sdk ] && ! grep -Fxq "OK $sdk_id silica-idlc 0.0.0" <<<"$text"; then
      record fail "$suite" toolchain_sdk "verified application identity differs from bootstrap (serial: $serial)"
      continue
    fi
    if [ "$name" = pkgmake ] && {
        ! grep -q '^ERROR: pkgmake: /sign/seed:' <<<"$text" ||
        ! grep -Fxq 'ERROR: pkgmake: /src: contents or name differ from signed manifest' <<<"$text"
    }; then
      record fail "$suite" toolchain_pkgmake "missing signer denial or changed-tree rejection (serial: $serial)"
      continue
    fi
    if [ "$name" = idlc ] && {
        ! grep -Fxq "toolchaincheck: ${#sources[@]} IDL modules matched byte for byte" <<<"$text" ||
        ! grep -Eq '^ERROR: /silica/[^/]+\.rs: cannot write: permission denied' <<<"$text"
    }; then
      record fail "$suite" toolchain_idlc "missing exact comparison or read-only denial (serial: $serial)"
      continue
    fi
    if grep -Fqx "TEST toolchain.$name PASS" <<<"$text" && grep -Fxq 'toolchaincheck: done' <<<"$text" &&
       ! grep -Eq "^PANIC|^TEST toolchain\\.$name FAIL" <<<"$text"; then
      record pass "$suite" "toolchain_$name"
    else
      record fail "$suite" "toolchain_$name" "$(grep -m1 -aE "^(PANIC|toolchaincheck:.*(failed|faulted|timed out|missing)|TEST toolchain\\.$name FAIL)" <<<"$text" | cut -c1-200) (serial: $serial)"
    fi
  done
  rm -rf "$dir"
}

# run_wasi <arch> <suite>: WebAssembly programs on the WASI host
# (spec/SPEC.md section 7, M5): wasicheck starts system/wasi with each module
# and nothing but what it grants. wasi-files, in a sandbox of two
# directories on the data volume (one read-only), checks what it reaches
# through WASI 0.2's interfaces (files, directories, streams, time,
# randomness) and that nothing above or beside its directories can be
# named (`..`, absolute paths, the read-only one changed); then its
# writable directory is revoked while it runs, and every later use must
# fail as `access`. wasi-hog takes all the memory it may (32 pages) and
# then recurses without end: refused, then trapped. wasi-forge names a
# handle it was never given: trapped.
run_wasi() {
  local arch=$1 suite=$2 log img gptdisk dir disk serial text name want
  log=$(logfile "$suite" build.wasi)
  img=$(build_system_image "$arch" "$log" "checks=wasi") || { record fail "$suite" wasi "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" wasi "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/wasi; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" wasi "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" wasi)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-180}" --until '^wasicheck: done$' >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in files hog forge; do
    case $name in
      files) want='^wasi-files: work was taken away: access' ;;
      hog) want='^wasi: wasi-hog: trapped: ' ;;
      forge) want='^wasi: wasi-forge: trapped: .*a handle that names nothing' ;;
    esac
    if grep -qx "TEST wasi.$name PASS" <<<"$text" && grep -qE "$want" <<<"$text" && { [ $name != hog ] || grep -q '^wasi-hog: memory stops at 32 pages' <<<"$text"; }; then
      record pass "$suite" "wasi_$name"
    else
      record fail "$suite" "wasi_$name" "$(grep -m1 -aE "^(ERROR|PANIC|wasi-$name: FAILED|wasi: wasi-$name)" <<<"$text" | cut -c1-200) (serial: $serial)"
    fi
  done
  rm -rf "$dir"
}

# run_volumes <arch> <suite>: the volumes service (M5-03) on volumes other
# systems' tools made: a disk (host-tools' gptdisk) whose partitions hold a
# FAT32 volume (mkfs.fat, filled with mtools), an exFAT volume (mkfs.exfat),
# an ext4 volume (mke2fs -d), a FAT volume whose tables were overwritten, a
# megabyte of noise, and two small FAT volumes whose names tell the harness
# build of volfs to fault and to act as a reader taken over; and an NVMe
# disk that is an ISO 9660 image (xorriso). volcheck reads and writes them
# as a client and tries what an attacker would (system/volcheck); then the
# other systems' own tools read what Silica wrote: fsck.fat and fsck.exfat
# find nothing wrong, and mtools reads back the file byte for byte.
run_volumes() {
  local arch=$1 suite=$2 log img serial dir disk gptdisk text name t f at why="" PATH=$PATH:/usr/sbin:/sbin
  log=$(logfile "$suite" build.volumes)
  for t in mkfs.fat fsck.fat mcopy mtype mkfs.exfat fsck.exfat mke2fs xorriso perl; do
    command -v "$t" >/dev/null || { record fail "$suite" volumes "needs $t to make and check other systems' volumes (./tools/init.sh says what to install)"; return 1; }
  done
  img=$(build_system_image "$arch" "$log" "checks=volumes") || { record fail "$suite" volumes "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" volumes "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/volumes; rm -rf "$dir"; mkdir -p "$dir/tree/dir/inner" "$dir/small"
  printf 'what another system wrote\n' >"$dir/tree/hello.txt"
  printf 'long\n' >"$dir/tree/A long name for a file, with spaces.text"
  perl -e 'print pack("C*", map { (($_ * 31) ^ ($_ >> 8)) & 255 } 0 .. 299999)' >"$dir/tree/dir/inner/pattern.bin"
  perl -e 'print pack("C*", map { (($_ * 13) ^ ($_ >> 7)) & 255 } 0 .. 199999)' >"$dir/written.bin"
  cp "$dir/tree/hello.txt" "$dir/small/hello.txt"
  (
    set -e
    truncate -s 40M "$dir/fat.img"; mkfs.fat -F 32 -n OTHER "$dir/fat.img"; mcopy -s -i "$dir/fat.img" "$dir/tree"/* ::
    truncate -s 16M "$dir/exfat.img"; mkfs.exfat "$dir/exfat.img"
    truncate -s 16M "$dir/ext.img"; mke2fs -q -F -t ext4 -d "$dir/tree" "$dir/ext.img"
    xorriso -as mkisofs -quiet -R -J -o "$dir/disc.iso" "$dir/tree"
    for name in torn fault rogue; do
      truncate -s 8M "$dir/$name.img"; mkfs.fat "$dir/$name.img"; mcopy -s -i "$dir/$name.img" "$dir/tree"/* ::
    done
    echo fault >"$dir/small/harness.fault"; mcopy -i "$dir/fault.img" "$dir/small/harness.fault" ::
    mv "$dir/small/harness.fault" "$dir/small/harness.rogue"; mcopy -i "$dir/rogue.img" "$dir/small/harness.rogue" ::
    # The torn volume: both tables' first 8 KiB say cluster 3 over and
    # over, so every chain that enters them runs for ever.
    perl -e 'open my $f, "+<", $ARGV[0] or die; binmode $f; read $f, my $b, 512; my ($res, $fats, $size) = (unpack("v", substr($b, 14, 2)), unpack("C", substr($b, 16, 1)), unpack("v", substr($b, 22, 2)));
      for my $n (0 .. $fats - 1) { seek $f, ($res + $n * $size) * 512 + 4, 0; print $f pack("v", 3) x 4094; }' "$dir/torn.img"
    perl -e 'my $x = 88172645463325252; my $o = ""; for (1 .. 131072) { $x ^= ($x << 13) & 0xFFFFFFFFFFFFFFFF; $x ^= $x >> 7; $x ^= ($x << 17) & 0xFFFFFFFFFFFFFFFF; $o .= pack("Q<", $x); } print $o' >"$dir/noise.img"
  ) >>"$log" 2>&1 || { record fail "$suite" volumes "the other systems' tools did not make the volumes: $(tail -n 1 "$log" | cut -c1-140) (log: $log)"; return 1; }
  disk=$dir/disk.img
  "$gptdisk" "$disk" parts "fat=$dir/fat.img" "exfat=$dir/exfat.img" "ext=$dir/ext.img" "torn=$dir/torn.img" "noise=$dir/noise.img" "fault=$dir/fault.img" "rogue=$dir/rogue.img" \
    || { record fail "$suite" volumes "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" volumes)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --nvme "$dir/disc.iso" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-180}" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in fat_read fat_write exfat_read exfat_write ext_read no_room close_revokes iso_read scopes hostile_media fault_contained reader_confined; do
    if grep -qx "TEST volumes.$name PASS" <<<"$text"; then record pass "$suite" "volumes_$name"
    else record fail "$suite" "volumes_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial)"; fi
  done
  # What Silica wrote, read by the systems whose formats these are. The
  # partitions follow one another from sector 34, each as long as its file.
  at=$((34 * 512))
  for f in fat exfat; do
    tail -c +$((at + 1)) "$disk" | head -c "$(stat -c %s "$dir/$f.img")" >"$dir/$f.after"
    at=$((at + $(stat -c %s "$dir/$f.img")))
  done
  if ! fsck.fat -n "$dir/fat.after" >"$dir/fsck.fat.log" 2>&1; then why="fsck.fat finds the FAT volume damaged: $(grep -m1 -v '^fsck' "$dir/fsck.fat.log" | cut -c1-120)"
  elif ! mcopy -i "$dir/fat.after" "::silica/written by silica.bin" "$dir/read.bin" 2>>"$log" || ! cmp -s "$dir/read.bin" "$dir/written.bin"; then why="mtools does not read back what was written to the FAT volume"
  elif [ "$(mtype -i "$dir/fat.after" ::renamed.txt 2>/dev/null)" != "what another system wrote" ] || mtype -i "$dir/fat.after" ::hello.txt >/dev/null 2>&1; then why="mtools does not find the rename on the FAT volume"
  elif ! fsck.exfat -n "$dir/exfat.after" >"$dir/fsck.exfat.log" 2>&1; then why="fsck.exfat finds the exFAT volume damaged: $(tail -n 2 "$dir/fsck.exfat.log" | head -n 1 | cut -c1-120)"; fi
  if [ -z "$why" ]; then record pass "$suite" volumes_other_systems_read
  else record fail "$suite" volumes_other_systems_read "$why (in $dir)"; fi
  if grep -qx 'VOLCHECK OK' <<<"$text" && ! grep -q '^ERROR: vol' <<<"$text" && [ -z "$why" ]; then record pass "$suite" volumes; rm -rf "$dir"
  else record fail "$suite" volumes "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (serial: $serial)"; fi
}

# run_pkg <arch> <suite>: the package store (M5-03) with two bundles made
# and signed on the host (host-tools' pkgmake), on a data disk over two
# boots. The machine is given one signer's keys (pkg.keys in its boot
# archive); pkgcheck is given the bundles' manifests and signatures and a
# signature by a signer the machine does not know. The first boot takes
# the bundles in as a client and as an attacker would try to
# (system/pkgcheck), removes one and collects; the second finds the other
# whole.
run_pkg() {
  local arch=$1 suite=$2 log img again pkgmake gptdisk dir disk serial text name files
  log=$(logfile "$suite" build.pkg)
  pkgmake=$(host_tool pkgmake "$log") && gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" pkg "the host tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/pkg; rm -rf "$dir"; mkdir -p "$dir/one/bin" "$dir/one/share/doc" "$dir/two/bin"
  perl -e 'print pack("C*", map { (($_ * 31) ^ ($_ >> 8)) & 255 } 0 .. 149999)' >"$dir/one/bin/tool"
  : >"$dir/one/empty"; printf "a bundle's file\n" >"$dir/one/share/doc/readme.txt"
  printf 'shared\n' >"$dir/one/share/same-a"; printf 'shared\n' >"$dir/one/share/same-b"
  cp "$dir/one/bin/tool" "$dir/two/bin/tool"; printf 'second\n' >"$dir/two/notes"
  head -c 32 /dev/urandom >"$dir/seed"; head -c 32 /dev/urandom >"$dir/other.seed"
  { "$pkgmake" keys "$dir/seed" "$dir/pkg.keys" && "$pkgmake" bundle "$dir/seed" demo-1 "$dir/one" "$dir/pkg.m1" "$dir/pkg.s1" \
    && "$pkgmake" bundle "$dir/seed" demo-2 "$dir/two" "$dir/pkg.m2" "$dir/pkg.s2" && "$pkgmake" bundle "$dir/other.seed" demo-1 "$dir/one" "$dir/pkg.mx" "$dir/pkg.sx"; } >>"$log" 2>&1 \
    || { record fail "$suite" pkg "pkgmake failed: $(grep -m1 '^ERROR' "$log") (log: $log)"; return 1; }
  # Three whose manifests are nearly as long as one may be: 950 files, each of
  # a path of a thousand bytes.
  perl -e 'use File::Path "make_path"; my $n = "n" x 246;
    for my $b (3, 4, 5) { my $d = "$ARGV[0]/large$b/$n-00/$n-01/$n-02"; make_path($d); chdir $d or die;
      for my $f (0 .. 949) { open my $h, ">", sprintf("%s%04d", "n" x 240, $f) or die } }' "$dir" 2>>"$log"
  for name in 3 4 5; do
    "$pkgmake" bundle "$dir/seed" "large-$name" "$dir/large$name" "$dir/pkg.m$name" "$dir/pkg.s$name" >>"$log" 2>&1 \
      || { record fail "$suite" pkg "pkgmake failed on a large bundle: $(grep -m1 '^ERROR' "$log") (log: $log)"; return 1; }
    rm -rf "$dir/large$name"
  done
  files="pkg.keys=$dir/pkg.keys pkg.m3=$dir/pkg.m3 pkg.s3=$dir/pkg.s3 pkg.m4=$dir/pkg.m4 pkg.s4=$dir/pkg.s4 pkg.m5=$dir/pkg.m5 pkg.s5=$dir/pkg.s5 pkg.m1=$dir/pkg.m1 pkg.s1=$dir/pkg.s1 pkg.m2=$dir/pkg.m2 pkg.s2=$dir/pkg.s2 pkg.sx=$dir/pkg.sx"
  img=$(SYSTEM_FILES=$files build_system_image "$arch" "$log" "checks=pkg") && cp "$img" "$dir/first.img" && img=$dir/first.img \
    && again=$(SYSTEM_FILES=$files build_system_image "$arch" "$log" "checks=pkg pkgcheck.again=1") \
    || { record fail "$suite" pkg "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" pkg "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" pkg)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-180}" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in unsigned_refused import read immutable scopes shared_files stays_open remove_collect; do
    if grep -qx "TEST pkg.$name PASS" <<<"$text"; then record pass "$suite" "pkg_$name"
    else record fail "$suite" "pkg_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial)"; fi
  done
  grep -qx 'PKGCHECK OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text" || { record fail "$suite" pkg "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (serial: $serial)"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$again" --serial "$serial.second" --disk "$disk" --vars "$dir/vars.fd" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-120}" >"$serial.second.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial.second")
  if grep -qx "TEST pkg.kept_across_boots PASS" <<<"$text"; then record pass "$suite" pkg_kept_across_boots
  else record fail "$suite" pkg_kept_across_boots "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial.second)"; fi
  if grep -qx 'PKGCHECK OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" pkg; rm -rf "$dir"
  else record fail "$suite" pkg "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (serial: $serial.second)"; fi
}


# run_remote_install <arch> <suite>: software put on a machine from afar
# (silica-remote install over the remote service's sixth channel, the
# package store). Two bundles are made and signed on the host (pkgmake);
# the machine trusts one signer (pkg.keys) and has three owners: a
# deployer (every role, no `packages`), a packager (observe+packages) and
# one whose line is read-only. Each step's failure is said:
# - the deployer and the read-only owner take nothing in (their capability
#   to the store reads only);
# - a bundle signed by a signer the machine does not know is refused, as
#   is a file that is not what the signed manifest names;
# - the packager installs one; `packages` lists it; installed again,
#   nothing is sent; a rebuild of it (same name) replaces it, sending only
#   the changed file; it is still there after a reboot.
run_remote_install() {
  local arch=$1 suite=$2 log img rmt pkgmake gptdisk dir serial port qemu machine why="" out i
  log=$(logfile "$suite" build.remote_install)
  rmt=$(host_tool silica-remote "$log") && pkgmake=$(host_tool pkgmake "$log") && gptdisk=$(host_tool gptdisk "$log") \
    || { record fail "$suite" remote_install "the host's tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/remote_install; rm -rf "$dir"; mkdir -p "$dir/app/files/bin" "$dir/stranger" "$dir/forged"
  perl -e 'print pack("C*", map { (($_ * 37) ^ ($_ >> 7)) & 255 } 0 .. 2999999)' >"$dir/app/files/bin/tool"
  printf 'an app installed from afar\n' >"$dir/app/files/readme"
  head -c 32 /dev/urandom >"$dir/seed"; head -c 32 /dev/urandom >"$dir/other.seed"
  { "$pkgmake" keys "$dir/seed" "$dir/pkg.keys" \
    && "$pkgmake" bundle "$dir/seed" remote-demo "$dir/app/files" "$dir/app/manifest" "$dir/app/sig" \
    && mkdir -p "$dir/rebuilt" && cp -r "$dir/app/files" "$dir/rebuilt/files" && printf 'rebuilt\n' >"$dir/rebuilt/files/readme" \
    && "$pkgmake" bundle "$dir/seed" remote-demo "$dir/rebuilt/files" "$dir/rebuilt/manifest" "$dir/rebuilt/sig" \
    && "$pkgmake" bundle "$dir/other.seed" remote-demo "$dir/app/files" "$dir/stranger/manifest" "$dir/stranger/sig"; } >>"$log" 2>&1 \
    || { record fail "$suite" remote_install "pkgmake failed (log: $log)"; return 1; }
  cp -r "$dir/app/files" "$dir/stranger/files"
  # The signed manifest, with a file that is not what it names.
  cp "$dir/app/manifest" "$dir/app/sig" "$dir/forged/" && cp -r "$dir/app/files" "$dir/forged/files" \
    && printf 'X' | dd of="$dir/forged/files/bin/tool" bs=1 seek=4096 conv=notrunc status=none
  local packager deployer reader
  packager=$("$rmt" keygen "$dir/packager.key") && deployer=$("$rmt" keygen "$dir/deployer.key") && reader=$("$rmt" keygen "$dir/reader.key") \
    || { record fail "$suite" remote_install "silica-remote keygen failed"; return 1; }
  printf '%s packager observe+packages\n%s deployer deployer+power+system controls=*\n%s reader observe+packages policy=read-only\n' \
    "$packager" "$deployer" "$reader" >"$dir/owners"
  img=$(SYSTEM_FILES="remote.owners=$dir/owners pkg.keys=$dir/pkg.keys" build_system_image "$arch" "$log" "checks=") \
    || { record fail "$suite" remote_install "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  "$gptdisk" "$dir/data.img" data 64 >/dev/null || { record fail "$suite" remote_install "gptdisk failed"; return 1; }
  port=$(host_ports 1) || { record fail "$suite" remote_install "no free host port"; return 1; }
  boot() {
    serial=$1
    "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --disk "$dir/data.img" --vars "$dir/vars.fd" \
      --timeout "${SILICA_QEMU_TIMEOUT:-180}" --net "user:$port-22" --nic "${NIC:-virtio}" >"$serial.qemu" 2>&1 &
    qemu=$!
    machine=""
    for i in $(seq 900); do
      machine=$([ -f "$serial" ] && tr -d '\r' <"$serial" | sed -n 's/^remote: listening on port 22 .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1)
      [ -n "$machine" ] && return 0
      kill -0 $qemu 2>/dev/null || return 1
      sleep 0.1
    done
    return 1
  }
  R() { local who=$1; shift; "$rmt" -i "$dir/$who.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  step() { [ -n "$why" ] || why=$1; }
  local first
  first=$(logfile "$suite" remote_install)
  if ! boot "$first"; then
    kill $qemu 2>/dev/null; wait $qemu
    record fail "$suite" remote_install "the remote service never listened (serial: $serial)"; return 1
  fi
  out=$(R deployer install "$dir/app") && step "a deployer took a bundle in: $out"
  out=$(R reader install "$dir/app") && step "a read-only owner took a bundle in: $out"
  out=$(R packager install "$dir/stranger") && step "a bundle no key of the machine's signed was taken in: $out"
  grep -qi 'unsigned' <<<"$out" || step "the stranger's bundle was not refused as unsigned: $out"
  out=$(R packager install "$dir/forged") && step "a file unlike its signed manifest was taken in: $out"
  grep -qi 'wrong_\?file' <<<"$out" || step "the forged file was not refused as the wrong file: $out"
  out=$(R reader packages)
  grep -q 'remote-demo' <<<"$out" && step "a refused bundle is listed: $out"
  out=$(R packager install "$dir/app") || step "the packager could not install: $out"
  grep -q '^remote-demo is installed .*: 2 of 2 files sent' <<<"$out" || step "the install did not send both files: $out"
  out=$(R reader packages)
  grep -q '^remote-demo 2 files' <<<"$out" || step "the installed bundle is not listed: $out"
  out=$(R packager install "$dir/app")
  grep -q ': 0 of 2 files sent' <<<"$out" || step "installed again, files were sent: $out"
  # A rebuild of it replaces it: one bundle of the name, only the changed file sent.
  out=$(R packager install "$dir/rebuilt") || step "the rebuilt bundle was not installed: $out"
  grep -q ': 1 of 2 files sent' <<<"$out" || step "the rebuild sent more than its changed file: $out"
  grep -q 'it replaces is removed' <<<"$out" || step "the rebuild did not replace the bundle before: $out"
  out=$(R reader packages)
  [ "$(grep -c '^remote-demo ' <<<"$out")" = 1 ] || step "after the rebuild, not one remote-demo: $out"
  kill $qemu 2>/dev/null; wait $qemu 2>/dev/null
  if [ -z "$why" ]; then
    if boot "$first.second"; then
      out=$(R reader packages)
      grep -q '^remote-demo 2 files' <<<"$out" || step "the bundle was not there after a reboot: $out"
    else step "the second boot's remote service never listened (serial: $first.second)"; fi
    kill $qemu 2>/dev/null; wait $qemu 2>/dev/null
  fi
  if [ -z "$why" ] && ! grep -aqs '^ERROR' "$first" "$first.second"; then record pass "$suite" remote_install; rm -rf "$dir"
  else record fail "$suite" remote_install "${why:-$(grep -ahs -m1 '^ERROR' "$first" "$first.second" | cut -c1-140)} (serial: $first)"; fi
}

# The TPM (M5-01), on a machine that has one (swtpm):
# 1. tpmcheck, as a client and as an attacker (system/tpmcheck).
# 2. The quote it printed, checked here as a verifier far from the machine
#    would: the signature over the statement, by the key the driver named,
#    with OpenSSL (not a line of Silica's code).
# 3. The statement with one bit changed does not verify (the check checks).
run_tpm() {
  local arch=$1 suite=$2 log img serial dir text name key attest sig r s
  log=$(logfile "$suite" build.tpm)
  img=$(build_system_image "$arch" "$log" "checks=tpm") || { record fail "$suite" tpm "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/tpm; rm -rf "$dir"; mkdir -p "$dir"
  serial=$(logfile "$suite" tpm)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --tpm "$dir/state" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-120}" >"$serial.qemu" 2>&1
  text=$(tr -d '\r\0' <"$serial")
  for name in device measured random extend seal tamper policy quote restart scopes; do
    if grep -qx "TEST tpm.$name PASS" <<<"$text"; then record pass "$suite" "tpm_$name"
    else record fail "$suite" "tpm_$name" "no PASS line: $(grep -m1 -aE "^(ERROR|PANIC)" <<<"$text" | cut -c1-160) (serial: $serial)"; fi
  done
  key=$(sed -n 's/^tpmcheck: quote key \([0-9a-f]\{128\}\)$/\1/p' <<<"$text")
  attest=$(sed -n 's/^tpmcheck: quote attest \([0-9a-f]*\)$/\1/p' <<<"$text")
  sig=$(sed -n 's/^tpmcheck: quote sig \([0-9a-f]\{128\}\)$/\1/p' <<<"$text")
  if [ -z "$key" ] || [ -z "$attest" ] || [ -z "$sig" ]; then
    record fail "$suite" tpm_quote_verified "no quote was printed (serial: $serial)"
  else
    # DER by hand: the key as a SubjectPublicKeyInfo of an uncompressed
    # P-256 point, the signature as a SEQUENCE of two INTEGERs.
    der_int() { local h=$1; while [ "${h:0:2}" = 00 ] && [ ${#h} -gt 2 ]; do h=${h:2}; done
      [[ ${h:0:1} == [89a-f] ]] && h=00$h; printf '02%02x%s' $((${#h} / 2)) "$h"; }
    unhex() { local h=$1 i; for ((i = 0; i < ${#h}; i += 2)); do printf "\\x${h:i:2}"; done; }
    r=$(der_int "${sig:0:64}") s=$(der_int "${sig:64:64}")
    unhex "3059301306072a8648ce3d020106082a8648ce3d03010703420004$key" >"$dir/key.der"
    unhex "$(printf '30%02x' $(((${#r} + ${#s}) / 2)))$r$s" >"$dir/sig.der"
    unhex "$attest" >"$dir/attest.bin"
    unhex "$(printf '%02x' $((0x${attest:0:2} ^ 1)))${attest:2}" >"$dir/changed.bin"
    if ! openssl dgst -sha256 -verify "$dir/key.der" -keyform DER -signature "$dir/sig.der" "$dir/attest.bin" >"$dir/verify.out" 2>&1; then
      record fail "$suite" tpm_quote_verified "OpenSSL does not accept the quote's signature: $(head -n 1 "$dir/verify.out") (serial: $serial)"
    elif openssl dgst -sha256 -verify "$dir/key.der" -keyform DER -signature "$dir/sig.der" "$dir/changed.bin" >/dev/null 2>&1; then
      record fail "$suite" tpm_quote_verified "OpenSSL accepts the signature over a changed statement"
    else record pass "$suite" tpm_quote_verified; fi
  fi
  # Measured boot: each PCR the loader extends is the one extension, from
  # zeros, of the SHA-256 of what this image holds (computed here with
  # OpenSSL): its command line, the statement its signatures are over, and
  # the words the loader closes the door on the machine's secret with.
  local tool pcr got exp
  tool=$(build_image_tool "$log.tool") || { record fail "$suite" tpm_measured_what_booted "the image tool did not build (log: $log.tool)"; return 1; }
  "$tool" --read "$img" SILICA/CMDLINE.TXT "$dir/pcr8.bin" && "$tool" --read "$img" SILICA/BOOT.SIG "$dir/sig.bin" \
    && head -c 144 "$dir/sig.bin" >"$dir/pcr9.bin" && printf '%s' "silica: the machine's secret is released" >"$dir/pcr11.bin" \
    || { record fail "$suite" tpm_measured_what_booted "the image's files cannot be read back"; return 1; }
  exp=""
  for pcr in 8 9 11; do
    got=$(sed -n "s/^tpmcheck: pcr $pcr \([0-9a-f]\{64\}\)$/\1/p" <<<"$text")
    exp=$({ head -c 32 /dev/zero; openssl dgst -sha256 -binary "$dir/pcr$pcr.bin"; } | openssl dgst -sha256 -r | cut -d' ' -f1)
    [ -n "$got" ] && [ "$got" = "$exp" ] || { record fail "$suite" tpm_measured_what_booted "PCR $pcr is ${got:-not printed}; what this image holds extends it to $exp (serial: $serial)"; exp=""; break; }
  done
  [ -z "$exp" ] || record pass "$suite" tpm_measured_what_booted
  if grep -qx 'TPMCHECK OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" tpm
  else record fail "$suite" tpm "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (serial: $serial)"; fi
}

# The machine's secret on a machine with a TPM (M5-04): sealed by the
# loader to this loader on this firmware, so the firmware's variables and
# the disk are worth nothing without the machine. What the filesystem
# says of the volume sealed under the secret is the witness: a machine
# with its secret mounts it, one without refuses it and leaves it alone.
#   1. first boot: the secret is made and sealed; a new volume.
#   2. the same machine again: the volume mounts.
#   3. its variables and its disk in a machine with another TPM (carried
#      off, or the TPM replaced): refused.
#   4. back in the first machine: its secret is its secret again.
#   5. its variables and its disk in a machine without a TPM (before: the
#      secret was the firmware's to give to any loader that asked): refused.
#   6. the first machine once more: mounts.
#   7. in the other machine, with the volume's recovery key (made at the
#      first boot, twice: the first is worth nothing): no volume, wrong
#      keys refused, then the volume opens and the file left is there.
#   8. that machine again: the volume is its own now, and mounts.
#   9. the first machine: no longer (its slot was replaced), and the
#      volume is left alone.
run_boot_secret() {
  local arch=$1 suite=$2 label=boot_secret log img first last gptdisk dir disk serial step n=0 tpm image says fsd text sum key old
  log=$(logfile "$suite" build.$label)
  img=$(build_system_image "$arch" "$log" "checks=") && cp "$img" "${img%.img}-plain.img" && img=${img%.img}-plain.img \
    || { record fail "$suite" $label "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  first=$(build_system_image "$arch" "$log" "checks=fs fscheck.recovery=make") && cp "$first" "${first%.img}-first.img" && first=${first%.img}-first.img \
    || { record fail "$suite" $label "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" $label "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/$label; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" $label "gptdisk failed"; return 1; }
  local made="loader: made this machine's secret; its TPM opens it for this loader on this firmware alone"
  local other="WARNING: loader: this machine's TPM does not open its secret"
  local again="loader: this machine is as it was when its earlier secret was sealed"
  local mounted="fsd: volume mounted" refused="fsd: no volume: the volume on the data partition is sealed to another key; it is left as it is"
  local keyed="TEST fs.recovery_key PASS" recovered="TEST fs.recovered PASS"
  for step in "tpm-a|first|$made|$keyed" "tpm-a|plain||$mounted" "tpm-b|plain|$other|$refused" "tpm-a|plain|$again|$mounted" "none|plain||$refused" \
      "tpm-a|plain||$mounted" "tpm-b|last|$again|$recovered" "tpm-b|plain||$mounted" "tpm-a|plain|$again|$refused"; do
    IFS='|' read -r tpm image says fsd <<<"$step"; n=$((n + 1))
    serial=$(logfile "$suite" "$label.$n")
    sum=$(cksum <"$disk")
    if [ "$image" = last ]; then
      last=$(build_system_image "$arch" "$log" "checks=fs fscheck.recover=$key fscheck.old=$old") \
        || { record fail "$suite" $label "image build failed: $(first_error "$log") (log: $log)"; return 1; }
      image=$last
    elif [ "$image" = first ]; then image=$first; else image=$img; fi
    local -a machine=(); [ "$tpm" = none ] || machine=(--tpm "$dir/$tpm")
    local until='^fsd: (no volume|volume mounted)'
    # A boot with fscheck in it ends at fscheck's word, not the service's.
    if [ "$fsd" = "$keyed" ] || [ "$fsd" = "$recovered" ]; then until='^(TEST fs\.recover(y_key|ed) PASS|ERROR: fscheck|TEST .* FAIL)'; fi
    "$TOOLS/qemu.sh" --arch "$arch" --image "$image" --serial "$serial" --disk "$disk" --vars "$dir/vars.fd" "${machine[@]+"${machine[@]}"}" --smp 2 \
      --timeout "${SILICA_QEMU_TIMEOUT:-60}" --until "$until" >"$serial.qemu" 2>&1
    text=$(tr -d '\r\0' <"$serial")
    if [ -n "$says" ] && ! grep -qF -- "$says" <<<"$text"; then
      record fail "$suite" $label "step $n ($tpm): the loader did not say: $says (serial: $serial)"; return 1
    fi
    if [ -z "$says" ] && [ "$tpm" != none ] && grep -qF -e "$made" -e "$other" <<<"$text"; then
      record fail "$suite" $label "step $n ($tpm): the machine's own TPM did not open its secret (serial: $serial)"; return 1
    fi
    if ! grep -qF -- "$fsd" <<<"$text"; then
      record fail "$suite" $label "step $n ($tpm): not said: $fsd; said: $(grep -m1 -E '^(ERROR|fsd: no volume)' <<<"$text" | cut -c1-160) (serial: $serial)"; return 1
    fi
    if [ "$fsd" = "$refused" ] && [ "$sum" != "$(cksum <"$disk")" ]; then
      record fail "$suite" $label "step $n ($tpm): the volume was refused and written to all the same"; return 1
    fi
    if [ "$fsd" = "$keyed" ]; then
      key=$(sed -n 's/^fscheck: recovery key \([0-9a-f]\{64\}\)$/\1/p' <<<"$text") old=$(sed -n 's/^fscheck: old recovery key \([0-9a-f]\{64\}\)$/\1/p' <<<"$text")
      [ -n "$key" ] && [ -n "$old" ] || { record fail "$suite" $label "step $n: no recovery key was printed (serial: $serial)"; return 1; }
      # Neither key is on the disk, nor in the firmware's variables.
      if LC_ALL=C grep -qaP "$(sed 's/../\\x&/g' <<<"$key")" "$disk" "$dir/vars.fd"; then record fail "$suite" $label "the recovery key is on the disk in the clear"; return 1; fi
    fi
  done
  rm -f "$disk"
  record pass "$suite" $label
}

# The system image has a 16 KiB GPT entry array. MDTS=1 on this NVMe
# controller permits 8 KiB per transfer. Give it a fixed PCI slot so
# finding the same partition on the virtio boot disk cannot pass the test.
run_partitions_small_transfer() {
  local arch=$1 suite=$2 name=partitions_small_transfer log img serial
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$name" "image build failed: $(first_error "$log")"; return 1; }
  serial=$(logfile "$suite" "$name")
  if "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
      --nvme "$img" --nvme-props mdts=1,addr=0x4 --until '^partitions: disk 0x20:' >"$serial.qemu" 2>&1 \
      && serial_has "$serial" '^nvme: .* blocks of 512 bytes, .*max 16 blocks per request$' \
      && serial_has "$serial" '^partitions: disk 0x20: 1 partitions$'; then
    record pass "$suite" "$name"
  else
    record fail "$suite" "$name" "the partition on the transfer-limited NVMe namespace was not found (serial: $serial)"
  fi
}

# run_faults <arch> <suite>: a device that misbehaves (spec/SPEC.md section 7
# M3, fault injection). One boot per fault and block driver, the driver
# committing the fault at its 50th request (devmgr.inject=<driver>:<fault>@50,
# silica_driver::inject): for virtio-blk in the middle of blkcheck's 128
# reads in flight. Every check of blkcheck's on that disk must still pass
# (its requests are sent again to the driver started in place of one that
# gave up), the system must come up, and nothing but the driver may say
# ERROR. A completion of a request never offered, a request the device
# never sees and a device that resets itself end the driver (the device
# manager starts another); an interrupt with nothing done and a completion
# without an interrupt do not. NVMe runs on each of nvme_machine's
# configurations (nvme_<config>, the driver's name "nvme"), and must say it
# found the controller as configured.
run_faults() {
  local arch=$1 suite=$2 log img serial rc text token driver config fault restarts other want name say missing
  local -a faults=(garbage stuck spurious missed reset)
  # `broken` (the device asks to be reset) is virtio's alone.
  local -a fl
  if [ -n "${4:-}" ]; then faults=("$4"); fi
  local -a machine says
  # One driver's five boots when named (the drivers' run at once); the
  # network driver's are below.
  local -a block=() network=()
  for token in ${3:-virtio-blk nvme virtio-net e1000e}; do
    case "$token" in virtio-net | e1000e) network+=("$token") ;; *) block+=("$token") ;; esac
  done
  for token in "${block[@]+"${block[@]}"}"; do
    driver=${token%%_*} config=${token#*_}; [ "$config" != "$token" ] || config=""
    machine=() says=()
    if [ $driver = nvme ]; then
      nvme_machine "$config" "$(build_system_image "$arch" "$(logfile "$suite" build.faults_disk)")"
      machine=("${NVME_MACHINE[@]}") says=("${NVME_SAYS[@]}")
    fi
    fl=("${faults[@]}"); if [ -z "${4:-}" ] && [[ $driver == virtio-* ]]; then fl+=(broken generation); [ "$driver" = virtio-blk ] && fl+=(tiny short); fi
    local -a machine_says=("${says[@]+"${says[@]}"}")
    for fault in "${fl[@]}"; do
      # What the machine says every time, and what this fault adds (not
      # what the faults before it added).
      says=("${machine_says[@]+"${machine_says[@]}"}")
      name=fault_${token//-/_}_$fault
      log=$(logfile "$suite" "build.$name")
      local at=50; case $fault in tiny|generation) at=1 ;; esac   # a queue is offered and the configuration read once, at bring-up
      img=$(build_system_image "$arch" "$log" "checks=block devmgr.inject=$driver:$fault@$at") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; continue; }
      serial=$(logfile "$suite" "$name")
      "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" "${machine[@]}" >"$serial.qemu" 2>&1
      rc=$?
      text=$(tr -d '\r\0' <"$serial")
      restarts=$(grep -c "^devmgr: $driver for .* started again" <<<"$text")
      other=$(grep '^ERROR' <<<"$text" | grep -v "^ERROR: $driver: " | head -1 | cut -c1-140)
      case $fault in garbage|stuck|reset|broken|tiny|generation|short) want=1 ;; *) want=0 ;; esac
      # A configuration that never settles is refused at bring-up, and a
      # read the device did not write is not believed: each says why.
      [ $fault = generation ] && says=("${says[@]+"${says[@]}"}" "^ERROR: $driver: Protocol\(\"the configuration changes on every read\"\)")
      [ $fault = short ] && says=("${says[@]+"${says[@]}"}" "^ERROR: $driver: Protocol\(\"the device completed a read without writing its data\"\)")
      # A queue too small for one request is refused at once, saying why.
      [ $fault = tiny ] && says=("${says[@]+"${says[@]}"}" "^ERROR: $driver: Protocol\(\"a queue too small for one request\"\)")
      # A device that asks to be reset is seen asking, not timed out on.
      [ $fault = broken ] && says=("${says[@]+"${says[@]}"}" "^ERROR: $driver: .*the device asks to be reset")
      missing=""; for say in "${says[@]+"${says[@]}"}"; do [ -n "$missing" ] || grep -qE "$say" <<<"$text" || missing=$say; done
      if [ $rc != 0 ] || ! grep -qx 'BOOT OK' <<<"$text"; then record fail "$suite" "$name" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
      elif ! grep -Fxq "inject: ${fault^} committed" <<<"$text"; then record fail "$suite" "$name" "the driver never committed $fault (serial: $serial)"
      elif [ -n "$other" ]; then record fail "$suite" "$name" "outside the driver: $other (serial: $serial)"
      elif [ -n "$missing" ]; then record fail "$suite" "$name" "the driver never said: $missing (serial: $serial)"
      elif [ "$(grep -c "^TEST $driver\.[a-z_]* PASS" <<<"$text")" != 5 ]; then record fail "$suite" "$name" "blkcheck did not pass every check on the disk (serial: $serial)"
      elif [ "$restarts" != $want ]; then record fail "$suite" "$name" "the driver was started again $restarts times, not $want (serial: $serial)"
      else record pass "$suite" "$name"; fi
    done
  done
  # The network drivers (virtio-net, e1000e on an Intel 82574), under
  # netfault (eight pings in flight to the user-mode gateway, nothing
  # restarted on purpose): every ping after the driver's recovery must be
  # answered, the driver restarted at most once, and nothing but the driver
  # may say ERROR. Which request the fault lands on (a frame sent, or a
  # buffer offered for one to arrive in) decides whether the driver ends or
  # absorbs it.
  local nic
  for driver in "${network[@]+"${network[@]}"}"; do
    nic=virtio; [ "$driver" = e1000e ] && nic=e1000e
    fl=("${faults[@]}"); if [ -z "${4:-}" ] && [[ $driver == virtio-* ]]; then fl+=(broken generation); [ "$driver" = virtio-blk ] && fl+=(tiny short); fi
    for fault in "${fl[@]}"; do
      name=fault_${driver//-/_}_$fault
      log=$(logfile "$suite" "build.$name")
      local nat=50; [ $fault = generation ] && nat=1
      img=$(build_system_image "$arch" "$log" "checks=netfault off=netd devmgr.inject=$driver:$fault@$nat") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; continue; }
      serial=$(logfile "$suite" "$name")
      "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --nic "$nic" >"$serial.qemu" 2>&1
      rc=$?
      text=$(tr -d '\r\0' <"$serial")
      restarts=$(grep -c "^devmgr: $driver for .* started again" <<<"$text")
      other=$(grep '^ERROR' <<<"$text" | grep -v "^ERROR: $driver: " | head -1 | cut -c1-140)
      if [ $rc != 0 ] || ! grep -qx 'NETFAULT OK' <<<"$text"; then record fail "$suite" "$name" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
      elif ! grep -Fxq "inject: ${fault^} committed" <<<"$text"; then record fail "$suite" "$name" "the driver never committed $fault (serial: $serial)"
      elif [ -n "$other" ]; then record fail "$suite" "$name" "outside the driver: $other (serial: $serial)"
      elif [ $fault = broken ] && ! grep -qE "^ERROR: $driver: .*the device asks to be reset" <<<"$text"; then record fail "$suite" "$name" "the driver never saw the device ask to be reset (serial: $serial)"
      elif [ "$restarts" -gt 1 ]; then record fail "$suite" "$name" "the driver was started again $restarts times (serial: $serial)"
      elif [ $fault = generation ] && ! grep -qE "^ERROR: $driver: Protocol\(\"the configuration changes on every read\"\)" <<<"$text"; then record fail "$suite" "$name" "the driver never refused a configuration that never settles (serial: $serial)"
      else record pass "$suite" "$name"; fi
    done
  done
}

# run_recovery <arch> <suite> [nvme]: a driver killed under load
# (spec/SPEC.md section 7, M3). blkload writes every block of a scratch disk (a
# virtio disk, or with nvme namespace 1 of an NVMe controller) while the device manager
# restarts the disk's driver every 200 ms; it fails if a recovery took over
# 250 ms or a request was lost or failed. Then the host reads the scratch
# image: every block b must hold the words 4 << 40 | b << 16 | i (its last
# round's), so a write the guest was told had completed and was flushed,
# and was then lost or overtaken by an older one, fails it. The disk is in
# the host's memory while the guest runs: two of the ten kills land on a
# flush, whose answer the recovery waits for, and with the disk on the
# host's storage that timed the host's fdatasync (262 ms on a hosted runner
# on 2026-12-22, 4 ms on a quiet one), not Silica.
run_recovery() {
  local arch=$1 suite=$2 test=recovery${3:+_$3} log img serial rc scratch ram bad driver
  local -a disk
  log=$(logfile "$suite" "build.$test")
  img=$(build_system_image "$arch" "$log" "checks=load") || { record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$test")
  scratch=$(dirname "$serial")/$test.scratch.img
  rm -f "$scratch"
  ram=$(mktemp -p /dev/shm silica-recovery.XXXXXX) && truncate -s 16M "$ram" || { record fail "$suite" "$test" "cannot create a disk in /dev/shm"; return 1; }
  disk=(--disk "$ram"); [ "${3:-}" != nvme ] || disk=(--nvme-disk "$ram")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-120}" "${disk[@]}" >"$serial.qemu" 2>&1
  rc=$?
  mv "$ram" "$scratch" || { rm -f "$ram"; record fail "$suite" "$test" "cannot keep the disk as $scratch"; return 1; }
  if [ $rc != 0 ] || ! serial_has "$serial" -x 'BLKLOAD OK'; then
    record fail "$suite" "$test" "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"; return 1
  fi
  # The driver killed is the scratch disk's.
  driver=virtio-blk; [ "${3:-}" != nvme ] || driver=nvme
  if ! serial_has "$serial" "^devmgr: restarting $driver for "; then
    record fail "$suite" "$test" "blkload did not restart $driver (serial: $serial)"; return 1
  fi
  record pass "$suite" "$test"
  # Every block on the host's disk image, as written.
  bad=$(od -An -v -tx8 -w8 -N $((16384 * 512)) "$scratch" | awk '{ w = strtonum("0x" $1); b = int((NR - 1) / 64); i = (NR - 1) % 64; if (w != 4 * 2^40 + b * 65536 + i) { n++; if (n == 1) first = b } } END { if (n) printf "%d words wrong, the first in block %d", n, first }')
  if [ -z "$bad" ]; then record pass "$suite" "${test}_no_write_lost"
  else record fail "$suite" "${test}_no_write_lost" "the scratch disk read by the host: $bad ($scratch)"; fi
}
run_recovery_nvme() { run_recovery "$1" "$2" nvme; }

# run_svcload <arch> <suite>: services killed under their clients' load
# (spec/SPEC.md section 7, M3). svcload restarts partitions, logd, console and
# shell ten times each, 200 ms apart, while it and the shell use them, and
# fails if a recovery took over 250 ms, a read of a partition failed, a
# service failed, or the service manager has less memory to give out after
# than before. Besides its SVCLOAD OK: every numbered line it wrote while
# the log service restarted reached the console, in order and none missing,
# and the shell's banner is there once per start of it (the first and ten).
run_svcload() {
  local arch=$1 suite=$2 log img serial rc text n want
  log=$(logfile "$suite" build.svcload)
  img=$(build_system_image "$arch" "$log" "checks=services") || { record fail "$suite" svcload "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" svcload)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if [ $rc = 0 ] && grep -qx 'SVCLOAD OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" svcload
  else record fail "$suite" svcload "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
  want=$(sed -n 's/^svcload: \([0-9]*\) numbered lines written$/\1/p' <<<"$text")
  n=$(grep -cE '^svcload: line [0-9]+$' <<<"$text")
  if [ -n "$want" ] && [ "$n" = "$want" ] && grep -oE '^svcload: line [0-9]+$' <<<"$text" | awk '{ if ($3 != NR - 1) exit 1 }'; then
    record pass "$suite" svcload_no_line_lost
  else record fail "$suite" svcload_no_line_lost "${n} numbered lines reached the console, ${want:-an unknown number} were written (serial: $serial)"; fi
  # (After a prompt, on its line: the console's text reaches the serial line
  # through the log, which ends another writer's unfinished line first.)
  n=$(grep -c 'Silica\. Type help for the commands\.$' <<<"$text")
  if [ "$n" = 11 ]; then record pass "$suite" svcload_shell_restarts
  else record fail "$suite" svcload_shell_restarts "the shell's banner is there $n times, not 11 (serial: $serial)"; fi
}

# run_entropy <arch> <suite>: the entropy service (D14) on a machine with a
# virtio entropy device behind the IOMMU (virtio-rng, its driver): the
# service mixed the device in, and entropycheck's checks pass (answers not
# lopsided, never repeated, not across a restart of the service either).
run_entropy() {
  local arch=$1 suite=$2 log img serial rc text name
  log=$(logfile "$suite" build.entropy)
  img=$(build_system_image "$arch" "$log" "checks=entropy") || { record fail "$suite" entropy "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" entropy)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --device virtio-rng-pci,disable-legacy=on,iommu_platform=on >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for name in seeded_from_the_device answers_are_not_lopsided_and_never_repeat a_large_request_gets_the_most_there_is a_restarted_service_repeats_nothing control_reaches_only_the_services_declared the_machine_is_never_updated; do
    if grep -qx "TEST entropy.$name PASS" <<<"$text"; then record pass "$suite" "entropy_$name"
    else record fail "$suite" "entropy_$name" "$(grep -m1 -a '^ERROR' <<<"$text" | cut -c1-140) (no PASS line; serial: $serial)"; fi
  done
  if [ $rc = 0 ] && grep -qx 'ENTROPY OK' <<<"$text" && grep -q '^virtio-rng: an entropy source, DMA confined by the IOMMU$' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then
    record pass "$suite" entropy
  else record fail "$suite" entropy "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_console_port <arch> <suite>: the shell through a virtual machine's
# console port (virtio-console, port 0, behind the IOMMU). The host types
# into the port once the console says it uses it (`echo through the port`,
# then twenty more lines in one burst while the shell is busy, then
# `shutdown`); what the port sends back must hold the shell's prompt and
# the echo, line ends as a terminal wants them; of the burst at most 16
# lines wait for the shell (the rest are dropped, and said: before, every
# line typed ahead was kept, without bound, and later run); and the machine
# must turn itself off when told to there.
run_console_port() {
  local arch=$1 suite=$2 log img serial rc port out
  log=$(logfile "$suite" build.console_port)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" console_port "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" console_port)
  port=${serial%.log}.port
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --console-port "$port" \
    --port-type '^console: .* and the console port=\recho through the port\recho ta' \
    --port-type '^through the port$=01\recho ta02\recho ta03\recho ta04\recho ta05\recho ta06\recho ta07\recho ta08\recho ta09\recho ta10\recho ta11\recho ta12\recho ta13\recho ta14\recho ta15\recho ta16\recho ta17\recho ta18\recho ta19\recho ta20\r' --port-type '^ta16$=shutdown\r' >"$serial.qemu" 2>&1
  rc=$?
  out=$(tr -d '\0' <"$port")
  if [ $rc != 0 ]; then record fail "$suite" console_port "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"
  elif ! grep -q '^virtio-console: port 0, DMA confined by the IOMMU' <(tr -d '\r' <"$serial"); then record fail "$suite" console_port "the driver did not say it runs confined (serial: $serial)"
  elif [[ "$out" != *$'silica> \r\nsilica> echo through the port\r\nthrough the port\r\nsilica> echo ta01\r\n'* ]]; then record fail "$suite" console_port "the empty line or queued command did not follow its prompt (port output: $port)"
  elif [[ "$out" != *$'\r\nta16\r\n'* || "$out" == *$'\r\nta18\r\n'* || "$out" != *"a line typed ahead was dropped"* ]]; then record fail "$suite" console_port "of twenty lines typed ahead, more than 16 waited for the shell, or none was said dropped (port output: $port)"
  elif ! grep -q '^init: shutting down' <(tr -d '\r' <"$serial"); then record fail "$suite" console_port "shutdown typed at the port did not shut down (serial: $serial)"
  else record pass "$suite" console_port; fi
}

# run_http <arch> <suite> [<name> <requests>]: TCP for programs. The
# system runs httpd as a check (`checks=http`) on QEMU's user-mode network
# with a host port forwarded to the guest's port 80; once it listens, the
# host sends <requests> (default 640: ten on each connection) requests of
# 1 KiB to 1 MiB over 64 kept-alive connections at once (host-tools' httpload),
# checking every body byte, then asks it to end. Every answer must be
# right, and httpd must end in order (`init: httpd passed`).
# run_http_load: the same with M4's exit test's 10,000 requests (2.3 GB:
# seconds under KVM, minutes emulated, so not in the fast tier).
run_http_load() { run_http "$1" "$2" http_load 10000; }
# The same two over an Intel 82574 (M4).
run_http_e1000e() { NIC=e1000e run_http "$1" "$2" http_e1000e; }
run_http_load_e1000e() { NIC=e1000e run_http "$1" "$2" http_load_e1000e 10000; }
# run_http_restart: M4's "killing the network stack under load". First,
# once httpd has answered 1,000 of 6,000 requests, the host types
# `restart-driver` for the interface at the shell: the stack hears from
# the device manager when the next driver is there (its watch; it does not
# look by the clock) and its connections carry on. Then, once httpd
# has answered 2,000, the host types `restart netd` at the
# shell (a keyboard, the console's); the connections then open are reset,
# the program's listener is set up again on the new stack (its events), and
# the load goes on. Judged: no answer ever wrong, every failure a
# connection's, at most 1 s without an answer, httpd ends in order. The
# second is a time, so it runs alone (QUIET_SYSTEM). (Its gaps of 1.1 to
# 5.9 s in one run of three to seven were netd's: a reset without ACK of a
# connection whose peer still waited in SYN-SENT, which the peer rightly
# dropped, 2026-11-24.)
run_http_restart() { run_http "$1" "$2" http_restart 6000 restart; }
run_http() {
  local arch=$1 suite=$2 name=${3:-http} requests=${4:-640} mode=${5:-} log img serial rc port qemu load i httpload
  local -a extra=()
  # The plain run starts tcphog first: one program trying to take the
  # stack's connections from every other one, and to name memory past
  # its own (it must be refused, and httpd then serves as ever).
  local checks=http
  [ "$name" = http ] && mode=pipeline && checks=tcphog,http
  [ "$mode" = restart ] && extra=(--device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^httpd: 1000 answers$=restart-driver 00:02.0\n' --type '^httpd: 2000 answers$=restart netd\n')
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=$checks httpd.quit=allowed") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  httpload=$(host_tool httpload "$log") || { record fail "$suite" "$name" "httpload did not build: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  # Match the longest answer interval to the driver and stack restarts.
  [ "$mode" != restart ] || extra+=(--stamp "$serial.stamps")
  # A host port of this run's own (runs in parallel must not share one).
  port=$(host_ports 1) || { record fail "$suite" "$name" "no free host port below the ephemeral range"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-180}" \
    --net "user:$port-80" --nic "${NIC:-virtio}" ${SILICA_HTTP_CAPTURE:+--capture "$SILICA_HTTP_CAPTURE"} "${extra[@]+"${extra[@]}"}" >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^httpd: listening on port 80' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  if ! serial_has "$serial" '^httpd: listening on port 80'; then
    kill $qemu 2>/dev/null; wait $qemu
    record fail "$suite" "$name" "httpd never listened: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (serial: $serial)"
    return 1
  fi
  load=$("$httpload" "$port" "$requests" 64 $mode 2>&1); local lrc=$?
  printf '%s\n' "$load" >"${serial%.log}.load"
  wait $qemu; rc=$?
  if [ $lrc != 0 ]; then record fail "$suite" "$name" "$(head -2 <<<"$load" | tr '\n' ' ' | cut -c1-200) (serial: $serial)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: httpd passed'; then
    record fail "$suite" "$name" "httpd did not end in order: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC|httpd)' | cut -c1-140) (exit status $rc; serial: $serial)"
  elif [ "$mode" = restart ] && ! serial_has "$serial" '^devmgr: restarting virtio-net for 00:02\.0, as asked'; then
    record fail "$suite" "$name" "the interface's driver was never restarted (serial: $serial)"
  elif [ "$mode" = restart ] && ! serial_has "$serial" '^init: netd restarted, as asked'; then
    record fail "$suite" "$name" "netd was never restarted (serial: $serial)"
  elif serial_has "$serial" '^ERROR'; then record fail "$suite" "$name" "$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140)"
  else record pass "$suite" "$name"; fi
}

# run_http_quit <arch> <suite>: `GET /quit` from any peer on a machine
# whose command line does not allow it (no `httpd.quit=allowed`): httpd
# answers 404, serves the same connection after it, and says once that it
# refused; then a key typed at the shell turns the machine off, httpd still
# running. (Before, any peer's `GET /quit` ended the service.)
run_http_quit() {
  local arch=$1 suite=$2 log img serial rc port qemu load i httpload
  log=$(logfile "$suite" build.http_quit)
  img=$(build_system_image "$arch" "$log" "checks=http") || { record fail "$suite" http_quit "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  httpload=$(host_tool httpload "$log") || { record fail "$suite" http_quit "httpload did not build: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" http_quit)
  port=$(host_ports 1) || { record fail "$suite" http_quit "no free host port below the ephemeral range"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --net "user:$port-80" --nic "${NIC:-virtio}" --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^httpd: GET /quit refused=shutdown\n' >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^httpd: listening on port 80' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  if ! serial_has "$serial" '^httpd: listening on port 80'; then
    kill $qemu 2>/dev/null; wait $qemu
    record fail "$suite" http_quit "httpd never listened: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (serial: $serial)"
    return 1
  fi
  load=$("$httpload" "$port" 0 0 quit-refused 2>&1); local lrc=$?
  wait $qemu; rc=$?
  if [ $lrc != 0 ]; then record fail "$suite" http_quit "$(head -2 <<<"$load" | tr '\n' ' ' | cut -c1-200) (serial: $serial)"
  elif serial_has "$serial" '^init: httpd (ended|passed)'; then record fail "$suite" http_quit "httpd ended on a peer's GET /quit (serial: $serial)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: shutting down'; then
    record fail "$suite" http_quit "the machine was not turned off from the shell after the refusal (exit status $rc; serial: $serial)"
  elif serial_has "$serial" '^ERROR'; then record fail "$suite" http_quit "$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140)"
  else record pass "$suite" http_quit; fi
}


# init and remote have separate log streams. Check the completed transcript,
# without assuming either reached the console first. Within remote's own
# stream the watcher follows the permitted request and precedes the owner's
# second (frozen) request. None of the refused requests may restart logd.
remote_restart_evidence() {
  awk '
    { sub(/\r$/, "") }
    $0 == "remote: watcher asks the service manager to restart logd" { watcher++ }
    $0 == "remote: test-owner asks the service manager to restart logd" && !watcher { owner++ }
    $0 == "init: logd restarted, as asked" { restarted++ }
    $0 == "AUDIT: init restart service=logd" { audit++ }
    END { exit !(watcher == 1 && owner == 1 && restarted == 1 && audit == 1) }'
}

# run_remote <arch> <suite>: remote management (M4: "accepts a remote
# management session that can inspect, restart and update any service").
# The image is provisioned as an installer would, with one owner
# (remote.owners; the machine's key is made on the machine, which says
# it, and the owner's client checks it); the system stays up and the host's
# silica-remote, holding the owner's key, does everything over QEMU's
# user-mode network: lists the services, describes one, reads a log,
# restarts the log service; starts httpd, updates it while it serves to a
# program that differs in its bytes (served, checked by its hash), then to
# bytes that are no program (refused) and to one that faults at its first
# instruction (on trial: the program before it is put back by itself), and
# reverts it to the boot archive's; a stranger's key and a wrong machine key
# get nothing. Then it shuts the machine down. Each step's failure is said.
run_remote() {
  local arch=$1 suite=$2 log img serial rc port web qemu dir rmt cli owner machine stranger httpd out why="" i probe watcher scoped upd bot gated prober n0 free0 free1 crc
  log=$(logfile "$suite" build.remote)
  rmt=$(host_tool silica-remote "$log") && cli=$(host_tool silica "$log") && httpload=$(host_tool httpload "$log") && probe=$(host_tool remoteprobe "$log") || { record fail "$suite" remote "the host's tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/remote; rm -rf "$dir"; mkdir -p "$dir"
  owner=$("$rmt" keygen "$dir/owner.key") && stranger=$("$rmt" keygen "$dir/stranger.key") && watcher=$("$rmt" keygen "$dir/watcher.key") && scoped=$("$rmt" keygen "$dir/scoped.key") && upd=$("$rmt" keygen "$dir/updater.key") && bot=$("$rmt" keygen "$dir/bot.key") && gated=$("$rmt" keygen "$dir/gated.key") && approver=$("$rmt" keygen "$dir/approver.key") \
    || { record fail "$suite" remote "silica-remote keygen failed"; return 1; }
  printf '# who may manage this machine\n%s test-owner observe+control+update+power controls=*,remote idle=6\n%s watcher observe\n%s scoped observe+control controls=httpd\n%s updater observe+update controls=*\n%s bot observe+control controls=* policy=read-only\n%s gated observe+control+update controls=* policy=approve-mutations approver=%s\n' "$owner" "$watcher" "$scoped" "$upd" "$bot" "$gated" "$approver" >"$dir/owners"
  img=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks= httpd.quit=allowed httpd.fail_after=11") \
    && httpd=$(system_program "$arch" httpd "$log") || { record fail "$suite" remote "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  # Two new programs for httpd: the same code with bytes after it (an ELF
  # file's loader reads only what its headers name), and one whose entry
  # point is an address nothing is mapped at.
  { cat "$httpd"; printf 'a new version of httpd, for the remote management test\n'; } >"$dir/httpd-new.elf"
  cp "$httpd" "$dir/httpd-faults.elf" && printf '\000\020\000\000\000\000\000\000' | dd of="$dir/httpd-faults.elf" bs=1 seek=24 conv=notrunc status=none
  # And hello as httpd: it serves nobody, and this image tells it to fail late.
  cp "$(system_program "$arch" hello "$log")" "$dir/httpd-late.elf" || { record fail "$suite" remote "no hello program (log: $log)"; return 1; }
  printf 'not a program\n' >"$dir/notes.txt"
  serial=$(logfile "$suite" remote)
  port=$(host_ports 3) || { record fail "$suite" remote "no free host ports below the ephemeral range"; return 1; }
  web=$((port + 1))
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-180}" \
    --net "user:$port-22,$web-80" --nic "${NIC:-virtio}" --console-port "$serial.port" --ready "$dir/ready" \
    --port-type '^remote: test-owner asks the service manager to start httpd.\]0;owned=log remote\r' \
    --port-type '^remote: test-owner asks the service manager to start freeze-trigger=policy freeze\r' \
    --port-type '^remote: test-owner asks the service manager to start unfreeze-trigger=policy unfreeze\r' >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^remote: listening on port 22' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  if ! serial_has "$serial" '^remote: listening on port 22'; then
    kill $qemu 2>/dev/null; wait $qemu
    record fail "$suite" remote "the remote service never listened: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC|remote)' | cut -c1-140) (serial: $serial)"
    return 1
  fi
  # The machine's key is made on the machine (the loader's secret, `key`):
  # its owner learns it from the machine, as from a new machine's console.
  machine=$(tr -d '\r' <"$serial" | sed -n 's/^remote: listening on port 22 .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1)
  if [ -z "$machine" ]; then
    kill $qemu 2>/dev/null; wait $qemu
    record fail "$suite" remote "the remote service did not say this machine's key (serial: $serial)"; return 1
  fi
  R() { "$rmt" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  # until <pattern> [<n>]: wait (at most 30 s) for the serial line to appear
  # <n> times.
  until_seen() { local k; for k in $(seq 300); do [ "$(tr -d '\r' <"$serial" | grep -acE "$1")" -ge "${2:-1}" ] && return 0; sleep 0.1; done; return 1; }
  step() { [ -n "$why" ] || why=$1; }
  hash_of() { "$rmt" hash "$1" | cut -c1-16; }
  # Reuse a peer's port while the guest is in TIME-WAIT. Send an empty
  # frame each time, leaving the write half open so remote closes first.
  # A reset by the forwarder is not a pass. Both frames must reach remote
  # without waiting for the forwarder's second SYN (about six seconds).
  local source=$((port + 2))
  for i in 1 2; do
    if ! printf '\0\0' | timeout 4 socat -t0.01 STDIO,ignoreeof "TCP4:127.0.0.1:$port,bind=127.0.0.1,sourceport=$source,reuseaddr" >"$dir/reuse.$i" 2>"$dir/reuse.$i.err"; then
      step "connection $i from port $source did not close within 4 s: $(head -1 "$dir/reuse.$i.err")"
      break
    fi
    [ ! -s "$dir/reuse.$i" ] || step "an empty frame from port $source got an answer"
    until_seen "^remote: a connection from .*:$source closed: a message of 0 bytes " "$i" || { step "remote did not reject frame $i from port $source"; break; }
  done
  # lone_cr <text>: whether a carriage return in it ends no line (a command's
  # output lost its last line end to $(...)).
  lone_cr() { local t="$1"$'\n'; t=${t//$'\r\n'/}; [[ $t == *$'\r'* ]]; }
  out=$(R services); printf '%s\n' "$out" >"$dir/services.1"
  grep -qE '^remote +running' <<<"$out" && grep -qE '^netd +running .* silica.net.Tcp' <<<"$out" || step "services did not list remote and netd running: $(head -3 <<<"$out" | tr '\n' ' ')"
  grep -qE "^httpd +stopped .* $(hash_of "$httpd")\$" <<<"$out" || step "services did not show httpd stopped with the boot archive's program $(hash_of "$httpd")"
  out=$(R describe netd); grep -q '^process netd: ' <<<"$out" || step "describe netd said: $(head -1 <<<"$out")"
  # What a service that holds secrets or a key holds is not shown to an
  # owner, whatever their line (M4-02): the local console sees it, and
  # remote_rogue checks that those services run isolated against speculation.
  for s in remote entropy; do
    out=$(R describe $s) && step "describe $s (it holds secrets) was shown to an owner: $(head -1 <<<"$out")"
    grep -q 'Refused' <<<"$out" || step "describe $s was refused, but not as refused: $out"
    until_seen "^init: owner test-owner may not describe $s, which holds secrets" || step "the service manager did not say it refused describe $s"
  done
  out=$(R log remote); grep -q 'listening on port 22' <<<"$out" || step "log remote said: $(head -1 <<<"$out")"
  out=$(R logs); grep -q '^netd ' <<<"$out" || step "logs did not name netd: $(head -1 <<<"$out")"
  out=$(R memory); grep -q '^free [0-9]* KiB' <<<"$out" || step "memory said: $out"
  # Unified agentic CLI (`silica`): JSON envelope, whoami, status, devices, net,
  # structured logs, dry-run deploy, and policy exit codes (3 refused, 5 approval).
  C() { "$cli" --format json remote -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  out=$(C whoami) || step "silica whoami failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"owner":"test-owner"' <<<"$out" && grep -q '"policy":"autonomous"' <<<"$out" && grep -q '"frozen":false' <<<"$out" \
    || step "silica whoami unexpected: $out"
  out=$(C status) || step "silica status failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"services_running":' <<<"$out" || step "silica status unexpected: $out"
  # M4-05 server memory-budget gate: total untyped reservations stay bounded and free RAM remains healthy.
  local held free_mem
  held=$(sed -n 's/.*"memory_held":\([0-9]*\).*/\1/p' <<<"$out")
  free_mem=$(sed -n 's/.*"memory_free":\([0-9]*\).*/\1/p' <<<"$out")
  [ -n "$held" ] && [ -n "$free_mem" ] && [ "$held" -le $((192 * 1024 * 1024)) ] && [ "$free_mem" -ge $((32 * 1024 * 1024)) ] \
    || step "server memory budget out of bounds (held=${held:-?}, free=${free_mem:-?})"
  out=$(C devices) || step "silica devices failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"class":"network"' <<<"$out" || step "silica devices unexpected: $out"
  out=$(C net) || step "silica net failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"ipv4":"10.0.2.15"' <<<"$out" || step "silica net unexpected: $out"
  out=$(C --limit 5 logs) || step "silica logs failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"records":\[' <<<"$out" && grep -q '"next_cursor":' <<<"$out" || step "silica logs unexpected: $out"
  out=$(C deploy httpd "$dir/httpd-new.elf" --dry-run) || step "silica deploy --dry-run failed: $out"
  grep -q '"dry_run":true' <<<"$out" && grep -q '"ready":true' <<<"$out" || step "silica deploy --dry-run unexpected: $out"
  out=$("$cli" --format json remote -i "$dir/bot.key" -m "$machine" "127.0.0.1:$port" restart logd 2>&1); crc=$?
  [ $crc = 3 ] && grep -q '"code":"refused"' <<<"$out" || step "read-only policy owner restart exited $crc (want 3): $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" deploy httpd "$dir/httpd-new.elf" 2>&1); crc=$?
  [ $crc = 5 ] && grep -q '"code":"approval_required"' <<<"$out" || step "approve-mutations owner deploy exited $crc (want 5): $out"
  # M4-04: kernel log ring (C30), tamper-evident audit ring, CrashRecord IDL,
  # and human approval token handshake (unapproved, forged, valid, replay).
  out=$(C --limit 20 logs kernel) || step "silica logs kernel failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q 'silica:' <<<"$out" || step "kernel log ring missing boot line: $out"
  out=$(C --limit 20 logs audit) || step "silica logs audit failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q 'seq=' <<<"$out" && grep -q 'hash=' <<<"$out" && grep -q '\[remote\] remote auth-ok' <<<"$out" \
    || step "audit ring missing hash-chained remote auth event: $out"
  audit_cur=$(sed -n 's/.*"next_cursor":\([0-9]*\).*/\1/p' <<<"$out")
  out=$(C crash httpd) || step "silica crash httpd failed: $out"
  grep -q '"ok":true' <<<"$out" && grep -q '"name":"httpd"' <<<"$out" && grep -q '"mono_ns":0' <<<"$out" \
    || step "silica crash httpd unexpected: $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" start httpd 2>&1); crc=$?
  [ $crc = 3 ] || step "unapproved gated start exited $crc (want 3): $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" start httpd --approve-key "$dir/stranger.key" --approve-nonce 1 2>&1); crc=$?
  [ $crc = 3 ] || step "forged-approver gated start exited $crc (want 3): $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" start httpd --approve-key "$dir/approver.key" --approve-nonce 1 2>&1) \
    || step "valid human-approved gated start failed: $out"
  grep -q '"ok":true' <<<"$out" || step "valid human-approved gated start unexpected: $out"
  out=$(C status) || step "server status after starting httpd failed: $out"
  jq -e '.data | (.memory_held | numbers) <= 201326592 and (.memory_free | numbers) >= 33554432' <<<"$out" >/dev/null \
    || step "server memory budget exceeded with httpd running: $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" stop httpd --approve-key "$dir/approver.key" --approve-nonce 1 2>&1); crc=$?
  [ $crc = 3 ] || step "replayed approval nonce exited $crc (want 3): $out"
  out=$("$cli" --format json remote -i "$dir/gated.key" -m "$machine" "127.0.0.1:$port" stop httpd --approve-key "$dir/approver.key" --approve-nonce 2 2>&1) \
    || step "valid human-approved gated stop failed: $out"
  audit_all=""
  cur=${audit_cur:-1}
  for _ in 1 2 3 4; do
    page=$(C logs audit --since-seq "$cur") || { step "silica logs audit (post-approve) failed: $page"; break; }
    audit_all+=$page
    next=$(sed -n 's/.*"next_cursor":\([0-9]*\).*/\1/p' <<<"$page")
    [ -n "$next" ] && [ "$next" -gt "$cur" ] || break
    cur=$next
  done
  grep -q 'approve-accepted' <<<"$audit_all" && grep -q 'approve-consume' <<<"$audit_all" && grep -q 'approve-rejected.*reason=replay' <<<"$audit_all" \
    || step "audit ring missing approval handshake records: $audit_all"
  # A new program that serves nobody and fails 11 s after its start (hello,
  # told so by this image's `httpd.fail_after=11`): looked at below, once
  # the steps between have taken that long.
  R update httpd "$dir/httpd-late.elf" >/dev/null && R start httpd >/dev/null || step "update httpd to the program that fails late was refused"
  out=$(R restart logd) || step "restart logd: owner request failed: $out"
  # Strangers: an owner the machine does not know, and a machine that is not
  # the one whose key the owner holds.
  out=$("$rmt" -i "$dir/stranger.key" -m "$machine" "127.0.0.1:$port" services 2>&1) && step "a stranger's key was served: $out"
  until_seen "is no owner's" || step "the machine did not say that it closed on a stranger's key"
  out=$("$rmt" -i "$dir/owner.key" -m "$stranger" "127.0.0.1:$port" services 2>&1) && step "a session to a wrong machine key was served: $out"
  until_seen 'its handshake did not open' || step "the machine did not say that a handshake for another key did not open"
  # Someone who recorded an owner's first message replays it on nine
  # connections, each then trickling a frame that never ends: the owner is
  # still served, nobody is said to have connected but the owner, and the
  # machine answers no replay with a byte, closing each at once: as a
  # replay (its time is no later than the last taken from the owner), or as
  # a stranger making room for newer ones (before: each replay was answered
  # and an open session, held an hour by any byte, eight of them locking
  # the owners out).
  n0=$(tr -d '\r' <"$serial" | grep -ac '^remote: test-owner connected from')
  "$probe" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" replay 9 14 >"$dir/replay.out" 2>&1 &
  prober=$!
  sleep 1
  out=$(R services) || step "the owner was not served while nine replayed handshakes were held: $out"
  wait $prober || step "replayed handshakes: $(tail -1 "$dir/replay.out")"
  [ "$(tr -d '\r' <"$serial" | grep -ac 'made no later than the last taken from them')" -ge 1 ] \
    || step "the machine did not refuse the replayed handshakes as replays: $(tail -1 "$dir/replay.out")"
  [ "$(tr -d '\r' <"$serial" | grep -ac '^remote: test-owner connected from')" = $((n0 + 1)) ] \
    || step "a replayed handshake was taken for the owner connecting (the log says so more than once)"
  # Start the silent-connection (10 s) and trickling-session (6 s) probes now so
  # their timers overlap with the scoped/watcher/updater authorization checks
  # below (which also proves owners stay served while nine silent connections
  # are held).
  # Keep the forward exclusive until all nine handshakes are established
  # on the guest side. A full host accept queue once hid one connection
  # from the guest for the entire 14 s. The probe counts setup in that
  # same budget. As in qemu.sh use the relative path of the Unix socket.
  local monitor
  monitor=$(sed -n 's/^monitor=//p' "$dir/ready")
  (cd "${monitor%/*}" && exec "$probe" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" silent 9 14 "${monitor##*/}") >"$dir/silent.out" 2>&1 &
  prober=$!
  while ! grep -qx 'remoteprobe: 9 silent peers established' "$dir/silent.out" 2>/dev/null; do
    kill -0 "$prober" 2>/dev/null || { step "silent peer setup: $(tail -1 "$dir/silent.out")"; break; }
    sleep 0.01
  done
  "$probe" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" trickle-session 10 >"$dir/trickle.out" 2>&1 &
  local trickler=$!
  # An owner the owners file gives `observe` alone sees, and changes nothing.
  W() { "$rmt" -i "$dir/watcher.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  # No newest first message of the watcher's is kept yet (it has not
  # connected since the boot, and the kept page starts empty, as after any
  # boot or new program): one recorded an hour ago is refused by the
  # machine's clock all the same (the review of 2026-11-25: before, it was
  # answered).
  "$probe" -i "$dir/watcher.key" -m "$machine" "127.0.0.1:$port" old-first 3600 >"$dir/old-first.out" 2>&1 \
    || step "a first message made an hour ago was answered with no newest time kept: $(tail -1 "$dir/old-first.out")"
  until_seen "made [0-9]* s before this machine's clock" || step "the machine did not say it refused a first message made an hour ago"
  out=$(W services); grep -qE '^logd +running' <<<"$out" || step "an owner who may observe did not see the services: $(head -1 <<<"$out")"
  out=$(W log remote); grep -q "may not make call\\|test-owner connected" <<<"$out" || step "an owner who may observe did not read a log: $(head -1 <<<"$out" | cat -v)"
  out=$(W restart logd) && step "an owner who may only observe restarted logd: $out"
  grep -q 'Refused' <<<"$out" || step "an owner who may only observe was refused a restart, but not as refused: $out"
  until_seen '^init: owner watcher may not make that call' || step "the service manager did not say it refused the watcher's call"
  # Authority over services names them (the audit's M1, M3): an owner whose
  # line reaches httpd alone (controls=httpd) restarts nothing else, and no
  # owner's program is given the machine (devmgr, `machine`) or a service
  # holding secrets that the remote service's declaration does not name
  # (entropy: its `controls=*` does not reach one). Before, every service
  # was reached by name, and both updates were run.
  S() { "$rmt" -i "$dir/scoped.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  out=$(S restart logd) && step "an owner whose controls= names httpd alone restarted logd: $out"
  until_seen '^init: owner scoped may not control the service logd' || step "the service manager did not say it refused the scoped owner's restart of logd"
  out=$(R update devmgr "$dir/httpd-new.elf") && step "update devmgr (the machine's service) was not refused: $out"
  grep -q 'Refused' <<<"$out" || step "update devmgr was refused, but not as refused: $out"
  out=$(R update entropy "$dir/httpd-new.elf") && step "update entropy (it holds secrets the remote service does not name) was not refused: $out"
  grep -q 'Refused' <<<"$out" || step "update entropy was refused, but not as refused: $out"
  # An update hands the program sent everything its target holds, so `*`
  # updates only what governs nothing beyond itself, and an owner's `*`
  # never reaches the remote service (its machine key and every scope):
  # an owner with update over `*` updates neither the shell (the console,
  # device control, raw disks and every scope of the service manager) nor
  # remote. Before (the review of audit-control), both were run.
  U() { "$rmt" -i "$dir/updater.key" -m "$machine" "127.0.0.1:$port" "$@" 2>&1; }
  out=$(U update shell "$dir/httpd-new.elf") && step "an owner with update over * updated the shell: $out"
  grep -q 'Refused' <<<"$out" || step "update shell was refused, but not as refused: $out"
  out=$(U update remote "$dir/httpd-new.elf") && step "an owner with update over * updated remote: $out"
  grep -q 'Refused' <<<"$out" || step "update remote was refused, but not as refused: $out"
  out=$(R memory) || step "the owner was not served while nine silent connections were held: $out"
  wait $prober || step "silent connections: $(tail -1 "$dir/silent.out")"
  until_seen 'closed: no owner proven within 10 s' 2 || step "the machine did not say it closed two silent connections for want of an owner's proof"
  wait $trickler || step "an owner's session trickling a frame: $(tail -1 "$dir/trickle.out")"
  until_seen "^remote: test-owner's session from .* closed: no message for 6 s" || step "the machine did not say it closed the trickling session"
  # A service's name with a terminal's escapes, an OSC title and a carriage
  # return in it: what the machine logs of it reaches no terminal as
  # anything but text, checked on the bytes each sends: the serial console
  # (logd), the console port (the shell's `log remote`, typed there when the
  # line is logged, through the console) and the owner's terminal (the host
  # tool's `log`).
  # A line end in a name starts no line of the machine's log: what follows
  # it would read as another program's (before, the log line printed the
  # name as sent).
  out=$(R start $'nosuch\ninit: everything stopped, as asked') && step "a service named with a line end was started: $out"
  until_seen 'asks the service manager to start nosuch\?init: everything stopped' || step "the machine did not log the name with a line end as one line"
  serial_has "$serial" '^init: everything stopped, as asked' && step "a line end a session sent in a name started a line of the machine's log"
  out=$(R start $'httpd\e]0;owned\a\rforged line') && step "a service named with escapes was started: $out"
  until_seen 'asks the service manager to start httpd\?\]0;owned\?\?forged line' || step "the machine did not log the escaped name as text"
  [ "$(grep -a 'service manager to start httpd' "$serial" | sed 's/\r$//' | grep -ac $'\e\|\a\|\r')" = 0 ] \
    || step "an escape or a carriage return a session sent reached the machine's serial console"
  out=$(R log remote); grep -qF 'start httpd?]0;owned??forged line' <<<"$out" && ! grep -q $'\e\|\a' <<<"$out" && ! lone_cr "$out" \
    || step "the remote log reached the owner's terminal with its escapes: $(grep -a 'owned' <<<"$out" | cat -v | head -1)"
  # The program that failed late: it never served, so however long it ran
  # it was the update that failed, and the program before it is back (before:
  # an update was judged for 10 s, and one that failed after 11 was kept).
  until_seen '^hello: failing after 11 s, having served nobody' && until_seen "^init: httpd's new program failed before it served" \
    && until_seen '^init: httpd started again on the program before its update' && until_seen '^httpd: listening on port 80' \
    || step "a new program that failed after 11 s without ever serving was kept: $(tr -d '\r' <"$serial" | grep -a '^init: httpd' | tail -1)"
  out=$(R services); grep -qE "^httpd +running .* $(hash_of "$httpd")\$" <<<"$out" || step "after the update that failed late, httpd does not run the boot archive's program: $(grep '^httpd' <<<"$out")"
  R stop httpd >/dev/null || step "stop httpd was refused"
  # httpd: started, then updated while it serves.
  R start httpd >/dev/null && until_seen '^httpd: listening on port 80' 2 || step "start httpd: it never listened"
  out=$(R update httpd "$dir/httpd-new.elf") || step "update httpd: $out"
  until_seen '^init: httpd started on its new program' && until_seen '^httpd: listening on port 80' 3 || step "httpd was not started on its new program"
  out=$("$httpload" "$web" 64 4 2>&1) || step "the updated httpd did not serve: $out"
  until_seen '^init: httpd ended$' || step "the updated httpd did not end in order"
  out=$(R services); grep -qE "^httpd +stopped .* $(hash_of "$dir/httpd-new.elf") \(updated\)\$" <<<"$out" || step "services did not show httpd on its new program: $(grep '^httpd' <<<"$out")"
  # An owner sends 1 MiB of a program and never asks for the update: the
  # service manager holds none of it (before, it kept what every caller
  # staged in its own memory, 32 MiB of it for all callers together: one
  # caller's pieces were another's refusal, and the remote service kept
  # its sessions apart with a lock and a minute's timer). The remote
  # service holds it, in its own memory, for that owner; a piece past
  # the largest program and one sent to the service manager are refused.
  free0=$(R memory | sed -n 's/^free \([0-9]*\) KiB.*/\1/p')
  "$probe" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" send-hold 1048576 20 >"$dir/send.out" 2>&1 &
  prober=$!
  for i in $(seq 200); do grep -q 'and holds them' "$dir/send.out" && break; kill -0 $prober 2>/dev/null || break; sleep 0.1; done
  grep -q 'and holds them' "$dir/send.out" || step "an owner sending 1 MiB of a program: $(tail -1 "$dir/send.out")"
  free1=$(R memory | sed -n 's/^free \([0-9]*\) KiB.*/\1/p')
  [ -n "$free0" ] && [ -n "$free1" ] && [ $((free0 - free1)) -lt 256 ] \
    || step "the service manager held $((free0 - free1)) KiB more once an owner had sent 1 MiB of a program it never asked to run"
  # Bytes that are no program: refused, nothing changes. Sent while that
  # session holds on: nobody's update waits for another's.
  out=$(R update httpd "$dir/notes.txt") && step "a text file was installed as httpd"
  grep -q 'NotAProgram' <<<"$out" || step "a text file as httpd was refused, but not as no program: $out"
  kill $prober 2>/dev/null; wait $prober 2>/dev/null
  # A program that faults at once: the one before it comes back.
  R update httpd "$dir/httpd-faults.elf" >/dev/null || step "update httpd to the faulting program was refused"
  R start httpd >/dev/null
  until_seen "^init: httpd's new program failed before it served" 2 && until_seen '^init: httpd started again on the program before its update' 2 \
    && until_seen '^httpd: listening on port 80' 4 || step "the faulting update of httpd was not undone"
  out=$(R services); grep -qE "^httpd +running .* $(hash_of "$dir/httpd-new.elf") \(updated\)\$" <<<"$out" || step "after the faulting update, httpd does not run the program before it: $(grep '^httpd' <<<"$out")"
  out=$("$httpload" "$web" 64 4 2>&1) || step "httpd did not serve after its faulting update was undone: $out"
  until_seen '^init: httpd ended$' 2 || step "httpd did not end in order after the undone update"
  R revert httpd >/dev/null || step "revert httpd was refused"
  out=$(R services); grep -qE "^httpd +stopped .* $(hash_of "$httpd")\$" <<<"$out" || step "after revert, httpd does not have the boot archive's program: $(grep '^httpd' <<<"$out")"
  # The session's own service is updated by nobody, though the owner's line
  # names it: updating it is holding its key and every scope, which the
  # remote service's declaration gives no owner (its controls= does not name
  # it) until each owner has a capability of its own.
  { cat "$(system_program "$arch" remote "$log")"; printf 'a new version of remote\n'; } >"$dir/remote-new.elf"
  out=$(R update remote "$dir/remote-new.elf") && step "update remote (the session's own service) was not refused: $out"
  grep -q 'Refused' <<<"$out" || step "update remote was refused, but not as refused: $out"
  # A service that keeps a page across restarts (the network stack: its
  # lease, its connections) gets an empty one with a new program: nothing an
  # instance wrote there is trusted by the program put in its place (the
  # 2026-11-24 audit: the page survived updates). The session's connection
  # ends with the stack it runs on, and the new stack says so to its peer:
  # the page of the program before it is handed to the new one read-only,
  # as another program's, and the stack takes from it only the connections
  # to reset, as it does after it was killed. The owner's tool, which holds
  # the session the update was asked on, is reset: the new stack asks each
  # peer, resets it at the number it answers with, and says they are reset
  # once every peer has answered that it holds the connection no more.
  # Give the host 1 s to notice the old session ended. The same CLI process
  # opens another session to verify the program hash, so its lifetime is
  # not the old connection's lifetime. Check both outcomes independently.
  { cat "$(system_program "$arch" netd "$log")"; printf 'a new version of netd\n'; } >"$dir/netd-new.elf"
  local resets; resets=$(tr -d '\r' <"$serial" | grep -ac '^netd: the connections of the stack before it are reset')
  local update_log="$serial.update" ended="update: session ended, reconnecting to verify the running program"
  "$rmt" -i "$dir/owner.key" -m "$machine" "127.0.0.1:$port" update netd "$dir/netd-new.elf" >"$update_log" 2>&1 &
  local updater=$!
  { until_seen "^init: netd's kept page starts empty for its new program" && until_seen '^init: netd started on its new program'; } \
    || step "netd's new program was not given an empty kept page"
  until_seen '^netd: [0-9.]+/[0-9]+ from DHCP server' 2 || step "netd's new program did not take a lease of its own"
  until_seen '^netd: the connections of the stack before it are reset' $((resets + 1)) || step "the new stack did not say every peer of the one before it was reset"
  for i in $(seq 10); do
    grep -Fxq "$ended" "$update_log" && break
    kill -0 "$updater" 2>/dev/null || break
    sleep 0.1
  done
  if ! grep -Fxq "$ended" "$update_log"; then
    step "the owner did not observe the old netd session end within 1 s of the reset report (log: $update_log)"
    kill "$updater" 2>/dev/null
  fi
  wait "$updater" 2>/dev/null || step "the owner could not verify netd after reconnecting: $(tail -1 "$update_log")"
  serial_has "$serial" -E '^netd: [0-9]+ connections of the program before this one to reset' || step "the new stack did not say it resets the connections of the program before it"
  # Local operator kill-switch (`policy freeze` / `policy unfreeze` on the console):
  # kernel-revokes remote's device-control capability and blocks remote mutations
  # while keeping read-only inspection (`whoami`, `devices`) live.
  R start freeze-trigger >/dev/null 2>&1 || true
  until_seen '^init: remote management frozen' || step "local console policy freeze did not take effect"
  out=$(C whoami) || step "silica whoami while frozen failed: $out"
  grep -q '"frozen":true' <<<"$out" || step "whoami did not report frozen=true: $out"
  out=$(C restart logd); crc=$?
  [ $crc = 3 ] || step "frozen remote restart logd exited $crc (want 3): $out"
  out=$(C devices) || step "read-only devices failed while frozen: $out"
  grep -q '"ok":true' <<<"$out" || step "read-only devices while frozen unexpected: $out"
  R start unfreeze-trigger >/dev/null 2>&1 || true
  until_seen '^init: remote management unfrozen' || step "local console policy unfreeze did not take effect"
  out=$(C whoami) || step "silica whoami after unfreeze failed: $out"
  grep -q '"frozen":false' <<<"$out" || step "whoami did not report frozen=false after unfreeze: $out"
  R shutdown >/dev/null
  wait $qemu; rc=$?
  remote_restart_evidence <"$serial" || step "restart logd: expected one owner request before watcher and one audited restart"
  # What the shell's `log remote` sent to the console port: the escaped
  # name as text, and from the command on no escape, bell or lone carriage
  # return (the firmware's own escapes come before it).
  out=$(tr -d '\0' <"$serial.port"); out=${out#*silica> log remote}
  [[ $out == *'start httpd?]0;owned??forged line'* && $out != *$'\e'* && $out != *$'\a'* ]] && ! lone_cr "$out" \
    || step "the shell's log reached the console port with its escapes: $(grep -a 'owned' <<<"$out" | cat -v | head -1) (port: $serial.port)"
  if [ -n "$why" ]; then record fail "$suite" remote "$why (serial: $serial)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: shutting down' || ! serial_has "$serial" '^remote: test-owner asks the service manager to shut down the machine'; then
    record fail "$suite" remote "the machine was not shut down from the session (exit status $rc; serial: $serial)"
  elif serial_has "$serial" -E '^(ERROR|PANIC)'; then record fail "$suite" remote "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (serial: $serial)"
  else record pass "$suite" remote; fi
}

# run_interop <arch> <suite>: TCP between the host's own Linux stack and
# netd's (spec/SPEC.md sections 6.2 and 7, M4). The
# guest has a static address on a tap interface of this run's own, the host
# the other end of it, and httpd runs as the check; host-tools' tcpinterop
# drives every case three times: on a plain path; with the host's route
# advertising a 536-byte MSS and an 8 KiB window (`ip route ... advmss
# window`, so netd must segment small and wait for the window); and with
# both directions delayed 1 ms, 2% lost, 1% duplicated and 10% reordered
# (netem, the guest's direction through an ifb). Then a hostile host on the
# link (forged ARP, a flood of SYNs that never finish; below). Then httpd is
# asked to end and the machine turns off. Needs passwordless sudo, as the
# benchmark's tap does, and socat; without them the test fails and says so.
run_interop() {
  local arch=$1 suite=$2 log img serial rc qemu tool n host guest tap ifb why="" out i rmt dir
  log=$(logfile "$suite" build.interop)
  sudo -n true 2>/dev/null || { record fail "$suite" interop "needs passwordless sudo for its tap interface and the impairments on it"; return 1; }
  tool=$(host_tool tcpinterop "$log") || { record fail "$suite" interop "tcpinterop did not build: $(first_error "$log") (log: $log)"; return 1; }
  n=$((20 + ($$ + RANDOM) % 200)); host=10.211.$n.1; guest=10.211.$n.2; tap=siop$n; ifb=sifb$n
  # The remote service listens too (a key and an owner of this run's own):
  # a second listener, for the flood on one that must not cost the other.
  dir=${UNIT_DIR:-$RUN}/interop; rm -rf "$dir"; mkdir -p "$dir"
  rmt=$(host_tool silica-remote "$log") && printf '%s interop observe\n' "$("$rmt" keygen "$dir/owner.key")" >"$dir/owners" \
    || { record fail "$suite" interop "silica-remote did not build or make keys: $(first_error "$log") (log: $log)"; return 1; }
  img=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks=http httpd.quit=allowed netd.address=$guest/24 netd.router=$host") \
    || { record fail "$suite" interop "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  iop_down() {
    sudo -n tc qdisc del dev "$tap" root 2>/dev/null; sudo -n tc qdisc del dev "$tap" ingress 2>/dev/null
    sudo -n ip link del "$ifb" 2>/dev/null; sudo -n ip link del "$tap" 2>/dev/null
  }
  iop_down
  sudo -n ip tuntap add dev "$tap" mode tap user "$(id -un)" && sudo -n ip addr add "$host/24" dev "$tap" \
    && sudo -n ip link set "$tap" up && sudo -n sysctl -q -w "net.ipv6.conf.$tap.disable_ipv6=1" \
    || { iop_down; record fail "$suite" interop "could not make the tap interface $tap"; return 1; }
  serial=$(logfile "$suite" interop)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-600}" \
    --net "tap:$tap" --nic "${NIC:-virtio}" >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^httpd: listening on port 80' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  if ! serial_has "$serial" '^httpd: listening on port 80'; then
    kill $qemu 2>/dev/null; wait $qemu; iop_down
    record fail "$suite" interop "httpd never listened: $(guest_start_error "$serial") (serial: $serial)"
    return 1
  fi
  phase() { out=$("$tool" "$guest" "$1" 2>&1); printf '%s\n' "$out" >>"${serial%.log}.interop"; [ -n "$why" ] || why=$(grep -m1 '^ERROR' <<<"$out"); return 0; }
  phase plain
  sudo -n ip route replace "$guest/32" dev "$tap" advmss 536 window 8192 && phase small_mss_and_window \
    || why=${why:-"could not set the route's MSS and window"}
  sudo -n ip route del "$guest/32" dev "$tap" 2>/dev/null
  local impair=(delay 1ms loss 2% duplicate 1% reorder 10% 50%)
  if sudo -n tc qdisc add dev "$tap" root netem "${impair[@]}" && sudo -n ip link add "$ifb" type ifb && sudo -n ip link set "$ifb" up \
      && sudo -n tc qdisc add dev "$tap" handle ffff: ingress \
      && sudo -n tc filter add dev "$tap" parent ffff: matchall action mirred egress redirect dev "$ifb" \
      && sudo -n tc qdisc add dev "$ifb" root netem "${impair[@]}"; then
    phase lossy
  else why=${why:-"could not impair the path (tc netem, ifb)"}; fi
  sudo -n tc qdisc del dev "$tap" root 2>/dev/null; sudo -n tc qdisc del dev "$tap" ingress 2>/dev/null
  # A hostile host on the link (host-tools' nethostile; socat, as root, puts
  # each datagram it sends on the tap as a frame): ARP packets naming the
  # router at another hardware address, then 300 SYNs from addresses that
  # never finish the handshake, then the same flood before the host comes
  # back from a port the guest just served it on, then 400 short connections
  # the guest closes first (each in TIME-WAIT there for a minute). After each
  # the guest must
  # still answer the host (before 2026-11-25 one forged ARP packet sent its
  # answers astray, the SYNs filled httpd's backlog, and TIME-WAIT held
  # places in the table of live connections).
  local hostile relay rport c
  if ! command -v socat >/dev/null; then why=${why:-"needs socat to put forged frames on the tap"}
  elif ! hostile=$(host_tool nethostile "$log"); then why=${why:-"nethostile did not build: $(first_error "$log")"}
  elif ! rport=$(host_ports 1); then why=${why:-"no free host port for the frame relay"}
  else
    sudo -n socat -u "UDP-RECV:$rport,bind=127.0.0.1" "INTERFACE:$tap" 2>>"${serial%.log}.interop" &
    relay=$!
    sleep 0.3
    for c in arp synflood returning timewait shutwindow crosslisten; do
      # shutwindow: the host advertises at most 4 KiB on this route, so an
      # answer it never reads shuts its window with most of it unsent.
      [ $c != shutwindow ] || sudo -n ip route replace "$guest/32" dev "$tap" window 4096 || why=${why:-"could not clamp the route's window"}
      # crosslisten: the host's frames reach the guest 200 ms late, so a
      # handshake's SYN, then the flood, then its ACK arrive in that order.
      if [ $c = crosslisten ]; then
        sudo -n ip route del "$guest/32" dev "$tap" 2>/dev/null
        sudo -n tc qdisc add dev "$tap" root netem delay 200ms || why=${why:-"could not delay the path (tc netem)"}
      fi
      out=$("$hostile" "127.0.0.1:$rport" "$guest" "$host" "$c" 2>&1)
      printf '%s\n' "$out" >>"${serial%.log}.interop"
      [ -n "$why" ] || why=$(grep -m1 '^ERROR' <<<"$out")
    done
    sudo -n ip route del "$guest/32" dev "$tap" 2>/dev/null; sudo -n tc qdisc del dev "$tap" root 2>/dev/null
    sudo -n kill "$relay" 2>/dev/null; wait "$relay" 2>/dev/null
  fi
  phase quit
  wait $qemu; rc=$?
  iop_down
  if [ -n "$why" ]; then record fail "$suite" interop "$why (serial: $serial; cases: ${serial%.log}.interop)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: httpd passed'; then
    record fail "$suite" interop "httpd did not end in order (exit status $rc; serial: $serial)"
  elif serial_has "$serial" -E '^(ERROR|PANIC)'; then record fail "$suite" interop "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (serial: $serial)"
  else record pass "$suite" interop; fi
}

guest_start_error() {
  # A failed device open leaves the serial file empty or absent.
  local reason=""
  if [ -s "$1" ]; then reason=$(grep -am1 -E '^(ERROR|PANIC)' "$1" | tr -d '\r'); fi
  if [ -z "$reason" ]; then reason=$(grep -am1 '^ERROR:' "$1.qemu"); fi
  printf '%.320s' "${reason:-see $1.qemu}"
}

# Parse one QMP exchange. Notifications may be interleaved with replies.
# A stopped guest, missing CPU, duplicate sample or unsupported statistic
# cannot establish zero wake-ups. Keep the QOM identity for both samples.
idle_counters() {
  jq -cse --argjson cpus "$1" '
    def reply($id):
      map(select(.id == $id)) | select(length == 1) | .[0].return;
    select(reply("cap") == {} and (reply("status") | .running == true and .status == "running")
           and (reply("kvm") | .present == true and .enabled == true))
    | reply("cpus") as $online
    | select(($online | type == "array" and length == $cpus)
             and ($online | map(."cpu-index") | sort) == [range($cpus)])
    | ($online | map(."qom-path") | sort) as $paths
    | reply("halt")
    | select(type == "array" and length == $cpus)
    | map(select(.provider == "kvm" and (."qom-path" | type == "string" and length > 0)
                 and (.stats | type == "array" and length == 1)
                 and .stats[0].name == "halt_wakeup"
                 and (.stats[0].value | type == "number" and . >= 0 and . < 9007199254740992 and . == floor))
          | {key: ."qom-path", value: .stats[0].value})
    | from_entries | select(length == $cpus and keys == $paths)'
}

idle_delta() {
  jq -ne --argjson a "$1" --argjson b "$2" '
    ($a | keys) as $ids
    | select($ids == ($b | keys) and all($ids[]; $b[.] >= $a[.]))
    | [$ids[] | $b[.] - $a[.]] | add'
}

idle_sample() (
  set -o pipefail
  local socket=$1 cpus=$2
  # Use the same short socket name as qemu.sh, even in a deep workspace.
  cd "${socket%/*}" || exit 1
  socat -T5 -t5 - "UNIX-CONNECT:${socket##*/}" <<'QMP' | tee -a /dev/stderr | idle_counters "$cpus"
{"execute":"qmp_capabilities","id":"cap"}
{"execute":"query-status","id":"status"}
{"execute":"query-kvm","id":"kvm"}
{"execute":"query-cpus-fast","id":"cpus"}
{"execute":"query-stats","arguments":{"target":"vcpu","providers":[{"provider":"kvm","names":["halt_wakeup"]}]},"id":"halt"}
QMP
)

# Keep the failing machine's available statistics beside the sample.
# A name-filtered QMP request can otherwise return an unexplained [].
idle_diagnose() (
  local socket=$1
  cd "${socket%/*}" || exit 1
  socat -T5 -t5 - "UNIX-CONNECT:${socket##*/}" <<'QMP'
{"execute":"qmp_capabilities"}
{"execute":"query-stats-schemas","arguments":{"provider":"kvm"}}
{"execute":"query-stats","arguments":{"target":"vcpu","providers":[{"provider":"kvm"}]}}
QMP
)

# run_idle <arch> <suite>: the idle server makes no periodic wake-ups (M4;
# spec/SPEC.md: "0 idle wakeups over 60 s", observed
# from the host as the virtual processors' wake-ups from halt). The system
# boots with its services and the network (netd has its lease and the
# router answers), settles for 10 s, and KVM's count of halt wake-ups for the
# machine (per-vCPU KVM statistics via QMP) must not move over the next 60 s. On
# 2026-11-24 it moved by 200 a second: every device client looked every
# 10 ms for its driver's end; the kernel now tells it (CapNotice).
run_idle() {
  local arch=$1 suite=$2 log img serial qemu socket a b delta i cpus=2
  log=$(logfile "$suite" build.idle)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" idle "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" idle)
  SILICA_REQUIRE_KVM=1 "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp "$cpus" --timeout 180 --net user \
    --ready "$serial.ready" --qmp >"$serial.qemu" 2>&1 &
  qemu=$!
  for i in $(seq 600); do
    serial_has "$serial" '^netd: the router 10\.0\.2\.2 answers a ping' && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  # qemu.sh traps TERM and reaps its own emulator.
  stop_idle() { kill "$qemu" 2>/dev/null || :; wait "$qemu" 2>/dev/null || :; }
  if ! serial_has "$serial" '^netd: the router 10\.0\.2\.2 answers a ping'; then
    stop_idle
    record fail "$suite" idle "the network never came up: $(guest_start_error "$serial") (serial: $serial)"; return 1
  fi
  sleep 10
  socket=$(sed -n 's/^qmp=//p' "$serial.ready")
  if [ -z "$socket" ] || ! a=$(idle_sample "$socket" "$cpus" 2>>"$serial.qemu") ||
     ! sleep 60 || ! b=$(idle_sample "$socket" "$cpus" 2>>"$serial.qemu") ||
     ! delta=$(idle_delta "$a" "$b"); then
    if [ -n "$socket" ]; then idle_diagnose "$socket" >>"$serial.qemu" 2>&1 || :; fi
    stop_idle
    record fail "$suite" idle "missing or inconsistent KVM halt_wakeup counters for $cpus running CPUs (log: $serial.qemu)"; return 1
  fi
  stop_idle
  echo "idle: $delta wake-ups from halt in 60 s ($a -> $b)" >>"$serial.qemu"
  if serial_has "$serial" -E '^(ERROR|PANIC)'; then record fail "$suite" idle "$(guest_start_error "$serial") (serial: $serial)"
  elif [ "$delta" = 0 ]; then record pass "$suite" idle
  else record fail "$suite" idle "$delta wake-ups from halt in 60 s of an idle system, not 0 (serial: $serial)"; fi
}

# run_ntp <arch> <suite>: the wall clock set from a time server (M4: "syncs
# time"). A server on the host's loopback (host-tools' sntpd), reached from the
# guest as 10.0.2.2, answers with the host's time plus 1,000 s; the system
# is booted with `netd.ntp=10.0.2.2:<port>`. The server's first two answers
# are ones to refuse (sntpd's bad=2: one whose round trip took 1.5 s, one
# sent before it was received), and the network stack must say it did not
# believe either (before 2026-11-25 it set the clock from the first). Then
# it must say it set the clock, by about +1,000 s, to the server's time
# (within 3 s). With the first bad answer the server forges one at once
# whose origin is not the question's, ten years ahead (a blind spoofer's):
# the clock must not move by it. No question may carry the guest's clock
# for its answer to echo (a number anyone can guess), and no two questions
# may come from one port.
run_ntp_e1000e() { NIC=e1000e run_ntp "$@"; }
run_ntp() {
  local arch=$1 suite=$2 log img serial rc port server line at want moved sntpd nic=${NIC:-virtio} name=ntp
  [ "$nic" = virtio ] || name=ntp_$nic
  port=$(host_ports 1) || { record fail "$suite" "$name" "no free host port below the ephemeral range"; return 1; }
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks= netd.ntp=10.0.2.2:$port") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  sntpd=$(host_tool sntpd "$log") || { record fail "$suite" "$name" "sntpd did not build: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$sntpd" "$port" 1000 bad=2 >"${serial%.log}.sntpd" 2>&1 &
  server=$!
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --nic "$nic" \
    --until "^netd: the wall clock is .* from 10\\.0\\.2\\.2:$port " >"$serial.qemu" 2>&1
  rc=$?
  kill $server 2>/dev/null; wait $server 2>/dev/null
  want=$(( $(date -u +%s) + 1000 ))
  line=$(tr -d '\r' <"$serial" | grep -m1 -a "^netd: the wall clock is .* from 10\\.0\\.2\\.2:$port ")
  at=$(sed -n 's/^netd: the wall clock is \([0-9T:-]*Z\) from .*/\1/p' <<<"$line"); at=$( [ -n "$at" ] && date -u -d "$at" +%s 2>/dev/null)
  moved=$(sed -n 's/.*(moved \([-+][0-9]*\) ms.*/\1/p' <<<"$line")
  if [ $rc != 0 ] || [ -z "$at" ]; then record fail "$suite" "$name" "the clock was never set from the server: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|netd: )' | cut -c1-120) (exit status $rc; serial: $serial)"
  elif [ $((at - want)) -gt 3 ] || [ $((want - at)) -gt 3 ] || [ "${moved#+}" -lt 997000 ] || [ "${moved#+}" -gt 1003000 ]; then
    record fail "$suite" "$name" "set to $at, moved ${moved} ms, against the server's $want and +1000000 ms (serial: $serial)"
  elif [ "$(tr -d '\r' <"$serial" | grep -c -a "^netd: a time server's answer .*; not believed")" != 2 ]; then
    record fail "$suite" "$name" "netd did not refuse the server's two bad answers before it believed a good one (serial: $serial; server: ${serial%.log}.sntpd)"
  elif grep -q 'carries the clock' "${serial%.log}.sntpd"; then
    record fail "$suite" "$name" "a question carried the guest's clock for its answer to echo, which anyone can guess (server: ${serial%.log}.sntpd)"
  elif [ "$(grep -c '^sntpd: a question from port' "${serial%.log}.sntpd")" != "$(grep '^sntpd: a question from port' "${serial%.log}.sntpd" | sort -u | wc -l)" ]; then
    record fail "$suite" "$name" "two questions came from the same port: a spoofer knows where to send (server: ${serial%.log}.sntpd)"
  elif serial_has "$serial" '^ERROR'; then record fail "$suite" "$name" "$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140)"
  else record pass "$suite" "$name"; fi
}

# run_watchdog <arch> <suite>: a machine whose service manager hangs is reset
# by its hardware watchdog (QEMU's 6300ESB). The service manager pets it from
# its own loop; booted with checks=watchdog it stops petting and answering
# once the watchdog is found, as a hung one would. The watchdog must reset the
# machine and the next boot must say the watchdog did it. Before, nothing
# drove the device and the hung machine stayed hung.
run_watchdog() {
  local arch=$1 suite=$2 log img serial rc boots
  # First, a machine that runs as usual for 75 s, past the watchdog's 30 s:
  # petted, it is never reset. Its owner restarts the device manager on the
  # way (the shell's `restart devmgr`): the watchdog's driver ends with it
  # and a new one starts, which the service manager must take and pet as it
  # did the first. (Before, the service manager asked the device manager
  # once, at boot, to be told of watchdogs; the new device manager had
  # never been asked, nobody petted the new driver's watchdog, and the
  # machine was reset 30 s after any restart of the device manager.)
  log=$(logfile "$suite" build.watchdog_petted)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" watchdog "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" watchdog_petted)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --reboot --device i6300esb --timeout 75 \
    --device VGA --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^init: the watchdog resets this machine=restart devmgr\n' >"$serial.qemu" 2>&1
  boots=$(tr -d '\r' <"$serial" | grep -ac '^init: the wall clock')
  if ! serial_has "$serial" '^init: the watchdog resets this machine' || [ "$boots" != 1 ]; then
    record fail "$suite" watchdog "a machine whose service manager pets its watchdog booted $boots times in 75 s, or never took the watchdog (serial: $serial)"; return 1
  fi
  if ! serial_has "$serial" '^init: devmgr restarted, as asked' || [ "$(tr -d '\r' <"$serial" | grep -ac '^init: the watchdog resets this machine')" != 2 ]; then
    record fail "$suite" watchdog "the device manager was restarted and the service manager did not take the new watchdog driver, or the restart never happened (serial: $serial)"; return 1
  fi
  log=$(logfile "$suite" build.watchdog)
  img=$(build_system_image "$arch" "$log" "checks=watchdog") || { record fail "$suite" watchdog "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" watchdog)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --reboot --device i6300esb --timeout "${SILICA_QEMU_TIMEOUT:-180}" \
    --until '^init: the last boot was reset by the watchdog' >"$serial.qemu" 2>&1
  rc=$?
  if ! serial_has "$serial" '^init: the watchdog resets this machine'; then
    record fail "$suite" watchdog "the service manager never took the watchdog: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)|watchdog' | cut -c1-140) (exit status $rc; serial: $serial)"
  elif ! serial_has "$serial" '^init: no more pets and no more answers'; then
    record fail "$suite" watchdog "the service manager did not stop petting (serial: $serial)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: the last boot was reset by the watchdog'; then
    record fail "$suite" watchdog "the hung machine was not reset by its watchdog, or the next boot did not say so (exit status $rc; serial: $serial)"
  else record pass "$suite" watchdog; fi
}

# run_shutdown <arch> <suite>: the power button shuts the system down in
# order. The system stays up (no checks); once the device manager says the
# button is armed the host presses it (QEMU's system_powerdown, an ACPI
# fixed event; a press before that is cleared with the button's old status,
# as a machine keeps the press that turned it on); the
# device manager hears it and asks the service manager to shut down, which
# answers at once, stops the services last-started first, asks the device
# manager to end like every service with something to finish (it ends its
# drivers in order and exits: before 2026-11-27 it waited in its call
# instead, answering nobody, and was stopped where it stood) and turns the
# machine off.
run_shutdown() {
  local arch=$1 suite=$2 log img serial rc
  log=$(logfile "$suite" build.shutdown)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" shutdown "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" shutdown)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --on '^devmgr: the power button is armed$=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  # The services' last lines reach the console before the log service goes,
  # with nothing waiting out a limit for them: the log service is asked to
  # end, puts what its rings hold on the console and exits, and its exit is
  # what the service manager waits for (before: a flush with a 2 s wait,
  # which every shutdown waited out while the log service faulted on a ring
  # whose drivers had ended and the service manager did not answer it).
  if ! serial_has "$serial" '^init: logd ended in order'; then
    record fail "$suite" shutdown "the log service did not end in order: $(tr -d '\r' <"$serial" | grep -m1 -a '^init: logd' | cut -c1-120) (serial: $serial)"
  elif ! serial_has "$serial" '^init: devmgr ended in order'; then
    record fail "$suite" shutdown "the device manager was not asked to end, or did not end in order (serial: $serial)"
  elif [ $rc = 0 ] && serial_has "$serial" '^init: shutting down' && serial_has "$serial" '^init: devmgr stopped' \
      && ! serial_has "$serial" '^ERROR'; then record pass "$suite" shutdown
  else record fail "$suite" shutdown "$(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"; fi
}

# run_secrets <arch> <suite>: the machine's secrets are on no disk and in
# nothing the device manager can read of what it is lent: its memory, and
# the firmware's flash where the variable store is (other device registers
# are not read: reading one is an act). The review of 2026-11-26 (H3) and
# the two reviews of its fix: a key provisioned in the boot archive was a
# file on the boot disk; the firmware's runtime memory and its flash hold
# its copy of the variables; a seed of jitter alone must not make a secret
# that lasts. One machine boots four times on one UEFI variable store:
# 1. the machine's secret is made (the loader's, kept by the firmware for
#    its loader alone), and the remote service's key from it; the secret,
#    read from the store on the host, is nowhere in the boot disk's image,
#    and the device manager (its test-only find=) does not find bytes of a
#    program of the archive that is no driver (`hello`: what it would see
#    were it lent the archive again);
# 2. the key is the same (it lasts), and the device manager finds the
#    secret neither in what it is lent nor in the firmware's flash;
# 3. an archive that brings its own machine.secret: the loader drops it,
#    says so, and the key is still the machine's;
# 4. the variable's record set to runtime access (as a running system could
#    have set one): the loader replaces it, and the key changes.
# And a second machine with no source of randomness the loader trusts
# (entropy=accept): the loader says so, and keeps no secret.
run_secrets() {
  local arch=$1 suite=$2 log img img2 img3 serial rc dir rmt owner secret hello hex key1 key2 key3 key4 why="" code vars flash at name
  log=$(logfile "$suite" build.secrets)
  rmt=$(host_tool silica-remote "$log") || { record fail "$suite" secrets "the host's tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/secrets; rm -rf "$dir"; mkdir -p "$dir"
  owner=$("$rmt" keygen "$dir/owner.key") || { record fail "$suite" secrets "silica-remote keygen failed"; return 1; }
  printf '%s test-owner observe\n' "$owner" >"$dir/owners"
  hello=$(system_program "$arch" hello "$log") || { record fail "$suite" secrets "no hello program (log: $log)"; return 1; }
  hex=$(dd if="$hello" bs=1 skip=4096 count=32 status=none | od -An -tx1 -v | tr -d ' \n')
  # The firmware's flash on q35: code and variables, ending at 4 GiB.
  code=$(firmware_of "$arch" code) && vars=$(firmware_of "$arch" vars) || { record fail "$suite" secrets "no UEFI firmware for $arch"; return 1; }
  flash=$(printf "%x+%x" $(((1 << 32) - $(stat -Lc %s "$code") - $(stat -Lc %s "$vars"))) $(($(stat -Lc %s "$code") + $(stat -Lc %s "$vars"))))
  img=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks= devmgr.find=$hex") \
    || { record fail "$suite" secrets "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  # boot <n> <image> <variable store> [qemu.sh arguments]: one boot; its serial's path.
  boot() {
    local n=$1 image=$2 store=$3; shift 3
    serial=$(logfile "$suite" "secrets.$n")
    "$TOOLS/qemu.sh" --arch "$arch" --image "$image" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" --net user \
      --vars "$store" --until '^remote: listening on port' "$@" >"$serial.qemu" 2>&1
  }
  key_of() { tr -d '\r' <"$1" | sed -n 's/^remote: listening on port .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1; }
  # The variable's record in use in the store: the offset of its name (in
  # UCS-2; the record's header, 60 bytes, before it: state at 2, attributes
  # at 4), whose data follows it.
  name=$(printf 'SilicaMachineSecret' | sed 's/./&\\x00/g')'\x00\x00'
  record_of() {
    for at in $(LC_ALL=C grep -obUaP "$name" "$1" | cut -d: -f1); do
      [ "$(dd if="$1" bs=1 skip=$((at - 58)) count=1 status=none | od -An -tx1 | tr -d ' ')" = 3f ] && { echo "$at"; return 0; }
    done
    return 1
  }
  secret_of() { local at; at=$(record_of "$1") && dd if="$1" bs=1 skip=$((at + 40)) count=32 status=none | od -An -tx1 -v | tr -d ' \n'; }
  attrs_of() { local at; at=$(record_of "$1") && dd if="$1" bs=1 skip=$((at - 56)) count=1 status=none | od -An -tx1 | tr -d ' '; }
  on_disk() { LC_ALL=C grep -qaP "$(sed 's/../\\x&/g' <<<"$1")" "$2"; }
  found() { serial_has "$serial" "^devmgr: find: $1 is in what"; }
  told() { serial_has "$serial" "^devmgr: find: $1 is not in what"; }
  boot 1 "$img" "$dir/vars.fd"; rc=$?
  key1=$(key_of "$serial")
  if [ $rc != 0 ] || [ -z "$key1" ]; then why="the first boot's remote service did not listen with a key (exit status $rc; serial: $serial)"
  elif found "$hex"; then why="the device manager can read the boot archive's programs that are no driver: $(tr -d '\r' <"$serial" | grep -m1 -a '^devmgr: find:' | cut -c1-140) (serial: $serial)"
  elif ! told "$hex"; then why="the device manager did not say what it was lent (serial: $serial)"
  elif ! secret=$(secret_of "$dir/vars.fd") || [ ${#secret} != 64 ]; then why="the firmware's variable store holds no machine secret ($dir/vars.fd; serial: $serial)"
  elif [ "$(attrs_of "$dir/vars.fd")" != 03 ]; then why="the machine secret's variable is not non-volatile and boot-services-only (attributes $(attrs_of "$dir/vars.fd"); $dir/vars.fd)"
  elif on_disk "$secret" "$img"; then why="the machine's secret is on the boot disk ($img)"
  fi
  if [ -z "$why" ]; then
    img2=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks= devmgr.find=$secret devmgr.find_device=$flash") \
      || { record fail "$suite" secrets "image build failed: $(first_error "$log") (log: $log)"; return 1; }
    boot 2 "$img2" "$dir/vars.fd"; rc=$?
    key2=$(key_of "$serial")
    if [ $rc != 0 ] || [ -z "$key2" ]; then why="the second boot's remote service did not listen with a key (exit status $rc; serial: $serial)"
    elif [ "$key2" != "$key1" ]; then why="the machine's key did not last: $key1 at the first boot, $key2 at the second (serial: $serial)"
    elif found "$secret"; then why="the device manager can read the machine's secret: $(tr -d '\r' <"$serial" | grep -m1 -a "^devmgr: find: $secret is in" | cut -c1-200) (serial: $serial)"
    elif ! serial_has "$serial" "^devmgr: find: of the device memory at $flash, this program can read 0 pages"; then why="the device manager can read the firmware's flash, where the variable store is: $(tr -d '\r' <"$serial" | grep -m1 -a "^devmgr: find: of the device memory" | cut -c1-140) (serial: $serial)"
    elif ! told "$secret"; then why="the device manager did not say what it was lent (serial: $serial)"
    elif on_disk "$secret" "$img2"; then why="the machine's secret is on the boot disk ($img2)"
    elif serial_has "$serial" '^ERROR'; then why="$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140) (serial: $serial)"
    fi
  fi
  if [ -z "$why" ]; then
    head -c 32 /dev/urandom >"$dir/planted"
    img3=$(SYSTEM_FILES="remote.owners=$dir/owners machine.secret=$dir/planted" build_system_image "$arch" "$log" "checks=") \
      || { record fail "$suite" secrets "image build failed: $(first_error "$log") (log: $log)"; return 1; }
    boot 3 "$img3" "$dir/vars.fd"; rc=$?
    key3=$(key_of "$serial")
    if ! serial_has "$serial" "^WARNING: loader: the boot volume's archive has its own machine.secret, which is not used"; then why="the loader did not refuse the boot disk's machine.secret (exit status $rc; serial: $serial)"
    elif [ "$key3" != "$key1" ]; then why="a machine.secret on the boot disk changed the machine's key: $key1, then $key3 (serial: $serial)"
    fi
  fi
  if [ -z "$why" ]; then
    at=$(record_of "$dir/vars.fd") && printf '\007' | dd of="$dir/vars.fd" bs=1 seek=$((at - 56)) conv=notrunc status=none
    boot 4 "$img" "$dir/vars.fd"; rc=$?
    key4=$(key_of "$serial")
    if ! serial_has "$serial" "^loader: made this machine's secret"; then why="the loader kept a machine secret a running system could have set or read (runtime access; serial: $serial)"
    elif [ -z "$key4" ] || [ "$key4" = "$key1" ]; then why="the machine's key did not change with the secret the loader made anew: $key1, then $key4 (serial: $serial)"
    elif [ "$(attrs_of "$dir/vars.fd")" != 03 ]; then why="the replaced secret's variable is not non-volatile and boot-services-only (attributes $(attrs_of "$dir/vars.fd"))"
    fi
  fi
  if [ -z "$why" ]; then
    img=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks= entropy=accept") \
      || { record fail "$suite" secrets "image build failed: $(first_error "$log") (log: $log)"; return 1; }
    boot untrusted "$img" "$dir/vars-untrusted.fd" --cpu EPYC,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1,-rdrand,-rdseed; rc=$?
    if ! serial_has "$serial" "^WARNING: loader: no source of randomness the loader trusts: this machine's secret is not made to last"; then why="the loader did not say it keeps no secret made without a trusted source (exit status $rc; serial: $serial)"
    elif secret_of "$dir/vars-untrusted.fd" >/dev/null; then why="a secret made without a trusted source of randomness was kept for good ($dir/vars-untrusted.fd)"
    fi
  fi
  if [ -z "$why" ]; then record pass "$suite" secrets; else record fail "$suite" secrets "$why"; fi
}

# run_shutdown_flush <arch> <suite>: turning the machine off ends the disks'
# drivers in order (the review of 2026-11-25: every driver was destroyed where
# it stood, a power cut for the devices' write caches). With an NVMe
# controller beside the virtio boot disk, the power button is pressed: the
# device manager asks its block drivers to end; virtio-blk flushes its write
# cache; NVMe flushes and performs the controller's normal shutdown (CC.SHN,
# until CSTS.SHST says it is done). QEMU's own trace must show the
# controller's flush and shutdown; the drivers and the device manager must say
# they ended in order; the machine must turn off. The button is pressed while
# the NVMe driver is still coming up (its controller answers its first admin
# command 3 s late: `devmgr.inject=nvme:slow_start@1`): before 2026-11-26 the
# driver's bring-up took the device manager's request to end and dropped it,
# and the driver was ended where it stood, its cache never flushed (seen on a
# hosted runner, where bring-up is slower).
run_shutdown_flush_owner() { run_shutdown_flush "$1" "$2" owner; }
run_shutdown_flush() {
  local arch=$1 suite=$2 mode=${3:-power} name=shutdown_flush log img serial rc why=""
  local -a how=(--on '^inject: SlowStart committed$=system_powerdown')
  local cmdline="checks= devmgr.inject=nvme:slow_start@1"
  # The owner's way: `shutdown` typed at the shell. Either way the service
  # manager answers the call that asks for the shutdown at once and then
  # asks the device manager to end like any service with something to
  # finish: the device manager ends its drivers in order, answering its
  # clients meanwhile, and exits (`init: devmgr ended in order`). Before
  # 2026-11-27 the power button's way ended the drivers first and then waited
  # in its call to the service manager, answering nobody until it was
  # destroyed (a hosted runner: a client's call never answered); and a
  # driver touching memory its stopped client had lent it was taken for
  # its end before it flushed (`nvme ... did not end in order`).
  [ "$mode" = owner ] && name=shutdown_flush_owner how=(--console-port "$(logfile "$suite" shutdown_flush_owner).port" --port-type '^console: .* and the console port=shutdown\r') cmdline="checks="
  log=$(logfile "$suite" build.$name)
  img=$(build_system_image "$arch" "$log" "$cmdline") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  nvme_machine "" "$img"
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" "${NVME_MACHINE[@]}" \
    --trace pci_nvme_flush_ns --trace pci_nvme_mmio_shutdown_set \
    "${how[@]}" >"$serial.qemu" 2>&1
  rc=$?
  if [ $rc != 0 ] || ! serial_has "$serial" '^init: shutting down'; then why="the machine did not turn off in order (exit status $rc)"
  elif ! grep -q '^pci_nvme_flush_ns' "$serial.trace" 2>/dev/null; then why="the NVMe controller was never told to flush (QEMU trace: $serial.trace)"
  elif ! grep -q '^pci_nvme_mmio_shutdown_set' "$serial.trace" 2>/dev/null; then why="the NVMe controller was never shut down (CC.SHN; QEMU trace: $serial.trace)"
  elif ! serial_has "$serial" '^nvme: the controller shut down in order'; then why="the NVMe controller did not report its shutdown complete"
  elif [ "$(tr -d '\r' <"$serial" | grep -ac '^block: the driver ended in order, its write cache flushed')" -lt 2 ]; then why="the two disks' drivers did not both flush and end in order"
  elif [ "$(tr -d '\r' <"$serial" | grep -ac '^devmgr: .* ended in order')" -lt 2 ]; then why="the device manager did not see both disks' drivers end in order"
  elif serial_has "$serial" 'PeerGone'; then why="a service heard the device manager gone while it ran: $(tr -d '\r' <"$serial" | grep -m1 -a PeerGone | cut -c1-140)"
  elif ! serial_has "$serial" '^init: devmgr ended in order'; then why="the device manager was not asked to end, or did not end in order"
  elif serial_has "$serial" '^ERROR'; then why="$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140)"
  fi
  if [ -z "$why" ]; then record pass "$suite" "$name"; else record fail "$suite" "$name" "$why (serial: $serial)"; fi
}

# run_rogue_end <arch> <suite>: a disk driver that keeps faulting once it is
# asked to end does not hold the device manager past its time for ending
# drivers. The disk is driven by the hostile driver with `end_faults`: it
# waits until it is asked to end, then reads a page a peer took back, a new
# one each time, for ever (each fault answered with a page of zeros, as for
# any driver whose client went). The power button is pressed once it waits;
# the device manager must end it where it stands after its time
# (END_NS: "did not end within ... ended where it stood"), end in order
# itself, and the machine must turn off. Before 2026-11-27 each answered
# fault kept the device manager's wait going past its deadline, until the
# service manager gave up on it and ended it where it stood.
run_rogue_end() {
  local arch=$1 suite=$2 log img serial rc why=""
  log=$(logfile "$suite" build.rogue_end)
  img=$(SYSTEM_DRIVERS="pci 1af4:1042 virtio-rogue" build_system_image "$arch" "$log" "checks= devmgr.inject=virtio-rogue:end_faults@1") ||
    { record fail "$suite" rogue_end "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" rogue_end)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --on '^virtio-rogue: waiting to be asked to end$=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  if [ $rc != 0 ] || ! serial_has "$serial" '^init: shutting down'; then why="the machine did not turn off in order (exit status $rc)"
  elif ! serial_has "$serial" '^virtio-rogue: asked to end; reading pages'; then why="the hostile driver was never asked to end"
  elif ! serial_has "$serial" -E '^devmgr: virtio-rogue did not end within [0-9]+ ms; ended where it stood$'; then why="the device manager did not end the faulting driver on its time"
  elif ! serial_has "$serial" '^init: devmgr ended in order'; then why="the device manager did not end in order: $(tr -d '\r' <"$serial" | grep -m1 -a '^init: devmgr' | cut -c1-120)"
  fi
  if [ -z "$why" ]; then record pass "$suite" rogue_end; else record fail "$suite" rogue_end "$why (serial: $serial)"; fi
}

# run_rogue_service_end <arch> <suite>: a service that keeps faulting once
# it is asked to end does not hold the service manager past its time for a
# service's end, nor the machine's shutdown with it. endhog is started from
# the console; once it waits, the power button is pressed: the service
# manager asks every service to end, endhog cycles through more revoked
# pages than the parent can keep mapped (each fault answered with a page
# of zeros), and the service manager must end it where it stands after its
# time (END_WAIT: "did not end within ... ended where it stands") and turn
# the machine off. Before, each answered fault was a message waiting, which
# the kernel gives even after a wait's deadline, so the wait never reached
# its deadline and the machine never turned off.
run_rogue_service_end() {
  local arch=$1 suite=$2 log img serial rc why=""
  log=$(logfile "$suite" build.rogue_service_end)
  img=$(build_system_image "$arch" "$log" "checks=") ||
    { record fail "$suite" rogue_service_end "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" rogue_service_end)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on --type '^init: the system is up=start endhog\n' --on '^endhog: waiting to be asked to end$=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  if ! serial_has "$serial" '^endhog: asked to end; reading pages'; then why="endhog was never asked to end"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^init: shutting down'; then why="the machine did not turn off in order (exit status $rc)"
  elif ! serial_has "$serial" -E '^init: endhog did not end within [0-9]+ s; it is ended where it stands$'; then why="the service manager did not end the faulting service on its time"
  fi
  if [ -z "$why" ]; then record pass "$suite" rogue_service_end; else record fail "$suite" rogue_service_end "$why (serial: $serial)"; fi
}

# run_server_image <arch> <suite>: the minimal server image (build_server_image)
# holds what a server runs and nothing that tests it (the 2026-11-24 audit:
# every image carried the checks, the test programs and a hostile driver,
# any of which a service-manager holder could start). Its archive must hold
# exactly init, the services that start at boot and the drivers; booted with
# a network, it must come up on it, run no check, and turn off in order when
# the power button is pressed.
#
# And it holds no test hook (the audit again: the kernel panicked on
# `panic=test`, the loader and kernel wrote a debug port on `exit=port`,
# whatever the image). Every piece of it is built without the `harness`
# feature (lib/build.sh), which is checked two ways:
# - HOOK_WORDS: text only a hook's code holds. None may occur in any file the
#   image is made of.
# - HOOK_CMDLINE: words that make a test image fail on purpose, put on this
#   image's command line. It must come up and turn off as without them. Only
#   words whose obeying fails this test belong here (never one that would
#   make a broken image pass, as `checks=` would).
# A package that gains a hook adds its words to both.
HOOK_WORDS=('panic=' 'exit=port' 'exit=semihosting' 'BENCH DONE' 'inject: ' 'is off, as the command line asks' 'which no service is declared for' 'every driver started here is trusted with all of memory' 'devmgr: find: ' 'a hostile delegator')
# The kernel's panic word, and the device manager's: a fault for the
# network driver to commit on purpose and another program in that driver's
# place, each as a bare word and as the device manager's own option (the
# 2026-11-24 audit: production drivers obeyed fault-injection hooks from the
# boot string, and `driver=` gave any program in the archive a device's
# authority).
# And the words that configure a service from the line (the 2026-11-26
# review, H2: nothing signs the line, and a test image's init alone gives a
# service its `<service>.<word>` words or keeps one `off=`): the network
# stack kept off, or given an address, router, name server and time server
# on a network that is not there, keeps the machine off the network.
HOOK_SERVICES='devmgr.inject=virtio-net:reset@1 devmgr.driver=1af4:1041=logd off=netd netd.address=10.9.9.9/24 netd.router=10.9.9.1 netd.dns=10.9.9.53 netd.ntp=10.9.9.123 partitions.hostile_delegate=1'
HOOK_CMDLINE="panic=test inject=virtio-net:reset@1 driver=1af4:1041=logd $HOOK_SERVICES"
run_server_image() {
  local arch=$1 suite=$2 log img serial rc sys want got extra w f
  log=$(logfile "$suite" build.server_image)
  img=$(build_server_image "$arch" "$log" "$HOOK_CMDLINE") || { record fail "$suite" server_image "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  for w in "${HOOK_WORDS[@]}"; do
    while read -r f; do
      if grep -qaF -e "$w" "$f"; then record fail "$suite" server_image "a test hook is in the server image: '$w' occurs in its ${f##*/}"; return 1; fi
    done <"$img.packed"
  done
  sys=${img%/*}
  want=$( { echo root; echo drivers; echo services; grep -vx init "$img.programs"; } | LC_ALL=C sort -u)
  got=$(LC_ALL=C sort -u "$img.entries")
  extra=$(comm -13 <(echo "$want") <(echo "$got") | tr '\n' ' ')
  if [ "$want" != "$got" ]; then
    record fail "$suite" server_image "the server image's archive is not init, the boot services and the drivers: extra [${extra}] missing [$(comm -23 <(echo "$want") <(echo "$got") | tr '\n' ' ')]"; return 1
  fi
  if grep -qE '^(systest|stress|virtio-rogue|hello|blkcheck|svcload|httpd)$' <<<"$got" || grep -q 'start=check:' "$img.services"; then
    record fail "$suite" server_image "a test program or check service is in the server image"; return 1
  fi
  # No debug-exit device: this image knows of none, and turns the machine off itself.
  serial=$(logfile "$suite" server_image)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" --net user --no-exit-device \
    --on '^netd: the router 10\.0\.2\.2 answers a ping=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  if serial_has "$serial" '^inject: '; then
    record fail "$suite" server_image "a driver of the server image armed a fault the boot command line named: $(tr -d '\r' <"$serial" | grep -m1 -a '^inject: ' | cut -c1-100) (serial: $serial)"
  elif ! serial_has "$serial" '^devmgr: [0-9a-f:.]* 1af4:1041 .*: virtio-net$'; then
    record fail "$suite" server_image "the boot command line chose the network card's driver: $(tr -d '\r' <"$serial" | grep -m1 -a '^devmgr: [0-9a-f:.]* 1af4:1041 ' | cut -c1-120) (serial: $serial)"
  elif [ $rc != 0 ] || ! serial_has "$serial" '^netd: the router 10\.0\.2\.2 answers a ping' || ! serial_has "$serial" '^init: shutting down'; then
    record fail "$suite" server_image "it did not come up on the network and turn off in order: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"
  elif serial_has "$serial" '^init: hello|passed$'; then record fail "$suite" server_image "a check ran on the server image (serial: $serial)"
  elif ! serial_has "$serial" -Fx "init: the boot command line configures no service on this image; not obeyed: $HOOK_SERVICES"; then
    record fail "$suite" server_image "the service manager did not say it obeyed none of the line's words for services (serial: $serial)"
  elif serial_has "$serial" '^ERROR'; then record fail "$suite" server_image "$(tr -d '\r' <"$serial" | grep -m1 -a '^ERROR' | cut -c1-140) (serial: $serial)"
  else record pass "$suite" server_image; fi
}

# run_server_unconfined <arch> <suite>: the server image on a machine without
# an IOMMU starts no driver that does DMA: one would be trusted with all of
# memory, and a machine's image refuses a promise of confinement it cannot
# keep by name (spec/SPEC.md section 1, invariant 7; the 2026-11-26 review,
# N5: it said so and started them). Whether a device is confined is the
# kernel's to say, device by device (the device manager attaches it to no
# address space: `Unsupported` where no IOMMU unit it drives covers it). The
# device manager must say it starts no driver that does DMA and refuse the
# disk's and the network card's by name; a driver that declares it does no
# DMA (the watchdog's, `dma = false`) still starts, its device without bus
# mastering, so the machine is still watched; and the machine must turn off
# in order on the power button. (A test image on the same machine runs them
# all unconfined and says so: `unconfined`.)
run_server_unconfined() {
  local arch=$1 suite=$2 log img serial rc text bad=""
  log=$(logfile "$suite" build.server_unconfined)
  # Exercise the remaining devmgr options on this boot so both command lines
  # fit in the 256 bytes the kernel gives init.
  local probes='devmgr.find=ff devmgr.find_device=0+0'
  img=$(build_server_image "$arch" "$log" "$probes") || { record fail "$suite" server_unconfined "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" server_unconfined)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --no-exit-device --no-iommu \
    --device i6300esb --trace pci_cfg_write --on '^devmgr: the power button is armed$=system_powerdown' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  grep -Fxq "init: the boot command line configures no service on this image; not obeyed: $probes" <<<"$text" ||
    bad="init did not report both devmgr probe options as refused"
  if grep -q '^devmgr: find:' <<<"$text"; then bad="the production device manager ran the probe"; fi
  local refused='is not driven: its DMA cannot be confined on this machine, and only a test image trusts a driver with all of memory'
  grep -qx 'devmgr: this machine cannot confine DMA: no driver that does DMA is started (only a test image runs one unconfined)' <<<"$text" ||
    bad="the device manager did not say it starts no driver it cannot confine"
  [ -n "$bad" ] || [ "$(grep -cx "ERROR: devmgr: [0-9a-f:.]* $refused" <<<"$text")" -ge 2 ] ||
    bad="the disk's and the network card's drivers were not both refused by name"
  [ -n "$bad" ] || ! grep -qE '^(virtio-blk|virtio-net|e1000e|nvme): ' <<<"$text" || bad="a driver came up unconfined: $(grep -m1 -E '^(virtio-blk|virtio-net|e1000e|nvme): ' <<<"$text" | cut -c1-120)"
  [ -n "$bad" ] || grep -q '^watchdog-esb: a watchdog resets this machine' <<<"$text" || bad="the watchdog's driver, which does no DMA, did not start"
  # A refused device keeps no bus mastering the firmware left on (it booted
  # from the disk): the device manager's last write to each one's command
  # register, as the device saw it, has bus mastering (bit 2) off.
  local a last
  for a in $(sed -n "s/^ERROR: devmgr: \([0-9a-f:.]*\) $refused\$/\1/p" <<<"$text"); do
    [ -n "$bad" ] && break
    last=$(grep -a "^pci_cfg_write .* ${a#0000:} @0x4 <- " "$serial.trace" 2>/dev/null | tail -1 | sed 's/.*<- //')
    if [ -z "$last" ]; then bad="$a was refused and its bus mastering left as the firmware left it (never written; QEMU trace: $serial.trace)"
    elif [ $((last & 4)) != 0 ]; then bad="$a was refused and left with bus mastering on (its command register last written $last; QEMU trace: $serial.trace)"; fi
  done
  [ -n "$bad" ] || { [ $rc = 0 ] && grep -q '^init: shutting down' <<<"$text"; } || bad="the machine did not turn off in order (exit status $rc)"
  if [ -z "$bad" ]; then record pass "$suite" server_unconfined
  else record fail "$suite" server_unconfined "$bad (serial: $serial)"; fi
}

# run_console <arch> <suite>: someone at the machine. It boots with a
# display and a keyboard (virtio, behind the IOMMU) and no checks; the host
# types on the keyboard: `services`, `devices`, then restarts the keyboard's
# driver and the display's from the shell (each time waiting for the
# console to say it found the new one), types `echo back`, takes a picture
# of the screen and types `shutdown`. The shell's answers must name the
# console and both drivers, the screen must hold the same lines (one row
# of text per line, the first as wide as the banner, nothing below:
# everything from before the display's driver was replaced is back), and
# the machine must turn itself off. The console draws before it echoes, so
# a line on the serial line is on the screen.
run_console() {
  local arch=$1 suite=$2 log img serial rc shot text bad lines
  log=$(logfile "$suite" build.console)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" console "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" console)
  shot=$(cd "$(dirname "$serial")" && pwd)/console.ppm
  rm -f "$shot"
  # The machine: 00:01.0 the disk, 00:02.0 the display, 00:03.0 the keyboard.
  # (Another program's line may fall between a prompt and what is typed:
  # the prompt is shown again below it, so the command still reads whole.)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --no-exit-device \
    --device VGA --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^silica> $=log console\n' --type '^  silica> log console$=services\n' \
    --type '^  shell +running=caps console\n' --type '^  thread .* on processor=log devmgr\n' --type '^  devmgr: 00:01\.0 =caps 00:01.0\n' \
    --type '^process virtio-blk@00:01\.0: [0-9]+ capabilities, [0-9]+ threads$=trace\n' \
    --type '^           seen by this client +[0-9]+ ns$=devices\n' \
    --type '^  00:03\.0 input +virtio-input$=restart-driver 0001:00:03.0\n' \
    --type '^restart-driver: 0001:00:03\.0: Error\(NoSuchDevice\)$=restart-driver 00:03.0\n' \
    --type "^console: the keyboard's driver ended; reading its successor\$=restart-driver 0000:00:02.0\n" \
    --type "^console: the display's driver ended; showing on its successor\$=echo back\n" \
    --on "^back\$=screendump $shot" --type '^back$=log devmgr/fbdisplay@00:02.0\n' \
    --type '^  fbdisplay: [0-9]+x[0-9]+, =shutdown\n' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  bad=""
  [ $rc = 0 ] || bad="the machine was not turned off (exit status $rc)"
  for want in '^console: on the display and the serial line, reading the keyboard$' '^silica> services$' '^  console +running +failures 0  silica\.console\.Terminal$' \
              '^silica> log console$' '^  silica> log console$' '^silica> caps console$' '^process console: [0-9]+ capabilities, 1 threads$' '^  slot [0-9]+: Endpoint rights ' \
              '^silica> log devmgr$' '^  devmgr: 00:01\.0 1af4:1042 class 01\.00\.00' \
              '^silica> caps 00:01\.0$' '^process virtio-blk@00:01\.0: [0-9]+ capabilities, [0-9]+ threads$' \
              '^silica> trace$' '^  partition 0x800 \(EFI System\) opened through the block server' '^           taken by the driver +[0-9]+ ns$' \
              '^silica> devices$' '^  00:02\.0 display +fbdisplay$' '^  00:03\.0 input +virtio-input$' \
              '^restart-driver: 0001:00:03\.0: Error\(NoSuchDevice\)$' '^restart-driver: 00:03\.0: done$' \
              '^restart-driver: 0000:00:02\.0: done$' '^back$' '^silica> log devmgr/fbdisplay@00:02\.0$' \
              '^silica> shutdown$' '^init: shutting down'; do
    [ -n "$bad" ] || grep -qE "$want" <<<"$text" || bad="the serial log has no line matching: $want"
  done
  # A driver's log is one source across its restarts: the display's has
  # what both its drivers said, read in the shell (indented).
  [ -n "$bad" ] || [ "$(grep -cE '^  fbdisplay: [0-9]+x[0-9]+, ' <<<"$text")" = 2 ] ||
    bad="the display drivers' log, read in the shell, does not hold both drivers' first line: $(grep -E 'fbdisplay: [0-9]+x' <<<"$text" | tr '\n' '|')"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  # The picture (screen rows): the screen holds the shell's lines from the
  # banner to "back" (the serial line has the other programs' lines among
  # them, and a prompt they cut short shown again after them, so the line
  # it was cut from is one the screen lacks), maybe the next prompt.
  lines=$(sed -n '/^Silica\. Type help/,/^back$/p' <<<"$text" | grep -cvE '^((devmgr|virtio-input|fbdisplay|console|kernel|init|partitions|logd): |silica> $)')
  local screen
  if [ -z "$bad" ]; then
    if ! screen=$(host_tool screen "$log"); then bad="the screen check did not build: $(first_error "$log") (log: $log)"
    elif ! bad=$("$screen" rows "$shot" "$lines"); then bad=${bad:-the screen check failed with no reason}
    fi
  fi
  if [ -z "$bad" ]; then record pass "$suite" console
  else record fail "$suite" console "$bad (serial: $serial)"; fi
}

# run_typeahead <arch> <suite>: keys typed before the console has attached
# to the keyboard are not lost. The command is typed the moment the
# keyboard's driver says it is up, before the console can have connected
# (in CI the first key of a command typed then was lost, 2026-11-23: the
# driver dropped keys while it had no client); the shell must run it whole.
# The window is the guest's time from the driver's start to the console's
# connection against the harness's first key (it polls the serial log and
# types through the monitor): on a slow host, as the CI runner where it
# was seen, the keys land in it; on the reference host the console is
# there first, under KVM and under emulation alike, and the old driver
# passed 7 of 7 here. It is not a deterministic guard there.
run_typeahead() {
  local arch=$1 suite=$2 log img serial rc text bad=""
  log=$(logfile "$suite" build.typeahead)
  img=$(build_system_image "$arch" "$log" "checks=") || { record fail "$suite" typeahead "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" typeahead)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --no-exit-device \
    --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^virtio-input: =echo early\n' --type '^early$=shutdown\n' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  [ $rc = 0 ] || bad="the machine was not turned off (exit status $rc): $(grep -m1 '^ERROR' "$serial.qemu" | cut -c1-140)"
  [ -n "$bad" ] || grep -qx 'early' <<<"$text" || bad="the command typed before the console attached did not run whole: $(grep -E 'silica> .*(echo|cho|ho|early)' <<<"$text" | head -2 | tr '\n' '|')"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" typeahead
  else record fail "$suite" typeahead "$bad (serial: $serial)"; fi
}

# run_power <arch> <suite>: the machine is turned off, and reset, by the
# system itself. The system image boots without the harness's exit device,
# so nothing ends the emulator but the guest turning the machine off (ACPI
# S5) or resetting it (the FADT's reset register; -no-reboot ends the
# emulator on a reset). A reset that failed would say so on the console and
# turn the machine off instead: no ERROR line may appear.
run_power() {
  local arch=$1 suite=$2 log img serial rc name halt
  for name in power_off power_reset; do
    halt=""; [ $name = power_reset ] && halt=" halt=reboot"
    log=$(logfile "$suite" "build.$name")
    img=$(build_system_image "$arch" "$log" "checks=block$halt") || { record fail "$suite" $name "image build failed: $(first_error "$log") (log: $log)"; continue; }
    serial=$(logfile "$suite" $name)
    "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --timeout "${SILICA_QEMU_TIMEOUT:-60}" --no-exit-device >"$serial.qemu" 2>&1
    rc=$?
    # Which condition failed, said: on 2026-11-23 CI failed power_reset with
    # nothing to say (status 0, and the uploaded serial log passed every
    # condition when read again).
    local why=""
    if [ $rc != 0 ]; then why="the machine did not turn itself off (exit status $rc)"
    elif ! grep -aExq $'BOOT OK\r?' "$serial"; then why="no BOOT OK line when the emulator had ended ($(wc -c <"$serial") bytes of serial; last: $(tr -d '\r' <"$serial" | grep -a . | tail -1 | cut -c1-80))"
    elif grep -aq '^ERROR' "$serial"; then why="$(grep -am1 '^ERROR' "$serial" | tr -d '\r' | cut -c1-140)"
    fi
    if [ -z "$why" ]; then record pass "$suite" $name
    else record fail "$suite" $name "$why (serial: $serial)"; fi
  done
}

# run_rogue <arch> <suite>: what a driver cannot do. The system image boots
# with a hostile driver in place of the disk's (its image is built with the
# line `pci <ids> virtio-rogue` first in its drivers list, SYSTEM_DRIVERS:
# which program gets a device is the checked archive's to say, never the
# boot command line's), on the machine with an IOMMU. One result per check: the driver's own `TEST
# <name> PASS` lines, and three it cannot see for itself, taken from who
# enforces them: the kernel's line for each access and each interrupt
# message the IOMMU refused, and
# the device manager's line for the fault on writing configuration space.
# The system must have come up (BOOT OK) and nothing may have failed.
run_rogue() {
  rogue_on "$1" "$2" "" 1af4:1042 '00:01\.0'
}

# run_rogue_tcg <arch> <suite>: the hostile disk driver again under QEMU's
# emulated processor, where its device's forged interrupt message (one
# naming the I/O APIC's remapping entry) takes the device's ordinary path
# and the IOMMU must refuse it as from the wrong device: under KVM, QEMU's
# virtio-pci asserts on that refusal instead (hw/pci/msix.c), so that run
# does not try it.
run_rogue_tcg() {
  rogue_on "$1" "$2" _tcg 1af4:1042 '00:01\.0' --cpu max
}

# run_rogue_amd <arch> <suite>: the hostile disk driver on the machine with
# AMD's IOMMU. run_rogue_amd_msi: with one that has no x2APIC support (as in
# processors before Zen 2), which reports what it refused by a message
# interrupt set in its own PCI function.
run_rogue_amd() {
  rogue_on "$1" "$2" _amd 1af4:1042 '00:01\.0' --cpu max --iommu amd --trace amdvi_page_fault --trace amdvi_ir_target_abort
}
run_rogue_amd_msi() {
  rogue_on "$1" "$2" _amd_msi 1af4:1042 '00:01\.0' --cpu max --iommu amd,xtsup=off --trace amdvi_page_fault --trace amdvi_ir_target_abort
}

# run_rogue_smmuv3 <arch> <suite>: the same on the Arm machine with an SMMU.
run_rogue_smmuv3() {
  rogue_on "$1" "$2" _smmuv3 1af4:1042 '00:01\.0' --iommu smmuv3 --trace gicv3_its_ite_read
}

# run_installed <arch> <suite>: an installed disk (`silica-image
# --installed`: the loader alone on its ESP, the system in slot 0 of two, a
# boot state, an empty data partition) boots alone, without its files on
# any volume: the loader reads the state and boots slot 0 as its signature
# says, the slots service finds the disk the loader names when the system
# comes up, and the data partition gets its volume.
run_installed() {
  local arch=$1 suite=$2 log img serial text bad="" name=installed
  log=$(logfile "$suite" "build.$name")
  img=$(SYSTEM_IMAGE_ARGS="--installed" build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  boot_until "$serial" 60 '^slots: the system came up on slot 0' '^fsd: volume mounted' -- --arch "$arch" --image "$img" --smp 2 \
    || bad="the system never came up with its volume: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|fsd: |loader: |slots: )' | cut -c1-140)"
  text=$(tr -d '\r' <"$serial")
  [ -n "$bad" ] || grep -qx 'loader: booting slot 0' <<<"$text" || bad="the loader did not say it boots slot 0"
  [ -n "$bad" ] || grep -qE '^slots: slot 0 of disk 0x[0-9a-f]+ runs, of epoch 0$' <<<"$text" || bad="the slots service did not find the disk booted from"
  [ -n "$bad" ] || grep -q '^init: the system is up' <<<"$text" || bad="init did not say the system came up"
  [ -n "$bad" ] || grep -q '^fsd: new volume on partition' <<<"$text" || bad="the data partition was not given a volume"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$bad (serial: $serial)"; fi
}

# boot_until <serial> <seconds> <regex>... -- <qemu.sh arguments>: boot the
# machine and stop it once every regex has a line on the serial console, or
# after <seconds>, or when it stops by itself. Status 0 when every one was
# seen.
boot_until() {
  local serial=$1 secs=$2 qemu k r all; shift 2
  local want=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do want+=("$1"); shift; done
  shift
  "$TOOLS/qemu.sh" --serial "$serial" --timeout "$((secs + 30))" "$@" >"$serial.qemu" 2>&1 &
  qemu=$!
  for k in $(seq $((secs * 10))); do
    all=1
    for r in "${want[@]}"; do serial_has "$serial" -E "$r" || { all=0; break; }; done
    [ $all = 1 ] && break
    kill -0 $qemu 2>/dev/null || break
    sleep 0.1
  done
  kill $qemu 2>/dev/null; wait $qemu 2>/dev/null
  [ $all = 1 ]
}

# run_install <arch> <suite>: the shell's `install` makes a blank disk an
# installed disk of the running system (`silica.system.Slots`' `install`:
# the loader's partition and the running slot copied, a boot state, an
# empty data partition, the table last), and that disk then boots alone:
# slot 0, and a new volume on its data partition. Refused first: the disk
# the system runs from, and, once installed, the same disk again without
# `erase` (it holds something now).
run_install() {
  local arch=$1 suite=$2 name=install log img serial dir blank text bad=""
  log=$(logfile "$suite" build.$name)
  img=$(SYSTEM_IMAGE_ARGS="--installed" build_system_image "$arch" "$log" "checks=") || { record fail "$suite" $name "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/$name; rm -rf "$dir"; mkdir -p "$dir"
  blank=$dir/blank.img; truncate -s 1G "$blank" || { record fail "$suite" $name "cannot make a blank disk"; return 1; }
  serial=$(logfile "$suite" $name)
  boot_until "$serial" 120 '^install: disk 0x10 is not there, is this system' -- --arch "$arch" --image "$img" --smp 2 --disk "$blank" --no-exit-device \
    --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
    --type '^slots: the system came up on slot 0=install\n' \
    --type '^install <disk> \[erase\]: the disks are=install 0x8\n' \
    --type '^install: disk 0x8 is not there=install 0x10\n' \
    --type '^install: disk 0x10 is an installed disk=install 0x10\n' \
    || bad="the install did not go as typed: $(tr -d '\r' <"$serial" | grep -aE '^(ERROR|install|slots: )' | tail -1 | cut -c1-140)"
  text=$(tr -d '\r\0' <"$serial")
  [ -n "$bad" ] || grep -q '^install: disk 0x10 is an installed disk of this system' <<<"$text" || bad="disk 0x10 was not installed"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then
    serial=$(logfile "$suite" $name.boot)
    # Leave the install medium ($img) attached alongside the newly installed disk ($blank):
    # both carry a Silica data partition, and fsd must mount the booted disk's by GPT GUID.
    boot_until "$serial" 60 '^slots: the system came up on slot 0' '^fsd: volume mounted' -- --arch "$arch" --image "$blank" --disk "$img" --smp 2 \
      || bad="the installed disk did not boot with the install medium attached: $(tr -d '\r' <"$serial" | grep -aE '^(ERROR|loader: |slots: |fsd: )' | tail -1 | cut -c1-140)"
    text=$(tr -d '\r\0' <"$serial")
    [ -n "$bad" ] || grep -qx 'loader: booting slot 0' <<<"$text" || bad="the installed disk's loader did not boot slot 0"
    [ -n "$bad" ] || grep -q '^fsd: new volume on partition' <<<"$text" || bad="the installed disk's data partition was not given a volume"
    if [ -z "$bad" ]; then
      local booted_disk part_id
      booted_disk=$(sed -n 's/^slots: slot 0 of disk 0x\([0-9a-f]\+\) runs.*/\1/p' <<<"$text" | head -1)
      part_id=$(sed -n 's/^fsd: new volume on partition 0x\([0-9a-f]\+\).*/\1/p' <<<"$text" | head -1)
      if [ -z "$booted_disk" ] || [ -z "$part_id" ] || [ $(( 0x$part_id >> 8 )) -ne $(( 0x$booted_disk )) ]; then
        bad="fsd mounted partition 0x${part_id:-?} instead of booted disk 0x${booted_disk:-?}"
      fi
    fi
    [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  fi
  if [ -z "$bad" ]; then record pass "$suite" $name
  else record fail "$suite" $name "$bad (serial: $serial)"; fi
}

# run_installed_rollback <arch> <suite>: a slot on trial that never becomes
# the system gives the machine back the one before, with nobody watching
# and no clock read. installed_corrupt_trial: the slot on trial is damaged
# on the disk (a byte of its kernel image), as after the update was written:
# the loader refuses it once and boots slot 0, which says the trial is over.
# installed_never_up: the slot on trial verifies, but never comes up (its
# command line keeps the slots service from ending the trial, `slots.never_up`,
# and resets the machine after its checks): booted on trial for its boots
# (`silica_formats::slots::TRIES`), then given up on, and slot 0 boots.
run_installed_rollback() {
  local arch=$1 suite=$2 log dir img serial text bad name
  log=$(logfile "$suite" build.installed_rollback)
  dir=${UNIT_DIR:-$RUN}/installed_rollback; rm -rf "$dir"; mkdir -p "$dir"
  if ! SYSTEM_IMAGE_ARGS="--installed --slot-out $dir/never.slot" build_system_image "$arch" "$log" "checks=programs halt=reboot slots.never_up" >/dev/null; then
    record fail "$suite" installed_corrupt_trial "image build failed: $(first_error "$log") (log: $log)"
    record fail "$suite" installed_never_up "image build failed (log: $log)"
    return 1
  fi
  cp "$dir/never.slot" "$dir/damaged.slot" && printf '\377' | dd of="$dir/damaged.slot" bs=1 seek=20000 conv=notrunc status=none
  for name in installed_corrupt_trial installed_never_up; do
    bad=""
    local second=$dir/never.slot; [ $name = installed_corrupt_trial ] && second=$dir/damaged.slot
    img=$(SYSTEM_IMAGE_ARGS="--installed --second-slot $second --trial" build_system_image "$arch" "$log" "checks=") \
      || { record fail "$suite" $name "image build failed: $(first_error "$log") (log: $log)"; continue; }
    serial=$(logfile "$suite" $name)
    boot_until "$serial" 120 '^slots: the system came up on slot 0' -- --arch "$arch" --image "$img" --smp 2 --reboot --no-exit-device \
      || bad="slot 0 never came up: $(tr -d '\r' <"$serial" | grep -aE '^(ERROR|loader: |slots: )' | tail -1 | cut -c1-140)"
    text=$(tr -d '\r\0' <"$serial")
    if [ $name = installed_corrupt_trial ]; then
      [ -n "$bad" ] || grep -qx 'loader: booting slot 1 (on trial)' <<<"$text" || bad="the loader did not try slot 1"
      [ -n "$bad" ] || grep -qx 'ERROR: loader: slot 1 is refused: the kernel image is not the one that was signed' <<<"$text" || bad="the loader did not refuse the damaged slot: $(grep -m1 'slot 1' <<<"$text")"
      [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$(grep -v '^ERROR: loader: slot 1 is refused' <<<"$text")" || bad="$(grep -v '^ERROR: loader: slot 1 is refused' <<<"$text" | grep -m1 '^ERROR' | cut -c1-140)"
    else
      [ -n "$bad" ] || [ "$(grep -cx 'loader: booting slot 1 (on trial)' <<<"$text")" = 2 ] || bad="slot 1 was not booted on trial twice: $(grep -cx 'loader: booting slot 1 (on trial)' <<<"$text") times"
      [ -n "$bad" ] || grep -qx 'loader: slot 1 never said its system came up: its trial is over' <<<"$text" || bad="the loader did not give up on slot 1"
      [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
    fi
    [ -n "$bad" ] || [ "$(grep -cx 'loader: booting slot 0' <<<"$text")" = 1 ] || bad="slot 0 was not booted once, after the trial"
    if [ -z "$bad" ]; then record pass "$suite" $name
    else record fail "$suite" $name "$bad (serial: $serial)"; fi
  done
}

# run_system_update <arch> <suite>: a new system, sent by an owner from
# another machine (`silica-remote update-system`), is written into the slot
# that does not run, booted on trial, and kept when it comes up; the one
# before is put back the same way (`revert-system`). Refused: a slot image
# changed after it was signed (a byte of its kernel image), and an owner
# whose line does not give `system`.
run_system_update() {
  local arch=$1 suite=$2 name=system_update log dir rmt owner watcher img serial port qemu machine out why="" k
  log=$(logfile "$suite" build.$name)
  rmt=$(host_tool silica-remote "$log") || { record fail "$suite" $name "the host's tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/$name; rm -rf "$dir"; mkdir -p "$dir"
  owner=$("$rmt" keygen "$dir/owner.key") && watcher=$("$rmt" keygen "$dir/watcher.key") || { record fail "$suite" $name "silica-remote keygen failed"; return 1; }
  printf '%s owner observe+power+system\n%s watcher observe\n' "$owner" "$watcher" >"$dir/owners"
  # The new system: this one with another command line.
  SYSTEM_FILES="remote.owners=$dir/owners" SYSTEM_IMAGE_ARGS="--installed --slot-out $dir/new.slot" build_system_image "$arch" "$log" "checks= slots.new" >/dev/null \
    && img=$(SYSTEM_FILES="remote.owners=$dir/owners" SYSTEM_IMAGE_ARGS="--installed" build_system_image "$arch" "$log" "checks=") \
    || { record fail "$suite" $name "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  cp "$dir/new.slot" "$dir/changed.slot" && printf '\377' | dd of="$dir/changed.slot" bs=1 seek=20000 conv=notrunc status=none
  serial=$(logfile "$suite" $name)
  port=$(host_ports 1) || { record fail "$suite" $name "no free host port below the ephemeral range"; return 1; }
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-300}" \
    --net "user:$port-22" --reboot --no-exit-device >"$serial.qemu" 2>&1 &
  qemu=$!
  until_seen() { local k; for k in $(seq 600); do [ "$(tr -d "\r" 2>/dev/null <"$serial" | grep -acE "$1")" -ge "${2:-1}" ] && return 0; kill -0 $qemu 2>/dev/null || return 1; sleep 0.1; done; return 1; }
  step() { [ -n "$why" ] || why=$1; }
  R() { "$rmt" -i "$dir/$1.key" -m "$machine" "127.0.0.1:$port" "${@:2}" 2>&1; }
  until_seen '^remote: listening on port 22' || step "the remote service never listened"
  machine=$(tr -d '\r' <"$serial" | sed -n 's/^remote: listening on port 22 .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1)
  [ -n "$machine" ] || step "the remote service did not say this machine's key"
  if [ -z "$why" ]; then
    until_seen '^slots: the system came up on slot 0' || step "slot 0 never came up"
    out=$(R owner system); printf '%s\n' "$out" >"$dir/system.1"
    grep -qE '^slot 0: epoch 0, .* runs, active$' <<<"$out" && grep -qE '^slot 1: no system' <<<"$out" || step "system did not show slot 0 running and slot 1 empty: $(tr '\n' '|' <<<"$out")"
    out=$(R watcher update-system "$dir/new.slot") && step "an owner without system sent a new system: $out"
    out=$(R owner update-system "$dir/changed.slot") && step "a slot image changed after it was signed was taken: $out"
    grep -q 'Unsigned' <<<"$out" || step "a changed slot image was not refused as unsigned: $out"
    out=$(R owner update-system "$dir/new.slot") || step "update-system failed: $out"
    out=$(R owner system); printf '%s\n' "$out" >"$dir/system.2"
    grep -qE '^slot 1: epoch 0, .* on trial, 2 boots left$' <<<"$out" || step "system did not show slot 1 on trial: $(tr '\n' '|' <<<"$out")"
    R owner reboot >/dev/null
    until_seen '^loader: booting slot 1 \(on trial\)' || step "the loader did not boot slot 1 on trial"
    until_seen '^slots: the system came up: slot 1 is the system from now on' || step "slot 1 did not become the system"
    until_seen '^remote: listening on port 22' 2 || step "the remote service did not listen after the reboot"
    out=$(R owner system); printf '%s\n' "$out" >"$dir/system.3"
    grep -qE '^slot 1: epoch 0, .* runs, active$' <<<"$out" || step "system did not show slot 1 running: $(tr '\n' '|' <<<"$out")"
    out=$(R owner revert-system) || step "revert-system failed: $out"
    R owner reboot >/dev/null
    until_seen '^loader: booting slot 0 \(on trial\)' || step "the loader did not boot slot 0 on trial"
    until_seen '^slots: the system came up: slot 0 is the system from now on' || step "slot 0 did not become the system again"
  fi
  kill $qemu 2>/dev/null; wait $qemu 2>/dev/null
  [ -n "$why" ] || ! tr -d '\r' <"$serial" | grep -aq '^ERROR' || why="$(tr -d '\r' <"$serial" | grep -am1 '^ERROR' | cut -c1-140)"
  if [ -z "$why" ]; then record pass "$suite" $name
  else record fail "$suite" $name "$why (serial: $serial)"; fi
}

# run_dhcp <arch> <suite>: the server's first step (M4). The system boots
# on QEMU's user-mode network with no checks; the network stack (netd)
# must take the interface, get 10.0.2.15/24 from the user-mode DHCP server
# with its router and DNS server, and find the router answering a ping.
# NIC=e1000e: the same over an Intel 82574 (recorded as dhcp_e1000e), as
# for the time server and HTTP checks below (M4: "runs the same tests over
# an e1000e interface").
run_dhcp_e1000e() { NIC=e1000e run_dhcp "$@"; }
# dhcp_e1000e_slow_start: the same with the driver's bring-up 3 s long (its
# reset injected slow: `devmgr.inject=e1000e:slow_start@1`), longer than a
# service waits for a driver's answer (`silica_rt::ipc::DRIVER_CALL_LIMIT`).
# The network stack must still get its lease: before, it was told of the
# interface when its driver started, asked it while it was still coming
# up, gave up on it a second later as not keeping to its protocol, and
# waited for a change of driver that never came (a full tier on a loaded
# host, 2026-12-04: `http_load_e1000e`, "httpd never listened").
run_dhcp_e1000e_slow_start() { NIC=e1000e SLOW=1 run_dhcp "$@"; }
run_dhcp() {
  local arch=$1 suite=$2 log img serial rc text bad="" nic=${NIC:-virtio} name=dhcp cmdline="checks="
  [ "$nic" = virtio ] || name=dhcp_$nic
  [ -z "${SLOW:-}" ] || { name=${name}_slow_start; cmdline="checks= devmgr.inject=$nic:slow_start@1"; }
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "$cmdline") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user --nic "$nic" \
    --until '^netd: the router 10\.0\.2\.2 answers a ping in [0-9]+ us$' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r' <"$serial")
  [ $rc = 0 ] || bad="the router was never pinged: $(grep -m1 -E '^(ERROR|netd: )' <<<"$text" | tail -1 | cut -c1-140) (exit status $rc)"
  [ -n "$bad" ] || grep -qx 'netd: 10\.0\.2\.15/24 from DHCP server 10\.0\.2\.2, router 10\.0\.2\.2, DNS 10\.0\.2\.3, lease 86400 s' <<<"$text" ||
    bad="no lease of 10.0.2.15/24 with router 10.0.2.2 and DNS 10.0.2.3: $(grep -m1 '^netd: .* from DHCP' <<<"$text")"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  [ -n "$bad" ] || [ -z "${SLOW:-}" ] || grep -q '^inject: SlowStart committed' <<<"$text" || bad="the driver's slow start was never injected"
  if [ -z "$bad" ]; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$bad (serial: $serial)"; fi
}

# run_rogue_net <arch> <suite>: the same hostile driver in the network
# device's place (on QEMU's user-mode network, behind the IOMMU): the
# network device's DMA must be confined as the disk's is.
run_rogue_net() {
  rogue_on "$1" "$2" _net 1af4:1041 '00:02\.0' --net user
}

# rogue_refused <suffix> <address regex> write|read <address>: whether
# rogue_on's `text` has the kernel's line refusing the device that access.
# AMD's IOMMU does not say which of the two it was where nothing was mapped,
# and QEMU's model of it leaves the address out of the event (a shift by 64 in
# amdvi_setevent_bits): there the address is taken from its trace, and the
# kernel must have reported a refusal since the driver's last attempt.
rogue_refused() {
  if [[ $1 != _amd* ]]; then grep -qE "^kernel: device $2 was refused a $3 at $4 " <<<"$text"; return; fi
  grep -aqE "^amdvi_page_fault .* $4\$" "$serial.trace" &&
    KERNEL="^kernel: device $2 was refused (an access|a $3) at " SAID="told the device to $3 .*at $4: " awk '
      $0 ~ ENVIRON["KERNEL"] { refused = 1 }
      /^virtio-rogue: .*told the device to / { if ($0 ~ ENVIRON["SAID"]) { found = refused; exit } refused = 0 }
      END { exit !found }' <<<"$text"
}

# rogue_on <arch> <suite> <suffix> <vendor:device> <address regex> [qemu.sh arguments]
rogue_on() {
  local arch=$1 suite=$2 sfx=$3 id=$4 at=$5 log img serial rc name text want
  shift 5
  log=$(logfile "$suite" "build.rogue$sfx")
  img=$(SYSTEM_DRIVERS="pci $id virtio-rogue" build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "rogue$sfx" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "rogue$sfx")
  # The system stays up; the run ends when the driver's second run is over.
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --until "^devmgr: virtio-rogue for $at ended with status 0" "$@" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  # The write to the driver's read-only page: the driver's PASS says its
  # bytes did not change; the kernel's line says the device tried and was
  # refused (without it the request may have failed for any other reason).
  local ro
  ro=$(sed -n 's/^virtio-rogue: told the device to write its read-only page at \(0x[0-9a-f]*\):.*/\1/p' <<<"$text" | head -1)
  if [ -n "$ro" ] && grep -qx "TEST rogue_write_read_only PASS" <<<"$text" && rogue_refused "$sfx" "$at" write "$ro"; then record pass "$suite" "rogue_write_read_only$sfx"
  else record fail "$suite" "rogue_write_read_only$sfx" "no PASS, or no kernel line refusing the device's write at its read-only page ${ro:-(address not said)} (serial: $serial)"; fi
  for name in rogue_other_device rogue_other_interrupt rogue_physical_address rogue_address_above_the_top \
              rogue_recovers rogue_faults_reported rogue_restart; do
    if grep -qx "TEST $name PASS" <<<"$text"; then record pass "$suite" "$name$sfx"
    else record fail "$suite" "$name$sfx" "$(grep -m1 -a "^ERROR: virtio-rogue: $name" <<<"$text" | cut -c1-160) (no PASS line; serial: $serial)"; fi
  done
  while IFS='|' read -r name want; do
    want=${want//%/$at}
    if grep -qE "$want" <<<"$text"; then record pass "$suite" "$name$sfx"
    else record fail "$suite" "$name$sfx" "the serial log has no line matching: $want (serial: $serial)"; fi
  done <<'CHECKS'
rogue_log_ring|^logd: the log ring of devmgr/virtio-rogue@% made no sense; what it held is skipped$
rogue_config_space|^devmgr: virtio-rogue for % touched memory it may not \(page fault\)
CHECKS
  while read -r name how at_address; do
    if rogue_refused "$sfx" "$at" "$how" "$at_address"; then record pass "$suite" "$name$sfx"
    else record fail "$suite" "$name$sfx" "nothing says the device was refused a $how at $at_address (serial: $serial)"; fi
  done <<'CHECKS'
rogue_write_unmapped write 0x100000
rogue_read_unmapped read 0x200000
rogue_late_fault_reported write 0x3f0000
CHECKS
  # The message naming another's interrupt, by who refused it. (Under KVM, the
  # first run and the network's, it is not sent.)
  case "$sfx" in
    _tcg) want="^kernel: device $at was refused interrupt entry 9 \(IOMMU fault reason 0x26\)$" ;;
    # QEMU's AMD IOMMU writes no event for it.
    _amd*) want='^amdvi_ir_target_abort ' ;;
    _smmuv3) want='^gicv3_its_ite_read .* EventID 0x9: valid 0 ' ;;
    *) want="" ;;
  esac
  name=rogue_interrupt_other_entry_refused
  if [ -n "$want" ]; then
    if grep -aqE "$want" <<<"$text" || { [ -e "$serial.trace" ] && grep -aqE "$want" "$serial.trace"; }; then record pass "$suite" "$name$sfx"
    else record fail "$suite" "$name$sfx" "neither the serial log nor the emulator's trace has a line matching: $want (serial: $serial)"; fi
  fi
  if [ $rc = 0 ] && grep -qx 'BOOT OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then record pass "$suite" "rogue_system_survives$sfx"; return 0; fi
  record fail "$suite" "rogue_system_survives$sfx" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
  return 1
}

# run_systest <arch> <suite> [<label> <model> <features>]: the tests of what
# programs do to each other (root task: the system repository's systest) on
# eight processors. Each
# `TEST <name> PASS` line is one result; an `ERROR: systest: <name>: ...`
# line is that test's failure; a run that does not end with SYSTEST OK and
# status 0 is a failure of its own. With a label, on an emulated processor of
# that model, where programs must find just those features in use: one that
# lacks an instruction runs the portable code in its place.
run_systest() {
  local arch=$1 suite=$2 label=${3:-} model=${4:-} features=${5:-} log img serial rc l name expected="" sfx=${3:+.$3}
  local -A seen=()
  local plan='^systest: ([0-9]+) processors, ([1-9][0-9]*) tests$'
  local passed='^TEST ([^[:space:]]+) PASS( \([0-9]+ ms\))?$'
  log=$(logfile "$suite" "build.systest$sfx")
  img=$(build_system_image "$arch" "$log" "" systest) || { record fail "$suite" "systest$sfx" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "systest$sfx")
  # A hang is a minute without a line (systest says every 10 s that it still
  # waits, and fails a program itself at its limits, which follow the
  # machine's pace); the total is only a backstop.
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 8 ${model:+--cpu "$model"} --timeout "${SILICA_SYSTEST_TIMEOUT:-3600}" --quiet 60 >"$serial.qemu" 2>&1
  rc=$?
  while IFS= read -r l; do
    if [[ "$l" =~ $plan ]]; then
      expected=${BASH_REMATCH[2]}
      if [ "${BASH_REMATCH[1]}" != 8 ]; then record fail "$suite" "systest$sfx" "guest did not start eight processors (serial: $serial)"; fi
      continue
    fi
    if [[ "$l" =~ $passed ]]; then
      name=${BASH_REMATCH[1]}
      if [ -n "${seen[$name]:-}" ]; then
        record fail "$suite" "$name$sfx" "duplicate result (serial: $serial)"
      else
        seen[$name]=1
        record pass "$suite" "$name$sfx"
      fi
      continue
    fi
    case "$l" in
      "TEST "*) record fail "$suite" "systest$sfx" "malformed result: $l (serial: $serial)" ;;
      "ERROR: systest: "*": "*) name=${l#ERROR: systest: }; record fail "$suite" "${name%%: *}$sfx" "${name#*: } (serial: $serial)" ;;
    esac
  done < <(tr -d '\r' <"$serial")
  if [ $rc = 0 ] && serial_has "$serial" -x 'SYSTEST OK'; then
    if [ -n "$features" ] && ! serial_has "$serial" -xF "systest: in use: $features"; then
      record fail "$suite" "systest$sfx" "programs on $model do not use just $features (serial: $serial)"; return 1
    fi
    [ "${#seen[@]}" = "$expected" ] && return 0
    record fail "$suite" "systest$sfx" "guest announced ${expected:-no} tests and reported ${#seen[@]} distinct passes (serial: $serial)"; return 1
  fi
  [ -x "$TOOLS/symbolize.sh" ] && "$TOOLS/symbolize.sh" --arch "$arch" "$serial" >"$serial.symbolized" 2>&1
  record fail "$suite" "systest$sfx" "the run did not end with SYSTEST OK: $(tr -d '\r' <"$serial" | grep -m1 -aE '^(ERROR|PANIC)' | cut -c1-140) (exit status $rc; serial: $serial)"
  return 1
}

# run_nvme_admin_missed <arch> <suite>: an NVMe controller whose first admin
# command completes without the driver hearing its interrupt
# (devmgr.inject=nvme:admin_missed@1). The driver must find the completion by
# looking at the queue itself, within 100 ms (it slept out the whole 5 s
# admin timeout before), bring the controller up and pass blkcheck, without
# being started again.
run_nvme_admin_missed() {
  local arch=$1 suite=$2 log img serial rc text us name=nvme_admin_missed
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=block devmgr.inject=nvme:admin_missed@1") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  nvme_machine "" "$(build_system_image "$arch" "$(logfile "$suite" build.$name.disk)")"
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" "${NVME_MACHINE[@]}" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  us=$(sed -n 's/^nvme: .*its completion came without its interrupt; found by polling after \([0-9]*\) us$/\1/p' <<<"$text" | head -1)
  if [ $rc != 0 ] || ! grep -qx 'BOOT OK' <<<"$text"; then record fail "$suite" "$name" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"
  elif ! grep -Fxq "inject: AdminMissed committed" <<<"$text"; then record fail "$suite" "$name" "the driver never lost the admin interrupt (serial: $serial)"
  elif [ -z "$us" ] || [ "$us" -ge 100000 ]; then record fail "$suite" "$name" "the admin completion was not found by polling within 100 ms (${us:-never}; serial: $serial)"
  elif [ "$(grep -c '^TEST nvme\.[a-z_]* PASS' <<<"$text")" != 5 ]; then record fail "$suite" "$name" "blkcheck did not pass every check on the disk (serial: $serial)"
  elif grep -q "^devmgr: nvme for .* started again" <<<"$text"; then record fail "$suite" "$name" "the driver was started again (serial: $serial)"
  else record pass "$suite" "$name"; fi
}

# run_hostile_clients <arch> <suite>: clients that attack the drivers and
# the device manager with what any client holds (blkcheck's `hostile`, after
# its disk checks), on a machine with a display, a keyboard and a console
# port the console is using: a second client taking any of them over, a
# client opening and watching 9000 times with a fresh notification each,
# registering and withdrawing memory 5000 times, and breaking its ring with
# 32 requests on the device. Each must fail; and the kernel must never have
# refused the disk a DMA write (the memory of the broken ring's requests
# was not pulled from under the device). The run ends at init's verdict, said
# once every service's text is on the console: its word that blkcheck ended
# may come before blkcheck's own last lines, each program's text reaching the
# log service on its own.
run_hostile_clients() {
  local arch=$1 suite=$2 log img serial rc text name port
  log=$(logfile "$suite" build.hostile_clients)
  img=$(build_system_image "$arch" "$log" "checks=block blkcheck.churn=120000") || { record fail "$suite" hostile_clients "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" hostile_clients)
  port=${serial%.log}.port
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-90}" --no-exit-device \
    --device VGA --device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on --console-port "$port" \
    --until '^(BOOT OK$|ERROR: init: )' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for name in device_manager_bounded dma_churn broken_ring_in_flight takeover_input takeover_port takeover_display; do
    if grep -qx "TEST hostile.$name PASS" <<<"$text"; then record pass "$suite" "hostile_$name"
    else record fail "$suite" "hostile_$name" "no PASS line: $(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (exit status $rc; serial: $serial)"; fi
  done
  if grep -qE '^kernel: device 00:01\.0 was refused' <<<"$text"; then
    record fail "$suite" hostile_no_dma_fault "the disk was refused a DMA access: $(grep -m1 -E '^kernel: device 00:01\.0 was refused' <<<"$text") (serial: $serial)"
  elif grep -q '^blkcheck: a client broke its ring' <<<"$text"; then record pass "$suite" hostile_no_dma_fault
  else record fail "$suite" hostile_no_dma_fault "the ring was never broken (serial: $serial)"; fi
}


# run_unstartable_driver <arch> <suite>: a device whose driver cannot be
# started (its image's drivers list names the boot archive's services list
# as its program, SYSTEM_DRIVERS). The
# device manager enables memory decoding, bus mastering and MSI-X just
# before the start; when the start fails, the device must be left unable to
# reach memory (bus mastering off, read back from its command register) and
# the system must come up.
# (The device manager says so after the system's BOOT OK, so the run waits
# for its line, not for BOOT OK: stopping at BOOT OK raced it.)
run_unstartable_driver() {
  local arch=$1 suite=$2 log img serial rc text port name=unstartable_driver
  log=$(logfile "$suite" "build.$name")
  img=$(SYSTEM_DRIVERS="pci 1af4:1043 services" build_system_image "$arch" "$log" "checks=") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  port=${serial%.log}.port
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --console-port "$port" \
    --until '^devmgr: cannot start services' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if grep -qE '^devmgr: cannot start services: .* left with bus mastering off ' <<<"$text" && grep -qx 'BOOT OK' <<<"$text"; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "the device was not left with bus mastering off: $(grep -m1 -a '^devmgr: cannot start' <<<"$text" | cut -c1-160) (exit status $rc; serial: $serial)"; fi
}

# run_entropy_broken_device <arch> <suite>: a machine with no source of
# randomness the loader trusts (no RDRAND or RDSEED; its owner accepts the
# boot: entropy=accept) and a virtio entropy device that gives only zeros
# (a broken or hostile device). The entropy service mixes the zeros in but
# must not count them: it refuses to answer (`not_seeded`) rather than give
# guessable bytes, and says why.
run_entropy_broken_device() {
  local arch=$1 suite=$2 log img serial rc text name=entropy_broken_device
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=entropy entropy=accept entropycheck.expect=unseeded") || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" \
    --cpu EPYC,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1,-rdrand,-rdseed \
    --object rng-random,id=zero,filename=/dev/zero --device virtio-rng-pci,rng=zero,disable-legacy=on,iommu_platform=on >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if grep -qx 'TEST entropy.a_broken_device_does_not_seed PASS' <<<"$text" && grep -q "^entropy: device .*failed a health test" <<<"$text"; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (exit status $rc; serial: $serial)"; fi
}

# run_remote_rogue <arch> <suite>: a compromised remote management service
# (D21, M4-02). remote-rogue is declared and given what `remote` is; the
# image's only owner may observe. Every mutation it makes through what it
# holds must be refused by the service manager: a remote service an
# attacker runs holds no more than its owners were given, whatever checks
# the real one makes of its own accord.
run_remote_rogue() {
  local arch=$1 suite=$2 log img serial rc text dir rmt owner
  log=$(logfile "$suite" build.remote_rogue)
  rmt=$(host_tool silica-remote "$log") || { record fail "$suite" remote_rogue "the host's tools did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/remote_rogue; rm -rf "$dir"; mkdir -p "$dir"
  owner=$("$rmt" keygen "$dir/watcher.key") || { record fail "$suite" remote_rogue "silica-remote keygen failed"; return 1; }
  printf '%s watcher observe\n' "$owner" >"$dir/owners"
  img=$(SYSTEM_FILES="remote.owners=$dir/owners" build_system_image "$arch" "$log" "checks=remote-rogue") \
    || { record fail "$suite" remote_rogue "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" remote_rogue)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  if [ $rc = 0 ] && grep -qx 'TEST remote_rogue.an_observer_cannot_be_used_to_change_the_system PASS' <<<"$text" && grep -qx 'TEST remote_rogue.an_owner_sees_nothing_of_what_holds_secrets PASS' <<<"$text" && grep -qx 'REMOTE ROGUE OK' <<<"$text" && ! grep -q '^ERROR' <<<"$text"; then
    record pass "$suite" remote_rogue
  else record fail "$suite" remote_rogue "$(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-160) (exit status $rc; serial: $serial)"; fi
}

# run_net_config <arch> <suite>: the network's settings provisioned for a
# machine (M4-02): the boot archive's net.config, which a machine's image
# obeys (the boot command line is a test image's alone). The stack holds the
# address it names for ever, with its router, and asks no DHCP server.
run_net_config() {
  local arch=$1 suite=$2 log img serial rc text bad="" dir name=net_config
  log=$(logfile "$suite" "build.$name")
  dir=${UNIT_DIR:-$RUN}/$name; rm -rf "$dir"; mkdir -p "$dir"
  printf '# provisioned for this machine\naddress=10.0.2.20/24\nrouter=10.0.2.2 dns=10.0.2.3\n' >"$dir/net.config"
  img=$(SYSTEM_FILES="net.config=$dir/net.config" build_system_image "$arch" "$log" "checks=") \
    || { record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1; }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 --timeout "${SILICA_QEMU_TIMEOUT:-60}" --net user \
    --until '^netd: the router 10\.0\.2\.2 answers a ping in [0-9]+ us$' >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r' <"$serial")
  [ $rc = 0 ] || bad="the router was never pinged: $(grep -m1 -E '^(ERROR|netd: )' <<<"$text" | tail -1 | cut -c1-140) (exit status $rc)"
  [ -n "$bad" ] || grep -qx 'netd: 10\.0\.2\.20/24 as net\.config says, router 10\.0\.2\.2' <<<"$text" ||
    bad="the stack did not take net.config's address: $(grep -m1 '^netd: 10\.0\.2\.' <<<"$text")"
  [ -n "$bad" ] || ! grep -q '^netd: .* from DHCP' <<<"$text" || bad="the stack asked DHCP though net.config named an address"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$bad (serial: $serial)"; fi
}

# _run_devcheck <arch> <suite> <name> "<check1 check2 ...>" -- <qemu args...>
# Shared runner for devcheck hardware-class & kill-under-load suites (checks=dev).
# Keeps console and shell off so single-holder input/display devices belong to devcheck.
_run_devcheck() {
  local arch=$1 suite=$2 name=$3 checks=$4 log img serial rc text check bad=""
  shift 4
  [ "${1:-}" = "--" ] && shift
  log=$(logfile "$suite" "build.$name")
  img=$(build_system_image "$arch" "$log" "checks=dev off=console,shell") || {
    record fail "$suite" "$name" "image build failed: $(first_error "$log") (log: $log)"; return 1
  }
  serial=$(logfile "$suite" "$name")
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --smp 2 \
    --timeout "${SILICA_QEMU_TIMEOUT:-90}" "$@" >"$serial.qemu" 2>&1
  rc=$?
  text=$(tr -d '\r\0' <"$serial")
  for check in $checks; do
    if grep -qx "TEST $name.$check PASS" <<<"$text"; then record pass "$suite" "$name.$check"
    else record fail "$suite" "$name.$check" "no PASS line: $(grep -m1 -aE '^(ERROR|PANIC)' <<<"$text" | cut -c1-140) (serial: $serial)"; fi
  done
  [ $rc = 0 ] && grep -qx 'DEVCHECK OK' <<<"$text" || bad="devcheck did not finish cleanly (exit status $rc)"
  [ -n "$bad" ] || ! grep -q '^ERROR' <<<"$text" || bad="$(grep -m1 '^ERROR' <<<"$text" | cut -c1-140)"
  if [ -z "$bad" ]; then record pass "$suite" "$name"
  else record fail "$suite" "$name" "$bad (serial: $serial)"; fi
}

# run_xhci <arch> <suite>: xHCI USB host controller + USB HID keyboard & mouse
# (independent pre-badged Class::Input publication, live key/pointer delivery,
# and live restart with post-restart event delivery).
run_xhci() {
  _run_devcheck "$1" "$2" xhci "enumerate connect restart" -- \
    --device qemu-xhci --device usb-kbd --device usb-mouse \
    --on 'devcheck: xhci ready for events=sendkey a' \
    --on 'devcheck: xhci ready for events=mouse_move 25 -15' \
    --on 'devcheck: xhci ready after restart=sendkey a' \
    --on 'devcheck: xhci ready after restart=mouse_move -15 20'
}

# run_hda <arch> <suite>: Intel HDA duplex audio (info, simultaneous playback +
# capture streaming with zero underruns, and restart while streaming).
run_hda() {
  _run_devcheck "$1" "$2" hda "info stream restart" -- \
    --audiodev none,id=snd0 --device ich9-intel-hda --device hda-duplex,audiodev=snd0
}

# run_virtio_sound <arch> <suite>: Virtio 1.2 sound (info, start/stream/stop/start
# reuse cycle with zero underruns, and restart while streaming).
run_virtio_sound() {
  _run_devcheck "$1" "$2" virtio_sound "info stream restart" -- \
    --audiodev none,id=snd0 --device virtio-sound-pci,audiodev=snd0,disable-legacy=on,iommu_platform=on
}

# run_virtio_gpu <arch> <suite>: Virtio 1.2 2D GPU dual-output display (outputs,
# dual-output zero-copy + demote async present, hardware cursor, and live
# restart). Fails loudly in CI, at M6+, or when requested via --guest; skips
# locally before M6 only when the host QEMU build lacks virtio-gpu-pci.
run_virtio_gpu() {
  local arch=$1 suite=$2
  if ! "$QEMU_AMD64" -device help 2>&1 | grep -q 'name "virtio-gpu-pci"'; then
    if [ -n "${CI:-}" ] || [ "$(milestone)" -ge 6 ] || [ -n "${SILICA_EXPLICIT_GUEST:-}" ]; then
      record fail "$suite" virtio_gpu "QEMU lacks virtio-gpu-pci (install qemu-system-gui)"
      return 1
    fi
    record skip "$suite" virtio_gpu "QEMU lacks virtio-gpu-pci (install qemu-system-gui)"
    return 0
  fi
  _run_devcheck "$arch" "$suite" virtio_gpu "outputs present restart" -- \
    --device virtio-gpu-pci,max_outputs=2,disable-legacy=on,iommu_platform=on
}

# run_virtio_gpu_venus <arch> <suite>: Virtio 1.2 3D/Venus GPU live hardware
# verification (Venus capsets, delegated contexts, IOMMU-backed blobs,
# export/attach, hostile OOM/malformed submit refusal, live CapRevoke, and
# restart). Skipped where the host has none (host_3d).
run_virtio_gpu_venus() {
  local arch=$1 suite="$2.venus" why
  why=$(host_3d) || {
    record skip "$suite" virtio_gpu "$why"
    return 0
  }
  _run_devcheck "$arch" "$suite" virtio_gpu "outputs present gpu3d restart" -- \
    --mem 512 --display egl-headless --gpu-3d max_outputs=2
}

# run_gpu_e2e <arch> <suite>: Full live hardware Vulkan (Mesa Venus ICD) +
# OpenGL ES 3.0+ (Mesa Zink + EGL) end-to-end verification inside Silica OS
# desktop over `virtio-gpu-gl-pci,venus=on,blob=on`. Skips cleanly when the
# `gpu` shared-library bundle has not been built yet or host lacks Venus/EGL.
run_gpu_e2e() {
  local why
  why=$(host_3d) || {
    record skip "$2" gpu_e2e "$why"
    return 0
  }
  _run_gpu_e2e "$1" "$2" gpu_e2e libvulkan_silica.so "" "" \
    --display egl-headless --gpu-3d max_outputs=2,xres=1280,yres=800
}

# run_gpu_software <arch> <suite>: the same Vulkan + OpenGL ES 3.0+ checks on a
# machine without 3D: the loader finds no GPU device and takes the software
# driver (lavapipe, LLVM compiled for Silica), which must be what answers. It
# is installed with the GPU package, not shipped in the desktop image; here it
# is put in the test's image, which takes a larger ESP for it. The session
# manager holds it (64 MiB) for the programs that share it and refuses it
# beyond half of what it has, which a 1 GiB machine does not leave: 2 GiB.
run_gpu_software() {
  _run_gpu_e2e "$1" "$2" gpu_software libvulkan_lvp.so llvmpipe 192 --mem 2048 \
    --vga none --device virtio-gpu-pci,xres=1280,yres=800,disable-legacy=on,iommu_platform=on
}

# _run_gpu_e2e <arch> <suite> <name> <driver> <device> <esp MiB> <qemu args...>:
# boot the desktop with the GPU libraries and the Vulkan driver <driver> (in
# an ESP of <esp MiB>, if given), run gpu-e2e-test, and pass on its PASS lines
# (and, given <device>, on Vulkan and GL naming that device).
_run_gpu_e2e() {
  local arch=$1 suite=$2 test=$3 driver=$4 device=$5 esp=$6 log img gptdisk disk dir serial text rc=0
  shift 6
  local gdist="$WS/target/gpu-dist"
  if [ ! -f "$gdist/usr/local/lib/$driver" ] || [ ! -f "$gdist/gpu-e2e-test" ]; then
    record skip "$suite" "$test" "gpu bundle not built (run gpu/tools/build.sh)"
    return 0
  fi
  log=$(logfile "$suite" "build.$test")
  dir=${UNIT_DIR:-$RUN}/$test; rm -rf "$dir"; mkdir -p "$dir/silica-gpu" "$dir/gpu-e2e/bin"
  cp "$gdist/usr/local/lib/libvulkan.so.1" "$dir/silica-gpu/libvulkan.so.1"
  cp "$gdist/usr/local/lib/$driver" "$dir/silica-gpu/$driver"
  cp "$gdist/usr/local/lib/libEGL.so.1.0.0" "$dir/silica-gpu/libEGL.so.1"
  cp "$gdist/usr/local/lib/libGLESv2.so.2.0.0" "$dir/silica-gpu/libGLESv2.so.2"
  cp "$gdist/usr/local/lib/libgallium-25.3.6.so" "$dir/silica-gpu/libgallium-25.3.6.so"
  cp "$gdist/gpu-e2e-test" "$dir/gpu-e2e/bin/gpu-e2e-test"
  if [ -x "${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/llvm-strip" ]; then
    "${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}/bin/llvm-strip" --strip-unneeded \
      "$dir/silica-gpu/"*.so* "$dir/gpu-e2e/bin/gpu-e2e-test" >>"$log" 2>&1 || true
  fi
  cat >"$dir/gpu-e2e/silica-app.toml" <<'EOF'
[app]
id = "gpu-e2e"
name = "GPU E2E Test"
version = "0.1.0"
bin = "bin/gpu-e2e-test"
memory_bits = 28
caps = ["gpu:render"]
libs = ["silica-runtime", "silica-gpu"]
EOF
  img=$(SILICA_EXTRA_SYSPKGS="silica-gpu=$dir/silica-gpu gpu-e2e=$dir/gpu-e2e" \
    SYSTEM_IMAGE_ARGS="${esp:+--esp-mib $esp}" \
    build_system_image "$arch" "$log" "checks=desktop off=console,shell") || {
    record fail "$suite" "$test" "image build failed: $(first_error "$log") (log: $log)"
    return 1
  }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" "$test" "gptdisk did not build"; return 1; }
  disk=$dir/data.img
  "$gptdisk" "$disk" data 128 >/dev/null || { record fail "$suite" "$test" "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" "$test")
  # <qemu args> come last: a --mem of theirs is the one taken.
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --smp 2 --mem 1024 "$@" \
    --console-port "$serial.port" \
    --timeout "${SILICA_QEMU_TIMEOUT:-90}" \
    --device qemu-xhci,id=xhci --device usb-kbd,bus=xhci.0 --device usb-tablet,bus=xhci.0 \
    >"$serial.qemu" 2>&1 || rc=$?
  text=$(tr -d '\r\0' <"$serial")
  local name prefix=gpu why=""
  [ "$test" = gpu_e2e ] || prefix=$test
  # All three results belong to one application invocation. Require the
  # app to finish successfully and the VM to shut down cleanly too.
  if [ "$rc" != 0 ]; then
    why="emulator exit status $rc"
  elif ! awk -v done="sessiond: app 'gpu-e2e' exited with status 0" '
    /^TEST (gpu[.]|desktop[.]gpu_e2e )/ || /^sessiond: app .gpu-e2e. (exited|faulted)/ || /^(DESKTOPCHECK OK|BOOT OK)$/ {
      lines[++n] = $0
    }
    /^(ERROR|PANIC)/ { bad = 1 }
    END { exit !(!bad && n == 7 && lines[1] == "TEST gpu.gles3 PASS" && lines[2] == "TEST gpu.vulkan PASS" &&
      lines[3] == "TEST gpu.e2e PASS" && lines[4] == done && lines[5] == "TEST desktop.gpu_e2e PASS" &&
      lines[6] == "DESKTOPCHECK OK" && lines[7] == "BOOT OK") }
  ' <<<"$text"; then
    why="incomplete or conflicting GPU results, app exit or shutdown"
  fi
  for name in vulkan gles3 e2e; do
    if [ -z "$why" ]; then
      record pass "$suite" "${prefix}_$name"
    else
      record fail "$suite" "${prefix}_$name" "$why (serial: $serial)"
    fi
  done
  if [ -n "$device" ]; then
    if grep -q "^gpu-e2e: vulkan physical device='[^']*$device" <<<"$text" &&
      grep -q "^gpu-e2e: GL_VENDOR=.*GL_RENDERER='[^']*$device" <<<"$text"; then
      record pass "$suite" "${prefix}_device"
    else
      record fail "$suite" "${prefix}_device" "Vulkan and GL are not both $device (serial: $serial)"
    fi
  fi
  rm -rf "$dir"
}

# run_input_pointer <arch> <suite>: Virtio-Input relative mouse + absolute tablet
# (independent Kind::Pointer & Kind::Tablet enumeration, live pointer event
# delivery, and live restart with post-restart event delivery).
run_input_pointer() {
  _run_devcheck "$1" "$2" input_pointer "enumerate restart" -- \
    --device virtio-mouse-pci,disable-legacy=on,iommu_platform=on \
    --device virtio-tablet-pci,disable-legacy=on,iommu_platform=on \
    --on 'devcheck: input_pointer ready for events=mouse_move 25 15' \
    --on 'devcheck: input_pointer ready after restart=mouse_move -15 20'
}

# Keep the firmware and live GPU runs in distinct test cache entries. The
# GPU boot must exercise mode selection, even if the fallback also passes.
run_desktop_virtio() {
  run_desktop "$1" "$2.virtio" virtio
}

# run_desktop <arch> <suite> [virtio]: Milestone 6 end-to-end desktop stack verification
# (sessiond login, terminal/files/settings launch, Daylight Quartz & Dark Prism
# live frame capture, aggregated A11y tree, audiod mixer playback, O(1) mid-run
# capability revocation, 0 idle wakeups, compositor kill/restart recovery, plus
# production desktop.img build & size verification).
run_desktop() {
  local arch=$1 suite=$2 log img dimg serial rc text c pass_re screen golden_out gptdisk disk dir
  log=$(logfile "$suite" build.desktop)
  img=$(SILICA_LEASE_CHECK=1 build_system_image "$arch" "$log" "checks=desktop off=console,shell") || {
    record fail "$suite" desktop "image build failed: $(first_error "$log") (log: $log)"
    return 1
  }
  dimg=$(build_desktop_image "$arch" "$log.prod") || {
    record fail "$suite" desktop "production desktop.img build failed: $(first_error "$log.prod") (log: $log.prod)"
    return 1
  }
  if grep -qx 'desktopcheck' "$dimg.entries" || grep -qx 'devcheck' "$dimg.entries" || grep -qx 'browsercheck' "$dimg.entries"; then
    record fail "$suite" desktop "production desktop.img contains check binaries"
    return 1
  fi
  screen=$(host_tool screen "$log") || { record fail "$suite" desktop.golden "the screen check did not build: $(first_error "$log") (log: $log)"; return 1; }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" desktop "gptdisk did not build: $(first_error "$log") (log: $log)"; return 1; }
  dir=${UNIT_DIR:-$RUN}/desktop; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" desktop "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" desktop)
  local -a display=(--vga std)
  if [ "${3:-}" = virtio ]; then
    display=(--vga none --device virtio-gpu-pci,xres=1280,yres=800,disable-legacy=on,iommu_platform=on)
  fi
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --smp 2 --mem 768 "${display[@]}" \
    --console-port "$serial.port" \
    --timeout "${SILICA_QEMU_TIMEOUT:-120}" \
    --device qemu-xhci,id=xhci --device usb-kbd,bus=xhci.0 --device usb-tablet,bus=xhci.0 \
    --audiodev none,id=snd0 --device ich9-intel-hda --device hda-duplex,audiodev=snd0 \
    --net user >"$serial.qemu" 2>&1
  rc=$?
  rm -rf "$dir"
  text=$(tr -d '\r\0' <"$serial")
  if [ "${3:-}" = virtio ]; then
    if grep -qx 'desktopcheck: live mode selection and restoration verified' <<<"$text"; then
      record pass "$suite" desktop.live_modes
    else
      record fail "$suite" desktop.live_modes "live scanout was not verified (serial: $serial)"
    fi
  fi
  for c in login lease app_network apps theme_capture a11y audio revoke quiet faults double_buffer shell_protocols; do
    pass_re="^TEST desktop\\.${c} PASS\$"
    if grep -qE "$pass_re" <<<"$text"; then
      record pass "$suite" "desktop.$c"
    else
      record fail "$suite" "desktop.$c" "no PASS line: $(grep -m1 '^ERROR' <<<"$text" | cut -c1-140) (serial: $serial)"
    fi
  done
  # The screens desktopcheck showed on the console port against the approved
  # goldens (os/host-tools screen golden; tools/golden.sh --update rewrites them).
  # Actual and diff images of a mismatch land beside the logs.
  golden_out=$(SILICA_GOLDEN_OUT="$serial.golden" "$screen" golden "$serial.port" "$(checkout_of system)/checks/desktopcheck/goldens" ${SILICA_GOLDEN_UPDATE:+--update} 2>&1)
  if [ $? = 0 ]; then
    record pass "$suite" desktop.golden
  else
    record fail "$suite" desktop.golden "$({ grep -m1 '^ERROR' <<<"$golden_out" || tail -1 <<<"$golden_out"; } | cut -c1-300) (port: $serial.port)"
  fi
  if [ "$rc" != 0 ] || grep -q '^ERROR:' <<<"$text"; then
    record fail "$suite" desktop "desktopcheck did not finish cleanly (exit status $rc) (serial: $serial)"
  fi
}

# run_browser_foundations <arch> <suite>: End-to-end verification of Silica's
# pre-browser foundations on SMP QEMU/KVM with virtio-gpu, virtio-blk, and
# virtio-net (CPU feature handoff, ThreadControl PI, CapSpace Grow + ThreadRegs
# SLMD minidump, focus-gated lazy multi-MIME clipboard + privacy HUD, RO shared
# + SQLite byte-range file locks + map_ro, UDP GSO/path_mtu + RFC 7858 DoT, and
# sessiond active readiness).
run_browser_foundations() {
  local arch=$1 suite=$2 log img serial rc text c pass_re gptdisk disk dir
  log=$(logfile "$suite" build.browser_foundations)
  img=$(build_system_image "$arch" "$log" "desktop=1 checks=browser off=console,shell") || {
    record fail "$suite" browser_foundations "image build failed: $(first_error "$log") (log: $log)"
    return 1
  }
  gptdisk=$(host_tool gptdisk "$log") || { record fail "$suite" browser_foundations "gptdisk did not build"; return 1; }
  dir=${UNIT_DIR:-$RUN}/browser_foundations; rm -rf "$dir"; mkdir -p "$dir"
  disk=$dir/data.img
  "$gptdisk" "$disk" data 64 || { record fail "$suite" browser_foundations "gptdisk failed"; return 1; }
  serial=$(logfile "$suite" browser_foundations)
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$serial" --disk "$disk" --smp 4 --mem 768 \
    --vga none --device virtio-gpu-pci,xres=1280,yres=800,disable-legacy=on,iommu_platform=on \
    --timeout "${SILICA_QEMU_TIMEOUT:-120}" \
    --device qemu-xhci,id=xhci --device usb-kbd,bus=xhci.0 --device usb-tablet,bus=xhci.0 \
    --audiodev none,id=snd0 --device ich9-intel-hda --device hda-duplex,audiodev=snd0 \
    --net user >"$serial.qemu" 2>&1
  rc=$?
  rm -rf "$dir"
  text=$(tr -d '\r\0' <"$serial")
  for c in cpu_features_pi grow_and_minidump lazy_clipboard_hud fs_locks_map_ro net_gso_pmtu_dot session_active signed_files_mapped; do
    pass_re="^TEST browser\\.${c} PASS\$"
    if grep -qE "$pass_re" <<<"$text"; then
      record pass "$suite" "browser.$c"
    else
      record fail "$suite" "browser.$c" "no PASS line: $(grep -m1 '^ERROR' <<<"$text" | cut -c1-140) (serial: $serial)"
    fi
  done
  if [ "$rc" = 0 ] && grep -qx 'BROWSERCHECK OK' <<<"$text" && ! grep -q '^ERROR:' <<<"$text"; then
    record pass "$suite" browser.complete
  else
    record fail "$suite" browser.complete "browsercheck did not finish cleanly (exit status $rc) (serial: $serial)"
  fi
}
