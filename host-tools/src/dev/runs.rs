use crate::gc::{older, open_up};
use devtools::files::entries;
use devtools::{Stop, stop};
use std::fs::{self, File};
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const OLD: u64 = 6 * 60 * 60;
const IN_USE: &str = "in-use";

pub struct Run {
    dir: PathBuf,
    _held: File,
}

impl Deref for Run {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.dir
    }
}

pub fn in_use(run: &Path) -> bool {
    File::open(run.join(IN_USE)).is_ok_and(|held| held.try_lock().is_err())
}

pub fn start(runs: &Path, tool: &str) -> Result<Run, Stop> {
    let old = |run: &&PathBuf| older(run, OLD) && !in_use(run);
    for run in entries(runs).iter().filter(old) {
        open_up(run);
        let _ = fs::remove_dir_all(run);
    }
    let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let dir = runs.join(format!("{tool}.{}.{}", since.as_micros(), std::process::id()));
    let held = fs::create_dir(&dir)
        .and_then(|()| File::create(dir.join(IN_USE)))
        .and_then(|held| held.lock().map(|()| held));
    match held {
        Ok(held) => Ok(Run { dir, _held: held }),
        Err(e) => stop(format!("cannot create a run {}: {e}", dir.display())),
    }
}
