#!/usr/bin/env bash
# init and remote drain independently. A later test by the same owner
# deliberately attempts the operation again while management is frozen.
set -eu
source "$(dirname "$(readlink -f "$0")")/../lib/tests.sh"
init='init: logd restarted, as asked'
audit='AUDIT: init restart service=logd'
owner='remote: test-owner asks the service manager to restart logd'
watcher='remote: watcher asks the service manager to restart logd'
check() {
  local want=$1 rc=0
  shift
  printf '%s\r\n' "$@" | remote_restart_evidence || rc=$?
  if [ "$rc" != "$want" ]; then
    echo "ERROR: remote restart: expected $want, got $rc for $*"
    exit 1
  fi
}
check 0 "$init" "$audit" 'silica>' "$owner" "$watcher" "$owner"
check 0 "$owner" "$init" "$audit" "$watcher"
check 1 "$init" "$audit" "$watcher" "$owner"
check 1 "$owner" "$watcher" "$owner"
check 1 "$owner" "$init" "$watcher" "$owner"
check 1 "$init" "$audit" "  $owner" "$watcher"
check 1 "$owner" "$init" "$audit" "$watcher" "$init" "$audit"
check 1 "$owner" "$owner" "$init" "$audit" "$watcher"
check 1 "$owner" "$init" "$audit"
echo "REMOTE RESTART: OK"
