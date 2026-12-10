#!/usr/bin/env bash
# Structural documentation and retired-spec gate (spec/VERIFICATION.md).
#   check-docs.sh
# Verifies required Tier 0/1 docs and repository READMEs exist, validates
# spec/UNSAFE_MODULES.md table syntax, and forbids retired duplicate spec files.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ $# = 0 ] || { echo "usage: check-docs.sh"; die "unknown argument: $1"; }

fail=0
bad() { echo "ERROR: check-docs: $*"; fail=1; }

check_exists() { # check_exists <relpath>
  local f="$WS/$1"
  if [ ! -f "$f" ]; then bad "$1: missing required doc"; fi
}

check_exists "AGENTS.md"
check_exists "spec/INVARIANTS.md"
check_exists "spec/DESIGN_SPACE.md"
check_exists "spec/IDL.md"
check_exists "spec/VERIFICATION.md"
check_exists "spec/MILESTONES.md"
check_exists "spec/UNSAFE_MODULES.md"

if [ -f "$WS/spec/UNSAFE_MODULES.md" ]; then
  if ! grep -qE '^\|[[:space:]]*Repo[[:space:]]*\|[[:space:]]*Path[[:space:]]*\|' "$WS/spec/UNSAFE_MODULES.md" ||
     ! grep -qE '^\|[[:space:]]*-+[[:space:]]*\|[[:space:]]*-+[[:space:]]*\|' "$WS/spec/UNSAFE_MODULES.md"; then
    bad "spec/UNSAFE_MODULES.md: missing markdown table header/separator (| Repo | Path | ...)"
  else
    while IFS= read -r err; do
      [ -n "$err" ] && bad "spec/UNSAFE_MODULES.md: $err"
    done < <(awk -F'|' '
      /^\|/ {
        if ($0 ~ /^\|[[:space:]]*Repo[[:space:]]*\|/ || $0 ~ /^\|[[:space:]]*-+[[:space:]]*\|/) next
        if (NF < 5) { printf "line %d: expected 3 table columns\n", NR; next }
        repo = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", repo)
        path = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", path)
        if (repo !~ /^[a-z0-9._-]+$/) printf "line %d: invalid repo name \"%s\"\n", NR, repo
        if (path !~ /`[^`]+`/) printf "line %d: missing backticked path in \"%s\"\n", NR, path
      }' "$WS/spec/UNSAFE_MODULES.md")
  fi
fi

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
  fi
done

if [ $fail = 0 ]; then echo "CHECK-DOCS: OK"; fi
exit $fail
