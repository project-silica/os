use crate::bench::{Bench, Ran};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::time::{Duration, Instant};

const PINNED: &str = "1.99.0";
const NIGHTLY: &str = "nightly-2026-01-01";
const QEMU: &str = concat!("qemu-system-x86", "_64");
const QEMU_ARM: &str = "qemu-system-aarch64";
const QEMU_RISCV: &str = "qemu-system-riscv64";
const FIRMWARE: &str = "fw/usr/share/OVMF/OVMF_CODE_4M.fd";
const FIRMWARE_ARM: &str = "fw/usr/share/AAVMF/AAVMF_CODE.fd";
const FIRMWARE_RISCV: &str = "fw/usr/share/edk2/riscv64/RISCV_VIRT_CODE.fd";
const PROGRAMS: [&str; 21] = [
    "git",
    "jq",
    "cargo",
    "sha256sum",
    "size",
    "nm",
    "socat",
    "setpriv",
    "swtpm",
    "openssl",
    "perl",
    "mkfs.fat",
    "fsck.fat",
    "mcopy",
    "mkfs.exfat",
    "fsck.exfat",
    "mke2fs",
    "xorriso",
    QEMU,
    QEMU_ARM,
    QEMU_RISCV,
];
const RUSTUP: &str = r#"dir=${0%/bin/rustup}
if [ "$1" = run ]; then exec /bin/cat "$dir/silica"; fi
[ "$*" = "component list --installed --toolchain $5" ] || exit 2
exec /bin/cat "$dir/toolchains/$5"
"#;

struct Machine(Bench);

impl Machine {
    fn new(name: &str) -> Machine {
        let mut b = Bench::new(name);
        for (key, value) in [("PATH", b.path("bin")), ("SILICA_FW_ROOT", b.path("fw"))] {
            b.env.push((key.into(), value));
        }
        let machine = Machine(b);
        for program in PROGRAMS {
            machine.program(program, "exit 0\n");
        }
        let devices = "[ \"$*\" = '-device help' ] && echo 'name \"virtio-gpu-pci\", bus PCI'\n";
        machine.program(QEMU, devices);
        machine.program("rustup", RUSTUP);
        let b = &machine.0;
        b.write(
            &format!("toolchains/{PINNED}"),
            "cargo-amd64\nclippy-amd64\nllvm-tools-amd64\nrustfmt-amd64\n",
        );
        b.write(&format!("toolchains/{NIGHTLY}"), "miri-amd64\nrust-src-amd64\n");
        b.write(
            "silica",
            &format!("info: a note\nrustc {PINNED} (0123456 2026-01-01)\n"),
        );
        let channel = format!("[toolchain]\nchannel = \"{PINNED}\"\n");
        b.write("ws/kernel/rust-toolchain.toml", &channel);
        b.write(FIRMWARE, "");
        b.write(FIRMWARE_ARM, "");
        b.write(FIRMWARE_RISCV, "");
        let manifest = format!("nightly = \"{NIGHTLY}\"\n\n[repos.kernel]\n\n[repos.\".github\"]\n");
        b.write("ws/os/manifest.toml", &manifest);
        for repo in ["kernel", ".github", "os"] {
            fs::create_dir_all(b.at("ws").join(repo).join(".git")).unwrap();
        }
        machine.at_milestone(0);
        machine
    }

    fn program(&self, name: &str, text: &str) {
        self.0.script(&format!("bin/{name}"), text);
    }

    fn at_milestone(&self, milestone: u32) {
        self.0.write("ws/MILESTONE", &format!("{milestone}\n"));
    }

    fn remove(&self, file: &str) {
        fs::remove_file(self.0.at(file)).unwrap();
    }

    fn run(&self) -> Ran {
        self.0.run(&["init"])
    }

    fn right(&self) -> String {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.lines().last()), (0, Some("INIT: OK")), "{}", ran.out);
        assert!(!ran.out.contains("ERROR:"), "{}", ran.out);
        ran.out
    }

    fn skips(&self, line: &str) {
        let out = self.right();
        let skipped: Vec<&str> = out.lines().filter(|l| l.starts_with("SKIP: ")).collect();
        assert_eq!(skipped, [line]);
    }

    fn wrong(&self, error: &str) {
        let ran = self.run();
        assert_eq!(ran.code, 1, "{}", ran.out);
        let errors: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("ERROR: ")).collect();
        assert_eq!(errors, [format!("ERROR: init: {error}")]);
        assert!(
            !ran.out.contains("INIT: OK") && !ran.out.contains("SKIP:"),
            "{}",
            ran.out
        );
    }

    fn files(&self) -> Vec<String> {
        let mut all = Vec::new();
        let mut dirs = vec![self.0.dir.clone()];
        while let Some(dir) = dirs.pop() {
            for entry in fs::read_dir(dir).unwrap().flatten() {
                all.push(entry.path().display().to_string());
                if entry.path().is_dir() {
                    dirs.push(entry.path());
                }
            }
        }
        all.sort();
        all
    }
}

#[test]
fn a_whole_machine_is_right_quickly_and_left_as_it_was() {
    let machine = Machine::new("init-right");
    let before = machine.files();
    let start = Instant::now();
    let first = machine.right();
    assert!(start.elapsed() < Duration::from_secs(10));
    assert!(!first.contains("SKIP:"), "{first}");
    assert_eq!(machine.right(), first);
    assert_eq!(machine.files(), before);
}

#[test]
fn emulation_will_do_unless_kvm_is_required() {
    let mut machine = Machine::new("init-kvm");
    machine.0.env.push(("SILICA_NO_KVM".into(), "1".into()));
    assert!(machine.right().contains("init: default amd64 guests use TCG."));
    machine.0.env.push(("SILICA_REQUIRE_KVM".into(), "1".into()));
    machine.wrong("KVM is required (fix: grant read and write access to /dev/kvm and unset SILICA_NO_KVM)");
}

#[test]
fn what_a_later_milestone_needs_is_only_said_until_then() {
    let machine = Machine::new("init-later");
    for (from, arch, emulator, firmware) in [
        (2, "aarch64", QEMU_ARM, FIRMWARE_ARM),
        (8, "riscv64", QEMU_RISCV, FIRMWARE_RISCV),
    ] {
        let fix = format!("install QEMU {arch} and edk2-{arch}");
        let later = format!("SKIP: init: {emulator} and edk2-{arch} firmware (needed from M{from}; fix: {fix})");
        let now = format!("{emulator} or its UEFI firmware is missing (fix: {fix})");
        machine.remove(firmware);
        machine.at_milestone(from - 1);
        machine.skips(&later);
        machine.at_milestone(from);
        machine.wrong(&now);
        machine.0.write(firmware, "");
        machine.remove(&format!("bin/{emulator}"));
        machine.wrong(&now);
        machine.at_milestone(0);
        machine.skips(&later);
        machine.program(emulator, "");
    }
    machine.program(QEMU, "exit 0\n");
    machine.at_milestone(5);
    machine.skips(
        "SKIP: init: QEMU virtio-gpu-pci device (qemu-system-gui) (needed from M6; fix: install qemu-system-gui)",
    );
    machine.at_milestone(6);
    machine.wrong("QEMU lacks virtio-gpu-pci (fix: install qemu-system-gui)");
}

#[test]
fn each_missing_program_is_named_with_its_package() {
    let machine = Machine::new("init-programs");
    let disk = |program: &str| match program {
        "mkfs.fat" | "fsck.fat" => Some("dosfstools"),
        "mcopy" => Some("mtools"),
        "mkfs.exfat" | "fsck.exfat" => Some("exfatprogs"),
        "mke2fs" => Some("e2fsprogs"),
        "xorriso" => Some("xorriso"),
        _ => None,
    };
    for program in PROGRAMS.iter().chain(&["rustup"]).filter(|p| !p.starts_with("qemu")) {
        let file = machine.0.at("bin").join(program);
        let away = machine.0.at("away");
        fs::rename(&file, &away).unwrap();
        let package = disk(program);
        let elsewhere = ["/usr/sbin", "/sbin"]
            .iter()
            .any(|d| fs::exists(format!("{d}/{program}")).unwrap());
        if package.is_some() && elsewhere {
            machine.right();
        } else {
            let package = package.unwrap_or(program);
            machine.wrong(&format!("{program} is not installed (fix: install {package})"));
        }
        fs::rename(&away, &file).unwrap();
    }
    fs::set_permissions(machine.0.at("bin/socat"), fs::Permissions::from_mode(0o644)).unwrap();
    machine.wrong("socat is not installed (fix: install socat)");
}

#[test]
fn a_machine_without_qemu_or_its_firmware_is_told_so() {
    let machine = Machine::new("init-qemu");
    machine.remove(FIRMWARE);
    machine.wrong("OVMF firmware for amd64 not found (fix: install edk2-ovmf)");
    machine.0.write(FIRMWARE, "");
    machine.remove(&format!("bin/{QEMU}"));
    let fix = "install QEMU (qemu-system-x86 and qemu-system-gui)";
    machine.wrong(&format!("{QEMU} is not installed (fix: {fix})"));
}

#[test]
fn each_compiler_is_there_whole() {
    let machine = Machine::new("init-compilers");
    for (toolchain, all) in [
        (PINNED, &["clippy", "rustfmt", "llvm-tools"][..]),
        (NIGHTLY, &["rust-src", "miri"]),
    ] {
        let file = format!("toolchains/{toolchain}");
        let list = fs::read_to_string(machine.0.at(&file)).unwrap();
        machine.remove(&file);
        let fix = format!(
            "rustup toolchain install {toolchain} --profile minimal --component {}",
            all.join(",")
        );
        machine.wrong(&format!("toolchain {toolchain} is not installed (fix: {fix})"));
        for one in all {
            machine.0.write(&file, &list.replace(&format!("{one}-amd64\n"), ""));
            let fix = format!("rustup component add {one} --toolchain {toolchain}");
            machine.wrong(&format!("component {one} missing from {toolchain} (fix: {fix})"));
        }
        machine.0.write(&file, &list);
    }
    let pin = "ws/kernel/rust-toolchain.toml";
    let pinned = fs::read_to_string(machine.0.at(pin)).unwrap();
    machine.0.write(pin, "");
    machine.wrong("no pinned toolchain in kernel/rust-toolchain.toml (fix: run tools/sync.sh)");
    machine.0.write(pin, &pinned);
    machine.right();
}

#[test]
fn silicas_compiler_is_the_pinned_one() {
    let machine = Machine::new("init-silica");
    let fix = "(fix: tools/toolchain.sh --prebuilt)";
    let other = format!("Silica's compiler is not {PINNED}");
    machine.0.write("silica", "rustc 1.98.0-dev\n");
    machine.wrong(&format!("{other}: rustc 1.98.0-dev {fix}"));
    machine.0.write("silica", "");
    machine.wrong(&format!("{other}: it says nothing {fix}"));
    machine.remove("silica");
    let ran = machine.run();
    let said = ran.out.lines().find(|l| l.starts_with("ERROR: ")).unwrap();
    assert!(said.contains(&other) && said.contains("No such file"), "{said}");
    assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (1, 1), "{}", ran.out);
}

#[test]
fn everything_missing_is_said_at_once() {
    let machine = Machine::new("init-many");
    fs::remove_dir(machine.0.at("ws/os/.git")).unwrap();
    machine.wrong("repository os is not cloned (fix: run tools/sync.sh)");
    machine.remove("bin/socat");
    machine.remove("bin/nm");
    machine.remove(FIRMWARE);
    machine.0.write(&format!("toolchains/{NIGHTLY}"), "rust-src-amd64\n");
    let ran = machine.run();
    let errors: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("ERROR: init: ")).collect();
    assert_eq!((ran.code, errors.len()), (1, 5), "{}", ran.out);
    assert!(
        errors.iter().all(|l| l.contains(" (fix: ") && l.ends_with(')')),
        "{}",
        ran.out
    );
    assert_eq!(machine.0.run(&["init", "--bogus"]).code, 2);
}
