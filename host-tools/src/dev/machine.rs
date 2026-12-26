use devtools::{Stop, stop};
use std::env;
use std::fs::OpenOptions;
use std::path::{Path, PathBuf};

pub const MONITOR: &str = "monitor.sock";
pub const RESETS: &str = "qemu-reset.log";
const TRACES: [&str; 4] = [
    "qemu_system_shutdown_request",
    "runstate_set",
    "watchdog_perform_action",
    "tco_timer_expired",
];

#[derive(Clone, Default)]
pub struct Asked {
    pub arch: String,
    pub image: PathBuf,
    pub serial: Option<PathBuf>,
    pub stamp: Option<PathBuf>,
    pub ready: Option<PathBuf>,
    pub shot: Option<PathBuf>,
    pub shot_after: u64,
    pub port: Option<PathBuf>,
    pub vars: Option<PathBuf>,
    pub tpm: Option<PathBuf>,
    pub disk: Option<PathBuf>,
    pub hotplug: Option<PathBuf>,
    pub nvme: Option<PathBuf>,
    pub nvme_kept: bool,
    pub nvme_props: Option<String>,
    pub nvme_ns: Vec<String>,
    pub drives: Vec<(String, PathBuf)>,
    pub timeout: u64,
    pub quiet: u64,
    pub smp: u64,
    pub mem: u64,
    pub maxcpus: Option<String>,
    pub cpu: Option<String>,
    pub iommu: Option<String>,
    pub nic: String,
    pub net: Option<String>,
    pub capture: Option<String>,
    pub disk_props: Option<String>,
    pub pin: Option<String>,
    pub emulator: Option<String>,
    pub display: String,
    pub vga: Option<String>,
    pub until: Option<String>,
    pub on: Vec<Rule>,
    pub typed: Vec<Rule>,
    pub port_typed: Vec<Rule>,
    pub traced: Vec<String>,
    pub devices: Vec<String>,
    pub qmp: bool,
    pub el2: bool,
    pub plic: bool,
    pub gpu_3d: bool,
    pub shared: bool,
    pub no_exit_device: bool,
    pub reboot: bool,
    pub no_rng: bool,
}

#[derive(Clone)]
pub struct Rule {
    pub seen: String,
    pub then: String,
}

pub struct Machine {
    pub program: &'static str,
    pub args: Vec<String>,
}

struct Board {
    machine: String,
    cpu: String,
    accel: Option<&'static str>,
    boot: String,
    extra: Vec<String>,
}

pub fn has_kvm() -> bool {
    let refused = env::var_os("SILICA_NO_KVM").is_some_and(|v| !v.is_empty());
    !refused && OpenOptions::new().read(true).write(true).open("/dev/kvm").is_ok()
}

pub fn firmware(arch: &str, code: bool) -> Option<PathBuf> {
    let places: &[&str] = match (arch, code) {
        ("amd64", true) => &[
            "/usr/share/OVMF/OVMF_CODE_4M.fd",
            "/usr/share/edk2/x64/OVMF_CODE.4m.fd",
            "/usr/share/OVMF/OVMF_CODE.fd",
            "/usr/share/edk2-ovmf/x64/OVMF_CODE.fd",
        ],
        ("amd64", false) => &[
            "/usr/share/OVMF/OVMF_VARS_4M.fd",
            "/usr/share/edk2/x64/OVMF_VARS.4m.fd",
            "/usr/share/OVMF/OVMF_VARS.fd",
            "/usr/share/edk2-ovmf/x64/OVMF_VARS.fd",
        ],
        ("aarch64", true) => &[
            "/usr/share/AAVMF/AAVMF_CODE.fd",
            "/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw",
            "/usr/share/qemu-efi-aarch64/QEMU_EFI.fd",
        ],
        ("aarch64", false) => &[
            "/usr/share/AAVMF/AAVMF_VARS.fd",
            "/usr/share/edk2/aarch64/vars-template-pflash.raw",
        ],
        ("riscv64", true) => &[
            "/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd",
            "/usr/share/edk2/riscv64/RISCV_VIRT_CODE.fd",
        ],
        ("riscv64", false) => &[
            "/usr/share/qemu-efi-riscv64/RISCV_VIRT_VARS.fd",
            "/usr/share/edk2/riscv64/RISCV_VIRT_VARS.fd",
        ],
        _ => &[],
    };
    let root = env::var("SILICA_FW_ROOT").unwrap_or_default();
    let mut found = places.iter().map(|place| PathBuf::from(format!("{root}{place}")));
    found.find(|f| f.is_file())
}

fn also(name: &str, value: &Option<String>) -> String {
    value.as_ref().map(|v| format!("{name}{v}")).unwrap_or_default()
}

fn iommu(arch: &str, asked: Option<&str>) -> Result<Option<String>, Stop> {
    let kind = match (arch, asked) {
        ("amd64", Some("default")) => return Ok(Some("vtd".into())),
        ("aarch64" | "riscv64", Some("default")) | (_, None) => return Ok(None),
        (_, Some(kind)) => kind,
    };
    let is = |name: &str| kind == name || kind.strip_prefix(name).is_some_and(|rest| rest.starts_with(','));
    let known = match arch {
        "amd64" => kind == "vtd" || is("amd"),
        "aarch64" => kind == "smmuv3",
        "riscv64" => is("riscv"),
        _ => true,
    };
    if !known {
        return stop(format!(
            "--iommu: vtd or amd on amd64, smmuv3 on aarch64, riscv on riscv64, not {kind} on {arch}"
        ));
    }
    Ok(Some(kind.into()))
}

fn nic(asked: &str) -> Result<String, Stop> {
    let (name, props) = asked.split_once(',').unwrap_or((asked, ""));
    let device = match name {
        "virtio" => "virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on",
        "e1000e" => "e1000e,netdev=net0",
        _ => return stop(format!("--nic: virtio or e1000e, not {name}")),
    };
    let comma = if props.is_empty() { "" } else { "," };
    Ok(format!("{device}{comma}{props}"))
}

fn user_net(net: &str) -> Option<Result<String, Stop>> {
    let forwards = match net {
        "user" => "",
        _ => net.strip_prefix("user:")?,
    };
    let digits = |t: &str| !t.is_empty() && t.bytes().all(|b| b.is_ascii_digit());
    let mut netdev = String::from("user,id=net0");
    for forward in forwards.split(',').filter(|f| !f.is_empty()) {
        match forward.split_once('-') {
            Some((host, guest)) if digits(host) && digits(guest) => {
                netdev += &format!(",hostfwd=tcp:127.0.0.1:{host}-:{guest}");
            }
            _ => {
                return Some(stop(format!(
                    "--net user: a forward is <host port>-<guest port>, not {forward}"
                )));
            }
        }
    }
    Some(Ok(netdev))
}

fn push(args: &mut Vec<String>, flag: &str, value: impl Into<String>) {
    args.extend([flag.into(), value.into()]);
}

fn drive(args: &mut Vec<String>, file: &Path, id: &str, more: &str) {
    push(
        args,
        "-drive",
        format!("format=raw,file={},if=none,id={id}{more}", file.display()),
    );
}

fn amd64(a: &Asked, iommu: &Option<String>, run: &Path) -> Result<Board, Stop> {
    let kvm = a.cpu.is_none() && has_kvm();
    if a.cpu.is_none() && !kvm && env::var_os("SILICA_REQUIRE_KVM").is_some_and(|v| !v.is_empty()) {
        return stop("KVM required: check /dev/kvm read and write access and unset SILICA_NO_KVM");
    }
    let guarded = if iommu.is_some() { ",iommu_platform=on" } else { "" };
    let mut extra = Vec::new();
    if !a.no_exit_device {
        push(&mut extra, "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04");
    }
    if kvm {
        push(&mut extra, "-object", "iothread,id=io0");
    }
    match iommu.as_deref() {
        Some("vtd") => push(&mut extra, "-device", "intel-iommu,aw-bits=48,intremap=on,eim=on"),
        Some(amd) => {
            let props = &amd["amd".len()..];
            push(
                &mut extra,
                "-device",
                format!("amd-iommu,intremap=on,xtsup=on,dma-remap=on{props}"),
            );
        }
        None => (),
    }
    if let Some(port) = &a.port {
        let backend = if a.port_typed.is_empty() {
            format!("file,id=cport,path={}", port.display().to_string().replace(',', ",,"))
        } else {
            format!("pipe,id=cport,path={}/cport", run.display())
        };
        push(&mut extra, "-chardev", backend);
        push(
            &mut extra,
            "-device",
            format!("virtio-serial-pci,disable-legacy=on{guarded}"),
        );
        push(&mut extra, "-device", "virtconsole,chardev=cport,nr=0");
    }
    if let Some(disk) = &a.disk {
        drive(&mut extra, disk, "disk2", "");
        push(
            &mut extra,
            "-device",
            format!("virtio-blk-pci,drive=disk2,disable-legacy=on{guarded}"),
        );
    }
    if let Some(disk) = &a.hotplug {
        push(
            &mut extra,
            "-global",
            "ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off",
        );
        push(
            &mut extra,
            "-device",
            "pcie-root-port,id=hp0,chassis=1,slot=1,mem-reserve=8M,pref64-reserve=64M",
        );
        drive(&mut extra, disk, "hot", "");
    }
    if let Some(net) = &a.net {
        let nic = nic(&a.nic)?;
        if let Some(netdev) = user_net(net) {
            push(&mut extra, "-netdev", netdev?);
            push(&mut extra, "-device", nic);
            if let Some(file) = &a.capture {
                push(
                    &mut extra,
                    "-object",
                    format!("filter-dump,id=capture,netdev=net0,file={file},maxlen=96"),
                );
            }
        } else if let Some(tap) = net.strip_prefix("tap:") {
            push(
                &mut extra,
                "-netdev",
                format!("tap,id=net0,ifname={tap},script=no,downscript=no,vhost=on"),
            );
            push(&mut extra, "-device", nic);
        } else {
            return stop(format!(
                "--net: user[:<host port>-<guest port>,...] or tap:<interface>, not {net}"
            ));
        }
    }
    let machine = match (kvm, a.gpu_3d, iommu.is_some()) {
        (false, ..) => "q35",
        (true, false, false) => "q35,accel=kvm",
        (true, false, true) => "q35,accel=kvm,kernel-irqchip=split",
        (true, true, false) => "q35",
        (true, true, true) => "q35,kernel-irqchip=split",
    };
    let thread = if kvm { ",iothread=io0" } else { "" };
    Ok(Board {
        machine: machine.into(),
        cpu: a.cpu.clone().unwrap_or(if kvm { "host" } else { "max" }.into()),
        accel: (kvm && a.gpu_3d).then_some("kvm,honor-guest-pat=on"),
        boot: format!(
            "virtio-blk-pci,drive=boot{thread},disable-legacy=on{guarded}{}",
            also(",", &a.disk_props)
        ),
        extra,
    })
}

const SEMIHOSTING: &str = "enable=on,target=native,userspace=on,chardev=con";

fn guarded(iommu: &Option<String>) -> &'static str {
    if iommu.is_some() {
        ",disable-legacy=on,iommu_platform=on"
    } else {
        ""
    }
}

fn aarch64(a: &Asked, iommu: &Option<String>) -> Result<Board, Stop> {
    let guarded = guarded(iommu);
    let mut extra = Vec::new();
    push(&mut extra, "-semihosting-config", SEMIHOSTING);
    if let Some(disk) = &a.disk {
        drive(&mut extra, disk, "disk2", "");
        push(&mut extra, "-device", format!("virtio-blk-pci,drive=disk2{guarded}"));
    }
    if let Some(net) = &a.net {
        let Some(netdev) = user_net(net) else {
            return stop(format!(
                "--net: an aarch64 machine has the user network only, not {net}"
            ));
        };
        push(&mut extra, "-netdev", netdev?);
        let nic = nic(&a.nic)?;
        let nic = if iommu.is_some() {
            nic
        } else {
            nic.replacen(",iommu_platform=on", "", 1)
        };
        push(&mut extra, "-device", nic);
    }
    let el2 = if a.el2 { ",virtualization=on" } else { "" };
    Ok(Board {
        machine: format!("virt,gic-version=3{el2}{}", also(",iommu=", iommu)),
        cpu: a.cpu.clone().unwrap_or("max".into()),
        accel: None,
        boot: format!("virtio-blk-pci,drive=boot{guarded}"),
        extra,
    })
}

fn riscv64(a: &Asked, iommu: &Option<String>) -> Result<Board, Stop> {
    let mut extra = Vec::new();
    push(&mut extra, "-semihosting-config", SEMIHOSTING);
    if let Some(kind) = iommu {
        let props = kind["riscv".len()..].split(',').filter(|p| !p.is_empty());
        for prop in ["off=off"].into_iter().chain(props) {
            push(&mut extra, "-global", format!("riscv-iommu-device.{prop}"));
        }
    }
    if !a.no_rng {
        push(&mut extra, "-device", "virtio-rng-pci");
    }
    if a.net.is_some() || a.disk.is_some() {
        return stop("a riscv64 machine has its boot disk only");
    }
    let aia = if a.plic { "none" } else { "aplic-imsic" };
    let sys = if iommu.is_some() { ",iommu-sys=on" } else { "" };
    Ok(Board {
        machine: format!("virt,acpi=on,aia={aia}{sys}"),
        cpu: a.cpu.clone().unwrap_or("max".into()),
        accel: None,
        boot: format!("virtio-blk-pci,drive=boot{}", guarded(iommu)),
        extra,
    })
}

fn storage(a: &Asked, args: &mut Vec<String>) {
    for (id, file) in &a.drives {
        drive(args, file, id, ",snapshot=on");
    }
    if let Some(file) = &a.nvme {
        let kept = if a.nvme_kept { "off" } else { "on" };
        drive(args, file, "nvm", &format!(",snapshot={kept}"));
    }
    if a.nvme.is_some() || !a.nvme_ns.is_empty() {
        let drive = if a.nvme.is_some() { ",drive=nvm" } else { "" };
        push(
            args,
            "-device",
            format!("nvme,id=nvme0,serial=silica-nvme{drive}{}", also(",", &a.nvme_props)),
        );
    }
    for ns in &a.nvme_ns {
        push(args, "-device", format!("nvme-ns,bus=nvme0,{ns}"));
    }
}

fn console(a: &Asked, serial: &Path, args: &mut Vec<String>) {
    let through_us = a.stamp.is_some() || a.arch == "riscv64";
    if a.arch == "amd64" {
        let to = if through_us {
            "stdio".into()
        } else {
            format!("file:{}", serial.display())
        };
        return push(args, "-serial", to);
    }
    let to = if through_us {
        "stdio,signal=off".into()
    } else {
        format!("file,path={}", serial.display())
    };
    push(args, "-chardev", format!("{to},id=con,mux=on"));
    push(args, "-serial", "chardev:con");
    if a.arch == "aarch64" {
        push(args, "-serial", "null");
    }
}

pub fn build(a: &Asked, run: &Path, serial: &Path, code: &Path) -> Result<Machine, Stop> {
    nic(&a.nic)?;
    let iommu = iommu(&a.arch, a.iommu.as_deref())?;
    let (program, board) = match a.arch.as_str() {
        "amd64" => ("qemu-system-x86_64", amd64(a, &iommu, run)?),
        "aarch64" => ("qemu-system-aarch64", aarch64(a, &iommu)?),
        "riscv64" => ("qemu-system-riscv64", riscv64(a, &iommu)?),
        other => return stop(format!("unsupported architecture {other}")),
    };
    let mut args = vec!["-nodefaults".to_string()];
    if !a.reboot {
        args.push("-no-reboot".into());
    }
    push(&mut args, "-display", &a.display);
    push(&mut args, "-d", "cpu_reset");
    push(&mut args, "-D", format!("{}/{RESETS}", run.display()));
    for trace in TRACES.iter().copied().chain(a.traced.iter().map(String::as_str)) {
        push(&mut args, "-trace", format!("enable={trace}"));
    }
    let shared = if a.shared { ",memory-backend=mem0" } else { "" };
    push(&mut args, "-machine", board.machine + shared);
    push(&mut args, "-cpu", board.cpu);
    if let Some(accel) = board.accel {
        push(&mut args, "-accel", accel);
    }
    push(&mut args, "-smp", format!("{}{}", a.smp, also(",maxcpus=", &a.maxcpus)));
    push(&mut args, "-m", a.mem.to_string());
    console(a, serial, &mut args);
    push(&mut args, "-monitor", format!("unix:{MONITOR},server,nowait"));
    for (more, file) in [(",readonly=on", code.to_path_buf()), ("", run.join("vars.fd"))] {
        push(
            &mut args,
            "-drive",
            format!("if=pflash,format=raw{more},file={}", file.display()),
        );
    }
    drive(&mut args, &a.image, "boot", ",snapshot=on,aio=io_uring");
    push(&mut args, "-device", board.boot);
    let vga = a
        .vga
        .as_deref()
        .unwrap_or(if a.shot.is_some() { "std" } else { "none" });
    push(&mut args, "-vga", vga);
    args.extend(board.extra);
    if a.shared {
        push(
            &mut args,
            "-object",
            format!("memory-backend-memfd,id=mem0,size={}M,share=on", a.mem),
        );
    }
    storage(a, &mut args);
    if a.tpm.is_some() {
        push(&mut args, "-chardev", "socket,id=tpmc,path=tpm.sock");
        push(&mut args, "-tpmdev", "emulator,id=tpm0,chardev=tpmc");
        push(&mut args, "-device", "tpm-crb,tpmdev=tpm0");
    }
    if a.qmp {
        push(&mut args, "-qmp", "unix:qmp.sock,server=on,wait=off");
    }
    args.extend(a.devices.iter().cloned());
    Ok(Machine { program, args })
}
