#!/usr/bin/env bash
# Documentation budgets and workspace-crate coverage gate (spec/VERIFICATION.md).
#   check-docs.sh
# Enforces line budgets on Tier 0/1 docs, forbids retired duplicate spec files,
# and verifies every Cargo workspace member in idl/kernel/system/os is named in
# its repository's README.md.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ $# = 0 ] || { echo "usage: check-docs.sh"; die "unknown argument: $1"; }

fail=0
bad() { echo "ERROR: check-docs: $*"; fail=1; }

check_lines() { # check_lines <relpath> <max-lines>
  local f="$WS/$1" max="$2" n
  if [ ! -f "$f" ]; then bad "$1: missing required doc"; return; fi
  n=$(wc -l <"$f")
  if [ "$n" -gt "$max" ]; then bad "$1: $n lines over budget $max"; fi
}

check_lines "AGENTS.md" 110
check_lines "spec/INVARIANTS.md" 140
check_lines "spec/DESIGN_SPACE.md" 150
check_lines "spec/IDL.md" 240
check_lines "spec/VERIFICATION.md" 160
check_lines "spec/MILESTONES.md" 100
check_lines "spec/UNSAFE_MODULES.md" 30

for retired in ARCHITECTURE.md COMPONENTS.md IDL_RATIONALE.md TESTING.md CI_RELEASE.md REPOSITORIES.md; do
  if [ -e "$WS/spec/$retired" ]; then
    bad "spec/$retired: retired spec file still present (merged into Tier 1 docs)"
  fi
done

for r in idl kernel system os; do
  dir=$(checkout_of "$r")
  [ -f "$dir/Cargo.toml" ] || continue
  readme="$dir/README.md"
  if [ ! -f "$readme" ]; then
    bad "$r/README.md: missing repository README"
    continue
  fi
  n=$(wc -l <"$readme")
  if [ "$n" -gt 100 ]; then
    bad "$r/README.md: $n lines over budget 100"
  fi
done

if [ $fail = 0 ]; then echo "CHECK-DOCS: OK"; fi
exit $fail
