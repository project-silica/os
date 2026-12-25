#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

update="" host=1 guest=1
while [ $# -gt 0 ]; do
  case "$1" in
    --update) update=1; shift ;;
    --host) guest=""; shift ;;
    --guest) host=""; shift ;;
    *) echo "usage: golden.sh [--update] [--host | --guest]"; die "unknown argument: $1" ;;
  esac
done

SYS=$(checkout_of system)
out=$WS/target/golden
mkdir -p "$out"
pass=0 fail=0

if [ -n "$host" ]; then
  pkgs=()
  while IFS= read -r dir; do
    crate=$(dirname "$dir")
    case "$crate" in "$SYS"/checks/*) continue ;; esac
    name=$(sed -n 's/^name = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -1)
    [ -n "$name" ] && pkgs+=("$name")
  done < <(find "$SYS" -path "$SYS/target" -prune -o -type d -name goldens -print | sort)
  if [ ${#pkgs[@]} = 0 ]; then
    echo "golden: host: no crate keeps goldens"
  else
    log=$out/host.log
    CARGO_ENV=(SILICA_GOLDEN_OUT="$out" ${update:+SILICA_GOLDEN_UPDATE=1})
    if cargo_run system "$log" test -q $(printf -- "-p %s " "${pkgs[@]}"); then
      echo "golden: host: ok (${pkgs[*]})${update:+, rewritten where changed}"; pass=$((pass + 1))
    else
      echo "ERROR: golden: host: $(grep -m1 'golden .*:' "$log" | sed 's/^.*panicked at [^:]*:[0-9]*:[0-9]*: *//' | cut -c1-300) (log: $log)"
      fail=$((fail + 1))
    fi
    unset CARGO_ENV
  fi
fi

if [ -n "$guest" ]; then
  log=$out/guest.log
  if SILICA_GOLDEN_UPDATE=${update:+1} "$TOOLS/test.sh" --guest desktop ${update:+--fresh} >"$log" 2>&1; then
    echo "golden: guest: desktop ok${update:+ (rewritten where changed)}"; pass=$((pass + 1))
  else
    echo "ERROR: golden: guest: $(grep -m1 'desktop.golden\|^ERROR' "$log" | cut -c1-300) (log: $log)"
    fail=$((fail + 1))
  fi
fi

if [ -n "$update" ]; then
  changed=$(git -C "$SYS" status --short -- '*goldens/*' | wc -l)
  echo "golden: $changed golden files changed in system (git -C system status -- '*goldens/*')"
fi
echo "RESULT: pass=$pass fail=$fail"
[ "$fail" = 0 ]
