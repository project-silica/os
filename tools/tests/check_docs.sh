#!/usr/bin/env bash
# Self-test for tools/check-docs.sh in a disposable fake workshop.
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/docstest.XXXX") || exit 2
trap 'rm -rf "${FX:?}"' EXIT
fails=0
bad() { echo "ERROR: check-docs-test: $1"; fails=$((fails + 1)); }

WS=$FX/ws; OS=$WS/os
mkdir -p "$OS/tools" "$WS/spec" "$WS/docs" "$WS/examples"
echo x >"$WS/bootstrap.pins"
printf '# fake manifest\n' >"$OS/manifest.toml"
cp -r "$SRC/lib" "$SRC/check-docs.sh" "$OS/tools/"

reset() {
  rm -rf "$WS/spec"/* "$WS/docs"/* "$WS/examples"/*
  printf '# Unsafe\n\n| Repo | Path | Why |\n| --- | --- | --- |\n| kernel | `kernel/arch/` | HAL |\n' >"$WS/spec/UNSAFE_MODULES.md"
  printf 'fn main() {}\n' >"$WS/examples/demo.rs"
  printf '# Guide\n\n```rust file=examples/demo.rs\nfn main() {}\n```\n' >"$WS/docs/GUIDE.md"
}
run() {
  OUT=$(cd "$FX" && env -i PATH="${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" SILICA_WS="$WS" \
    bash "$OS/tools/check-docs.sh" 2>&1)
  RC=$?
}

reset; run
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "good docs must pass: exit $RC: $OUT"

# Missing UNSAFE_MODULES.md fails
reset; rm -f "$WS/spec/UNSAFE_MODULES.md"; run
[ "$RC" = 1 ] && grep -q 'spec/UNSAFE_MODULES.md: missing' <<<"$OUT" || bad "missing UNSAFE_MODULES.md must fail: exit $RC: $OUT"

# Malformed UNSAFE_MODULES.md fails
reset; printf '| kernel | no-backticks | why |\n' >>"$WS/spec/UNSAFE_MODULES.md"; run
[ "$RC" = 1 ] && grep -q 'spec/UNSAFE_MODULES.md:.*missing backticked path' <<<"$OUT" || bad "malformed UNSAFE_MODULES.md must fail: exit $RC: $OUT"

# Stale file= example fails
reset; printf 'fn main() { let _ = 1; }\n' >"$WS/examples/demo.rs"; run
[ "$RC" = 1 ] && grep -q 'differs from examples/demo.rs' <<<"$OUT" || bad "stale file= example must fail: exit $RC: $OUT"

# A source file that names a document that is gone fails, by file and line
reset; git init -q "$WS/kernel"; printf 'fn a() {}\n// See `spec/GONE.md`.\n// And spec/UNSAFE_MODULES.md.\n' >"$WS/kernel/a.rs"
git -C "$WS/kernel" add a.rs; run
[ "$RC" = 1 ] && [ "$(grep -c '^ERROR' <<<"$OUT")" = 1 ] && grep -q 'kernel/a.rs:2: names spec/GONE.md' <<<"$OUT" ||
  bad "a reference to a missing document must fail: exit $RC: $OUT"
rm -rf "$WS/kernel"

# Real workshop must pass
OUT=$(SILICA_WS=$(cd "$SRC/../.." && pwd -P) bash "$SRC/check-docs.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && grep -qx 'CHECK-DOCS: OK' <<<"$OUT" || bad "real workshop docs must pass: exit $RC: $OUT"

[ "$fails" = 0 ] && echo "check-docs-test: ok"
exit $((fails > 0))
