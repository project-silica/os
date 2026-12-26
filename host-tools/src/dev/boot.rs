use crate::builds::{Builds, machine_key};
use crate::qemu::on_path;
use crate::workshop::Workshop;
use crate::{runs, shell};
use devtools::files::{entries, name};
use devtools::workspace::Out;
use devtools::{Done, Stop, sha256, stop};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const QEMU: &str = "qemu-system-x86_64";

struct Asked {
    cmdline: String,
    root: String,
    arch: String,
    system: bool,
    desktop: bool,
    gui: bool,
    vnc: Option<String>,
    gpu_3d: Option<bool>,
    width: u32,
    height: u32,
    bare: Option<PathBuf>,
    mem: Option<String>,
    pass: Vec<String>,
}

fn resolution(text: &str) -> Option<(u32, u32)> {
    let side = |t: &str| {
        let digits = (3..=4).contains(&t.len()) && t.bytes().all(|b| b.is_ascii_digit());
        t.parse().ok().filter(|_| digits && !t.starts_with('0'))
    };
    let (width, height) = text.split_once('x')?;
    Some((side(width)?, side(height)?))
}

fn options(args: &[String]) -> Result<Asked, Stop> {
    let mut a = Asked {
        cmdline: String::new(),
        root: "init".into(),
        arch: "amd64".into(),
        system: false,
        desktop: false,
        gui: false,
        vnc: None,
        gpu_3d: None,
        width: 1920,
        height: 1080,
        bare: None,
        mem: None,
        pass: Vec::new(),
    };
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        match flag.as_str() {
            "--system" => a.system = true,
            "--desktop" => a.desktop = true,
            "--gui" => a.gui = true,
            "--gpu-3d" => a.gpu_3d = Some(true),
            "--gpu-2d" => a.gpu_3d = Some(false),
            _ => {
                let needs = match flag.as_str() {
                    "--test" | "--root" => "a name",
                    "--vnc" => "an address (e.g. 127.0.0.1:0)",
                    "--resolution" => "<width>x<height> (e.g. 2560x1440)",
                    "--bare-metal-image" => "an output path",
                    "--cmdline" | "--arch" | "--smp" | "--mem" | "--timeout" | "--cpu" => "a value",
                    _ => return stop(format!("unknown argument {flag}")),
                };
                let Some(value) = args.next().cloned() else {
                    return stop(format!("{flag} needs {needs}"));
                };
                match flag.as_str() {
                    "--cmdline" => a.cmdline = value,
                    "--test" => a.cmdline = format!("test={value}"),
                    "--arch" => a.arch = value,
                    "--root" => a.root = value,
                    "--vnc" => (a.vnc, a.gui) = (Some(value), true),
                    "--bare-metal-image" => a.bare = Some(value.into()),
                    "--mem" => a.mem = Some(value),
                    "--resolution" => match resolution(&value) {
                        Some((width, height)) => (a.width, a.height) = (width, height),
                        None => return stop(format!("{flag} needs {needs}")),
                    },
                    _ => a.pass.extend([flag.clone(), value]),
                }
            }
        }
    }
    if !["amd64", "aarch64"].contains(&a.arch.as_str()) {
        return stop("expected --arch amd64 or aarch64");
    }
    Ok(a)
}

struct Boot {
    builds: Builds,
    out: Out,
    a: Asked,
}

impl Boot {
    fn image(&self, builder: &str, what: &str, files: &str) -> Result<PathBuf, Stop> {
        let args = [&self.a.arch, &self.a.cmdline, &self.a.root].map(String::as_str);
        self.builds.image(builder, args, what, files)
    }

    fn finish(&self, mut qemu: Command) -> Done {
        qemu.args(&self.a.pass);
        if let Some(mem) = &self.a.mem {
            qemu.args(["--mem", mem]);
        }
        let ended = qemu.status().map_err(|e| format!("cannot start qemu.sh: {e}"))?;
        let serial = fs::read(self.builds.serial()).unwrap_or_default();
        let _ = std::io::Write::write_all(&mut std::io::stdout(), &serial);
        done(ended)
    }

    fn bare(&self, to: &Path) -> Done {
        let builder = if self.a.desktop {
            "build_desktop_image"
        } else {
            "build_server_image"
        };
        let image = self.image(builder, "bare-metal image", "")?;
        let shown = to.display();
        let made = to.parent().map_or(Ok(()), fs::create_dir_all);
        let written = made.and_then(|()| fs::copy(&image, to)).and_then(|_| fs::read(to));
        let bytes = written.map_err(|e| format!("cannot write {shown}: {e}"))?;
        let (size, arch, sum) = (bytes.len(), &self.a.arch, sha256::hex(&bytes));
        println!("BARE-METAL IMAGE: {shown} ({size} bytes, arch={arch}, sha256={sum})");
        println!("  Flash USB:  sudo dd if={shown} of=/dev/sdX bs=4M conv=fsync status=progress");
        println!(
            "  Pre-flight: 64-bit UEFI (no CSM), VT-d/IOMMU enabled, Secure Boot off (or enroll boot key), GOP display or 115200 8N1 serial."
        );
        Ok(())
    }

    fn display(&self) -> String {
        if let Some(address) = &self.a.vnc {
            return format!("vnc={address}");
        }
        if env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty()) {
            return "view".into();
        }
        let known = Command::new(QEMU).args(["-display", "help"]).output();
        let known = known.map(|o| [o.stdout, o.stderr].concat()).unwrap_or_default();
        let known = String::from_utf8_lossy(&known).into_owned();
        let windows = ["gtk", "sdl"].into_iter().find(|w| known.lines().any(|l| l == *w));
        windows.unwrap_or("vnc=127.0.0.1:0").into()
    }

    fn graphics(&self, display: &str) -> Result<Vec<String>, Stop> {
        let mut why = "asked for".to_string();
        let mut has_3d = false;
        if self.a.gpu_3d != Some(false) {
            match self.builds.ask("host_3d", &[], "") {
                Ok(_) => has_3d = true,
                Err(told) if self.a.gpu_3d == Some(true) => return stop(format!("--gpu-3d: {told}")),
                Err(told) => why = told,
            }
        }
        let size = format!("xres={},yres={}", self.a.width, self.a.height);
        let view = format!("unix:{}/vnc.sock,lock-key-sync=off", self.builds.run.display());
        let mut args = Vec::new();
        let mut add = |flag: &str, value: &str| args.extend([flag.to_string(), value.to_string()]);
        if has_3d {
            add("--gpu-3d", &size);
        } else {
            println!("boot.sh: a machine without 3D graphics ({why})");
        }
        match (display.strip_prefix("vnc="), has_3d) {
            (Some(address), true) => {
                add("--display", "egl-headless");
                add("--vnc", address);
            }
            (None, _) if display == "view" => {
                add("--display", if has_3d { "egl-headless" } else { "none" });
                add("--vnc", &view);
            }
            (None, true) => add("--display", &format!("{display},gl=on")),
            (_, false) => add("--display", display),
        }
        if !has_3d {
            let gpu = format!("virtio-gpu-pci,{size},edid=on,disable-legacy=on,iommu_platform=on");
            add("--device", &gpu);
        }
        Ok(args)
    }

    fn window(&self) -> Done {
        let vm = self.out.dir.join("desktop-vm");
        let shown = vm.display();
        fs::create_dir_all(&vm).map_err(|e| format!("cannot make {shown}: {e}"))?;
        let remote = self.builds.host_tool("silica-remote")?;
        let owner = vm.join("owner.key");
        if !owner.is_file() && run(Command::new(&remote).arg("keygen").arg(&owner)).is_none() {
            return stop("silica-remote keygen failed");
        }
        let Some(public) = run(Command::new(&remote).arg("public").arg(&owner)) else {
            return stop("silica-remote public failed");
        };
        let bundles = env::var_os("SILICA_BUNDLES").map_or_else(|| self.out.dir.join("bundles"), PathBuf::from);
        let whole = |b: &PathBuf| {
            name(b).ends_with(".pkg") && ["manifest", "sig", "pkg.keys"].iter().all(|f| b.join(f).is_file())
        };
        let installs: Vec<PathBuf> = entries(&bundles).into_iter().filter(whole).collect();
        let files = trusted(&vm, public.trim_end(), &installs)?;
        let image = self.image("build_desktop_image", "desktop image", &files)?;
        let data = vm.join("data.img");
        if !data.is_file() {
            let gptdisk = self.builds.host_tool("gptdisk")?;
            let made = run(Command::new(gptdisk).arg(&data).args(["data", "4096"]));
            if made.is_none() {
                return stop(format!("cannot make the data disk {}", data.display()));
            }
        }
        let display = self.display();
        let graphics = self.graphics(&display)?;
        let port = self.builds.ports("1")?;
        let x11 = display == "gtk" && env::var_os("DISPLAY").is_some_and(|v| !v.is_empty());
        let viewer = match display.as_str() {
            "view" => Some(self.builds.host_tool("vmview")?),
            _ if x11 => Some(self.builds.host_tool("vmwindow")?),
            _ => None,
        };
        let (width, height) = (self.a.width.to_string(), self.a.height.to_string());
        let mem = self.a.mem.as_deref().unwrap_or("4096");
        println!(
            "SILICA DESKTOP VM: display={display} {width}x{height}, {mem} MiB, kept in {shown} (log in: user silica, passphrase silica)"
        );
        if let Some(address) = display.strip_prefix("vnc=") {
            println!("  Connect VNC viewer to {address} (port 5900 for :0)");
        }
        let ready = self.builds.run.join("vm.ready");
        let mut qemu = self.builds.qemu(&self.a.arch, &image);
        qemu.args(graphics);
        if viewer.is_some() {
            qemu.arg("--ready").arg(&ready);
        }
        if x11 && env::var_os("GDK_BACKEND").is_none() {
            qemu.env("GDK_BACKEND", "x11");
        }
        qemu.args(["--vga", "none", "--no-exit-device", "--smp", "4", "--timeout", "86400"]);
        qemu.arg("--vars").arg(vm.join("vars.fd")).arg("--disk").arg(&data);
        qemu.args(["--type", r"sessiond: ready \(configured.false=silica\nsilica\n"]);
        for device in ["qemu-xhci,id=xhci", "usb-kbd,bus=xhci.0", "usb-tablet,bus=xhci.0"] {
            qemu.args(["--device", device]);
        }
        qemu.args(["--audiodev", "none,id=snd0", "--device", "ich9-intel-hda"]);
        qemu.args([
            "--device",
            "hda-duplex,audiodev=snd0",
            "--net",
            &format!("user:{port}-22"),
        ]);
        qemu.args(&self.a.pass).args(["--mem", mem]);
        let mut qemu = qemu.spawn().map_err(|e| format!("cannot start qemu.sh: {e}"))?;
        if let Some(viewer) = viewer {
            let mut view = Command::new(viewer);
            view.arg(&ready);
            if x11 {
                view.args([&width, &height]).arg(self.builds.serial());
            } else {
                view.arg(self.builds.run.join("vnc.sock")).arg("Silica");
            }
            if let Err(e) = view.spawn() {
                eprintln!("boot.sh: the machine's window did not open: {e}");
            }
        }
        if !installs.is_empty() {
            self.install(&mut qemu, &remote, &owner, port, &installs);
        }
        done(qemu.wait().map_err(|e| format!("cannot wait for qemu.sh: {e}"))?)
    }

    fn install(&self, qemu: &mut Child, remote: &Path, owner: &Path, port: u16, bundles: &[PathBuf]) {
        let since = Instant::now();
        let machine = loop {
            let serial = fs::read(self.builds.serial()).unwrap_or_default();
            let found = machine_key(&String::from_utf8_lossy(&serial));
            let over = since.elapsed() > Duration::from_secs(180) || !matches!(qemu.try_wait(), Ok(None));
            if found.is_some() || over {
                break found;
            }
            thread::sleep(Duration::from_millis(100));
        };
        let Some(machine) = machine else {
            let serial = self.builds.serial();
            let serial = serial.display();
            eprintln!("boot.sh: the machine's remote management did not start: nothing installed (serial: {serial})");
            return;
        };
        for bundle in bundles {
            let mut install = Command::new(remote);
            install.arg("-i").arg(owner).args(["-m", &machine]);
            install.arg(format!("127.0.0.1:{port}")).arg("install").arg(bundle);
            let ended = install.output();
            if let Ok(told) = &ended {
                let said = [&told.stdout[..], &told.stderr].concat();
                for line in String::from_utf8_lossy(&said).lines() {
                    println!("boot.sh: {line}");
                }
            }
            if !ended.is_ok_and(|t| t.status.success()) {
                eprintln!("boot.sh: {} was not installed", name(bundle));
            }
        }
    }
}

fn run(command: &mut Command) -> Option<String> {
    let ended = command.stderr(Stdio::inherit()).output().ok()?;
    let said = String::from_utf8_lossy(&ended.stdout).into_owned();
    ended.status.success().then_some(said)
}

fn trusted(vm: &Path, public: &str, bundles: &[PathBuf]) -> Result<String, Stop> {
    let mut keys: Vec<Vec<u8>> = Vec::new();
    for bundle in bundles {
        let file = bundle.join("pkg.keys");
        let key = fs::read(&file).map_err(|e| format!("cannot read {}: {e}", file.display()))?;
        if !keys.contains(&key) {
            keys.push(key);
        }
    }
    let owners = format!(
        "# this host, the desktop machine's owner: it installs software\n{public} host observe+packages idle=3600\n"
    );
    let mut files = String::new();
    for (named, text) in [("remote.owners", owners.into_bytes()), ("pkg.keys", keys.concat())] {
        let file = vm.join(named.trim_start_matches("remote."));
        fs::write(&file, &text).map_err(|e| format!("cannot write {}: {e}", file.display()))?;
        if !text.is_empty() {
            files += &format!(" {named}={}", file.display());
        }
    }
    Ok(files.trim_start().into())
}

fn done(ended: std::process::ExitStatus) -> Done {
    match ended.code() {
        Some(0) => Ok(()),
        code => Err(Stop::Told(code.and_then(|c| u8::try_from(c).ok()).unwrap_or(1))),
    }
}

pub fn boot(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    shell::contain(&workshop, "boot", args)?;
    let a = options(args)?;
    let out = workshop.out()?;
    if !on_path("setpriv") {
        return stop("setpriv (util-linux) is needed: the guest must die with its harness");
    }
    let run = runs::start(&out.dir.join("runs"), "boot")?;
    let tool = "boot";
    let builds = Builds { tool, workshop, run };
    let boot = Boot { builds, out, a };
    if let Some(to) = &boot.a.bare {
        return boot.bare(to);
    }
    if boot.a.desktop && boot.a.gui {
        return boot.window();
    }
    if boot.a.desktop {
        let image = boot.image("build_desktop_image", "desktop image", "")?;
        let mut qemu = boot.builds.qemu(&boot.a.arch, &image);
        qemu.args(["--no-exit-device", "--smp", "2", "--mem", "512", "--vga", "std"]);
        return boot.finish(qemu);
    }
    let builder = if boot.a.system {
        "build_system_image"
    } else {
        "build_image"
    };
    let image = boot.image(builder, "image", "")?;
    boot.finish(boot.builds.qemu(&boot.a.arch, &image))
}

#[cfg(test)]
mod tests {
    use super::resolution;

    #[test]
    fn a_resolution_has_two_sides_of_three_or_four_digits() {
        assert_eq!(resolution("2560x1440"), Some((2560, 1440)));
        for wrong in [
            "",
            "x",
            "99x100",
            "0999x1000",
            "12800x720",
            "+800x600",
            "1920",
            "1920x1080x1",
        ] {
            assert_eq!(resolution(wrong), None, "{wrong}");
        }
    }
}
