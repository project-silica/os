#!/usr/bin/env bash
set -euo pipefail
rustc=$1; shift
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
