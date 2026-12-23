#!/usr/bin/env bash
# Host tests, target builds, QEMU guest tests and size checks.
#   test.sh [--fast | --full | --deep] [--arch amd64|all] [--repo <repo>]
#           [--only <axis>]... [--fresh] [--plan]
#   test.sh --guest NAME [--guest NAME]...
# A tier says what must hold; what runs is the part of it whose inputs
# changed since it last passed (lib/evidence.sh, spec/VERIFICATION.md).
# Each check names what it is a function of (the sources it builds, the
# harness that runs it, the emulator), and one that passed on exactly these
# inputs is read back instead of run: a second run of an unchanged tree
# takes seconds whatever the tier, and a change to the shell does not run
# the kernel's Miri again. What does run, runs at once where it can.
#   --fast   lint, host tests, amd64 builds, a boot and amd64 system tests
#   --full   every amd64 guest test (or all arches with --arch all), the boot
#            matrix, Miri, loom and the tools' own tests
#   --deep   amd64 guest/boot matrix, fuzzing, benchmarks and Kani proofs
#   --arch   architecture scope: amd64 (default for all tiers; no aarch64/riscv64
#            cross-builds or emulation) or all (opt-in aarch64/riscv64 builds + boots).
#   --repo   limits the scope to one repository
#   --fresh  holds nothing: every check of the tier runs (a milestone's
#            exit; a doubt about the store)
#   --plan   runs nothing: what would run, how long it took the last time
#            and which of its inputs changed
#   --guest  always runs the named guest test (repeatable). With --arch all,
#            also run the aarch64 kernel cases in its manifest, hosted,
#            systest and toolchain. Use hosted_aarch64 or toolchain_aarch64 for Arm alone.
#            Names include kernel tests and the system image's (SYSTEM_TESTS below,
#            faults or a reported fault case, svcload and systest; panic_backtrace, null_object_faults
#            and panic_screen)
# A check that judges a time (a scheduling latency, a recovery deadline) is
# contaminated by anything running beside it, so those run first, one at a
# time, before the rest run at once ("quiet": a test's line in the kernel's
# manifest says so, QUIET_SYSTEM below for the system image's).
# Output: one line per suite, one ERROR: line per failure, what ran and what
# was held, last line RESULT: pass=<n> fail=<n> skipped=<n> time=<s>.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
. "$TOOLS/lib/evidence.sh"
. "$TOOLS/lib/tests.sh" || die "cannot load the guest tests"

tier=fast arch_scope="" repo="" guests=() only=()
while [ $# -gt 0 ]; do
  case "$1" in
    --fast) tier=fast; shift ;;
    --full) tier=full; shift ;;
    --deep) tier=deep; shift ;;
    --arch)
      [ $# -ge 2 ] || die "--arch needs amd64 or all"
      case "$2" in amd64|all) arch_scope=$2 ;; *) die "unknown --arch $2 (expected amd64 or all)" ;; esac
      shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --only)
      [ $# -ge 2 ] || die "--only needs an axis (guests|aarch64|formal|miri|loom|kani|fuzz|bench|tools)"
      case "$2" in
        guests|aarch64|formal|miri|loom|kani|fuzz|bench|tools) only+=("$2") ;;
        *) die "unknown --only $2 (expected guests|aarch64|formal|miri|loom|kani|fuzz|bench|tools)" ;;
      esac
      shift 2 ;;
    --fresh) FRESH=1; shift ;;
    --plan) PLAN=1; shift ;;
    --guest) [ $# -ge 2 ] || die "--guest needs a test name"; guests+=("$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
want_axis() {
  [ "${#only[@]}" -eq 0 ] && return 0
  local a
  for a in "${only[@]}"; do
    [ "$a" = "$1" ] && return 0
    if [ "$a" = formal ]; then
      case "$1" in miri|loom|kani) return 0 ;; esac
    fi
  done
  return 1
}
explicit_only() { [ "${#only[@]}" -gt 0 ]; }
if [ -z "$arch_scope" ]; then
  if explicit_only && want_axis aarch64; then arch_scope=all
  else arch_scope=amd64; fi
fi
start=$(date +%s)
# On system's fast tier a cold boot and the quiet network tests used
# 149 s before the first host check could even start. Keep the first
# runner for the workspace lint, docs, host tests and image budgets.
if [ "$repo" = system ] && [ "$tier" = fast ] && [ "$SHARD_N" -ge 3 ] && [ "${#guests[@]}" = 0 ]; then
  SHARD_HOST_ONLY=1
fi
new_run
RES=$RUN/results.tsv; : >"$RES"
ms=$(milestone)
# One set of sources for the whole run: an image's pieces are built once.
PIECES_ONCE=1
evidence_init
# A test asked for by name is run: someone wants to see it.
[ "${#guests[@]}" -gt 0 ] && { FRESH=1; export SILICA_EXPLICIT_GUEST=1; }
# The Cargo [patch] file every checkout's builds read, written before
# anything runs at once.
[ "$PLAN" = 1 ] || { patch_config "${TMPDIR:-/tmp}/silica-patch.$$.toml"; PATCH_DONE=1; }

# The system image's guest tests (run_<name> in lib/tests.sh), and those of
# them that judge a time.
SYSTEM_TESTS=(remote remote_install boot_secret rogue_service_end remote_rogue ntp rogue_end secrets net_unplug_e1000e ntp_e1000e power console partitions_peers partitions_full_table rogue_tcg partitions http
  system unconfined server_unconfined rogue rogue_net dhcp net_config http_quit recovery entropy console_port shutdown shutdown_flush shutdown_flush_owner server_image typeahead nvme ahci net net_mac net_e1000e
  dhcp_e1000e dhcp_e1000e_slow_start http_e1000e net_recovery net_recovery_e1000e hotplug hotplug_cycle partitions_delegator partitions_backup_gpt partitions_small_transfer
  recovery_nvme nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hostile_clients unstartable_driver entropy_broken_device hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces fs tpm volumes pkg installed installed_rollback system_update install hosted toolchain wasi xhci hda virtio_gpu virtio_gpu_venus gpu_e2e gpu_software virtio_sound input_pointer desktop udp_dns offline_loopback)
# Each HTTP load checks 2.3 GB before init's 120 s check deadline. Give each
# the host to itself, as for http_restart. Two loads sharing the host with
# Miri and emulated guests can exhaust that budget while still making progress.
QUIET_SYSTEM=" recovery recovery_nvme net_recovery net_recovery_e1000e remote hotplug_cycle svcload http_load http_load_e1000e http_restart fs "
# Impact-scoped guest selection for system PRs (SILICA_CHANGED_BASE set by
# pre-merge.yml on pull_request events only; push to main always runs all).
if [ -n "${SILICA_CHANGED_BASE:-}" ] && [ "$repo" = system ] && [ "$tier" = fast ] && [ "${#guests[@]}" -eq 0 ]; then
  _sdir=$(checkout_of system)
  if git -C "$_sdir" cat-file -e "$SILICA_CHANGED_BASE" 2>/dev/null; then
    _scoped=() _all=0
    while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      case "$_p" in
        *.md|LICENSE*) ;;
        storage/fs/*|storage/fskey/*|checks/fscheck/*|checks/fsbench/*) _scoped+=(fs installed install system_update) ;;
        storage/partitions/*|checks/partcheck/*) _scoped+=(partitions partitions_peers partitions_full_table partitions_delegator partitions_backup_gpt partitions_small_transfer) ;;
        storage/volumes/*|storage/volfs/*|storage/interop/*|checks/volcheck/*) _scoped+=(volumes) ;;
        pkgstore/*|storage/pkg/*|checks/pkgcheck/*) _scoped+=(pkg remote_install) ;;
        slots/*) _scoped+=(installed installed_rollback system_update install) ;;
        drivers/nvme/*|checks/blkload/*) _scoped+=(nvme recovery_nvme nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces) ;;
        checks/blkcheck/*) _scoped+=(system ahci nvme recovery_nvme nvme_one_vector nvme_4k nvme_namespaces nvme_unservable nvme_admin_missed hotplug_nvme_one_vector hotplug_nvme_4k hotplug_nvme_namespaces) ;;
        drivers/ahci/*) _scoped+=(ahci) ;;
        drivers/tpm2/*|checks/tpmcheck/*) _scoped+=(tpm) ;;
        drivers/e1000e/*) _scoped+=(net_e1000e dhcp_e1000e dhcp_e1000e_slow_start http_e1000e net_recovery_e1000e net_unplug_e1000e ntp_e1000e) ;;
        netd/*|inet/*|net/*) _scoped+=(net udp_dns offline_loopback net_mac dhcp net_config http http_quit net_recovery ntp rogue_net net_e1000e dhcp_e1000e http_e1000e net_recovery_e1000e net_unplug_e1000e ntp_e1000e remote remote_rogue) ;;
        httpd/*|checks/netcheck/*|checks/netload/*|checks/netfault/*|checks/tcphog/*) _scoped+=(net udp_dns offline_loopback net_mac dhcp net_config http http_quit net_recovery ntp rogue_net) ;;
        remote/*|checks/remote-rogue/*) _scoped+=(remote remote_install remote_rogue boot_secret secrets) ;;
        wasi/*|wasm/*|wasicheck/*) _scoped+=(wasi) ;;
        hosted/*|hostedcheck/*) _scoped+=(hosted) ;;
        console/*|shell/*|drivers/fbdisplay/*|drivers/virtio-console/*) _scoped+=(console console_port typeahead) ;;
        drivers/virtio-input/*) _scoped+=(console typeahead input_pointer) ;;
        drivers/xhci/*) _scoped+=(xhci) ;;
        drivers/hda/*) _scoped+=(hda) ;;
        drivers/virtio-gpu/*) _scoped+=(virtio_gpu virtio_gpu_venus) ;;
        drivers/virtio-sound/*) _scoped+=(virtio_sound) ;;
        audio/*) _scoped+=(hda virtio_sound) ;;
        input/*) _scoped+=(console typeahead xhci input_pointer) ;;
        checks/devcheck/*) _scoped+=(xhci hda virtio_gpu virtio_sound input_pointer) ;;
        tls/*) _scoped+=(wasi) ;;
        desktop/*|checks/desktopcheck/*) _scoped+=(desktop) ;;
        entropy/*|drivers/virtio-rng/*|checks/entropycheck/*) _scoped+=(entropy entropy_broken_device) ;;
        *) _all=1; break ;;
      esac
    done < <(git -C "$_sdir" diff --name-only "$SILICA_CHANGED_BASE" HEAD)
    if [ "$_all" = 0 ] && [ "${#_scoped[@]}" -gt 0 ]; then
      mapfile -t SYSTEM_TESTS < <(printf '%s\n' "${_scoped[@]}" | awk '!seen[$0]++')
      echo "test: impact-scoped PR guests (${#SYSTEM_TESTS[@]}): ${SYSTEM_TESTS[*]}"
    fi
  fi
fi
# unit <quiet|any> <unit> <input>... -- <command>: a guest test. The run has
# two phases. Timing tests and machines that need the whole host run
# one at a time, then the remaining tests can run together.
PHASE=rest
unit() {
  local q=$1; shift
  if [ "$q" = quiet ]; then [ "$PHASE" != quiet ] || held "$@"
  else [ "$PHASE" != rest ] || held_bg "$@"; fi
  return 0
}

# What every unit that builds or boots is a function of, beside its sources.
LIB=(path:os:tools/lib/common.sh path:os:tools/lib/build.sh)
NATIVE=(path:os:tools/silica-cargo.sh env:SILICA_CC env:SILICA_SYSROOT)
# gin <arch> [system]: sets GIN, the inputs of a guest test on that
# architecture: the kernel (and the system's programs), the image tool, the
# emulator with its firmware, and the tools that boot it and read its log.
gin() {
  GIN=(repo+:kernel crate:os:silica-image "${LIB[@]}" path:os:tools/qemu.sh path:os:tools/symbolize.sh "host:qemu-$1"
       env:SILICA_QEMU_TIMEOUT env:SILICA_FW_TIMEOUT env:SILICA_NO_KVM env:SILICA_REQUIRE_KVM)
  if has_userspace "$1"; then GIN+=("${NATIVE[@]}" "host:silica-$1"); fi
  [ -z "${2:-}" ] || GIN+=(repo+:system env:SILICA_SYSTEST_TIMEOUT)
}

# panic_reset_unit <arch>: the panic_reset guest test. Its root task is the
# system's init where there is a checkout of it (run_panic_reset), so what
# it reads is the system's too.
panic_reset_unit() {
  if [ -f "$(checkout_of system)/Cargo.toml" ] && has_userspace "$1"; then gin "$1" system; fi
  unit any "inos.$1/panic_reset" "${GIN[@]}" -- run_panic_reset "$1" "inos.$1"
  gin "$1"
}

if [ -n "$repo" ]; then
  all_repos | grep -xF "$repo" >/dev/null || die "unknown repo $repo"
  [ -d "$(checkout_of "$repo")" ] || die "no checkout of $repo"
fi
in_scope() { [ -z "$repo" ] || [ "$repo" = "$1" ]; }

suite_fmt() {
  local r=$1 s="$1.fmt" log; log=$(logfile "$s" fmt)
  if cargo_run "$r" "$log" fmt --all --check; then record pass "$s" fmt
  else record fail "$s" fmt "cargo fmt --check: $(grep -m1 '^Diff in' "$log" | cut -c1-140)"; fi
}

suite_clippy() {
  local r=$1 s="$1.clippy" log; log=$(logfile "$s" clippy)
  local -a targets=(--all-targets)
  # The system repo's binaries are `#![no_main]` Silica programs (linted for
  # the Silica target below); host clippy checks default-member libraries+tests.
  [ "$r" = system ] && targets=(--lib --tests)
  if cargo_run "$r" "$log" clippy "${targets[@]}" -- -D warnings; then record pass "$s" clippy
  else record fail "$s" clippy "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  # The documentation is the interface (a driver or an application is
  # written from it alone): it builds with no broken links or warnings.
  # Written afresh: into an old index each crate adds itself in turn, and
  # one restored from a cache keeps the crates that are gone (it made a
  # 4-processor host spend 218 s on the system's, 2026-12-20).
  log=$(logfile "$s" docs)
  rm -rf "$(cache_of "$r")/target/doc"
  if RUSTDOCFLAGS="-D warnings" cargo_run "$r" "$log" doc --no-deps; then record pass "$s" docs
  else record fail "$s" docs "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  # The system repository's programs only build for Silica: lint them there.
  if [ "$r" = system ]; then
    log=$(logfile "$s" programs)
    if cargo_run system "$log" --freestanding clippy --locked --workspace --bins \
        --target amd64-projectsilica-silica -- -D warnings; then record pass "$s" programs
    else record fail "$s" programs "$({ grep -m1 -E '^error' "$log" || grep -m1 -E '^warning' "$log"; } | cut -c1-140)"; fi
  fi
}

# spec/UNSAFE_MODULES.md: unsafe blocks and impls only in the paths its
# table lists for each repository (comments and `unsafe fn` declarations,
# which state a contract, are not uses).
suite_unsafe() {
  local s=unsafe table="$WS/spec/UNSAFE_MODULES.md" r dir f bad="" n=0
  [ -f "$table" ] || { record fail "$s" table "no $table"; return; }
  for r in $(all_repos); do
    dir=$(checkout_of "$r"); [ -d "$dir" ] || continue
    local -a allowed=()
    while IFS= read -r p; do allowed+=("$p"); done < <(awk -F'|' -v r="$r" '{ gsub(/ /, "", $2) } $2 == r { print $3 }' "$table" | grep -o '`[^`]*`' | tr -d '`')
    while IFS= read -r f; do
      n=$((n + 1))
      local rel=${f#"$dir"/} ok=0
      for p in "${allowed[@]}"; do case "$rel" in "$p"*) ok=1; break ;; esac; done
      [ $ok = 1 ] || bad="$bad $r/$rel"
    # (Build output and vendored crates are left out by their place in the
    # checkout, not by the checkout's own path: filtered on the whole path,
    # every file of a worktree kept under target/ was left out, and the
    # check passed there whatever the code held.)
    done < <(grep -rlE --include='*.rs' --exclude-dir=target --exclude-dir=vendor '^[^/]*(unsafe *\{|unsafe impl)' "$dir" 2>/dev/null)
  done
  if [ -z "$bad" ]; then record pass "$s" modules
  else record fail "$s" modules "unsafe code outside spec/UNSAFE_MODULES.md:$bad"; fi
}

# The project is Rust, with shell for the tools that drive builds and
# emulators: no Python anywhere in it, tests and tools included (a program
# the tests run on the host is a Rust program of os/host-tools). Every file
# of the workshop and of each repository, committed or not yet (vendored
# crates left out), is checked: no Python source, compiled code or notebook
# by its name, and no text that names the interpreter (a shebang, a
# command, a package to install). Prose about the Python programs Silica
# runs for its users says "Python", which is allowed.
NO_PY_NAMES='\.(py|pyc|pyo|pyw|pyi|pyz|ipynb)$|(^|/)__pycache__/'
NO_PY_TEXT='pyth[o]n[0-9.]*'
own_files() { # own_files <dir>: what Git there tracks or would add, vendored crates left out
  git -C "$1" ls-files --cached --others --exclude-standard 2>/dev/null | grep -vE '(^|/)vendor/'
}
ws_files() { # the workshop's own files (the repositories are checked out inside it)
  local r skip=""
  for r in $(all_repos); do skip="$skip|${r//./\\.}"; done
  own_files "$WS" | grep -vE "^(${skip#|}|tools)(/|\$)"
}
suite_no_python() {
  local s=no_python r dir f bad=""
  for r in . $(all_repos); do
    if [ "$r" = . ]; then dir=$WS; else dir=$(checkout_of "$r"); fi
    [ -d "$dir" ] || continue
    local -a files=()
    if [ "$r" = . ]; then mapfile -t files < <(ws_files); else mapfile -t files < <(own_files "$dir"); fi
    while IFS= read -r f; do [ -n "$f" ] && bad="$bad $r/$f"; done < <(printf '%s\n' "${files[@]}" | grep -E "$NO_PY_NAMES")
    while IFS= read -r f; do bad="$bad $r/$f"; done < <(cd "$dir" && printf '%s\0' "${files[@]}" | xargs -0 -r grep -lIwE -e "$NO_PY_TEXT" -- 2>/dev/null)
  done
  if [ -z "$bad" ]; then record pass "$s" files
  else record fail "$s" files "Python in the project (the tests' host programs are Rust, os/host-tools):$bad"; fi
}

# Architecture-independent code must not branch on target_arch: ISA-specific
# logic belongs behind the kernel HAL (kernel/arch/*) or explicit userspace
# arch/DMA seams. Prevents amd64-primary iteration from leaking amd64
# assumptions into portable crates.
suite_arch_boundary() {
  local s=arch_boundary bad="" dir f
  dir=$(checkout_of kernel)
  if in_scope kernel && [ -d "$dir/kernel-core/src" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad kernel/$f"
    done < <(cd "$dir" && git ls-files --cached --others --exclude-standard \
      kernel-core/src abi/src formats/src accel/src 2>/dev/null | grep -E '\.rs$' |
      grep -vE '^formats/src/elf\.rs$|^accel/src/arch/' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  dir=$(checkout_of idl)
  if in_scope idl && [ -d "$dir" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad idl/$f"
    done < <(cd "$dir" && own_files "$dir" | grep -E '\.rs$' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  dir=$(checkout_of system)
  if in_scope system && [ -d "$dir" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && bad="$bad system/$f"
    done < <(cd "$dir" && own_files "$dir" | grep -E '\.rs$' |
      grep -vE '(^|/)arch/|^drivers/framework/src/dma\.rs$|^drivers/virtio-rogue/src/main\.rs$' |
      xargs -r grep -lE 'target_arch' -- 2>/dev/null)
  fi
  if [ -z "$bad" ]; then record pass "$s" boundary
  else record fail "$s" boundary "target_arch outside HAL/arch allowlist:$bad"; fi
}

# Zero Shadow-POSIX CI gate (spec/INVARIANTS.md §3): inspect every exported
# `extern "C"` symbol in system/hosted/src/ (and declarations in
# system/hosted/include/silica.h). Fails if any banned POSIX symbol appears or
# if any exported `extern "C"` function falls outside the explicit allowlist
# (Rust std Silica PAL `sys_*` symbols, capability-scoped `silica_*` C SDK,
# and `strlen`).
suite_hosted_non_posix() {
  local s=hosted_non_posix dir hdr sym banned="" unlisted="" count=0
  dir=$(checkout_of system)
  [ -d "$dir/hosted/src" ] || return 0
  local banned_re='^(sys_|silica_)?(fork|vfork|execve|execv|execl|kill|sigaction|signal|chmod|chown|setuid|setgid|chroot|mount|umount|ptrace|mknod|symlink|link)$'
  local -A allow=()
  for sym in \
    sys_exit sys_abort sys_get_errno sys_errno sys_getpid sys_getpagesize \
    sys_available_parallelism sys_get_processor_count \
    sys_malloc sys_alloc sys_alloc_zeroed sys_realloc sys_free sys_dealloc \
    sys_spawn2 sys_join sys_yield sys_futex_wait sys_futex_wake \
    sys_usleep sys_nanosleep sys_clock_gettime sys_read_entropy \
    sys_read sys_write sys_readv sys_writev sys_lseek sys_close sys_dup sys_fsync \
    sys_open sys_opendir sys_mkdir sys_unlink sys_rmdir sys_stat sys_lstat sys_fstat sys_getdents64 \
    sys_socket sys_bind sys_listen sys_accept sys_connect sys_recv sys_recvfrom \
    sys_send sys_sendto sys_shutdown sys_shutdown_socket sys_getpeername sys_getsockname \
    sys_getsockopt sys_setsockopt sys_ioctl sys_getaddrinfo sys_freeaddrinfo \
    sys_fcntl sys_poll sys_eventfd \
    silica_open silica_read silica_write silica_seek silica_close silica_sync \
    silica_truncate silica_mkdir silica_remove silica_rename silica_stat \
    silica_next_entry silica_pipe \
    silica_thread_start silica_thread_join silica_futex_wait silica_futex_wake \
    silica_clock_ns silica_sleep_ns silica_random silica_alloc silica_free \
    silica_option silica_exit \
    strlen; do
    allow[$sym]=1
  done
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    count=$((count + 1))
    if [[ $sym =~ $banned_re ]]; then
      banned="$banned $sym"
    elif [ -z "${allow[$sym]:-}" ]; then
      unlisted="$unlisted $sym"
    fi
  done < <(cd "$dir" && own_files "$dir" | grep -E '^hosted/src/.*\.rs$' | xargs -r awk '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (line ~ /none![[:space:]]*\{/) { in_none = 1; next }
      if (in_none) {
        if (line ~ /\}/) { in_none = 0; next }
        if (line ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(/) {
          s = line
          sub(/^[[:space:]]*/, "", s)
          sub(/[[:space:]]*\(.*/, "", s)
          print s
        }
        next
      }
      if (line ~ /#\[.*no_mangle/) { want_nm = 1; next }
      if (want_nm && line ~ /^[[:space:]]*#\[/) { next }
      if (line ~ /pub[[:space:]]+(unsafe[[:space:]]+)?extern[[:space:]]+"C"[[:space:]]+fn[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/ ||
          (want_nm && line ~ /extern[[:space:]]+"C"[[:space:]]+fn[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/)) {
        s = line
        sub(/.*extern[[:space:]]+"C"[[:space:]]+fn[[:space:]]+/, "", s)
        sub(/[^A-Za-z0-9_].*/, "", s)
        if (s != "") print s
        want_nm = 0
        next
      }
      if (line !~ /^[[:space:]]*$/) want_nm = 0
    }
  ' | sort -u)
  hdr="$dir/hosted/include/silica.h"
  if [ -f "$hdr" ]; then
    while IFS= read -r sym; do
      [ -n "$sym" ] && banned="$banned silica.h:$sym"
    done < <(awk '{ sub(/\/\/.*/, ""); print }' "$hdr" | grep -oE '\b(sys_|silica_)?(fork|vfork|execve|execv|execl|kill|sigaction|signal|chmod|chown|setuid|setgid|chroot|mount|umount|ptrace|mknod|symlink|link)[[:space:]]*\(' | sed 's/[[:space:]]*($//' | sort -u)
  fi
  if [ "$count" -eq 0 ]; then
    record fail "$s" symbols "found 0 exported extern \"C\" symbols in system/hosted/src/"
  elif [ -n "$banned" ]; then
    record fail "$s" symbols "banned POSIX symbol(s) in hosted ABI:$banned"
  elif [ -n "$unlisted" ]; then
    record fail "$s" symbols "unlisted extern \"C\" symbol(s) outside hosted allowlist:$unlisted"
  else
    record pass "$s" symbols
  fi
}

host_tests() { # host_tests <repo> <package> <name of its results>
  local r=$1 n=$2 d=$3 s="$1.host" log rc got
  log=$(logfile "$s" "$d")
  cargo_run "$r" "$log" test -p "$n" --no-fail-fast; rc=$?
  got=$(parse_cargo_tests "$d" "$log")
  if [ -n "$got" ]; then
    while IFS=$'\t' read -r st id why; do
      case "$st" in ignored) st=skip ;; esac
      record "$st" "$s" "$id" "$why"
    done <<<"$got"
  fi
  if [ $rc != 0 ] && ! grep -q $'^fail\t' <<<"$got"; then
    record fail "$s" "$d" "cargo test failed: $(first_error "$log")"
  fi
}
suite_host() { # every host test of the repo's default members
  local r=$1 n d def
  while IFS=$'\t' read -r n d def; do
    [ "$def" = 1 ] || continue
    host_tests "$r" "$n" "$d"
    [ "$n" = silica-accel ] && [ "$(uname -m)" = x86_64 ] || continue
    # The host's build is for any processor. What ships is for one with AVX2,
    # and has instructions of its own in it.
    if grep -qw avx2 /proc/cpuinfo; then
      CARGO_ENV=(RUSTFLAGS=-Ctarget-cpu=x86-64-v3); host_tests "$r" "$n" "$d.shipped"; CARGO_ENV=()
    else record skip "$r.host" "$d.shipped" "this processor has no AVX2"; fi
  done < <(packages "$r")
}

# suite_builds [server] [arch_scope]: the kernel and UEFI loader for the active
# architecture scope (`amd64` by default; `aarch64` and `riscv64` cross-builds
# only when `--arch all` is explicitly requested). With `server`: production
# profile (no `harness`).
suite_builds() {
  local p=${1:-} scope=${2:-amd64} s=kernel.build${1:+.$1} a log
  local arches=(amd64) loader_arches=(amd64)
  if [ "$scope" = all ]; then
    arches=(amd64 aarch64 riscv64)
    loader_arches=(amd64 ${p:+aarch64})
  fi
  for a in "${arches[@]}"; do
    log=$(logfile "$s" "$a")
    if IMAGE_PROFILE=$p build_kernel "$a" "$log" >/dev/null; then record pass "$s" "$a"
    else record fail "$s" "$a" "build failed: $(first_error "$log")"; fi
  done
  for a in "${loader_arches[@]}"; do
    log=$(logfile "$s" "loader${p:+.$a}")
    if IMAGE_PROFILE=$p build_loader "$log" "$a" >/dev/null; then record pass "$s" "loader${p:+.$a}"
    else record fail "$s" "loader${p:+.$a}" "build failed: $(first_error "$log")"; fi
  done
}

# inos_machine <arch> <test> <options> <manifest>: set INOS_QEMU to the
# machine a test's line in the manifest names (smp=<processors> mem=<MiB>),
# INOS_QUIET to "quiet" when the line says the test judges a time (else
# "any"), and INOS_NAMED to whether it named a machine. "progress": the test
# says how far it got every few seconds and fails itself when it stops
# getting anywhere, so the harness ends it after a minute of silence
# instead of a total time (on an emulated slow host it may take many).
inos_machine() {
  local o
  INOS_QEMU=() INOS_QUIET=any INOS_NAMED=""
  for o in $3; do
    case "$o" in
      smp=*) INOS_QEMU+=(--smp "${o#smp=}"); INOS_NAMED=1 ;;
      mem=*) INOS_QEMU+=(--mem "${o#mem=}"); INOS_NAMED=1 ;;
      progress) INOS_QEMU+=(--timeout 1800 --quiet 60) ;;
      quiet) INOS_QUIET=quiet ;;
      # The harness injects the event the test waits for, once it says it is
      # ready: an uncorrected, recoverable machine check on processor 1
      # (MCIP and RIPV; bank 1 valid, uncorrected, enabled, signalled), or an
      # NMI to every processor.
      mce) INOS_QEMU+=(--on 'MACHINE CHECK READY=mce 1 1 0xb100000000000000 0x5 0 0') ;;
      nmi) INOS_QEMU+=(--on 'NMI READY=nmi') ;;
      *) record fail "inos.$1" "$2" "unknown option $o in $4"; return 1 ;;
    esac
  done
}
# inos_on <arch> <suite> <test> <label> [qemu.sh arguments]: run_inos on a
# named machine, recorded as <label>.
inos_on() {
  local a=$1 s=$2 t=$3 rc
  INOS_LABEL=$4; shift 4; INOS_QEMU=("$@")
  [ "$INOS_LABEL" != "$t" ] || INOS_LABEL=""
  run_inos "$a" "$s" "$t"; rc=$?
  INOS_QEMU=() INOS_LABEL=""
  return $rc
}
# Every test the root task has is in the manifest: one left out would never
# run, and nothing would say so.
inos_manifest() {
  local a=$1 manifest name missing=""
  manifest="$(checkout_of kernel)/tests/inos-$a.txt"
  # An entry under #[cfg(target_arch = "...")] is that architecture's alone.
  for name in $(awk -v arch="$(backend_arch "$a")" '/^const TESTS/ { on = 1 } on && /^\];/ { exit }
      on && /#\[cfg\(target_arch = "/ { only = $0; sub(/.*target_arch = "/, "", only); sub(/".*/, "", only); next }
      on { if (only == "" || only == arch) print; only = "" }' "$(checkout_of kernel)/roottest/src/main.rs" | grep -o '("[a-z0-9_]*",' | tr -d '(",'); do
    awk -v t="$name" '$1 == t { found = 1 } END { exit !found }' "$manifest" || missing="$missing $name"
  done
  if [ -n "$missing" ]; then record fail "inos.$a" manifest "roottest has tests tests/inos-$a.txt does not list, so they never run:$missing"
  else record pass "inos.$a" manifest; fi
}

suite_inos() { # in-OS tests on one architecture, each a unit; --fast boots boot_ok only
  local a=$1 t opts manifest
  manifest="$(checkout_of kernel)/tests/inos-$a.txt"
  gin "$a"
  unit any "inos.$a/boot_ok" "${GIN[@]}" -- run_inos "$a" "inos.$a" boot_ok
  [ ! -f "$manifest" ] || [ "$PHASE" != rest ] || held "inos.$a/manifest" path:kernel:roottest/src/main.rs "path:kernel:tests/inos-$a.txt" -- inos_manifest "$a"
  if [ "$tier" != fast ] && [ -f "$manifest" ]; then
    # One test per line: its name, then optionally the machine it needs
    # (smp=<processors> mem=<MiB>) and "quiet" if it judges a time.
    while read -r t opts; do
      case "$t" in ""|"#"*|boot_ok) continue ;; esac
      [ "$PHASE" = rest ] || case " $opts " in *" quiet "*) ;; *) continue ;; esac
      inos_machine "$a" "$t" "$opts" "$manifest" || continue
      unit "$INOS_QUIET" "inos.$a/$t" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$t" "$t" "${INOS_QEMU[@]+"${INOS_QEMU[@]}"}"
      # A test that names no machine runs on one processor above and on
      # four here: the same paths with other processors present.
      [ -n "$INOS_NAMED" ] || unit "$INOS_QUIET" "inos.$a/$t.smp4" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$t" "$t.smp4" --smp 4
    done <"$manifest"
    INOS_QEMU=()
  fi
}

# suite_cpu_models [name]: the processors Silica must refuse, each by
# name, and the baseline it must run on (kernel_core::amd64): emulated, the
# host being neither (and an Armv8.0 core, without PAN, which the aarch64
# user programs are built for). With a name (cpu.no_avx), that one alone.
suite_cpu_models() {
  # The baseline: the oldest processors Silica runs on, AMD64 v3 with
  # x2APIC, the TSC-deadline timer and an invariant TSC; a Zen core, not
  # affected by Meltdown. An Intel core of the same generation is (and the
  # emulator does not report RDCL_NO for any): it is refused
  # (cpu.meltdown), since the kernel is mapped in every program's address
  # space.
  local only=${1:-} base=EPYC,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1 intel=Haswell-noTSX,+x2apic,+tsc-deadline,+invtsc,+xsave,+xgetbv1 label a model want
  while IFS='|' read -r label a model want; do
    [ -z "$only" ] || [ "$only" = "$label" ] || continue
    [ "$a" = amd64 ] || { [ "$arch_scope" = all ] && command -v qemu-system-aarch64 >/dev/null; } || continue
    gin "$a"
    unit any "inos.$a/$label" "${GIN[@]}" -- run_cpu "$a" "inos.$a" "$label" "$model" "$want"
  done <<EOF
cpu.baseline|amd64|$base|
cpu.armv8_0|aarch64|cortex-a72|
cpu.no_avx|amd64|$base,-avx,-avx2,-fma,-f16c|ERROR: loader: this processor lacks AVX (AMD64 v3), which Silica requires
cpu.no_nx|amd64|$base,-nx|ERROR: loader: this processor lacks NX (no-execute pages), which Silica requires
cpu.meltdown|amd64|$intel|ERROR: kernel: this processor is affected by Meltdown
cpu.no_rng|amd64|$base,-rdrand,-rdseed|ERROR: kernel: the loader found no source of randomness it trusts
EOF
  # A firmware that lists more processors than are there (hot-plug slots,
  # online-capable but not enabled): only those present are counted, so a
  # thread is placed on each processor and every one of them runs.
  if [ -z "$only" ] || [ "$only" = cpu.hotplug_slots ]; then
    gin amd64
    unit any inos.amd64/cpu.hotplug_slots "${GIN[@]}" -- inos_on amd64 inos.amd64 smp_run cpu.hotplug_slots --smp 4 --maxcpus 8
  fi
}

# suite_systest [name]: the tests between programs, on this machine's
# processor and on emulated ones that lack an instruction programs use where
# it is (silica_accel): SHA-NI, then the carry-less multiply of the CRC-32.
# With a name (systest.no_sha), that one alone.
suite_systest() {
  local only=${1:-} label model features
  gin amd64 system
  [ -n "$only" ] && [ "$only" != systest ] || unit any systest.amd64/systest "${GIN[@]}" -- run_systest amd64 systest.amd64
  while IFS='|' read -r label model features; do
    [ -z "$only" ] || [ "$only" = "systest.$label" ] || continue
    unit any "systest.amd64/$label" "${GIN[@]}" -- run_systest amd64 systest.amd64 "$label" "$model" "$features"
  done <<EOF
no_sha|max,-sha-ni|Features(2)
no_clmul|max,-pclmulqdq|Features(1)
EOF
}

suite_matrix() { # the boot matrix of spec/MILESTONES.md, and the panic path; [name]: that one alone
  local only=${1:-} c m phase
  gin amd64
  # unit, unless a name was given and this is not it.
  want() { [ -z "$only" ] || [ "$only" = "$1" ]; }
  for c in 1 2 8 64; do
    # Firmware brings up all vCPUs in parallel. Do not make two 64-way
    # rendezvous compete on a four-CPU builder before the loader starts.
    phase=any
    [ "$c" != 64 ] || phase=quiet
    for m in 256 16384; do
      want "boot_ok.smp$c.mem$m" && unit "$phase" "inos.amd64/boot_ok.smp$c.mem$m" "${GIN[@]}" -- inos_on amd64 inos.amd64 boot_ok "boot_ok.smp$c.mem$m" --smp "$c" --mem "$m"
    done
  done
  [ -n "$only" ] && [[ $only != cpu.* ]] || suite_cpu_models "$only"
  if [ -z "$only" ]; then
    unit any inos.amd64/panic_backtrace "${GIN[@]}" -- run_panic amd64 inos.amd64
    panic_reset_unit amd64
    unit any inos.amd64/null_object_faults "${GIN[@]}" -- run_panic amd64 inos.amd64 null
    unit any inos.amd64/stall_named "${GIN[@]}" -- run_panic amd64 inos.amd64 park
    unit any inos.amd64/panic_screen "${GIN[@]}" crate:os:silica-host -- run_panic_screen amd64 inos.amd64
  fi
  # Boots that cannot succeed say why.
  local e=inos.amd64 boot='EFI/BOOT/BOOTX64.EFI=$L'
  boot_error() { local label=$1; shift; want "$label" || return 0; unit any "$e/$label" "${GIN[@]}" -- run_boot_error amd64 $e "$label" "$@"; }
  boot_error error.no_kernel 'ERROR: loader: SILICA\KERNEL.ELF not found' "$boot"
  boot_error error.kernel_not_elf 'ERROR: loader: SILICA\KERNEL.ELF is not an amd64 ELF image' "$boot" 'SILICA/KERNEL.ELF=$L'
  boot_error error.kernel_not_ours 'ERROR: loader: kernel image is not position-independent at the kernel base' "$boot" 'SILICA/KERNEL.ELF=$R'
  boot_error error.no_ramdisk 'ERROR: kernel: no root task' "$boot" 'SILICA/KERNEL.ELF=$K'
  boot_error error.no_root_entry 'ERROR: kernel: no root task' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'other=$R'
  boot_error error.root_not_elf 'ERROR: kernel: cannot start the root task: Image(NotElf)' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'root=$L'
  # Verified boot: only what this loader's keys signed boots. Each file
  # replaced after signing, no signature, another signer's (each of these
  # booted before: the loader checked nothing).
  local good="$boot SILICA/KERNEL.ELF=\$K --ramdisk-entry root=\$R"
  boot_error error.unsigned 'ERROR: loader: the boot volume has no boot signature of this loader'"'"'s format' $good --no-sign
  boot_error error.other_signer 'ERROR: loader: the boot signature is not by this loader'"'"'s keys' $good --sign '$S'
  boot_error error.kernel_replaced 'ERROR: loader: the kernel image is not the one that was signed' $good --unsigned 'SILICA/KERNEL.ELF=$R'
  boot_error error.archive_replaced 'ERROR: loader: the boot archive is not the one that was signed' $good --unsigned 'SILICA/RAMDISK.IMG=$R'
  boot_error error.cmdline_replaced 'ERROR: loader: the command line is not the one that was signed' $good --unsigned 'SILICA/CMDLINE.TXT=$C'
  want error.older_epoch && unit any "$e/error.older_epoch" "${GIN[@]}" -- run_boot_rollback amd64 $e
  # A damaged archive (one byte flipped in a program's code) runs nothing,
  # the root task included (duplicate names and the rest: the shared
  # reader's own tests, silica_formats::ramdisk and image-builder).
  boot_error error.archive_damaged 'ERROR: kernel: no root task: the boot archive is refused: its checksum does not match: it is damaged' "$boot" 'SILICA/KERNEL.ELF=$K' --ramdisk-entry 'root=$R' --damage-ramdisk 100
}

# suite_arch_entry <arch>: the loader and kernel entry on their own: the
# image boots from firmware at EL1 and at EL2 (as on most servers) to the
# kernel's report line, without a panic.
suite_arch_entry() {
  local a=$1 s="entry.$1" v log img
  log=$(logfile "$s" build)
  img=$(build_image "$a" "$log") || { record fail "$s" build "image build failed: $(first_error "$log")"; return; }
  record pass "$s" build
  for v in el1 el2; do
    log=$(logfile "$s" "$v")
    local -a at=(); [ "$v" = el2 ] && at=(--el2)
    "$TOOLS/qemu.sh" --arch "$a" --image "$img" --serial "$log.serial" --timeout 60 "${at[@]+"${at[@]}"}" >"$log" 2>&1
    if grep -aq "^silica: $a" "$log.serial" && ! grep -aq PANIC "$log.serial"; then record pass "$s" "$v"
    else record fail "$s" "$v" "no kernel report line, or a panic (serial: $log.serial)"; fi
  done
  return 0
}

suite_required_arch() { # an architecture required by milestone that cannot boot is an error
  local a=$1
  case "$a" in
    aarch64) [ "$ms" -ge 2 ] || return 0 ;;
    riscv64) [ "$ms" -ge 8 ] || return 0 ;;
    *) return 0 ;;
  esac
  # aarch64 with a target spec has run above.
  if [ "$a" = aarch64 ] && [ -d "$(checkout_of kernel)/kernel/arch/aarch64" ]; then return 0; fi
  suite_inos "$a"
}

# Kani proofs in kernel-core (src/proofs.rs): no-forge. Revoke completeness
# is proved by exhaustion instead (src/exhaustive.rs, run with the host
# tests): Kani did not finish it for three slots in 30 minutes.
suite_kani() {
  local s=kernel.kani log dir; dir=$(checkout_of kernel); log=$(logfile "$s" kani)
  if ! command -v cargo-kani >/dev/null 2>&1; then
    if [ "$ms" -ge 2 ]; then record fail "$s" kani "Kani is not installed (cargo install --locked kani-verifier && cargo kani setup)"
    else record skip "$s" kani "Kani is not installed"; fi
    return 0
  fi
  (cd "$dir" && timeout 1800 cargo kani -p kernel-core --output-format terse) >"$log" 2>&1
  local n; n=$(grep -c 'VERIFICATION:- SUCCESSFUL' "$log")
  if grep -q '^Complete - [0-9]* successfully verified harnesses, 0 failures' "$log"; then record pass "$s" "proofs ($n)"
  else record fail "$s" proofs "a proof failed or did not finish (log: $log)"; fi
  return 0
}

# The proofs are compiled only by Kani (cfg(kani)), so nothing else notices
# when a kernel change stops them building: every tier builds them (about a
# second), and --deep runs them.
suite_kani_build() {
  local s=kernel.kani log dir; dir=$(checkout_of kernel); log=$(logfile "$s" build)
  if ! command -v cargo-kani >/dev/null 2>&1; then
    if [ "$ms" -ge 2 ]; then record fail "$s" build "Kani is not installed (cargo install --locked kani-verifier && cargo kani setup)"
    else record skip "$s" build "Kani is not installed"; fi
    return 0
  fi
  if (cd "$dir" && timeout 600 cargo kani -p kernel-core --only-codegen) >"$log" 2>&1; then record pass "$s" build
  else record fail "$s" build "the proofs do not build: $(first_error "$log")"; fi
  return 0
}

suite_size() {
  local s=size log; log=$(logfile "$s" size)
  "$TOOLS/size.sh" >"$log" 2>&1
  local rc=$? n=0
  while IFS= read -r l; do record fail "$s" "${l#ERROR: size: }" ""; n=$((n + 1)); done < <(grep '^ERROR:' "$log")
  if [ $rc != 0 ] && [ $n = 0 ]; then record fail "$s" size "size.sh failed (log: $log)"; fi
  [ $rc = 0 ] && record pass "$s" size
}

suite_tools() { # tool self-tests (os/tools/tests/*.sh), each a unit: they take minutes, so --full and --deep only
  local s=os.tools t alone=$1
  local -a in
  for t in "$(checkout_of os)"/tools/tests/*.sh; do
    [ -f "$t" ] || continue
    # A self-test is a function of the tools. One that builds the real
    # kernel says so in a line "# inputs: kernel"; one that builds or boots
    # the real system, "# inputs: system", and is a function of the kernel,
    # the system and the emulators as well. One that judges a
    # time says "# alone" and runs when nothing else does.
    in=(path:os:tools path:os:bench crate:os:silica-image)
    grep -q '^# inputs: idl$' "$t" && in+=(repo:idl ws:bootstrap.pins path:os:manifest.toml)
    grep -q '^# inputs: kernel$' "$t" && in+=(repo:os repo+:kernel)
    grep -q '^# inputs: system$' "$t" && in+=(repo:os repo+:system repo+:kernel host:qemu-amd64 host:qemu-aarch64)
    if grep -q '^# alone$' "$t"; then
      [ "$alone" = alone ] && held "$s/$(basename "$t")" "${in[@]}" -- tool_test "$(basename "$t")"
    elif [ "$alone" != alone ]; then
      held_bg "$s/$(basename "$t")" "${in[@]}" -- tool_test "$(basename "$t")"
    fi
  done
}
# Each self-test builds a fake workshop with its own MILESTONE file; the
# override for this run (SILICA_MILESTONE) must not leak into it, nor this
# run's evidence (a self-test's fake checkouts are not the real ones).
tool_test() { (unset SILICA_MILESTONE SILICA_EVIDENCE SILICA_FRESH; run_named os "tools/tests/$1" os.tools >/dev/null); }

miri_error() { # the line that says why Miri failed, else the first error
  local l; l=$(grep -m1 -E "Undefined Behavior|memory leaked|unsupported operation|panicked" "$1" | cut -c1-160)
  if [ -n "$l" ]; then echo "$l"; else first_error "$1"; fi
}

# Miri on kernel-core: suite kernel.miri, one result per test. Miri builds its
# own sysroot from a directory outside the checkout, so the checkout's
# .cargo/config.toml (vendored sources) does not apply to that step: a private
# CARGO_HOME carries the replacement, pointing at the merged vendor directory
# (which also holds the library's own crates). The sysroot is prepared once per
# run and handed to `cargo miri test` through MIRI_SYSROOT.
suite_miri() {
  local s=kernel.miri log vend c tc sys got rc st id why
  log=$(logfile "$s" setup); vend=$(merged_vendor kernel); c=$(cache_of kernel)
  mkdir -p "$c/cargo-home" "$c/xdg" "$c/miri-setup"
  printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "%s"\n' "$vend" >"$c/cargo-home/config.toml"
  tc=$(nightly)
  sys=$(cd "$c/miri-setup" && env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" \
    ${tc:+RUSTUP_TOOLCHAIN="$tc"} cargo miri setup --print-sysroot 2>"$log" | tail -n 1)
  if [ "${sys#/}" = "$sys" ]; then
    record fail "$s" setup "miri sysroot setup failed: $(first_error "$log")"; return
  fi
  log=$(logfile "$s" kernel-core)
  CARGO_ENV=(CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"})
  # Built once; then every test runs in a Miri process of its own, many at
  # a time (Miri interprets a test binary's tests one after another, and
  # the slowest few decide the run): the same tests, an hour shorter.
  cargo_run kernel "$log.build" miri test -p kernel-core --no-run; rc=$?
  CARGO_ENV=()
  local runner jobs dir=$RUN/miri
  runner=${SILICA_MIRI_RUNNER:-$(env ${tc:+RUSTUP_TOOLCHAIN="$tc"} rustup which cargo-miri 2>/dev/null)}
  mkdir -p "$dir"; : >"$log"
  if [ $rc = 0 ] && [ -x "$runner" ]; then
    # Half the processors: the guest tests run beside it.
    jobs=${SILICA_MIRI_JOBS:-$(( $(nproc) > 4 ? $(nproc) / 2 : 2 ))}
    sed -n 's/^ *Executable \(.*\) (\(.*\))$/\1\t\2/p' "$log.build" | while IFS=$'\t' read -r kind exe; do
      env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"} \
        "$runner" runner "$exe" --list 2>/dev/null | sed -n 's/: test$//p' | while read -r name; do printf '%s\t%s\t%s\n' "$kind" "$exe" "$name"; done
    done >"$dir/tests"
    # Group each test binary's tests round-robin into at most $jobs batches
    # (minimum 6 tests per batch so small binaries run in one Miri startup
    # instead of paying ~18 s startup per test). Batches start longest-first by
    # previous run time (kept in the evidence store), else by batch size.
    local times; times=$(ev_dir kernel.miri.times)/batches; mkdir -p "$(dirname "$times")"; [ -f "$times" ] || : >"$times"
    awk -F'\t' -v jobs="$jobs" -v map="$dir/map" '
      FILENAME == ARGV[1] { took[$1] = $2; next }
      {
        k = $1 "\t" $2
        if (!(k in seen_k)) { seen_k[k] = 1; keys[++nk] = k; kind_of[k] = $1; exe_of[k] = $2 }
        cnt[k]++
        test_of[k, cnt[k]] = $3
      }
      END {
        bid = 0
        for (ki = 1; ki <= nk; ki++) {
          k = keys[ki]; n = cnt[k]
          bsz = int((n + jobs - 1) / jobs)
          if (bsz < 4) bsz = 4
          nb = int((n + bsz - 1) / bsz)
          for (b = 0; b < nb; b++) {
            bid++
            bkey = kind_of[k] "#" b "/" nb
            names = ""; bc = 0
            for (i = b + 1; i <= n; i += nb) {
              t = test_of[k, i]
              names = (names == "" ? t : names "\t" t)
              bc++
              printf "%s\t%s\t%s\t%d\n", kind_of[k], exe_of[k], t, bid >map
            }
            w = (bkey in took) ? took[bkey] : (10000 + bc)
            printf "%d\t%d\t%s\t%s\t%s\t%s\n", w, bid, bkey, kind_of[k], exe_of[k], names
          }
        }
        close(map)
      }
    ' "$times" "$dir/tests" | sort -t$'\t' -k1,1nr -k2,2n | cut -f2- | tr '\n' '\0' |
      xargs -0 -P "$jobs" -I{} env CARGO_HOME="$c/cargo-home" XDG_CACHE_HOME="$c/xdg" MIRI_SYSROOT="$sys" ${tc:+RUSTUP_TOOLCHAIN="$tc"} \
        bash -c '
          IFS=$(printf "\t") read -r bid bkey kind exe rest <<<"$1"
          IFS=$(printf "\t") read -r -a names <<<"$rest"
          "$2" runner "$exe" --exact "${names[@]}" >"$3/b.$bid.out" 2>&1
          printf "%s\t%s\n" "$bkey" "$SECONDS" >"$3/b.$bid.time"
        ' _ {} "$runner" "$dir"
    cat "$dir"/b.*.time >"$times.new" 2>/dev/null && mv "$times.new" "$times"
    # As cargo would have printed it, binary by binary.
    awk -F'\t' -v d="$dir" '
      {
        if ($1 != last) { printf "     Running %s (%s)\n", $1, $2; last = $1 }
        bid = $4
        if (!(bid in loaded)) {
          loaded[bid] = 1
          f = d "/b." bid ".out"
          while ((getline l < f) > 0) {
            print l
            if (index(l, "test ") == 1) {
              t = substr(l, 6); p = index(t, " ... ")
              if (p > 0) {
                nm = substr(t, 1, p - 1); sub(/ - should panic$/, "", nm)
                seen[bid SUBSEP nm] = 1
              }
            }
          }
          close(f)
        }
        # A test Miri stopped (undefined behaviour) prints no result: a failure.
        if (!((bid SUBSEP $3) in seen)) printf "test %s ... FAILED\n", $3
      }
    ' "$dir/map" >"$log"
    grep -q '^test .* \.\.\. FAILED' "$log" && rc=1
  fi
  got=$(parse_cargo_tests kernel-core "$log")
  # No tests at all is a failure, never a quiet pass.
  if [ -z "$got" ]; then
    record fail "$s" kernel-core "no Miri test ran: $(first_error "$log.build") (runner: ${runner:-none})"; return
  fi
  if [ -n "$got" ]; then
    while IFS=$'\t' read -r st id why; do
      case "$st" in ignored) st=skip ;; fail) why=$(miri_error "$log") ;; esac
      record "$st" "$s" "$id" "$why"
    done <<<"$got"
  fi
  if [ $rc != 0 ] && ! grep -q $'^fail\t' <<<"$got"; then
    record fail "$s" kernel-core "miri failed: $(miri_error "$log")"
  fi
}

# Loom: every model of the kernel's host crates is its own suite
# kernel.loom.<test path>. A model is a test that exists only under cfg(loom):
# the tests listed with --cfg loom minus the tests listed without it. Each runs
# by itself in release mode. A crate that does not build under cfg(loom) is one
# failure in kernel.loom; no models at all is one skipped line.
# LOOM_MAX_PREEMPTIONS and LOOM_MAX_BRANCHES pass through when set.
suite_loom() {
  local s=kernel.loom n d def log plain withloom id name models=0
  while IFS=$'\t' read -r n d def; do
    [ "$def" = 1 ] || continue
    log=$(logfile "$s" "$d.plain")
    cargo_run kernel "$log" test -p "$n" -- --list || continue # the host suite reports it
    plain=$(parse_cargo_list "$d" "$log")
    log=$(logfile "$s" "$d")
    CARGO_ENV=(RUSTFLAGS="--cfg loom" ${LOOM_MAX_PREEMPTIONS:+LOOM_MAX_PREEMPTIONS="$LOOM_MAX_PREEMPTIONS"}
      ${LOOM_MAX_BRANCHES:+LOOM_MAX_BRANCHES="$LOOM_MAX_BRANCHES"})
    if ! cargo_run kernel "$log" test --release -p "$n" -- --list; then
      CARGO_ENV=()
      record fail "$s" "$d" "build failed under cfg(loom): $(first_error "$log")"; continue
    fi
    withloom=$(parse_cargo_list "$d" "$log")
    TEST_ARGS=(--release)
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      case "$id" in */doc::*) continue ;; esac
      grep -qxF -- "$id" <<<"$plain" && continue
      models=$((models + 1))
      name=$(printf '%s' "${id#*::}" | sed 's/::/./g' | tr -c 'A-Za-z0-9_.\n-' '_')
      run_named kernel "$id" "$s.$name" >/dev/null
    done <<<"$withloom"
    TEST_ARGS=(); CARGO_ENV=()
  done < <(packages kernel)
  # Lock-free structures arrive with SMP at M2; from then on a kernel with no
  # loom model is an error. Before that there is nothing to model.
  if [ "$models" = 0 ] && [ "$ms" -ge 2 ] && ! grep -q "^fail"$'\t'"$s"$'\t' "$RES"; then
    record fail "$s" models "no loom models (required from M2)"
  fi
}

# Fuzzing (--deep / --only fuzz): each fuzz target is its own evidence unit
# keyed on its fuzz directory and owning crate (not the entire repository),
# so targets across repositories run in parallel and unrelated edits do not
# invalidate unchanged fuzzers.
suite_fuzz_target() { # suite_fuzz_target <id>
  [ -x "$TOOLS/fuzz.sh" ] || return 0
  local id=$1 s=fuzz log l why rest rc n=0
  log=$(logfile "$s" "$id")
  "$TOOLS/fuzz.sh" --target "$id" --time "${SILICA_FUZZ_TIME:-600}" >"$log" 2>&1; rc=$?
  while IFS= read -r l; do
    case "$l" in
      "fuzz: "*": ok "*) rest=${l#fuzz: }; record pass "$s" "${rest%%: ok *}"; n=$((n + 1)) ;;
      "ERROR: fuzz: "*)
        rest=${l#ERROR: fuzz: }; id=${rest%%: *}; why=${rest#*: }
        case "$id" in *::*) ;; *) id=run; why=$rest ;; esac
        record fail "$s" "$id" "$why"; n=$((n + 1)) ;;
    esac
  done <"$log"
  if [ $rc != 0 ] && [ $n = 0 ]; then record fail "$s" "$id" "fuzz.sh failed (log: $log)"; fi
}

schedule_fuzz() {
  [ -x "$TOOLS/fuzz.sh" ] || return 0
  local r id cpath cdir fuzz_rel pkg slug o
  local -a fin
  declare -A pkg_by_dir=()
  for r in $(all_repos); do
    in_scope "$r" || continue
    [ -d "$(checkout_of "$r")" ] || continue
    if [ -f "$(checkout_of "$r")/Cargo.toml" ]; then
      while IFS=$'\t' read -r pkg cdir _; do
        [ -n "$pkg" ] && pkg_by_dir["$r:$cdir"]=$pkg
      done < <(packages "$r")
    fi
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      cpath=${id%%::*}
      if [ "$cpath" = "$r" ]; then cdir=.; fuzz_rel=fuzz
      else cdir=${cpath#"$r"/}; fuzz_rel=$cdir/fuzz; fi
      fin=("${LIB[@]}" path:os:tools/fuzz.sh "path:$r:$fuzz_rel" "time:${SILICA_FUZZ_TIME:-600}" env:SILICA_FUZZ_UNIT_TIMEOUT)
      pkg=${pkg_by_dir["$r:$cdir"]:-}
      if [ -n "$pkg" ]; then
        fin+=("crate:$r:$pkg")
        for o in $(repo_deps "$r"); do fin+=("repo:$o"); done
      else
        fin+=("repo+:$r")
      fi
      slug=$(printf '%s' "$id" | tr '/:' '__')
      held_bg "fuzz.$slug" "${fin[@]}" -- suite_fuzz_target "$id"
    done < <("$TOOLS/fuzz.sh" --list --repo "$r" 2>/dev/null)
  done
}

# Hardware-limit + self-ratchet benchmarks (--deep / --only bench): every
# metric bench.sh prints is one result of suite bench. bench.sh keeps what it
# measured under its own inputs, so an unchanged tree boots nothing.
suite_bench() {
  in_scope kernel || return 0   # the benchmarks boot the kernel
  # bench.sh owns its per-metric cache. Plan the driver as a single unit
  # without probing the desktop, booting guests or updating measurements.
  if [ "$PLAN" = 1 ]; then
    printf 'plan\tbench/run\t- benchmark driver\n' >>"$RUN/units.tsv"
    return 0
  fi
  local s=bench log l rest id rc n=0
  local -a args=()
  [ "$FRESH" != 1 ] || args=(--fresh)
  # Never disturb an active graphical desktop during --deep: run instruction
  # counts only (zero sudo, zero host_tune/host_shield) unless explicitly opted in.
  if [ "${SILICA_BENCH_TIMED:-0}" != 1 ] && command -v loginctl >/dev/null; then
    local _s
    for _s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }'); do
      [ "$(loginctl show-session "$_s" -p Active --value 2>/dev/null)" = yes ] || continue
      case "$(loginctl show-session "$_s" -p Type --value 2>/dev/null)" in
        wayland|x11)
          if [ -n "${SILICA_MILESTONE:-}" ]; then
            record fail "$s" timed "refusing to downgrade --deep benchmarks to --only insns while declaring M$ms on an active desktop session; run on a headless host or with SILICA_BENCH_TIMED=1"
            return 1
          fi
          args+=(--only insns); break ;;
      esac
    done
  fi
  log=$(logfile "$s" run)
  "$TOOLS/bench.sh" "${args[@]+"${args[@]}"}" >"$log" 2>&1; rc=$?
  while IFS= read -r l; do
    case "$l" in
      "bench: "*": silica "*) rest=${l#bench: }; record pass "$s" "${rest%%: *}"; n=$((n + 1)) ;;
      "SKIP: bench: "*) rest=${l#SKIP: bench: }; record skip "$s" "${rest%%: *}" "${rest#*: }"; n=$((n + 1)) ;;
      "OPEN: bench: "*) rest=${l#OPEN: bench: }; record skip "$s" "${rest%%: *}" "open gap: ${rest#*: }"; n=$((n + 1)) ;;
      "ERROR: bench::"*) rest=${l#ERROR: bench::}; record fail "$s" "${rest%%: *}" "${rest#*: }"; n=$((n + 1)) ;;
    esac
  done <"$log"
  if [ $rc != 0 ] && ! grep -q "^fail"$'\t'"$s"$'\t' "$RES"; then record fail "$s" run "bench.sh exited $rc (log: $log)"; fi
}

# uses_host_tools <function>: whether a test function, or a run_ function it
# calls, runs a program of os/host-tools (`host_tool`). Read from the
# functions themselves: a hand-kept list of such tests once missed one
# (partitions_full_table, gptdisk), and its result outlived changes to the
# tool it runs.
uses_host_tools() {
  local seen=" " todo=("$1") f body w
  while [ ${#todo[@]} -gt 0 ]; do
    f=${todo[0]}; todo=("${todo[@]:1}")
    case "$seen" in *" $f "*) continue ;; esac
    seen="$seen$f "
    body=$(declare -f "$f") || continue
    [[ ${body#*\{} == *host_tool* ]] && return 0
    for w in $(grep -oE '\brun_[a-z0-9_]+' <<<"$body" | sort -u); do
      [ "$w" != "$f" ] && declare -F "$w" >/dev/null && todo+=("$w")
    done
  done
  return 1
}

# system_test <name> [arch]: one of the system image's guest tests (or the faults
# of one driver, "faults.<driver>"), a unit: each boots its own machine.
system_test() {
  local t=$1 a=${2:-amd64} q=any
  local -a host=()
  gin "$a" system
  case "$QUIET_SYSTEM" in *" $t "*) q=quiet ;; esac
  # The checks that run a program of os/host-tools beside the guest (theirs
  # alone: GIN is shared by the units declared after this one), found from
  # what the test's function calls, so no test can be left off a list.
  case "$t" in faults.*) ;; *) uses_host_tools "run_$t" && host=(crate:os:silica-host) ;; esac
  # What is built outside the checkouts and put in the image.
  case "$t" in
    toolchain) host+=("file:$WS/mlibc/tests/silica" "file:$WS/llvm-project/silica/cmake" env:SILICA_CXX repo+:idl
                     path:os:host-tools/src/pkgmake.rs path:os:host-tools/src/sdk.rs) ;;
    gpu_e2e|gpu_software) host+=("file:$WS/target/gpu-dist") ;;
  esac
  case "$t" in
    faults.*) unit any "system.$a/$t" "${GIN[@]}" -- run_faults "$a" "system.$a" "${t#faults.}" ;;
    *) unit "$q" "system.$a/$t" "${GIN[@]}" "${host[@]+"${host[@]}"}" -- "run_$t" "$a" "system.$a" ;;
  esac
}
FAULT_DRIVERS=(virtio-blk nvme nvme_one_vector nvme_4k nvme_namespaces virtio-net e1000e)
# One repository's lint and host tests, one after another (they share a
# build directory); the repositories' run at once.
repo_units() {
  local r=$1
  local -a lint=()
  if [ "$r" = system ]; then lint=("${NATIVE[@]}" host:silica-amd64); fi
  held "$r.fmt" "repo:$r" "${LIB[@]}" -- suite_fmt "$r"
  held "$r.clippy" "repo+:$r" "${LIB[@]}" "${lint[@]}" -- suite_clippy "$r"
  held "$r.host" "repo+:$r" "${LIB[@]}" -- suite_host "$r"
}
have_kernel=""; [ -d "$(checkout_of kernel)/kernel/arch/amd64" ] && have_kernel=1
have_system=""; [ -f "$(checkout_of system)/Cargo.toml" ] && have_system=1
have_aarch64=""; [ -d "$(checkout_of kernel)/kernel/arch/aarch64" ] && have_aarch64=1
# guests: every guest test of the tier, for the phase that is on.
guests() {
  local t
  if want_axis guests; then
    if { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
      suite_inos amd64
      [ "$tier" != fast ] && suite_matrix
    fi
    # The system image: the kernel with the system repository's init as root task.
    if { in_scope kernel || in_scope os || in_scope system; } && [ -n "$have_system" ]; then
      for t in "${SYSTEM_TESTS[@]}"; do system_test "$t"; done
      if [ "$tier" != fast ]; then
        # One boot per fault and driver, so not in the fast tier; nor the
        # services restarted forty times under load, a quiet test of seconds.
        for t in "${FAULT_DRIVERS[@]}"; do system_test "faults.$t"; done
        system_test desktop_virtio
        system_test browser_foundations
        system_test svcload
        system_test http_load
        system_test http_load_e1000e
        # TCP against the host's Linux stack, three paths of eight cases:
        # some 40 s, most of it 16 MiB through loss.
        system_test interop
        # A machine petted past its watchdog's 30 s, then one let go of
        # until the watchdog resets it: some two minutes, all waiting.
        system_test watchdog
        system_test idle
        system_test http_restart
        suite_systest
      fi
    fi
  fi
  if want_axis aarch64 && [ "$arch_scope" = all ] && { [ "$tier" != fast ] || explicit_only; }; then
    if { in_scope kernel || in_scope os || in_scope system; } && [ -n "$have_system" ] && has_userspace aarch64; then
      gin aarch64 system
      unit any system.aarch64/system "${GIN[@]}" -- run_system aarch64 system.aarch64
      unit any systest.aarch64/systest "${GIN[@]}" -- run_systest aarch64 systest.aarch64
      # The NVMe driver where the processor reorders memory (its DMA barriers).
      unit any system.aarch64/nvme "${GIN[@]}" -- run_nvme aarch64 system.aarch64
      # Native programs with TLS above the thread pointer in TPIDR_EL0.
      system_test hosted aarch64
      system_test toolchain aarch64
      unit any system.aarch64/wasi "${GIN[@]}" -- run_wasi aarch64 system.aarch64
    fi
    # aarch64's in-OS tests run under --arch all / --deep / --only aarch64.
    if { in_scope kernel || in_scope os; } && [ -n "$have_aarch64" ]; then
      gin aarch64
      unit any entry.aarch64/entry "${GIN[@]}" -- suite_arch_entry aarch64
      unit any inos.aarch64/panic_backtrace "${GIN[@]}" -- run_panic aarch64 inos.aarch64
      panic_reset_unit aarch64
      unit any inos.aarch64/panic_backtrace_secondary "${GIN[@]}" -- run_panic aarch64 inos.aarch64 secondary
      unit any inos.aarch64/null_object_faults "${GIN[@]}" -- run_panic aarch64 inos.aarch64 null
      suite_inos aarch64
    fi
    suite_required_arch aarch64
    suite_required_arch riscv64
  fi
}

fn_hashes   # before anything forks: every unit's command is one of its inputs
if [ "${#guests[@]}" -gt 0 ]; then
  # Each on the machine its line in the manifest names; those that judge a
  # time first, one at a time.
  guest_arches=(amd64)
  if [ "$arch_scope" = all ] && [ -n "$have_aarch64" ]; then guest_arches+=(aarch64); fi
  for PHASE in quiet rest; do
    for guest in "${guests[@]}"; do
      if [[ $guest == fault_* ]]; then
        for driver in "${FAULT_DRIVERS[@]}"; do
          prefix=fault_${driver//-/_}_
          fault=${guest#"$prefix"}
          case "$fault" in
            garbage|stuck|spurious|missed|reset|broken|tiny|generation|short)
              gin amd64 system
              unit any "system.amd64/$guest" "${GIN[@]}" -- run_faults amd64 system.amd64 "$driver" "$fault"
              continue 2 ;;
          esac
        done
      fi
      # The system image's own tests, by name.
      case " ${SYSTEM_TESTS[*]} desktop_virtio browser_foundations faults systest svcload systest.no_sha systest.no_clmul http_load http_load_e1000e http_restart idle interop watchdog toolchain_aarch64 hosted_aarch64 " in
        *" $guest "*)
          if [ "$guest" = faults ]; then for t in "${FAULT_DRIVERS[@]}"; do system_test "faults.$t"; done
          elif [[ $guest == systest* ]]; then
            if [ "$PHASE" = rest ]; then
              suite_systest "$guest"
              if [ "$guest" = systest ] && [ "$arch_scope" = all ]; then
                gin aarch64 system
                unit any systest.aarch64/systest "${GIN[@]}" -- run_systest aarch64 systest.aarch64
              fi
            fi
          elif [ "$guest" = hosted_aarch64 ] || [ "$guest" = toolchain_aarch64 ]; then
            system_test "${guest%_aarch64}" aarch64
          else
            system_test "$guest"
            if [ "$arch_scope" = all ]; then
              case "$guest" in hosted|toolchain) system_test "$guest" aarch64 ;; esac
            fi
          fi
          continue ;;
      esac
      # The boot matrix, the processor models and the boots that must fail,
      # by name (boot_ok.smp8.mem256, cpu.no_avx, error.archive_damaged).
      case "$guest" in
        cpu.* | boot_ok.* | error.*)
          suite_matrix "$guest"
          continue ;;
      esac
      # The kernel's panic tests, by name (aarch64's secondary panic too: its
      # processors are stopped by an SGI, amd64's by an NMI).
      case "$guest" in
        panic_backtrace_secondary)
          if [ "$PHASE" = rest ]; then
            gin aarch64
            unit any inos.aarch64/panic_backtrace_secondary "${GIN[@]}" -- run_panic aarch64 inos.aarch64 secondary
          fi
          continue ;;
        panic_backtrace | panic_reset | null_object_faults | panic_screen | stall_named)
          if [ "$PHASE" = rest ]; then
            gin amd64
            case "$guest" in
              panic_backtrace) unit any inos.amd64/panic_backtrace "${GIN[@]}" -- run_panic amd64 inos.amd64 ;;
              panic_reset)
                for a in "${guest_arches[@]}"; do
                  gin "$a"
                  panic_reset_unit "$a"
                done ;;
              null_object_faults) unit any inos.amd64/null_object_faults "${GIN[@]}" -- run_panic amd64 inos.amd64 null ;;
              stall_named) unit any inos.amd64/stall_named "${GIN[@]}" -- run_panic amd64 inos.amd64 park ;;
              panic_screen) unit any inos.amd64/panic_screen "${GIN[@]}" crate:os:silica-host -- run_panic_screen amd64 inos.amd64 ;;
            esac
          fi
          continue ;;
      esac
      found=""
      for a in "${guest_arches[@]}"; do
        manifest="$(checkout_of kernel)/tests/inos-$a.txt"
        opts=""
        # Standalone guest harnesses can provide named amd64 tests without
        # a manifest. In that case run_inos validates the name and result.
        if [ "$guest" != boot_ok ] && { [ "$a" != amd64 ] || [ -f "$manifest" ]; }; then
          opts=$(awk -v t="$guest" '$1 == t { $1 = ""; print; found = 1; exit } END { exit !found }' "$manifest") || continue
        fi
        found=1
        inos_machine "$a" "$guest" "$opts" "$manifest" || continue
        gin "$a"
        unit "$INOS_QUIET" "inos.$a/$guest" "${GIN[@]}" -- inos_on "$a" "inos.$a" "$guest" "$guest" "${INOS_QEMU[@]+"${INOS_QEMU[@]}"}"
      done
      if [ -z "$found" ] && [ "$PHASE" = rest ]; then record fail inos "$guest" "unknown test for $arch_scope"; fi
    done
  done
  INOS_QEMU=()
  wait
else
  if want_axis guests && { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
    held "kernel.build.$arch_scope" repo+:kernel "${LIB[@]}" -- suite_builds "" "$arch_scope"
  fi
  # The guest tests that judge a time, with the host to themselves.
  PHASE=quiet; guests
  PHASE=rest
  # Then everything else at once: host lints/tests, static checks, builds,
  # Miri, loom, tool tests, and all remaining guest tests.
  if [ "$tier" != fast ] || explicit_only; then
    if in_scope kernel; then
      want_axis miri && held_bg kernel.miri crate:kernel:kernel-core "${LIB[@]}" env:SILICA_MIRI_RUNNER env:SILICA_MIRI_JOBS -- suite_miri
      want_axis loom && held_bg kernel.loom repo+:kernel "${LIB[@]}" "ms:$ms" env:LOOM_MAX_PREEMPTIONS env:LOOM_MAX_BRANCHES -- suite_loom
    fi
    want_axis tools && in_scope os && suite_tools together
  fi
  if want_axis guests; then
    for r in $(all_repos); do
      in_scope "$r" || continue
      [ -f "$(checkout_of "$r")/Cargo.toml" ] || continue
      repo_units "$r" &
    done
  fi
  guests
  if want_axis guests; then
    if { in_scope idl || in_scope os; } && { manifest_repos | grep -Fx idl >/dev/null || grep -q '^idl ' "$WS/bootstrap.pins"; }; then
      held_bg idl.compat crate:idl:silica-idlc path:idl:protocols/silica ws:bootstrap.pins path:os:manifest.toml \
        path:os:tools/check-protocols.sh path:os:tools/lib/common.sh -- run_named os tools/check-protocols.sh idl.compat
    fi
    in=(); for r in $(all_repos); do in+=("repo:$r"); done
    held_bg unsafe "${in[@]}" ws:spec/UNSAFE_MODULES.md -- suite_unsafe
    while IFS= read -r f; do in+=("ws:$f"); done < <(ws_files)
    held_bg no_python "${in[@]}" -- suite_no_python
    if [ -x "$TOOLS/check-docs.sh" ]; then
      held_bg docs "${in[@]}" path:os:tools/check-docs.sh -- run_named os tools/check-docs.sh docs
    fi
    if [ -x "$TOOLS/check-target-purity.sh" ]; then
      held_bg target_purity "${in[@]}" path:os:tools/check-target-purity.sh -- run_named os tools/check-target-purity.sh target_purity
    fi
    if { in_scope kernel || in_scope idl || in_scope system; } && { [ -d "$(checkout_of kernel)/kernel-core/src" ] || [ -f "$(checkout_of system)/Cargo.toml" ]; }; then
      ab_in=()
      for r in kernel idl system; do in_scope "$r" && [ -d "$(checkout_of "$r")" ] && ab_in+=("repo:$r"); done
      held_bg arch_boundary "${ab_in[@]}" -- suite_arch_boundary
    fi
    if { in_scope system || in_scope os; } && [ -d "$(checkout_of system)/hosted/src" ]; then
      held_bg hosted_non_posix path:system:hosted/src path:system:hosted/include -- suite_hosted_non_posix
    fi
    if { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
      [ "$tier" = fast ] || held_bg "kernel.build.server.$arch_scope" repo+:kernel "${LIB[@]}" -- suite_builds server "$arch_scope"
    fi
    # The hosted CI definitions test themselves (every workflow parses).
    if in_scope .github && [ -d "$(checkout_of .github)/tests" ]; then
      for t in "$(checkout_of .github)"/tests/*.sh; do
        checks=(repo:.github host:actionlint)
        # Inventory and shard membership depend on every fuzz checkout.
        if [ "${t##*/}" = nightly_fuzz.sh ]; then
          while read -r r; do checks+=("repo:$r"); done < <(all_repos)
        fi
        held_bg ".github.tests/${t##*/}" "${checks[@]}" -- run_named .github "tests/${t##*/}" .github.tests
      done
    fi
    if [ "$tier" = fast ] && { in_scope kernel || in_scope os || in_scope system; }; then
      held_bg size repo+:kernel repo+:system crate:os:silica-image "${LIB[@]}" "${NATIVE[@]}" host:silica-amd64 path:os:tools/size.sh ws:spec/SPEC.md "ms:$ms" -- suite_size
    fi
  fi
  if { ! explicit_only || want_axis kani; } && { in_scope kernel || in_scope os; } && [ -n "$have_kernel" ]; then
    in_scope kernel && held_bg kernel.kani/build crate:kernel:kernel-core host:kani "ms:$ms" -- suite_kani_build
  fi
  wait
  if { [ "$tier" != fast ] || explicit_only; } && want_axis tools && in_scope os; then
    suite_tools alone
  fi
  if want_axis guests && [ "$tier" != fast ] && { in_scope kernel || in_scope os || in_scope system; }; then
    held size repo+:kernel repo+:system crate:os:silica-image "${LIB[@]}" "${NATIVE[@]}" host:silica-amd64 path:os:tools/size.sh ws:spec/SPEC.md "ms:$ms" -- suite_size
  fi
  if [ "$tier" = deep ] || explicit_only; then
    want_axis fuzz && schedule_fuzz
    if want_axis kani && { [ "$tier" = deep ] || explicit_only; }; then
      in_scope kernel && held_bg kernel.kani/proofs crate:kernel:kernel-core host:kani "ms:$ms" -- suite_kani
    fi
    wait
    if want_axis bench && { [ "$tier" = deep ] || explicit_only; }; then
      suite_bench
    fi
  fi
fi

if [ "$PLAN" = 1 ]; then
  plan_summary
  exit 0
fi
# Reject broken or unknown records before they can hide a failure as a skip.
awk -F'\t' 'NF != 4 || $1 !~ /^(pass|fail|skip)$/ || $2 == "" || $3 == "" {
  print "ERROR: malformed test result at row " NR; bad = 1
} END { exit bad }' "$RES" || exit 1
awk -F'\t' '
  { s = $2; seen[s] = 1; if (!(s in order)) { order[s] = ++n; name[n] = s }
    if ($1 == "pass") p[s]++; else if ($1 == "fail") f[s]++; else k[s]++ }
  END { for (i = 1; i <= n; i++) { s = name[i]; printf "%s: pass=%d fail=%d skipped=%d\n", s, p[s], f[s], k[s] } }' "$RES" | sort
awk -F'\t' '$1 == "fail" { r = $4; if (r == "") r = "failed"; printf "ERROR: %s::%s: %s\n", $2, $3, r }' "$RES"
read -r P F K < <(awk -F'\t' '{ if ($1 == "pass") p++; else if ($1 == "fail") f++; else k++ } END { print p+0, f+0, k+0 }' "$RES")
units_summary
if [ "$F" = 0 ] && [ -z "${SILICA_KEEP_RUN:-}" ]; then
  # Reclaim large disk images and firmware copies from passing runs while
  # keeping tiny metadata (units.tsv) used by CI and tests.
  find "$RUN" -type f \( -name '*.img' -o -name '*.vars' -o -name '*.fd' -o -name '*.disk' -o -name '*.bin' \) -delete 2>/dev/null || true
fi
if [ -n "${SILICA_MILESTONE:-}" ] && [ "$K" != 0 ]; then
  echo "ERROR: test::milestone: cannot declare M$ms with $K skipped check(s) (spec/MILESTONES.md)"
fi
echo "RESULT: pass=$P fail=$F skipped=$K time=$(($(date +%s) - start))"
[ "$F" = 0 ] && { [ -z "${SILICA_MILESTONE:-}" ] || [ "$K" = 0 ]; }
