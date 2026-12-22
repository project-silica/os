#!/usr/bin/env bash
# Test for tools/toolchain.sh --prebuilt (tools/lib/prebuilt.sh): it installs
# only the archive os/manifest.toml names, whole or not at all, and never
# over a toolchain built here. The download is a fake curl's.
set -euo pipefail
src=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/prebuilt.XXXXXX")
trap 'rm -rf -- "${fx:?}"' EXIT
bad() { echo "ERROR: prebuilt: $*"; exit 1; }
ws=$fx/ws
mkdir -p "$ws/os/tools" "$fx/bin" "$fx/made/sdk/native-rust/current/bin"
cp -r "$src/lib" "$src/toolchain.sh" "$ws/os/tools/"
echo x >"$ws/bootstrap.pins"
for d in llvm-silica sysroot-amd64-projectsilica-silica sysroot-aarch64-projectsilica-silica; do
  mkdir "$fx/made/sdk/$d"; echo published >"$fx/made/sdk/$d/file"
done
mkdir "$fx/made/sdk/llvm-silica/bin"
tool() { printf '#!/bin/sh\n%s\n' "$2" >"$fx/made/sdk/$1"; chmod +x "$fx/made/sdk/$1"; }
tool native-rust/current/bin/rustc 'echo rustc 1'
tool llvm-silica/bin/clang 'echo libmissing.so.2: cannot open shared object file >&2; exit 127'
tar --zstd -C "$fx/made" -cf "$fx/foreign" sdk
tool llvm-silica/bin/clang 'echo clang 1'
tar --zstd -C "$fx/made" -cf "$fx/good" sdk
echo 'something else' >"$fx/other"
cat >"$fx/bin/curl" <<'SH'
#!/bin/bash
while [ $# -gt 1 ]; do [ "$1" != -o ] || out=$2; shift; done
echo "$1" >>"$FX/urls"
[ -s "$FX/served" ] && cp "$(cat "$FX/served")" "$out"
SH
printf '#!/bin/bash\necho "$*" >>"$FX/rustup"\n' >"$fx/bin/rustup"
chmod +x "$fx/bin/"*
name() { printf 'toolchain = "bootstrap-1"\ntoolchain_sha256 = "%s"\n' "$1" >"$ws/os/manifest.toml"; }
install() { FX=$fx PATH=$fx/bin:$PATH SILICA_WS=$ws SILICA_CONTAINED=1 "$ws/os/tools/toolchain.sh" --prebuilt >"$fx/out" 2>&1; }
refused() { # refused <why the message must say>
  if install; then bad "installed: $1"; fi
  grep -q "$1" "$fx/out" || bad "want '$1', got: $(cat "$fx/out")"
  [ -z "$(ls -A "$ws/target/toolchains" 2>/dev/null)" ] && [ ! -e "$ws/target/llvm-silica" ] && [ ! -e "$fx/rustup" ] ||
    bad "left something behind: $1"
}
sum=$(sha256sum <"$fx/good"); sum=${sum%% *}

echo 'no pin' >"$ws/os/manifest.toml"; refused 'names no published toolchain'
name "$sum"; : >"$fx/served"; refused 'cannot download'
echo "$fx/other" >"$fx/served"; refused 'is not what os/manifest.toml names'
foreign=$(sha256sum <"$fx/foreign"); name "${foreign%% *}"
echo "$fx/foreign" >"$fx/served"; refused 'does not run on this machine: libmissing.so.2'
name "$sum"
echo "$fx/good" >"$fx/served"; install || bad "refused the archive it names: $(cat "$fx/out")"
grep -qx 'https://github.com/project-silica/toolchain/releases/download/bootstrap-1/silica-bootstrap.tar.zst' "$fx/urls" || bad 'another address'
for d in llvm-silica sysroot-amd64-projectsilica-silica sysroot-aarch64-projectsilica-silica; do
  [ "$(cat "$ws/target/$d/file")" = published ] || bad "$d is not in place"
done
grep -qx "toolchain link silica-native $ws/target/toolchains/$sum/sdk/native-rust/current" "$fx/rustup" || bad 'rustup was not told'
: >"$fx/urls"; install || bad 'the second time failed'
[ ! -s "$fx/urls" ] || bad 'downloaded what is installed'

unlink "$ws/target/llvm-silica"; mkdir "$ws/target/llvm-silica"; echo mine >"$ws/target/llvm-silica/file"
if install; then bad 'installed over a toolchain built here'; fi
[ "$(cat "$ws/target/llvm-silica/file")" = mine ] || bad 'changed a toolchain built here'
echo 'prebuilt: ok'
