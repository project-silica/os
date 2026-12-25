#!/usr/bin/env bash
set -euo pipefail
tools=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/trusted_roots.XXXXXX")
trap 'rm -rf -- "${fx:?}"' EXIT
bad() { echo "ERROR: trusted-roots: $*"; exit 1; }
eval "$(sed -n '/^trusted_roots() {$/,/^}$/p' "$tools/lib/build.sh")"
[ "$(type -t trusted_roots)" = function ] || bad "a desktop image takes any file of roots, or none"
os=$fx/os
fresh() { rm -rf "${os:?}" "${fx:?}/to"; mkdir -p "$os/vendor"; cp -r "$tools/../vendor/mozilla-roots" "$os/vendor/"; }
fresh
trusted_roots "$os" "$fx/to" || bad "the pinned roots are refused"
cmp "$os/vendor/mozilla-roots/cacert.pem" "$fx/to/ca-certificates.pem" || bad "the image has other roots than the pinned ones"
grep -q 'Mozilla Public License' "$fx/to/ca-certificates.pem" || bad "the image lacks the licence notice"
refused() {
  if trusted_roots "$os" "$fx/to" >"$fx/log" 2>&1; then bad "$1 is accepted"; fi
  [ ! -e "$fx/to/ca-certificates.pem" ] || bad "$1 is refused and copied all the same"
}
fresh
openssl req -x509 -newkey ed25519 -nodes -subj /CN=Foreign -keyout "$fx/key" -out "$fx/foreign.pem" 2>/dev/null
cat "$fx/foreign.pem" >>"$os/vendor/mozilla-roots/cacert.pem"
refused "a root that is not Mozilla's"
fresh; rm "$os/vendor/mozilla-roots/cacert.pem"
refused "a missing file"
fresh; : >"$os/vendor/mozilla-roots/SHA256SUMS"
refused "a file no checksum names"
echo "trusted roots: ok"
