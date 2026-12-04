//! `silica-image --out <disk.img> [--esp-mib <n>] <ESP/PATH>=<host file>...`
//!
//! Writes a GPT disk image with one FAT32 EFI System Partition.
//!
//! `--ramdisk-entry <name>=<host file>` (repeatable) packs the named server
//! images into the initial ramdisk archive and stores it on the ESP at
//! `SILICA/RAMDISK.IMG`.
//!
//! `--damage-ramdisk <byte>` (for tests) flips the bits of that byte of the
//! archive once it is built: a boot that must refuse a damaged archive is
//! tested with it.
//!
//! `--sign <seed file>` adds `SILICA/BOOT.SIG`: the statement of exactly
//! this kernel image, boot archive and command line, at `--epoch <n>`
//! (default 0), signed with Ed25519 and ML-DSA-87 by the keys made from the
//! seed (`silica_formats::bootsig`). A loader boots nothing without it.
//! `--unsigned <ESP/PATH>=<host file>` (for tests) puts a file on the ESP
//! after the signature is made, in place of the one signed if there is
//! one: what a boot must refuse.
//!
//! `--installed` makes an installed disk instead (`silica_formats::slots`):
//! the ESP holds the loader alone, and the kernel image, the boot archive,
//! the command line and the signature go into system slot 0, beside an
//! empty slot 1 and a boot state with slot 0 active, laid out as the
//! installer lays out a disk (`silica_formats::slots::Plan`). Each slot is
//! `--slot-mib <n>` MiB (default: twice the system, rounded up to a MiB,
//! so an update of the same size and more fits); the data partition,
//! empty, `--data-mib <n>` MiB (at least, and by default, 64).
//! `--slot-out <file>` also writes slot 0's image there (what an update
//! to this system carries); `--second-slot <slot image>` puts one in slot
//! 1, and `--trial` puts slot 1 on trial (a disk an update was just
//! written to).
//!
//! `silica-image --slot <signature> <kernel> <archive> <cmdline> <out>`
//! writes the slot image of those four files: what an update carries.
//!
//! `silica-image --read <disk image> <ESP/PATH> <host file>` copies one file
//! of an image out: what a test compares with what a machine measured.
//!
//! `silica-image --boot-keys <seed file> <keys file>` writes the public
//! keys of a seed, which a loader is built with (`SILICA_BOOT_KEYS`). A
//! seed file that does not exist is made first, from the host's random
//! bytes, readable by its owner alone.

use std::process::ExitCode;

const KERNEL: &str = "SILICA/KERNEL.ELF";
const ARCHIVE: &str = "SILICA/RAMDISK.IMG";
const CMDLINE: &str = "SILICA/CMDLINE.TXT";
const SIGNATURE: &str = "SILICA/BOOT.SIG";
const READ: &str = "--read needs <disk image> <ESP/PATH> <host file>";

/// The seed in `path`.
fn seed(path: &str) -> Result<[u8; 32], String> {
    std::fs::read(path)
        .map_err(|e| format!("{path}: {e}"))?
        .try_into()
        .map_err(|_| format!("{path}: a seed is 32 bytes"))
}

/// `--boot-keys`: the public keys of the seed in `path` into `out`; the
/// seed made first when there is none.
fn boot_keys(path: &str, out: &str) -> Result<(), String> {
    use std::io::{Read, Write};
    use std::os::unix::fs::OpenOptionsExt;
    if !std::path::Path::new(path).exists() {
        let mut bytes = [0u8; 32];
        std::fs::File::open("/dev/urandom")
            .and_then(|mut f| f.read_exact(&mut bytes))
            .map_err(|e| format!("/dev/urandom: {e}"))?;
        // Made whole under another name, then given its own: no reader
        // finds half a seed, and of two makers one wins.
        let tmp = format!("{path}.{}", std::process::id());
        let made = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .and_then(|mut f| f.write_all(&bytes));
        made.map_err(|e| format!("{tmp}: {e}"))?;
        if std::fs::hard_link(&tmp, path).is_err() && !std::path::Path::new(path).exists() {
            return Err(format!("{path}: cannot be made"));
        }
        let _ = std::fs::remove_file(&tmp);
    }
    let keys = silica_formats::bootsig::sign::keys(&seed(path)?);
    let tmp = format!("{out}.{}", std::process::id());
    std::fs::write(&tmp, keys)
        .and_then(|()| std::fs::rename(&tmp, out))
        .map_err(|e| format!("{out}: {e}"))
}

fn run() -> Result<(), String> {
    let mut out = None;
    let mut files = std::collections::BTreeMap::new();
    let mut unsigned = Vec::new();
    let (mut sign, mut epoch) = (None, 0u64);
    let mut esp_mib = 64u64;
    let mut image = silica_image::Image::new();
    let mut ramdisk = silica_image::ramdisk::Ramdisk::new();
    let mut packed = false;
    let mut damage: Option<usize> = None;
    let (mut installed, mut slot_mib, mut data_mib) = (false, None, 0u64);
    let (mut second, mut trial, mut slot_out) = (None, false, None);
    let number = |v: Option<String>, what: &str| {
        v.and_then(|v| v.parse::<u64>().ok())
            .ok_or_else(|| format!("{what} needs a number"))
    };
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--out" => out = args.next(),
            "--esp-mib" => {
                esp_mib = args
                    .next()
                    .and_then(|v| v.parse().ok())
                    .ok_or("--esp-mib needs a number")?;
            }
            "--damage-ramdisk" => {
                damage = Some(
                    args.next()
                        .and_then(|v| v.parse().ok())
                        .ok_or("--damage-ramdisk needs a byte offset")?,
                );
            }
            "--installed" => installed = true,
            "--slot-mib" => slot_mib = Some(number(args.next(), "--slot-mib")?),
            "--data-mib" => data_mib = number(args.next(), "--data-mib")?,
            "--second-slot" => {
                let p = args.next().ok_or("--second-slot needs a slot image")?;
                second = Some(std::fs::read(&p).map_err(|e| format!("{p}: {e}"))?);
            }
            "--trial" => trial = true,
            "--slot-out" => slot_out = Some(args.next().ok_or("--slot-out needs a file")?),
            "--slot" => {
                let mut read = || -> Result<Vec<u8>, String> {
                    let p = args
                        .next()
                        .ok_or("--slot needs <signature> <kernel> <archive> <cmdline> <out>")?;
                    std::fs::read(&p).map_err(|e| format!("{p}: {e}"))
                };
                let (sig, kernel, archive, cmdline) = (read()?, read()?, read()?, read()?);
                let to = args.next().ok_or("--slot needs <out>")?;
                let slot =
                    silica_image::slot_image(&sig, &kernel, &archive, &cmdline).ok_or("those four make no slot")?;
                return std::fs::write(&to, slot).map_err(|e| format!("{to}: {e}"));
            }
            "--read" => {
                let (disk, path, to) = (args.next(), args.next(), args.next());
                let (disk, path, to) = (disk.ok_or(READ)?, path.ok_or(READ)?, to.ok_or(READ)?);
                let image = std::fs::read(&disk).map_err(|e| format!("{disk}: {e}"))?;
                let data = silica_image::read_file(&image, &path).ok_or_else(|| format!("{disk} has no {path}"))?;
                return std::fs::write(&to, data).map_err(|e| format!("{to}: {e}"));
            }
            "--boot-keys" => {
                let (seed, keys) = (args.next(), args.next());
                return boot_keys(
                    &seed.ok_or("--boot-keys needs <seed file> <keys file>")?,
                    &keys.ok_or("--boot-keys needs <keys file>")?,
                );
            }
            "--sign" => sign = Some(seed(&args.next().ok_or("--sign needs a seed file")?)?),
            "--epoch" => {
                epoch = args
                    .next()
                    .and_then(|v| v.parse().ok())
                    .ok_or("--epoch needs a number")?
            }
            "--unsigned" => {
                let spec = args.next().ok_or("--unsigned needs <ESP/PATH>=<file>")?;
                let (dst, src) = spec.split_once('=').ok_or_else(|| format!("bad argument {spec}"))?;
                unsigned.push((dst.to_owned(), std::fs::read(src).map_err(|e| format!("{src}: {e}"))?));
            }
            "--ramdisk-entry" => {
                let spec = args.next().ok_or("--ramdisk-entry needs <name>=<file>")?;
                let (name, src) = spec.split_once('=').ok_or_else(|| format!("bad argument {spec}"))?;
                let data = std::fs::read(src).map_err(|e| format!("{src}: {e}"))?;
                ramdisk.add(name, data).map_err(|e| e.to_string())?;
                packed = true;
            }
            spec => {
                let (dst, src) = spec.split_once('=').ok_or_else(|| format!("bad argument {spec}"))?;
                let data = std::fs::read(src).map_err(|e| format!("{src}: {e}"))?;
                if files.insert(dst.to_owned(), data).is_some() {
                    return Err(format!("{dst} is given twice"));
                }
            }
        }
    }
    if packed {
        let mut archive = ramdisk.build();
        if let Some(at) = damage {
            let len = archive.len();
            *archive
                .get_mut(at)
                .ok_or_else(|| format!("--damage-ramdisk {at}: the archive has {len} bytes"))? ^= 0xFF;
        }
        if files.insert(ARCHIVE.to_owned(), archive).is_some() {
            return Err(format!("{ARCHIVE} is given, and entries to pack into it"));
        }
    }
    if let Some(seed) = sign {
        // A file that is not there is the empty one, to the loader too.
        let of = |name: &str| files.get(name).map_or(&[][..], Vec::as_slice);
        let signature = silica_formats::bootsig::sign::sign(&seed, epoch, of(KERNEL), of(ARCHIVE), of(CMDLINE));
        files.insert(SIGNATURE.to_owned(), signature.to_vec());
    }
    files.extend(unsigned);
    // An installed disk's system is in its slot, not on its ESP.
    let slot = if installed {
        let mut take = |name: &str| files.remove(name).unwrap_or_default();
        let (kernel, archive, cmdline, sig) = (take(KERNEL), take(ARCHIVE), take(CMDLINE), take(SIGNATURE));
        Some(
            silica_image::slot_image(&sig, &kernel, &archive, &cmdline)
                .ok_or("the system makes no slot (no signature, or no kernel)")?,
        )
    } else {
        None
    };
    for (path, data) in files {
        image.add(&path, data).map_err(|e| e.to_string())?;
    }
    let out = out.ok_or("--out is required")?;
    if let (Some(s), Some(to)) = (&slot, &slot_out) {
        std::fs::write(to, s).map_err(|e| format!("{to}: {e}"))?;
    }
    let disk = match &slot {
        Some(s) => {
            let mib = slot_mib.unwrap_or_else(|| (2 * s.len() as u64).div_ceil(1 << 20));
            let d = silica_image::Installed {
                slot: s,
                slot_mib: mib,
                data_mib,
                second: second.as_deref(),
                trial,
            };
            image.build_installed(esp_mib, &d)
        }
        None => image.build(esp_mib),
    }
    .map_err(|e| e.to_string())?;
    std::fs::write(&out, disk).map_err(|e| format!("{out}: {e}"))?;
    // What the image's files take, beside it: the size the system has on a
    // disk, which size.sh measures (the partition is padded to FAT32's least).
    let files = format!("{out}.files");
    std::fs::write(&files, format!("{}\n", image.files_bytes())).map_err(|e| format!("{files}: {e}"))
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: silica-image: {e}");
            ExitCode::FAILURE
        }
    }
}
