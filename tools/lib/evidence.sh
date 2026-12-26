is_own_git() {
  local top
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ "$top" = "$(realdir "$1")" ]
}

EVID=${SILICA_EVIDENCE:-}
if [ -z "$EVID" ]; then
  EVID=$OUTBASE/evidence
  if is_own_git "$WS"; then
    _c=$(git -C "$WS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || _c=""
    [ -n "$_c" ] && [ -w "$(dirname "$_c")" ] && EVID=$(dirname "$_c")/target/evidence
    unset _c
  fi
fi
FRESH=${SILICA_FRESH:-0}
PLAN=0
_n=$(nproc 2>/dev/null || echo 4)
JOBS=${SILICA_JOBS:-$(( _n >= 24 ? 12 : (_n / 3 > 2 ? _n / 3 : (_n >= 4 ? 2 : 1)) ))}
unset _n
[ "$JOBS" -ge 1 ] 2>/dev/null || JOBS=1

declare -A TREE=() EV_MEMO=() EV_KEYS=() EV_GIT=() EV_OBJECTS=() EV_FN=()
EV_KEY="" EV_TEXT="" EV_VAL=""

ev_git() {
  local r=$1; shift
  GIT_OBJECT_DIRECTORY=$RUN/objects GIT_ALTERNATE_OBJECT_DIRECTORIES=${EV_OBJECTS[$r]} git -C "$(checkout_of "$r")" "$@"
}
plain_hash() {
  if [ -f "$1" ]; then sha256sum <"$1" | cut -c1-40
  elif [ -d "$1" ]; then
    (cd "$1" && find . \( -name target -o -name .git \) -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -c1-40)
  else echo absent; fi
}
tree_now() {
  local r=$1 d idx
  d=$(checkout_of "$r")
  if [ "${EV_GIT[$r]}" = 1 ]; then
    idx=$RUN/index.${r//[!A-Za-z0-9]/_}
    cp "$(git -C "$d" rev-parse --absolute-git-dir)/index" "$idx" 2>/dev/null || rm -f "$idx"
    GIT_INDEX_FILE=$idx ev_git "$r" add -A . >/dev/null 2>&1 &&
      GIT_INDEX_FILE=$idx ev_git "$r" rm -r -q --cached --ignore-unmatch -- '*.md' >/dev/null 2>&1 &&
      GIT_INDEX_FILE=$idx ev_git "$r" write-tree 2>/dev/null && return 0
  fi
  plain_hash "$d"
}
repo_tree() {
  local r=$1 d
  if [ -z "${TREE[$r]+x}" ]; then
    d=$(checkout_of "$r")
    if [ -d "$d" ]; then
      EV_GIT[$r]=0
      if is_own_git "$d"; then
        EV_GIT[$r]=1
        EV_OBJECTS[$r]=$(git -C "$d" rev-parse --path-format=absolute --git-path objects)
      fi
      TREE[$r]=$(tree_now "$r")
    else
      TREE[$r]=absent
    fi
  fi
  EV_VAL=${TREE[$r]}
}
evidence_init() {
  local r
  [ -n "${RUN:-}" ] || die "evidence_init before new_run"
  mkdir -p "$EVID" "$RUN/objects" || die "cannot create the evidence store $EVID"
  find "$EVID" -type f -mtime +30 -delete 2>/dev/null
  : >>"$RUN/units.tsv"
  for r in $(all_repos); do
    [ -d "$(checkout_of "$r")" ] || continue
    repo_tree "$r"
  done
}

repo_deps() {
  local r=$1 o d url seen=" $1 " todo="$1" cur out=""
  while [ -n "$todo" ]; do
    cur=${todo%% *}; todo=${todo#"$cur"}; todo=${todo# }
    d=$(checkout_of "$cur")
    for o in $(all_repos); do
      case "$seen" in *" $o "*) continue ;; esac
      [ -d "$(checkout_of "$o")" ] || continue
      url=$(url_of "$o")
      if grep -rqsE --include=Cargo.toml --exclude-dir=vendor --exclude-dir=target "\"(\.\./)+${o//./\\.}/${url:+|\"$url\"}" "$d" 2>/dev/null; then
        seen="$seen$o "; todo="$todo $o"; todo=${todo# }; out="$out $o"
      fi
    done
  done
  echo "$out"
}
path_hash() {
  local r=$1 p=$2 d
  d=$(checkout_of "$r")
  if [ "${EV_GIT[$r]:-0}" = 1 ]; then
    if [ -n "${3:-}" ]; then
      ev_git "$r" ls-tree "${TREE[$r]}" -- "$p/" 2>/dev/null | grep -v "	$p/$3\$" | sha256sum | cut -c1-40
    else
      ev_git "$r" ls-tree "${TREE[$r]}" -- "$p" 2>/dev/null | awk '{ print $3; found = 1 } END { if (!found) print "absent" }'
    fi
  elif [ -n "${3:-}" ] && [ -d "$d/$p" ]; then
    (cd "$d/$p" && find . \( -name target -o -name .git -o -path "./$3" \) -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -c1-40)
  else plain_hash "$d/$p"; fi
}
crate_hash() {
  local r=$1 pkg=$2 d meta dirs dir o od out=""
  d=$(checkout_of "$r"); meta=$RUN/metadata.${r//[!A-Za-z0-9]/_}.json
  [ -s "$meta" ] || (cd "$d" && cargo metadata --no-deps --format-version 1 --offline 2>/dev/null) >"$meta"
  dirs=$(jq -r --arg pkg "$pkg" '. as $doc
    | def close($todo; $seen): if ($todo | length) == 0 then $seen
        elif ($seen | index($todo[0])) then close($todo[1:]; $seen)
        else close($todo[1:] + [$doc.packages[] | select((.manifest_path | rtrimstr("/Cargo.toml")) == $todo[0]) | .dependencies[] | select(.path) | .path]; $seen + [$todo[0]]) end;
      close([$doc.packages[] | select(.name == $pkg) | .manifest_path | rtrimstr("/Cargo.toml")]; []) | .[]' "$meta" 2>/dev/null)
  [ -n "$dirs" ] || { echo "no-package-$pkg"; return; }
  while IFS= read -r dir; do
    case "$dir" in
      "$d") out="$out . ${TREE[$r]}" ;;
      "$d"/*) out="$out ${dir#"$d"/} $(path_hash "$r" "${dir#"$d"/}" fuzz)" ;;
      *)
        for o in $(all_repos); do
          od=$(checkout_of "$o")
          case "$dir" in "$od"|"$od"/*) out="$out $o ${TREE[$o]:-absent}" ;; esac
        done ;;
    esac
  done <<<"$dirs"
  for dir in Cargo.toml Cargo.lock rust-toolchain.toml .cargo vendor; do out="$out $dir $(path_hash "$r" "$dir")"; done
  printf '%s' "$out" | sha256sum | cut -c1-40
}
host_hash() {
  local a f s llvm
  case "$1" in
    qemu-*)
      a=${1#qemu-}; f=$(firmware_of "$a" code)
      { "qemu-system-$(backend_arch "$a")" --version 2>/dev/null | head -n 1
        [ -n "$f" ] && sha256sum <"$f"
        [ "$a" = amd64 ] && have_kvm && echo kvm
      } | sha256sum | cut -c1-40 ;;
    silica-*)
      a=${1#silica-}; llvm=${SILICA_LLVM_PREFIX:-$WS/target/llvm-silica}
      s=$(rustc +silica-native --print sysroot 2>/dev/null) || { echo missing-compiler; return; }
      { for f in "$s"/bin/{rustc,clippy-driver,cargo-clippy,rust-lld} "$s"/lib/*.so* \
                 "$s"/lib/rustlib/*/bin/rust-lld "$llvm"/bin/{clang,clang++,ld.lld,llvm-objcopy,llvm-readelf,llvm-strip} "$llvm"/lib/lib*.so*; do
          printf '%s\n' "$f"
          plain_hash "$f"
        done
        if [ -n "${SILICA_CC:-}" ]; then plain_hash "$(command -v "$SILICA_CC")"; fi
        if [ -n "${SILICA_CXX:-}" ]; then plain_hash "$(command -v "$SILICA_CXX")"; fi
        plain_hash "$WS/target/sysroot-$a-projectsilica-silica"
        if [ -n "${SILICA_SYSROOT:-}" ]; then plain_hash "$SILICA_SYSROOT"; fi
        plain_hash "$s/lib/rustlib/$a-projectsilica-silica/lib"
        plain_hash "$s/freestanding/lib/rustlib/$a-projectsilica-silica/lib"
      } | sha256sum | cut -c1-40 ;;
    kani) { cargo kani --version 2>/dev/null || echo none; } | sha256sum | cut -c1-40 ;;
    actionlint) { actionlint --version 2>/dev/null || echo none; } | sha256sum | cut -c1-40 ;;
    cpu) { LC_ALL=C lscpu 2>/dev/null | grep -E '^(Model name|Stepping)'; grep -m1 microcode /proc/cpuinfo 2>/dev/null; uname -r; } | sha256sum | cut -c1-40 ;;
    *) echo unknown ;;
  esac
}
fn_hashes() {
  local dir=$RUN/functions n h f
  [ ${#EV_FN[@]} -eq 0 ] || return 0
  rm -rf "$dir"; mkdir -p "$dir"
  declare -f | awk -v dir="$dir" '
    /^[A-Za-z_][A-Za-z0-9_]* \(\) *$/ { name = $1; names[name] = 1; next }
    name != "" { body[name] = body[name] $0 "\n" }
    END {
      for (n in names) { text = body[n]; gsub(/[^A-Za-z0-9_]+/, " ", text); k = split(text, w, " ")
        for (i = 1; i <= k; i++) if ((w[i] in names) && w[i] != n) calls[n, w[i]] = 1 }
      for (n in names) {
        delete seen; seen[n] = 1; m = 1; todo[1] = n
        while (m > 0) { cur = todo[m--]; for (o in names) if (((cur, o) in calls) && !(o in seen)) { seen[o] = 1; todo[++m] = o } }
        k = 0; for (o in seen) list[++k] = o
        for (i = 2; i <= k; i++) { v = list[i]; for (j = i - 1; j >= 1 && list[j] > v; j--) list[j + 1] = list[j]; list[j + 1] = v }
        f = dir "/" n; for (i = 1; i <= k; i++) printf "%s ()\n%s", list[i], body[list[i]] >f; close(f)
      }
    }'
  while read -r h f; do EV_FN[${f##*/}]=${h:0:40}; done < <(cd "$dir" && sha256sum -- * 2>/dev/null)
  rm -rf "$dir"
}

ev_resolve() {
  local t=$1 v r o rest
  if [ -n "${EV_MEMO[$t]+x}" ]; then EV_VAL=${EV_MEMO[$t]}; return; fi
  case "$t" in
    repo:*) repo_tree "${t#repo:}"; v=$EV_VAL ;;
    repo+:*) r=${t#repo+:}; v=${TREE[$r]:-absent}; for o in $(repo_deps "$r"); do v="$v+${TREE[$o]:-absent}"; done ;;
    crate:*:*) rest=${t#crate:}; v=$(crate_hash "${rest%%:*}" "${rest#*:}") ;;
    path:*:*) rest=${t#path:}; v=$(path_hash "${rest%%:*}" "${rest#*:}") ;;
    ws:*) v=$(plain_hash "$WS/${t#ws:}") ;;
    file:*) v=$(plain_hash "${t#file:}") ;;
    fn:*) fn_hashes; v=${EV_FN[${t#fn:}]:-absent} ;;
    host:*) v=$(host_hash "${t#host:}") ;;
    env:*) r=${t#env:}; v=${!r-unset} ;;
    *) v=- ;;
  esac
  EV_MEMO[$t]=$v; EV_VAL=$v
}
evidence_key() {
  local t memo="$*"
  EV_TEXT=""
  for t in "$@"; do ev_resolve "$t"; EV_TEXT+="$t $EV_VAL"$'\n'; done
  if [ -z "${EV_KEYS[$memo]+x}" ]; then
    t=$(printf '%s' "$EV_TEXT" | sha256sum); EV_KEYS[$memo]=${t:0:32}
  fi
  EV_KEY=${EV_KEYS[$memo]}
}
ev_dir() { echo "$EVID/${1//[!A-Za-z0-9_.+-]/_}"; }
ev_last() {
  local dir; dir=$(ev_dir "$1")
  [ -f "$dir/latest" ] || { echo "- new"; return; }
  NOW=$EV_TEXT awk '
    BEGIN { n = split(ENVIRON["NOW"], l, "\n"); for (i = 1; i <= n; i++) if (l[i] != "") { k = l[i]; sub(/ [^ ]*$/, "", k); want[k] = l[i] } }
    /^# seconds / { secs = $3 }
    /^# input / { line = substr($0, 9); k = line; sub(/ [^ ]*$/, "", k); had[k] = line }
    END { out = ""
      for (k in want) if (had[k] != want[k]) out = out " " k
      for (k in had) if (!(k in want)) out = out " " k
      printf "%s%s\n", (secs == "" ? "-" : secs), (out == "" ? " nothing (asked to run again)" : out) }' "$dir/latest"
}

held() { ev_unit 0 "$@"; }
held_bg() { ev_unit 1 "$@"; }
SHARD_K=1 SHARD_N=1 SHARD_SEEN=0 SHARD_HOSTS=0
if [ -n "${SILICA_SHARD:-}" ]; then
  SHARD_K=${SILICA_SHARD%/*} SHARD_N=${SILICA_SHARD#*/}
  [[ "$SHARD_K" =~ ^[1-9][0-9]*$ && "$SHARD_N" =~ ^[1-9][0-9]*$ && "$SHARD_K" -le "$SHARD_N" ]] || die "SILICA_SHARD=$SILICA_SHARD: want <k>/<n>, 1 <= k <= n"
fi
in_shard() {
  [ "$SHARD_N" = 1 ] && return 0
  case "$1" in
    kernel.miri) return 0 ;;
    inos.*/manifest) [ "$SHARD_K" = 1 ] ;;
    inos.*/* | system.*/* | systest.*/* | entry.*/*)
      SHARD_SEEN=$((SHARD_SEEN + 1))
      if [ "$SHARD_HOSTS" != 0 ]; then
        [ $((SHARD_HOSTS + 1 + (SHARD_SEEN - 1) % (SHARD_N - SHARD_HOSTS))) = "$SHARD_K" ]
        return
      fi
      local p=$(((SHARD_SEEN - 1) % (2 * SHARD_N - 1)))
      [ $((p < SHARD_N - 1 ? p + 2 : p == SHARD_N - 1 ? 1 : p - SHARD_N + 2)) = "$SHARD_K" ] ;;
    system.*) [ "$SHARD_K" = $((SHARD_HOSTS == 2 ? 2 : 1)) ] ;;
    *) [ "$SHARD_K" = 1 ] ;;
  esac
}
ev_append() {
  local unit=$1
  shift
  { flock 9 && "$@" >&9; } 9>>"$RES" || {
    printf 'fail\tevidence\t%s\tcould not append test results\n' "$unit" >>"$RES"
    return 1
  }
}

ev_unit() {
  local bg=$1 unit=$2 dir; shift 2
  in_shard "$unit" || return 0
  local -a in=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do in+=("$1"); shift; done
  shift
  evidence_key "${in[@]+"${in[@]}"}" "fn:$1" "command:$*"
  dir=$(ev_dir "$unit")
  if [ "$FRESH" != 1 ] && [ -f "$dir/$EV_KEY" ]; then
    ev_append "$unit" grep -v '^#' "$dir/$EV_KEY" || return 1
    printf 'held\t%s\n' "$unit" >>"$RUN/units.tsv"
    return 0
  fi
  if [ "$PLAN" = 1 ]; then
    printf 'plan\t%s\t%s\n' "$unit" "$(ev_last "$unit")" >>"$RUN/units.tsv"
    return 0
  fi
  if [ "$bg" = 1 ]; then
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n 2>/dev/null || break; done
    ev_run "$unit" "$dir" "$EV_KEY" "$EV_TEXT" "$@" &
  else
    ev_run "$unit" "$dir" "$EV_KEY" "$EV_TEXT" "$@"
  fi
}
ev_run() {
  local unit=$1 dir=$2 key=$3 text=$4 part t0=$SECONDS rc tmp
  shift 4
  part=$(mktemp "$RUN/unit.XXXXXX") || return 1
  mkdir -p "$part.d"
  UNIT_DIR=$part.d RES=$part "$@"
  rc=$?
  ev_append "$unit" cat "$part" || return 1
  printf 'ran\t%s\t%s\t%s\n' "$unit" "$((SECONDS - t0))" "$t0" >>"$RUN/units.tsv"
  if [ -s "$part" ] && ! grep -q $'^fail\t' "$part"; then
    mkdir -p "$dir" && tmp=$(mktemp "$dir/.new.XXXXXX") && {
      printf '# unit %s\n# at %s\n# run %s\n# workshop %s\n# seconds %s\n' "$unit" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${RUN##*/}" "$WS" "$((SECONDS - t0))"
      printf '%s' "$text" | sed 's/^/# input /'
      cat "$part"
    } >"$tmp" && mv "$tmp" "$dir/$key" && ln -sfn "$key" "$dir/latest"
  fi
  rm -rf "$part" "$part.d"
  return $rc
}
units_summary() {
  awk -F'\t' '$1 == "ran" { r++; s += $3; took[r] = $3; unit[r] = $2 } $1 == "held" { h++ }
    END {
      if (r + h) printf "%s: ran %d checks (%d s of work), held %d that passed on these inputs before%s\n", tool, r, s, h, (h ? " (--fresh runs them again)" : "")
      if (r < 2) exit
      printf "%s: the longest:", tool
      for (k = 1; k <= 5 && k <= r; k++) {
        m = 0
        for (i in took) if (!m || took[i] > took[m]) m = i
        printf "%s %s %d s", (k > 1 ? "," : ""), unit[m], took[m]
        delete took[m]
      }
      print ""
    }' tool="$TOOL_NAME" "$RUN/units.tsv"
}
plan_summary() {
  awk -F'\t' '
    $1 == "held" { h++ }
    $1 == "plan" { s = $2; sub(/\/.*/, "", s); if (!(s in n)) order[++k] = s; n[s]++
      split($3, a, " "); if (a[1] != "-") t[s] += a[1]; else unknown[s] = 1
      why = $3; sub(/^[^ ]* /, "", why); if (!(s in w)) w[s] = why }
    END {
      for (i = 1; i <= k; i++) { s = order[i]; total += t[s]
        printf "plan: %s: %d to run, %s%d s the last time; changed: %s\n", s, n[s], (s in unknown ? "at least " : ""), t[s], w[s] }
      printf "plan: %d checks to run (about %d s of work, less in parallel), %d held\n", length(n) ? sumn() : 0, total, h }
    function sumn(  x, c) { for (x in n) c += n[x]; return c }' "$RUN/units.tsv"
}

kept() {
  local unit=$1; shift
  evidence_key "$@"
  EV_FILE=$(ev_dir "$unit")/$EV_KEY
  [ "$FRESH" != 1 ] && [ -f "$EV_FILE" ]
}
keep() {
  local dir tmp; dir=$(ev_dir "$1")
  mkdir -p "$dir" && tmp=$(mktemp "$dir/.new.XXXXXX") || return 1
  { printf '# unit %s\n# at %s\n# run %s\n# workshop %s\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${RUN##*/}" "$WS"
    printf '%s' "$3" | sed 's/^/# input /'
    grep -v '^#' "$4"
  } >"$tmp" && mv "$tmp" "$dir/$2" && ln -sfn "$2" "$dir/latest"
}
kept_at() { sed -n 's/^# at \([0-9-]*\)T\([0-9:]*\)Z$/\1 \2 UTC/p' "$1" | head -n 1; }
