#!/usr/bin/env bash
# The crates a port changes, made from the published ones:
#
#   tools/patched-crates.sh <directory of patches> <output directory>
#   cargo --config <output directory>/config.toml ...
#
# A patch's first line names what it changes:
#
#   crate <name> <version> <sha256 of the published .crate>
#
# So a port keeps its changes and no copy of anybody's source. The crate comes
# from Cargo's own cache or from crates.io, and only that very file is taken.
# A patch applies exactly or not at all.
set -euo pipefail

TOOLS=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$TOOLS/lib/common.sh"

[ $# = 2 ] || die "usage: tools/patched-crates.sh <directory of patches> <output directory>"
patches=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)

# named <patch>: the crate's name, version and checksum.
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

jobs=()
for patch in "$patches"/*.patch; do
  prepare "$patch" & jobs+=($!)
done
failed=0
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
[ "$failed" = 0 ] || exit 1

{
  echo '[patch.crates-io]'
  for patch in "$patches"/*.patch; do
    key=$(basename "$patch" .patch) names=$(named "$patch")
    printf '"%s" = { package = "%s", path = "%s" }\n' "$key" "${names%% *}" "$out/$key"
  done
} >"$out/config.toml.new"
# Unchanged, it keeps its time, and Cargo its work.
if cmp -s "$out/config.toml.new" "$out/config.toml"; then rm "$out/config.toml.new"
else mv "$out/config.toml.new" "$out/config.toml"; fi
