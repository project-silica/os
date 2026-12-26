use crate::workshop::{Workshop, setting};
use devtools::{Done, Stop, stop};
use std::env;
use std::fs;
use std::io::{Read, pipe};
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::path::Path;
use std::process::Command;

const PROGRAMS: [&str; 12] = [
    "git",
    "jq",
    "cargo",
    "rustup",
    "sha256sum",
    "size",
    "nm",
    "socat",
    "setpriv",
    "swtpm",
    "openssl",
    "perl",
];
const DISK_PROGRAMS: [(&str, &str); 7] = [
    ("mkfs.fat", "dosfstools"),
    ("fsck.fat", "dosfstools"),
    ("mcopy", "mtools"),
    ("mkfs.exfat", "exfatprogs"),
    ("fsck.exfat", "exfatprogs"),
    ("mke2fs", "e2fsprogs"),
    ("xorriso", "xorriso"),
];
const QEMU: &str = concat!("qemu-system-x86", "_64");
const QEMU_ARM: &str = "qemu-system-aarch64";
const QEMU_RISCV: &str = "qemu-system-riscv64";
const FIRMWARE: [&str; 4] = [
    "/usr/share/OVMF/OVMF_CODE_4M.fd",
    "/usr/share/edk2/x64/OVMF_CODE.4m.fd",
    "/usr/share/OVMF/OVMF_CODE.fd",
    "/usr/share/edk2-ovmf/x64/OVMF_CODE.fd",
];
const FIRMWARE_ARM: [&str; 3] = [
    "/usr/share/AAVMF/AAVMF_CODE.fd",
    "/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw",
    "/usr/share/qemu-efi-aarch64/QEMU_EFI.fd",
];
const FIRMWARE_RISCV: [&str; 2] = [
    "/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd",
    "/usr/share/edk2/riscv64/RISCV_VIRT_CODE.fd",
];

struct Look {
    milestone: u32,
    good: bool,
}

impl Look {
    fn need(&mut self, what: &str, fix: &str) {
        println!("ERROR: init: {what} (fix: {fix})");
        self.good = false;
    }

    fn need_from(&mut self, milestone: u32, what: &str, later: &str, fix: &str) {
        if self.milestone >= milestone {
            self.need(what, fix);
        } else {
            println!("SKIP: init: {later} (needed from M{milestone}; fix: {fix})");
        }
    }

    fn toolchain(&mut self, name: &str, components: &[&str]) {
        let list = ["component", "list", "--installed", "--toolchain", name];
        let Ok(out) = Command::new("rustup").args(list).output() else {
            return self.need("rustup does not run", "install rustup");
        };
        if !out.status.success() {
            let all = components.join(",");
            let fix = format!("rustup toolchain install {name} --profile minimal --component {all}");
            return self.need(&format!("toolchain {name} is not installed"), &fix);
        }
        let installed = String::from_utf8_lossy(&out.stdout);
        for one in components {
            if !installed.lines().any(|l| l.starts_with(one)) {
                let fix = format!("rustup component add {one} --toolchain {name}");
                self.need(&format!("component {one} missing from {name}"), &fix);
            }
        }
    }
}

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        return stop(format!("unknown argument: {arg}"));
    }
    let workshop = Workshop::find()?;
    let mut look = Look {
        milestone: workshop.milestone()?,
        good: true,
    };
    for program in PROGRAMS {
        if !installed(program, &[]) {
            look.need(&format!("{program} is not installed"), &format!("install {program}"));
        }
    }
    for (program, package) in DISK_PROGRAMS {
        if !installed(program, &["/usr/sbin", "/sbin"]) {
            look.need(&format!("{program} is not installed"), &format!("install {package}"));
        }
    }
    compilers(&mut look, &workshop);
    machines(&mut look);
    if !kvm() {
        if set("SILICA_REQUIRE_KVM") {
            let fix = "grant read and write access to /dev/kvm and unset SILICA_NO_KVM";
            look.need("KVM is required", fix);
        } else {
            println!("init: default amd64 guests use TCG. The idle measurement requires KVM.");
        }
    }
    for repo in &workshop.repos {
        if !workshop.root.join(repo).join(".git").exists() {
            look.need(&format!("repository {repo} is not cloned"), "run tools/sync.sh");
        }
    }
    if !look.good {
        return Err(Stop::Failed);
    }
    println!("INIT: OK");
    Ok(())
}

fn set(name: &str) -> bool {
    env::var_os(name).is_some_and(|v| !v.is_empty())
}

fn installed(program: &str, more: &[&str]) -> bool {
    let path = env::var_os("PATH").unwrap_or_default();
    let runs = |file: &Path| fs::metadata(file).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0);
    env::split_paths(&path)
        .chain(more.iter().map(Into::into))
        .any(|dir| runs(&dir.join(program)))
}

fn compilers(look: &mut Look, workshop: &Workshop) {
    let file = workshop.root.join("kernel/rust-toolchain.toml");
    let text = fs::read_to_string(file).unwrap_or_default();
    let channel = text.lines().filter_map(setting).find(|(key, _)| *key == "channel");
    let Some((_, pinned)) = channel else {
        return look.need("no pinned toolchain in kernel/rust-toolchain.toml", "run tools/sync.sh");
    };
    if !installed("rustup", &[]) {
        return;
    }
    look.toolchain(pinned, &["clippy", "rustfmt", "llvm-tools"]);
    look.toolchain(workshop.setting("nightly"), &["rust-src", "miri"]);
    let said = said("rustup", &["run", "silica-native", "rustc", "--version"]);
    let ours = said.trim_end().lines().last().unwrap_or_default();
    if !ours.starts_with(&format!("rustc {pinned} ")) {
        let ours = if ours.is_empty() { "it says nothing" } else { ours };
        let what = format!("Silica's compiler is not {pinned}: {ours}");
        look.need(&what, "tools/toolchain.sh --prebuilt");
    }
}

fn said(program: &str, args: &[&str]) -> String {
    let mut said = Vec::new();
    if let Ok((mut from, to)) = pipe()
        && let Ok(also) = to.try_clone()
    {
        let started = Command::new(program).args(args).stdout(to).stderr(also).spawn();
        if let Ok(mut child) = started {
            let _ = from.read_to_end(&mut said);
            let _ = child.wait();
        }
    }
    String::from_utf8_lossy(&said).into_owned()
}

fn machines(look: &mut Look) {
    if !installed(QEMU, &[]) {
        let fix = "install QEMU (qemu-system-x86 and qemu-system-gui)";
        look.need(&format!("{QEMU} is not installed"), fix);
    } else if !said(QEMU, &["-device", "help"]).contains("name \"virtio-gpu-pci\"") {
        let later = "QEMU virtio-gpu-pci device (qemu-system-gui)";
        look.need_from(6, "QEMU lacks virtio-gpu-pci", later, "install qemu-system-gui");
    }
    let root = env::var("SILICA_FW_ROOT").unwrap_or_default();
    let firmware = |files: &[&str]| files.iter().any(|f| Path::new(&format!("{root}{f}")).is_file());
    if !firmware(&FIRMWARE) {
        look.need("OVMF firmware for amd64 not found", "install edk2-ovmf");
    }
    let others: [(u32, &str, &str, &[&str]); 2] = [
        (2, "aarch64", QEMU_ARM, &FIRMWARE_ARM),
        (8, "riscv64", QEMU_RISCV, &FIRMWARE_RISCV),
    ];
    for (milestone, arch, emulator, files) in others {
        if !installed(emulator, &[]) || !firmware(files) {
            let what = format!("{emulator} or its UEFI firmware is missing");
            let later = format!("{emulator} and edk2-{arch} firmware");
            let fix = format!("install QEMU {arch} and edk2-{arch}");
            look.need_from(milestone, &what, &later, &fix);
        }
    }
}

fn kvm() -> bool {
    let device = Path::new("/dev/kvm");
    !set("SILICA_NO_KVM")
        && fs::metadata(device).is_ok_and(|m| m.file_type().is_char_device())
        && fs::File::options().read(true).write(true).open(device).is_ok()
}
