use silica_image::pe::from_elf;

const CODE_AT: usize = 0x1000;
const DATA_AT: usize = 0x3000;

fn put(file: &mut Vec<u8>, at: usize, bytes: &[u8]) {
    if file.len() < at + bytes.len() {
        file.resize(at + bytes.len(), 0);
    }
    file[at..at + bytes.len()].copy_from_slice(bytes);
}

fn words(values: &[u64]) -> Vec<u8> {
    values.iter().flat_map(|v| v.to_le_bytes()).collect()
}

fn segment(kind: u32, flags: u32, offset: u64, vaddr: u64, filesz: u64, memsz: u64) -> Vec<u8> {
    let mut out = [kind.to_le_bytes(), flags.to_le_bytes()].concat();
    out.extend(words(&[offset, vaddr, vaddr, filesz, memsz, 0x1000]));
    out
}

fn program(kind: u16, data_flags: u32, relocated: u64) -> Vec<u8> {
    let mut elf = vec![0x7F, b'E', b'L', b'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    elf.extend(kind.to_le_bytes());
    elf.extend(243u16.to_le_bytes());
    elf.extend(1u32.to_le_bytes());
    elf.extend(words(&[CODE_AT as u64 + 4, 64, 0]));
    elf.extend(5u32.to_le_bytes());
    for v in [64u16, 56, 4, 64, 0, 0] {
        elf.extend(v.to_le_bytes());
    }
    elf.extend(segment(1, 5, CODE_AT as u64, CODE_AT as u64, 0x10, 0x10));
    elf.extend(segment(1, 4, 0x2000, 0x2000, 0x100, 0x100));
    elf.extend(segment(1, data_flags, DATA_AT as u64, DATA_AT as u64, 0x18, 0x2010));
    elf.extend(segment(2, 4, 0x2000, 0x2000, 0x40, 0x40));
    put(&mut elf, CODE_AT, &[0x13; 16]);
    put(&mut elf, 0x2000, &words(&[7, 0x2080, 8, 48, 9, 24, 0, 0]));
    put(
        &mut elf,
        0x2080,
        &words(&[DATA_AT as u64, 3, 0x1008, relocated, 3, 0x2040]),
    );
    put(&mut elf, DATA_AT, &words(&[0, 0, 0xABCD]));
    elf
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}

fn loaded(pe: &[u8], at: u64) -> Vec<u8> {
    let nt = u32_at(pe, 0x3C) as usize;
    let count = usize::from(u16::from_le_bytes([pe[nt + 6], pe[nt + 7]]));
    let headers = nt + 24 + usize::from(u16::from_le_bytes([pe[nt + 20], pe[nt + 21]]));
    let mut image = vec![0; u32_at(pe, nt + 24 + 56) as usize];
    for s in pe[headers..].chunks(40).take(count) {
        let (size, to, held, from) = (u32_at(s, 8), u32_at(s, 12), u32_at(s, 16), u32_at(s, 20));
        let n = size.min(held) as usize;
        image[to as usize..to as usize + n].copy_from_slice(&pe[from as usize..from as usize + n]);
    }
    let (mut block, size) = (u32_at(pe, nt + 24 + 152) as usize, u32_at(pe, nt + 24 + 156) as usize);
    let end = block + size;
    while block < end {
        let (page, len) = (u32_at(&image, block) as usize, u32_at(&image, block + 4) as usize);
        let sites: Vec<u16> = image[block + 8..block + len]
            .chunks(2)
            .map(|e| u16::from_le_bytes([e[0], e[1]]))
            .collect();
        for site in sites.into_iter().filter(|e| *e != 0) {
            assert_eq!(site >> 12, 10);
            let to = page + usize::from(site & 0xFFF);
            let value = u64::from_le_bytes(image[to..to + 8].try_into().unwrap());
            image[to..to + 8].copy_from_slice(&(value + at).to_le_bytes());
        }
        block += len;
    }
    image
}

#[test]
fn the_firmware_loads_what_the_linker_made() {
    let pe = from_elf(&program(3, 6, DATA_AT as u64 + 8)).unwrap();
    assert_eq!(&pe[..2], b"MZ");
    let nt = u32_at(&pe, 0x3C) as usize;
    assert_eq!(&pe[nt..nt + 6], b"PE\0\0\x64\x50");
    assert_eq!(u32_at(&pe, nt + 24 + 16), CODE_AT as u32 + 4);
    let image = loaded(&pe, 0x8000_0000);
    assert_eq!(image[CODE_AT..CODE_AT + 16], [0x13; 16]);
    assert_eq!(image[DATA_AT..DATA_AT + 24], words(&[0x8000_1008, 0x8000_2040, 0xABCD]));
    assert!(image[DATA_AT + 24..DATA_AT + 0x2010].iter().all(|b| *b == 0));
    assert_eq!(from_elf(&program(3, 6, DATA_AT as u64 + 8)).unwrap(), pe);
}

#[test]
fn a_program_the_firmware_could_not_run_is_refused() {
    assert!(
        from_elf(&program(2, 6, DATA_AT as u64 + 8))
            .unwrap_err()
            .contains("fixed address")
    );
    assert!(from_elf(&program(3, 7, DATA_AT as u64 + 8)).is_err());
    assert!(from_elf(&program(3, 6, DATA_AT as u64 + 0x100)).is_err());
    assert!(from_elf(b"MZ").is_err());
}
