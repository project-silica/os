#!/usr/bin/env bash
# rustc for what goes into an image (Cargo's RUSTC_WRAPPER): the same bytes
# from every directory.
#   rustc.sh <rustc> <arguments>...
#
# SILICA_PATHS lists the directories a build's files are in, one
# <directory>=<name> to a line, a directory inside another after it.
#
# A path of the build shows in its output twice. In the paths the compiler
# writes: those are mapped to their names. And in the names of a crate's
# symbols, which follow -Cmetadata: Cargo hashes the absolute path of a crate
# outside the workspace (../kernel, ../idl) into it, and into that of every
# crate built on it. Here it is a hash of what is compiled: the command, with
# the directories named and without where its output and its libraries lie.
# (Cargo's trim-paths would do both, and is not in a stable Cargo.)
set -euo pipefail
rustc=$1; shift
# Cargo asking about the compiler, not compiling.
[ -n "${CARGO_CRATE_NAME:-}" ] || exec "$rustc" "$@"
named=$(printf '%s\n' "$@")
remap=()
while IFS='=' read -r dir name; do
  [ -n "$dir" ] || continue
  named=${named//"$dir"/"$name"}
  remap+=("--remap-path-prefix=$dir=$name")
done <<<"${SILICA_PATHS:-}"
hash=$(
  {
    echo "$CARGO_PKG_NAME $CARGO_PKG_VERSION"
    # An option and its value are two lines, or one.
    awk '
      skip { skip = 0; next }
      $0 == "-C" { option = 1; next }
      option { option = 0; if ($0 ~ /^(metadata|extra-filename|incremental|linker)=/) next; print "-C" $0; next }
      $0 == "--out-dir" || $0 == "-L" { skip = 1; next }
      $0 == "--extern" { extern = 1; next }
      extern { extern = 0; sub(/=.*/, ""); print "--extern " $0; next }
      /^--(error-format|json|diagnostic-width|color)/ { next }
      { print }' <<<"$named"
  } | sha256sum
)
args=()
for a in "$@"; do
  case $a in
    metadata=*) a=metadata=${hash:0:16} ;;
  esac
  args+=("$a")
done
exec "$rustc" "${args[@]}" "${remap[@]+"${remap[@]}"}" --remap-path-scope=object
