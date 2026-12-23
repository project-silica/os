#!/usr/bin/env bash
# Test for tools/patched-crates.sh, on a crate and a Cargo cache of its own.
# One "ERROR:" line per failed check.
set -uo pipefail
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/patched.XXXX") || exit 2
trap 'rm -rf "$FX"' EXIT
fails=0
bad() { echo "ERROR: patched-crates-test: $1"; fails=$((fails + 1)); }

# Two crates: one in Cargo's cache, one to be fetched.
export CARGO_HOME=$FX/home
cache=$CARGO_HOME/registry/cache/index
mkdir -p "$cache" "$FX/bin" "$FX/crates" "$FX/patches"
for name in near far; do
  mkdir -p "$FX/$name-1.0.0+x"
  printf 'one\ntwo\nthree\n' >"$FX/$name-1.0.0+x/lib.rs"
  tar -czf "$FX/crates/$name.crate" -C "$FX" "$name-1.0.0+x"
done
cp "$FX/crates/near.crate" "$cache/near-1.0.0+x.crate"
cat >"$FX/bin/curl" <<EOF
#!/bin/bash
echo "\${!#}" >>"$FX/fetched"
while [ "\$1" != -o ]; do shift; done
cp "$FX/crates/far.crate" "\$2"
EOF
chmod +x "$FX/bin/curl"
export PATH=$FX/bin:$PATH

sum() { sha256sum <"$1" | cut -d' ' -f1; }
patch_of() { # patch_of <name> <sum> <old line> <new line>
  printf 'crate %s 1.0.0+x %s\n--- a/lib.rs\n+++ b/lib.rs\n@@ -1,3 +1,3 @@\n one\n-%s\n+%s\n three\n' "$@" >"$FX/patches/$1.patch"
}
run() { "$TOOLS/patched-crates.sh" "$FX/patches" "$FX/out" >"$FX/log" 2>&1; }
left() { find "$FX/out" -mindepth 1 -maxdepth 1 -name '.*'; }

near=$(sum "$FX/crates/near.crate") far=$(sum "$FX/crates/far.crate")
patch_of near "$near" two TWO
patch_of far "$far" two 2
run || bad "two good patches: $(cat "$FX/log")"
[ "$(sed -n 2p "$FX/out/near/lib.rs")" = TWO ] || bad "the cached crate is not patched"
[ "$(sed -n 2p "$FX/out/far/lib.rs")" = 2 ] || bad "the fetched crate is not patched"
[ "$(cat "$FX/fetched")" = "https://static.crates.io/crates/far/far-1.0.0+x.crate" ] || bad "fetched: $(cat "$FX/fetched")"
grep -Fqx "\"near\" = { package = \"near\", path = \"$FX/out/near\" }" "$FX/out/config.toml" || bad "config.toml: $(cat "$FX/out/config.toml")"
[ -z "$(left)" ] || bad "left behind: $(left)"

# Again: nothing is fetched, and nothing is newer than it was.
touch "$FX/then"
run || bad "again: $(cat "$FX/log")"
[ "$(wc -l <"$FX/fetched")" = 1 ] || bad "fetched again"
[ -z "$(find "$FX/out" -mindepth 1 -newer "$FX/then")" ] || bad "made again: $(find "$FX/out" -mindepth 1 -newer "$FX/then")"

# A patch that changed is applied to the crate as published.
patch_of near "$near" two zwei
run && [ "$(sed -n 2p "$FX/out/near/lib.rs")" = zwei ] || bad "a changed patch: $(cat "$FX/log")"

# Another file by that name, in the cache or from the server, is refused.
patch_of near "$(sum /dev/null)" two drei
run && bad "took a cached crate with another checksum"
patch_of near "$near" two zwei
patch_of far "$near" two 3
run && bad "took a fetched crate with another checksum"
grep -q 'far 1.0.0+x is not the crate' "$FX/log" || bad "does not say which crate is another: $(cat "$FX/log")"
[ "$(sed -n 2p "$FX/out/far/lib.rs")" = 2 ] || bad "a refused crate replaced a good one"
[ -z "$(left)" ] || bad "left behind by a refusal: $(left)"

# So are a patch for other lines, and one that names no crate.
patch_of far "$far" deux 2
run && bad "applied a patch that does not fit"
sed -i 1d "$FX/patches/far.patch"
run && bad "took a patch that names no crate"
grep -q 'does not name a crate' "$FX/log" || bad "does not say what the patch lacks: $(cat "$FX/log")"

[ "$fails" = 0 ] || exit 1
echo "patched-crates-test: OK"
