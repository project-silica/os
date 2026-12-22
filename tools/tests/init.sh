#!/usr/bin/env bash
# Test for tools/init.sh (component A02). Runs init.sh against a
# disposable fake environment: a private PATH holding symlinks to the real
# basic utilities plus stubs for the checked tools, a fake workshop with fake
# repositories, and a fake firmware tree (SILICA_FW_ROOT). Nothing is
# installed or changed. One "ERROR:" line per failed check.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/inittest.XXXX") || exit 2
trap 'rm -rf "$FX"' EXIT
fails=0
bad() { echo "ERROR: init-test: $1"; fails=$((fails + 1)); }

TC=1.99.0
NIGHTLY=$(sed -n 's/^nightly *= *"\(.*\)"/\1/p' "$SRC/../manifest.toml")
REAL_WS=${SILICA_WS:-$(cd "$SRC/../.." && pwd -P)}

# ---- build a fake environment: $FX/<name>/{bin,ws,fw} ----------------------
# Real utilities init.sh and its library need, linked into the private PATH.
REAL_UTILS="bash env dirname basename readlink sed awk cat mkdir grep git head tr sort cut wc rm mktemp date sleep jq sha256sum find ls id uname true false test printf tee xargs"
stub() { printf '#!/bin/bash\nexit 0\n' >"$1"; chmod +x "$1"; }
mkenv() { # mkenv <name> [milestone]  (everything present, aarch64 included)
  local e=$FX/$1 t r
  mkdir -p "$e/bin" "$e/ws/kernel" "$e/fw/usr/share/OVMF" "$e/fw/usr/share/AAVMF"
  for t in $REAL_UTILS; do p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$e/bin/$t"; done
  for t in cargo size nm socat setpriv swtpm openssl perl mkfs.fat fsck.fat mcopy mkfs.exfat fsck.exfat mke2fs xorriso qemu-system-aarch64; do stub "$e/bin/$t"; done
  cat >"$e/bin/qemu-system-x86_64" <<'EOF'
#!/bin/bash
[ "$1" = "-device" ] && [ "$2" = "help" ] && [ ! -f "$FAKE_TC_DIR/no-virtio-gpu" ] && echo 'name "virtio-gpu-pci", bus PCI'
exit 0
EOF
  chmod +x "$e/bin/qemu-system-x86_64"
  cat >"$e/bin/rustup" <<'EOF'
#!/bin/bash
# fake: rustup component list --installed --toolchain <tc>
#       rustup run silica-native rustc --version
[ "$1" != run ] || exec cat "$FAKE_TC_DIR/silica"
[ ! -f "$FAKE_TC_DIR/missing-$5" ] || exit 1
cat "$FAKE_TC_DIR/components"
EOF
  chmod +x "$e/bin/rustup"
  printf 'rust-src-amd64\nclippy-amd64\nrustfmt-amd64\nmiri-amd64\ncargo-amd64\nllvm-tools-amd64\n' >"$e/components"
  echo "rustc $TC (0123456 2026-01-01)" >"$e/silica"
  printf '[toolchain]\nchannel = "%s"\n' "$TC" >"$e/ws/kernel/rust-toolchain.toml"
  echo "${2:-0}" >"$e/ws/MILESTONE"
  : >"$e/fw/usr/share/OVMF/OVMF_CODE_4M.fd"
  : >"$e/fw/usr/share/AAVMF/AAVMF_CODE.fd"
  cp "$REAL_WS/bootstrap.pins" "$e/ws/" 2>/dev/null || echo x >"$e/ws/bootstrap.pins"

  for r in $(sed -n 's/^\[repos\.\("\{0,1\}\)\([^]"]*\)\1\]$/\2/p' "$SRC/../manifest.toml") os; do
    mkdir -p "$e/ws/$r/.git"
  done
}
run() { # run <name>: init.sh in env <name>; output in $OUT, status in $RC
  local e=$FX/$1
  OUT=$(cd "$e" && env -i PATH="$e/bin" HOME="$e" SILICA_WS="$e/ws" SILICA_FW_ROOT="$e/fw" \
    SILICA_NO_KVM="${NO_KVM:-}" SILICA_REQUIRE_KVM="${REQUIRE_KVM:-}" \
    FAKE_TC_DIR="$e" TMPDIR="$FX" "$e/bin/bash" "$SRC/init.sh" 2>&1)
  RC=$?
}
errs() { grep -c '^ERROR:' <<<"$OUT"; }
expect_one_error() { # expect_one_error <case> <text the ERROR must contain> <fix text it must contain>
  run "$1"
  [ "$RC" = 1 ] || bad "$1: exit $RC, want 1"
  [ "$(errs)" = 1 ] || bad "$1: want exactly one ERROR line, got: $OUT"
  grep '^ERROR:' <<<"$OUT" | grep -- "$2" >/dev/null || bad "$1: ERROR does not mention '$2': $OUT"
  grep '^ERROR:' <<<"$OUT" | grep "fix: .*$3" >/dev/null || bad "$1: ERROR carries no fix mentioning '$3': $OUT"
  grep -q '^INIT: OK' <<<"$OUT" && bad "$1: printed INIT: OK despite an error"
}

# ---- 1. nothing missing: OK, silent about errors, quick, idempotent ----------
mkenv ok
t0=$SECONDS; run ok; t1=$SECONDS
[ "$RC" = 0 ] || bad "ok: exit $RC, want 0: $OUT"
grep -q '^INIT: OK$' <<<"$OUT" || bad "ok: no INIT: OK line: $OUT"
[ "$(errs)" = 0 ] || bad "ok: unexpected ERROR: $OUT"
grep -q '^SKIP:' <<<"$OUT" && bad "ok: aarch64 is present, nothing to SKIP: $OUT"
[ $((t1 - t0)) -lt 10 ] || bad "ok: took $((t1 - t0)) s, want under 10"
first=$OUT; run ok
[ "$OUT" = "$first" ] && [ "$RC" = 0 ] || bad "ok: second run differs from the first (not idempotent)"
before=$(cd "$FX/ok" && find . -type f -o -type d | sort | sha256sum)
run ok
after=$(cd "$FX/ok" && find . -type f -o -type d | sort | sha256sum)
[ "$before" = "$after" ] || bad "ok: init.sh changed the environment it checks"
NO_KVM=1 REQUIRE_KVM=1 expect_one_error ok 'KVM' 'SILICA_NO_KVM'
NO_KVM=1 run ok
[ "$RC" = 0 ] && grep -q 'TCG' <<<"$OUT" || bad "explicit emulation on a development machine: $OUT"

# ---- 2. SKIP for later-milestone pieces, ERROR once the milestone needs them -
mkenv later 0; rm -f "$FX/later/fw/usr/share/AAVMF/AAVMF_CODE.fd"
run later
[ "$RC" = 0 ] || bad "later: M0 without aarch64 firmware must still pass, exit $RC: $OUT"
[ "$(errs)" = 0 ] || bad "later: M0 without aarch64 must not ERROR: $OUT"
grep '^SKIP:' <<<"$OUT" | grep 'aarch64' >/dev/null || bad "later: no SKIP line for aarch64: $OUT"
grep '^SKIP:' <<<"$OUT" | grep 'fix:' >/dev/null || bad "later: SKIP line carries no fix: $OUT"
grep -q '^INIT: OK' <<<"$OUT" || bad "later: no INIT: OK at M0: $OUT"
mkenv m2 2; rm -f "$FX/m2/fw/usr/share/AAVMF/AAVMF_CODE.fd"
expect_one_error m2 aarch64 'aarch64'
grep -q '^SKIP:' <<<"$OUT" && bad "m2: aarch64 is needed at M2, must not SKIP: $OUT"
mkenv m2q 2; rm -f "$FX/m2q/bin/qemu-system-aarch64"
expect_one_error m2q aarch64 'aarch64'
mkenv m5gpu 5; touch "$FX/m5gpu/no-virtio-gpu"
run m5gpu
[ "$RC" = 0 ] && [ "$(errs)" = 0 ] && grep '^SKIP:' <<<"$OUT" | grep 'qemu-system-gui' >/dev/null || bad "m5gpu: M5 without virtio-gpu-pci must SKIP cleanly: $OUT"
mkenv m6gpu 6; touch "$FX/m6gpu/no-virtio-gpu"
expect_one_error m6gpu 'virtio-gpu-pci' 'qemu-system-gui'

# ---- 3. one ERROR line, with the fix, per missing piece ---------------------
for tool in git jq cargo rustup sha256sum size nm socat; do
  mkenv "no-$tool"; rm -f "$FX/no-$tool/bin/$tool"
  case $tool in git | jq | sha256sum) # also used by the library or the test shell; init.sh must still report it
    run "no-$tool"
    [ "$RC" != 0 ] || bad "no-$tool: exit 0 with $tool missing: $OUT"
    grep '^ERROR:' <<<"$OUT" | grep "$tool" >/dev/null || bad "no-$tool: no ERROR naming $tool: $OUT" ;;
    *) expect_one_error "no-$tool" "$tool" "install $tool" ;;
  esac
done
mkenv no-qemu; rm -f "$FX/no-qemu/bin/qemu-system-x86_64"
expect_one_error no-qemu qemu-system-x86_64 'QEMU'
mkenv no-ovmf; rm -f "$FX/no-ovmf/fw/usr/share/OVMF/OVMF_CODE_4M.fd"
expect_one_error no-ovmf OVMF 'edk2-ovmf'
mkenv no-toolchain; touch "$FX/no-toolchain/missing-$TC"
expect_one_error no-toolchain "$TC" "rustup toolchain install $TC"
mkenv no-nightly; touch "$FX/no-nightly/missing-$NIGHTLY"
expect_one_error no-nightly "$NIGHTLY" "rustup toolchain install $NIGHTLY"
mkenv no-silica; rm "$FX/no-silica/silica"
expect_one_error no-silica "Silica's compiler is not $TC: .*No such file" 'tools/toolchain.sh'
mkenv old-silica; echo 'rustc 1.98.0-dev' >"$FX/old-silica/silica"
expect_one_error old-silica 'rustc 1.98.0-dev' 'tools/toolchain.sh'
mkenv no-pin; : >"$FX/no-pin/ws/kernel/rust-toolchain.toml"
expect_one_error no-pin 'pinned toolchain' 'sync.sh'
for c in clippy:$TC rustfmt:$TC llvm-tools:$TC rust-src:$NIGHTLY miri:$NIGHTLY; do
  want=${c#*:} c=${c%%:*}
  mkenv "no-$c"; grep -v "^$c" "$FX/no-$c/components" >"$FX/no-$c/c2" && mv "$FX/no-$c/c2" "$FX/no-$c/components"
  expect_one_error "no-$c" "component $c" "rustup component add $c --toolchain $want"
done
mkenv no-repo; rm -rf "$FX/no-repo/ws/os/.git"
expect_one_error no-repo 'repository os' 'sync.sh'

# ---- 4. several missing pieces: one ERROR line each, exit 1 -----------------
mkenv many
rm -f "$FX/many/bin/socat" "$FX/many/bin/nm" "$FX/many/fw/usr/share/OVMF/OVMF_CODE_4M.fd"
grep -v '^miri' "$FX/many/components" >"$FX/many/c2" && mv "$FX/many/c2" "$FX/many/components"
run many
[ "$RC" = 1 ] || bad "many: exit $RC, want 1"
[ "$(errs)" = 4 ] || bad "many: want 4 ERROR lines (socat, nm, OVMF, miri), got $(errs): $OUT"
while IFS= read -r l; do
  case "$l" in ERROR:*"(fix: "*")") ;; ERROR:*) bad "many: ERROR line has no '(fix: ...)': $l" ;; esac
done <<<"$OUT"
grep -q '^INIT: OK' <<<"$OUT" && bad "many: printed INIT: OK despite errors"

# ---- 5. failing run is as quick as a passing one ----------------------------
t0=$SECONDS; run many; t1=$SECONDS
[ $((t1 - t0)) -lt 10 ] || bad "many: took $((t1 - t0)) s, want under 10"

[ $fails = 0 ] && echo "init-test: ok"
exit $((fails > 0))
