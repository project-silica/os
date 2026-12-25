#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

usage="usage: symbolize.sh [--arch <arch>] [--elf <file>] [--bias <hex>] [<log> | -] | --addr <hex>..."
arch=amd64 elf="" bias=0 log="" mode=log addrs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) [ $# -ge 2 ] || die "--arch needs a value ($usage)"; arch=$2; shift 2 ;;
    --elf) [ $# -ge 2 ] || die "--elf needs a file ($usage)"; elf=$2; shift 2 ;;
    --bias) [ $# -ge 2 ] || die "--bias needs a hex number ($usage)"; bias=$2; shift 2 ;;
    --addr)
      mode=addr; shift
      [ $# -gt 0 ] && [ "${1#-}" = "$1" ] || die "--addr needs at least one address ($usage)"
      while [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; do addrs+=("$1"); shift; done ;;
    -) [ -z "$log" ] || die "one log only ($usage)"; log=-; shift ;;
    -*) die "unknown argument $1 ($usage)" ;;
    *) [ -z "$log" ] || die "one log only ($usage)"; log=$1; shift ;;
  esac
done
hex() { local h=${1#0[xX]}; [[ "$h" =~ ^[0-9a-fA-F]{1,16}$ ]]; }
hex "$bias" || die "--bias $bias is not a hex number ($usage)"
if [ "$mode" = addr ]; then
  [ -z "$log" ] || die "give a log or --addr, not both ($usage)"
  for a in "${addrs[@]}"; do hex "$a" || die "$a is not a hex address ($usage)"; done
fi
[[ "$arch" =~ ^[A-Za-z0-9_]+$ ]] || die "bad --arch $arch ($usage)"
[ -n "$elf" ] || elf=$(cache_of kernel)/artifacts/$arch/kernel.elf
[ -f "$elf" ] || die "no kernel ELF at $elf (boot the kernel with test.sh first, or pass --elf)"
a2l=""
for t in ${SILICA_ADDR2LINE:-llvm-addr2line addr2line}; do
  if command -v "$t" >/dev/null 2>&1; then a2l=$t; break; fi
done
[ -n "$a2l" ] || die "neither llvm-addr2line nor addr2line is installed"

T=$(mktemp -d "${TMPDIR:-/tmp}/symbolize.XXXXXX") || die "no temporary directory"
trap 'rm -rf "${T:?}"' EXIT
bias_n=$((16#${bias#0[xX]}))

SEG_LO=() SEG_SZ=()
while read -r lo sz; do SEG_LO+=("$((lo))"); SEG_SZ+=("$((sz))"); done < <(
  readelf -lW "$elf" 2>/dev/null | awk '$1 == "LOAD" {
    fl = ""; for (i = 7; i < NF; i++) fl = fl $i
    if (fl ~ /E/) print $3, $6 }')
in_code() {
  [ "${#SEG_LO[@]}" -gt 0 ] || return 0
  local i m=$((1 << 63))
  for i in "${!SEG_LO[@]}"; do
    [ $(($1 ^ m)) -ge $((SEG_LO[i] ^ m)) ] && [ $(($1 - SEG_LO[i] ^ m)) -lt $((SEG_SZ[i] ^ m)) ] && return 0
  done
  return 1
}
lookup() {
  local v=$((16#${1#0[xX]} - bias_n - ${2:-0}))
  in_code "$v" || return 0
  printf '0x%x\n' "$v" >>"$T/lookup"; echo "$3" >>"$T/map"
}

decode() {
  [ -s "$T/lookup" ] || return 0
  "$a2l" -e "$elf" -a -f -C -i <"$T/lookup" 2>/dev/null | awk -v OFS='\t' -v mapf="$T/map" '
    BEGIN { while ((getline l < mapf) > 0) m[++k] = l }
    /^0x[0-9a-fA-F]+$/ { n++; state = 0; next }
    NF == 0 { next }
    state == 0 { fn = $0; state = 1; next }
    { if (fn != "??") print m[n], fn, $0; state = 0 }'
}
: >"$T/lookup"; : >"$T/map"

if [ "$mode" = addr ]; then
  i=0
  for a in "${addrs[@]}"; do i=$((i + 1)); lookup "$a" 0 "$i"; done
  decode >"$T/frames"
  rc=0 i=0
  for a in "${addrs[@]}"; do
    i=$((i + 1))
    if ! awk -F'\t' -v n="$i" '$1 == n { f = 1 } END { exit !f }' "$T/frames"; then
      err "$a: no function at this address in $elf"; rc=1; continue
    fi
    awk -F'\t' -v n="$i" -v a="$a" '$1 == n { printf "%s %s at %s\n", a, $2, $3 }' "$T/frames"
  done
  exit $rc
fi

if [ -z "$log" ] || [ "$log" = - ]; then cat >"$T/log"; else
  [ -f "$log" ] || die "no log file $log"
  cp -- "$log" "$T/log" || die "cannot read $log"
fi
LC_ALL=C awk -v OFS='\t' '
  function digits(t) { return length(t) - (t ~ /^0[xX]/ ? 2 : 0) }
  {
    rest = $0
    if (match($0, /^[ \t]*#[0-9]+:?[ \t]+(0[xX])?[0-9a-fA-F]+/)) {
      s = substr($0, RSTART, RLENGTH); rest = substr($0, RSTART + RLENGTH)
      num = s; sub(/^[ \t]*#/, "", num); sub(/[^0-9].*/, "", num)
      tok = s; sub(/^.*[ \t]/, "", tok)
      if (digits(tok) >= 6 && digits(tok) <= 16) print NR, tok, (num + 0 >= 1 ? 1 : 0)
      else rest = $0
    }
    while (match(rest, /0[xX][0-9a-fA-F]+/)) {
      tok = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
      if (digits(tok) >= 6 && digits(tok) <= 16) print NR, tok, 0
    }
  }' "$T/log" >"$T/cands"
i=0
while IFS=$'\t' read -r _ tok adj; do i=$((i + 1)); lookup "$tok" "$adj" "$i"; done <"$T/cands"
decode >"$T/frames"
awk -F'\t' '
  FILENAME == ARGV[1] { nc++; cl[nc] = $1; ct[nc] = $2; next }
  FILENAME == ARGV[2] { nf[$1]++; fn[$1, nf[$1]] = $2; fl[$1, nf[$1]] = $3; next }
  {
    print
    while (c < nc && cl[c + 1] == FNR) {
      c++
      for (k = 1; k <= nf[c]; k++) printf "    %s %s at %s\n", ct[c], fn[c, k], fl[c, k]
    }
  }' "$T/cands" "$T/frames" "$T/log"
exit 0
