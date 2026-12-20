#!/usr/bin/env bash
# Self-test for tools/test.sh --arch flag validation and the arch_boundary
# portability firewall. Runs inside a disposable fake workshop.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/archbound.XXXX") || exit 2
trap 'rm -rf "$FX"' EXIT
fails=0
bad() { echo "ERROR: arch-boundary-test: $1"; fails=$((fails + 1)); }

WS=$FX/ws
OS=$WS/os
mkdir -p "$OS/tools/tests" "$WS/spec" \
  "$WS/kernel/kernel-core/src" "$WS/kernel/formats/src" \
  "$WS/system/drivers/framework/src" "$WS/system/services/foo/src"
echo x >"$WS/bootstrap.pins"
printf '| Repo | Path | Why |\n| --- | --- | --- |\n' >"$WS/spec/UNSAFE_MODULES.md"
echo 0 >"$WS/MILESTONE"
cp -r "$SRC/lib" "$SRC/test.sh" "$SRC/size.sh" "$SRC/qemu.sh" "$OS/tools/"
cat >"$OS/manifest.toml" <<'EOF'
[repos.kernel]
url = "fake"
milestone = 0
commit = "0000000"

[repos.system]
url = "fake"
milestone = 0
commit = "0000000"
EOF
cat >"$WS/kernel/kernel-core/src/lib.rs" <<'EOF'
pub fn portable() -> u64 { 1 }
EOF
cat >"$WS/kernel/formats/src/elf.rs" <<'EOF'
pub const EM_NATIVE: u16 = if cfg!(target_arch = "aarch64") { 183 } else { 62 };
EOF
cat >"$WS/system/drivers/framework/src/dma.rs" <<'EOF'
#[cfg(target_arch = "aarch64")]
pub fn barrier() {}
EOF
cat >"$WS/system/services/foo/src/main.rs" <<'EOF'
fn main() {}
EOF

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.invalid
for d in "$OS" "$WS/kernel" "$WS/system"; do
  (cd "$d" && git init -q . && git add -A && git commit -qm fake) ||
    { echo "ERROR: arch-boundary-test: git init failed in $d"; exit 2; }
done

run() {
  OUT=$(cd "$FX" && env -i PATH="${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" \
    SILICA_WS="$WS" bash "$OS/tools/test.sh" "$@" 2>&1)
  RC=$?
}

# 1. Invalid --arch value is refused.
run --fast --arch arm64
[ "$RC" != 0 ] || bad "invalid --arch arm64 exited 0: $OUT"
grep -q 'unknown --arch arm64' <<<"$OUT" || bad "invalid --arch missing diagnostic: $OUT"

# 2. Clean portable tree (with allowlisted elf.rs and dma.rs) passes arch_boundary.
run --fast --fresh --arch amd64
[ "$RC" = 0 ] || bad "clean tree exited $RC: $OUT"
grep -q '^arch_boundary: pass=1 fail=0 skipped=0$' <<<"$OUT" || bad "clean tree missing arch_boundary pass: $OUT"

# 3. target_arch leak in kernel/kernel-core/src fails loudly.
printf '#[cfg(target_arch = "riscv64")] pub fn leak() {}\n' >>"$WS/kernel/kernel-core/src/lib.rs"
run --fast --fresh --repo kernel
[ "$RC" != 0 ] || bad "kernel-core target_arch leak exited 0: $OUT"
grep -q 'ERROR: arch_boundary::boundary:.*kernel/kernel-core/src/lib\.rs' <<<"$OUT" ||
  bad "kernel-core leak missing ERROR line: $OUT"
git -C "$WS/kernel" checkout -- kernel-core/src/lib.rs

# 4. target_arch leak in non-allowlisted system crate fails loudly.
printf '#[cfg(target_arch = "riscv64")] fn leak() {}\n' >>"$WS/system/services/foo/src/main.rs"
run --fast --fresh --repo system
[ "$RC" != 0 ] || bad "system target_arch leak exited 0: $OUT"
grep -q 'ERROR: arch_boundary::boundary:.*system/services/foo/src/main\.rs' <<<"$OUT" ||
  bad "system leak missing ERROR line: $OUT"
git -C "$WS/system" checkout -- services/foo/src/main.rs

# 5. --arch all is accepted.
run --fast --fresh --arch all
[ "$RC" = 0 ] || bad "--arch all exited $RC: $OUT"

[ "$fails" = 0 ]
