#!/usr/bin/env bash
# Pinned compiler checkouts are optional. Test real Git object selection,
# including a moved upstream main, a mixed LLVM and Rust pair and dirty trees.
set -euo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
fx=$(mktemp -d "${SILICA_RUN:-${TMPDIR:-/tmp}}/source-pins.XXXXXX")
trap 'rm -rf "${fx:?}"' EXIT
export SILICA_WS="$fx/ws" SILICA_CONTAINED=1 GIT_CONFIG_GLOBAL="$fx/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.invalid
ws=$SILICA_WS
mkdir -p "$ws/os/tools" "$fx/origin"
cp -r "$SRC/lib" "$SRC/pin.sh" "$SRC/sync.sh" "$ws/os/tools/"
ln -s os/tools "$ws/tools"
git config --global url."file://$fx/origin/".insteadOf https://github.com/project-silica/
git config --global protocol.file.allow always
git -C "$ws/os" init -q -b main
touch "$ws/os/manifest.toml"
git -C "$ws/os" add .
git -C "$ws/os" commit -qm os
echo "os $(git -C "$ws/os" rev-parse HEAD)" >"$ws/bootstrap.pins"
cp "$ws/bootstrap.pins" "$fx/core"
for dep in backtrace cargo; do
  d="$fx/origin/$dep.git"
  git init -qb main "$d"
  echo "$dep" >"$d/file"
  git -C "$d" add file
  git -C "$d" commit -qm "$dep"
done
for r in toolchain llvm-project mlibc rust; do
  upstream="$fx/origin/$r.git"
  git init -qb main "$upstream"
  echo "$r" >"$upstream/file"
  git -C "$upstream" add file
  if [ "$r" = rust ]; then
    git -C "$upstream" update-index --add --cacheinfo "160000,$llvm,src/llvm-project"
    git -C "$upstream" submodule add -q https://github.com/project-silica/backtrace.git library/backtrace
    git -C "$upstream" submodule add -q https://github.com/project-silica/cargo.git src/tools/cargo
    echo newer >>"$fx/origin/cargo.git/file"
    git -C "$fx/origin/cargo.git" commit -qam newer
  fi
  git -C "$upstream" commit -qm "$r"
  rev=$(git -C "$upstream" rev-parse HEAD)
  if [ "$r" = llvm-project ]; then llvm=$rev; fi
  echo "$r $rev" >>"$ws/bootstrap.pins"
  echo newer >>"$upstream/file"
  git -C "$upstream" commit -qam newer
done
cp "$ws/bootstrap.pins" "$fx/pins"
cd "$ws"
refuse() {
  if "$@" >"$fx/failure" 2>&1; then
    echo "ERROR: unexpected success running $*"
    exit 1
  fi
  grep -q '^ERROR:' "$fx/failure"
}
./tools/sync.sh
[ ! -e mlibc ]
./tools/pin.sh --check
refuse ./tools/pin.sh --toolchain --check
sed -i '/^mlibc /d' bootstrap.pins
refuse ./tools/sync.sh --toolchain
[ ! -e toolchain ]
cp "$fx/pins" bootstrap.pins
mv "$fx/origin/backtrace.git" "$fx/hidden.git"
refuse ./tools/sync.sh --toolchain
[ ! -e rust ] || { echo "ERROR: incomplete Rust tree was published"; exit 1; }
mv "$fx/hidden.git" "$fx/origin/backtrace.git"
./tools/sync.sh --toolchain
./tools/pin.sh --toolchain --check
# A compiler lock must not conceal a missing or malformed image lock.
for kind in absent invalid extra duplicate; do
  case "$kind" in
    absent) sed '/^os /d' "$fx/pins" >bootstrap.pins ;;
    invalid) sed 's/^os .*/os invalid/' "$fx/pins" >bootstrap.pins ;;
    extra) sed '/^os /s/$/ extra/' "$fx/pins" >bootstrap.pins ;;
    duplicate) cat "$fx/pins" "$fx/core" >bootstrap.pins ;;
  esac
  cp bootstrap.pins "$fx/malformed"
  refuse ./tools/pin.sh --toolchain --check
  refuse ./tools/pin.sh --toolchain
  cmp bootstrap.pins "$fx/malformed"
done
cp "$fx/pins" bootstrap.pins
# A readable revision is not evidence of a clean working tree. Git can
# read HEAD even with a damaged index.
for r in os mlibc; do
  mv "$r/.git/index" "$fx/index"
  printf broken >"$r/.git/index"
  refuse ./tools/pin.sh --toolchain --check
  mv "$fx/index" "$r/.git/index"
done
[ -z "$(find target -maxdepth 1 -name 'source-*' -print -quit)" ]
for path in library/backtrace src/tools/cargo; do
  [ -e "rust/$path/.git" ]
  test "$(git -C "rust/$path" rev-parse HEAD)" = "$(git -C rust rev-parse HEAD:"$path")"
done
git -C rust submodule deinit -q -- library/backtrace
refuse ./tools/pin.sh --toolchain --check
refuse ./tools/sync.sh --toolchain
[ ! -e rust/library/backtrace/.git ]
git -C rust submodule update -q --init -- library/backtrace
git -C rust/src/tools/cargo fetch -q origin main
git -C rust/src/tools/cargo checkout -q --detach FETCH_HEAD
refuse ./tools/pin.sh --toolchain
refuse ./tools/sync.sh --toolchain
grep -qx newer rust/src/tools/cargo/file
git -C rust submodule update -q -- src/tools/cargo
touch rust/src/tools/cargo/untracked
refuse ./tools/pin.sh --toolchain --check
rm rust/src/tools/cargo/untracked
./tools/pin.sh --toolchain --check
for r in toolchain llvm-project mlibc rust; do
  test "$(git -C "$r" rev-parse HEAD)" = "$(awk -v r="$r" '$1==r {print $2}' "$fx/pins")"
done
grep '^mlibc ' "$fx/pins" >>bootstrap.pins
refuse ./tools/pin.sh --toolchain --check
refuse ./tools/pin.sh --toolchain
for corrupt in 's/^rust .*/rust bad/' '/^rust /d' 's/^mlibc .*/& extra/'; do
  sed "$corrupt" "$fx/pins" >bootstrap.pins
  cp bootstrap.pins "$fx/corrupt"
  refuse ./tools/pin.sh --toolchain --check
  refuse ./tools/pin.sh --toolchain
  cmp bootstrap.pins "$fx/corrupt"
done
cp "$fx/core" bootstrap.pins
./tools/pin.sh --toolchain
cmp bootstrap.pins "$fx/pins"
cp "$fx/pins" bootstrap.pins
echo changed >>mlibc/file
refuse ./tools/pin.sh --toolchain
refuse ./tools/pin.sh --toolchain --check
cmp bootstrap.pins "$fx/pins"
git -C mlibc restore -- file
git -C mlibc fetch -q origin main
git -C mlibc merge -q --ff-only FETCH_HEAD
refuse ./tools/pin.sh --toolchain --check
refuse ./tools/sync.sh --toolchain
grep -qx newer mlibc/file
./tools/pin.sh --toolchain
./tools/pin.sh --toolchain --check
grep -Fxq "mlibc $(git -C mlibc rev-parse HEAD)" bootstrap.pins
grep -Fxq "$(cat "$fx/core")" bootstrap.pins
cp bootstrap.pins "$fx/updated"
git -C llvm-project fetch -q origin main
git -C llvm-project merge -q --ff-only FETCH_HEAD
refuse ./tools/pin.sh --toolchain
cmp bootstrap.pins "$fx/updated"
echo "SOURCE PINS: OK"
