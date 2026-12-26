#!/usr/bin/env bash
set -uo pipefail
SRC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd -P)
BASE=${SILICA_RUN:-${TMPDIR:-/tmp}}; mkdir -p "$BASE"
FX=$(mktemp -d "$BASE/fuzztest.XXXX") || exit 2
FX=$(cd "$FX" && pwd -P)
trap 'rm -rf "${FX:?}"' EXIT
fails=0
bad() { echo "ERROR: fuzz-test: $1"; fails=$((fails + 1)); }

WS=$FX/ws; OS=$WS/os; K=$WS/kernel; BIN=$FX/bin; RUNS=$FX/runs.log
mkdir -p "$BIN" "$OS/tools" "$K" "$WS/spec"
printf '| Repo | Path | Why |\n| --- | --- | --- |\n' >"$WS/spec/UNSAFE_MODULES.md"
echo x >"$WS/bootstrap.pins"; echo 0 >"$WS/MILESTONE"
cp -r "$SRC/lib" "$SRC/dev" "$SRC/fuzz.sh" "$SRC/test.sh" "$SRC/size.sh" "$SRC/qemu.sh" "$OS/tools/"
mkdir -p "$OS/host-tools/src"; cp -r "$SRC/../host-tools/src/dev" "$OS/host-tools/src/"
printf '[repos.kernel]\nurl = "https://example.invalid/kernel"\nmilestone = 0\ncommit = "x"\n' >"$OS/manifest.toml"
rustc --edition 2024 -o "$FX/dev" "$OS/host-tools/src/dev/main.rs" || { bad "the tools do not compile"; exit 1; }

cat >"$BIN/rustc" <<'EOS'
#!/bin/bash
case "$*" in
  *-vV*) printf 'rustc 1.0.0\nhost: aarch64-unknown-linux-gnu\n' ;;
  *"--print sysroot"*) echo "$FAKE_FX/sysroot" ;;
  *dev/main.rs*)
    while [ "$1" != -o ]; do shift; done
    printf '#!/bin/bash\n[ "$1" != fuzz ] || exec "$FAKE_FX/dev" "$@"\n' >"$2"; chmod +x "$2" ;;
  *rules.rs*) while [ "$1" != -o ]; do shift; done; printf '#!/bin/bash\n' >"$2"; chmod +x "$2" ;;
esac
EOS
printf '#!/bin/bash\nexit 0\n' >"$BIN/cargo"
cat >"$BIN/cargo-fuzz" <<'EOS'
#!/bin/bash
while [ $# -gt 0 ]; do
  case "$1" in
    --target-dir) tdir=$2; shift 2 ;;
    --target) triple=$2; shift 2 ;;
    --fuzz-dir | -s) shift 2 ;;
    *) name=$1; shift ;;
  esac
done
mkdir -p "$tdir/$triple/release"
cp "$FAKE_FX/fuzzbin" "$tdir/$triple/release/$name"
EOS
cat >"$FX/fuzzbin" <<'EOS'
#!/bin/bash
name=$(basename "$0")
echo "$name $*" >>"$FAKE_FX/runs.log"
case "$name $*" in
  *-runs=0*) ;;
  crash_*)
    for a; do case "$a" in -artifact_prefix=*) printf CRASH >"${a#-artifact_prefix=}crash-deadbeef" ;; esac; done
    echo "==1==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x1"; exit 77 ;;
esac
echo "#1	INITED cov: 5 ft: 5 corp: 1/1b lim: 4 exec/s: 0 rss: 30Mb"
EOS
chmod +x "$BIN"/* "$FX/fuzzbin"

target() {
  mkdir -p "$OS/fuzz/fuzz_targets" "$OS/fuzz/corpus/$1"
  echo "fn main() {}" >"$OS/fuzz/fuzz_targets/$1.rs"; echo "seed $1" >"$OS/fuzz/corpus/$1/seed-$1"
  printf '%s\t5\n' "$1" >>"$OS/fuzz/coverage-floor.tsv"
}
mkdir -p "$OS/fuzz"; printf 'target\tedges\n' >"$OS/fuzz/coverage-floor.tsv"
printf '[package]\nname = "x-fuzz"\nversion = "0.0.0"\n[dependencies]\nlibfuzzer-sys = "0.4"\n' >"$OS/fuzz/Cargo.toml"
target ok_root

run_test() {
  : >"$RUNS"
  OUT=$(cd "$FX" && env -i PATH="$BIN:${PATH:-/usr/bin:/bin}" HOME="$FX" TMPDIR="$FX" SILICA_WS="$WS" \
    FAKE_FX="$FX" SILICA_FUZZ_TIME=3 bash "$OS/tools/test.sh" "$@" 2>&1)
  RC=$?
}
nerr() { printf '%s\n' "$OUT" | grep -c '^ERROR:'; }
has() { grep -qE -- "$1" <<<"$OUT"; }

run_test --fast --repo os
[ ! -s "$RUNS" ] && ! has '^fuzz:' || bad "--fast ran fuzz targets: $OUT"
run_test --deep --repo os
[ "$RC" = 0 ] && [ "$(nerr)" = 0 ] || bad "deep: exit $RC: $OUT"
has '^fuzz: pass=1 fail=0 skipped=0$' || bad "deep: no fuzz suite line: $OUT"
has '^(deep|bench|kani): ' && bad "deep: with --repo os there is no kernel to benchmark or prove and nothing to report for either: $OUT"
grep -q -- "-max_total_time=3" "$RUNS" || bad "deep: SILICA_FUZZ_TIME is not the time box: $(cat "$RUNS")"
[ "$(printf '%s\n' "$OUT" | wc -l)" -le 30 ] || bad "deep: more than 30 lines"
target crash_root
run_test --deep --repo os
[ "$RC" != 0 ] && [ "$(nerr)" = 1 ] || bad "deep with a crash: exit $RC, $(nerr) ERROR lines: $OUT"
has '^ERROR: fuzz::os::crash_root: crash: ' || bad "deep with a crash: wrong ERROR line: $OUT"
has '^fuzz: pass=1 fail=1 skipped=0$' || bad "deep with a crash: wrong suite line: $OUT"
has '^RESULT: .* fail=1 ' || bad "deep with a crash: RESULT: $OUT"

[ "$fails" = 0 ]
