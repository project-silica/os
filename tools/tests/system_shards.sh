#!/usr/bin/env bash
set -euo pipefail
src=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/system-shards.XXXXXX")
trap 'rm -rf "${fx:?}"' EXIT
ws=$fx/ws
mkdir -p "$ws/os/tools" "$ws/system/src"
cp -r "$src/lib" "$src/test.sh" "$src/size.sh" "$ws/os/tools/"
echo '[repos.system]' >"$ws/os/manifest.toml"
touch "$ws/bootstrap.pins" "$ws/system/src/lib.rs"
printf '[package]\nname="sample"\nversion="0.1.0"\nedition="2021"\n' >"$ws/system/Cargo.toml"
export SILICA_CONTAINED=1 SILICA_WS=$ws SILICA_EVIDENCE=$fx/evidence
unset SILICA_CHANGED_BASE
plan() {
  SILICA_SHARD=$1 "$ws/os/tools/test.sh" --repo system --fast --plan --fresh >/dev/null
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
mkdir "$ws/idl"
echo "[repos.idl]" >>"$ws/os/manifest.toml"
"$ws/os/tools/test.sh" --repo idl --fast --plan --fresh >"$fx/idl" || { cat "$fx/idl"; exit 1; }
grep -q "^plan: idl.compat:" "$fx/idl" || { echo "ERROR: the fast tier of idl leaves out its compatibility check"; exit 1; }
echo "SYSTEM SHARDS: OK"
