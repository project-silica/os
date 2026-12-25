#![forbid(unsafe_code)]

pub mod pe;
pub mod ramdisk;

use std::collections::BTreeMap;
use std::fmt;

use silica_formats::gpt;
pub use silica_formats::gpt::{ESP as ESP_TYPE, crc32};

pub const SECTOR: usize = 512;
pub const ESP_START: u64 = 2048;
const ENTRY_SECTORS: u64 = (gpt::TABLE / SECTOR) as u64;
const RESERVED: u64 = 32;
const FATS: u64 = 2;
const EOC: u32 = 0x0FFF_FFFF;

const DISK_GUID: [u8; 16] = guid(0x5111_CA00, 0x0001, 0x4000, [0x80, 0, 0, 0, 0, 0, 0, 1]);
const PART_GUID: [u8; 16] = guid(0x5111_CA00, 0x0002, 0x4000, [0x80, 0, 0, 0, 0, 0, 0, 2]);

const fn guid(a: u32, b: u16, c: u16, d: [u8; 8]) -> [u8; 16] {
    let a = a.to_le_bytes();
    let b = b.to_le_bytes();
    let c = c.to_le_bytes();
    [
        a[0], a[1], a[2], a[3], b[0], b[1], c[0], c[1], d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
    ]
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    BadName(String),
    Conflict(String),
    TooLarge,
    TooSmall,
    SlotTooSmall,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::BadName(n) => write!(f, "not an upper-case name with an extension of at most three: {n}"),
            Error::Conflict(n) => write!(f, "path used twice: {n}"),
            Error::TooLarge => write!(f, "files do not fit in the ESP"),
            Error::TooSmall => write!(f, "ESP too small for FAT32"),
            Error::SlotTooSmall => write!(f, "the system does not fit in a slot"),
        }
    }
}

impl std::error::Error for Error {}

#[derive(Default)]
struct Dir {
    dirs: BTreeMap<String, Dir>,
    files: BTreeMap<String, Vec<u8>>,
}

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

const SHORT_BASE: usize = 8;
const LONG_BASE: usize = 60;
const LONG_NAME: u8 = 0x0F;
const UNITS: [std::ops::Range<usize>; 3] = [1..11, 14..26, 28..32];
const UNITS_EACH: usize = 13;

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
    if base.is_empty() || !ok(base, LONG_BASE) || !ok(ext, 3) || ext.contains('.') {
        return Err(bad());
    }
    let mut out = [b' '; 11];
    if base.len() <= SHORT_BASE {
        out[..base.len()].copy_from_slice(base.as_bytes());
    } else {
        out[..6].copy_from_slice(&base.as_bytes()[..6]);
        out[6..8].copy_from_slice(b"~1");
    }
    out[8..8 + ext.len()].copy_from_slice(ext.as_bytes());
    Ok(out)
}

fn long_name(name: &str) -> Vec<[u8; 32]> {
    let base = name.split_once('.').map_or(name, |(base, _)| base);
    let Some(short) = short_name(name).ok().filter(|_| base.len() > SHORT_BASE) else {
        return Vec::new();
    };
    let sum = short.iter().fold(0u8, |sum, c| sum.rotate_right(1).wrapping_add(*c));
    let units: Vec<u16> = name.encode_utf16().collect();
    let parts = units.chunks(UNITS_EACH);
    let last = parts.len();
    let entry = |(i, part): (usize, &[u16])| {
        let mut e = [0u8; 32];
        e[0] = (i + 1) as u8 | if i + 1 == last { 0x40 } else { 0 };
        e[11] = LONG_NAME;
        e[13] = sum;
        let text = part.iter().copied().chain([0]).chain(std::iter::repeat(0xFFFF));
        for (at, unit) in UNITS.into_iter().flat_map(|r| r.step_by(2)).zip(text) {
            put16(&mut e, at, unit);
        }
        e
    };
    parts.enumerate().map(entry).rev().collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Layout {
    pub esp_sectors: u64,
    pub fat_sectors: u64,
    pub clusters: u64,
    pub disk_sectors: u64,
}

impl Layout {
    pub fn new(esp_mib: u64) -> Result<Layout, Error> {
        let esp_sectors = esp_mib * 1024 * 1024 / SECTOR as u64;
        let mut fat_sectors = 1;
        loop {
            let clusters = esp_sectors
                .checked_sub(RESERVED + FATS * fat_sectors)
                .ok_or(Error::TooSmall)?;
            let need = ((clusters + 2) * 4).div_ceil(SECTOR as u64);
            if need <= fat_sectors {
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

    pub fn cluster_sector(&self, n: u32) -> u64 {
        RESERVED + FATS * self.fat_sectors + u64::from(n) - 2
    }
}

#[derive(Default)]
pub struct Image {
    root: Dir,
}

impl Image {
    pub fn new() -> Image {
        Image::default()
    }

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

    pub fn files_bytes(&self) -> u64 {
        fn walk(d: &Dir) -> u64 {
            d.files.values().map(|f| f.len() as u64).sum::<u64>() + d.dirs.values().map(walk).sum::<u64>()
        }
        walk(&self.root)
    }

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

pub const DATA_TYPE: [u8; 16] = silica_formats::slots::DATA_GUID;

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

pub struct Installed<'a> {
    pub slot: &'a [u8],
    pub slot_mib: u64,
    pub data_mib: u64,
    pub second: Option<&'a [u8]>,
    pub trial: bool,
}

impl Image {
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

struct Fat<'a> {
    vol: &'a mut [u8],
    l: Layout,
    fat: Vec<u32>,
    next: u32,
}

impl Fat<'_> {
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

    fn dir(&mut self, d: &Dir, parent: u32, is_root: bool) -> Result<u32, Error> {
        let mut taken = std::collections::BTreeSet::new();
        let mut count = if is_root { 0 } else { 2 };
        for name in d.dirs.keys().chain(d.files.keys()) {
            if !taken.insert(short_name(name)?) {
                return Err(Error::Conflict(name.clone()));
            }
            count += 1 + long_name(name).len();
        }
        let size = (count * 32).max(1);
        let me = self.store(&vec![0u8; size])?;
        let mut ents: Vec<[u8; 32]> = Vec::new();
        if !is_root {
            ents.push(entry(*b".          ", 0x10, me, 0));
            ents.push(entry(*b"..         ", 0x10, parent, 0));
        }
        for (name, sub) in &d.dirs {
            let c = self.dir(sub, if is_root { 0 } else { me }, false)?;
            ents.extend(long_name(name));
            ents.push(entry(short_name(name)?, 0x10, c, 0));
        }
        for (name, data) in &d.files {
            let c = if data.is_empty() { 0 } else { self.store(data)? };
            let len = u32::try_from(data.len()).map_err(|_| Error::TooLarge)?;
            ents.extend(long_name(name));
            ents.push(entry(short_name(name)?, 0x20, c, len));
        }
        let bytes: Vec<u8> = ents.concat();
        let off = self.l.cluster_sector(me) as usize * SECTOR;
        self.vol[off..off + bytes.len()].copy_from_slice(&bytes);
        Ok(me)
    }
}

fn entry(name: [u8; 11], attr: u8, cluster: u32, size: u32) -> [u8; 32] {
    let mut e = [0u8; 32];
    e[..11].copy_from_slice(&name);
    e[11] = attr;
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
        let e = dir
            .chunks(32)
            .take_while(|e| e[0] != 0)
            .find(|e| e[11] != LONG_NAME && e[..11] == want)?;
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
