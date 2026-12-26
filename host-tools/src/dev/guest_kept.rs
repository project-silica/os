use crate::guest_choice::in_guests;
use crate::shell;
use crate::workshop::Workshop;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const KEY: &str = ". \"$SILICA_TOOLS/lib/evidence.sh\"; RUN=$1; shift; evidence_init; evidence_key \"$@\"; \
                   printf '%s\\n' \"$EVID\" \"$EV_KEY\" \"$JOBS\" \"$SHARD_K\" \"$SHARD_N\" \"$EV_TEXT\"; :";
const AGAIN: Duration = Duration::from_secs(20);
const SETTINGS: [&str; 6] = [
    "SILICA_QEMU_TIMEOUT",
    "SILICA_FW_TIMEOUT",
    "SILICA_NO_KVM",
    "SILICA_REQUIRE_KVM",
    "SILICA_CC",
    "SILICA_SYSROOT",
];

pub struct Limits {
    pub jobs: usize,
    pub share: (usize, usize),
}

pub struct Kept {
    dir: PathBuf,
    key: String,
    inputs: String,
}

fn plain(unit: &str) -> String {
    let fine = |c: char| c.is_ascii_alphanumeric() || "_.+-".contains(c);
    unit.chars().map(|c| if fine(c) { c } else { '_' }).collect()
}

impl Kept {
    pub fn open(workshop: &Workshop, run: &Path, arch: &str) -> Result<(Kept, Limits), String> {
        let trees = in_guests(workshop, &workshop.os)?.into_iter();
        let trees = trees.map(|(repo, _)| format!("repo:{}", repo.name));
        let asked = shell::with(workshop, "guests", KEY)
            .arg(run)
            .args(trees)
            .args([format!("host:qemu-{arch}"), format!("host:silica-{arch}")])
            .args(SETTINGS.map(|name| format!("env:{name}")))
            .output()
            .map_err(|e| format!("cannot run bash: {e}"))?;
        let said = String::from_utf8_lossy(&asked.stdout).into_owned();
        let parts: Vec<&str> = said.splitn(6, '\n').collect();
        let number = |text: &str| text.parse::<usize>().ok().filter(|n| *n > 0);
        let read = match &parts[..] {
            [dir, key, jobs, k, n, inputs] if asked.status.success() && key.len() == 32 => {
                number(jobs).zip(number(k).zip(number(n))).map(|(jobs, share)| {
                    let kept = Kept {
                        dir: dir.into(),
                        key: key.to_string(),
                        inputs: inputs.trim_end().into(),
                    };
                    (kept, Limits { jobs, share })
                })
            }
            _ => None,
        };
        read.ok_or_else(|| {
            let why = said.lines().find(|l| l.starts_with("ERROR")).unwrap_or(said.trim_end());
            format!("the inputs of the guest tests cannot be read: {why}")
        })
    }

    fn file(&self, unit: &str) -> PathBuf {
        self.dir.join(plain(unit)).join(&self.key)
    }

    pub fn holds(&self, unit: &str) -> bool {
        self.file(unit).is_file()
    }

    pub fn key(self) -> String {
        self.key
    }

    fn keep(&self, unit: &str, row: &str, run: &str, seconds: u64) {
        let file = self.file(unit);
        let at = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let inputs: String = self.inputs.lines().map(|l| format!("# input {l}\n")).collect();
        let text = format!("# unit {unit}\n# at {at}\n# run {run}\n# seconds {seconds}\n{inputs}{row}\n");
        let stage = file.with_extension(std::process::id().to_string());
        let _ = fs::create_dir_all(file.parent().unwrap_or(&self.dir))
            .and_then(|()| fs::write(&stage, text))
            .and_then(|()| fs::rename(&stage, &file));
    }
}

struct Passed {
    arch: String,
    unit: String,
    row: String,
    seconds: u64,
}

struct Waiting {
    passed: Vec<Passed>,
    looked: Instant,
    moved: bool,
    lost: usize,
}

pub struct Keeping<'a> {
    stores: BTreeMap<String, Kept>,
    run: String,
    key: &'a (dyn Fn(&str) -> Option<String> + Sync),
    waiting: Mutex<Waiting>,
}

impl<'a> Keeping<'a> {
    pub fn new(
        stores: BTreeMap<String, Kept>,
        run: String,
        key: &'a (dyn Fn(&str) -> Option<String> + Sync),
    ) -> Keeping<'a> {
        let waiting = Waiting {
            passed: Vec::new(),
            looked: Instant::now(),
            moved: false,
            lost: 0,
        };
        Keeping {
            stores,
            run,
            key,
            waiting: Mutex::new(waiting),
        }
    }

    fn waiting(&self) -> MutexGuard<'_, Waiting> {
        self.waiting.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn holds(&self, arch: &str, unit: &str) -> bool {
        self.stores.get(arch).is_some_and(|store| store.holds(unit))
    }

    pub fn passed(&self, arch: &str, unit: &str, row: &str, seconds: u64) {
        let mut waiting = self.waiting();
        waiting.passed.push(Passed {
            arch: arch.into(),
            unit: unit.into(),
            row: row.into(),
            seconds,
        });
        if waiting.looked.elapsed() >= AGAIN {
            self.settle(&mut waiting);
        }
    }

    pub fn end(&self) -> usize {
        let mut waiting = self.waiting();
        self.settle(&mut waiting);
        waiting.lost
    }

    fn settle(&self, waiting: &mut Waiting) {
        let passed = std::mem::take(&mut waiting.passed);
        if passed.is_empty() {
            return;
        }
        let same = |(arch, store): (&String, &Kept)| (self.key)(arch).is_some_and(|key| key == store.key);
        waiting.moved |= !self.stores.iter().all(same);
        waiting.looked = Instant::now();
        if waiting.moved {
            waiting.lost += passed.len();
            return;
        }
        for one in passed {
            if let Some(store) = self.stores.get(&one.arch) {
                store.keep(&one.unit, &one.row, &self.run, one.seconds);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Keeping, Kept};
    use devtools::files::Scratch;
    use std::collections::BTreeMap;
    use std::sync::Mutex;

    #[test]
    fn a_result_is_kept_only_for_the_inputs_it_ran_on() {
        let scratch = Scratch::new(&std::env::temp_dir(), "kept").unwrap();
        let stores = |key: &str| {
            let store = Kept {
                dir: scratch.0.clone(),
                key: key.into(),
                inputs: "repo:system 1".into(),
            };
            BTreeMap::from([("amd64".to_string(), store)])
        };
        let now = Mutex::new("one".to_string());
        let key = |_: &str| Some(now.lock().unwrap().clone());
        let first = Keeping::new(stores("one"), "run".into(), &key);
        assert!(!first.holds("amd64", "guest.amd64/up"));
        first.passed("amd64", "guest.amd64/up", "pass\tguest.amd64\tup\t", 3);
        assert_eq!(first.end(), 0);
        assert!(first.holds("amd64", "guest.amd64/up"));
        assert!(!first.holds("riscv64", "guest.amd64/up"));
        assert!(!Keeping::new(stores("two"), "run".into(), &key).holds("amd64", "guest.amd64/up"));

        let edited = Keeping::new(stores("one"), "run".into(), &key);
        edited.passed("amd64", "guest.amd64/late", "pass\tguest.amd64\tlate\t", 3);
        *now.lock().unwrap() = "two".into();
        assert_eq!(edited.end(), 1);
        *now.lock().unwrap() = "one".into();
        edited.passed("amd64", "guest.amd64/later", "pass\tguest.amd64\tlater\t", 3);
        assert_eq!(edited.end(), 2);
        for lost in ["guest.amd64/late", "guest.amd64/later"] {
            assert!(!edited.holds("amd64", lost), "{lost}");
        }
    }
}
