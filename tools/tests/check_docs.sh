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
  for f in INVARIANTS.md DESIGN_SPACE.md IDL.md VERIFICATION.md MILESTONES.md; do
    printf '# %s\n' "$f" >"$WS/spec/$f"
  done
  printf '# Unsafe\n\n| Repo | Path | Why |\n| --- | --- | --- |\n| kernel | `kernel/arch/` | HAL |\n' >"$WS/spec/UNSAFE_MODULES.md"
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

# Long docs are allowed (no arbitrary wc -l caps)
reset; seq 1 300 >"$WS/AGENTS.md"; run
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "long AGENTS.md must pass without arbitrary line cap: exit $RC: $OUT"

# Missing required doc fails
reset; rm -f "$WS/spec/INVARIANTS.md"; run
[ "$RC" = 1 ] && grep -q 'spec/INVARIANTS.md: missing required doc' <<<"$OUT" || bad "missing required doc must fail: exit $RC: $OUT"

# Malformed UNSAFE_MODULES.md fails
reset; printf '| kernel | no-backticks | why |\n' >>"$WS/spec/UNSAFE_MODULES.md"; run
[ "$RC" = 1 ] && grep -q 'spec/UNSAFE_MODULES.md:.*missing backticked path' <<<"$OUT" || bad "malformed UNSAFE_MODULES.md must fail: exit $RC: $OUT"

# Retired spec file fails
reset; printf '# old\n' >"$WS/spec/ARCHITECTURE.md"; run
[ "$RC" = 1 ] && grep -q 'spec/ARCHITECTURE.md: retired spec file' <<<"$OUT" || bad "retired spec file must fail: exit $RC: $OUT"

# Real workshop must pass
OUT=$(SILICA_WS=$(cd "$SRC/../.." && pwd -P) bash "$SRC/check-docs.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "real workshop docs must pass: exit $RC: $OUT"

[ "$fails" = 0 ] && echo "check-docs-test: ok"
exit $((fails > 0))
