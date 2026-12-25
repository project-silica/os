//! Silica disk image builder (component A03): a GPT disk whose single
//! partition is a FAT32 EFI System Partition holding the files it is given.
//!
//! Deterministic output (fixed GUIDs and volume
//! id), so the same inputs always give the same bytes (A10). Only 8.3
//! upper-case names are accepted; that is all the boot path needs.
#![forbid(unsafe_code)]

pub mod ramdisk;

use std::collections::BTreeMap;
use std::fmt;

use silica_formats::gpt;
pub use silica_formats::gpt::{ESP as ESP_TYPE, crc32};

/// Sector size used throughout.
pub const SECTOR: usize = 512;
/// First LBA of the ESP (1 MiB alignment).
pub const ESP_START: u64 = 2048;
/// Sectors taken by one partition-entry array.
const ENTRY_SECTORS: u64 = (gpt::TABLE / SECTOR) as u64;
/// FAT32 reserved sectors.
const RESERVED: u64 = 32;
/// Number of FAT copies.
const FATS: u64 = 2;
/// End-of-chain marker.
const EOC: u32 = 0x0FFF_FFFF;

/// Fixed disk GUID (reproducible output).
const DISK_GUID: [u8; 16] = guid(0x5111_CA00, 0x0001, 0x4000, [0x80, 0, 0, 0, 0, 0, 0, 1]);
/// Fixed ESP partition GUID (reproducible output).
const PART_GUID: [u8; 16] = guid(0x5111_CA00, 0x0002, 0x4000, [0x80, 0, 0, 0, 0, 0, 0, 2]);

/// Encode a GUID in the mixed-endian on-disk form.
const fn guid(a: u32, b: u16, c: u16, d: [u8; 8]) -> [u8; 16] {
    let a = a.to_le_bytes();
    let b = b.to_le_bytes();
    let c = c.to_le_bytes();
    [
        a[0], a[1], a[2], a[3], b[0], b[1], c[0], c[1], d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
    ]
}

/// Builder errors.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// A path component is not an upper-case 8.3 name.
    BadName(String),
    /// A path is used both as a file and as a directory, or twice.
    Conflict(String),
    /// The files do not fit in the partition.
    TooLarge,
    /// The partition is too small to be FAT32.
    TooSmall,
    /// The system does not fit in a slot.
    SlotTooSmall,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::BadName(n) => write!(f, "not an upper-case 8.3 name: {n}"),
            Error::Conflict(n) => write!(f, "path used twice: {n}"),
            Error::TooLarge => write!(f, "files do not fit in the ESP"),
            Error::TooSmall => write!(f, "ESP too small for FAT32"),
            Error::SlotTooSmall => write!(f, "the system does not fit in a slot"),
        }
    }
}

impl std::error::Error for Error {}

/// One directory of the ESP tree.
#[derive(Default)]
struct Dir {
    dirs: BTreeMap<String, Dir>,
    files: BTreeMap<String, Vec<u8>>,
}

/// Split and check a path such as `EFI/BOOT/BOOTX64.EFI`.
fn components(path: &str) -> Result<Vec<String>, Error> {
    let parts: Vec<String> = path.split('/').filter(|p| !p.is_empty()).map(str::to_owned).collect();
    if parts.is_empty() {
        return Err(Error::BadName(path.to_owned()));
    }
    for p in &parts {
        short_name(p)?;
    }
    Ok(parts)
}

/// The 11-byte directory-entry name of an 8.3 component.
pub fn short_name(name: &str) -> Result<[u8; 11], Error> {
    let bad = || Error::BadName(name.to_owned());
    let (base, ext) = match name.split_once('.') {
        Some((b, e)) => (b, e),
        None => (name, ""),
    };
    let ok = |s: &str, max: usize| {
        s.len() <= max
            && s.bytes()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_' || c == b'-')
    };
    if base.is_empty() || !ok(base, 8) || !ok(ext, 3) || ext.contains('.') {
        return Err(bad());
    }
    let mut out = [b' '; 11];
    out[..base.len()].copy_from_slice(base.as_bytes());
    out[8..8 + ext.len()].copy_from_slice(ext.as_bytes());
    Ok(out)
}

/// The image layout, computed once from the ESP size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Layout {
    /// Sectors in the ESP.
    pub esp_sectors: u64,
    /// Sectors per FAT.
    pub fat_sectors: u64,
    /// Data clusters (one sector each).
    pub clusters: u64,
    /// Total disk sectors.
    pub disk_sectors: u64,
}

impl Layout {
    /// Lay out a disk whose ESP is `esp_mib` MiB.
    pub fn new(esp_mib: u64) -> Result<Layout, Error> {
        let esp_sectors = esp_mib * 1024 * 1024 / SECTOR as u64;
        let mut fat_sectors = 1;
        loop {
            let clusters = esp_sectors
                .checked_sub(RESERVED + FATS * fat_sectors)
                .ok_or(Error::TooSmall)?;
            let need = ((clusters + 2) * 4).div_ceil(SECTOR as u64);
            if need <= fat_sectors {
                // FAT32 requires at least 65525 clusters.
                if clusters < 65_525 {
                    return Err(Error::TooSmall);
                }
                let disk_sectors = ESP_START + esp_sectors + 1 + ENTRY_SECTORS;
                return Ok(Layout {
                    esp_sectors,
                    fat_sectors,
                    clusters,
                    disk_sectors,
                });
            }
            fat_sectors = need;
        }
    }

    /// First sector (relative to the ESP) of data cluster `n` (n >= 2).
    pub fn cluster_sector(&self, n: u32) -> u64 {
        RESERVED + FATS * self.fat_sectors + u64::from(n) - 2
    }
}

/// The files to put on the ESP, by path.
#[derive(Default)]
pub struct Image {
    root: Dir,
}

impl Image {
    /// An empty image.
    pub fn new() -> Image {
        Image::default()
    }

    /// Add a file at an 8.3 path such as `EFI/BOOT/BOOTX64.EFI`.
    pub fn add(&mut self, path: &str, data: Vec<u8>) -> Result<(), Error> {
        let parts = components(path)?;
        let (leaf, dirs) = parts.split_last().ok_or_else(|| Error::BadName(path.to_owned()))?;
        let mut d = &mut self.root;
        for p in dirs {
            if d.files.contains_key(p) {
                return Err(Error::Conflict(path.to_owned()));
            }
            d = d.dirs.entry(p.clone()).or_default();
        }
        if d.dirs.contains_key(leaf) || d.files.contains_key(leaf) {
            return Err(Error::Conflict(path.to_owned()));
        }
        d.files.insert(leaf.clone(), data);
        Ok(())
    }

    /// The bytes of every file on the ESP: what the system occupies on a
    /// disk it is installed to, whatever size the partition is (FAT32 takes
    /// at least 32 MiB for any content).
    pub fn files_bytes(&self) -> u64 {
        fn walk(d: &Dir) -> u64 {
            d.files.values().map(|f| f.len() as u64).sum::<u64>() + d.dirs.values().map(walk).sum::<u64>()
        }
        walk(&self.root)
    }

    /// Build the whole disk image in memory.
    pub fn build(&self, esp_mib: u64) -> Result<Vec<u8>, Error> {
        let l = Layout::new(esp_mib)?;
        let mut disk = vec![0u8; l.disk_sectors as usize * SECTOR];
        write_gpt(&mut disk, &l);
        let esp_off = ESP_START as usize * SECTOR;
        let esp_len = l.esp_sectors as usize * SECTOR;
        write_fat(&mut disk[esp_off..esp_off + esp_len], &l, &self.root)?;
        Ok(disk)
    }
}

/// The GPT type of the data volume's partition (`fsd`'s `DATA`).
pub const DATA_TYPE: [u8; 16] = silica_formats::slots::DATA_GUID;

/// The slot image of one system: its header and pieces where
/// `silica_formats::slots::Layout` puts them.
pub fn slot_image(signature: &[u8], kernel: &[u8], archive: &[u8], cmdline: &[u8]) -> Option<Vec<u8>> {
    use silica_formats::slots::Layout;
    let l = Layout::new(
        signature.len() as u64,
        kernel.len() as u64,
        archive.len() as u64,
        cmdline.len() as u64,
    )?;
    let mut slot = vec![0u8; l.total as usize];
    slot[..silica_formats::slots::HEADER].copy_from_slice(&l.header());
    for ((at, n), bytes) in [l.signature, l.kernel, l.archive, l.cmdline]
        .into_iter()
        .zip([signature, kernel, archive, cmdline])
    {
        slot[at as usize..(at + n) as usize].copy_from_slice(bytes);
    }
    Some(slot)
}

/// What an installed disk holds besides its loader.
pub struct Installed<'a> {
    /// The system in slot 0.
    pub slot: &'a [u8],
    /// Each slot's bytes, in MiB.
    pub slot_mib: u64,
    /// The data partition's bytes, in MiB (at least `slots::MIN_DATA`).
    pub data_mib: u64,
    /// What slot 1 holds (none: nothing), and whether it is on trial.
    pub second: Option<&'a [u8]>,
    pub trial: bool,
}

impl Image {
    /// An installed disk (`silica_formats::slots`), laid out as
    /// `slots::Plan` lays out every one, the installer's too: this image's
    /// files on the ESP (the loader alone), a boot state with slot 0
    /// active (and slot 1 on trial, with `trial`), the systems in their
    /// slots, and a data partition that never held a volume.
    pub fn build_installed(&self, esp_mib: u64, d: &Installed<'_>) -> Result<Vec<u8>, Error> {
        use silica_formats::slots;
        let l = Layout::new(esp_mib)?;
        let slot_bytes = d.slot_mib << 20;
        if d.slot.len() as u64 > slot_bytes || d.second.is_some_and(|s| s.len() as u64 > slot_bytes) {
            return Err(Error::SlotTooSmall);
        }
        let block = SECTOR as u64;
        let disk_sectors = slots::Plan::disk_blocks(block, l.esp_sectors, slot_bytes, d.data_mib << 20);
        let p = slots::Plan::new(block, disk_sectors, l.esp_sectors, slot_bytes).ok_or(Error::SlotTooSmall)?;
        debug_assert_eq!(p.esp.0, ESP_START);
        let id = |n: u8| guid(0x5111_CA00, 0x0002, 0x4000, [0x80, 0, 0, 0, 0, 0, 0, n]);
        let part = |kind, n, (first, last): (u64, u64), name| gpt::Part {
            kind,
            id: id(n),
            first,
            last,
            name,
        };
        let parts = [
            part(gpt::ESP, 2, p.esp, "EFI System"),
            part(slots::STATE_GUID, 3, p.state, "Silica boot state"),
            part(slots::SLOT_GUID, 4, p.slots[0], "Silica system A"),
            part(slots::SLOT_GUID, 5, p.slots[1], "Silica system B"),
            part(DATA_TYPE, 6, p.data, "Silica data"),
        ];
        let mut disk = vec![0u8; disk_sectors as usize * SECTOR];
        write_table(&mut disk, &DISK_GUID, &parts);
        let s = SECTOR;
        let esp_off = ESP_START as usize * s;
        write_fat(&mut disk[esp_off..esp_off + l.esp_sectors as usize * s], &l, &self.root)?;
        for (slot, bytes) in [Some(d.slot), d.second].into_iter().enumerate() {
            if let Some(b) = bytes {
                let at = p.slots[slot].0 as usize * s;
                disk[at..at + b.len()].copy_from_slice(b);
            }
        }
        let state = if d.trial {
            slots::State::FIRST.try_other()
        } else {
            slots::State::FIRST
        };
        let at = p.state.0 as usize * s + slots::COPIES[0] as usize;
        disk[at..at + slots::STATE].copy_from_slice(&state.encode());
        Ok(disk)
    }
}

fn put16(b: &mut [u8], off: usize, v: u16) {
    b[off..off + 2].copy_from_slice(&v.to_le_bytes());
}
fn put32(b: &mut [u8], off: usize, v: u32) {
    b[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

fn write_gpt(disk: &mut [u8], l: &Layout) {
    let esp = gpt::Part {
        kind: ESP_TYPE,
        id: PART_GUID,
        first: ESP_START,
        last: ESP_START + l.esp_sectors - 1,
        name: "EFI System",
    };
    write_table(disk, &DISK_GUID, &[esp]);
}

/// The partition table of `disk`, a whole disk of 512-byte sectors:
/// protective MBR, and both copies of the header and the entries.
pub fn write_table(disk: &mut [u8], id: &[u8; 16], parts: &[gpt::Part]) {
    let sectors = (disk.len() / SECTOR) as u64;
    let mut entries = [0; gpt::TABLE];
    gpt::write_entries(parts, &mut entries);
    let (mbr, rest) = disk.split_at_mut(SECTOR);
    gpt::write_protective_mbr(mbr, sectors);
    gpt::write_header(&mut rest[..SECTOR], sectors, id, &entries, false);
    rest[SECTOR..][..gpt::TABLE].copy_from_slice(&entries);
    let (table, backup) = rest
        .last_chunk_mut::<{ gpt::TABLE + SECTOR }>()
        .expect("a disk with room for its table")
        .split_at_mut(gpt::TABLE);
    table.copy_from_slice(&entries);
    gpt::write_header(backup, sectors, id, &entries, true);
}

/// Cluster allocator and FAT for one volume.
struct Fat<'a> {
    vol: &'a mut [u8],
    l: Layout,
    fat: Vec<u32>,
    next: u32,
}

impl Fat<'_> {
    /// Allocate a chain holding `data` (at least one cluster) and return its first cluster.
    fn store(&mut self, data: &[u8]) -> Result<u32, Error> {
        let n = data.len().div_ceil(SECTOR).max(1);
        let first = self.next;
        if u64::from(first) + n as u64 > self.l.clusters + 2 {
            return Err(Error::TooLarge);
        }
        for i in 0..n as u32 {
            let c = first + i;
            self.fat[c as usize] = if i + 1 == n as u32 { EOC } else { c + 1 };
            let off = self.l.cluster_sector(c) as usize * SECTOR;
            let chunk = &data[(i as usize * SECTOR).min(data.len())..((i as usize + 1) * SECTOR).min(data.len())];
            self.vol[off..off + chunk.len()].copy_from_slice(chunk);
        }
        self.next += n as u32;
        Ok(first)
    }

    /// Store a directory and everything below it; returns its first cluster.
    fn dir(&mut self, d: &Dir, parent: u32, is_root: bool) -> Result<u32, Error> {
        let count = d.dirs.len() + d.files.len() + if is_root { 0 } else { 2 };
        // Reserve this directory's clusters first, so `.` is known.
        let size = (count * 32).max(1);
        let me = self.store(&vec![0u8; size])?;
        let mut ents: Vec<[u8; 32]> = Vec::new();
        if !is_root {
            ents.push(entry(*b".          ", 0x10, me, 0));
            ents.push(entry(*b"..         ", 0x10, parent, 0));
        }
        for (name, sub) in &d.dirs {
            let c = self.dir(sub, if is_root { 0 } else { me }, false)?;
            ents.push(entry(short_name(name)?, 0x10, c, 0));
        }
        for (name, data) in &d.files {
            let c = if data.is_empty() { 0 } else { self.store(data)? };
            let len = u32::try_from(data.len()).map_err(|_| Error::TooLarge)?;
            ents.push(entry(short_name(name)?, 0x20, c, len));
        }
        let bytes: Vec<u8> = ents.concat();
        // Rewrite the reserved clusters (consecutive, allocated by `store`).
        let off = self.l.cluster_sector(me) as usize * SECTOR;
        self.vol[off..off + bytes.len()].copy_from_slice(&bytes);
        Ok(me)
    }
}

/// A short directory entry.
fn entry(name: [u8; 11], attr: u8, cluster: u32, size: u32) -> [u8; 32] {
    let mut e = [0u8; 32];
    e[..11].copy_from_slice(&name);
    e[11] = attr;
    // Fixed timestamp 2026-01-01 00:00 (reproducible output).
    let date: u16 = ((2026 - 1980) << 9) | (1 << 5) | 1;
    put16(&mut e, 16, date);
    put16(&mut e, 18, date);
    put16(&mut e, 24, date);
    put16(&mut e, 20, (cluster >> 16) as u16);
    put16(&mut e, 26, cluster as u16);
    put32(&mut e, 28, size);
    e
}

fn write_fat(vol: &mut [u8], l: &Layout, root: &Dir) -> Result<(), Error> {
    // Boot sector.
    let mut bs = [0u8; SECTOR];
    bs[..3].copy_from_slice(&[0xEB, 0x58, 0x90]);
    bs[3..11].copy_from_slice(b"SILICA  ");
    put16(&mut bs, 11, SECTOR as u16);
    bs[13] = 1;
    put16(&mut bs, 14, RESERVED as u16);
    bs[16] = FATS as u8;
    bs[21] = 0xF8;
    put16(&mut bs, 24, 32);
    put16(&mut bs, 26, 64);
    put32(&mut bs, 28, ESP_START as u32);
    put32(&mut bs, 32, l.esp_sectors as u32);
    put32(&mut bs, 36, l.fat_sectors as u32);
    put32(&mut bs, 44, 2);
    put16(&mut bs, 48, 1);
    put16(&mut bs, 50, 6);
    bs[64] = 0x80;
    bs[66] = 0x29;
    put32(&mut bs, 67, 0x5111_CA00);
    bs[71..82].copy_from_slice(b"SILICA ESP ");
    bs[82..90].copy_from_slice(b"FAT32   ");
    bs[510] = 0x55;
    bs[511] = 0xAA;

    let mut f = Fat {
        vol,
        l: *l,
        fat: vec![0u32; l.clusters as usize + 2],
        next: 2,
    };
    f.fat[0] = 0x0FFF_FFF8;
    f.fat[1] = EOC;
    let root_cluster = f.dir(root, 0, true)?;
    debug_assert_eq!(root_cluster, 2);
    let used = f.next - 2;
    let fat = std::mem::take(&mut f.fat);
    let vol = f.vol;

    let mut info = [0u8; SECTOR];
    put32(&mut info, 0, 0x4161_5252);
    put32(&mut info, 484, 0x6141_7272);
    put32(&mut info, 488, (l.clusters as u32).saturating_sub(used));
    put32(&mut info, 492, used + 2);
    put32(&mut info, 508, 0xAA55_0000);
    for base in [0usize, 6] {
        vol[base * SECTOR..(base + 1) * SECTOR].copy_from_slice(&bs);
        vol[(base + 1) * SECTOR..(base + 2) * SECTOR].copy_from_slice(&info);
    }
    let fat_bytes: Vec<u8> = fat.iter().flat_map(|v| v.to_le_bytes()).collect();
    for i in 0..FATS {
        let off = (RESERVED + i * l.fat_sectors) as usize * SECTOR;
        vol[off..off + fat_bytes.len()].copy_from_slice(&fat_bytes);
    }
    Ok(())
}

/// Read a file back out of a built image (used by tests and `--list`).
pub fn read_file(disk: &[u8], path: &str) -> Option<Vec<u8>> {
    let vol = &disk[ESP_START as usize * SECTOR..];
    let u16at = |o: usize| u16::from_le_bytes([vol[o], vol[o + 1]]);
    let u32at = |b: &[u8], o: usize| u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]]);
    let reserved = u64::from(u16at(14));
    let fats = u64::from(vol[16]);
    let fat_sectors = u64::from(u32at(vol, 36));
    let data = reserved + fats * fat_sectors;
    let chain = |mut c: u32| -> Vec<u8> {
        let mut out = Vec::new();
        while (2..0x0FFF_FFF8).contains(&c) {
            let off = (data + u64::from(c) - 2) as usize * SECTOR;
            out.extend_from_slice(&vol[off..off + SECTOR]);
            c = u32at(vol, reserved as usize * SECTOR + c as usize * 4) & 0x0FFF_FFFF;
        }
        out
    };
    let mut dir = chain(u32at(vol, 44));
    let parts = components(path).ok()?;
    for (i, p) in parts.iter().enumerate() {
        let want = short_name(p).ok()?;
        let e = dir.chunks(32).take_while(|e| e[0] != 0).find(|e| e[..11] == want)?;
        let c = (u32::from(u16::from_le_bytes([e[20], e[21]])) << 16) | u32::from(u16::from_le_bytes([e[26], e[27]]));
        let is_dir = e[11] & 0x10 != 0;
        if i + 1 == parts.len() {
            if is_dir {
                return None;
            }
            let mut f = if c == 0 { Vec::new() } else { chain(c) };
            f.truncate(u32at(e, 28) as usize);
            return Some(f);
        }
        if !is_dir {
            return None;
        }
        dir = chain(c);
    }
    None
}
