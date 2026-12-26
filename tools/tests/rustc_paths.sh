#!/usr/bin/env bash
set -euo pipefail
tools=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/rustc-paths.XXXXXX")
trap 'rm -rf -- "${fx:?}"' EXIT
bad() { echo "ERROR: rustc paths: $*"; exit 1; }
ws=${SILICA_WS:-$(cd "$tools/../.." && pwd -P)}
RUSTUP_TOOLCHAIN=$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$ws/os/rust-toolchain.toml")
export RUSTUP_TOOLCHAIN

compile() {
  local dir=$fx/$1 metadata=$2 wrapper=$3; shift 3
  mkdir -p "$dir/out"
  [ -f "$dir/lib.rs" ] || cat >"$dir/lib.rs" <<'RS'
#[inline(never)]
pub fn place(at: usize) -> u8 { [1u8, 2, 3][at] }
pub fn file() -> &'static str { file!() }
RS
  CARGO_CRATE_NAME=probe CARGO_PKG_NAME=probe CARGO_PKG_VERSION=1.0.0 SILICA_PATHS="$dir=/silica/probe" \
    ${wrapper:+"$wrapper"} rustc --crate-name probe --crate-type rlib --edition 2024 "$dir/lib.rs" --emit obj \
    -C "metadata=$metadata" -C extra-filename=-x --out-dir "$dir/out" -L "dependency=$dir/out" "$@"
}
same() { cmp -s "$fx/$1/out/probe-x.o" "$fx/$2/out/probe-x.o"; }

compile plain-a 1111 ""; compile plain-b 2222 ""
! same plain-a plain-b || bad "the compiler alone hides the directory: this test shows nothing"
compile a 1111 "$tools/lib/rustc.sh"; compile longer/b 2222 "$tools/lib/rustc.sh"
same a longer/b || bad "two directories, two results"
if grep -q "$fx" "$fx/a/out/probe-x.o"; then bad "the object names the directory it was built in"; fi

compile c 1111 "$tools/lib/rustc.sh" --cfg other
symbols() { strings "$fx/$1/out/probe-x.o" | grep '5probe5place' | sort -u; }
[ -n "$(symbols a)" ] || bad "no symbol to compare"
[ "$(symbols a)" != "$(symbols c)" ] || bad "a crate with another feature has the same symbols"

if prefix=$(rustc +silica-native --print sysroot 2>/dev/null) && [ -d "$prefix/lib/rustlib/src/rust" ]; then
  cat >"$fx/sum.rs" <<'RS'
#![no_std]
#[inline(never)]
pub fn sum(of: &[u8]) -> u8 { of.iter().copied().sum() }
RS
  "$prefix/bin/rustc" --crate-type rlib --edition 2024 -C overflow-checks=on -O "$fx/sum.rs" --emit obj -o "$fx/sum.o"
  names=$(strings "$fx/sum.o" | grep '/library/core/') || bad "no name of the library's in this object: the test shows nothing"
  ! grep -v '^/rustc/' <<<"$names" || bad "a program names where Rust's sources lie: $names"
fi

[ "$("$tools/lib/rustc.sh" rustc -vV)" = "$(rustc -vV)" ] || bad "changed the answer to -vV"
echo 'rustc paths: ok'
