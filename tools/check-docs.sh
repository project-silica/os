#!/usr/bin/env bash
# Structural check for machine-parsed spec tables and compiled doc examples.
#   check-docs.sh
# Validates spec/UNSAFE_MODULES.md table syntax (parsed by test.sh and CI) and
# verifies every ```rust file=<path> block in docs/ matches its compiled file.
# Every document of spec/ or docs/ that a repository's files name must exist.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ $# = 0 ] || { echo "usage: check-docs.sh"; die "unknown argument: $1"; }

fail=0
bad() { echo "ERROR: check-docs: $*"; fail=1; }

if [ ! -f "$WS/spec/UNSAFE_MODULES.md" ]; then
  bad "spec/UNSAFE_MODULES.md: missing machine-parsed unsafe allowlist"
else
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

# Verify every ```rust file=<path> block in docs/ matches the compiled source file.
if [ -d "$WS/docs" ]; then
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
      /^```rust file=[^ ]+$/ && !inside {
        inside = 1; start = NR; got = ""; path = substr($0, 14)
        next
      }
      /^```/ && inside { inside = 0; flush(); next }
      inside { got = got $0 "\n" }
    ' "$doc")
  done < <(find "$WS/docs" -name '*.md' -print0 | sort -z)
fi

# A document that is moved or merged into another leaves no reference behind.
# Vendored crates name their own; the check's own test names made-up ones.
for repo in idl kernel system os .github; do
  [ -e "$WS/$repo/.git" ] || continue
  while IFS=: read -r file line doc; do
    [ -e "$WS/$doc" ] || [ -e "$WS/$repo/$doc" ] || bad "$repo/$file:$line: names $doc, which does not exist"
  done < <(git -C "$WS/$repo" grep -noE '\b(spec|docs)/[A-Za-z0-9_-]+\.(md|toml)\b' -- ':!vendor/*/*' ':!tools/tests/check_docs.sh')
done

if [ $fail = 0 ]; then echo "CHECK-DOCS: OK"; fi
exit $fail
