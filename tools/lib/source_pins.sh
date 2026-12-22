# shellcheck shell=bash
# Compiler sources are optional siblings, separate from the image manifest.
# Never take a checkout name or remote URL from an unvalidated lock file.
source_repos=(toolchain llvm-project mlibc rust)
rust_modules=(library/backtrace src/tools/cargo)
declare -A source_pins=()

# A detached repack in a shallow submodule can keep writing at the old
# path after the tree is renamed. Complete maintenance inside the stage.
source_git() {
  git -c maintenance.autoDetach=false -c gc.autoDetach=false "$@"
}

source_revision() {
  awk -v r="$1" -v optional="${2:-}" '
    $1 == r { count++; if (NF == 2 && $2 ~ /^[0-9a-f]{40}$/) pin = $2 }
    END {
      if (!count && optional == "optional") exit 0
      if (count != 1 || !length(pin)) exit 1
      print pin
    }
  ' "$WS/bootstrap.pins"
}

read_source_pins() {
  local r count=0
  # The optional lock augments a bootable image. A well-formed compiler
  # section cannot compensate for a truncated or ambiguous image lock.
  for r in os $(manifest_repos); do
    if [ "$r" != os ] && [ "$(manifest_get "$r" milestone)" != 0 ]; then continue; fi
    source_revision "$r" >/dev/null || die "need exactly one valid $r revision in bootstrap.pins"
  done
  for r in "${source_repos[@]}"; do
    source_pins[$r]=$(source_revision "$r" optional) || die "need exactly one valid $r revision in bootstrap.pins"
    [ -z "${source_pins[$r]}" ] || count=$((count + 1))
  done
  # Only an explicit first pin can start with no compiler entries. A
  # truncated or mixed lock file must never be silently regenerated.
  if [ "${1:-}" = allow-absent ] && [ "$count" = 0 ]; then return 0; fi
  [ "$count" = "${#source_repos[@]}" ] || die "incomplete compiler revisions in bootstrap.pins"
}

check_rust_sources() {
  local dir=$1 path line rev
  # The sibling LLVM supplies Rust's backend. The other two sources
  # live in the Rust tree. An uninitialised gitlink looks clean to status.
  for path in src/llvm-project "${rust_modules[@]}"; do
    line=$(git -C "$dir" ls-tree HEAD -- "$path") || die "cannot read rust/$path"
    rev=${line#160000 commit }
    rev=${rev%%$'\t'*}
    [[ "$rev" =~ ^[0-9a-f]{40}$ && "$line" = "160000 commit $rev"$'\t'"$path" ]] ||
      die "rust/$path is not a gitlink"
    if [ "$path" = src/llvm-project ]; then
      [ "$rev" = "${source_pins[llvm-project]}" ] || die "Rust's LLVM gitlink does not match llvm-project"
    else
      [ -e "$dir/$path/.git" ] && [ "$(git -C "$dir/$path" rev-parse --show-toplevel)" = "$dir/$path" ] &&
        [ "$(git -C "$dir/$path" rev-parse --verify HEAD)" = "$rev" ] ||
        die "rust/$path must be checked out at $rev"
    fi
  done
}

prepare_source_tree() {
  local r=$1 dir=$2
  [ "$r" = rust ] || return 0
  source_git -C "$dir" submodule update -q --init --checkout --depth=1 -- "${rust_modules[@]}" ||
    die "cannot check out Rust's pinned backtrace and Cargo sources"
  check_rust_sources "$dir"
}

check_source_trees() {
  local r dir rev status
  for r in "${source_repos[@]}"; do
    dir=$WS/$r
    [ -e "$dir/.git" ] && [ "$(git -C "$dir" rev-parse --show-toplevel)" = "$dir" ] ||
      die "$r is not its own checkout"
    rev=$(git -C "$dir" rev-parse --verify HEAD) || die "cannot read $r HEAD"
    [ "$rev" = "${source_pins[$r]}" ] || die "$r is at $rev, expected ${source_pins[$r]} (checkout left intact)"
    status=$(git -C "$dir" status --porcelain --untracked-files=all --ignore-submodules=none) ||
      die "cannot inspect $r"
    [ -z "$status" ] || die "$r has modified or untracked files"
  done
  check_rust_sources "$WS/rust"
}
