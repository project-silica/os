use crate::builds::{Builds, machine_key};
use crate::workshop::Workshop;
use crate::{runs, shell};
use devtools::files::{Scratch, entries};
use devtools::{Done, Stop, stop};
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const IDLE_HELD: u64 = 192 << 20;
const SLACK: u64 = 1 << 20;
const LOOK: Duration = Duration::from_millis(100);
const LISTENING: &str = "httpd: listening on port 80";
const CRASHES: [&str; 3] = ["PANIC:", "ERROR: httpd:", "AUDIT: init crash service=httpd "];
const USAGE: &str = "usage: soak.sh [--seconds N | --hours N] [--arch amd64]";

struct Asked {
    seconds: u64,
    arch: String,
}

fn options(args: &[String]) -> Result<Option<Asked>, Stop> {
    let mut a = Asked {
        seconds: 60,
        arch: "amd64".into(),
    };
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        if ["-h", "--help"].contains(&flag.as_str()) {
            return Ok(None);
        }
        if !["--seconds", "--hours", "--arch"].contains(&flag.as_str()) {
            return stop(format!("unknown option: {flag}"));
        }
        let Some(value) = args.next() else {
            return stop(format!("{flag} needs a value"));
        };
        if flag == "--arch" {
            a.arch = value.clone();
            continue;
        }
        let unit = if flag == "--hours" { 3600 } else { 1 };
        match value.parse::<u64>().ok().and_then(|n| n.checked_mul(unit)) {
            Some(n) if n > 0 => a.seconds = n,
            _ => return stop(format!("{flag} needs a whole number above 0, not {value}")),
        }
    }
    Ok(Some(a))
}

fn counter(status: &str, name: &str) -> Option<u64> {
    let (_, after) = status.split_once(&format!("\"{name}\":"))?;
    let digits: String = after.trim_start().chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok()
}

#[derive(Clone, Copy)]
struct Memory {
    held: u64,
    free: u64,
}

fn memory(status: &str) -> Result<Memory, String> {
    match (counter(status, "memory_held"), counter(status, "memory_free")) {
        (Some(held), Some(free)) => Ok(Memory { held, free }),
        _ => Err(format!(
            "the machine's status has no memory counters: {}",
            status.trim_end()
        )),
    }
}

impl Memory {
    fn leaked(self, now: Memory) -> Result<(), String> {
        if now.held > self.held + SLACK {
            return Err(format!("memory_held grew from {} to {}", self.held, now.held));
        }
        if now.free + SLACK < self.free {
            return Err(format!("memory_free shrank from {} to {}", self.free, now.free));
        }
        Ok(())
    }
}

struct Guest(Child);

impl Guest {
    fn gone(&mut self) -> bool {
        !matches!(self.0.try_wait(), Ok(None))
    }
}

impl Drop for Guest {
    fn drop(&mut self) {
        if !self.gone() {
            let _ = Command::new("kill").arg(self.0.id().to_string()).status();
        }
        let _ = self.0.wait();
    }
}

struct Soak<'a> {
    a: &'a Asked,
    builds: &'a Builds,
    owner: PathBuf,
    cli: PathBuf,
    httpload: PathBuf,
    machine: String,
    port: u16,
    guest: Guest,
    heard: usize,
    round: u64,
}

fn output(command: &mut Command) -> Result<String, String> {
    let ended = command
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot start: {e}"))?;
    let said = String::from_utf8_lossy(&[&ended.stdout[..], &ended.stderr].concat()).into_owned();
    if ended.status.success() { Ok(said) } else { Err(said) }
}

fn start<'a>(a: &'a Asked, builds: &'a Builds, secrets: &Path) -> Result<Soak<'a>, Stop> {
    let [remote, cli, httpload] = ["silica-remote", "silica", "httpload"].map(|tool| builds.host_tool(tool));
    let (remote, cli, httpload) = (remote?, cli?, httpload?);
    let owner = secrets.join("owner.key");
    let public = output(Command::new(remote).arg("keygen").arg(&owner))
        .map_err(|e| format!("silica-remote keygen failed: {}", e.trim_end()))?;
    let owners = secrets.join("owners");
    let text = format!("{} soak-owner observe+control controls=* idle=120\n", public.trim_end());
    fs::write(&owners, text).map_err(|e| format!("cannot write {}: {e}", owners.display()))?;
    let files = format!("remote.owners={}", owners.display());
    let image = builds.image("build_system_image", [&a.arch, "checks=", "init"], "image", &files)?;
    let port = builds.ports("2")?;
    let log = builds.run.join("qemu.log");
    let out = File::create(&log).and_then(|out| Ok((out.try_clone()?, out)));
    let (err, out) = out.map_err(|e| format!("cannot write {}: {e}", log.display()))?;
    let mut qemu = builds.qemu(&a.arch, &image);
    qemu.args(["--smp", "2", "--nic", "virtio", "--timeout"])
        .arg((a.seconds + 120).to_string())
        .args(["--net", &format!("user:{port}-22,{}-80", port + 1)])
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(err);
    let mut guest = Guest(qemu.spawn().map_err(|e| format!("cannot start qemu.sh: {e}"))?);
    let since = Instant::now();
    let machine = loop {
        let serial = fs::read(builds.serial()).unwrap_or_default();
        if let Some(key) = machine_key(&String::from_utf8_lossy(&serial)) {
            break key;
        }
        if guest.gone() {
            return stop("the machine ended before its remote management started");
        }
        if since.elapsed() > Duration::from_secs(60) {
            return stop("the machine did not say its key");
        }
        thread::sleep(LOOK);
    };
    Ok(Soak {
        a,
        builds,
        owner,
        cli,
        httpload,
        machine,
        port,
        guest,
        heard: 0,
        round: 0,
    })
}

impl Soak<'_> {
    fn ask(&self, args: &[&str], asked: &[&str]) -> Result<String, String> {
        let mut cli = Command::new(&self.cli);
        cli.args(["--format", "json", "remote", "-i"]).arg(&self.owner);
        cli.args(["-m", &self.machine, &format!("127.0.0.1:{}", self.port)]);
        output(cli.args(args).args(asked))
            .map_err(|said| format!("remote {} failed: {}", asked.join(" "), said.trim_end()))
    }

    fn serve(&mut self, verb: &str) -> Result<(), String> {
        self.ask(&[], &[verb, "httpd"])?;
        loop {
            let gone = self.guest.gone();
            let serial = fs::read(self.builds.serial()).unwrap_or_default();
            while let Some(end) = serial[self.heard..].iter().position(|b| *b == b'\n') {
                let line = String::from_utf8_lossy(&serial[self.heard..self.heard + end]).into_owned();
                let line = line.trim_end_matches('\r');
                self.heard += end + 1;
                if line == LISTENING {
                    return Ok(());
                }
                if CRASHES.iter().any(|c| line.starts_with(c)) {
                    return Err(line.into());
                }
            }
            if gone {
                return Err(format!("no HTTP listener after {verb}"));
            }
            thread::sleep(LOOK);
        }
    }

    fn once(&mut self, base: Memory) -> Result<(), String> {
        if self.guest.gone() {
            return Err("the machine ended".into());
        }
        let web = (self.port + 1).to_string();
        let load = output(Command::new(&self.httpload).args([&web, "16", "4"]));
        load.map_err(|said| format!("the HTTP load failed: {}", said.trim_end()))?;
        let status = self.ask(&[], &["status"])?;
        self.ask(&[], &["net"])?;
        self.ask(&["--limit", "8"], &["logs"])?;
        self.ask(&[], &["crash", "httpd"])?;
        if self.round.is_multiple_of(3) {
            self.serve("restart")?;
        }
        base.leaked(memory(&status)?)?;
        let serial = fs::read(self.builds.serial()).unwrap_or_default();
        let panicked = |l: &[u8]| l.starts_with(b"PANIC:");
        if serial.split(|b| *b == b'\n').any(panicked) {
            return Err("the kernel panicked".into());
        }
        Ok(())
    }

    fn run(&mut self) -> Result<(), String> {
        self.serve("start")?;
        let base = memory(&self.ask(&[], &["status"])?)?;
        let Memory { held, free } = base;
        if held > IDLE_HELD {
            return Err(format!("idle held memory {held} exceeds its budget of {IDLE_HELD}"));
        }
        let (began, whole) = (Instant::now(), Duration::from_secs(self.a.seconds));
        while began.elapsed() < whole {
            self.round += 1;
            self.once(base)?;
        }
        let (rounds, took) = (self.round, began.elapsed().as_secs());
        println!("SOAK: PASS ({rounds} iterations, {took}s, held={held}B, free={free}B)");
        Ok(())
    }
}

fn keep(from: &Path, logs: &Path) -> String {
    let to = logs.join(devtools::files::name(from));
    let _ = fs::create_dir_all(&to);
    for file in entries(from) {
        let name = devtools::files::name(&file);
        if name.ends_with(".log") || name.starts_with("build.log") {
            let _ = fs::copy(&file, to.join(name));
        }
    }
    to.display().to_string()
}

pub fn run(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    shell::contain(&workshop, "soak", args)?;
    let Some(a) = options(args)? else {
        println!("{USAGE}");
        return Ok(());
    };
    let out = workshop.out()?;
    let run = runs::start(&out.dir.join("runs"), "soak")?;
    let tool = "soak";
    let builds = Builds { tool, workshop, run };
    let secrets = Scratch::new(&builds.run, "keys")?;
    let mut round = 0;
    let ended = start(&a, &builds, &secrets.0).and_then(|mut soak| {
        let ended = soak.run().map_err(Stop::Because);
        round = soak.round;
        ended
    });
    match ended {
        Err(Stop::Because(why)) => {
            let logs = keep(&builds.run, &out.dir.join("logs"));
            println!("ERROR: soak: {why} (iteration {round}; logs: {logs})");
            Err(Stop::Failed)
        }
        ended => ended,
    }
}

#[cfg(test)]
mod tests {
    use super::{Memory, counter};

    #[test]
    fn a_counter_is_read_by_its_whole_name() {
        let status = r#"{"memory_held_max":9,"memory_held": 12,"memory_free":3}"#;
        assert_eq!(counter(status, "memory_held"), Some(12));
        assert_eq!(counter(status, "memory_free"), Some(3));
        assert_eq!(counter(status, "memory"), None);
        assert_eq!(counter(r#"{"memory_free":null}"#, "memory_free"), None);
    }

    #[test]
    fn memory_may_move_by_a_mebibyte_and_no_more() {
        let base = Memory {
            held: 5 << 20,
            free: 9 << 20,
        };
        let now = |held, free| base.leaked(Memory { held, free });
        assert!(now(6 << 20, 8 << 20).is_ok());
        assert!(now((6 << 20) + 1, 9 << 20).unwrap_err().contains("memory_held grew"));
        assert!(now(5 << 20, (8 << 20) - 1).unwrap_err().contains("memory_free shrank"));
        assert!(now(0, 20 << 20).is_ok());
    }
}
