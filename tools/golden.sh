#!/usr/bin/env bash
# Golden images (spec/VERIFICATION.md section 2): every approved picture of a
# screen, checked or rewritten in one place.
#   golden.sh [--update] [--host | --guest]
# Host goldens: `cargo test` of each system crate with a goldens/ directory
# (silica_golden::assert_golden!; host-only crates, not guest checks).
# Guest goldens: the desktop guest test, whose desktopcheck shows its screens
# on the console port (os/host-tools `screen golden`;
# system/checks/desktopcheck/goldens/).
# --update rewrites goldens from what the code renders now
# (SILICA_GOLDEN_UPDATE=1) and removes guest goldens no screen shows any more;
# then review the images (git status lists them) and commit them with the
# change: approving the PR approves the pictures.
# Actual and diff images of a mismatch: target/golden/ (host) and beside the
# desktop guest's logs (guest).
# Output: one line per crate or guest run, then "RESULT: pass= fail=".
# Exit 0 when every golden matched (or was rewritten), 1 otherwise.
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
  # Crates (by package name) that keep goldens and are not guest checks.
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
  # Rewriting runs the guest again even when a pass on these inputs is held.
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
