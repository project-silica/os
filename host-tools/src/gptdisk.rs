//! A disk image whose GPT has as many partitions as asked, for tests of
//! what reads partition tables (the block server lists every partition of
//! every disk; a full table is 128 entries).
//!
//!   `gptdisk <out> <partitions>`
//!   `gptdisk <out> data <MiB>`
//!   `gptdisk <out> parts <name>=<file>...`
//!
//! Each partition is 64 blocks of 512 bytes, of the Linux data type, named
//! `part<n>` (n from 1). With `data`, the disk has one partition of that
//! many MiB of the Silica data type, all zeros: what the filesystem service
//! makes its volume on. With `parts`, one partition for each file, named
//! `<name>`, holding the file's bytes (a volume another system's tools
//! made, for the volumes service). Both headers and both entry arrays are written,
//! with their CRC32s, as the UEFI specification lays them out; the disk is
//! exactly as large as they need. Exit 0, or 1 with one `ERROR:` line.

use std::process::ExitCode;

const SECTOR: usize = 512;
const ENTRIES: usize = 128;
const ENTRY_BYTES: usize = 128;
const ENTRY_SECTORS: usize = ENTRIES * ENTRY_BYTES / SECTOR;
const PART_SECTORS: u64 = 64;
/// The Linux filesystem data type, 0FC63DAF-8483-4772-8E79-3D69D8477DE4, in
/// the GPT's mixed-endian byte order.
const LINUX_DATA: [u8; 16] = [
    0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4,
];
/// The Silica data type, 53494C49-4341-4653-8000-646174615F31.
const SILICA_DATA: [u8; 16] = [
    0x49, 0x4C, 0x49, 0x53, 0x41, 0x43, 0x53, 0x46, 0x80, 0x00, 0x64, 0x61, 0x74, 0x61, 0x5F, 0x31,
];

fn crc32(data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

fn put(b: &mut [u8], at: usize, v: &[u8]) {
    b[at..at + v.len()].copy_from_slice(v);
}

/// The disk image: protective MBR, primary header and array, the
/// partitions, backup array and header.
fn disk(partitions: usize) -> Vec<u8> {
    disk_of(partitions, &LINUX_DATA, PART_SECTORS)
}

/// A disk of `partitions` partitions of type `kind`, `sectors` each.
fn disk_of(partitions: usize, kind: &[u8; 16], sectors: u64) -> Vec<u8> {
    let parts: Vec<(String, u64)> = (0..partitions).map(|n| (format!("part{}", n + 1), sectors)).collect();
    disk_with(&parts, kind).0
}

/// A disk of the partitions `parts` (name and sectors each) of type
/// `kind`, and the byte each partition starts at.
fn disk_with(parts: &[(String, u64)], kind: &[u8; 16]) -> (Vec<u8>, Vec<usize>) {
    let partitions = parts.len();
    let first_usable = 2 + ENTRY_SECTORS as u64;
    let last_usable = first_usable + parts.iter().map(|p| p.1).sum::<u64>() - 1;
    let last = last_usable + ENTRY_SECTORS as u64 + 1;
    let mut d = vec![0u8; (last as usize + 1) * SECTOR];
    // Protective MBR: one partition of type 0xEE over the disk.
    put(&mut d, 446 + 1, &[0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF]);
    put(&mut d, 446 + 8, &1u32.to_le_bytes());
    put(&mut d, 446 + 12, &u32::try_from(last).unwrap_or(u32::MAX).to_le_bytes());
    put(&mut d, 510, &[0x55, 0xAA]);
    let mut entries = vec![0u8; ENTRIES * ENTRY_BYTES];
    let (mut start, mut starts) = (first_usable, Vec::new());
    for n in 0..partitions {
        let (name, sectors) = (&parts[n].0, parts[n].1);
        let e = &mut entries[n * ENTRY_BYTES..(n + 1) * ENTRY_BYTES];
        put(e, 0, kind);
        // A unique partition GUID: its number in the last bytes.
        let mut guid = [0x5Au8; 16];
        guid[12..].copy_from_slice(&(n as u32 + 1).to_le_bytes());
        put(e, 16, &guid);
        put(e, 32, &start.to_le_bytes());
        put(e, 40, &(start + sectors - 1).to_le_bytes());
        for (i, c) in name.encode_utf16().take(36).enumerate() {
            put(e, 56 + 2 * i, &c.to_le_bytes());
        }
        starts.push(start as usize * SECTOR);
        start += sectors;
    }
    let entries_crc = crc32(&entries);
    let header = |my: u64, alt: u64, table: u64| {
        let mut h = [0u8; SECTOR];
        put(&mut h, 0, b"EFI PART");
        put(&mut h, 8, &0x0001_0000u32.to_le_bytes());
        put(&mut h, 12, &92u32.to_le_bytes());
        put(&mut h, 24, &my.to_le_bytes());
        put(&mut h, 32, &alt.to_le_bytes());
        put(&mut h, 40, &first_usable.to_le_bytes());
        put(&mut h, 48, &last_usable.to_le_bytes());
        put(&mut h, 56, &[0xA5; 16]);
        put(&mut h, 72, &table.to_le_bytes());
        put(&mut h, 80, &(ENTRIES as u32).to_le_bytes());
        put(&mut h, 84, &(ENTRY_BYTES as u32).to_le_bytes());
        put(&mut h, 88, &entries_crc.to_le_bytes());
        let crc = crc32(&h[..92]);
        put(&mut h, 16, &crc.to_le_bytes());
        h
    };
    let backup_table = last - ENTRY_SECTORS as u64;
    put(&mut d, SECTOR, &header(1, last, 2));
    put(&mut d, 2 * SECTOR, &entries);
    put(&mut d, backup_table as usize * SECTOR, &entries);
    put(&mut d, last as usize * SECTOR, &header(last, 1, backup_table));
    (d, starts)
}

/// A disk with one partition for each `<name>=<file>`, holding the file.
fn disk_holding(specs: &[String]) -> Result<Vec<u8>, String> {
    let mut held = Vec::new();
    for spec in specs {
        let (name, file) = spec.split_once('=').ok_or("parts: <name>=<file>")?;
        let bytes = std::fs::read(file).map_err(|e| format!("{file}: {e}"))?;
        if bytes.is_empty() {
            return Err(format!("{file}: empty"));
        }
        held.push((name.to_string(), bytes));
    }
    if held.is_empty() || held.len() > ENTRIES {
        return Err("parts: 1 to 128 of them".into());
    }
    let parts: Vec<(String, u64)> = held
        .iter()
        .map(|(n, b)| (n.clone(), b.len().div_ceil(SECTOR) as u64))
        .collect();
    let (mut d, starts) = disk_with(&parts, &LINUX_DATA);
    for ((_, bytes), at) in held.iter().zip(starts) {
        put(&mut d, at, bytes);
    }
    Ok(d)
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let [out, kind, specs @ ..] = args.as_slice()
        && kind == "parts"
    {
        return std::fs::write(out, disk_holding(specs)?).map_err(|e| format!("{out}: {e}"));
    }
    if let [out, kind, mib] = args.as_slice() {
        if kind != "data" {
            return Err("usage: gptdisk <out> <partitions> | gptdisk <out> data <MiB>".into());
        }
        let mib: u64 = mib
            .parse()
            .ok()
            .filter(|m| (1..=4096).contains(m))
            .ok_or("MiB: 1 to 4096")?;
        return std::fs::write(out, disk_of(1, &SILICA_DATA, mib * 2048)).map_err(|e| format!("{out}: {e}"));
    }
    let [out, n] = args.as_slice() else {
        return Err("usage: gptdisk <out> <partitions> | gptdisk <out> data <MiB>".into());
    };
    let n: usize = n
        .parse()
        .ok()
        .filter(|n| (1..=ENTRIES).contains(n))
        .ok_or("partitions: 1 to 128")?;
    std::fs::write(out, disk(n)).map_err(|e| format!("{out}: {e}"))
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: gptdisk: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn headers_and_arrays_check_out() {
        let d = disk(128);
        let h = &d[SECTOR..2 * SECTOR];
        assert_eq!(&h[..8], b"EFI PART");
        let mut z = h[..92].to_vec();
        z[16..20].fill(0);
        assert_eq!(crc32(&z).to_le_bytes(), h[16..20]);
        let entries = &d[2 * SECTOR..(2 + ENTRY_SECTORS) * SECTOR];
        assert_eq!(crc32(entries).to_le_bytes(), h[88..92]);
        let last = d.len() / SECTOR - 1;
        assert_eq!(&d[last * SECTOR..last * SECTOR + 8], b"EFI PART");
        let backup = &d[(last - ENTRY_SECTORS) * SECTOR..last * SECTOR];
        assert_eq!(backup, entries);
    }

    /// Partitions of different sizes follow one another, each named, and
    /// the table still checks out.
    #[test]
    fn partitions_of_their_own_sizes() {
        let parts = [
            ("fat".to_string(), 100),
            ("a name longer than the thirty-six units an entry holds".to_string(), 7),
        ];
        let (d, starts) = disk_with(&parts, &LINUX_DATA);
        let first = 2 + ENTRY_SECTORS;
        assert_eq!(starts, [first * SECTOR, (first + 100) * SECTOR]);
        let e = &d[2 * SECTOR + ENTRY_BYTES..2 * SECTOR + 2 * ENTRY_BYTES];
        assert_eq!(e[32..40], (first as u64 + 100).to_le_bytes());
        assert_eq!(e[40..48], (first as u64 + 106).to_le_bytes());
        assert_eq!(e[56..58], [b'a', 0]);
        assert_eq!(e[56 + 70..56 + 72], [b'n', 0]);
        let h = &d[SECTOR..2 * SECTOR];
        assert_eq!(h[48..56], (first as u64 + 106).to_le_bytes());
        assert_eq!(crc32(&d[2 * SECTOR..first * SECTOR]).to_le_bytes(), h[88..92]);
        assert_eq!(d.len(), (first + 107 + ENTRY_SECTORS + 1) * SECTOR);
    }
}
