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
cp -r "$ws/system/"{Cargo.toml,src} "$ws/os/"
export SILICA_CONTAINED=1 SILICA_WS=$ws SILICA_EVIDENCE=$fx/evidence
unset SILICA_CHANGED_BASE
plan() {
  SILICA_SHARD=$1 "$ws/os/tools/test.sh" --fast --plan --fresh "${@:3}" >/dev/null
  mv "$ws"/target/runs/test.* "$fx/$2.run"
  cut -f2 "$fx/$2.run/units.tsv" | LC_ALL=C sort >"$fx/$2"
}
plan 1/1 all --repo system
for unit in system.fmt system.clippy system.host size system.amd64/remote system.amd64/desktop; do
  grep -Fxq "$unit" "$fx/all" || { echo "ERROR: no $unit in the baseline"; exit 1; }
done
for i in 1 2 3 4; do plan "$i/4" "$i" --repo system; done
LC_ALL=C sort "$fx"/{1,2,3,4} | diff -u "$fx/all" -
if grep -q '^system\.amd64/' "$fx/1"; then
  echo "ERROR: guest boots still block the system host checks"
  exit 1
fi
for i in 2 3 4; do
  [ -s "$fx/$i" ] && ! grep -qv '^system\.amd64/' "$fx/$i" ||
    { echo "ERROR: expected guest checks alone on shard $i"; exit 1; }
done
echo "recovery amd64" >"$ws/os/tools/declared"
plan 1/1 smoke --repo system --smoke
rm "$ws/os/tools/declared"
[ "$(grep -c '^system\.amd64/' "$fx/smoke")" -lt 10 ] && [ -z "$(comm -13 "$fx/all" "$fx/smoke")" ] ||
  { echo "ERROR: the small set is not a small part of all"; exit 1; }
for unit in system.host size system.amd64/system system.amd64/net_recovery system.amd64/rogue; do
  grep -Fxq "$unit" "$fx/smoke" || { echo "ERROR: no $unit in the small set"; exit 1; }
done
git -C "$ws/system" init -q
save() { git -C "$ws/system" add -A && git -C "$ws/system" -c user.name=t -c user.email=t@localhost commit -q -m "$1"; }
mkdir -p "$ws/system/rt" "$ws/system/desktop"
seq 50 >"$ws/system/rt/a.rs"; echo a >"$ws/system/desktop/b.rs"; save first
first=$(git -C "$ws/system" rev-parse HEAD)
of() { SILICA_CHANGED_BASE=$first plan 1/1 "$1" --repo system; grep -c '^system\.amd64/' "$fx/$1" || :; }
echo b >"$ws/system/desktop/b.rs"; save desktop
[ "$(of desktop)" = 1 ] || { echo "ERROR: a change to the desktop runs more than its guest"; exit 1; }
git -C "$ws/system" mv rt/a.rs desktop/a.rs; save moved
[ "$(of moved)" = "$(grep -c '^system\.amd64/' "$fx/all")" ] || { echo "ERROR: code moved out of rt runs only the desktop's guest"; exit 1; }
asked() {
  cp "$fx/names" "$ws/os/tools/declared"
  rm -rf "$ws/os/tools/asked" "$fx/declared.run"
  "$@"
  sed -E 's/--into [^ ]*/--into RUN/' "$ws/os/tools/asked" 2>/dev/null || :
  rm "$ws/os/tools/declared"
}
printf 'rogue amd64\nrecovery amd64\npartitions amd64\nhosted amd64\nrogue_smmuv3 aarch64\n' >"$fx/names"
want() { [ "$1" = "$2" ] || { echo "ERROR: the declared tests were asked for with '$2', not '$1'"; exit 1; }; }
want "1/1 --into RUN --fresh --plan --arch amd64 --repo system all" "$(asked plan 1/1 declared --repo system)"
grep -Fxq system.amd64/unconfined "$fx/declared" || { echo "ERROR: a declared test left out the others"; exit 1; }
! grep -Fxq system.amd64/rogue "$fx/declared" || { echo "ERROR: a declared test runs twice"; exit 1; }
! grep -Fxq system.amd64/hosted "$fx/declared" || { echo "ERROR: a declared amd64 test ran in the shell too"; exit 1; }
want "1/1 --into RUN --fresh --plan --arch amd64 --repo system recovery rogue" "$(asked plan 1/1 declared --repo system --smoke)"
want "" "$(asked plan 1/4 declared --repo system)"
want "2/3 --into RUN --fresh --plan --arch amd64 --repo system all" "$(asked plan 3/4 declared --repo system)"
want "4/5 --into RUN --fresh --plan --arch amd64 all" "$(asked plan 6/7 declared)"
want "1/1 --into RUN --fresh --plan --arch amd64 --repo system" "$(SILICA_CHANGED_BASE=$first asked plan 1/1 declared --repo system)"
want "1/1 --into RUN --fresh --plan partitions" "$(asked plan 1/1 declared --guest partitions --guest unconfined)"
[ "$(cat "$fx/declared")" = system.amd64/unconfined ] || { echo "ERROR: a test that is named beside a declared one does not run"; exit 1; }
want "1/1 --into RUN --fresh --plan hosted --arch all" "$(asked plan 1/1 declared --arch all --guest hosted)"
[ "$(cat "$fx/declared")" = system.aarch64/hosted ] || { echo "ERROR: a test declared for amd64 alone dropped its aarch64 shell run"; exit 1; }
want "1/1 --into RUN --fresh --plan rogue_smmuv3" "$(asked plan 1/1 declared --guest rogue_smmuv3)"
[ ! -s "$fx/declared" ] || { echo "ERROR: an aarch64 test ran twice: $(cat "$fx/declared")"; exit 1; }
want "" "$(asked plan 1/1 declared --guest rogue --old)"
[ "$(cat "$fx/declared")" = system.amd64/rogue ] || { echo "ERROR: --old does not run the test of this driver"; exit 1; }
plan 1/1 whole
for i in 1 2 3 4 5 6 7; do plan "$i/7" "whole$i"; done
LC_ALL=C sort "$fx"/whole[1-7] | diff -u "$fx/whole" -
for i in 1 2; do
  ! grep -q '^system\.amd64/' "$fx/whole$i" || { echo "ERROR: a run of every repository boots guests on machine $i, beside the host checks"; exit 1; }
done
grep -Fxq size "$fx/whole1" && grep -Fxq os.host "$fx/whole1" && grep -Fxq system.host "$fx/whole2" ||
  { echo "ERROR: one machine runs the host checks of every repository"; exit 1; }
for i in 3 4 5 6 7; do
  [ -s "$fx/whole$i" ] && ! grep -qv '^system\.amd64/' "$fx/whole$i" ||
    { echo "ERROR: machine $i of a run of every repository does more than boot guests"; exit 1; }
done
mkdir "$ws/idl"
fake_workspace "$ws" system os idl
"$ws/os/tools/test.sh" --repo idl --fast --plan --fresh >"$fx/idl" || { cat "$fx/idl"; exit 1; }
grep -q "^plan: idl.compat:" "$fx/idl" || { echo "ERROR: the fast tier of idl leaves out its compatibility check"; exit 1; }
echo "SYSTEM SHARDS: OK"
