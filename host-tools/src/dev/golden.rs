use crate::shell;
use crate::workshop::{Workshop, setting};
use devtools::files::{entries, name};
use devtools::git::git;
use devtools::{Done, Stop, stop};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

const LONGEST: usize = 300;

struct Golden {
    workshop: Workshop,
    system: PathBuf,
    out: PathBuf,
    update: bool,
    pass: u32,
    fail: u32,
}

impl Golden {
    fn failed(&mut self, which: &str, why: &str) {
        println!("ERROR: golden: {which}: {why}");
        self.fail += 1;
    }

    fn host(&mut self) -> Result<(), String> {
        let mut crates = Vec::new();
        let mut dirs = Vec::new();
        goldens(&self.system, &self.system, &mut dirs);
        for dir in dirs.iter().filter(|d| !d.starts_with(self.system.join("checks"))) {
            let manifest = dir.with_file_name("Cargo.toml");
            let text = fs::read_to_string(&manifest).unwrap_or_default();
            match text.lines().filter_map(setting).find(|(key, _)| *key == "name") {
                Some((_, name)) => crates.push(name.to_string()),
                None => return Err(format!("{} belongs to no crate", dir.display())),
            }
        }
        if crates.is_empty() {
            println!("golden: host: no crate keeps goldens");
            return Ok(());
        }
        let log = self.out.join("host.log");
        let mut test = shell::call(&self.workshop, "golden", "");
        test.args(["cargo_run", "system"]).arg(&log).args(["test", "-q"]);
        test.args(crates.iter().flat_map(|c| ["-p", c]));
        test.env("SILICA_GOLDEN_OUT", &self.out)
            .env_remove("SILICA_GOLDEN_UPDATE")
            .envs(self.update.then_some(("SILICA_GOLDEN_UPDATE", "1")));
        if test.status().is_ok_and(|s| s.success()) {
            let rewritten = if self.update { ", rewritten where changed" } else { "" };
            println!("golden: host: ok ({}){rewritten}", crates.join(" "));
            self.pass += 1;
            return Ok(());
        }
        let golden = |l: &str| l.split_once("golden ").is_some_and(|(_, rest)| rest.contains(':'));
        let why = first(&log, golden).unwrap_or_else(|| shell::first_error(&log, LONGEST));
        self.failed("host", &format!("{why} (log: {})", log.display()));
        Ok(())
    }

    fn guest(&mut self) -> Result<(), String> {
        let log = self.out.join("guest.log");
        let cannot = |e| format!("cannot run test.sh into {}: {e}", log.display());
        let said = fs::File::create(&log).map_err(cannot)?;
        let mut test = Command::new(self.workshop.os.join("tools/test.sh"));
        test.args(["--guest", "desktop"])
            .args(self.update.then_some("--fresh"))
            .env("SILICA_WS", &self.workshop.root)
            .env("SILICA_GOLDEN_UPDATE", if self.update { "1" } else { "" })
            .stderr(said.try_clone().map_err(cannot)?)
            .stdout(said);
        if test.status().map_err(cannot)?.success() {
            let rewritten = if self.update { " (rewritten where changed)" } else { "" };
            println!("golden: guest: desktop ok{rewritten}");
            self.pass += 1;
            return Ok(());
        }
        let named = |l: &str| l.contains("desktop.golden") || l.starts_with("ERROR");
        let why = first(&log, named).unwrap_or_else(|| shell::first_error(&log, LONGEST));
        self.failed("guest", &format!("{why} (log: {})", log.display()));
        Ok(())
    }
}

fn first(log: &Path, wanted: impl Fn(&str) -> bool) -> Option<String> {
    let text = fs::read(log).ok()?;
    let text = String::from_utf8_lossy(&text);
    let line = text.lines().find(|l| wanted(l))?;
    Some(line.chars().take(LONGEST).collect())
}

fn goldens(system: &Path, dir: &Path, found: &mut Vec<PathBuf>) {
    for entry in entries(dir) {
        if !entry.is_dir() || entry.is_symlink() || entry == system.join("target") {
            continue;
        }
        if name(&entry) == "goldens" {
            found.push(entry.clone());
        }
        goldens(system, &entry, found);
    }
}

pub fn run(args: &[String]) -> Done {
    let (mut update, mut host, mut guest) = (false, false, false);
    for arg in args {
        match arg.as_str() {
            "--update" => update = true,
            "--host" => host = true,
            "--guest" => guest = true,
            _ => {
                println!("usage: golden.sh [--update] [--host | --guest]");
                return stop(format!("unknown argument: {arg}"));
            }
        }
    }
    if host && guest {
        return stop("--host and --guest leave nothing to check: give one, or neither for both");
    }
    let workshop = Workshop::find()?;
    shell::contain(&workshop, "golden", args)?;
    let out = workshop.root.join("target/golden");
    fs::create_dir_all(&out).map_err(|e| format!("cannot create {}: {e}", out.display()))?;
    let mut golden = Golden {
        system: workshop.root.join("system"),
        workshop,
        out,
        update,
        pass: 0,
        fail: 0,
    };
    if !guest && let Err(why) = golden.host() {
        golden.failed("host", &why);
    }
    if !host {
        golden.guest()?;
    }
    if update {
        let changed = git(&golden.system, &["status", "--short", "--", "*goldens/*"]);
        let Some(changed) = changed.map(|c| c.lines().count()) else {
            return stop("git cannot say which golden files changed");
        };
        println!("golden: {changed} golden files changed in system (git -C system status -- '*goldens/*')");
    }
    println!("RESULT: pass={} fail={}", golden.pass, golden.fail);
    if golden.fail == 0 { Ok(()) } else { Err(Stop::Failed) }
}
