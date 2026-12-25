use crate::files::{Scratch, put};
use crate::git::git;
use crate::workshop::{Out, Workshop};
use std::fs;
use std::path::Path;

pub const SOURCES: [&str; 4] = ["toolchain", "llvm-project", "mlibc", "rust"];
const LLVM: &str = "src/llvm-project";
const MODULES: [&str; 2] = ["library/backtrace", "src/tools/cargo"];
const NOTHING_BEHIND: [&str; 4] = ["-c", "maintenance.autoDetach=false", "-c", "gc.autoDetach=false"];

pub type Pins = Vec<(&'static str, String)>;

pub fn is_commit(text: &str) -> bool {
    text.len() == 40 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn fields<'a>(text: &'a str, repo: &str) -> Vec<Vec<&'a str>> {
    let lines = text.lines().map(|l| l.split_whitespace().collect::<Vec<_>>());
    lines.filter(|l| l.first() == Some(&repo)).collect()
}

pub fn short(pin: &str) -> &str {
    pin.get(..12).unwrap_or(pin)
}

pub fn read_sources(workshop: &Workshop, none_yet: bool) -> Result<Pins, String> {
    let text = fs::read_to_string(workshop.root.join("bootstrap.pins")).unwrap_or_default();
    let one = |repo: &str| match fields(&text, repo)[..] {
        [] => Ok(None),
        [ref line] if line.len() == 2 && is_commit(line[1]) => Ok(Some(line[1].to_string())),
        _ => Err(format!("need exactly one valid {repo} revision in bootstrap.pins")),
    };
    for repo in &workshop.repos {
        let from_the_start = repo == "os" || workshop.manifest(repo, "milestone") == Some("0");
        if from_the_start && one(repo)?.is_none() {
            return Err(format!("need exactly one valid {repo} revision in bootstrap.pins"));
        }
    }
    let mut pins = Pins::new();
    for repo in SOURCES {
        pins.extend(one(repo)?.map(|pin| (repo, pin)));
    }
    if pins.len() == SOURCES.len() || none_yet && pins.is_empty() {
        return Ok(pins);
    }
    Err("incomplete compiler revisions in bootstrap.pins".into())
}

fn own_checkout(dir: &Path) -> bool {
    dir.join(".git").exists() && git(dir, &["rev-parse", "--show-toplevel"]).is_some_and(|top| Path::new(&top) == dir)
}

pub fn check_sources(workshop: &Workshop, pins: &Pins) -> Result<(), String> {
    for (repo, pin) in pins {
        let dir = workshop.root.join(repo);
        if !own_checkout(&dir) {
            return Err(format!("{repo} is not its own checkout"));
        }
        let head = git(&dir, &["rev-parse", "--verify", "HEAD"]).ok_or(format!("cannot read {repo} HEAD"))?;
        if head != *pin {
            return Err(format!("{repo} is at {head}, expected {pin} (checkout left intact)"));
        }
        match changes(&dir, "all") {
            None => return Err(format!("cannot inspect {repo}")),
            Some(changes) if !changes.is_empty() => return Err(format!("{repo} has modified or untracked files")),
            Some(_) => {}
        }
    }
    check_modules(&workshop.root.join("rust"), pins)
}

pub fn changes(dir: &Path, untracked: &str) -> Option<String> {
    let untracked = format!("--untracked-files={untracked}");
    git(dir, &["status", "--porcelain", &untracked, "--ignore-submodules=none"])
}

fn check_modules(rust: &Path, pins: &Pins) -> Result<(), String> {
    for path in [LLVM].iter().chain(&MODULES) {
        let line = git(rust, &["ls-tree", "HEAD", "--", path]).ok_or(format!("cannot read rust/{path}"))?;
        let link = line.strip_prefix("160000 commit ").and_then(|l| l.split_once('\t'));
        let Some((want, _)) = link.filter(|(pin, at)| is_commit(pin) && at == path) else {
            return Err(format!("rust/{path} is not a gitlink"));
        };
        if *path == LLVM {
            if !pins.iter().any(|(repo, pin)| *repo == "llvm-project" && pin == want) {
                return Err("Rust's LLVM gitlink does not match llvm-project".into());
            }
            continue;
        }
        let dir = rust.join(path);
        if !own_checkout(&dir) || git(&dir, &["rev-parse", "--verify", "HEAD"]).as_deref() != Some(want) {
            return Err(format!("rust/{path} must be checked out at {want}"));
        }
    }
    Ok(())
}

pub fn clone_source(workshop: &Workshop, out: &Out, repo: &str, pins: &Pins) -> Result<(), String> {
    let pin = pins.iter().find(|(r, _)| *r == repo).map_or("", |(_, pin)| pin);
    let cannot = || format!("cannot clone {repo} at {pin}");
    let stage = Scratch::new(&out.dir.join("runs"), &format!("source-{repo}"))?;
    let url = format!("https://github.com/project-silica/{repo}.git");
    let steps: [&[&str]; 4] = [
        &["init", "-q", "-b", "main"],
        &["remote", "add", "origin", &url],
        &["fetch", "-q", "--no-tags", "--depth=1", "origin", pin],
        &["checkout", "-q", "-B", "main", pin],
    ];
    for step in steps {
        git(&stage.0, &[&NOTHING_BEHIND, step].concat()).ok_or_else(cannot)?;
    }
    if repo == "rust" {
        let update = ["submodule", "update", "-q", "--init", "--checkout", "--depth=1", "--"];
        git(&stage.0, &[&NOTHING_BEHIND[..], &update, &MODULES].concat())
            .ok_or("cannot check out Rust's pinned backtrace and Cargo sources")?;
        check_modules(&stage.0, pins)?;
    }
    if !put(&stage.0, &workshop.root.join(repo)) {
        return Err(cannot());
    }
    Ok(())
}
