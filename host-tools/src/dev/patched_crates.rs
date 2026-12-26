use crate::workshop::Workshop;
use devtools::files::{Scratch, entries, replace};
use devtools::sha256;
use devtools::{Done, Stop, stop};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;

const MADE_BY: &str = ".patched-by";

struct Patch {
    file: PathBuf,
    text: Vec<u8>,
    key: String,
    name: String,
    version: String,
    sum: String,
}

pub fn run(args: &[String]) -> Done {
    let (lock, out) = match args {
        [lock, out] if Path::new(lock).is_file() => (lock, Path::new(out)),
        _ => return stop("usage: tools/patched-crates.sh <Cargo.lock> <output directory>"),
    };
    let crates = match env::var_os("SILICA_CRATES").filter(|v| !v.is_empty()) {
        Some(dir) => PathBuf::from(dir),
        None => Workshop::find()?.os.join("crates"),
    };
    let locked = fs::read_to_string(lock).map_err(|e| format!("{lock}: {e}"))?;
    let made = fs::create_dir_all(out).and_then(|()| fs::canonicalize(out));
    let out = made.map_err(|e| format!("cannot create {}: {e}", out.display()))?;
    let mut files = entries(&crates);
    files.retain(|f| f.extension().is_some_and(|e| e == "patch"));
    if files.is_empty() {
        return stop(format!("no patches in {}", crates.display()));
    }
    let mut patches = Vec::new();
    for file in files {
        let patch = Patch::read(file)?;
        let mut used = false;
        for other in versions(&locked, &patch.name) {
            if other == patch.version {
                used = true;
            } else if compatible(other) == compatible(&patch.version) {
                eprintln!(
                    "note: {lock} has {} {other}; Silica changes {}",
                    patch.name, patch.version
                );
            }
        }
        if used {
            patches.push(patch);
        }
    }
    let mut wrong = Vec::new();
    thread::scope(|s| {
        let jobs: Vec<_> = patches.iter().map(|p| s.spawn(|| p.prepare(&out))).collect();
        for job in jobs {
            wrong.extend(job.join().unwrap_or_else(|_| Err("a patch stopped".into())).err());
        }
    });
    if !wrong.is_empty() {
        wrong.iter().for_each(|w| println!("ERROR: patched-crates: {w}"));
        return Err(Stop::Failed);
    }
    let mut config = "[patch.crates-io]\n".to_string();
    for Patch { key, name, .. } in &patches {
        let path = out.join(key);
        config.push_str(&format!(
            "\"{key}\" = {{ package = \"{name}\", path = \"{}\" }}\n",
            path.display()
        ));
    }
    let file = out.join("config.toml");
    if fs::read_to_string(&file).ok().as_ref() != Some(&config) {
        replace(&file, &config)?;
    }
    Ok(())
}

fn versions<'a>(lock: &'a str, name: &str) -> Vec<&'a str> {
    let named = format!("name = \"{name}\"");
    let next = lock.lines().skip(1);
    let version = |l: &'a str| l.strip_prefix("version = \"")?.strip_suffix('"');
    lock.lines()
        .zip(next)
        .filter(|(line, _)| *line == named)
        .filter_map(|(_, next)| version(next))
        .collect()
}

fn compatible(version: &str) -> String {
    let mut parts = version.splitn(3, '.');
    let mut part = || parts.next().unwrap_or_default();
    let (major, minor, patch) = (part(), part(), part());
    if major != "0" {
        return major.into();
    }
    if minor != "0" {
        return format!("0.{minor}");
    }
    let end = patch.find(|c: char| !c.is_ascii_digit()).unwrap_or(patch.len());
    format!("0.0.{}", &patch[..end])
}

impl Patch {
    fn read(file: PathBuf) -> Result<Patch, String> {
        let text = fs::read(&file).map_err(|e| format!("{}: {e}", file.display()))?;
        let first = text.split(|b| *b == b'\n').next().unwrap_or_default();
        let first = String::from_utf8_lossy(first).into_owned();
        let named = |s: &str| s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b));
        let numbered = |s: &str| s.bytes().all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b));
        let summed = |s: &str| s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
        match first.split(' ').collect::<Vec<_>>()[..] {
            ["crate", name, version, sum] if named(name) && numbered(version) && summed(sum) => Ok(Patch {
                key: file.file_stem().unwrap_or_default().to_string_lossy().into_owned(),
                name: name.into(),
                version: version.into(),
                sum: sum.into(),
                file,
                text,
            }),
            _ => Err(format!("{}: its first line does not name a crate", file.display())),
        }
    }

    fn is(&self, file: &Path) -> bool {
        fs::read(file).is_ok_and(|bytes| sha256::hex(&bytes) == self.sum)
    }

    fn published(&self, work: &Path) -> Result<PathBuf, String> {
        let Patch { name, version, .. } = self;
        let home = env::var_os("CARGO_HOME").filter(|v| !v.is_empty()).map(PathBuf::from);
        let home = home.or_else(|| Some(PathBuf::from(env::var_os("HOME")?).join(".cargo")));
        let file = format!("{name}-{version}.crate");
        let kept = home.map(|h| entries(&h.join("registry/cache"))).unwrap_or_default();
        if let Some(kept) = kept.iter().map(|d| d.join(&file)).find(|f| self.is(f)) {
            return Ok(kept);
        }
        let to = work.join("crate");
        let url = format!("https://static.crates.io/crates/{name}/{file}");
        let mut curl = Command::new("curl");
        curl.args(["-fsSL", "--retry", "3", "--proto", "=https", "-o"]).arg(&to);
        if !succeeds(curl.arg(&url)) {
            return Err(format!("cannot fetch {url}"));
        }
        if !self.is(&to) {
            let patch = self.file.display();
            return Err(format!("{name} {version} is not the crate {patch} was made for"));
        }
        Ok(to)
    }

    fn prepare(&self, out: &Path) -> Result<(), String> {
        let done = out.join(&self.key);
        if fs::read(done.join(MADE_BY)).is_ok_and(|by| by == self.text) {
            return Ok(());
        }
        let work = Scratch::new(out, &format!(".{}", self.key))?;
        let from = self.published(&work.0)?;
        let source = work.0.join("source");
        let cannot = |e: std::io::Error| format!("cannot prepare {}: {e}", done.display());
        fs::create_dir(&source).map_err(cannot)?;
        let mut tar = Command::new("tar");
        tar.arg("-xzf").arg(&from).arg("-C").arg(&source);
        if !succeeds(tar.args(["--strip-components=1", "--no-same-owner"])) {
            return Err(format!("cannot unpack {}", from.display()));
        }
        let text = fs::File::open(&self.file).map_err(cannot)?;
        let mut patch = Command::new("patch");
        patch.arg("-d").arg(&source).stdin(text);
        if !succeeds(patch.args(["-p1", "-s", "--fuzz=0", "--no-backup-if-mismatch"])) {
            return Err(format!("{} does not apply", self.file.display()));
        }
        fs::write(source.join(MADE_BY), &self.text).map_err(cannot)?;
        if done.exists() {
            fs::remove_dir_all(&done).map_err(cannot)?;
        }
        fs::rename(&source, &done).map_err(cannot)
    }
}

fn succeeds(command: &mut Command) -> bool {
    command.status().is_ok_and(|s| s.success())
}

#[cfg(test)]
mod tests {
    use super::compatible;

    #[test]
    fn versions_stand_in_for_each_other_as_cargo_has_it() {
        for (one, other, same) in [
            ("1.2.3", "1.9.0", true),
            ("1.2.3", "10.2.3", false),
            ("0.3.1", "0.3.7+x", true),
            ("0.3.1", "0.31.1", false),
            ("0.0.4", "0.0.4-rc", true),
            ("0.0.4", "0.0.5", false),
            ("0.1.0", "1.0.0", false),
        ] {
            assert_eq!(compatible(one) == compatible(other), same, "{one} {other}");
        }
    }
}
