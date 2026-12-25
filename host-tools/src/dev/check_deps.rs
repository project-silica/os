use crate::files::{under, walk};
use crate::json::Json;
use crate::sha256;
use crate::workshop::Workshop;
use crate::{Done, Stop, stop};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;

const LAW: &str = "(not allowed: spec/SPEC.md section 4, Dependencies)";
const FOR_PROGRAMS: [&str; 3] = ["libsys", "silica-formats", "silica-accel"];

struct Repos {
    dirs: Vec<(String, PathBuf)>,
    urls: HashMap<String, String>,
}

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        println!("usage: check-deps.sh");
        return stop(format!("unknown argument: {arg}"));
    }
    let workshop = Workshop::find()?;
    let dir = |r: &String| Some((r.clone(), fs::canonicalize(workshop.root.join(r)).ok()?));
    let url = |r: &String| Some((plain_url(workshop.manifest(r, "url")?), r.clone()));
    let repos = Repos {
        dirs: workshop.repos.iter().filter_map(dir).collect(),
        urls: workshop.repos.iter().filter_map(url).collect(),
    };
    let lines: Vec<Vec<String>> = thread::scope(|s| {
        let looks: Vec<_> = repos
            .dirs
            .iter()
            .map(|(name, dir)| s.spawn(|| repos.check(name, dir)))
            .collect();
        let look = |l: thread::ScopedJoinHandle<Vec<String>>| {
            l.join()
                .unwrap_or_else(|_| vec!["ERROR: check-deps: a check stopped".into()])
        };
        looks.into_iter().map(look).collect()
    });
    let lines = lines.concat();
    lines.iter().for_each(|l| println!("{l}"));
    if lines.iter().any(|l| l.starts_with("ERROR")) {
        return Err(Stop::Failed);
    }
    println!("CHECK-DEPS: OK");
    Ok(())
}

fn plain_url(url: &str) -> String {
    let url = url.strip_prefix("git+").unwrap_or(url).to_lowercase();
    let url = url.split(['?', '#']).next().unwrap_or("");
    let url = url.split_once("://").map_or(url, |(_, rest)| rest);
    let url = url.split_once('@').map_or(url, |(_, rest)| rest);
    let url = url.strip_prefix("www.").unwrap_or(url).trim_end_matches('/');
    url.strip_suffix(".git")
        .unwrap_or(url)
        .trim_end_matches('/')
        .to_string()
}

fn allowed(from: &str, to: &str, package: &str) -> bool {
    match (from, to) {
        ("idl", _) | (_, "os" | "workshop") => false,
        ("kernel", _) => to == "idl",
        ("os", _) | (_, "idl") => true,
        (_, "kernel") => FOR_PROGRAMS.contains(&package),
        _ => false,
    }
}

fn error(what: String) -> String {
    format!("ERROR: check-deps: {what}")
}

impl Repos {
    fn of_url(&self, url: &str) -> Option<String> {
        let url = plain_url(url);
        let ours = || {
            Some(
                url.strip_prefix("github.com/project-silica/")?
                    .split('/')
                    .next()?
                    .to_string(),
            )
        };
        self.urls.get(&url).cloned().or_else(ours)
    }

    fn check(&self, repo: &str, dir: &Path) -> Vec<String> {
        let mut said = vendored(repo, dir);
        let root = dir.join("Cargo.toml");
        if !root.is_file() {
            return said;
        }
        let mut manifests = Vec::new();
        let into = |name: &str| ![".git", "target", "vendor", "node_modules"].contains(&name);
        walk(dir, &into, &mut |f| {
            if f.ends_with("Cargo.toml") && f != root {
                manifests.push(f.to_path_buf());
            }
        });
        let mut seen = HashSet::new();
        for manifest in std::iter::once(root.clone()).chain(manifests) {
            if seen.contains(&manifest) {
                continue;
            }
            let Some(packages) = metadata(dir, &manifest) else {
                if manifest == root {
                    said.push(error(format!("{repo}: cargo metadata failed")));
                } else {
                    let name = under(&manifest, dir).display();
                    said.push(format!("WARNING: check-deps: {repo}: cannot read {name}, skipped"));
                }
                continue;
            };
            for package in packages.list("packages") {
                seen.extend(package.text("manifest_path").map(PathBuf::from));
                for dependency in package.list("dependencies") {
                    said.extend(
                        self.judge(repo, dir, package.text("name").unwrap_or("?"), dependency)
                            .map(error),
                    );
                }
            }
        }
        said
    }

    fn judge(&self, repo: &str, dir: &Path, package: &str, dependency: &Json) -> Option<String> {
        let name = dependency.text("name").unwrap_or("?");
        if repo == "kernel" && name == "silica-accel" {
            let rule = "which is for programs only (not allowed: tools/check-deps.sh)";
            return Some(format!("{repo}/{package} depends on silica-accel, {rule}"));
        }
        let to = if let Some(path) = dependency.text("path") {
            let path = fs::canonicalize(path).unwrap_or_else(|_| PathBuf::from(path));
            if path.starts_with(dir) {
                return None;
            }
            match self.dirs.iter().find(|(_, d)| path.starts_with(d)) {
                Some((to, _)) => to.clone(),
                None => {
                    let place = "leaves the repository for a place that is no repository of the workshop";
                    return Some(format!(
                        "{repo}/{package}: path dependency {name} {place} ({})",
                        path.display()
                    ));
                }
            }
        } else {
            self.of_url(dependency.text("source")?.strip_prefix("git+")?)?
        };
        (!allowed(repo, &to, name)).then(|| format!("{repo}/{package} depends on {to}/{name} {LAW}"))
    }
}

fn metadata(dir: &Path, manifest: &Path) -> Option<Json> {
    let args = [
        "metadata",
        "--no-deps",
        "--format-version",
        "1",
        "--offline",
        "--manifest-path",
    ];
    let out = Command::new("cargo")
        .args(args)
        .arg(manifest)
        .current_dir(dir)
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| Json::parse(&String::from_utf8_lossy(&out.stdout)))
        .flatten()
}

fn value<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    line.strip_prefix(key)?.strip_prefix(" = \"")?.strip_suffix('"')
}

fn vendored(repo: &str, dir: &Path) -> Vec<String> {
    let mut said = Vec::new();
    let mut locks = Vec::new();
    walk(
        dir,
        &|n| ![".git", "target", "vendor", "node_modules"].contains(&n),
        &mut |f| {
            if f.ends_with("Cargo.lock") {
                locks.push(f.to_path_buf());
            }
        },
    );
    if locks.is_empty() {
        return said;
    }
    let mut known = HashSet::new();
    for lock in &locks {
        let text = fs::read_to_string(lock).unwrap_or_default();
        for package in text.split("[[package]]").skip(1) {
            let field = |key| package.lines().find_map(|l| value(l, key));
            match field("checksum") {
                Some(sum) => known.extend([sum.to_string()]),
                None if field("source").is_some_and(|s| s.starts_with("registry")) => {
                    let (lock, name) = (under(lock, dir).display(), field("name").unwrap_or("?"));
                    said.push(error(format!("{repo}: {lock}: \"{name}\" has no checksum")));
                }
                None => {}
            }
        }
    }
    let mut crates = Vec::new();
    walk(dir, &|n| ![".git", "target", "node_modules"].contains(&n), &mut |f| {
        if f.ends_with(".cargo-checksum.json") && f.iter().any(|p| p == "vendor") {
            crates.extend(f.parent().map(Path::to_path_buf));
        }
    });
    for vendored in crates {
        said.extend(
            published(&vendored, &known)
                .into_iter()
                .map(|(file, what)| error(format!("{repo}: {} {what}", under(&file, dir).display()))),
        );
    }
    said
}

fn published(dir: &Path, known: &HashSet<String>) -> Vec<(PathBuf, String)> {
    let mut bad = Vec::new();
    let list = dir.join(".cargo-checksum.json");
    let listed = fs::read_to_string(&list)
        .ok()
        .and_then(|t| Json::parse(&t))
        .unwrap_or(Json::Null);
    let sum = listed.text("package").unwrap_or("-");
    if !known.contains(sum) {
        bad.push((
            dir.to_path_buf(),
            format!("is not a package any Cargo.lock names (checksum: {sum})"),
        ));
    }
    let mut files = BTreeSet::new();
    walk(dir, &|_| true, &mut |f| files.extend([f.to_path_buf()]));
    files.remove(&list);
    let sums: HashMap<PathBuf, &Json> = match listed.get("files") {
        Some(Json::Map(all)) => all.iter().map(|(name, sum)| (dir.join(name), sum)).collect(),
        _ => HashMap::new(),
    };
    if sums.is_empty() {
        for file in files.into_iter().filter(|f| !f.ends_with("Cargo.toml")) {
            let text = String::from_utf8_lossy(&fs::read(&file).unwrap_or_default()).into_owned();
            if text
                .lines()
                .any(|l| !l.split("//").next().unwrap_or("").trim().is_empty())
            {
                bad.push((file, "is code in a crate that lists no files".into()));
            }
        }
        return bad;
    }
    files.extend(sums.keys().cloned());
    for file in files {
        let sum = fs::read(&file).ok().map(|bytes| Json::Text(sha256::hex(&bytes)));
        if sum.is_none() || sum.as_ref() != sums.get(&file).copied() {
            bad.push((file, "is not the published file".into()));
        }
    }
    bad
}
