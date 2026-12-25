#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
[ $# = 0 ] || { echo "usage: check-deps.sh"; die "unknown argument: $1"; }
fail=0
bad() { echo "ERROR: check-deps: $*"; fail=1; }

norm_url() {
  local u=${1#git+}
  u=${u%%[?#]*}; u=${u,,}
  u=${u#*://}; u=${u#*@}; u=${u#www.}
  u=${u%/}; u=${u%.git}; u=${u%/}
  echo "$u"
}
declare -A URL_REPO=()
for r in $(all_repos); do
  u=$(manifest_get "$r" url 2>/dev/null) && [ -n "$u" ] && URL_REPO[$(norm_url "$u")]=$r
done
repo_of_url() {
  local n; n=$(norm_url "$1")
  if [ -n "${URL_REPO[$n]:-}" ]; then echo "${URL_REPO[$n]}"; return; fi
  case "$n" in github.com/project-silica/*) n=${n#github.com/project-silica/}; echo "${n%%/*}" ;; esac
}
allowed() {
  case "$1:$2" in
    idl:*) return 1 ;;
    *:os | *:workshop) return 1 ;;
    kernel:idl) return 0 ;;
    kernel:*) return 1 ;;
    os:*) return 0 ;;
    *:idl) return 0 ;;
    *:kernel) case "$3" in libsys | silica-formats | silica-accel) ;; *) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}
repo_of_path() {
  local q dir
  for q in $(all_repos); do
    dir=$(realdir "$(checkout_of "$q")") || continue
    case "$1/" in "$dir"/*) echo "$q"; return ;; esac
  done
}
check_manifest() {
  local r=$1 d=$2 mf=$3 kind=$4 meta
  meta=$(cd "$d" && cargo metadata --no-deps --format-version 1 --offline --manifest-path "$mf" 2>/dev/null) || {
    if [ "$kind" = root ]; then bad "$r: cargo metadata failed"; else echo "WARNING: check-deps: $r: cannot read ${mf#"$d"/}, skipped"; fi
    return
  }
  SEEN+=$'\n'$(jq -r '.packages[].manifest_path' <<<"$meta")$'\n'
  local pkg dep src path to
  while IFS=$'\t' read -r pkg dep src path; do
    if [ "$r" = kernel ] && [ "$dep" = silica-accel ]; then
      bad "$r/$pkg depends on silica-accel, which is for programs only (not allowed: tools/check-deps.sh)"
      continue
    fi
    if [ "$path" != - ]; then
      path=$(realdir "$path" || echo "$path")
      case "$path/" in
        "$d"/*) ;;
        *)
          to=$(repo_of_path "$path")
          if [ -z "$to" ]; then bad "$r/$pkg: path dependency $dep leaves the repository for a place that is no repository of the workshop ($path)"
          elif ! allowed "$r" "$to" "$dep"; then bad "$r/$pkg depends on $to/$dep (not allowed: spec/SPEC.md section 4, Dependencies)"; fi ;;
      esac
    fi
    case "$src" in
      git+*)
        to=$(repo_of_url "$src")
        [ -n "$to" ] || continue
        allowed "$r" "$to" "$dep" || bad "$r/$pkg depends on $to/$dep (not allowed: spec/SPEC.md section 4, Dependencies)" ;;
    esac
  done < <(jq -r '.packages[] | .name as $p | .dependencies[] | [$p, .name, (.source // "-"), (.path // "-")] | @tsv' <<<"$meta")
}
check_vendored() {
  local r=$1 d=$2 f c list known crate sum files path
  local -a locks=()
  mapfile -t locks < <(find "$d" \( -name .git -o -name target -o -name vendor -o -name node_modules \) -prune -o -name Cargo.lock -type f -print | LC_ALL=C sort)
  [ ${#locks[@]} -gt 0 ] || return 0
  while IFS= read -r c; do bad "$r: ${c#"$d"/} has no checksum"; done < <(awk '
    function done_() { if (reg && !sum) print FILENAME_ ": " name; reg = sum = 0 }
    FNR == 1 { done_(); FILENAME_ = FILENAME }
    /^\[\[package\]\]/ { done_() }
    /^name = / { name = $3 }
    /^source = "registry/ { reg = 1 }
    /^checksum = "[0-9a-f]+"$/ { sum = 1 }
    END { done_() }' "${locks[@]}")
  known=$(sed -n 's/^checksum = "\([0-9a-f]\{64\}\)"$/\1/p' "${locks[@]}" | sort -u)
  while IFS= read -r list; do
    crate=$(dirname "$list")
    IFS=$'\t' read -r sum files < <(jq -r '[.package // "-", (.files | length)] | @tsv' "$list")
    grep -qxF -- "$sum" <<<"$known" || bad "$r: ${crate#"$d"/} is not a package any Cargo.lock names (checksum: $sum)"
    if [ "$files" = 0 ]; then
      while IFS= read -r f; do
        [ -z "$(sed 's|//.*||' "$f" | tr -d '[:space:]')" ] || bad "$r: ${f#"$d"/} is code in a crate that lists no files"
      done < <(find "$crate" -type f ! -name .cargo-checksum.json ! -name Cargo.toml)
      continue
    fi
    while IFS= read -r f; do bad "$r: ${crate#"$d"/}/$f is not the published file"; done < <(
      cd "$crate" && jq -r '.files | to_entries[] | "\(.value)  \(.key)"' .cargo-checksum.json |
        LC_ALL=C sha256sum --check --quiet 2>/dev/null | sed 's/: FAILED.*//'
      comm -13 <(jq -r '.files | keys[]' .cargo-checksum.json | LC_ALL=C sort) \
        <(find . -type f ! -path ./.cargo-checksum.json -printf '%P\n' | LC_ALL=C sort))
  done < <(find "$d" \( -name .git -o -name target -o -name node_modules \) -prune -o -path '*/vendor/*/.cargo-checksum.json' -type f -print | LC_ALL=C sort)
}
for r in $(all_repos); do
  d=$(realdir "$(checkout_of "$r")") || continue
  check_vendored "$r" "$d"
  [ -f "$d/Cargo.toml" ] || continue
  SEEN=
  check_manifest "$r" "$d" "$d/Cargo.toml" root
  while IFS= read -r mf; do
    case "$SEEN" in *$'\n'"$mf"$'\n'*) continue ;; esac
    check_manifest "$r" "$d" "$mf" nested
  done < <(find "$d" \( -name .git -o -name target -o -name vendor -o -name node_modules \) -prune -o -name Cargo.toml -type f -print | LC_ALL=C sort)
done
[ $fail = 0 ] && echo "CHECK-DEPS: OK"
exit $fail
