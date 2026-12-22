#!/usr/bin/env bash
# Clone or update every repository in os/manifest.toml next to the workshop,
# then generate the local Cargo path overrides. Called by bootstrap.sh on a
# fresh clone.
#   sync.sh            clone missing repos at their pinned commit; existing
#                      clones are left on their branch (never reset)
#   sync.sh --update   also fetch existing clones (needs the network)
#   sync.sh --toolchain   also acquire and verify the pinned compiler sources
# Writes target/cargo-patch.toml: a [patch."<url>"] section per repository
# pointing every crate at its local clone. Tools pass it to Cargo.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
update=0 toolchain=0
case "$#:${1:-}" in
  0:) ;;
  1:--update) update=1 ;;
  1:--toolchain)
    # shellcheck source=lib/source_pins.sh
    . "$TOOLS/lib/source_pins.sh"
    read_source_pins
    toolchain=1 ;;
  *) die "usage: sync.sh [--update|--toolchain]" ;;
esac
net() { git -c protocol.allow=always "$@"; }
clone_at_pin() (
  local stage
  stage=$(mktemp -d "$WS/target/checkout-$r.XXXXXX") || return 1
  trap 'rm -rf -- "${stage:?}"' EXIT
  net clone --quiet --no-checkout "$url" "$stage" || return 1
  git -C "$stage" checkout --quiet -B main "$pin" || return 1
  # An empty destination is allowed. A writer that populates it while
  # Git runs wins the name. Only this checkout's private stage is ours.
  if [ -d "$dir" ]; then rmdir -- "$dir" || return 1; fi
  mv -nT "$stage" "$dir" && [ ! -e "$stage" ] || return 1
  trap - EXIT
)
fail=0
for r in $(manifest_repos); do
  url=$(manifest_get "$r" url); pin=$(manifest_get "$r" commit); m=$(manifest_get "$r" milestone)
  dir=$WS/$r
  if [ -e "$dir/.git" ]; then
    if [ $update = 1 ]; then net -C "$dir" fetch --quiet "$url" 2>/dev/null || echo "SKIP: sync: cannot fetch $r (no network?)"; fi
    if [ -n "$pin" ] && ! git -C "$dir" cat-file -e "$pin^{commit}" 2>/dev/null; then
      echo "ERROR: sync: $r lacks pinned commit $pin"; fail=1
    fi
    continue
  fi
  [ "${m:-0}" -le "$(milestone)" ] || continue
  if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; } || [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
    echo "ERROR: sync: $dir exists and is not a clone of $r; move it away"; fail=1; continue
  fi
  if clone_at_pin 2>/dev/null; then
    echo "sync: cloned $r at ${pin:0:12}"
  else
    echo "ERROR: sync: cannot clone $r from $url"; fail=1
  fi
done
if [ "$toolchain" = 1 ] && [ "$fail" = 0 ]; then
  for r in "${source_repos[@]}"; do
    dir=$WS/$r
    # Never reset a developer's branch or publish a partial checkout.
    if [ -e "$dir" ] || [ -L "$dir" ]; then continue; fi
    pin=${source_pins[$r]}
    tmp=$(mktemp -d "$WS/target/source-$r.XXXXXX") || die "cannot stage $r"
    trap 'rm -rf "${tmp:?}"' EXIT
    git init -q -b main "$tmp" &&
      git -C "$tmp" remote add origin "https://github.com/project-silica/$r.git" &&
      source_git -C "$tmp" fetch -q --no-tags --depth=1 origin "$pin" &&
      source_git -C "$tmp" checkout -q -B main "$pin" &&
      prepare_source_tree "$r" "$tmp" &&
      mv -nT "$tmp" "$dir" && [ ! -e "$tmp" ] || die "cannot clone $r at $pin"
    trap - EXIT
    echo "sync: cloned $r at ${pin:0:12}"
  done
  check_source_trees
fi
if [ -w "$WS/target" ] || mkdir -p "$WS/target" 2>/dev/null; then
  patch_config "$WS/target/cargo-patch.toml" && echo "sync: wrote target/cargo-patch.toml"
fi
# CI may supply a checkout from a matching branch before sync runs. A
# manifest pin only identifies what we would clone, not what will be built.
if [ "$fail" = 0 ]; then
  for r in workshop $(all_repos); do
    dir=$WS/$r; [ "$r" != workshop ] || dir=$WS
    [ -e "$dir/.git" ] || continue
    head=$(git -C "$dir" rev-parse --verify HEAD) || die "cannot identify $r"
    changes=$(git -C "$dir" status --porcelain --untracked-files=normal --ignore-submodules=none) ||
      die "cannot inspect $r"
    echo "sync: HEAD $r $head${changes:+ modified}"
  done
fi
[ $fail = 0 ] && echo "SYNC: OK"
exit $fail
