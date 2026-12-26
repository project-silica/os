use crate::builds::Builds;
use crate::machine::{firmware, has_kvm};
use crate::qemu::{dying, on_path};
use crate::workshop::Workshop;
use crate::{runs, shell};
use devtools::{Done, Stop, stop};
use std::collections::HashMap;
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const QEMU: &str = "qemu-system-x86_64";
const LOOK: Duration = Duration::from_millis(10);
const FIRMWARE: Duration = Duration::from_secs(120);
const LONGEST: Duration = Duration::from_secs(1800);
const PERIOD: &str = "10007";
const EVENTS: [&str; 5] = [
    "cycles",
    "instructions",
    "cache-misses",
    "branch-misses",
    "dTLB-load-misses",
];
const LOW: u64 = (1 << 48) - 1;

#[derive(PartialEq, Clone, Copy)]
enum What {
    Kernel,
    Blocks,
    Files(&'static str),
}

struct Asked {
    what: What,
    mode: String,
    times: Option<String>,
    per: u64,
    top: usize,
    lines: bool,
    kvm: bool,
    roofline: bool,
    count: bool,
    kernel: Option<PathBuf>,
    out: Option<PathBuf>,
    image: Option<PathBuf>,
}

fn options(args: &[String]) -> Result<Asked, Stop> {
    let mut a = Asked {
        what: What::Kernel,
        mode: "ipc".into(),
        times: None,
        per: 22000,
        top: 40,
        lines: false,
        kvm: false,
        roofline: false,
        count: false,
        kernel: None,
        out: None,
        image: None,
    };
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        let mut value = || args.next().ok_or(format!("{flag} needs a value"));
        let number = |v: &String| v.parse::<u64>().ok().filter(|n| *n > 0);
        let whole = |v: &String| number(v).ok_or(format!("{flag} needs a whole number above 0, not {v}"));
        match flag.as_str() {
            "--bench" => a.mode = value()?.clone(),
            "--system" => (a.what, a.kvm) = (What::Blocks, true),
            "--fs" => (a.what, a.kvm) = (What::Files("1"), true),
            "--fs-meta" => (a.what, a.kvm) = (What::Files("meta"), true),
            "--kvm" => a.kvm = true,
            "--roofline" => (a.roofline, a.kvm) = (true, true),
            "--times" => a.times = Some(whole(value()?)?.to_string()),
            "--per" => a.per = whole(value()?)?,
            "--top" => a.top = whole(value()?)? as usize,
            "--lines" => a.lines = true,
            "--count" => a.count = true,
            "--kernel" => {
                let dir = value()?;
                let found = fs::canonicalize(dir).map_err(|e| format!("no kernel at {dir}: {e}"))?;
                a.kernel = Some(found);
            }
            "--out" => a.out = Some(PathBuf::from(value()?)),
            "--image" => a.image = Some(PathBuf::from(value()?)),
            _ => return stop(format!("unknown argument {flag}")),
        }
    }
    if a.count && a.kvm {
        return stop("--count is for instruction counts, not --kvm");
    }
    Ok(a)
}

struct Symbols(Vec<(u64, String)>);

impl Symbols {
    fn read(elf: &Path, before: &str) -> Result<Symbols, String> {
        let shown = elf.display();
        let nm = Command::new("nm")
            .args(["-n", "-C", "--defined-only"])
            .arg(elf)
            .output();
        let nm = nm.map_err(|e| format!("cannot run nm: {e}"))?;
        if !nm.status.success() {
            let why = String::from_utf8_lossy(&nm.stderr).trim_end().to_string();
            return Err(format!("nm cannot read {shown}: {why}"));
        }
        Ok(Symbols::of(&String::from_utf8_lossy(&nm.stdout), before))
    }

    fn of(nm: &str, before: &str) -> Symbols {
        let code = |line: &str| {
            let (at, rest) = line.split_once(' ')?;
            let (kind, name) = rest.split_once(' ')?;
            let at = u64::from_str_radix(at, 16).ok()?;
            let name = format!("{before}{}", name.replace(' ', "_"));
            ["t", "T", "w", "W"].contains(&kind).then_some((at, name))
        };
        Symbols(nm.lines().filter_map(code).collect())
    }

    fn name(&self, at: u64) -> Option<&str> {
        let after = self.0.partition_point(|(start, _)| *start <= at);
        Some(&self.0[after.checked_sub(1)?].1)
    }
}

type Counts = HashMap<u64, u64>;

fn sample(line: &str) -> Option<u64> {
    let (_, after) = line.split_once("PERF_RECORD_SAMPLE(IP, 0x")?;
    let (_, after) = after.split_once(": 0x")?;
    let (at, _) = after.split_once(" period")?;
    u64::from_str_radix(at, 16).ok()
}

fn counted(text: &str) -> Counts {
    let mut counts = Counts::new();
    for line in text.lines() {
        let Some((at, n)) = line.split_once(' ') else { continue };
        let at = u64::from_str_radix(at.trim_start_matches("0x"), 16);
        if let (Ok(at), Ok(n)) = (at, n.trim().parse::<u64>()) {
            *counts.entry(at).or_default() += n;
        }
    }
    counts
}

fn listed(counts: &Counts) -> Vec<(u64, u64)> {
    let mut all: Vec<(u64, u64)> = counts.iter().map(|(at, n)| (*at, *n)).collect();
    all.sort_by_key(|(at, n)| (std::cmp::Reverse(*n), *at));
    all
}

fn in_kernel(at: u64) -> bool {
    at >> 48 == 0xffff
}

fn roofline(csv: &str) -> Option<String> {
    let mut sums: HashMap<&str, f64> = HashMap::new();
    for line in csv.lines() {
        let mut fields = line.split(',');
        let (Some(n), Some(event)) = (fields.next().and_then(|n| n.parse::<f64>().ok()), fields.nth(1)) else {
            continue;
        };
        let event = event
            .strip_prefix("cpu_")
            .and_then(|e| e.split_once('/'))
            .map_or(event, |(_, e)| e);
        let event = event.strip_suffix(":G").or(event.strip_suffix("/G")).unwrap_or(event);
        *sums.entry(event).or_default() += n;
    }
    let [cycles, instructions, cache, branch, tlb] = EVENTS.map(|event| sums.get(event).copied());
    let (cycles, instructions) = (cycles.filter(|n| *n > 0.0)?, instructions.filter(|n| *n > 0.0)?);
    let per = |n: f64| n * 1000.0 / instructions;
    Some(format!(
        "ROOFLINE cycles={cycles:.0} instructions={instructions:.0} ipc={:.2} cache_mpki={:.2} branch_mpki={:.2} dtlb_mpki={:.2}",
        instructions / cycles,
        per(cache?),
        per(branch?),
        per(tlb?)
    ))
}

fn text(file: &Path) -> String {
    let raw = fs::read(file).unwrap_or_default();
    String::from_utf8_lossy(&raw).replace(['\r', '\0'], "")
}

fn run(command: &mut Command) -> Result<Vec<u8>, String> {
    let program = command.get_program().to_string_lossy().into_owned();
    let ended = command.stdin(Stdio::null()).output();
    let ended = ended.map_err(|e| format!("cannot run {program}: {e}"))?;
    if ended.status.success() {
        return Ok(ended.stdout);
    }
    let why = String::from_utf8_lossy(&ended.stderr).trim_end().to_string();
    Err(format!("{program} failed: {why}"))
}

struct Guest(Child);

impl Guest {
    fn gone(&mut self) -> bool {
        !matches!(self.0.try_wait(), Ok(None))
    }

    fn end(&mut self) {
        if !self.gone() {
            let _ = Command::new("kill").arg(self.0.id().to_string()).status();
        }
        let _ = self.0.wait();
    }
}

impl Drop for Guest {
    fn drop(&mut self) {
        self.end();
    }
}

struct Perf(Child);

impl Perf {
    fn start(args: &[&str], to: Stdio) -> Result<Perf, String> {
        let mut perf = Command::new("sudo");
        perf.args(["-n", "perf"]).args(args);
        perf.stdin(Stdio::null()).stdout(to).stderr(Stdio::null());
        perf.spawn().map(Perf).map_err(|e| format!("cannot start perf: {e}"))
    }

    fn stop(mut self) {
        let id = self.0.id();
        let children = fs::read_to_string(format!("/proc/{id}/task/{id}/children")).unwrap_or_default();
        let named = |pid: &&str| fs::read_to_string(format!("/proc/{pid}/comm")).is_ok_and(|c| c.trim_end() == "perf");
        let own = id.to_string();
        let perf = children.split_whitespace().find(named).unwrap_or(&own);
        let _ = Command::new("sudo")
            .args(["-n", "kill", "-INT", perf])
            .stderr(Stdio::null())
            .status();
        let _ = self.0.wait();
    }
}

struct Profile {
    a: Asked,
    builds: Builds,
    out: PathBuf,
    times: String,
}

impl Profile {
    fn file(&self, name: &str) -> PathBuf {
        self.out.join(name)
    }

    fn with_kernel(&self, function: &str) -> String {
        self.a.kernel.as_ref().map_or(function.to_string(), |dir| {
            let quoted = dir.display().to_string().replace('\'', "'\\''");
            format!("SRC[kernel]='{quoted}'; {function}")
        })
    }

    fn image(&self, builder: &str, cmdline: &str) -> Result<PathBuf, Stop> {
        self.builds
            .image(&self.with_kernel(builder), ["amd64", cmdline, "init"], "image", "")
    }

    fn artifacts(&self) -> Result<PathBuf, Stop> {
        let dir = self.builds.ask(&self.with_kernel("art_dir"), &["amd64"], "");
        dir.map(PathBuf::from)
            .map_err(|_| Stop::Because("no directory of built images".into()))
    }

    fn seen(&self, is: impl Fn(&str) -> bool) -> bool {
        text(&self.file("serial")).lines().any(is)
    }

    fn until(&self, guest: &mut Guest, mark: &str) -> bool {
        loop {
            let gone = guest.gone();
            if self.seen(|line| line.contains(mark)) {
                return true;
            }
            if gone {
                return false;
            }
            thread::sleep(LOOK);
        }
    }

    fn start(&self) -> Result<Guest, Stop> {
        let (image, cpus) = match self.a.what {
            What::Kernel => (
                self.image("build_image", &format!("bench={}:{}", self.a.mode, self.times))?,
                "1",
            ),
            What::Blocks => (self.image("build_system_image", "checks=block off=netd bench")?, "2"),
            What::Files(which) => {
                let cmdline = format!("checks=fsbench off=netd bench fsbench.profile={which}");
                (self.image("build_system_image", &cmdline)?, "2")
            }
        };
        let ready = self.file("ready");
        let mut qemu = dying("TERM", self.builds.workshop.os.join("tools/qemu.sh"));
        qemu.arg("--image").arg(image);
        qemu.arg("--serial").arg(self.file("serial"));
        qemu.args(["--timeout", "600", "--smp", cpus]);
        qemu.arg("--ready").arg(&ready);
        let pinned = self.builds.ask("fastest_cpus", &[cpus], "").unwrap_or_default();
        if !pinned.is_empty() {
            qemu.args(["--pin", &pinned]);
        }
        match self.a.what {
            What::Kernel => {}
            What::Blocks => {
                qemu.args(["--disk-props", "event_idx=off"]);
            }
            What::Files(_) => {
                let disk = self.file("fs.disk");
                let _ = fs::remove_file(&disk);
                let gptdisk = self.builds.host_tool("gptdisk")?;
                run(Command::new(gptdisk).arg(&disk).args(["data", "256"]))?;
                qemu.arg("--disk").arg(disk);
            }
        }
        let log = self.file("qemu.log");
        let to = File::create(&log).and_then(|to| Ok((to.try_clone()?, to)));
        let (err, to) = to.map_err(|e| format!("cannot write {}: {e}", log.display()))?;
        qemu.env("SILICA_REQUIRE_KVM", "1")
            .stdin(Stdio::null())
            .stdout(to)
            .stderr(err);
        let qemu = qemu.spawn().map_err(|e| format!("cannot start qemu.sh: {e}"))?;
        Ok(Guest(qemu))
    }

    fn pid(&self, guest: &mut Guest) -> Result<String, Stop> {
        let since = Instant::now();
        loop {
            let gone = guest.gone();
            let told = text(&self.file("ready"));
            if let Some(pid) = told.lines().find_map(|l| l.strip_prefix("pid=")) {
                return Ok(pid.into());
            }
            if gone || since.elapsed() > Duration::from_secs(60) {
                return stop(format!("QEMU did not start (log: {})", self.file("qemu.log").display()));
            }
            thread::sleep(LOOK);
        }
    }

    fn measure(&self) -> Result<(), Stop> {
        let data = self.file("perf.data").display().to_string();
        let csv = self.file("roofline.csv");
        let mut guest = self.start()?;
        let pid = self.pid(&mut guest)?;
        let events = EVENTS.map(|event| format!("{event}:G")).join(",");
        let cycles = if Path::new("/sys/devices/cpu_core").is_dir() {
            "cpu_core/cycles/G"
        } else {
            "cycles:G"
        };
        let (args, to): (Vec<&str>, Stdio) = if self.a.roofline {
            let to = File::create(&csv).map_err(|e| format!("cannot write {}: {e}", csv.display()))?;
            let args = vec!["stat", "-x,", "-e", &events, "-p", &pid, "-o", "/dev/stdout"];
            (args, to.into())
        } else {
            let args = vec!["record", "-q", "-e", cycles, "-c", PERIOD, "-p", &pid, "-o", &data];
            (args, Stdio::null())
        };
        let marks = match self.a.what {
            What::Kernel => None,
            What::Blocks => Some(("block_many_pages PASS", "BENCH blk_read4k_qd1 ")),
            What::Files(_) => Some(("fsbench: profile start", "fsbench: profile end")),
        };
        match marks {
            None => drop(Perf::start(&args, to)?.0.wait()),
            Some((from, till)) => {
                if self.until(&mut guest, from) {
                    let perf = Perf::start(&args, to)?;
                    self.until(&mut guest, till);
                    perf.stop();
                }
            }
        }
        let _ = guest.0.wait();
        Ok(())
    }

    fn samples(&self) -> Result<Counts, Stop> {
        let data = self.file("perf.data");
        let mut perf = Command::new("sudo");
        perf.args(["-n", "perf", "script", "-f", "-i"]).arg(&data).arg("-D");
        perf.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut perf = perf.spawn().map_err(|e| format!("cannot start perf: {e}"))?;
        let mut counts = Counts::new();
        if let Some(from) = perf.stdout.take() {
            for line in BufReader::new(from).split(b'\n').map_while(Result::ok) {
                if let Some(at) = sample(&String::from_utf8_lossy(&line)) {
                    *counts.entry(at).or_default() += 1;
                }
            }
        }
        let _ = perf.wait();
        let _ = Command::new("sudo").args(["-n", "rm", "-f"]).arg(&data).status();
        Ok(counts)
    }

    fn plugin(&self) -> Result<PathBuf, Stop> {
        let source = self.builds.workshop.os.join("tools/profile/insncount.c");
        let plugin = self.file("libinsncount.so");
        let changed = |file: &Path| fs::metadata(file).and_then(|m| m.modified()).ok();
        if changed(&plugin).is_some_and(|built| changed(&source).is_some_and(|s| s <= built)) {
            return Ok(plugin);
        }
        let missing = "the QEMU plugin header or glib is missing";
        let glib = run(Command::new("pkg-config").args(["--cflags", "--libs", "glib-2.0"]))
            .map_err(|_| missing.to_string())?;
        let mut gcc = Command::new("gcc");
        gcc.args(["-O2", "-shared", "-fPIC", "-o"]).arg(&plugin).arg(&source);
        gcc.args(String::from_utf8_lossy(&glib).split_whitespace());
        run(&mut gcc).map_err(|e| format!("cannot build the plugin: {e}"))?;
        Ok(plugin)
    }

    fn emulate(&self) -> Result<Counts, Stop> {
        let plugin = self.plugin()?;
        let (Some(code), Some(vars)) = (firmware("amd64", true), firmware("amd64", false)) else {
            return stop("no amd64 UEFI firmware (run tools/init.sh)");
        };
        let image = match &self.a.image {
            Some(image) => image.clone(),
            None => self.image("build_image", &format!("bench={}:{}", self.a.mode, self.times))?,
        };
        let (own, serial, counts) = (self.file("vars.fd"), self.file("serial"), self.file("counts"));
        let log = self.file("qemu.log");
        for _ in 0..2 {
            for old in [&serial, &counts, &own] {
                let _ = fs::remove_file(old);
            }
            fs::copy(&vars, &own).map_err(|e| format!("cannot write {}: {e}", own.display()))?;
            let to = File::create(&log).and_then(|to| Ok((to.try_clone()?, to)));
            let (err, to) = to.map_err(|e| format!("cannot write {}: {e}", log.display()))?;
            let mut qemu = dying("KILL", QEMU);
            for args in [
                "-nodefaults -no-reboot -display none -machine q35 -cpu max".to_string(),
                "-accel tcg,one-insn-per-tb=on -icount shift=0,sleep=off -smp 2 -m 512".into(),
                "-device isa-debug-exit,iobase=0xf4,iosize=0x04".into(),
            ] {
                qemu.args(args.split(' '));
            }
            for (flag, value) in [
                ("-serial", format!("file:{}", serial.display())),
                (
                    "-plugin",
                    format!("{},out={},cpu=0", plugin.display(), counts.display()),
                ),
                (
                    "-drive",
                    format!("if=pflash,format=raw,readonly=on,file={}", code.display()),
                ),
                ("-drive", format!("if=pflash,format=raw,file={}", own.display())),
                (
                    "-drive",
                    format!("format=raw,file={},if=virtio,snapshot=on", image.display()),
                ),
            ] {
                qemu.args([flag, &value]);
            }
            qemu.stdin(Stdio::null()).stdout(to).stderr(err);
            let mut guest = Guest(qemu.spawn().map_err(|e| format!("cannot start {QEMU}: {e}"))?);
            let since = Instant::now();
            let mut started = false;
            while !guest.gone() {
                started = started || self.seen(|line| line.contains("BdsDxe: starting"));
                if !started && since.elapsed() > FIRMWARE {
                    break;
                }
                if since.elapsed() > LONGEST {
                    return stop(format!("the benchmark ran for {} s", LONGEST.as_secs()));
                }
                thread::sleep(LOOK);
            }
            if guest.gone() {
                return Ok(counted(&text(&counts)));
            }
            guest.end();
            let waited = FIRMWARE.as_secs();
            eprintln!("profile: the firmware stalled for {waited} s before starting the loader");
        }
        stop("the firmware stalled twice before starting the loader")
    }

    fn lines(&self, elf: &Path, at: &[u64]) -> Result<Vec<String>, Stop> {
        let asked = self.file("addresses");
        let mut text = String::new();
        for at in at {
            let _ = writeln!(text, "{at:#x}");
        }
        let from = fs::write(&asked, text).and_then(|()| File::open(&asked));
        let from = from.map_err(|e| format!("cannot write {}: {e}", asked.display()))?;
        let told = Command::new("addr2line")
            .args(["-C", "-e"])
            .arg(elf)
            .stdin(from)
            .output();
        let told = told.map_err(|e| format!("cannot run addr2line: {e}"))?;
        let told = String::from_utf8_lossy(&told.stdout).into_owned();
        let place = |line: &str| line.split(" (discriminator").next().unwrap_or_default().to_string();
        let places: Vec<String> = told.lines().map(place).collect();
        if places.len() == at.len() {
            return Ok(places);
        }
        stop(format!("addr2line answered {} of {} addresses", places.len(), at.len()))
    }

    fn users(&self, counts: &Counts, totals: &mut HashMap<String, u64>) -> Result<(), Stop> {
        let user: Counts = counts
            .iter()
            .filter(|(at, _)| !in_kernel(**at))
            .map(|(at, n)| (*at, *n))
            .collect();
        match self.a.what {
            What::Kernel => {}
            What::Blocks => *totals.entry("<user>".into()).or_default() += user.values().sum::<u64>(),
            What::Files(_) => {
                let built = self.artifacts()?.join("system");
                let mut symbols = Symbols(Vec::new());
                for program in ["fsd", "fsbench"] {
                    let elf = built.join(format!("{program}.elf"));
                    symbols.0.extend(Symbols::read(&elf, &format!("{program}:"))?.0);
                }
                symbols.0.sort();
                let mut addresses = String::new();
                for (at, n) in listed(&user) {
                    let _ = writeln!(addresses, "{n:7} {at:x}");
                    *totals.entry(symbols.name(at).unwrap_or("user:??").into()).or_default() += n;
                }
                let file = self.file("uaddrs");
                fs::write(&file, addresses).map_err(|e| format!("cannot write {}: {e}", file.display()))?;
            }
        }
        Ok(())
    }

    fn report(&self, counts: &Counts, slide: u64) -> Done {
        let elf = self.artifacts()?.join("kernel.elf");
        let kernel: Vec<(u64, u64)> = listed(counts).into_iter().filter(|(at, _)| in_kernel(*at)).collect();
        let linked: Vec<u64> = kernel
            .iter()
            .map(|(at, _)| (at & LOW).wrapping_sub(slide) & LOW | !LOW)
            .collect();
        let names: Vec<String> = if self.a.lines {
            self.lines(&elf, &linked)?
        } else {
            let symbols = Symbols::read(&elf, "")?;
            linked
                .iter()
                .map(|at| symbols.name(*at).unwrap_or("??").to_string())
                .collect()
        };
        let mut totals: HashMap<String, u64> = HashMap::new();
        for (name, (_, n)) in names.into_iter().zip(&kernel) {
            *totals.entry(name).or_default() += n;
        }
        if self.a.kvm {
            self.users(counts, &mut totals)?;
        }
        let all: u64 = totals.values().sum();
        let mut most: Vec<(String, u64)> = totals.into_iter().filter(|(_, n)| *n > 0).collect();
        most.sort_by(|(a, x), (b, y)| y.cmp(x).then_with(|| a.cmp(b)));
        let shown = |n: u64| if self.a.kvm { n * 1000 >= all } else { n >= self.a.per };
        for (name, n) in most.iter().filter(|(_, n)| shown(*n)).take(self.a.top) {
            if self.a.kvm {
                println!("{:.1} {name}", 100.0 * *n as f64 / all as f64);
            } else {
                println!("{} {name}", n / self.a.per);
            }
        }
        println!("TOTAL {}", if self.a.kvm { all } else { all / self.a.per });
        Ok(())
    }
}

fn slide(serial: &str) -> Option<u64> {
    let (_, after) = serial.split_once("kernel slide 0x")?;
    let end = after.find(|c: char| !c.is_ascii_hexdigit()).unwrap_or(after.len());
    u64::from_str_radix(&after[..end], 16).ok()
}

fn results(serial: &str) -> Vec<(usize, &str)> {
    let mut seen: HashMap<&str, usize> = HashMap::new();
    for line in serial
        .lines()
        .filter(|l| l.starts_with("BENCH ") && !l.contains("DONE"))
    {
        *seen.entry(line).or_default() += 1;
    }
    let mut most: Vec<(usize, &str)> = seen.into_iter().map(|(line, n)| (n, line)).collect();
    most.sort_by(|a, b| b.cmp(a));
    most.truncate(5);
    most
}

pub fn profile(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    shell::contain(&workshop, "profile", args)?;
    let a = options(args)?;
    for needed in [QEMU, "addr2line", "nm", "setpriv"] {
        if !on_path(needed) {
            return stop(format!("{needed} is not installed"));
        }
    }
    if a.kvm {
        if !on_path("perf") {
            return stop("perf is not installed");
        }
        if !has_kvm() {
            return stop("KVM is not available");
        }
        if run(Command::new("sudo").args(["-n", "true"])).is_err() {
            return stop("--kvm needs passwordless sudo for perf (guest samples are privileged)");
        }
    }
    let dirs = workshop.out()?;
    let out = a.out.clone().unwrap_or_else(|| dirs.dir.join("profile"));
    let made = fs::create_dir_all(&out).and_then(|()| fs::canonicalize(&out));
    let out = made.map_err(|e| format!("cannot make {}: {e}", out.display()))?;
    for old in ["serial", "counts", "ready", "roofline.csv"] {
        let _ = fs::remove_file(out.join(old));
    }
    let run = runs::start(&dirs.dir.join("runs"), "profile")?;
    let tool = "profile";
    let builds = Builds { tool, workshop, run };
    let times = a.times.clone().unwrap_or(if a.kvm { "300" } else { "1" }.into());
    let p = Profile { a, builds, out, times };
    if p.a.kvm {
        p.measure()?;
    }
    let shown = p.file("serial").display().to_string();
    if p.a.roofline {
        let serial = text(&p.file("serial"));
        serial
            .lines()
            .filter(|l| l.starts_with("BENCH "))
            .for_each(|l| println!("{l}"));
        let csv = p.file("roofline.csv");
        let Some(line) = roofline(&text(&csv)) else {
            return stop(format!("incomplete guest PMU counters (see {})", csv.display()));
        };
        println!("{line}");
        return Ok(());
    }
    let counts = if p.a.kvm { p.samples()? } else { p.emulate()? };
    let serial = text(&p.file("serial"));
    if !serial.lines().any(|l| l == "BENCH DONE") {
        return stop(format!("the benchmark did not finish (serial: {shown})"));
    }
    let Some(slide) = slide(&serial) else {
        return stop(format!("no kernel slide in the serial log {shown}"));
    };
    if !counts.keys().any(|at| in_kernel(*at)) {
        return stop(format!("nothing was counted (see {})", p.file("qemu.log").display()));
    }
    if p.a.count {
        println!("COUNT {}", counts.values().sum::<u64>());
        return Ok(());
    }
    for (n, line) in results(&serial) {
        println!("{n:7} {line}");
    }
    p.report(&counts, slide)
}

#[cfg(test)]
mod tests {
    use super::{Symbols, counted, results, roofline, sample, slide};

    #[test]
    fn a_sample_is_read_from_perfs_dump() {
        let line = "1 2 0x7f [0x28]: PERF_RECORD_SAMPLE(IP, 0x4005): 12/34: 0xffffffff80012340 period: 10007 addr: 0";
        assert_eq!(sample(line), Some(0xffff_ffff_8001_2340));
        assert_eq!(sample("PERF_RECORD_MMAP 0: 0x10 period"), None);
    }

    #[test]
    fn an_address_belongs_to_the_last_symbol_before_it() {
        let nm = "0010 t first one\n0010 T same\n0018 D data\n0020 W last\nU gone\n";
        let symbols = Symbols::of(nm, "p:");
        let names = [0x0f, 0x10, 0x1f, 0x20, 0xffff].map(|at| symbols.name(at));
        assert_eq!(
            names,
            [None, Some("p:same"), Some("p:same"), Some("p:last"), Some("p:last")]
        );
        assert_eq!(symbols.0[0].1, "p:first_one");
    }

    #[test]
    fn counters_of_both_kinds_of_core_are_added() {
        let one =
            |event: &str, n: u64| format!("{n},,cpu_core/{event}/G,1,100.00,,\n{n},,cpu_atom/{event}/G,1,100.00,,\n");
        let csv = [
            ("cycles", 1000),
            ("instructions", 2000),
            ("cache-misses", 4),
            ("branch-misses", 6),
        ];
        let csv: String = csv.iter().map(|(event, n)| one(event, *n)).collect();
        assert_eq!(roofline(&csv), None);
        let line = roofline(&format!(
            "# started\n{csv}8,,dTLB-load-misses:G,1\n<not counted>,,x,0\n"
        ));
        let want = "ROOFLINE cycles=2000 instructions=4000 ipc=2.00 cache_mpki=2.00 branch_mpki=3.00 dtlb_mpki=2.00";
        assert_eq!(line.as_deref(), Some(want));
        assert_eq!(roofline("0,,cycles:G,1\n"), None);
    }

    #[test]
    fn counts_the_slide_and_results_are_read() {
        let counts = counted("ffffffff80000010 3\nffffffff80000010 4\nbad\n");
        assert_eq!(counts.get(&0xffff_ffff_8000_0010), Some(&7));
        assert_eq!(
            slide("a\nclock 1 Hz, kernel slide 0x1f400000\nkernel slide 0x2"),
            Some(0x1f40_0000)
        );
        assert_eq!(slide("no"), None);
        let serial = "BENCH a 1\nBENCH b 2\nBENCH a 1\nBENCH DONE\nx BENCH\n";
        assert_eq!(results(serial), [(2, "BENCH a 1"), (1, "BENCH b 2")]);
    }
}
