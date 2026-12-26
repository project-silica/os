# os

Integration repository for the disk image builder, host tools, Silica benchmark gates (`bench/`), and the workshop build and verification scripts (`tools/`).

## Workspace Crates

| Crate | Role |
| --- | --- |
| `image-builder` | `silica-image` deterministic GPT + FAT32 ESP + Ramdisk v2 builder (see `image-builder/README.md`). |
| `host-tools` | Rust host utilities (`silica` unified agentic CLI, `silica-remote`, `gptdisk`, `pkgmake`, `httpload`, `sntpd`, `screen`, `remoteprobe`, `tcpinterop`, `tcpbench`, `nethostile`). |

## Key Tools (`tools/`)

- `silica` — unified agent-first CLI (`--format json|ndjson|table`, exit codes `0..5`, `schema`, `remote`, `dev`).

- `init.sh`, `sync.sh`, `pin.sh`, `landed.sh`, `gc.sh` — environment, repo pinning, hygiene, and `target/` cleanup.
- `dev` — builds the tools written in Rust (`host-tools/src/dev` on top of `../devtools`, the standard library only) when their source changed, and runs the one it was called as. The tools that are links to it: `gc.sh`, `landed.sh`, `symbolize.sh`, `check-deps.sh`, `check-docs.sh`, `check-unsafe.sh`, `rules.sh`, `check-target-purity.sh`, `check-protocols.sh`, `pin.sh`, `sync.sh`, `init.sh`, `patched-crates.sh`, `size.sh`, `repro.sh`, `ci.sh`, `golden.sh`, `sdk.sh`, `lib/prebuilt.sh` (for `toolchain.sh --prebuilt`).
- `guests.sh` — the runner of the guest tests that crates declare in their `Cargo.toml` (the format: [../devtools/README.md](../devtools/README.md)), called by `dev test --guest` and by `test.sh`. `guest_boot.rs` builds the image and boots it through `lib/build.sh` and `qemu.sh`, `guest_judge.rs` decides from the output, `guest_choice.rs` picks what a change needs from the crates' dependencies, `guest_kept.rs` keeps results by their inputs. A test that is declared is no longer run from `lib/tests.sh`.
- `boot.sh`, `qemu.sh`, `symbolize.sh` — build and boot `roottest` or `--system` images on `amd64`/`aarch64` with crash/hang diagnostics. Every image is signed and every loader built with the keys of `target/keys/boot.seed` (made on first use; `SILICA_BOOT_SEED` names a release's, `SILICA_BOOT_EPOCH` its rollback epoch); `qemu.sh --tpm <dir>` gives the machine a TPM 2.0 (swtpm) whose state is that directory.
- `test.sh`, `rules.sh`, `check-unsafe.sh`, `check-deps.sh`, `check-protocols.sh`, `check-docs.sh`, `size.sh`, `repro.sh`, `fuzz.sh` — verification tiers and gates.
- `bench.sh`, `profile.sh` — instruction counts (`--only insns`), KVM hardware-limit timings, self-ratchets (`bench/ratchet.tsv`), open gaps (`bench/open.tsv`).
- `ci.sh` — CI runner.

## Local Checks

Set `SILICA_REQUIRE_KVM=1` to require acceleration for default AMD64
machines throughout a run. CPU model tests explicitly use emulation.
The server idle check always requires KVM and compares the running
machine's per-CPU halt wakeups over 60 seconds. With `SILICA_NO_KVM=1`
you can exercise other guests under emulation.

```sh
./tools/test.sh --fast --repo os                                  # fast checks for os crates and size gate
./tools/test.sh --full --repo os                                  # includes tools/tests/*.sh self-test suite
./tools/guests.sh NAME...                                         # boot these declared guest tests; `all`, or none for what differs
./tools/check-docs.sh                                             # verify doc budgets and workspace crate maps
./tools/gc.sh --dry-run                                           # inspect reclaimable target/{runs,cache} space
```

License: MIT OR Apache-2.0.
