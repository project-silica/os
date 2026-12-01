#!/usr/bin/env bash
# Self-test for tools/check-docs.sh in a disposable fake workshop.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/docstest.XXXX") || exit 2
trap 'rm -rf "${FX:?}"' EXIT
fails=0
bad() { echo "ERROR: check-docs-test: $1"; fails=$((fails + 1)); }

WS=$FX/ws; OS=$WS/os; K=$WS/kernel
mkdir -p "$OS/tools" "$WS/spec" "$K"
echo x >"$WS/bootstrap.pins"
printf '# fake manifest\n' >"$OS/manifest.toml"
cp -r "$SRC/lib" "$SRC/check-docs.sh" "$OS/tools/"

reset() {
  rm -rf "$WS/spec"/* "$K"/*
  printf '# Agents\n' >"$WS/AGENTS.md"
  for f in INVARIANTS.md DESIGN_SPACE.md IDL.md VERIFICATION.md MILESTONES.md UNSAFE_MODULES.md; do
    printf '# %s\n' "$f" >"$WS/spec/$f"
  done
  printf '[workspace]\nmembers = ["abi", "kernel-core"]\n' >"$K/Cargo.toml"
  printf '# kernel\n- `abi`\n- `kernel-core`\n' >"$K/README.md"
  printf '[workspace]\nmembers = ["image-builder"]\n' >"$OS/Cargo.toml"
  printf '# os\n- `image-builder`\n' >"$OS/README.md"
}
run() {
  OUT=$(cd "$FX" && env -i PATH="${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" SILICA_WS="$WS" \
    bash "$OS/tools/check-docs.sh" 2>&1)
  RC=$?
}

reset; run
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "good docs must pass: exit $RC: $OUT"

# Over-budget Tier 0 doc fails
reset; seq 1 111 >"$WS/AGENTS.md"; run
[ "$RC" = 1 ] && grep -q 'AGENTS.md: 111 lines over budget 110' <<<"$OUT" || bad "over-budget AGENTS.md must fail: exit $RC: $OUT"

# Retired spec file fails
reset; printf '# old\n' >"$WS/spec/ARCHITECTURE.md"; run
[ "$RC" = 1 ] && grep -q 'spec/ARCHITECTURE.md: retired spec file' <<<"$OUT" || bad "retired spec file must fail: exit $RC: $OUT"

# Undocumented workspace member fails
reset; printf '[workspace]\nmembers = ["abi", "kernel-core", "roottest"]\n' >"$K/Cargo.toml"; run
[ "$RC" = 1 ] && grep -q "kernel/README.md: workspace member 'roottest' is not documented" <<<"$OUT" || bad "undocumented crate must fail: exit $RC: $OUT"

# Real workshop must pass
OUT=$(SILICA_WS=$(cd "$SRC/../.." && pwd -P) bash "$SRC/check-docs.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "real workshop docs must pass: exit $RC: $OUT"

[ "$fails" = 0 ] && echo "check-docs-test: ok"
exit $((fails > 0))
