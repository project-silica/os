# image-builder

`silica-image` builds the GPT disk image QEMU boots: one FAT32 EFI System
Partition holding the loader, the kernel and the initial ramdisk. Output is
deterministic (fixed GUIDs and volume id).

    silica-image --out disk.img [--esp-mib 64] \
        [--ramdisk-entry <name>=<host file>]... <ESP/PATH>=<host file>...

`--ramdisk-entry` packs the named files into the ramdisk archive below and
stores it on the ESP as `SILICA/RAMDISK.IMG`. Library: `silica_image::ramdisk`
(`Ramdisk` writes, `parse` validates and reads).

## The boot signature

    silica-image --boot-keys <seed file> <keys file>
    silica-image ... --sign <seed file> [--epoch <n>] [--unsigned <ESP/PATH>=<host file>]...

A loader boots only what its keys signed. `--boot-keys` writes the public
keys of a signing seed (32 secret bytes; made from the host's random source,
mode 0600, when the file is not there) for the loader's build
(`SILICA_BOOT_KEYS`). `--sign` stores `SILICA/BOOT.SIG` on the ESP: the
statement of the kernel image, the ramdisk and the command line
(`SILICA/CMDLINE.TXT`; none is the empty one) as they are in this image, at
`--epoch` (default 0), signed with Ed25519 and ML-DSA-87; both must verify.
A machine that has booted epoch `n` boots nothing below `n` again: raise it
when an image must not be gone back to. `--unsigned` puts a file on the ESP
after signing, replacing one of the same path: how the tests build images
whose kernel, ramdisk or command line is not the one signed. The format is
`silica_formats::bootsig`'s (kernel repository), which is also the verifier
the loader runs.

`tools/` keeps the seed at `target/keys/boot.seed` (`SILICA_BOOT_SEED` names
another) and builds the loader with its keys. A release's seed is the one
secret a release has: whoever holds it decides what every machine built for
it boots.

    silica-image --efi <riscv64 ELF> <EFI program>

makes the EFI program of a loader LLVM links as ELF: it has no RISC-V PE
linker. The segments become sections, the relative relocations become the
base relocations the firmware applies, and a program with a fixed address or a
segment that is both writable and executable is refused.

    silica-image --read <image> <ESP/PATH> <out file>

copies a file out of an image's ESP.

## Ramdisk archive format, version 2

The loader hands the archive to the kernel unchanged. All integers are
little-endian. All offsets count from the first byte of the archive.

Header, 32 bytes:

| offset | size | field |
|-------:|-----:|-------|
| 0 | 8 | magic `SILRAMDK` |
| 8 | 4 | version, `2` (1 had a CRC-32, which no processor here computes in hardware) |
| 12 | 4 | entry count `n` |
| 16 | 8 | total archive length in bytes |
| 24 | 4 | CRC-32C (Castagnoli, as iSCSI; SSE4.2 and Arm compute it in hardware) of the whole archive with this field read as zero |
| 28 | 4 | reserved, zero |

Entry table, `n` records of 48 bytes starting at offset 32:

| offset | size | field |
|-------:|-----:|-------|
| 0 | 32 | name, ASCII `A-Z a-z 0-9 . _ -`, 1 to 31 bytes, NUL padded |
| 32 | 8 | data offset |
| 40 | 8 | data size |

Data follows the table. The first entry starts at the next multiple of 16
after the table; each following entry starts at the next multiple of 16 after
the previous entry's data. Padding bytes are zero. The total length is the end
of the last entry's data rounded up to a multiple of 16 (the end of the padded
table when there are no entries). Names are unique; entries keep the order they
were added in.

A reader rejects the archive (it never partly reads it) when: it is shorter
than the header or table, or its length differs from the length field; the
magic or version is wrong; the checksum fails; a reserved or padding byte is
not zero; a name is empty, too long, has a byte outside the allowed set or
non-NUL bytes after its NUL; two names are equal; or an offset is not the
position given above or an entry runs past the end; or it has more than 4096
entries. One reader does this for every program that reads an archive:
`silica_formats::ramdisk::check` (the kernel's, before it starts the root task;
the image builder's tests; userspace's).
