const SYMBOLS: u64 = 2;

pub struct Section {
    pub name: String,
    pub size: u64,
    kind: u64,
    at: usize,
    names: usize,
}

pub fn int(elf: &[u8], at: usize, len: usize) -> Option<u64> {
    let bytes = elf.get(at..at.checked_add(len)?)?;
    Some(bytes.iter().rev().fold(0, |n, b| n << 8 | u64::from(*b)))
}

fn place(elf: &[u8], at: usize) -> Option<usize> {
    usize::try_from(int(elf, at, 8)?).ok()
}

fn name(elf: &[u8], names: &Section, at: u64) -> Option<String> {
    let text = elf.get(names.at..)?.get(..usize::try_from(names.size).ok()?)?;
    let text = text.get(usize::try_from(at).ok()?..)?;
    let end = text.iter().position(|b| *b == 0)?;
    Some(String::from_utf8_lossy(&text[..end]).into_owned())
}

pub fn sections(elf: &[u8]) -> Option<Vec<Section>> {
    if !elf.starts_with(b"\x7fELF\x02\x01") {
        return None;
    }
    let (table, entry) = (place(elf, 40)?, int(elf, 58, 2)? as usize);
    let mut all = Vec::new();
    let mut names = Vec::new();
    for i in 0..int(elf, 60, 2)? as usize {
        let at = table.checked_add(i * entry)?;
        names.push(int(elf, at, 4)?);
        all.push(Section {
            name: String::new(),
            kind: int(elf, at.checked_add(4)?, 4)?,
            at: place(elf, at.checked_add(24)?)?,
            size: int(elf, at.checked_add(32)?, 8)?,
            names: int(elf, at.checked_add(40)?, 4)? as usize,
        });
    }
    let table = all.get(int(elf, 62, 2)? as usize)?;
    let names: Option<Vec<String>> = names.into_iter().map(|n| name(elf, table, n)).collect();
    for (section, name) in all.iter_mut().zip(names?) {
        section.name = name;
    }
    Some(all)
}

pub fn symbols(elf: &[u8], sections: &[Section]) -> Option<Vec<String>> {
    let table = sections.iter().find(|s| s.kind == SYMBOLS)?;
    let names = sections.get(table.names)?;
    let symbols = elf.get(table.at..)?.get(..usize::try_from(table.size).ok()?)?;
    let (symbols, _) = symbols.as_chunks::<24>();
    symbols.iter().map(|s| name(elf, names, int(s, 0, 4)?)).collect()
}
