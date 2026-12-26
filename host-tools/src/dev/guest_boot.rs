use crate::gc::older;
use crate::guest_choice::{passes, unnamed};
use crate::guest_judge::{Heard, MONITOR, STARTED, TROUBLE, judge, misplaced};
use crate::workshop::Workshop;
use crate::{monitor, qemu, shell};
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
const PROMPTS: [&str; 4] = ["(qemu)", ">>> ", "QEMU ", "OK"];
const KERNEL: &str = "kernel.stripped";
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
const FOR_ONE: &str = "SILICA_LEASE_CHECK";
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
    let mut typed = boot.typed.iter();
    let silent = |text: &str| monitor::keys(text).len() != text.replace("\\n", "\n").chars().count();
    let silent = typed.find(|(_, text)| silent(text));
    let silent = silent.map(|(_, text)| format!("type: the keyboard has no key for a letter of {text:?}"));
    let again = boot.machine.iter().any(|said| said == "reboot");
    let counted = boot.lines.iter().any(|say| say.line.said.starts_with(STARTED));
    let again = (again && !counted)
        .then(|| format!("machine: reboot starts the kernel again: say in lines how many times {STARTED:?} must come"));
    machine.or(silent).or(again).or_else(|| misplaced(boot))
}

fn answers(file: &Path) -> Vec<String> {
    let said = |line: String| line.replace("\x1b[K", "").replace("\x1b[D", "");
    let mut lines: Vec<String> = said_in(file, "").into_iter().map(said).collect();
    lines.retain(|l| !l.trim().is_empty() && !PROMPTS.iter().any(|p| l.starts_with(p)));
    lines.iter().map(|l| format!("{MONITOR}{}", l.trim())).collect()
}

fn unheard(program: &str, bytes: &[u8]) -> Option<String> {
    let of = |who: &str| match who {
        "AUDIT: " => "init.elf".to_string(),
        "kernel: device " => KERNEL.to_string(),
        who => format!("{}.elf", who.trim_end_matches(": ")),
    };
    let mut all = TROUBLE.iter().filter(|(who, _)| of(who) == program);
    let lost = all.find(|(_, what)| !holds(bytes, what.as_bytes()));
    lost.map(|(who, what)| {
        format!(
            "no {program} says \"{who}...{what}\" any more, and its new words would pass for no trouble: \
             tell TROUBLE in os/host-tools/src/dev/guest_judge.rs"
        )
    })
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
        for name in SETTINGS.iter().chain([&FOR_ONE]) {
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
            let real = in_memory(self.dir, &disk.name);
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
        if boot.never.is_empty() && boot.root != INIT {
            return Ok(None);
        }
        let packed = fs::read_to_string(format!("{}.packed", image.display()));
        let packed = packed.map_err(|e| format!("what the image holds is not known, so it cannot be judged: {e}"))?;
        let packed = packed.lines().map(Path::new);
        let held: Vec<(String, Vec<u8>)> = packed.filter_map(|f| Some((name(f), fs::read(f).ok()?))).collect();
        let unsaid = |line: &&Line| !held.iter().any(|(_, bytes)| holds(bytes, line.longest().as_bytes()));
        let lost = boot.never.iter().find(unsaid).map(|l| {
            format!(
                "never: no program of the image can say {:?}, so it proves nothing",
                l.said
            )
        });
        Ok(lost.or_else(|| held.iter().find_map(|(program, bytes)| unheard(program, bytes))))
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
            serial: said_in(&serial, ""),
            beside: said_in(&port, "port: "),
        };
        heard.beside.extend(said_in(&beside(&serial, "trace"), "trace: "));
        heard.beside.extend(answers(&beside(&serial, "on")));
        if heard.serial.iter().any(|l| l.starts_with("PANIC")) {
            let symbols = self.workshop.os.join("tools/symbolize.sh");
            let symbols = Command::new(symbols).args(["--arch", self.arch]).arg(&serial).output();
            let symbols = symbols.map(|o| o.stdout).unwrap_or_default();
            let _ = fs::write(beside(log, "symbolized"), &symbols);
            heard
                .beside
                .extend(spoken(&symbols).0.iter().map(|l| format!("symbolized: {l}")));
        }
        let mut bad = judge(boot, &passes(self.packages, boot), &heard, held);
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

fn in_memory(dir: &Path, disk: &str) -> PathBuf {
    let name = format!("{HELD}{}.{}.{disk}", std::process::id(), name(dir));
    Path::new(MEMORY).join(name)
}

fn said_in(file: &Path, prefix: &str) -> Vec<String> {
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

#[cfg(test)]
mod tests {
    use super::{answers, fault, in_memory, unheard};
    use crate::guest_judge::TROUBLE;
    use devtools::files::Scratch;
    use devtools::guests::{Boot, Say};
    use devtools::lines::Line;
    use std::fs;
    use std::path::Path;

    #[test]
    fn what_the_monitor_answers_is_heard_and_what_was_typed_there_is_not() {
        let scratch = Scratch::new(&std::env::temp_dir(), "answers").unwrap();
        let file = scratch.0.join("up.log.on");
        let typed = "(qemu) d\x1b[K\x1b[Dde\x1b[K\x1b[D\x1b[Ddevice_add x\x1b[K\r\n";
        let hello = "QEMU 10.2.1 monitor - type 'help' for more information\r\n";
        let good =
            format!(">>> drive_add 0 if=none\n{hello}{typed}OK\r\n(qemu) >>> device_del x\n{hello}{typed}(qemu) ");
        fs::write(&file, &good).unwrap();
        assert_eq!(answers(&file), [""; 0]);
        let refused = "Error: Bus 'hotdisk' does not support hotplugging";
        fs::write(
            &file,
            format!("{good}>>> device_add x\n{hello}{typed}{refused}\r\n(qemu) "),
        )
        .unwrap();
        assert_eq!(answers(&file), [format!("monitor: {refused}")]);
        fs::write(&file, ">>> quit\nBroken pipe (os error 32)\n").unwrap();
        assert_eq!(answers(&file), ["monitor: Broken pipe (os error 32)"]);
        assert_eq!(answers(&scratch.0.join("none.on")), [""; 0]);
    }

    #[test]
    fn two_tests_of_one_runner_do_not_share_a_disk_in_memory() {
        let at = |test: &str| in_memory(&Path::new("/run").join(test), "home");
        assert_ne!(at("guest.amd64.fs"), at("guest.amd64.partitions"));
        assert_ne!(at("guest.amd64.fs"), at("guest.aarch64.fs"));
        assert_eq!(at("guest.amd64.fs"), at("guest.amd64.fs"));
    }

    #[test]
    fn a_trouble_that_is_told_in_other_words_makes_the_judge_old() {
        let says: String = TROUBLE.iter().map(|(_, what)| format!("{what}\0")).collect();
        for program in ["init.elf", "devmgr.elf", "volumes.elf", "kernel.stripped"] {
            assert_eq!(unheard(program, says.as_bytes()), None, "{program}");
            assert!(unheard(program, b"nothing").is_some(), "{program}");
        }
        assert_eq!(unheard("shell.elf", b"nothing"), None);
        let old = unheard("devmgr.elf", says.replace(" started again", " came back").as_bytes());
        assert!(old.unwrap().contains("devmgr: ... started again"));
    }

    #[test]
    fn a_key_that_no_keyboard_has_and_a_start_nobody_counts_are_faults() {
        let rule = |text: &str| (Line::read("it is up").unwrap(), text.to_string());
        let typed = |text: &str| Boot {
            typed: vec![rule(text)],
            ..Boot::default()
        };
        assert_eq!(fault(&typed("disks /dev-1.a:B_@\\n")), None);
        for text in ["a|b", "a=b", "a\\tb", "é"] {
            assert!(
                fault(&typed(text)).unwrap().contains("the keyboard has no key"),
                "{text}"
            );
        }
        let again = |lines: &[&str]| Boot {
            machine: vec!["reboot".into()],
            lines: lines
                .iter()
                .map(|l| Say {
                    line: Line::read(l).unwrap(),
                    least: 2,
                    most: 2,
                })
                .collect(),
            ..Boot::default()
        };
        assert!(fault(&again(&["it is up"])).unwrap().contains("reboot"));
        assert_eq!(fault(&again(&["it is up", "kernel: boot: {}"])), None);
    }
}
