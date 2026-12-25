#!/usr/bin/env bash
set -euo pipefail
usage="usage: $0 rust-source build-dir config bootstrap-argument..."
[ $# -ge 4 ] || { echo "$usage" >&2; exit 2; }
os=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
source=$1 build=$2 config=$3
shift 3
channel=$(sed -n 's/^channel *= *"\([^"]*\)"/\1/p' "$os/rust-toolchain.toml")
: "${channel:?no Rust version in rust-toolchain.toml}"
cd "$source"
RUSTC_BOOTSTRAP=1 RUSTC_WRAPPER="" RUSTFLAGS="" CARGO_TARGET_DIR="$build/bootstrap" \
  cargo "+$channel" build --locked --manifest-path src/bootstrap/Cargo.toml
exec "$build/bootstrap/debug/bootstrap" --config "$config" "$@"
