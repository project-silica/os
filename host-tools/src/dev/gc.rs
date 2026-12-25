use crate::workshop::Workshop;
use crate::{Done, stop};
use std::collections::HashSet;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const MINUTE: u64 = 60;
const DAY: u64 = 24 * 60 * MINUTE;

struct Options {
    dry: bool,
    json: bool,
    all: bool,
    caches: bool,
    runs_minutes: u64,
    logs_days: u64,
}

fn options(args: &[String]) -> Result<Options, String> {
    let mut o = Options {
        dry: false,
        json: false,
        all: false,
        caches: false,
        runs_minutes: 60,
        logs_days: 7,
    };
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let mut number = || {
            args.next()
                .and_then(|v| v.parse().ok())
                .ok_or_else(|| format!("{arg} needs a number"))
        };
        match arg.as_str() {
            "--dry-run" => o.dry = true,
            "--runs-mins" => o.runs_minutes = number()?,
            "--logs-days" => o.logs_days = number()?,
            "--caches" => o.caches = true,
            "--all" => (o.all, o.caches) = (true, true),
            "--json" => o.json = true,
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(o)
}

struct Sweep {
    dry: bool,
    freed: u64,
    removed: u64,
    kept: Vec<String>,
}

fn entries(dir: &Path) -> Vec<PathBuf> {
    let mut all: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .collect();
    all.sort();
    all
}

fn name(path: &Path) -> String {
    path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

fn older(path: &Path, than: u64) -> bool {
    let changed = fs::symlink_metadata(path)
        .and_then(|m| m.modified())
        .unwrap_or(SystemTime::now());
    changed.elapsed().is_ok_and(|age| age > Duration::from_secs(than))
}

fn size(path: &Path, counted: &mut HashSet<(u64, u64)>) -> u64 {
    let Ok(meta) = fs::symlink_metadata(path) else { return 0 };
    if !counted.insert((meta.dev(), meta.ino())) {
        return 0;
    }
    let inside = if meta.is_dir() {
        entries(path).iter().map(|e| size(e, counted)).sum()
    } else {
        0
    };
    meta.blocks() * 512 + inside
}

fn open_up(dir: &Path) {
    let Ok(meta) = fs::symlink_metadata(dir) else { return };
    if !meta.is_dir() {
        return;
    }
    if meta.mode() & 0o700 != 0o700 {
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(meta.mode() | 0o700));
    }
    entries(dir).iter().for_each(|e| open_up(e));
}

impl Sweep {
    fn remove(&mut self, path: &Path) {
        let bytes = size(path, &mut HashSet::new());
        if !self.dry {
            open_up(path);
            let is_dir = fs::symlink_metadata(path).is_ok_and(|m| m.is_dir());
            let gone = if is_dir {
                fs::remove_dir_all(path)
            } else {
                fs::remove_file(path)
            };
            if let Err(e) = gone {
                self.kept.push(format!("{}: {e}", path.display()));
                return;
            }
        }
        self.freed += bytes;
        self.removed += 1;
    }
}

pub fn run(args: &[String]) -> Done {
    let o = options(args)?;
    let workshop = Workshop::find()?;
    let out = workshop.out()?;
    let mut sweep = Sweep {
        dry: o.dry,
        freed: 0,
        removed: 0,
        kept: Vec::new(),
    };
    for run in entries(&out.dir.join("runs")) {
        if o.all || older(&run, o.runs_minutes * MINUTE) {
            sweep.remove(&run);
        }
    }
    if o.logs_days > 0 {
        for log in entries(&out.dir.join("logs")) {
            if name(&log) != "bench" && older(&log, o.logs_days * DAY) {
                sweep.remove(&log);
            }
        }
    }
    if o.caches {
        let mut ours = HashSet::new();
        for repo in &workshop.repos {
            ours.insert(workshop.cache(&out, repo)?);
        }
        for cache in entries(&out.dir.join("cache")) {
            if !ours.contains(&cache) {
                sweep.remove(&cache);
            }
        }
    }
    for patch in entries(&out.scratch) {
        let name = name(&patch);
        if name.starts_with("silica-patch.") && name.ends_with(".toml") && older(&patch, 60 * MINUTE) {
            sweep.remove(&patch);
        }
    }
    let (kib, removed) = (sweep.freed / 1024, sweep.removed);
    if !sweep.kept.is_empty() {
        return stop(format!("could not remove {}", sweep.kept.join("; ")));
    }
    if o.json {
        println!(
            "{{\"ok\":true,\"dry_run\":{},\"removed\":{removed},\"freed_kb\":{kib}}}",
            o.dry
        );
    } else {
        let verb = if o.dry { "would free" } else { "freed" };
        println!("gc: {verb} {kib} KiB ({} MiB) across {removed} entries", kib / 1024);
    }
    Ok(())
}
