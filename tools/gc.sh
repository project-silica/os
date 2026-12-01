#!/usr/bin/env bash
# Reclaim stale build/run/log/cache artifacts under target/.
#   gc.sh [--dry-run] [--runs-mins M] [--logs-days D] [--caches] [--all] [--json]
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

dry=0 runs_mins=60 logs_days=7 caches=0 all=0 json=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --runs-mins) [ $# -ge 2 ] || die "--runs-mins needs a number"; runs_mins=$2; shift 2 ;;
    --logs-days) [ $# -ge 2 ] || die "--logs-days needs a number"; logs_days=$2; shift 2 ;;
    --caches) caches=1; shift ;;
    --all) all=1; runs_mins=0; caches=1; shift ;;
    --json) json=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done

rm_entry() {
  local p=$1 kb=0
  kb=$(du -sk "$p" 2>/dev/null | awk '{ print $1 + 0 }')
  freed_kb=$((freed_kb + kb))
  removed=$((removed + 1))
  if [ "$dry" = 0 ]; then
    chmod -R u+rwx "$p" 2>/dev/null || true
    rm -rf -- "$p"
  fi
}

freed_kb=0 removed=0

# 1. Stale run directories
if [ -d "$OUTBASE/runs" ]; then
  if [ "$all" = 1 ]; then
    while IFS= read -r p; do [ -n "$p" ] && rm_entry "$p"; done < <(find "$OUTBASE/runs" -mindepth 1 -maxdepth 1)
  else
    while IFS= read -r p; do [ -n "$p" ] && rm_entry "$p"; done < <(find "$OUTBASE/runs" -mindepth 1 -maxdepth 1 -mmin +"$runs_mins")
  fi
fi

# 2. Old logs (keep active bench/results.json and recent logs)
if [ -d "$OUTBASE/logs" ] && [ "$logs_days" -gt 0 ]; then
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$(basename "$p")" in bench) continue ;; esac
    rm_entry "$p"
  done < <(find "$OUTBASE/logs" -mindepth 1 -maxdepth 1 -mtime +"$logs_days")
fi

# 3. Orphaned repo caches (not matching any active workshop repo checkout hash)
if [ "$caches" = 1 ] && [ -d "$OUTBASE/cache" ]; then
  keep=" "
  for r in $(all_repos); do
    c=$(cache_of "$r")
    keep+="$(basename "$c") "
  done
  for p in "$OUTBASE/cache"/*; do
    [ -e "$p" ] || continue
    b=$(basename "$p")
    case "$keep" in *" $b "*) continue ;; esac
    rm_entry "$p"
  done
fi

# 4. Leaked cargo patch temp files
if [ -d "$TMPDIR" ]; then
  while IFS= read -r p; do [ -n "$p" ] && rm_entry "$p"; done < <(find "$TMPDIR" -maxdepth 1 -name 'silica-patch.*.toml' -mmin +60 2>/dev/null)
fi

if [ "$json" = 1 ]; then
  printf '{"ok":true,"dry_run":%s,"removed":%d,"freed_kb":%d}\n' "$([ $dry = 1 ] && echo true || echo false)" "$removed" "$freed_kb"
else
  verb="freed"; [ "$dry" = 1 ] && verb="would free"
  printf 'gc: %s %d KiB (%d MiB) across %d entries\n' "$verb" "$freed_kb" "$((freed_kb / 1024))" "$removed"
fi
