#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
repos=(kernel os idl system)
artifacts=(kernel.elf BOOTX64.EFI disk.img)
include_system=no
case "$#:${1:-}" in
  0:) ;;
  1:--system) include_system=yes; artifacts+=(system.img) ;;
  *) die "unknown argument $1 (usage: repro.sh [--system])" ;;
esac
for r in "${repos[@]}"; do [ -d "$(checkout_of "$r")" ] || die "no checkout of $r"; done

new_run
OUT=$LOGS/repro
rm -rf "${OUT:?}"; mkdir -p "$OUT"
trap 'rm -rf "${RUN:?}"' EXIT

fail() {
  err "$1"; echo "REPRO: FAILED"; exit 1
}
first_error() {
  { grep -m1 -E '^(error|ERROR)' "$1" || tail -n 1 "$1"; } 2>/dev/null | cut -c1-160
}
copy_tree() {
  mkdir -p "$2"
  git -C "$1" ls-files -z --cached --others --exclude-standard |
    tar -C "$1" --null -T - --ignore-failed-read -cf - 2>/dev/null | tar -C "$2" -xf -
}

build() (
  local n=$1 base=$RUN/$2 p r
  OUTBASE=$base
  unset PIECES_ONCE PIECES_DIR UNIT_DIR PATCH_DONE
  for r in "${repos[@]}"; do
    copy_tree "$(checkout_of "$r")" "$base/$r" || fail "build $n: cannot copy $r"
    SRC[$r]=$base/$r
  done
  p=$(build_kernel amd64 "$OUT/build$n.kernel.log") || fail "build $n: kernel: $(first_error "$OUT/build$n.kernel.log")"
  mkdir -p "$RUN/out$n"
  [ -f "$p" ] || fail "build $n: kernel.elf was not produced"
  cp "$p" "$RUN/out$n/kernel.elf"
  p=$(build_loader "$OUT/build$n.loader.log") || fail "build $n: loader: $(first_error "$OUT/build$n.loader.log")"
  [ -f "$p" ] || fail "build $n: BOOTX64.EFI was not produced"
  cp "$p" "$RUN/out$n/BOOTX64.EFI"
  p=$(build_image amd64 "$OUT/build$n.image.log") || fail "build $n: disk image: $(first_error "$OUT/build$n.image.log")"
  [ -f "$p" ] || fail "build $n: disk.img was not produced"
  cp "$p" "$RUN/out$n/disk.img" || fail "build $n: cannot keep disk.img"
  if [[ $include_system == yes ]]; then
    p=$(build_system_image amd64 "$OUT/build$n.system.log") || fail "build $n: system image: $(first_error "$OUT/build$n.system.log")"
    cp "$p" "$RUN/out$n/system.img" || fail "build $n: cannot keep system.img"
  fi
)

other_locale=$(locale -a | awk '!/^(C([.].*)?|POSIX)$/ && !found { print; found=1 }')
LC_ALL=C build 1 build-one || exit 1
LC_ALL=${other_locale:-C} build 2 build-two-in-another-directory || exit 1

for name in "${artifacts[@]}"; do
  a=$RUN/out1/$name; b=$RUN/out2/$name
  if cmp -s "$a" "$b"; then
    echo "repro: $name identical ($(stat -c %s "$a") bytes, sha256 $(sha256sum "$a" | cut -c1-16))"
  else
    mkdir -p "$OUT/$name"; cp "$a" "$OUT/$name/build1"; cp "$b" "$OUT/$name/build2"
    fail "$name differs between the two builds ($(cmp "$a" "$b" 2>&1 | sed -n '1s/^.*differ: //p'); sizes $(stat -c %s "$a") and $(stat -c %s "$b"); both kept in target/logs/repro/$name/)"
  fi
done
echo "REPRO: OK"
