# os

Integration repository: component pins (`manifest.toml`), disk image builder, host tools, Linux benchmark baselines (`bench/`), and the workshop build/test/benchmark/CI scripts (`tools/`).

## Workspace Crates

| Crate | Role |
| --- | --- |
| `image-builder` | `silica-image` deterministic GPT + FAT32 ESP + Ramdisk v2 builder (see `image-builder/README.md`). |
| `host-tools` | Rust host utilities (`silica` unified agentic CLI, `silica-remote`, `gptdisk`, `pkgmake`, `httpload`, `sntpd`, `screen`, `remoteprobe`, `tcpinterop`, `tcpbench`, `nethostile`). |

## Key Tools (`tools/`)

- `silica` — unified agent-first CLI (`--format json|ndjson|table`, exit codes `0..5`, `schema`, `remote`, `dev`).

- `init.sh`, `sync.sh`, `pin.sh`, `landed.sh`, `gc.sh` — environment, repo pinning, hygiene, and `target/` cleanup.
- `boot.sh`, `qemu.sh`, `symbolize.sh` — build and boot `roottest` or `--system` images on `x86_64`/`aarch64` with crash/hang diagnostics. Every image is signed and every loader built with the keys of `target/keys/boot.seed` (made on first use; `SILICA_BOOT_SEED` names a release's, `SILICA_BOOT_EPOCH` its rollback epoch); `qemu.sh --tpm <dir>` gives the machine a TPM 2.0 (swtpm) whose state is that directory.
- `test.sh`, `check-deps.sh`, `check-protocols.sh`, `check-docs.sh`, `size.sh`, `repro.sh`, `fuzz.sh` — verification tiers and gates.
- `bench.sh`, `profile.sh` — instruction counts (`--only insns`), KVM timings vs locked Linux (`bench/reference.tsv`), ratchets (`bench/ratchet.tsv`), open gaps (`bench/open.tsv`).
- `ci.sh`, `toolchain-image.sh`, `image/Containerfile` — CI runner and reproducible container definition.

## Local Checks

```sh
./tools/test.sh --fast --repo os                                  # fast checks for os crates and size gate
./tools/test.sh --full --repo os                                  # includes tools/tests/*.sh self-test suite
./tools/check-docs.sh                                             # verify doc budgets and workspace crate maps
./tools/gc.sh --dry-run                                           # inspect reclaimable target/{runs,cache} space
```

License: MIT OR Apache-2.0.
