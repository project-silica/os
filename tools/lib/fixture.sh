REAL_DEVTOOLS=$SRC/../../devtools
REAL_NIGHTLY=$(grep "^nightly" "${SILICA_WS:-$SRC/../..}/workspace.toml")
fake_workspace() {
  local ws=$1 r
  shift
  {
    echo "$REAL_NIGHTLY"
    for r in "$@"; do printf '\n[repos."%s"]\ngroup = "core"\ncommit = "%040d"\n' "$r" 0; done
  } >"$ws/workspace.toml"
  mkdir -p "$ws/os/tools"
  cat >"$ws/os/tools/guests.sh" <<'EOS'
#!/bin/sh
at=$(dirname "$0")
if [ "$*" = --names ]; then cat "$at/declared" 2>/dev/null || :
else echo "$SILICA_SHARD $*" >>"$at/asked"; fi
EOS
  chmod +x "$ws/os/tools/guests.sh"
}
fake_dev() {
  local ws=$1
  mkdir -p "$ws/devtools" "$ws/os/host-tools/src" "$ws/os/tools"
  cp -r "$REAL_DEVTOOLS/src" "$ws/devtools/"
  cp -r "$SRC/../host-tools/src/dev" "$ws/os/host-tools/src/"
  cp "$SRC/dev" "$ws/os/tools/"
  printf "#!/bin/sh\n" >"$ws/os/tools/size.sh"
  chmod +x "$ws/os/tools/size.sh"
}
