#!/usr/bin/env bash
set -euo pipefail
src=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
SRC=$src
. "$SRC/lib/fixture.sh"
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/system-shards.XXXXXX")
trap 'rm -rf "${fx:?}"' EXIT
ws=$fx/ws
mkdir -p "$ws/os/tools" "$ws/system/src"
cp -r "$src/lib" "$src/test.sh" "$src/size.sh" "$ws/os/tools/"
fake_workspace "$ws" system os
touch "$ws/system/src/lib.rs"
printf '[package]\nname="sample"\nversion="0.1.0"\nedition="2021"\n' >"$ws/system/Cargo.toml"
export SILICA_CONTAINED=1 SILICA_WS=$ws SILICA_EVIDENCE=$fx/evidence
unset SILICA_CHANGED_BASE
plan() {
  SILICA_SHARD=$1 "$ws/os/tools/test.sh" --repo system --fast --plan --fresh "${@:3}" >/dev/null
  mv "$ws"/target/runs/test.* "$fx/$2.run"
  cut -f2 "$fx/$2.run/units.tsv" | LC_ALL=C sort >"$fx/$2"
}
plan 1/1 all
for unit in system.fmt system.clippy system.host size system.amd64/remote system.amd64/desktop; do
  grep -Fxq "$unit" "$fx/all" || { echo "ERROR: no $unit in the baseline"; exit 1; }
done
for i in 1 2 3 4; do plan "$i/4" "$i"; done
LC_ALL=C sort "$fx"/{1,2,3,4} | diff -u "$fx/all" -
if grep -q '^system\.amd64/' "$fx/1"; then
  echo "ERROR: guest boots still block the system host checks"
  exit 1
fi
for i in 2 3 4; do
  [ -s "$fx/$i" ] && ! grep -qv '^system\.amd64/' "$fx/$i" ||
    { echo "ERROR: expected guest checks alone on shard $i"; exit 1; }
done
plan 1/1 smoke --smoke
[ "$(grep -c '^system\.amd64/' "$fx/smoke")" -lt 10 ] && [ -z "$(comm -13 "$fx/all" "$fx/smoke")" ] ||
  { echo "ERROR: the small set is not a small part of all"; exit 1; }
for unit in system.host size system.amd64/system system.amd64/recovery system.amd64/rogue; do
  grep -Fxq "$unit" "$fx/smoke" || { echo "ERROR: no $unit in the small set"; exit 1; }
done
git -C "$ws/system" init -q
save() { git -C "$ws/system" add -A && git -C "$ws/system" -c user.name=t -c user.email=t@localhost commit -q -m "$1"; }
mkdir -p "$ws/system/rt" "$ws/system/desktop"
seq 50 >"$ws/system/rt/a.rs"; echo a >"$ws/system/desktop/b.rs"; save first
first=$(git -C "$ws/system" rev-parse HEAD)
of() { SILICA_CHANGED_BASE=$first plan 1/1 "$1"; grep -c '^system\.amd64/' "$fx/$1" || :; }
echo b >"$ws/system/desktop/b.rs"; save desktop
[ "$(of desktop)" = 1 ] || { echo "ERROR: a change to the desktop runs more than its guest"; exit 1; }
git -C "$ws/system" mv rt/a.rs desktop/a.rs; save moved
[ "$(of moved)" = "$(grep -c '^system\.amd64/' "$fx/all")" ] || { echo "ERROR: code moved out of rt runs only the desktop's guest"; exit 1; }
mkdir "$ws/idl"
fake_workspace "$ws" system os idl
"$ws/os/tools/test.sh" --repo idl --fast --plan --fresh >"$fx/idl" || { cat "$fx/idl"; exit 1; }
grep -q "^plan: idl.compat:" "$fx/idl" || { echo "ERROR: the fast tier of idl leaves out its compatibility check"; exit 1; }
echo "SYSTEM SHARDS: OK"
