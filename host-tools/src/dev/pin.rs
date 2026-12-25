use crate::files::replace;
use crate::git::{git, quiet};
use crate::pins::{SOURCES, changes, check_sources, fields, is_commit, read_sources, short};
use crate::workshop::{Workshop, heading, setting};
use crate::{Done, Stop, stop};
use std::fs;
use std::path::Path;

const MAIN: [&str; 3] = ["rev-parse", "--verify", "refs/heads/main"];

pub fn run(args: &[String]) -> Done {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let workshop = Workshop::find()?;
    match args[..] {
        [] => pin(&workshop),
        ["--check"] => check(&workshop),
        ["--toolchain"] => pin_sources(&workshop),
        ["--toolchain", "--check"] | ["--check", "--toolchain"] => {
            check_sources(&workshop, &read_sources(&workshop, false)?)?;
            check(&workshop)
        }
        _ => stop("usage: pin.sh [--check] [--toolchain]"),
    }
}

fn head(dir: &Path) -> Option<String> {
    git(dir, &["rev-parse", "-q", "--verify", "HEAD"])
}

fn bootstrap(workshop: &Workshop) -> String {
    fs::read_to_string(workshop.root.join("bootstrap.pins")).unwrap_or_default()
}

fn stale(workshop: &Workshop, text: &str) -> Vec<(String, String, String)> {
    let mut stale = Vec::new();
    for line in text.lines() {
        let mut fields = line.split_whitespace();
        let (Some(repo), Some(have)) = (fields.next(), fields.next()) else {
            continue;
        };
        let want = match repo {
            "os" => head(&workshop.os),
            _ => workshop.manifest(repo, "commit").map(String::from),
        };
        if let Some(want) = want.filter(|w| is_commit(have) && !w.is_empty() && w != have) {
            stale.push((repo.into(), have.into(), want));
        }
    }
    stale
}

fn follow() -> Done {
    let workshop = Workshop::find()?;
    let text = bootstrap(&workshop);
    let stale = stale(&workshop, &text);
    if stale.is_empty() {
        return Ok(());
    }
    let mut new = String::new();
    for line in text.lines() {
        let repo = line.split_whitespace().next();
        match stale.iter().find(|(r, ..)| Some(r.as_str()) == repo) {
            Some((repo, _, want)) => new.push_str(&format!("{repo} {want}")),
            None => new.push_str(line),
        }
        new.push('\n');
    }
    replace(&workshop.root.join("bootstrap.pins"), &new)?;
    let moved: Vec<&str> = stale.iter().map(|(repo, ..)| repo.as_str()).collect();
    println!("PIN: bootstrap.pins {}", moved.join(" "));
    Ok(())
}

fn check(workshop: &Workshop) -> Done {
    let mut wrong = Vec::new();
    let clean = |name: &str, dir: &Path| match changes(dir, "all") {
        None => Some(format!("cannot inspect {name}")),
        Some(changes) => (!changes.is_empty()).then(|| format!("{name} has modified or untracked files")),
    };
    let milestone = workshop.milestone()?;
    for repo in workshop.pinned() {
        let dir = workshop.root.join(repo);
        if !dir.join(".git").exists() {
            let from = workshop.manifest(repo, "milestone").and_then(|m| m.parse().ok());
            if from.is_none_or(|from: u32| from <= milestone) {
                wrong.push(format!("{repo} is not cloned"));
            }
            continue;
        }
        let pin = workshop.manifest(repo, "commit").unwrap_or_default();
        let head = head(&dir).unwrap_or_default();
        if head != pin {
            wrong.push(format!("{repo} is at {}, pinned {}", short(&head), short(pin)));
        }
        wrong.extend(clean(repo, &dir));
    }
    wrong.extend(clean("os", &workshop.os));
    for (repo, have, want) in stale(workshop, &bootstrap(workshop)) {
        let (have, want) = (short(&have), short(&want));
        wrong.push(format!(
            "bootstrap.pins has {repo} at {have}, want {want} (run tools/pin.sh)"
        ));
    }
    if wrong.is_empty() {
        println!("PIN: CHECK OK");
        return Ok(());
    }
    failed(&wrong)
}

fn failed(wrong: &[String]) -> Done {
    wrong.iter().for_each(|w| println!("ERROR: pin: {w}"));
    Err(Stop::Failed)
}

fn with_pin(manifest: &str, repo: &str, pin: &str) -> Option<String> {
    let (mut new, mut inside, mut set) = (String::new(), false, false);
    for line in manifest.split_inclusive('\n') {
        if line.starts_with('[') {
            inside = heading(line.trim_end()) == Some(repo);
        }
        let quoted = line
            .split_once('"')
            .and_then(|(key, l)| Some((key, l.split_once('"')?.1)));
        match quoted.filter(|_| inside && setting(line).is_some_and(|(key, _)| key == "commit")) {
            Some((key, rest)) => {
                new.push_str(&format!("{key}\"{pin}\"{rest}"));
                set = true;
            }
            None => new.push_str(line),
        }
    }
    set.then_some(new)
}

fn pin(workshop: &Workshop) -> Done {
    let os = &workshop.os;
    let file = os.join("manifest.toml");
    match git(os, &["status", "--porcelain", "--", "manifest.toml"]) {
        None => return stop("cannot inspect os/manifest.toml"),
        Some(changes) if !changes.is_empty() => return stop("os/manifest.toml has uncommitted changes"),
        Some(_) => {}
    }
    let old = fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
    let mut new = old.clone();
    let (mut moved, mut wrong) = (Vec::new(), Vec::new());
    for repo in workshop.pinned() {
        let dir = workshop.root.join(repo);
        if !dir.join(".git").exists() {
            continue;
        }
        let Some(main) = quiet(&dir, &MAIN) else {
            wrong.push(format!("{repo} has no main"));
            continue;
        };
        match workshop.manifest(repo, "commit") {
            Some(pin) if pin == main => continue,
            None | Some("") => {
                wrong.push(format!("{repo} has no commit value in the manifest"));
                continue;
            }
            Some(_) => {}
        }
        match with_pin(&new, repo, &main) {
            Some(text) => new = text,
            None => return stop(format!("cannot set the pin of {repo} in the manifest")),
        }
        moved.push(repo.as_str());
    }
    if !wrong.is_empty() {
        return failed(&wrong);
    }
    if moved.is_empty() {
        println!("PIN: unchanged");
        return follow();
    }
    let moved = moved.join(" ");
    replace(&file, &new)?;
    let message = format!("Pin {moved}");
    let commit = ["commit", "-q", "-m", &message, "--", "manifest.toml"];
    if git(os, &["add", "manifest.toml"])
        .and_then(|_| git(os, &commit))
        .is_none()
    {
        replace(&file, &old)?;
        quiet(os, &["reset", "-q", "--", "manifest.toml"]);
        return stop("commit in os failed; manifest unchanged");
    }
    println!("PIN: {moved}");
    follow()
}

fn pin_sources(workshop: &Workshop) -> Done {
    read_sources(workshop, true)?;
    let mut pins = Vec::new();
    for repo in SOURCES {
        match git(&workshop.root.join(repo), &MAIN) {
            Some(main) => pins.push((repo, main)),
            None => return stop(format!("{repo} has no local main")),
        }
    }
    check_sources(workshop, &pins)?;
    let text = bootstrap(workshop);
    let mut new = String::new();
    for line in text.lines() {
        let repo = line.split_whitespace().next();
        match pins.iter().find(|(r, _)| Some(*r) == repo) {
            Some((repo, pin)) => new.push_str(&format!("{repo} {pin}\n")),
            None => new.push_str(&format!("{line}\n")),
        }
    }
    for (repo, pin) in pins.iter().filter(|(repo, _)| fields(&text, repo).is_empty()) {
        new.push_str(&format!("{repo} {pin}\n"));
    }
    replace(&workshop.root.join("bootstrap.pins"), &new)?;
    println!("PIN: bootstrap.pins {}", SOURCES.join(" "));
    Ok(())
}
