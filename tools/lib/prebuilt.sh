# shellcheck shell=bash
# Install Silica's published compiler, C library and linker instead of
# building them (`toolchain.sh --prebuilt`; see it). os/manifest.toml names
# the release and its content; project-silica/toolchain's workflow built it
# from the sources that release names.

pin() { sed -n "s/^$1 *= *\"\([^\"]*\)\".*/\1/p" "$MANIFEST"; }
release=$(pin toolchain) sum=$(pin toolchain_sha256)
[[ $release =~ ^[A-Za-z0-9.-]+$ && $sum =~ ^[0-9a-f]{64}$ ]] || die "os/manifest.toml names no published toolchain"

mkdir -p "$WS/target/toolchains"
exec 8>>"$WS/target/toolchain.lock"
flock 8
names=(llvm-silica sysroot-amd64-projectsilica-silica sysroot-aarch64-projectsilica-silica)
for name in "${names[@]}"; do
  if [ -e "$WS/target/$name" ] && [ ! -L "$WS/target/$name" ]; then
    die "target/$name was built here: remove it to use the published one"
  fi
done

dir=$WS/target/toolchains/$sum
if [ ! -d "$dir" ]; then
  stage=$(mktemp -d "$WS/target/toolchains/.new.XXXXXX") || die "cannot stage the toolchain"
  trap 'rm -rf "${stage:?}"' EXIT
  curl -fsSL --retry 3 -o "$stage/archive" \
    "https://github.com/project-silica/toolchain/releases/download/$release/silica-bootstrap.tar.zst" ||
    die "cannot download $release"
  echo "$sum  $stage/archive" | sha256sum -c --quiet || die "$release is not what os/manifest.toml names"
  mkdir "$stage/image"
  tar --zstd --no-same-owner --same-permissions -C "$stage/image" -xf "$stage/archive" || die "cannot unpack $release"
  # One that needs a library this machine lacks says so here, not in every
  # build after it.
  for tool in native-rust/current/bin/rustc llvm-silica/bin/clang; do
    said=$("$stage/image/sdk/$tool" --version 2>&1) || die "$release does not run on this machine: ${said:-$tool failed}"
  done
  mv -T "$stage/image" "$dir"
fi
for name in "${names[@]}"; do ln -sfnT "toolchains/$sum/sdk/$name" "$WS/target/$name"; done
rustup toolchain link silica-native "$dir/sdk/native-rust/current"
echo "[toolchain] installed $release"
