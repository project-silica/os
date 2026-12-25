use crate::files::{entries, name};
use crate::gc::{older, open_up};
use crate::machine::{self, Asked, RESETS, Rule};
use crate::workshop::Workshop;
use crate::{Done, Stop, monitor, shell, stop};
use std::collections::{BTreeMap, HashMap};
use std::env;
use std::ffi::OsStr;
use std::fmt::Write as _;
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, symlink};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const LOOK: Duration = Duration::from_millis(20);
const READ: Duration = Duration::from_millis(100);
const OLD_RUN: u64 = 6 * 60 * 60;
const LOADER: [&str; 4] = ["BdsDxe: starting", "Booting", "silica:", "ERROR: loader"];

fn number(text: &str) -> Result<u64, Stop> {
    let digits = !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit());
    match text.parse() {
        Ok(n) if digits => Ok(n),
        _ => stop(format!("not a number: {text}")),
    }
}

fn rule(text: &str) -> Rule {
    let (seen, then) = text.split_once('=').unwrap_or((text, text));
    Rule {
        seen: seen.into(),
        then: then.into(),
    }
}

fn options(args: &[String], here: &Path) -> Result<Asked, Stop> {
    let mut a = Asked {
        arch: "amd64".into(),
        timeout: 60,
        shot_after: 5,
        smp: 1,
        mem: 256,
        nic: "virtio".into(),
        iommu: Some("default".into()),
        display: "none".into(),
        ..Asked::default()
    };
    let (mut image, mut numbers) = (None, BTreeMap::new());
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        match flag.as_str() {
            "--qmp" => a.qmp = true,
            "--el2" => a.el2 = true,
            "--plic" => a.plic = true,
            "--no-iommu" => a.iommu = None,
            "--memfd-share" => a.shared = true,
            "--no-exit-device" => a.no_exit_device = true,
            "--reboot" => a.reboot = true,
            "--no-rng" => a.no_rng = true,
            _ => {
                let value = args.next().map(String::as_str);
                let Some(known) = with_value(&mut a, flag, value, here, &mut image, &mut numbers)? else {
                    return stop(format!("unknown argument {flag}"));
                };
                if !known {
                    return stop(format!("{flag} needs a value"));
                }
            }
        }
    }
    let Some(image) = image else {
        return stop("--image is required");
    };
    if a.qmp && a.ready.is_none() {
        return stop("--qmp requires --ready");
    }
    a.image = image;
    if !a.image.is_file() {
        return stop(format!("image {} not found", a.image.display()));
    }
    for (flag, text) in numbers {
        let n = number(&text)?;
        match flag {
            "--timeout" => a.timeout = n,
            "--quiet" => a.quiet = n,
            "--screendump-after" => a.shot_after = n,
            "--smp" => a.smp = n,
            _ => a.mem = n,
        }
    }
    if a.timeout == 0 || a.smp == 0 || a.mem == 0 {
        return stop("--timeout, --smp and --mem must be at least 1");
    }
    if a.emulator.is_some() && a.pin.is_none() {
        return stop("--emulator needs --pin");
    }
    if let Some((_, lost)) = a.drives.iter().find(|(_, file)| !file.is_file()) {
        return stop(format!("--drive: image {} not found", lost.display()));
    }
    Ok(a)
}

fn with_value(
    a: &mut Asked,
    flag: &str,
    value: Option<&str>,
    here: &Path,
    image: &mut Option<PathBuf>,
    numbers: &mut BTreeMap<&'static str, String>,
) -> Result<Option<bool>, Stop> {
    let text = value.unwrap_or_default();
    let some = (!text.is_empty()).then(|| text.to_string());
    let file = (!text.is_empty()).then(|| here.join(text));
    let mut device = |kind: &str| a.devices.extend([kind.to_string(), text.to_string()]);
    match flag {
        "--arch" => a.arch = text.into(),
        "--image" => *image = file,
        "--serial" => a.serial = file,
        "--stamp" => a.stamp = file,
        "--ready" => a.ready = file,
        "--screendump" => a.shot = file,
        "--console-port" => a.port = file,
        "--vars" => a.vars = file,
        "--tpm" => a.tpm = file,
        "--disk" => a.disk = file,
        "--hotplug" => a.hotplug = file,
        "--nvme" => a.nvme = file,
        "--nvme-disk" => (a.nvme, a.nvme_kept) = (file, true),
        "--nvme-props" => a.nvme_props = some,
        "--nvme-ns" => a.nvme_ns.push(text.into()),
        "--drive" => match text.split_once('=') {
            Some((id, image)) if !id.is_empty() && !image.is_empty() => {
                a.drives.push((id.into(), here.join(image)));
            }
            _ => return stop("--drive needs <id>=<disk image>"),
        },
        "--timeout" => drop(numbers.insert("--timeout", text.into())),
        "--quiet" => drop(numbers.insert("--quiet", text.into())),
        "--screendump-after" => drop(numbers.insert("--screendump-after", text.into())),
        "--smp" => drop(numbers.insert("--smp", text.into())),
        "--mem" => drop(numbers.insert("--mem", text.into())),
        "--maxcpus" => a.maxcpus = some,
        "--cpu" => a.cpu = some,
        "--iommu" => a.iommu = some,
        "--nic" => a.nic = text.into(),
        "--net" => a.net = some,
        "--capture" => a.capture = some,
        "--disk-props" => a.disk_props = some,
        "--pin" => a.pin = some,
        "--emulator" => a.emulator = some,
        "--display" => a.display = text.into(),
        "--vga" => a.vga = some,
        "--until" => a.until = some,
        "--on" => a.on.push(rule(text)),
        "--type" => a.typed.push(rule(text)),
        "--port-type" => a.port_typed.push(rule(text)),
        "--trace" => a.traced.push(text.into()),
        "--device" => device("-device"),
        "--object" => device("-object"),
        "--audiodev" => device("-audiodev"),
        "--vnc" => device("-vnc"),
        "--gpu-3d" => {
            let comma = if text.is_empty() { "" } else { "," };
            let gpu = "virtio-gpu-gl-pci,venus=on,blob=on,hostmem=256M,edid=on,disable-legacy=on,iommu_platform=on";
            a.devices.extend(["-device".into(), format!("{gpu}{comma}{text}")]);
            (a.gpu_3d, a.shared) = (true, true);
        }
        _ => return Ok(None),
    }
    Ok(Some(value.is_some()))
}

fn told<T>(what: &str, path: &Path, done: std::io::Result<T>) -> Result<T, Stop> {
    done.map_err(|e| Stop::Because(format!("{what} {}: {e}", path.display())))
}

pub fn on_path(program: &str) -> bool {
    let path = env::var_os("PATH").unwrap_or_default();
    env::split_paths(&path).any(|dir| dir.join(program).is_file())
}

pub fn new_run(runs: &Path, tool: &str) -> Result<PathBuf, Stop> {
    for run in entries(runs).iter().filter(|run| older(run, OLD_RUN)) {
        open_up(run);
        let _ = fs::remove_dir_all(run);
    }
    let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let run = runs.join(format!("{tool}.{}.{}", since.as_micros(), std::process::id()));
    told("cannot create a run", &run, fs::create_dir(&run))?;
    Ok(run)
}

pub fn dying(signal: &str, program: impl AsRef<OsStr>) -> Command {
    let mut command = Command::new("setpriv");
    command.args(["--pdeathsig", signal]).arg(program);
    command
}

struct Running(Child);

impl Running {
    fn end(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        self.end();
    }
}

fn start_tpm(state: &Path, run: &Path) -> Result<Running, Stop> {
    if !on_path("swtpm") {
        return stop("swtpm is not installed (run tools/init.sh)");
    }
    told("cannot make the TPM's directory", state, fs::create_dir_all(state))?;
    let log = run.join("swtpm.out");
    let out = told("cannot write", &log, File::create(&log))?;
    let err = told("cannot write", &log, out.try_clone())?;
    let mut tpm = dying("KILL", "swtpm");
    tpm.args(["socket", "--tpm2", "--tpmstate"])
        .arg(format!("dir={}", state.display()))
        .args(["--ctrl", "type=unixio,path=tpm.sock", "--terminate"]);
    let tpm = tpm
        .current_dir(run)
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(err)
        .spawn();
    let tpm = Running(told("cannot start", Path::new("swtpm"), tpm)?);
    let since = Instant::now();
    while since.elapsed() < Duration::from_secs(5) {
        if fs::metadata(run.join("tpm.sock")).is_ok_and(|m| m.file_type().is_socket()) {
            return Ok(tpm);
        }
        thread::sleep(LOOK);
    }
    let said = read(&log);
    let said: Vec<&str> = said.lines().take(3).collect();
    stop(format!("swtpm did not start: {}", said.join("\n")))
}

fn read(file: &Path) -> String {
    String::from_utf8_lossy(&fs::read(file).unwrap_or_default()).into_owned()
}

fn matches(pattern: &str, text: &[u8]) -> bool {
    let grep = Command::new("grep")
        .args(["-aqE", "--", pattern])
        .stdin(Stdio::piped())
        .spawn();
    let Ok(mut grep) = grep else { return false };
    if let Some(mut input) = grep.stdin.take() {
        let _ = input.write_all(text);
    }
    grep.wait().is_ok_and(|s| s.success())
}

fn now() -> String {
    let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    format!("{}.{:06}", since.as_secs(), since.subsec_micros())
}

fn record(mut from: ChildStdout, mut raw: File, mut times: File) -> std::io::Result<()> {
    let (mut part, mut line) = ([0; 65536], Vec::new());
    let mut tell = |line: &mut Vec<u8>| {
        line.retain(|b| *b != 0);
        let mut row = format!("{} ", now()).into_bytes();
        row.append(line);
        row.push(b'\n');
        times.write_all(&row)
    };
    loop {
        let n = match from.read(&mut part) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        raw.write_all(&part[..n])?;
        for piece in part[..n].split_inclusive(|b| *b == b'\n') {
            line.extend_from_slice(piece);
            if line.last() == Some(&b'\n') {
                line.pop();
                tell(&mut line)?;
            }
        }
    }
    if line.is_empty() { Ok(()) } else { tell(&mut line) }
}

struct Pinned {
    cpus: Vec<String>,
    io: String,
    net: String,
    others: String,
}

fn pinned(pin: &str, emulator: &str) -> Result<Pinned, Stop> {
    let mut parts = emulator.splitn(3, ',').filter(|p| !p.is_empty()).map(String::from);
    let io = parts.next().unwrap_or_default();
    let net = parts.next().unwrap_or_else(|| io.clone());
    let others = parts.next().unwrap_or_else(|| emulator.into());
    let cpus: Vec<String> = pin.split(',').map(String::from).collect();
    for group in cpus.iter().chain([&io, &net, &others]) {
        let tried = Command::new("taskset")
            .args(["-c", group, "true"])
            .stderr(Stdio::null())
            .status();
        if !tried.is_ok_and(|s| s.success()) {
            return stop(format!("unavailable CPU assignment '{group}'"));
        }
    }
    Ok(Pinned { cpus, io, net, others })
}

fn processor(thread: &str) -> Option<usize> {
    let (n, kind) = thread.strip_prefix("CPU ")?.split_once('/')?;
    ["KVM", "TCG"].contains(&kind).then(|| n.parse().ok())?
}

impl Pinned {
    fn place(&self, thread: &str) -> &str {
        match processor(thread) {
            Some(n) => &self.cpus[n % self.cpus.len()],
            None if thread.starts_with("IO ") => &self.io,
            None if thread.starts_with("vhost-") => &self.net,
            None => &self.others,
        }
    }

    fn keep(&self, pid: u32) {
        let mut placed: HashMap<String, String> = HashMap::new();
        let move_to = |cpus: &str, thread: &str| {
            let moved = Command::new("taskset")
                .args(["-p", "-c", cpus, thread])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            moved.is_ok_and(|s| s.success())
        };
        if let Ok(me) = fs::read_link("/proc/thread-self") {
            move_to(&self.others, &name(&me));
        }
        let tasks = PathBuf::from(format!("/proc/{pid}/task"));
        let mut round = 0;
        while tasks.exists() {
            for task in entries(&tasks) {
                let Ok(comm) = fs::read_to_string(task.join("comm")) else {
                    continue;
                };
                let (thread, to) = (name(&task), self.place(comm.trim_end_matches('\n')));
                if placed.get(&thread).is_none_or(|at| at != to) && move_to(to, &thread) {
                    placed.insert(thread, to.into());
                }
            }
            round += 1;
            thread::sleep(Duration::from_millis(if round < 100 { 20 } else { 200 }));
        }
    }
}

struct Port {
    input: PathBuf,
    copied: Receiver<()>,
}

fn port(to: &Path, run: &Path) -> Result<Port, Stop> {
    let [input, output] = ["cport.in", "cport.out"].map(|p| run.join(p));
    let made = Command::new("mkfifo").args([&input, &output]).status();
    if !made.is_ok_and(|s| s.success()) {
        return stop("cannot make the console port's pipes");
    }
    let mut copy = told("cannot write", to, File::create(to))?;
    let (done, copied) = mpsc::channel();
    thread::spawn(move || {
        if let Ok(mut output) = File::open(output) {
            let _ = std::io::copy(&mut output, &mut copy);
        }
        let _ = done.send(());
    });
    Ok(Port { input, copied })
}

fn unescaped(text: &str) -> String {
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let meant = chars.peek().and_then(|next| match next {
            'n' => Some('\n'),
            'r' => Some('\r'),
            't' => Some('\t'),
            '\\' => Some('\\'),
            _ => None,
        });
        match meant {
            Some(meant) if c == '\\' => {
                chars.next();
                out.push(meant);
            }
            _ => out.push(c),
        }
    }
    out
}

fn stop_told() -> (Sender<()>, Receiver<()>) {
    let (tell, told) = mpsc::channel();
    if let Some(pipe) = env::var_os("SILICA_STOP").filter(|p| !p.is_empty()) {
        let tell = tell.clone();
        if let Ok(mut held) = File::open(&pipe) {
            let _ = fs::remove_file(&pipe);
            thread::spawn(move || {
                let _ = held.read(&mut [0]);
                let _ = tell.send(());
            });
        }
    }
    (tell, told)
}

struct Serial {
    file: PathBuf,
    size: u64,
    raw: String,
}

impl Serial {
    fn grew(&mut self) -> Result<bool, Stop> {
        let size = fs::metadata(&self.file).map_or(0, |m| m.len());
        if size == self.size {
            return Ok(false);
        }
        let bytes = told("cannot read", &self.file, fs::read(&self.file))?;
        (self.size, self.raw) = (bytes.len() as u64, String::from_utf8_lossy(&bytes).into_owned());
        Ok(true)
    }

    fn has_loader(&self) -> bool {
        LOADER.iter().any(|said| self.raw.contains(said))
    }

    fn has_kernel(&self) -> bool {
        self.raw.lines().any(|l| l.starts_with("silica:"))
    }

    fn plain(&self) -> Vec<u8> {
        self.raw.bytes().filter(|b| ![b'\r', 0].contains(b)).collect()
    }

    fn beside(&self, end: &str) -> PathBuf {
        PathBuf::from(format!("{}.{end}", self.file.display()))
    }
}

enum End {
    Seen,
    Told,
    Silent,
    Late,
    Firmware,
    Exited(ExitStatus),
}

struct Stall {
    what: String,
    after: u64,
    place: &'static str,
    firmware: bool,
}

struct Guest<'a> {
    a: &'a Asked,
    run: PathBuf,
    serial: Serial,
    qemu: Running,
    stamper: Option<JoinHandle<std::io::Result<()>>>,
    port: Option<Port>,
    _tpm: Option<Running>,
    began: Instant,
    firmware: u64,
}

impl Guest<'_> {
    fn act(&mut self, left: &mut [Vec<Rule>; 3]) {
        let text = self.serial.plain();
        let mut due = left
            .each_mut()
            .map(|rules| rules.extract_if(.., |r| matches(&r.seen, &text)).collect::<Vec<_>>());
        for rule in due[0].drain(..) {
            let heard = monitor::say(&self.run, &rule.then, Duration::from_secs(1));
            let heard = heard.unwrap_or_else(|e| format!("{e}\n"));
            let log = OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.serial.beside("on"));
            if let Ok(mut log) = log {
                let _ = write!(log, ">>> {}\n{heard}", rule.then);
            }
        }
        for rule in due[1].drain(..) {
            if let Some(port) = &self.port {
                let _ = fs::write(&port.input, unescaped(&rule.then));
            }
        }
        for rule in due[2].drain(..) {
            let run = self.run.clone();
            thread::spawn(move || monitor::type_in(&run, &rule.then));
        }
    }

    fn watch(&mut self, told: &Receiver<()>) -> Result<End, Stop> {
        let a = self.a;
        let mut left = [a.on.clone(), a.port_typed.clone(), a.typed.clone()];
        let seconds = Duration::from_secs;
        let mut started: Option<Instant> = None;
        let mut spoke = Instant::now();
        let mut next = spoke;
        loop {
            let ended = ended(&mut self.qemu)?;
            let due = ended.is_some() || Instant::now() >= next;
            let grew = due && self.serial.grew()?;
            if due {
                next = Instant::now() + READ;
            }
            if grew {
                spoke = Instant::now();
            }
            if let Some(status) = ended {
                return Ok(End::Exited(status));
            }
            let first = started.is_none() && self.serial.has_loader();
            if first {
                started = Some(Instant::now());
            }
            if grew || first {
                self.act(&mut left);
                if a.until.as_ref().is_some_and(|u| matches(u, &self.serial.plain())) {
                    return Ok(End::Seen);
                }
            }
            match started {
                Some(at) if at.elapsed() >= seconds(a.timeout) => return Ok(End::Late),
                Some(at) if a.quiet > 0 && spoke.max(at).elapsed() >= seconds(a.quiet) => return Ok(End::Silent),
                None if self.began.elapsed() >= seconds(self.firmware) => return Ok(End::Firmware),
                _ => (),
            }
            if !matches!(told.recv_timeout(LOOK), Err(RecvTimeoutError::Timeout)) {
                return Ok(End::Told);
            }
        }
    }

    fn drain(&mut self) -> Result<(), Stop> {
        if let Some(port) = self.port.take() {
            let _ = port.copied.recv_timeout(Duration::from_millis(200));
        }
        match self.stamper.take().map(JoinHandle::join) {
            None | Some(Ok(Ok(()))) => Ok(()),
            _ => stop(format!("cannot record {}", self.serial.file.display())),
        }
    }

    fn keep_trace(&self) {
        if self.a.traced.is_empty() {
            return;
        }
        let log = read(&self.run.join(RESETS));
        let mut kept = String::new();
        for trace in &self.a.traced {
            for line in log.lines().filter(|l| l.starts_with(trace)) {
                let _ = writeln!(kept, "{line}");
            }
        }
        let _ = fs::write(self.serial.beside("trace"), kept);
    }

    fn examine(&self) {
        let pid = self.qemu.0.id();
        let mut stacks = String::new();
        for task in entries(Path::new(&format!("/proc/{pid}/task"))) {
            let [comm, stat, wait] = ["comm", "stat", "wchan"].map(|f| read(&task.join(f)));
            let state = stat
                .rsplit_once(") ")
                .and_then(|(_, after)| after.chars().next())
                .unwrap_or('?');
            let _ = writeln!(
                stacks,
                "{} {} {state} {wait}",
                name(&task),
                comm.trim_end().replace(' ', "_")
            );
        }
        if on_path("eu-stack") {
            let said = Command::new("timeout")
                .args(["20", "eu-stack", "-p", &pid.to_string()])
                .output();
            if let Ok(said) = said {
                stacks += &String::from_utf8_lossy(&said.stdout);
                stacks += &String::from_utf8_lossy(&said.stderr);
            }
        }
        let _ = fs::write(self.serial.beside("stacks"), stacks);
        if let Ok(heard) = monitor::examine(&self.run, self.a.arch == "amd64") {
            let _ = fs::write(self.serial.beside("monitor"), heard);
        }
    }

    fn stalled(&mut self, end: &End) -> Result<Stall, Stop> {
        let had_kernel = self.serial.has_kernel();
        self.examine();
        self.qemu.end();
        self.drain()?;
        self.serial.grew()?;
        let mut after = self.a.timeout;
        let (place, firmware) = if !self.serial.has_loader() {
            after = self.firmware;
            (" in the firmware: it never started the loader", true)
        } else if !self.serial.has_kernel() {
            (" before the kernel's first line", false)
        } else if !had_kernel {
            (
                " in the firmware's exit: the kernel started when the monitor looked",
                true,
            )
        } else {
            ("", false)
        };
        let what = match end {
            End::Silent => format!("no output for {}s{place}", self.a.quiet),
            _ => format!("timeout after {after}s{place}"),
        };
        Ok(Stall {
            what,
            after,
            place,
            firmware,
        })
    }

    fn why_exited(&self, status: ExitStatus) -> String {
        let code = match (status.code(), status.signal()) {
            (Some(code), _) if code != 1 && code & 1 == 1 => {
                return format!("guest exit code {} via debug-exit (exit status {code})", code >> 1);
            }
            (Some(code), _) => code,
            (None, signal) => 128 + signal.unwrap_or_default(),
        };
        let (resets, said) = (read(&self.run.join(RESETS)), read(&self.run.join("qemu.out")));
        let at: Vec<&str> = resets.lines().filter(|l| l.starts_with("RIP=")).collect();
        let last = at.len().saturating_sub(self.a.smp as usize);
        let mut places: BTreeMap<&str, u32> = BTreeMap::new();
        for line in &at[last..] {
            *places
                .entry(line.split_whitespace().next().unwrap_or_default())
                .or_default() += 1;
        }
        let places: Vec<String> = places.iter().map(|(at, n)| format!("{at} x{n}")).collect();
        let kept = self.serial.beside("stderr");
        let kept_at = if !said.is_empty() && fs::write(&kept, &said).is_ok() {
            format!(" (stderr: {})", kept.display())
        } else {
            String::new()
        };
        let asked = |l: &&str| {
            [
                "qemu_system_shutdown_request",
                "watchdog_perform_action",
                "tco_timer_expired",
            ]
            .iter()
            .any(|t| l.starts_with(t))
        };
        let mut stopped: Vec<&str> = resets.lines().filter(asked).take(3).collect();
        stopped.extend(resets.lines().rfind(|l| l.starts_with("runstate_set")));
        let mut stopped = stopped.join(" ");
        if stopped.contains("new_state 11 (shutdown)")
            && !stopped.contains("qemu_system_shutdown_request")
            && !said.contains("terminating on signal")
        {
            stopped += " (nothing asked it to stop and no signal came: the guest reset itself, a triple fault or a reset port)";
        }
        let tail: Vec<char> = said.chars().rev().take(200).collect();
        let tail: String = tail.iter().rev().map(|c| if *c == '\n' { ' ' } else { *c }).collect();
        let mut why = format!("qemu exited with status {code}, not through the debug-exit device: {tail}");
        if !stopped.is_empty() {
            let _ = write!(why, "[{stopped}] ");
        }
        if !places.is_empty() {
            let registers = self.run.join(RESETS);
            let _ = write!(
                why,
                "(the machine reset; processors at {}; registers: {})",
                places.join(" "),
                registers.display()
            );
        }
        why + &kept_at
    }
}

fn ended(qemu: &mut Running) -> Result<Option<ExitStatus>, Stop> {
    qemu.0
        .try_wait()
        .map_err(|e| Stop::Because(format!("cannot wait for QEMU: {e}")))
}

fn start(a: &Asked, run: PathBuf) -> Result<Guest<'_>, Stop> {
    let file = a.serial.clone().unwrap_or_default();
    let Some(code) = machine::firmware(&a.arch, true) else {
        return stop(format!("no UEFI firmware for {} (run tools/init.sh)", a.arch));
    };
    let Some(vars) = machine::firmware(&a.arch, false) else {
        return stop(format!("no UEFI variable store for {}", a.arch));
    };
    let own = run.join("vars.fd");
    match &a.vars {
        Some(kept) => {
            if !kept.is_file() {
                told("cannot make the variable store", kept, fs::copy(&vars, kept))?;
            }
            let kept = told("cannot find the variable store", kept, fs::canonicalize(kept))?;
            told("cannot link", &own, symlink(kept, &own))?;
        }
        None => drop(told("cannot make the variable store", &own, fs::copy(&vars, &own))?),
    }
    let machine = machine::build(a, &run, &file, &code)?;
    if !on_path(machine.program) {
        return stop(format!("{} is not installed (run tools/init.sh)", machine.program));
    }
    for (needed, wanted, why) in [
        ("setpriv", true, "the guest must die with its harness"),
        ("taskset", a.pin.is_some(), "--pin requires taskset"),
    ] {
        if wanted && !on_path(needed) {
            return stop(format!("{needed} (util-linux) is needed: {why}"));
        }
    }
    if a.tpm.is_some() && a.arch != "amd64" {
        return stop("--tpm: only amd64 machines have one here");
    }
    let pins = match (&a.pin, &a.emulator) {
        (Some(pin), Some(emulator)) => Some(pinned(pin, emulator)?),
        _ => None,
    };
    let raw = told("cannot write", &file, File::create(&file))?;
    drop(raw);
    let append = || told("cannot write", &file, OpenOptions::new().append(true).open(&file));
    let same = |other: &Path| match (fs::metadata(&file), fs::metadata(other)) {
        (Ok(one), Ok(other)) => (one.dev(), one.ino()) == (other.dev(), other.ino()),
        _ => false,
    };
    let times = match &a.stamp {
        Some(stamp) if same(stamp) => return stop("--serial and --stamp need different files"),
        Some(stamp) => {
            let mut times = told("cannot write", stamp, File::create(stamp))?;
            let start = format!("{} QEMU START\n", now());
            told("cannot write", stamp, times.write_all(start.as_bytes()))?;
            Some(times)
        }
        None => None,
    };
    let tpm = a.tpm.as_deref().map(|state| start_tpm(state, &run)).transpose()?;
    let port = match &a.port {
        Some(to) if !a.port_typed.is_empty() => Some(port(to, &run)?),
        _ => None,
    };
    let mut qemu = match (&pins, &a.pin) {
        (None, None) => dying("KILL", machine.program),
        (pins, pin) => {
            let cpus = pins.as_ref().map(|p| &p.others).or(pin.as_ref());
            let mut run = dying("KILL", "taskset");
            run.arg("-c").args(cpus).arg(machine.program);
            run
        }
    };
    let errors = run.join("qemu.out");
    qemu.args(&machine.args)
        .current_dir(&run)
        .env("TMPDIR", &run)
        .env_remove("SILICA_STOP")
        .stdin(Stdio::null())
        .stderr(told("cannot write", &errors, File::create(&errors))?);
    if times.is_some() {
        qemu.stdout(Stdio::piped());
    } else if a.arch == "riscv64" {
        qemu.stdout(append()?);
    }
    let mut qemu = Running(told("cannot start", Path::new(machine.program), qemu.spawn())?);
    let stamper = match (times, qemu.0.stdout.take()) {
        (Some(times), Some(from)) => {
            let raw = append()?;
            Some(thread::spawn(move || record(from, raw, times)))
        }
        _ => None,
    };
    let pid = qemu.0.id();
    if let Some(ready) = &a.ready {
        publish(ready, &run, pid, a.qmp)?;
    }
    if let Some(pins) = pins {
        thread::spawn(move || pins.keep(pid));
    }
    if let Some(shot) = &a.shot {
        told("cannot write", shot, File::create(shot))?;
        let (run, wait) = (run.clone(), Duration::from_secs(a.shot_after));
        let command = format!("screendump {}", shot.display());
        thread::spawn(move || {
            thread::sleep(wait);
            monitor::say(&run, &command, Duration::from_secs(5))
        });
    }
    let firmware = env::var("SILICA_FW_TIMEOUT").ok().and_then(|t| t.parse().ok());
    Ok(Guest {
        a,
        run,
        serial: Serial {
            file,
            size: 0,
            raw: String::new(),
        },
        qemu,
        stamper,
        port,
        _tpm: tpm,
        began: Instant::now(),
        firmware: firmware.unwrap_or(120),
    })
}

fn publish(ready: &Path, run: &Path, pid: u32, qmp: bool) -> Result<(), Stop> {
    let run = run.display();
    let mut text = format!("pid={pid}\nmonitor={run}/{}\n", machine::MONITOR);
    if qmp {
        let _ = writeln!(text, "qmp={run}/qmp.sock");
    }
    let stage = PathBuf::from(format!("{}.tmp", ready.display()));
    let written = fs::write(&stage, text).and_then(|()| fs::rename(&stage, ready));
    told("cannot publish", ready, written)
}

fn fail(a: &Asked, serial: &Path, why: &str) -> Stop {
    println!("ERROR: qemu: {}: {why} (serial: {})", a.arch, serial.display());
    Stop::Failed
}

pub fn run(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    shell::contain(&workshop, "qemu", args)?;
    let out = workshop.out()?;
    let here = env::current_dir().map_err(|e| format!("no current directory: {e}"))?;
    let mut a = options(args, &here)?;
    let (_held, told) = stop_told();
    let mut again = !env::var_os("SILICA_FW_RETRIED").is_some_and(|v| !v.is_empty());
    let stamped = env::var_os("SILICA_STAMP").is_some_and(|v| !v.is_empty());
    loop {
        let run = new_run(&out.dir.join("runs"), "qemu")?;
        let serial = a
            .serial
            .get_or_insert_with(|| run.join("serial.log"))
            .display()
            .to_string();
        if stamped {
            a.stamp.get_or_insert_with(|| PathBuf::from(format!("{serial}.stamps")));
        }
        let mut guest = start(&a, run)?;
        let end = guest.watch(&told)?;
        let file = guest.serial.file.clone();
        let status = match end {
            End::Told => {
                guest.qemu.end();
                guest.drain()?;
                return Err(Stop::Told(143));
            }
            End::Seen => {
                guest.qemu.end();
                guest.drain()?;
                guest.keep_trace();
                return Ok(());
            }
            End::Late | End::Silent | End::Firmware => {
                let stall = guest.stalled(&end)?;
                if stall.firmware && again {
                    let (arch, after, place) = (&a.arch, stall.after, stall.place);
                    println!("qemu: {arch}: stalled for {after}s{place}; booting once more");
                    again = false;
                    continue;
                }
                let _ = fail(&a, &file, &stall.what);
                return Err(Stop::Told(124));
            }
            End::Exited(status) => status,
        };
        guest.keep_trace();
        guest.drain()?;
        let code = status.code();
        if a.no_exit_device && code == Some(0) {
            return Ok(());
        }
        if code != Some(33) {
            return Err(fail(&a, &file, &guest.why_exited(status)));
        }
        let taken = |shot: &PathBuf| fs::metadata(shot).is_ok_and(|m| m.len() > 0);
        return match a.shot.as_ref().filter(|s| !taken(s)) {
            None => Ok(()),
            Some(shot) => {
                let why = format!(
                    "screendump {} was not taken (guest exited before {}s or the monitor failed)",
                    shot.display(),
                    a.shot_after
                );
                Err(fail(&a, &file, &why))
            }
        };
    }
}
