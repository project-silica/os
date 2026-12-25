#!/usr/bin/env bash
set -euo pipefail

TOOLS=$(cd "$(dirname "$0")" && pwd)
source "$TOOLS/lib/common.sh"

[ $# = 2 ] && [ -f "$1" ] || die "usage: tools/patched-crates.sh <Cargo.lock> <output directory>"
lock=$1
crates=${SILICA_CRATES:-$TOOLS/../crates}
mkdir -p "$2"
out=$(cd "$2" && pwd)

named() {
  sed -n '1s/^crate \([A-Za-z0-9_-]* [0-9A-Za-z.+-]* [0-9a-f]\{64\}\)$/\1/p' "$1" | grep . ||
    die "$1: its first line does not name a crate" >&2
}

prepare() (
  patch=$1 key=$(basename "$1" .patch) crate=
  names=$(named "$patch")
  read -r name version sum <<<"$names"
  cmp -s "$patch" "$out/$key/.patched-by" && exit 0
  work=$(mktemp -d "$out/.$key.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  for crate in "${CARGO_HOME:-$HOME/.cargo}"/registry/cache/*/"$name-$version.crate" "$work/crate"; do
    [ "$crate" != "$work/crate" ] ||
      curl -fsSL --retry 3 --proto '=https' -o "$crate" "https://static.crates.io/crates/$name/$name-$version.crate"
    [ ! -f "$crate" ] || ! sha256sum -c --quiet --status <<<"$sum  $crate" || break
    crate=
  done
  [ -n "$crate" ] || die "$name $version is not the crate $patch was made for"
  mkdir "$work/source"
  tar -xzf "$crate" -C "$work/source" --strip-components=1 --no-same-owner
  patch -d "$work/source" -p1 -s --fuzz=0 --no-backup-if-mismatch <"$patch" >&2 || die "$patch does not apply"
  cp "$patch" "$work/source/.patched-by"
  rm -rf "${out:?}/$key"
  mv "$work/source" "$out/$key"
)

locked() { awk -v n="name = \"$1\"" '$0 == n { getline; gsub(/version = |"/, ""); print }' "$lock"; }
line() { sed -E 's/^(0\.0\.[0-9]+|0\.[1-9][0-9]*|[1-9][0-9]*).*/\1/' <<<"$1"; }

patches=()
for patch in "$crates"/*.patch; do
  names=$(named "$patch")
  read -r name version _ <<<"$names"
  while read -r other; do
    if [ "$other" = "$version" ]; then patches+=("$patch")
    elif [ -n "$other" ] && [ "$(line "$other")" = "$(line "$version")" ]; then
      echo "note: $lock has $name $other; Silica changes $version" >&2
    fi
  done <<<"$(locked "$name")"
done

jobs=()
for patch in "${patches[@]}"; do
  prepare "$patch" & jobs+=($!)
done
failed=0
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
[ "$failed" = 0 ] || exit 1

{
  echo '[patch.crates-io]'
  for patch in "${patches[@]}"; do
    key=$(basename "$patch" .patch) names=$(named "$patch")
    printf '"%s" = { package = "%s", path = "%s" }\n' "$key" "${names%% *}" "$out/$key"
  done
} >"$out/config.toml.new"
if cmp -s "$out/config.toml.new" "$out/config.toml"; then rm "$out/config.toml.new"
else mv "$out/config.toml.new" "$out/config.toml"; fi
