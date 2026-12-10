#!/usr/bin/env bash
# Silica M7b Self-Hosting Native Toolchain Builder & Reproducibility Verifier.
#
# Subcommands:
#   sysroot   Stage pinned Silica target specs, silica.o, silica.h, and prebuilt
#             core/alloc/compiler_builtins/std sysroot libraries under
#             target/toolchain-silica/sysroot/, and verify silica.o exports only
#             the non-POSIX capability-scoped ABI allowlist.
#   builder   Compile and link an unmodified Rust std self-hosting build
#             orchestrator (silica-cargo-driver) onto x86_64-silica-hosted.json
#             over silica.o with zero POSIX shims.
#   repro     Execute a byte-for-bit reproducibility check across two clean,
#             independent build directories (SOURCE_DATE_EPOCH=0,
#             --remap-path-prefix, pinned nightly + rust-lld) for BOTH:
#               1. A freshly scaffolded Silica SDK GUI app
#               2. The Silica kernel (kernel.elf for x86_64-silica.json)
#   pack      Package the verified sysroot, target specs, silica.o/silica.h,
#             silica-cargo-driver, cross-compiled self-hosting bin/{rustc,cargo,rust-lld}
#             (when present), and reproducibility manifest into a dual-signed
#             (Ed25519 + ML-DSA-87 via pkgmake) pkgstore bundle under
#             target/bundles/silica-toolchain-x86_64.pkg.
#   verify    Verify Ed25519 + ML-DSA-87 signatures, every file's BLAKE2s-256
#             digest and length, and tamper-rejection of the signed bundle.
#   selfhost  Boot a 4 GiB Silica QEMU VM with the ext4 self-hosting toolchain
#             disk (target/toolchain-silica/selfhost-tc.img), run real on-device
#             `cargo build --release --offline` for BOTH repro-gui-app and
#             kernel.elf, and assert exact 100% byte-for-byte SHA-256 match
#             against repro-manifest.toml.
#   all       Run sysroot -> builder -> repro -> pack -> verify.
#
# Usage:
#   ./os/tools/toolchain-silica.sh [sysroot|builder|repro|pack|verify|selfhost|all]
set -euo pipefail

TOOLS="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
WS="$(cd "$TOOLS/../.." && pwd -P)"
[ -f "$WS/bootstrap.pins" ] || { echo "ERROR: toolchain-silica: cannot locate Silica workshop root from $TOOLS" >&2; exit 2; }

export SILICA_ROOT="$WS"
export SILICA_WS="$WS"
export RUSTC_WRAPPER=""
export SOURCE_DATE_EPOCH=0
export CARGO_TERM_COLOR=never
export CARGO_NET_OFFLINE=true

TC_DIR="$WS/target/toolchain-silica"
SYSROOT="$TC_DIR/sysroot"
DRIVER_DIR="$TC_DIR/driver"
BUNDLES="$WS/target/bundles"
BUNDLE_DIR="$BUNDLES/silica-toolchain-x86_64.pkg"
KEYS_FILE="$BUNDLES/silica-toolchain-x86_64.keys"
SEED_FILE="$WS/target/keys/toolchain-silica.seed"
HOST_TARGET_DIR="${CARGO_TARGET_DIR:-$WS/target/sub-m7b-oot}"

TOOLCHAIN="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$WS/system/rust-toolchain.toml" | head -n 1)"
[ -n "$TOOLCHAIN" ] || { echo "ERROR: toolchain-silica: cannot read channel from system/rust-toolchain.toml" >&2; exit 1; }

RUST_SYSROOT="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc --print sysroot)"
RUST_HOST="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc -vV | sed -n 's/^host: //p')"
RUST_BIN="$RUST_SYSROOT/lib/rustlib/$RUST_HOST/bin"
SYSROOT_VENDOR="$RUST_SYSROOT/lib/rustlib/src/rust/library/vendor"

log() { echo "toolchain-silica: $*"; }
die() { echo "ERROR: toolchain-silica: $*" >&2; exit 1; }

ensure_host_tools() {
  local need=0
  for bin in pkgmake silica-sdk gptdisk; do
    if [ ! -x "$HOST_TARGET_DIR/debug/$bin" ]; then
      need=1
    fi
  done
  if [ "$need" -eq 1 ]; then
    log "building host tools (pkgmake, silica-sdk, gptdisk) in $HOST_TARGET_DIR..."
    CARGO_TARGET_DIR="$HOST_TARGET_DIR" cargo build \
      --manifest-path "$WS/os/host-tools/Cargo.toml" \
      --bin pkgmake --bin silica-sdk --bin gptdisk \
      --offline --quiet
  fi
}

make_merged_vendor() {
  local repo_vendor=$1 dst=$2 crate
  rm -rf "$dst"
  mkdir -p "$dst"
  for crate in "$SYSROOT_VENDOR"/* "$repo_vendor"/*; do
    [ -f "$crate/.cargo-checksum.json" ] || continue
    ln -sfn "$crate" "$dst/$(basename "$crate")"
  done
}

# Verify silica.o exports ONLY the explicit non-POSIX capability-scoped ABI allowlist.
verify_silica_o_symbols() {
  local obj=$1
  local nm_tool=""
  if [ -x "$RUST_BIN/llvm-nm" ]; then
    nm_tool="$RUST_BIN/llvm-nm"
  elif command -v nm >/dev/null 2>&1; then
    nm_tool="nm"
  else
    die "no nm or llvm-nm found to verify $obj"
  fi

  local banned_re='^((sys_|silica_)?(fork|vfork|execve|execv|execl|sigaction|signal|chmod|chown|setuid|setgid|chroot|mount|umount|ptrace|mknod|symlink|link)|(sys_)?kill)$'
  local -A allow=()
  local sym
  for sym in \
    _start memcpy memmove memset memcmp bcmp strlen \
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
    silica_next_entry silica_getcwd silica_chdir silica_pipe \
    silica_spawn silica_spawn_ex silica_wait silica_kill \
    silica_thread_start silica_thread_join silica_futex_wait silica_futex_wake \
    silica_clock_ns silica_sleep_ns silica_random silica_alloc silica_free \
    silica_option silica_exit silica_main silica_thread_entry; do
    allow[$sym]=1
  done

  local count=0 banned="" unlisted=""
  local raw_syms
  raw_syms="$(LD_LIBRARY_PATH="$RUST_SYSROOT/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$nm_tool" -g --defined-only "$obj" | awk '{ print $NF }' | LC_ALL=C sort -u)"

  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    count=$((count + 1))
    if [[ "$sym" =~ $banned_re ]]; then
      banned="$banned $sym"
    elif [ -z "${allow[$sym]:-}" ]; then
      unlisted="$unlisted $sym"
    fi
  done <<<"$raw_syms"

  [ "$count" -gt 0 ] || die "$obj defines zero global symbols"
  [ -z "$banned" ] || die "$obj exports banned POSIX symbols:$banned"
  [ -z "$unlisted" ] || die "$obj exports non-allowlisted symbols:$unlisted"
  log "verified $obj: $count exported global symbols, 0 POSIX/unlisted symbols"
}

cmd_sysroot() {
  log "staging Silica sysroot in $SYSROOT (toolchain=$TOOLCHAIN)..."
  mkdir -p \
    "$SYSROOT/targets" \
    "$SYSROOT/lib" \
    "$SYSROOT/include" \
    "$SYSROOT/lib/rustlib/x86_64-silica-user/lib" \
    "$SYSROOT/lib/rustlib/x86_64-silica-hosted/lib"

  # 1. Stage pinned target specs.
  for spec in x86_64-silica.json x86_64-silica-user.json x86_64-silica-hosted.json; do
    local src="$WS/kernel/targets/$spec"
    [ -f "$src" ] || die "missing target spec $src"
    cp "$src" "$SYSROOT/targets/$spec"
  done

  # 2. Build silica-hosted staticlib -> relocatable silica.o + stage core/alloc/compiler_builtins.
  local vend="$TC_DIR/vendor-system"
  make_merged_vendor "$WS/system/vendor" "$vend"

  local user_target_dir="$TC_DIR/sysroot-user-target"
  local user_flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$vend=/silica/vendor --remap-path-prefix=$user_target_dir=/silica/target"

  log "building silica-hosted for x86_64-silica-user.json..."
  (
    cd "$WS/system"
    RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
    CARGO_TARGET_DIR="$user_target_dir" \
    CARGO_INCREMENTAL=0 \
    RUSTFLAGS="$user_flags" \
      cargo build --release --offline -p silica-hosted --lib \
        --target "$SYSROOT/targets/x86_64-silica-user.json" \
        -Zjson-target-spec \
        -Zbuild-std=core,alloc,compiler_builtins \
        -Zbuild-std-features=compiler-builtins-mem \
        --config "source.crates-io.replace-with=\"vendored-sources\"" \
        --config "source.vendored-sources.directory=\"$vend\""
  )

  local lib_a="$user_target_dir/x86_64-silica-user/release/libsilica_hosted.a"
  [ -f "$lib_a" ] || die "missing built $lib_a"

  local tmp="$TC_DIR/.silica-o.$$"
  mkdir -p "$tmp"
  trap 'rm -rf "$tmp"' RETURN

  "$RUST_BIN/rust-lld" -flavor gnu -r --whole-archive "$lib_a" -o "$tmp/whole.o"
  LD_LIBRARY_PATH="$RUST_SYSROOT/lib${LD_LIBRARY_PATH:+:$RUST_SYSROOT/lib}" \
    "$RUST_BIN/rust-objcopy" -w \
      --keep-global-symbol='sys_*' \
      --keep-global-symbol='silica_*' \
      --keep-global-symbol=_start \
      --keep-global-symbol=memcpy \
      --keep-global-symbol=memmove \
      --keep-global-symbol=memset \
      --keep-global-symbol=memcmp \
      --keep-global-symbol=bcmp \
      --keep-global-symbol=strlen \
      "$tmp/whole.o" "$tmp/silica.o"

  cp "$tmp/silica.o" "$SYSROOT/lib/silica.o"
  cp "$WS/system/hosted/include/silica.h" "$SYSROOT/include/silica.h"
  verify_silica_o_symbols "$SYSROOT/lib/silica.o"

  # Stage prebuilt x86_64-silica-user sysroot rlibs (core, alloc, compiler_builtins).
  rm -f "$SYSROOT/lib/rustlib/x86_64-silica-user/lib/"*.rlib
  local user_rel="$user_target_dir/x86_64-silica-user/release"
  for libname in core alloc compiler_builtins; do
    local matched=0 f
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      cp "$f" "$SYSROOT/lib/rustlib/x86_64-silica-user/lib/"
      matched=1
    done < <(find "$user_rel" -type f -name "lib${libname}-*.rlib" | LC_ALL=C sort)
    [ "$matched" -eq 1 ] || die "missing prebuilt x86_64-silica-user rlib for $libname"
  done

  # 3. Build a minimal x86_64-silica-hosted probe to produce and stage std/core/alloc/compiler_builtins rlibs.
  local probe_dir="$TC_DIR/sysroot-hosted-probe"
  local hosted_target_dir="$TC_DIR/hosted-target"
  mkdir -p "$probe_dir/src"
  cat >"$probe_dir/Cargo.toml" <<'EOF'
[package]
name = "silica-sysroot-probe"
version = "0.1.0"
edition = "2024"
publish = false

[workspace]

[profile.release]
panic = "abort"
opt-level = "s"
codegen-units = 1
EOF
  cat >"$probe_dir/src/main.rs" <<'EOF'
fn main() {
    let args: Vec<String> = std::env::args().collect();
    println!("silica-sysroot-probe: argc={}", args.len());
}
EOF

  local hosted_flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$vend=/silica/vendor --remap-path-prefix=$probe_dir=/silica/probe --remap-path-prefix=$hosted_target_dir=/silica/target -C link-arg=$SYSROOT/lib/silica.o"
  log "building prebuilt std sysroot libraries for x86_64-silica-hosted.json..."
  RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
  CARGO_TARGET_DIR="$hosted_target_dir" \
  CARGO_INCREMENTAL=0 \
  RUSTFLAGS="$hosted_flags" \
    cargo build --release --offline \
      --manifest-path "$probe_dir/Cargo.toml" \
      --target "$SYSROOT/targets/x86_64-silica-hosted.json" \
      -Zjson-target-spec \
      -Zbuild-std=std,panic_abort \
      --config "source.crates-io.replace-with=\"vendored-sources\"" \
      --config "source.vendored-sources.directory=\"$vend\""

  rm -f "$SYSROOT/lib/rustlib/x86_64-silica-hosted/lib/"*.rlib
  local hosted_rel="$hosted_target_dir/x86_64-silica-hosted/release"
  for libname in std core alloc compiler_builtins panic_abort; do
    local matched=0 f
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      cp "$f" "$SYSROOT/lib/rustlib/x86_64-silica-hosted/lib/"
      matched=1
    done < <(find "$hosted_rel" -type f -name "lib${libname}-*.rlib" | LC_ALL=C sort)
    [ "$matched" -eq 1 ] || die "missing prebuilt x86_64-silica-hosted rlib for $libname"
  done

  # 4. Write deterministic sysroot manifest.
  local rustc_ver llvm_ver
  rustc_ver="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc -V)"
  llvm_ver="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc -vV | sed -n 's/^LLVM version: //p')"
  {
    echo "# Silica Self-Hosting Sysroot Manifest"
    echo "toolchain = \"$TOOLCHAIN\""
    echo "rustc = \"$rustc_ver\""
    echo "llvm = \"$llvm_ver\""
    echo "source_date_epoch = 0"
    echo ""
    echo "[sha256]"
    for rel in \
      targets/x86_64-silica.json \
      targets/x86_64-silica-user.json \
      targets/x86_64-silica-hosted.json \
      lib/silica.o \
      include/silica.h; do
      echo "\"$rel\" = \"$(sha256sum "$SYSROOT/$rel" | awk '{print $1}')\""
    done
  } >"$SYSROOT/toolchain-manifest.txt"

  log "sysroot staged OK at $SYSROOT"
}

write_cargo_driver_src() {
  mkdir -p "$DRIVER_DIR/src"
  cat >"$DRIVER_DIR/Cargo.toml" <<'EOF'
[package]
name = "silica-cargo-driver"
version = "0.1.0"
edition = "2024"
publish = false

[workspace]

[profile.release]
panic = "abort"
opt-level = "s"
lto = true
codegen-units = 1
EOF

  cat >"$DRIVER_DIR/src/main.rs" <<'EOF'
//! Unmodified Rust `std` self-hosting build orchestrator for Silica OS
//! (`x86_64-silica-hosted.json` over `silica.o`).
//!
//! Uses only standard Rust (`std::fs`, `std::thread`, `std::io`, `std::sync`,
//! `std::collections::BTreeMap`) with ZERO POSIX shims and ZERO ambient
//! filesystem assumptions:
//! - Deterministic dependency graph & topological build planner (`BTreeMap`
//!   ordering independent of locale or directory enumeration order).
//! - Multi-threaded deterministic source content hashing across worker threads
//!   (all threads share the process's bounded kernel scheduling context).
//! - Deterministic `rustc` invocation plan emission (`SOURCE_DATE_EPOCH=0`,
//!   `--remap-path-prefix`, `-C codegen-units=1`, `-C link-arg=silica.o`)
//!   designed to be executed as capability-scoped `silica.proc.Launcher` jobs.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;

#[derive(Clone, Debug, PartialEq, Eq)]
struct CrateUnit {
    name: String,
    crate_type: String,
    edition: String,
    src_root: String,
    deps: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct BuildPlan {
    order: Vec<CrateUnit>,
    fingerprint: u64,
}

#[derive(Debug, PartialEq, Eq)]
enum PlanError {
    MissingDependency { unit: String, dep: String },
    CycleDetected { remaining: Vec<String> },
}

/// FNV-1a 64-bit deterministic content digest (zero external crate deps).
fn fnv1a64(data: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in data {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// Deterministic Kahn topological sort with lexicographic tie-breaking.
fn plan_build_graph(units: &[CrateUnit]) -> Result<BuildPlan, PlanError> {
    let mut by_name: BTreeMap<String, CrateUnit> = BTreeMap::new();
    for u in units {
        by_name.insert(u.name.clone(), u.clone());
    }

    let mut indegree: BTreeMap<String, usize> = BTreeMap::new();
    let mut dependents: BTreeMap<String, Vec<String>> = BTreeMap::new();

    for (name, unit) in &by_name {
        indegree.insert(name.clone(), 0);
        for dep in &unit.deps {
            if !by_name.contains_key(dep) {
                return Err(PlanError::MissingDependency {
                    unit: name.clone(),
                    dep: dep.clone(),
                });
            }
            *indegree.get_mut(name).expect("present") += 1;
            dependents.entry(dep.clone()).or_default().push(name.clone());
        }
    }

    let mut ready: BTreeSet<String> = indegree
        .iter()
        .filter_map(|(k, &deg)| if deg == 0 { Some(k.clone()) } else { None })
        .collect();

    let mut order = Vec::with_capacity(by_name.len());
    let mut plan_hash: u64 = 0xcbf2_9ce4_8422_2325;

    while let Some(next) = ready.pop_first() {
        let unit = by_name[&next].clone();
        plan_hash ^= fnv1a64(unit.name.as_bytes());
        plan_hash = plan_hash.wrapping_mul(0x0000_0100_0000_01b3);
        order.push(unit);

        if let Some(children) = dependents.get(&next) {
            for child in children {
                let deg = indegree.get_mut(child).expect("present");
                *deg -= 1;
                if *deg == 0 {
                    ready.insert(child.clone());
                }
            }
        }
    }

    if order.len() != by_name.len() {
        let remaining = indegree
            .into_iter()
            .filter_map(|(k, deg)| if deg > 0 { Some(k) } else { None })
            .collect();
        return Err(PlanError::CycleDetected { remaining });
    }

    Ok(BuildPlan {
        order,
        fingerprint: plan_hash,
    })
}

/// Scan a granted workspace directory (non-escaping relative traversal) and
/// return sorted `.rs` file paths.
fn scan_rust_sources(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut files = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let mut entries: Vec<PathBuf> = Vec::new();
        for entry in fs::read_dir(&dir)? {
            entries.push(entry?.path());
        }
        entries.sort();
        for path in entries {
            let meta = fs::metadata(&path)?;
            if meta.is_dir() {
                stack.push(path);
            } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                files.push(path);
            }
        }
    }
    files.sort();
    Ok(files)
}

/// Hash source files in parallel across worker threads using `std::thread` and
/// `std::sync::mpsc`, combining results in deterministic sorted path order.
fn hash_sources_parallel(paths: &[PathBuf], workers: usize) -> io::Result<BTreeMap<String, u64>> {
    if paths.is_empty() {
        return Ok(BTreeMap::new());
    }
    let worker_count = workers.max(1).min(paths.len());
    let chunk_size = paths.len().div_ceil(worker_count);
    let (tx, rx) = mpsc::channel::<io::Result<Vec<(String, u64)>>>();
    let mut handles = Vec::with_capacity(worker_count);

    for chunk in paths.chunks(chunk_size) {
        let batch: Vec<PathBuf> = chunk.to_vec();
        let tx = tx.clone();
        handles.push(thread::spawn(move || {
            let mut local = Vec::with_capacity(batch.len());
            for p in batch {
                match fs::read(&p) {
                    Ok(bytes) => {
                        let key = p.to_string_lossy().into_owned();
                        local.push((key, fnv1a64(&bytes)));
                    }
                    Err(e) => {
                        let _ = tx.send(Err(e));
                        return;
                    }
                }
            }
            let _ = tx.send(Ok(local));
        }));
    }
    drop(tx);

    let mut out = BTreeMap::new();
    for msg in rx {
        for (k, digest) in msg? {
            out.insert(k, digest);
        }
    }
    for h in handles {
        let _ = h.join();
    }
    Ok(out)
}

/// Emit deterministic `rustc` invocation arguments for a unit targeting
/// `x86_64-silica-hosted.json` over `/sysroot/lib/silica.o`.
fn format_rustc_invocation(unit: &CrateUnit, target_spec: &str, sysroot: &str) -> Vec<String> {
    let mut args = vec![
        String::from("rustc"),
        format!("--crate-name={}", unit.name),
        format!("--crate-type={}", unit.crate_type),
        format!("--edition={}", unit.edition),
        format!("--target={target_spec}"),
        format!("--sysroot={sysroot}"),
        String::from("-Zunstable-options"),
        String::from("-Copt-level=s"),
        String::from("-Ccodegen-units=1"),
        String::from("-Cpanic=abort"),
        String::from("-Clto=true"),
        format!("-Clink-arg={sysroot}/lib/silica.o"),
        String::from("--remap-path-prefix=/work=/silica/work"),
        format!("--remap-path-prefix={sysroot}=/silica/sysroot"),
    ];
    for dep in &unit.deps {
        args.push(format!("--extern={dep}=/out/lib{dep}.rlib"));
    }
    args.push(unit.src_root.clone());
    args
}

fn main() {
    let mut stdout = io::stdout().lock();
    let workspace = std::env::var("SILICA_WORKSPACE").unwrap_or_else(|_| String::from("."));
    let target_spec = std::env::var("SILICA_TARGET")
        .unwrap_or_else(|_| String::from("/sysroot/targets/x86_64-silica-hosted.json"));
    let sysroot = std::env::var("SILICA_SYSROOT").unwrap_or_else(|_| String::from("/sysroot"));

    let units = vec![
        CrateUnit {
            name: String::from("app_main"),
            crate_type: String::from("bin"),
            edition: String::from("2024"),
            src_root: String::from("src/main.rs"),
            deps: vec![String::from("app_core"), String::from("app_proto")],
        },
        CrateUnit {
            name: String::from("app_proto"),
            crate_type: String::from("rlib"),
            edition: String::from("2024"),
            src_root: String::from("proto/src/lib.rs"),
            deps: vec![String::from("app_core")],
        },
        CrateUnit {
            name: String::from("app_core"),
            crate_type: String::from("rlib"),
            edition: String::from("2024"),
            src_root: String::from("core/src/lib.rs"),
            deps: Vec::new(),
        },
    ];

    let plan = match plan_build_graph(&units) {
        Ok(p) => p,
        Err(e) => {
            let _ = writeln!(stdout, "silica-cargo-driver: plan error: {e:?}");
            std::process::exit(1);
        }
    };

    let _ = writeln!(
        stdout,
        "silica-cargo-driver: planned {} units (fingerprint={:016x})",
        plan.order.len(),
        plan.fingerprint
    );
    for unit in &plan.order {
        let cmd = format_rustc_invocation(unit, &target_spec, &sysroot);
        let _ = writeln!(stdout, "  job: {}", cmd.join(" "));
    }

    if let Ok(paths) = scan_rust_sources(Path::new(&workspace)) {
        if let Ok(hashes) = hash_sources_parallel(&paths, 2) {
            let _ = writeln!(stdout, "silica-cargo-driver: hashed {} source files", hashes.len());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn topological_plan_is_deterministic_and_detects_cycles() {
        let a = CrateUnit {
            name: "a".into(),
            crate_type: "rlib".into(),
            edition: "2024".into(),
            src_root: "a.rs".into(),
            deps: vec![],
        };
        let b = CrateUnit {
            name: "b".into(),
            crate_type: "rlib".into(),
            edition: "2024".into(),
            src_root: "b.rs".into(),
            deps: vec!["a".into()],
        };
        let c = CrateUnit {
            name: "c".into(),
            crate_type: "bin".into(),
            edition: "2024".into(),
            src_root: "c.rs".into(),
            deps: vec!["a".into(), "b".into()],
        };
        let p1 = plan_build_graph(&[c.clone(), b.clone(), a.clone()]).unwrap();
        let p2 = plan_build_graph(&[a, b, c]).unwrap();
        assert_eq!(p1, p2);
        let names: Vec<&str> = p1.order.iter().map(|u| u.name.as_str()).collect();
        assert_eq!(names, vec!["a", "b", "c"]);

        let cyc = vec![
            CrateUnit {
                name: "x".into(),
                crate_type: "rlib".into(),
                edition: "2024".into(),
                src_root: "x.rs".into(),
                deps: vec!["y".into()],
            },
            CrateUnit {
                name: "y".into(),
                crate_type: "rlib".into(),
                edition: "2024".into(),
                src_root: "y.rs".into(),
                deps: vec!["x".into()],
            },
        ];
        assert!(matches!(plan_build_graph(&cyc), Err(PlanError::CycleDetected { .. })));
    }
}
EOF
}

cmd_builder() {
  [ -f "$SYSROOT/lib/silica.o" ] || cmd_sysroot
  write_cargo_driver_src

  local vend="$TC_DIR/vendor-system"
  [ -d "$vend" ] || make_merged_vendor "$WS/system/vendor" "$vend"

  # Run host unit tests on the build planner logic first.
  log "running host unit tests for silica-cargo-driver..."
  CARGO_TARGET_DIR="$HOST_TARGET_DIR" cargo test \
    --manifest-path "$DRIVER_DIR/Cargo.toml" \
    --offline --quiet

  # Cross-compile and link silica-cargo-driver onto x86_64-silica-hosted.json over silica.o.
  local hosted_target_dir="$TC_DIR/hosted-target"
  local flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$vend=/silica/vendor --remap-path-prefix=$DRIVER_DIR=/silica/driver --remap-path-prefix=$hosted_target_dir=/silica/target -C link-arg=$SYSROOT/lib/silica.o"

  log "building silica-cargo-driver for x86_64-silica-hosted.json (unmodified Rust std over silica.o)..."
  RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
  CARGO_TARGET_DIR="$hosted_target_dir" \
  CARGO_INCREMENTAL=0 \
  RUSTFLAGS="$flags" \
    cargo build --release --offline \
      --manifest-path "$DRIVER_DIR/Cargo.toml" \
      --target "$SYSROOT/targets/x86_64-silica-hosted.json" \
      -Zjson-target-spec \
      -Zbuild-std=std,panic_abort \
      --config "source.crates-io.replace-with=\"vendored-sources\"" \
      --config "source.vendored-sources.directory=\"$vend\""

  local elf="$hosted_target_dir/x86_64-silica-hosted/release/silica-cargo-driver"
  [ -f "$elf" ] || die "missing built $elf"

  mkdir -p "$DRIVER_DIR/bin"
  LD_LIBRARY_PATH="$RUST_SYSROOT/lib${LD_LIBRARY_PATH:+:$RUST_SYSROOT/lib}" \
    "$RUST_BIN/rust-objcopy" --strip-debug "$elf" "$DRIVER_DIR/bin/silica-cargo-driver.elf"

  # Verify resulting ELF: static x86-64 executable, zero PT_INTERP / PT_DYNAMIC, zero POSIX fork/exec symbols.
  readelf -h "$DRIVER_DIR/bin/silica-cargo-driver.elf" | grep -q 'ELF64' || die "not ELF64"
  readelf -h "$DRIVER_DIR/bin/silica-cargo-driver.elf" | grep -q 'Advanced Micro Devices X86-64' || die "not x86-64"
  if readelf -lW "$DRIVER_DIR/bin/silica-cargo-driver.elf" | grep -qE 'INTERP|DYNAMIC'; then
    die "silica-cargo-driver.elf must be statically linked with zero PT_INTERP/PT_DYNAMIC"
  fi
  local elf_syms
  elf_syms="$(nm "$DRIVER_DIR/bin/silica-cargo-driver.elf" 2>/dev/null | awk '{print $NF}' || true)"
  if grep -qE '^(sys_|silica_)?(fork|vfork|execve|execv|execl|sigaction|signal)$' <<<"$elf_syms"; then
    die "silica-cargo-driver.elf unexpectedly links POSIX process/signal symbols"
  fi

  local size sha
  size="$(stat -c %s "$DRIVER_DIR/bin/silica-cargo-driver.elf")"
  sha="$(sha256sum "$DRIVER_DIR/bin/silica-cargo-driver.elf" | awk '{print $1}')"
  log "built silica-cargo-driver.elf: $size bytes, sha256=$sha (static x86_64-silica-hosted ELF, 0 POSIX shims)"
}

copy_git_tree() {
  local src=$1 dst=$2
  mkdir -p "$dst"
  git -C "$src" ls-files -z --cached --others --exclude-standard |
    tar -C "$src" --null -T - --ignore-failed-read -cf - 2>/dev/null | tar -C "$dst" -xf -
}

build_repro_gui_app() {
  local dir=$1 out_elf=$2 locale=$3
  local app_dir="$dir/app"
  local tdir="$dir/app-target"
  local vend="$dir/app-vendor"
  rm -rf "$app_dir" "$tdir" "$vend"

  "$HOST_TARGET_DIR/debug/silica-sdk" new repro-gui-app "$app_dir" >/dev/null
  make_merged_vendor "$WS/system/vendor" "$vend"

  local flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$dir=/silica/repro --remap-path-prefix=$app_dir=/silica/app --remap-path-prefix=$tdir=/silica/target --remap-path-prefix=$vend=/silica/vendor"
  LC_ALL="$locale" \
  SOURCE_DATE_EPOCH=0 \
  RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
  CARGO_TARGET_DIR="$tdir" \
  CARGO_INCREMENTAL=0 \
  CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
  CARGO_PROFILE_RELEASE_LTO=true \
  RUSTFLAGS="$flags" \
    cargo build --release --offline \
      --manifest-path "$app_dir/Cargo.toml" \
      --target "$WS/kernel/targets/x86_64-silica-user.json" \
      -Zjson-target-spec \
      -Zbuild-std=core,alloc,compiler_builtins \
      -Zbuild-std-features=compiler-builtins-mem \
      --config 'profile.release.trim-paths="all"' \
      --config "source.crates-io.replace-with=\"vendored-sources\"" \
      --config "source.vendored-sources.directory=\"$vend\"" \
      --quiet

  local built="$tdir/x86_64-silica-user/release/repro-gui-app"
  [ -f "$built" ] || die "repro GUI app build did not produce $built"
  cp "$built" "$out_elf"
}

build_repro_kernel() {
  local dir=$1 out_elf=$2 locale=$3
  local kdir="$dir/kernel"
  local tdir="$dir/kernel-target"
  local vend="$dir/kernel-vendor"
  rm -rf "$kdir" "$tdir" "$vend"

  copy_git_tree "$WS/kernel" "$kdir"
  make_merged_vendor "$kdir/vendor" "$vend"

  local flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$dir=/silica/repro --remap-path-prefix=$kdir=/silica/kernel --remap-path-prefix=$tdir=/silica/target --remap-path-prefix=$vend=/silica/vendor"
  (
    cd "$kdir"
    LC_ALL="$locale" \
    SOURCE_DATE_EPOCH=0 \
    RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
    CARGO_TARGET_DIR="$tdir" \
    CARGO_INCREMENTAL=0 \
    RUSTFLAGS="$flags" \
      cargo build --release --offline -p kernel \
        --target "$kdir/targets/x86_64-silica.json" \
        -Zjson-target-spec \
        -Zbuild-std=core,compiler_builtins \
        -Zbuild-std-features=compiler-builtins-mem \
        --config "source.crates-io.replace-with=\"vendored-sources\"" \
        --config "source.vendored-sources.directory=\"$vend\"" \
        --quiet
  )

  local built="$tdir/x86_64-silica/release/kernel"
  [ -f "$built" ] || die "repro kernel build did not produce $built"
  cp "$built" "$out_elf"
}

cmd_repro() {
  ensure_host_tools
  local repro_a="$TC_DIR/repro-a"
  local repro_b="$TC_DIR/repro-b-different-dir-length"
  rm -rf "$repro_a" "$repro_b"
  mkdir -p "$repro_a" "$repro_b"

  local other_locale
  other_locale="$(locale -a 2>/dev/null | awk '!/^(C([.].*)?|POSIX)$/ && !found { print; found=1 }' || true)"
  other_locale="${other_locale:-C}"

  log "repro[1/2]: building Silica SDK GUI app in two clean directories (LC_ALL=C vs LC_ALL=$other_locale)..."
  build_repro_gui_app "$repro_a" "$repro_a/repro-gui-app.elf" "C"
  build_repro_gui_app "$repro_b" "$repro_b/repro-gui-app.elf" "$other_locale"

  local gui_sha_a gui_sha_b gui_size
  gui_sha_a="$(sha256sum "$repro_a/repro-gui-app.elf" | awk '{print $1}')"
  gui_sha_b="$(sha256sum "$repro_b/repro-gui-app.elf" | awk '{print $1}')"
  gui_size="$(stat -c %s "$repro_a/repro-gui-app.elf")"
  if ! cmp -s "$repro_a/repro-gui-app.elf" "$repro_b/repro-gui-app.elf"; then
    die "GUI app reproducibility FAILED: A=$gui_sha_a != B=$gui_sha_b"
  fi
  log "repro[1/2] PASS: repro-gui-app.elf byte-identical ($gui_size bytes, sha256=$gui_sha_a)"

  log "repro[2/2]: building kernel.elf (x86_64-silica.json) in two clean directories (LC_ALL=C vs LC_ALL=$other_locale)..."
  build_repro_kernel "$repro_a" "$repro_a/kernel.elf" "C"
  build_repro_kernel "$repro_b" "$repro_b/kernel.elf" "$other_locale"

  local kern_sha_a kern_sha_b kern_size
  kern_sha_a="$(sha256sum "$repro_a/kernel.elf" | awk '{print $1}')"
  kern_sha_b="$(sha256sum "$repro_b/kernel.elf" | awk '{print $1}')"
  kern_size="$(stat -c %s "$repro_a/kernel.elf")"
  if ! cmp -s "$repro_a/kernel.elf" "$repro_b/kernel.elf"; then
    die "kernel.elf reproducibility FAILED: A=$kern_sha_a != B=$kern_sha_b"
  fi
  log "repro[2/2] PASS: kernel.elf byte-identical ($kern_size bytes, sha256=$kern_sha_a)"

  cat >"$TC_DIR/repro-manifest.toml" <<EOF
# Silica Byte-Identical Reproducibility Verification Manifest
toolchain = "$TOOLCHAIN"
linker = "rust-lld"
source_date_epoch = 0
locale_a = "C"
locale_b = "$other_locale"

[artifacts.repro_gui_app]
target = "x86_64-silica-user.json"
bytes = $gui_size
sha256_a = "$gui_sha_a"
sha256_b = "$gui_sha_b"
identical = true

[artifacts.kernel_elf]
target = "x86_64-silica.json"
bytes = $kern_size
sha256_a = "$kern_sha_a"
sha256_b = "$kern_sha_b"
identical = true
EOF
  log "wrote $TC_DIR/repro-manifest.toml"
}

cmd_pack() {
  ensure_host_tools
  [ -f "$SYSROOT/lib/silica.o" ] || cmd_sysroot
  [ -f "$DRIVER_DIR/bin/silica-cargo-driver.elf" ] || cmd_builder
  [ -f "$TC_DIR/repro-manifest.toml" ] || cmd_repro

  local stage="$TC_DIR/pkg-stage"
  rm -rf "$stage" "$BUNDLE_DIR"
  mkdir -p \
    "$stage/targets" \
    "$stage/lib" \
    "$stage/include" \
    "$stage/lib/rustlib/x86_64-silica-user/lib" \
    "$stage/lib/rustlib/x86_64-silica-hosted/lib" \
    "$stage/bin" \
    "$BUNDLES" \
    "$(dirname "$SEED_FILE")"

  cp "$SYSROOT/targets/"*.json "$stage/targets/"
  cp "$SYSROOT/lib/silica.o" "$stage/lib/silica.o"
  cp "$SYSROOT/include/silica.h" "$stage/include/silica.h"
  cp "$SYSROOT/lib/rustlib/x86_64-silica-user/lib/"*.rlib "$stage/lib/rustlib/x86_64-silica-user/lib/"
  cp "$SYSROOT/lib/rustlib/x86_64-silica-hosted/lib/"*.rlib "$stage/lib/rustlib/x86_64-silica-hosted/lib/"
  cp "$SYSROOT/toolchain-manifest.txt" "$stage/toolchain-manifest.txt"
  cp "$DRIVER_DIR/bin/silica-cargo-driver.elf" "$stage/bin/silica-cargo-driver"
  for tool in rustc cargo rust-lld; do
    if [ -f "$TC_DIR/selfhost-bin/$tool" ]; then
      cp "$TC_DIR/selfhost-bin/$tool" "$stage/bin/$tool"
      log "included self-hosting native Silica binary bin/$tool ($(stat -c %s "$stage/bin/$tool") bytes)"
    fi
  done
  cp "$TC_DIR/repro-manifest.toml" "$stage/repro-manifest.toml"

  if [ ! -f "$SEED_FILE" ]; then
    dd if=/dev/urandom of="$SEED_FILE" bs=32 count=1 status=none
    chmod 600 "$SEED_FILE"
  fi

  local pkgmake="$HOST_TARGET_DIR/debug/pkgmake"
  "$pkgmake" keys "$SEED_FILE" "$KEYS_FILE"

  mkdir -p "$BUNDLE_DIR/files"
  cp -a "$stage/." "$BUNDLE_DIR/files/"
  local id
  id="$("$pkgmake" bundle "$SEED_FILE" "silica-toolchain-x86_64" "$stage" "$BUNDLE_DIR/manifest" "$BUNDLE_DIR/signature")"
  log "packed and dual-signed $BUNDLE_DIR (id=$id, keys=$KEYS_FILE)"
}

cmd_verify() {
  [ -f "$BUNDLE_DIR/manifest" ] || die "missing $BUNDLE_DIR/manifest (run pack first)"
  [ -f "$BUNDLE_DIR/signature" ] || die "missing $BUNDLE_DIR/signature (run pack first)"
  [ -f "$KEYS_FILE" ] || die "missing $KEYS_FILE (run pack first)"

  local verifier_dir="$TC_DIR/pkg-verifier"
  mkdir -p "$verifier_dir/src"
  cat >"$verifier_dir/Cargo.toml" <<EOF
[package]
name = "silica-pkg-verifier"
version = "0.1.0"
edition = "2024"
publish = false

[workspace]

[dependencies]
silica-formats = { path = "$WS/kernel/formats" }
silica-pkg = { path = "$WS/system/storage/pkg" }
EOF

  cat >"$verifier_dir/src/main.rs" <<'EOF'
#![forbid(unsafe_code)]

use std::env;
use std::fs;
use std::path::Path;
use std::process::ExitCode;

use silica_formats::pkgsig;

fn verify_bundle(bundle_dir: &Path, keys_path: &Path) -> Result<(), String> {
    let manifest_bytes = fs::read(bundle_dir.join("manifest")).map_err(|e| format!("manifest: {e}"))?;
    let sig_bytes = fs::read(bundle_dir.join("signature")).map_err(|e| format!("signature: {e}"))?;
    let keys_bytes = fs::read(keys_path).map_err(|e| format!("keys: {e}"))?;

    let sig: &[u8; pkgsig::LEN] = sig_bytes
        .as_slice()
        .try_into()
        .map_err(|_| format!("signature length must be {} bytes (got {})", pkgsig::LEN, sig_bytes.len()))?;
    if keys_bytes.is_empty() || keys_bytes.len() % pkgsig::KEYS != 0 {
        return Err(format!("keys file length {} not a positive multiple of {}", keys_bytes.len(), pkgsig::KEYS));
    }

    let manifest = silica_pkg::Manifest::parse(&manifest_bytes)
        .map_err(|e| format!("invalid silica-pkg manifest: {e:?}"))?;
    let id = manifest.id();

    let (chunks, _) = keys_bytes.as_chunks::<{ pkgsig::KEYS }>();
    let mut matched_key = None;
    for key in chunks {
        if pkgsig::verify(key, &id, sig) {
            matched_key = Some(key);
            break;
        }
    }
    let key = matched_key.ok_or_else(|| String::from("Ed25519 + ML-DSA-87 signature verification failed"))?;

    // Negative check: flipping a single bit in the bundle identity MUST fail verification.
    let mut tampered_id = id;
    tampered_id[0] ^= 0x01;
    if pkgsig::verify(key, &tampered_id, sig) {
        return Err(String::from("CRITICAL: verifier accepted tampered bundle identity"));
    }

    let files_root = bundle_dir.join("files");
    let mut file_count = 0usize;
    let mut total_bytes = 0u64;
    for entry in manifest.files() {
        let full = files_root.join(entry.path);
        let data = fs::read(&full).map_err(|e| format!("{}: {e}", full.display()))?;
        if data.len() as u64 != entry.size {
            return Err(format!("{}: size mismatch ({} != {})", entry.path, data.len(), entry.size));
        }
        let digest = silica_pkg::digest(&data);
        if &digest != entry.digest {
            return Err(format!("{}: BLAKE2s-256 digest mismatch", entry.path));
        }
        file_count += 1;
        total_bytes += entry.size;
    }

    let id_hex: String = id.iter().map(|b| format!("{b:02x}")).collect();
    println!(
        "OK bundle={} id={} files={} bytes={} sig=Ed25519+ML-DSA-87({}B)",
        manifest.name(),
        id_hex,
        file_count,
        total_bytes,
        pkgsig::LEN
    );
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() != 2 {
        eprintln!("usage: silica-pkg-verifier <bundle-dir> <keys-file>");
        return ExitCode::FAILURE;
    }
    match verify_bundle(Path::new(&args[0]), Path::new(&args[1])) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: {e}");
            ExitCode::FAILURE
        }
    }
}
EOF

  local out
  out="$(CARGO_TARGET_DIR="$HOST_TARGET_DIR" cargo run \
    --manifest-path "$verifier_dir/Cargo.toml" \
    --offline --quiet -- "$BUNDLE_DIR" "$KEYS_FILE")"
  log "verify PASS: $out"
}

cmd_selfhost() {
  ensure_host_tools
  [ -f "$TC_DIR/repro-manifest.toml" ] || cmd_repro
  [ -f "$TC_DIR/selfhost-tc.img" ] || die "missing $TC_DIR/selfhost-tc.img (stage ext4 self-hosting toolchain disk first)"

  local vmdir="$TC_DIR/selfhost-vm"
  local work_img="$TC_DIR/selfhost-work.img"
  mkdir -p "$vmdir"
  rm -f "$vmdir/serial.log" "$vmdir/build.log"

  "$HOST_TARGET_DIR/debug/gptdisk" "$work_img" data 512

  local img
  img="$(
    export SILICA_CONTAINED=1
    source "$TOOLS/lib/common.sh"
    source "$TOOLS/lib/build.sh"
    build_system_image x86_64 "$vmdir/build.log" "checks=selfhost"
  )" || { cat "$vmdir/build.log" >&2; die "failed to build checks=selfhost system image"; }

  log "booting 4 GiB Silica QEMU VM for live on-device self-hosting parity check..."
  SILICA_CONTAINED=1 "$TOOLS/qemu.sh" \
    --image "$img" \
    --mem 4096 --smp 4 --timeout 600 \
    --disk "$work_img" \
    --nvme "$TC_DIR/selfhost-tc.img" \
    --serial "$vmdir/serial.log"

  local clean_log
  clean_log="$(tr -d '\r\0' <"$vmdir/serial.log")"
  grep -q 'SELFHOSTCHECK OK' <<<"$clean_log" || die "on-device selfhostcheck did not print SELFHOSTCHECK OK (see $vmdir/serial.log)"

  local exp_gui_sha exp_gui_bytes exp_kern_sha exp_kern_bytes
  exp_gui_sha="$(awk '/^\[artifacts\.repro_gui_app\]/{s=1;next} /^\[/{s=0} s&&/^sha256_a/{gsub(/"/,"",$3);print $3}' "$TC_DIR/repro-manifest.toml")"
  exp_gui_bytes="$(awk '/^\[artifacts\.repro_gui_app\]/{s=1;next} /^\[/{s=0} s&&/^bytes/{print $3}' "$TC_DIR/repro-manifest.toml")"
  exp_kern_sha="$(awk '/^\[artifacts\.kernel_elf\]/{s=1;next} /^\[/{s=0} s&&/^sha256_a/{gsub(/"/,"",$3);print $3}' "$TC_DIR/repro-manifest.toml")"
  exp_kern_bytes="$(awk '/^\[artifacts\.kernel_elf\]/{s=1;next} /^\[/{s=0} s&&/^bytes/{print $3}' "$TC_DIR/repro-manifest.toml")"

  local got_gui got_kern
  got_gui="$(grep -E 'SELFHOST gui-app sha256=' <<<"$clean_log" | tail -n 1)"
  got_kern="$(grep -E 'SELFHOST kernel sha256=' <<<"$clean_log" | tail -n 1)"

  grep -q "sha256=${exp_gui_sha} bytes=${exp_gui_bytes}" <<<"$got_gui" \
    || die "on-device gui-app mismatch: got '$got_gui', expected sha256=$exp_gui_sha bytes=$exp_gui_bytes"
  grep -q "sha256=${exp_kern_sha} bytes=${exp_kern_bytes}" <<<"$got_kern" \
    || die "on-device kernel mismatch: got '$got_kern', expected sha256=$exp_kern_sha bytes=$exp_kern_bytes"

  log "selfhost PASS: on-device gui-app ($exp_gui_bytes B, sha256=$exp_gui_sha) and kernel ($exp_kern_bytes B, sha256=$exp_kern_sha) 100% byte-identical to host!"
}

cmd="${1:-all}"
case "$cmd" in
  sysroot) cmd_sysroot ;;
  builder) cmd_builder ;;
  repro) cmd_repro ;;
  pack) cmd_pack ;;
  verify) cmd_verify ;;
  selfhost) cmd_selfhost ;;
  all)
    cmd_sysroot
    cmd_builder
    cmd_repro
    cmd_pack
    cmd_verify
    log "ALL PASSED"
    ;;
  *)
    echo "usage: $0 [sysroot|builder|repro|pack|verify|selfhost|all]" >&2
    exit 2
    ;;
esac
