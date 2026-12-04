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

use std::process::ExitCode;

fn run() -> Result<(), String> {
    let mut out = None;
    let mut esp_mib = 64u64;
    let mut image = silica_image::Image::new();
    let mut ramdisk = silica_image::ramdisk::Ramdisk::new();
    let mut packed = false;
    let mut damage: Option<usize> = None;
    let mut sign_dev = false;
    let mut damage_sig = false;
    let mut kernel_bytes: Vec<u8> = Vec::new();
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
            "--sign-dev" => sign_dev = true,
            "--damage-sig" => damage_sig = true,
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
                if dst.eq_ignore_ascii_case("SILICA/KERNEL.ELF") {
                    kernel_bytes = data.clone();
                }
                image.add(dst, data).map_err(|e| e.to_string())?;
            }
        }
    }
    let mut archive_bytes: Vec<u8> = Vec::new();
    if packed {
        let mut archive = ramdisk.build();
        if let Some(at) = damage {
            let len = archive.len();
            *archive
                .get_mut(at)
                .ok_or_else(|| format!("--damage-ramdisk {at}: the archive has {len} bytes"))? ^= 0xFF;
        }
        archive_bytes = archive.clone();
        image.add("SILICA/RAMDISK.IMG", archive).map_err(|e| e.to_string())?;
    }
    if sign_dev {
        let mut sig =
            silica_formats::boot_sig::sign(&silica_formats::boot_sig::DEV_SEED, &kernel_bytes, &archive_bytes);
        if damage_sig {
            sig[80] ^= 0x01;
        }
        image.add("SILICA/BOOT.SIG", sig.to_vec()).map_err(|e| e.to_string())?;
    }
    let out = out.ok_or("--out is required")?;
    let disk = image.build(esp_mib).map_err(|e| e.to_string())?;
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
