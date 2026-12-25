use silica_formats::elf::{EM_RISCV, Elf, PF_W, PF_X};

const PAGE: u64 = 4096;
const SECTOR: usize = 512;
const RISCV64: u16 = 0x5064;
const EXECUTABLE: u16 = 0x0002;
const LARGE_ADDRESSES: u16 = 0x0020;
const PE32_PLUS: u16 = 0x020B;
const EFI_APPLICATION: u16 = 10;
const MOVABLE: u16 = 0x0040;
const NOTHING_WRITABLE_RUNS: u16 = 0x0100;
const CODE: u32 = 0x6000_0020;
const READ_ONLY: u32 = 0x4000_0040;
const WRITABLE: u32 = 0xC000_0040;
const DISCARDABLE: u32 = 0x4200_0040;
const DIR64: u16 = 10 << 12;
const DIRECTORIES: usize = 16;
const RELOCATIONS: usize = 5;
const OPTIONAL_HEADER: usize = 112 + DIRECTORIES * 8;
const PE_AT: usize = 0x40;

struct Section {
    name: [u8; 8],
    at: u32,
    size: u32,
    data: Vec<u8>,
    flags: u32,
}

fn relocations(sites: &mut [u64]) -> Vec<u8> {
    sites.sort_unstable();
    let mut out = Vec::new();
    for page in sites.chunk_by(|a, b| a / PAGE == b / PAGE) {
        let count = page.len().next_multiple_of(2);
        out.extend(((page[0] & !(PAGE - 1)) as u32).to_le_bytes());
        out.extend((8 + 2 * count as u32).to_le_bytes());
        out.extend(page.iter().flat_map(|at| (DIR64 | (at % PAGE) as u16).to_le_bytes()));
        out.resize(out.len() + 2 * (count - page.len()), 0);
    }
    if out.is_empty() {
        out.extend([0, 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0]);
    }
    out
}

pub fn from_elf(file: &[u8]) -> Result<Vec<u8>, String> {
    let elf = Elf::parse(file, EM_RISCV).map_err(|e| format!("not a riscv64 program: {e:?}"))?;
    if !elf.pie {
        return Err("the program has one fixed address; the firmware chooses its own".into());
    }
    let mut sections = Vec::new();
    for s in elf.segments() {
        let (name, flags) = match (s.flags & PF_W != 0, s.flags & PF_X != 0) {
            (true, true) => return Err("a segment is writable and executable".into()),
            (false, true) => (*b".text\0\0\0", CODE),
            (false, false) => (*b".rdata\0\0", READ_ONLY),
            (true, false) => (*b".data\0\0\0", WRITABLE),
        };
        let end = s.vaddr.checked_add(s.memsz).filter(|&end| end < 1 << 30);
        if s.vaddr < PAGE || !s.vaddr.is_multiple_of(PAGE) || end.is_none() {
            return Err(format!("a segment at {:#x} of {:#x} bytes", s.vaddr, s.memsz));
        }
        sections.push(Section {
            name,
            at: s.vaddr as u32,
            size: s.memsz as u32,
            data: s.data.to_vec(),
            flags,
        });
    }
    sections.sort_by_key(|s| s.at);
    let mut sites = Vec::new();
    for r in elf.relative_relocs() {
        let (at, value) = r.map_err(|e| format!("a relocation that cannot be applied: {e:?}"))?;
        let section = sections
            .iter_mut()
            .find(|s| at >= s.at.into() && at + 8 <= u64::from(s.at) + s.data.len() as u64)
            .ok_or_else(|| format!("a relocation at {at:#x}, outside what is loaded"))?;
        let offset = (at - u64::from(section.at)) as usize;
        section.data[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
        sites.push(at);
    }
    let end = sections
        .last()
        .map_or(PAGE, |s| u64::from(s.at) + u64::from(s.size))
        .next_multiple_of(PAGE);
    let table = relocations(&mut sites);
    sections.push(Section {
        name: *b".reloc\0\0",
        at: end as u32,
        size: table.len() as u32,
        data: table,
        flags: DISCARDABLE,
    });
    let image = (end + u64::from(sections[sections.len() - 1].size)).next_multiple_of(PAGE) as u32;
    let headers = (PE_AT + 24 + OPTIONAL_HEADER + 40 * sections.len()).next_multiple_of(SECTOR);
    if headers as u64 > PAGE {
        return Err(format!("{} segments", sections.len()));
    }

    let of = |code: bool| sections.iter().filter(move |s| (s.flags == CODE) == code);
    let total = |code: bool| {
        of(code)
            .map(|s| s.data.len().next_multiple_of(SECTOR) as u32)
            .sum::<u32>()
    };
    let mut out = Vec::new();
    out.extend(b"MZ");
    out.resize(0x3C, 0);
    out.extend((PE_AT as u32).to_le_bytes());
    out.extend(b"PE\0\0");
    out.extend(RISCV64.to_le_bytes());
    out.extend((sections.len() as u16).to_le_bytes());
    out.extend([0; 12]);
    out.extend((OPTIONAL_HEADER as u16).to_le_bytes());
    out.extend((EXECUTABLE | LARGE_ADDRESSES).to_le_bytes());
    out.extend(PE32_PLUS.to_le_bytes());
    out.extend([0; 2]);
    for v in [
        total(true),
        total(false),
        0,
        elf.entry as u32,
        of(true).map(|s| s.at).min().unwrap_or(0),
    ] {
        out.extend(v.to_le_bytes());
    }
    out.extend(0u64.to_le_bytes());
    out.extend((PAGE as u32).to_le_bytes());
    out.extend((SECTOR as u32).to_le_bytes());
    out.extend([0; 16]);
    for v in [image, headers as u32, 0] {
        out.extend(v.to_le_bytes());
    }
    out.extend(EFI_APPLICATION.to_le_bytes());
    out.extend((MOVABLE | NOTHING_WRITABLE_RUNS).to_le_bytes());
    out.extend([0; 36]);
    out.extend((DIRECTORIES as u32).to_le_bytes());
    for i in 0..DIRECTORIES {
        let reloc = &sections[sections.len() - 1];
        let (at, size) = if i == RELOCATIONS {
            (reloc.at, reloc.size)
        } else {
            (0, 0)
        };
        out.extend(at.to_le_bytes());
        out.extend(size.to_le_bytes());
    }
    let mut file_at = headers;
    for s in &sections {
        let held = s.data.len().next_multiple_of(SECTOR);
        out.extend(s.name);
        for v in [s.size, s.at, held as u32, if held == 0 { 0 } else { file_at as u32 }] {
            out.extend(v.to_le_bytes());
        }
        out.extend([0; 12]);
        out.extend(s.flags.to_le_bytes());
        file_at += held;
    }
    out.resize(headers, 0);
    for s in &sections {
        out.extend(&s.data);
        out.resize(out.len().next_multiple_of(SECTOR), 0);
    }
    Ok(out)
}
