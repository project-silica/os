#!/usr/bin/env bash
# Structural documentation and retired-spec gate (spec/VERIFICATION.md).
#   check-docs.sh
# Verifies required Tier 0/1 docs and repository READMEs exist, that every
# Rust block in docs/ is a built program or a marked excerpt (below), validates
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

# Rust in the published docs is either a program the system builds or an
# excerpt said to be one: a block opened with ```rust file=<path> must be,
# byte for byte, that file of the workshop (a binary of a crate the guest
# build compiles, such as system/sdk/examples), so a documented program always
# compiles; one opened with ```rust fragment is an excerpt. Plain ```rust is
# neither and is refused.
while IFS= read -r -d '' doc; do
  rel=${doc#"$WS"/}
  while IFS= read -r err; do
    [ -n "$err" ] && bad "$rel: $err"
  done < <(awk -v ws="$WS" '
    function flush() {
      if (path == "") return
      f = ws "/" path; want = ""; n = 0
      while ((getline line < f) > 0) { want = want line "\n"; n++ }
      close(f)
      if (n == 0) printf "line %d: file=%s: no such file (or it is empty)\n", start, path
      else if (want != got) printf "line %d: the block differs from %s (copy the file into the doc)\n", start, path
      path = ""
    }
    /^```rust/ && !inside {
      inside = 1; start = NR; got = ""; path = ""
      if ($0 ~ /^```rust file=[^ ]+$/) { path = substr($0, 14) }
      else if ($0 != "```rust fragment") printf "line %d: a rust block must say file=<path of a built program> or fragment: %s\n", NR, $0
      next
    }
    /^```/ && inside { inside = 0; flush(); next }
    inside { got = got $0 "\n" }
  ' "$doc")
done < <(find "$WS/docs" -name '*.md' -print0 | sort -z)

if [ $fail = 0 ]; then echo "CHECK-DOCS: OK"; fi
exit $fail
