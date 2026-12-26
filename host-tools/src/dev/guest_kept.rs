use crate::guest_choice::ours;
use crate::shell;
use crate::workshop::Workshop;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const KEY: &str = ". \"$SILICA_TOOLS/lib/evidence.sh\"; RUN=$1; shift; evidence_init; evidence_key \"$@\"; \
                   printf '%s\\n' \"$EVID\" \"$EV_KEY\" \"$JOBS\" \"$SHARD_K\" \"$SHARD_N\" \"$EV_TEXT\"; :";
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
        let trees = ours(workshop);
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

    pub fn keep(&self, unit: &str, row: &str, run: &str, seconds: u64) {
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
