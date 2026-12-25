#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

tier="" repo=""
while [ $# -gt 0 ]; do
  case "$1" in
    fast | nightly)
      [ -z "$tier" ] || die "one tier only ($tier and $1)"
      tier=$1; shift ;;
    --repo) [ $# -ge 2 ] || die "--repo needs a repository"; repo=$2; shift 2 ;;
    *) die "unknown argument $1 (usage: ci.sh fast|nightly [--repo <repo>])" ;;
  esac
done
[ -n "$tier" ] || die "usage: ci.sh fast|nightly [--repo <repo>]"

fails=0
step() {
  local name=$1 log rc t0=$SECONDS; shift
  mkdir -p "$LOGS/ci"; log=$LOGS/ci/$tier.$name.log
  if [ ! -x "$1" ]; then
    err "$name: $1 is missing or not executable"; echo "ci: $tier: $name: FAILED"; fails=$((fails + 1)); return
  fi
  "$@" >"$log" 2>&1; rc=$?
  if [ $rc = 0 ]; then
    echo "ci: $tier: $name: ok ($((SECONDS - t0))s)"
  else
    echo "ci: $tier: $name: FAILED status $rc ($((SECONDS - t0))s, log: $log)"
    grep '^ERROR:' "$log" | head -n 40
    grep -q '^ERROR:' "$log" || err "$name failed with status $rc and no ERROR line (log: $log)"
    fails=$((fails + 1))
  fi
}

start=$SECONDS
case "$tier" in
  fast)
    step test "$TOOLS/test.sh" --fast ${repo:+--repo "$repo"}
    step deps "$TOOLS/check-deps.sh"
    budget=${SILICA_CI_FAST_BUDGET:-300}
    if [ $((SECONDS - start)) -gt "$budget" ]; then
      echo "WARNING: ci: the fast tier took $((SECONDS - start))s, over the ${budget}s pre-merge budget"
    fi ;;
  nightly)
    step test "$TOOLS/test.sh" --deep ${repo:+--repo "$repo"} ;;
esac

if [ $fails = 0 ]; then echo "CI: $tier OK ($((SECONDS - start))s)"; else echo "CI: $tier FAILED ($((SECONDS - start))s)"; fi
[ $fails = 0 ]
