use crate::cargo::metadata;
use crate::files::{Scratch, entries, put, replace};
use crate::git::{git, quiet};
use crate::pins::{SOURCES, changes, check_sources, clone_source, read_sources, short};
use crate::workshop::{Out, Workshop};
use crate::{Done, Stop, stop};
use std::fs;
use std::path::Path;

const ANY_REMOTE: [&str; 2] = ["-c", "protocol.allow=always"];

pub fn run(args: &[String]) -> Done {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let (update, toolchain) = match args[..] {
        [] => (false, false),
        ["--update"] => (true, false),
        ["--toolchain"] => (false, true),
        _ => return stop("usage: sync.sh [--update|--toolchain]"),
    };
    let workshop = Workshop::find()?;
    let sources = if toolchain {
        read_sources(&workshop, false)?
    } else {
        Vec::new()
    };
    let out = workshop.out()?;
    let mut good = true;
    for repo in workshop.pinned() {
        if let Err(why) = clone(&workshop, &out, repo, update) {
            println!("ERROR: sync: {why}");
            good = false;
        }
    }
    if toolchain && good {
        for repo in SOURCES {
            if fs::symlink_metadata(workshop.root.join(repo)).is_ok() {
                continue;
            }
            clone_source(&workshop, &out, repo, &sources)?;
            let pin = sources.iter().find(|(r, _)| *r == repo).map_or("", |(_, pin)| pin);
            println!("sync: cloned {repo} at {}", short(pin));
        }
        check_sources(&workshop, &sources)?;
    }
    if out.dir == workshop.root.join("target") {
        replace(&out.dir.join("cargo-patch.toml"), &cargo_patch(&workshop))?;
        println!("sync: wrote target/cargo-patch.toml");
    }
    if !good {
        return Err(Stop::Failed);
    }
    say_heads(&workshop)?;
    println!("SYNC: OK");
    Ok(())
}

fn clone(workshop: &Workshop, out: &Out, repo: &str, update: bool) -> Result<(), String> {
    let of = |key| workshop.manifest(repo, key).unwrap_or_default();
    let (url, pin) = (of("url"), of("commit"));
    let dir = workshop.root.join(repo);
    if dir.join(".git").exists() {
        if update && quiet(&dir, &[&ANY_REMOTE[..], &["fetch", "--quiet", url]].concat()).is_none() {
            println!("SKIP: sync: cannot fetch {repo} (no network?)");
        }
        if !pin.is_empty() && quiet(&dir, &["cat-file", "-e", &format!("{pin}^{{commit}}")]).is_none() {
            return Err(format!("{repo} lacks pinned commit {pin}"));
        }
        return Ok(());
    }
    if of("milestone").parse().unwrap_or(0) > workshop.milestone()? {
        return Ok(());
    }
    let taken = fs::symlink_metadata(&dir).is_ok_and(|m| !m.is_dir());
    if taken || !entries(&dir).is_empty() {
        let dir = dir.display();
        return Err(format!("{dir} exists and is not a clone of {repo}; move it away"));
    }
    if !clone_at_pin(out, repo, url, pin, &dir) {
        return Err(format!("cannot clone {repo} from {url}"));
    }
    println!("sync: cloned {repo} at {}", short(pin));
    Ok(())
}

fn clone_at_pin(out: &Out, repo: &str, url: &str, pin: &str, dir: &Path) -> bool {
    let Ok(stage) = Scratch::new(&out.dir.join("runs"), &format!("checkout-{repo}")) else {
        return false;
    };
    let clone = ["clone", "--quiet", "--no-checkout", url, "."];
    quiet(&stage.0, &[&ANY_REMOTE[..], &clone].concat()).is_some()
        && quiet(&stage.0, &["checkout", "--quiet", "-B", "main", pin]).is_some()
        && put(&stage.0, dir)
}

fn cargo_patch(workshop: &Workshop) -> String {
    let mut text = String::new();
    for repo in workshop.pinned() {
        let dir = workshop.root.join(repo);
        let manifest = dir.join("Cargo.toml");
        if !manifest.is_file() {
            continue;
        }
        let Some(all) = metadata(&dir, &manifest) else {
            println!("SKIP: sync: cargo cannot read {repo}, so target/cargo-patch.toml leaves it out");
            continue;
        };
        let packages = all.list("packages");
        if packages.is_empty() {
            continue;
        }
        let url = workshop.manifest(repo, "url").unwrap_or_default();
        text.push_str(&format!("[patch.\"{url}\"]\n"));
        for package in packages {
            if let (Some(name), Some(at)) = (package.text("name"), package.text("manifest_path")) {
                let at = Path::new(at).parent().unwrap_or(&dir).display();
                text.push_str(&format!("{name} = {{ path = \"{at}\" }}\n"));
            }
        }
    }
    text
}

fn say_heads(workshop: &Workshop) -> Result<(), String> {
    let mut places = vec![("workshop", workshop.root.clone())];
    places.extend(workshop.repos.iter().map(|r| (r.as_str(), workshop.root.join(r))));
    for (repo, dir) in places.iter().filter(|(_, dir)| dir.join(".git").exists()) {
        let head = git(dir, &["rev-parse", "--verify", "HEAD"]).ok_or(format!("cannot identify {repo}"))?;
        let changes = changes(dir, "normal").ok_or(format!("cannot inspect {repo}"))?;
        let modified = if changes.is_empty() { "" } else { " modified" };
        println!("sync: HEAD {repo} {head}{modified}");
    }
    Ok(())
}
