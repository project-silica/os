use crate::files::{Scratch, walk};
use crate::sha256;
use crate::workshop::Workshop;
use crate::{Done, Stop, shell, stop};
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const REPOS: [&str; 4] = ["kernel", "os", "idl", "system"];
const PLACES: [&str; 2] = ["build-one", "build-two-in-another-directory"];
const COPIES: &str = "OUTBASE=$1 RUN=$1; for r in kernel os idl system; do SRC[$r]=$1/$r; done; shift;";
const ONE_RUN_ONLY: [&str; 4] = ["PIECES_ONCE", "PIECES_DIR", "UNIT_DIR", "PATCH_DONE"];

struct Stage {
    name: &'static str,
    log: &'static str,
    build: &'static [&'static str],
    makes: &'static str,
}

const STAGES: [Stage; 4] = [
    Stage {
        name: "kernel",
        log: "kernel",
        build: &["build_kernel", "amd64"],
        makes: "kernel.elf",
    },
    Stage {
        name: "loader",
        log: "loader",
        build: &["build_loader"],
        makes: "BOOTX64.EFI",
    },
    Stage {
        name: "disk image",
        log: "image",
        build: &["build_image", "amd64"],
        makes: "disk.img",
    },
    Stage {
        name: "system image",
        log: "system",
        build: &["build_system_image", "amd64"],
        makes: "system.img",
    },
];

struct Repro<'a> {
    workshop: &'a Workshop,
    logs: PathBuf,
    run: Scratch,
    stages: &'a [Stage],
}

impl Repro<'_> {
    fn made(&self, n: usize, file: &str) -> PathBuf {
        self.run.0.join(format!("out{n}")).join(file)
    }

    fn build(&self, n: usize, locale: &str) -> Result<(), String> {
        let place = self.run.0.join(PLACES[n - 1]);
        for repo in REPOS {
            let from = self.workshop.root.join(repo);
            copy_tree(&from, &place.join(repo)).map_err(|e| format!("build {n}: cannot copy {repo}: {e}"))?;
        }
        let kept = |e| format!("build {n}: cannot keep what it makes: {e}");
        fs::create_dir_all(self.made(n, "")).map_err(kept)?;
        for stage in self.stages {
            let log = self.logs.join(format!("build{n}.{}.log", stage.log));
            let mut build = shell::call(self.workshop, "repro", COPIES);
            build.arg(&place).args(stage.build).arg(&log);
            build.env("LC_ALL", locale).env("TMPDIR", place.join("tmp"));
            ONE_RUN_ONLY.iter().for_each(|v| {
                build.env_remove(v);
            });
            let built = build.stderr(Stdio::inherit()).output();
            let built = built.map_err(|e| format!("build {n}: cannot run bash: {e}"))?;
            if !built.status.success() {
                return Err(format!("build {n}: {}: {}", stage.name, first_error(&log)));
            }
            let file = String::from_utf8_lossy(&built.stdout);
            let file = Path::new(file.trim_end_matches('\n'));
            if !file.is_file() {
                return Err(format!("build {n}: {} was not produced", stage.makes));
            }
            fs::copy(file, self.made(n, stage.makes)).map_err(kept)?;
        }
        Ok(())
    }

    fn compare(&self, name: &str) -> Result<(), String> {
        let read = |n| {
            let file = self.made(n, name);
            fs::read(&file).map_err(|e| format!("cannot read {}: {e}", file.display()))
        };
        let (one, two) = (read(1)?, read(2)?);
        let Some(place) = difference(&one, &two) else {
            let sum = &sha256::hex(&one)[..16];
            println!("repro: {name} identical ({} bytes, sha256 {sum})", one.len());
            return Ok(());
        };
        let keep = self.logs.join(name);
        let kept = fs::create_dir_all(&keep)
            .and_then(|()| fs::copy(self.made(1, name), keep.join("build1")))
            .and_then(|_| fs::copy(self.made(2, name), keep.join("build2")));
        let kept = match kept {
            Ok(_) => format!("both kept in target/logs/repro/{name}/"),
            Err(e) => format!("cannot keep them in {}: {e}", keep.display()),
        };
        let sizes = format!("sizes {} and {}", one.len(), two.len());
        Err(format!(
            "{name} differs between the two builds ({place}; {sizes}; {kept})"
        ))
    }
}

fn difference(one: &[u8], two: &[u8]) -> Option<String> {
    match one.iter().zip(two).position(|(a, b)| a != b) {
        Some(at) => {
            let line = one[..at].iter().filter(|b| **b == b'\n').count() + 1;
            Some(format!("byte {}, line {line}", at + 1))
        }
        None if one.len() == two.len() => None,
        None => Some("one is the beginning of the other".into()),
    }
}

fn copy_tree(from: &Path, to: &Path) -> io::Result<()> {
    let files = Command::new("git")
        .args(["ls-files", "-z", "--cached", "--others", "--exclude-standard"])
        .current_dir(from)
        .stderr(Stdio::inherit())
        .output()?;
    if !files.status.success() {
        return Err(io::Error::other("git cannot list its files"));
    }
    let mut copied = fs::create_dir_all(to);
    for file in files.stdout.split(|b| *b == 0).filter(|f| !f.is_empty()) {
        let file = from.join(std::ffi::OsStr::from_bytes(file));
        walk(&file, &|_| true, &mut |file| {
            if copied.is_ok() {
                copied = copy(file, &to.join(file.strip_prefix(from).unwrap_or(file)));
            }
        });
    }
    copied
}

fn copy(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to.parent().unwrap_or(to))?;
    match fs::read_link(from) {
        Ok(points) => symlink(points, to),
        Err(_) => fs::copy(from, to).map(|_| ()),
    }
}

fn first_error(log: &Path) -> String {
    let text = fs::read(log).unwrap_or_default();
    let text = String::from_utf8_lossy(&text);
    let named = |l: &&str| l.starts_with("error") || l.starts_with("ERROR");
    let line = text.lines().find(named).or_else(|| text.lines().last());
    line.unwrap_or_default().chars().take(160).collect()
}

fn other_locale() -> String {
    let all = Command::new("locale").arg("-a").output();
    let all = all.map(|o| o.stdout).unwrap_or_default();
    let all = String::from_utf8_lossy(&all);
    let plain = |l: &str| l == "C" || l.starts_with("C.") || l == "POSIX";
    all.lines().find(|l| !plain(l)).unwrap_or("C").to_string()
}

pub fn run(args: &[String]) -> Done {
    let stages = match args {
        [] => &STAGES[..3],
        [one] if one == "--system" => &STAGES,
        [first, ..] => return stop(format!("unknown argument {first} (usage: repro.sh [--system])")),
    };
    let workshop = Workshop::find()?;
    for repo in REPOS {
        if !workshop.root.join(repo).is_dir() {
            return stop(format!("no checkout of {repo}"));
        }
    }
    shell::contain(&workshop, "repro", args)?;
    let out = workshop.out()?;
    let logs = out.dir.join("logs/repro");
    let _ = fs::remove_dir_all(&logs);
    fs::create_dir_all(&logs).map_err(|e| format!("cannot create {}: {e}", logs.display()))?;
    let repro = Repro {
        workshop: &workshop,
        logs,
        run: Scratch::new(&out.dir.join("runs"), "repro")?,
        stages,
    };
    let compared = repro
        .build(1, "C")
        .and_then(|()| repro.build(2, &other_locale()))
        .and_then(|()| stages.iter().try_for_each(|s| repro.compare(s.makes)));
    if let Err(why) = compared {
        println!("ERROR: repro: {why}\nREPRO: FAILED");
        return Err(Stop::Failed);
    }
    println!("REPRO: OK");
    Ok(())
}
