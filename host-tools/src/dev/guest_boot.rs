use crate::gc::older;
use crate::guest_choice::{passes, unnamed};
use crate::guest_judge::{Heard, judge, misplaced};
use crate::workshop::Workshop;
use crate::{qemu, shell};
use devtools::files::{entries, name};
use devtools::guest::{Verdict, beside};
use devtools::guests::{Boot, Content, Disk, Ends, INIT, Package, Test, fill};
use devtools::lines::{Held, Line, spoken};
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::Duration;

const LOOK: Duration = Duration::from_millis(20);
const MEMORY: &str = "/dev/shm";
const HELD: &str = "silica-guest.";
const LEFT: u64 = 60 * 60;
const LONGEST: usize = 200;
const PORT: &str = "console-port";
const RESERVED: [&str; 11] = [
    "arch",
    "image",
    "serial",
    "until",
    "on",
    "type",
    "port-type",
    "smp",
    "timeout",
    "help",
    "pin",
];
const EXAMPLE: &str = "example() { cargo_run \"$1\" \"$4\" build --release -q -p \"$2\" --example \"$3\" && \
                       echo \"$(cache_of \"$1\")/target/release/examples/$3\"; }; example";
const SETTINGS: [&str; 8] = [
    "SYSTEM_FILES",
    "SYSTEM_DRIVERS",
    "SYSTEM_SERVICES_EXTRA",
    "SILICA_EXTRA_SYSPKGS",
    "SYSTEM_IMAGE_ARGS",
    "IMAGE_PROFILE",
    "SILICA_BOOT_EPOCH",
    "UNATTENDED",
];

pub struct Place<'a> {
    pub workshop: &'a Workshop,
    pub packages: &'a [Package],
    pub pieces: &'a Path,
    pub arch: &'a str,
    pub dir: &'a Path,
}

fn option(said: &str) -> (&str, Option<&str>) {
    said.split_once(' ')
        .map_or((said, None), |(name, value)| (name, Some(value)))
}

pub fn fault(boot: &Boot) -> Option<String> {
    let machine = boot.machine.iter().find_map(|said| {
        let (name, value) = option(said);
        if RESERVED.contains(&name) {
            return Some(format!("machine: {name} is a key of its own, or the runner's"));
        }
        match (qemu::takes(name), value) {
            (None, _) => Some(format!("machine: tools/qemu.sh has no --{name}")),
            (Some(true), None) if name != PORT => Some(format!("machine: {name} needs a value")),
            (Some(false), Some(_)) => Some(format!("machine: {name} takes no value")),
            _ => None,
        }
    });
    machine.or_else(|| misplaced(boot))
}

fn pattern_rules(
    rules: &[(Line, String)],
    option: &str,
    at: &dyn Fn(&str) -> Result<String, String>,
) -> Result<Vec<String>, String> {
    let mut args = Vec::new();
    for (line, answer) in rules {
        args.extend([option.to_string(), format!("{}={}", line.pattern(), at(answer)?)]);
    }
    Ok(args)
}

impl Place<'_> {
    pub fn disk(&self, name: &str) -> PathBuf {
        self.dir.join(format!("{name}.disk"))
    }

    fn call(&self, function: &str) -> Command {
        let mut call = shell::call(self.workshop, "guests", function);
        call.env("PIECES_ONCE", "1").env("PIECES_DIR", self.pieces);
        call.env("RUN", self.pieces).env("SILICA_RUN", self.pieces);
        for name in SETTINGS {
            call.env_remove(name);
        }
        call.stdin(Stdio::null()).stderr(Stdio::null());
        call
    }

    fn answer(&self, mut call: Command, log: &Path, what: &str) -> Result<PathBuf, String> {
        let answer = call.output().map_err(|e| format!("cannot run bash: {e}"))?;
        if answer.status.success() {
            return Ok(String::from_utf8_lossy(&answer.stdout).trim_end().into());
        }
        let why = shell::first_error(log, LONGEST);
        Err(format!("{what} did not build: {why} (log: {})", log.display()))
    }

    fn once(&self, name: &str, build: impl FnOnce() -> Result<PathBuf, String>) -> Result<PathBuf, String> {
        let kept = self.pieces.join(name);
        let wrong = |e: std::io::Error| format!("cannot keep {}: {e}", kept.display());
        let turn = File::create(self.pieces.join("programs.lock")).map_err(wrong)?;
        turn.lock().map_err(wrong)?;
        if !kept.exists() {
            let stage = kept.with_extension("new");
            fs::copy(build()?, &stage)
                .and_then(|_| fs::rename(&stage, &kept))
                .map_err(wrong)?;
        }
        Ok(kept)
    }

    fn tool(&self, name: &str, log: &Path) -> Result<PathBuf, String> {
        self.once(&format!("program.{name}"), || {
            let mut call = self.call("host_tool");
            call.arg(name).arg(log);
            self.answer(call, log, name)
        })
    }

    pub fn program(&self, test: &Test, program: &str, log: &Path) -> Result<PathBuf, String> {
        self.once(&format!("program.{}.{program}", test.package), || {
            let mut call = self.call(EXAMPLE);
            call.args([&test.repo, &test.package, program]).arg(log);
            self.answer(call, log, program)
        })
    }

    pub fn pieces(&self, kind: &str, log: &Path) -> Result<PathBuf, String> {
        let mut call = self.call("run_pieces");
        call.args([kind, self.arch]).arg(log);
        self.answer(call, log, kind)
    }

    fn image(
        &self,
        boot: &Boot,
        part: &str,
        log: &Path,
        at: &dyn Fn(&str) -> Result<String, String>,
    ) -> Result<PathBuf, String> {
        let words: Vec<String> = boot.words.iter().map(|w| at(w)).collect::<Result<_, _>>()?;
        let mut cmdline = words.join(" ");
        if boot.root == INIT {
            cmdline = format!("checks={} {cmdline}", boot.checks.join(",")).trim_end().into();
        }
        let named = |all: &[(String, String)]| -> Result<String, String> {
            let one = |(name, path): &(String, String)| Ok(format!("{name}={}", at(path)?));
            Ok(all.iter().map(one).collect::<Result<Vec<_>, String>>()?.join(" "))
        };
        let option = |said: &String| Ok(format!("--{}", at(said)?));
        let options: Vec<String> = boot.image.iter().map(option).collect::<Result<_, String>>()?;
        let settings = [
            named(&boot.files)?,
            boot.drivers.join("\n"),
            boot.services.join("\n"),
            named(&boot.packages)?,
            options.join(" "),
            boot.profile.clone(),
            Some(boot.epoch)
                .filter(|e| *e > 0)
                .map(|e| e.to_string())
                .unwrap_or_default(),
            if boot.unattended { "1".into() } else { String::new() },
        ];
        let bare = |p: &&Package| p.repo == "kernel" && p.programs.contains(&boot.root);
        let bare = self.packages.iter().any(|p| bare(&p));
        if bare && settings[..4].iter().chain([&settings[5]]).any(|s| !s.is_empty()) {
            let root = &boot.root;
            return Err(format!(
                "the image of {root} holds nothing beside it: no files, drivers, services, packages or profile"
            ));
        }
        let mut call = self.call(if bare { "build_image" } else { "build_system_image" });
        call.args([self.arch.as_ref(), log.as_os_str()])
            .arg(cmdline)
            .arg(&boot.root);
        call.env("UNIT_DIR", self.dir.join(format!("{part}.image")));
        for (name, value) in SETTINGS.iter().zip(settings).filter(|(_, value)| !value.is_empty()) {
            call.env(name, value);
        }
        self.answer(call, log, "the image")
    }

    fn make(&self, disk: &Disk, image: &Path, log: &Path) -> Result<(), String> {
        let path = self.disk(&disk.name);
        let wrong = |e: std::io::Error| format!("cannot make the disk {}: {e}", path.display());
        let _ = fs::remove_file(&path);
        if disk.in_memory {
            let name = format!("{HELD}{}.{}", std::process::id(), disk.name);
            let real = Path::new(MEMORY).join(name);
            File::create(&real).and_then(|_| symlink(&real, &path)).map_err(wrong)?;
        }
        let tool = |args: &[&str]| -> Result<(), String> {
            let made = Command::new(self.tool("gptdisk", log)?).arg(&path).args(args).output();
            let made = made.map_err(wrong)?;
            let said = String::from_utf8_lossy(&made.stderr).trim_end().to_string();
            if made.status.success() {
                Ok(())
            } else {
                Err(format!("gptdisk failed: {said}"))
            }
        };
        match disk.content {
            Content::Image => drop(fs::copy(image, &path).map_err(wrong)?),
            Content::Empty(mib) => File::create(&path).and_then(|f| f.set_len(mib << 20)).map_err(wrong)?,
            Content::Data(mib) => tool(&["data", &mib.to_string()])?,
            Content::Partitions(count) => tool(&[&count.to_string()])?,
        }
        for (count, at) in &disk.zeros {
            let mut file = OpenOptions::new().write(true).open(&path).map_err(wrong)?;
            let zeros = vec![0; *count as usize];
            let written = file.seek(SeekFrom::Start(*at)).and_then(|_| file.write_all(&zeros));
            written.map_err(wrong)?;
        }
        Ok(())
    }

    fn unsayable(&self, boot: &Boot, image: &Path) -> Result<Option<String>, String> {
        if boot.never.is_empty() {
            return Ok(None);
        }
        let packed = fs::read_to_string(format!("{}.packed", image.display()));
        let packed =
            packed.map_err(|e| format!("what the image holds is not known, so never cannot be judged: {e}"))?;
        let held: Vec<Vec<u8>> = packed.lines().filter_map(|f| fs::read(f).ok()).collect();
        let sayable = |line: &&Line| !held.iter().any(|bytes| holds(bytes, line.longest().as_bytes()));
        let lost = boot.never.iter().find(sayable);
        Ok(lost.map(|l| {
            format!(
                "never: no program of the image can say {:?}, so it proves nothing",
                l.said
            )
        }))
    }

    fn run(&self, test: &Test, boot: &Boot, part: &str, log: &Path, held: &mut Held) -> Result<Vec<String>, String> {
        let given = held.clone();
        let place = |name: &str| match name {
            "dir" => Some(self.dir.display().to_string()),
            "crate" => Some(test.dir.display().to_string()),
            _ => {
                let disk = test.disks.iter().chain(&boot.disks).any(|d| d.name == name);
                let path = disk.then(|| self.disk(name).display().to_string());
                given.get(name).cloned().or(path)
            }
        };
        let image = match given.get("image") {
            Some(path) => PathBuf::from(path),
            None => self.image(boot, part, &beside(log, "build"), &|text| fill(text, &place))?,
        };
        let place = |name: &str| {
            if name == "image" {
                Some(image.display().to_string())
            } else {
                place(name)
            }
        };
        let at = |text: &str| fill(text, &place);
        if let Some(why) = self.unsayable(boot, &image)? {
            return Err(why);
        }
        let kept = test.disks.iter().filter(|d| !self.disk(&d.name).exists());
        for disk in kept.chain(&boot.disks) {
            self.make(disk, &image, &beside(log, "tools"))?;
        }
        let (serial, port) = (beside(log, "log"), beside(log, "port"));
        let least = env::var("SILICA_QEMU_TIMEOUT")
            .ok()
            .and_then(|t| t.parse().ok())
            .unwrap_or(0);
        let mut args: Vec<String> = ["--arch", self.arch, "--smp", &boot.smp.to_string(), "--timeout"]
            .map(String::from)
            .into();
        args.push(boot.timeout.max(least).to_string());
        for said in &boot.machine {
            let (name, value) = option(said);
            args.push(format!("--{name}"));
            match value {
                Some(value) => args.push(at(value)?),
                None if name == PORT => args.push(port.display().to_string()),
                None => (),
            }
        }
        if let Ends::Until(line) = &boot.ends {
            args.extend(["--until".into(), line.pattern()]);
        }
        args.extend(pattern_rules(&boot.on, "--on", &at)?);
        args.extend(pattern_rules(&boot.typed, "--type", &at)?);
        args.extend(pattern_rules(&boot.port_typed, "--port-type", &at)?);
        let told = beside(log, "qemu");
        let out = File::create(&told).and_then(|out| Ok((out.try_clone()?, out)));
        let (out, err) = out.map_err(|e| format!("cannot write {}: {e}", told.display()))?;
        let mut qemu = qemu::dying("TERM", self.workshop.os.join("tools/qemu.sh"));
        qemu.args(args).arg("--image").arg(&image).arg("--serial").arg(&serial);
        let qemu = qemu.stdin(Stdio::null()).stdout(out).stderr(err).spawn();
        let mut qemu = qemu.map_err(|e| format!("cannot start tools/qemu.sh: {e}"))?;
        let code = wait(&mut qemu, &beside(&self.dir.join(part), "stop"))?;
        let mut heard = Heard {
            code,
            told: fs::read_to_string(&told).unwrap_or_default(),
            serial: said(&serial, ""),
            beside: said(&port, "port: "),
        };
        heard.beside.extend(said(&beside(&serial, "trace"), "trace: "));
        if heard.serial.iter().any(|l| l.starts_with("PANIC")) {
            let symbols = self.workshop.os.join("tools/symbolize.sh");
            let symbols = Command::new(symbols).args(["--arch", self.arch]).arg(&serial).output();
            let symbols = symbols.map(|o| o.stdout).unwrap_or_default();
            let _ = fs::write(beside(log, "symbolized"), &symbols);
            heard
                .beside
                .extend(spoken(&symbols).0.iter().map(|l| format!("symbolized: {l}")));
        }
        let mut bad = judge(boot, &passes(self.packages, &boot.checks), &heard, held);
        bad.extend(unnamed(self.packages, test, &heard.serial));
        Ok(bad)
    }

    pub fn boot(&self, test: &Test, boot: &Boot, part: &str, log: &Path, with: Held) -> Verdict {
        let mut held = with;
        let bad = self
            .run(test, boot, part, log, &mut held)
            .unwrap_or_else(|why| vec![why]);
        Verdict {
            guest: boot.name.clone(),
            held,
            bad,
        }
    }
}

fn holds(bytes: &[u8], text: &[u8]) -> bool {
    let first = |rest: &[u8]| rest.iter().position(|b| Some(b) == text.first());
    let mut rest = bytes;
    while let Some(at) = first(rest) {
        if rest[at..].starts_with(text) {
            return true;
        }
        rest = &rest[at + 1..];
    }
    false
}

fn said(file: &Path, prefix: &str) -> Vec<String> {
    let (mut lines, last) = spoken(&fs::read(file).unwrap_or_default());
    lines.extend(Some(last).filter(|l| !l.is_empty()));
    lines.iter().map(|l| format!("{prefix}{l}")).collect()
}

fn wait(qemu: &mut Child, stop: &Path) -> Result<i32, String> {
    let mut told = false;
    loop {
        match qemu.try_wait() {
            Ok(Some(status)) => return Ok(status.code().unwrap_or(-1)),
            Ok(None) => (),
            Err(e) => return Err(format!("cannot wait for tools/qemu.sh: {e}")),
        }
        if !told && stop.exists() {
            told = true;
            let _ = Command::new("kill").arg(qemu.id().to_string()).status();
        }
        thread::sleep(LOOK);
    }
}

pub fn settle(dir: &Path, keep: bool) {
    for path in entries(dir) {
        let Some(real) = fs::read_link(&path).ok().filter(|to| to.starts_with(MEMORY)) else {
            continue;
        };
        if fs::remove_file(&path).is_ok() && keep {
            let _ = fs::copy(&real, &path);
        }
        let _ = fs::remove_file(real);
    }
}

pub fn forget() {
    let ours = |f: &PathBuf| name(f).starts_with(HELD) && older(f, LEFT);
    for left in entries(Path::new(MEMORY)).into_iter().filter(ours) {
        let _ = fs::remove_file(left);
    }
}
