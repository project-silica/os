//! An installed disk reads back as the loader reads it: a partition table
//! whose boot state and two slots are where the table says, the system in
//! slot 0 as its header says, and the loader alone on the ESP.

use silica_formats::slots::{self, Layout, Plan, State};
use silica_formats::{bootsig, gpt};
use silica_image::{Image, Installed, SECTOR, read_file, slot_image};

#[test]
fn an_installed_disk_reads_back_as_the_loader_reads_it() {
    let sig = vec![7u8; bootsig::LEN];
    let (kernel, archive, cmdline) = (vec![1u8; 300_001], vec![2u8; 70_000], b"exit=port\n".to_vec());
    let slot = slot_image(&sig, &kernel, &archive, &cmdline).unwrap();
    let mut image = Image::new();
    image.add("EFI/BOOT/BOOTX64.EFI", b"loader".to_vec()).unwrap();
    let d = Installed {
        slot: &slot,
        slot_mib: 2,
        data_mib: 0,
        second: None,
        trial: false,
    };
    let disk = image.build_installed(64, &d).unwrap();
    let blocks = (disk.len() / SECTOR) as u64;
    let h = gpt::header_at(&disk[SECTOR..2 * SECTOR], blocks, 1, gpt::crc32_update)
        .unwrap()
        .unwrap();
    let b = gpt::header_at(&disk[disk.len() - SECTOR..], blocks, blocks - 1, gpt::crc32_update)
        .unwrap()
        .unwrap();
    assert_eq!(b.entries_crc, h.entries_crc);
    let table = &disk[h.entries_at as usize * SECTOR..];
    let parts: Vec<_> = gpt::entries(&h, table, gpt::crc32_update)
        .unwrap()
        .map(|e| (*e.kind, e.first, e.blocks(&h).unwrap()))
        .collect();
    let kinds: Vec<_> = parts.iter().map(|p| p.0).collect();
    assert_eq!(
        kinds,
        [
            gpt::ESP,
            slots::STATE_GUID,
            slots::SLOT_GUID,
            slots::SLOT_GUID,
            silica_image::DATA_TYPE
        ]
    );
    // Where the installer's plan puts them, on a disk of this size.
    let plan = Plan::new(SECTOR as u64, blocks, parts[0].2, 2 << 20).unwrap();
    let range = |p: &([u8; 16], u64, u64)| (p.1, p.1 + p.2 - 1);
    assert_eq!(
        parts.iter().map(range).collect::<Vec<_>>(),
        [plan.esp, plan.state, plan.slots[0], plan.slots[1], plan.data]
    );
    assert_eq!(parts[4].2 * SECTOR as u64, slots::MIN_DATA);
    // The state has slot 0 active, nothing on trial.
    let state = parts[1].1 as usize * SECTOR;
    let copies = slots::COPIES.map(|at| State::decode(&disk[state + at as usize..]));
    assert_eq!(State::pick(copies).0, Some(State::FIRST));
    // Slot 0 holds the system; slot 1 nothing.
    let a = parts[2].1 as usize * SECTOR;
    let l = Layout::parse(&disk[a..]).unwrap();
    let piece = |(at, n): (u64, u64)| &disk[a + at as usize..a + (at + n) as usize];
    assert_eq!(
        (piece(l.signature), piece(l.kernel), piece(l.archive), piece(l.cmdline)),
        (&sig[..], &kernel[..], &archive[..], &cmdline[..])
    );
    assert_eq!(Layout::parse(&disk[parts[3].1 as usize * SECTOR..]), None);
    // The ESP has the loader and nothing of the system.
    assert_eq!(read_file(&disk, "EFI/BOOT/BOOTX64.EFI").unwrap(), b"loader");
    assert_eq!(read_file(&disk, "SILICA/KERNEL.ELF"), None);
    // A second slot on trial.
    let d = Installed {
        second: Some(&slot),
        trial: true,
        ..d
    };
    let disk = image.build_installed(64, &d).unwrap();
    assert!(Layout::parse(&disk[parts[3].1 as usize * SECTOR..]).is_some());
    let copies = slots::COPIES.map(|at| State::decode(&disk[state + at as usize..]));
    let s = State::pick(copies).0.unwrap();
    assert_eq!((s.active, s.trial, s.tries), (0, Some(1), slots::TRIES));
    // A system larger than its slot is refused.
    assert!(image.build_installed(64, &Installed { slot_mib: 0, ..d }).is_err());
}
