use crate::workshop::Workshop;
use crate::{Done, Stop, stop};
use std::fs;
use std::path::Path;
use std::process::Command;
use std::thread;

pub fn run(args: &[String]) -> Done {
    let remote = match args {
        [] => false,
        [one] if one == "--remote" => true,
        _ => return stop("usage: landed.sh [--remote]"),
    };
    let workshop = Workshop::find()?;
    let mut places = vec![("workshop", workshop.root.clone())];
    places.extend(workshop.repos.iter().map(|r| (r.as_str(), workshop.root.join(r))));
    places.retain(|(_, dir)| dir.join(".git").exists());
    let found: Vec<(&str, Vec<String>)> = thread::scope(|s| {
        let looks: Vec<_> = places
            .iter()
            .map(|(name, dir)| (*name, s.spawn(move || look(dir, remote))))
            .collect();
        looks
            .into_iter()
            .map(|(name, look)| {
                (
                    name,
                    look.join().unwrap_or_else(|_| vec!["could not be looked at".into()]),
                )
            })
            .collect()
    });
    let mut landed = true;
    for (repo, all) in &found {
        for one in all {
            println!("UNLANDED: {repo}: {one}");
            landed = false;
        }
    }
    if !landed {
        return Err(Stop::Failed);
    }
    println!("LANDED: every repository is on main, pushed, with no other branch or worktree");
    Ok(())
}

fn ask(dir: &Path, program: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(program).args(args).current_dir(dir).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim_end_matches('\n').to_string())
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    ask(dir, "git", args)
}

fn look(dir: &Path, remote: bool) -> Vec<String> {
    let mut found = Vec::new();
    if remote {
        let fetch = [
            "-c",
            "protocol.allow=always",
            "fetch",
            "--quiet",
            "--prune",
            "origin",
            "+refs/heads/*:refs/remotes/origin/*",
        ];
        if git(dir, &fetch).is_none() {
            found.push("cannot fetch origin".into());
        }
    }
    let on = git(dir, &["symbolic-ref", "-q", "--short", "HEAD"]).unwrap_or_else(|| "a detached commit".into());
    if on != "main" {
        found.push(format!("is on {on}, not main"));
    }
    let refs = |under: &str| {
        let named = git(
            dir,
            &[
                "for-each-ref",
                "--format=%(refname)%09%(objectname:short) %(subject)",
                under,
            ],
        );
        let named = named.unwrap_or_default();
        let prefix = format!("{under}/");
        let one = |l: &str| {
            l.split_once('\t')
                .map(|(name, at)| (name.trim_start_matches(&prefix).to_string(), at.to_string()))
        };
        named.lines().filter_map(one).collect::<Vec<_>>()
    };
    for (branch, at) in refs("refs/heads").into_iter().filter(|(b, _)| b != "main") {
        found.push(format!("branch {branch} ({})", at.chars().take(72).collect::<String>()));
    }
    for (branch, _) in refs("refs/remotes/origin")
        .into_iter()
        .filter(|(b, _)| b != "main" && b != "HEAD")
    {
        found.push(format!("remote branch {branch}"));
    }
    let top = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    for tree in git(dir, &["worktree", "list", "--porcelain"])
        .unwrap_or_default()
        .lines()
    {
        if let Some(tree) = tree.strip_prefix("worktree ").filter(|t| Path::new(t) != top) {
            found.push(format!("worktree {tree}"));
        }
    }
    let counts = git(
        dir,
        &[
            "rev-list",
            "--left-right",
            "--count",
            "refs/heads/main...refs/remotes/origin/main",
        ],
    );
    match counts.as_deref().and_then(|c| c.split_once('\t')) {
        Some((ahead, behind)) => {
            if ahead != "0" {
                found.push(format!("main has {ahead} commits origin/main lacks"));
            }
            if behind != "0" {
                found.push(format!("main is behind origin/main by {behind} commit(s)"));
            }
        }
        None => found.push("cannot compare main with origin/main".into()),
    }
    match git(dir, &["status", "--porcelain", "--untracked-files=all"]) {
        None => found.push("cannot inspect working tree".into()),
        Some(changes) if !changes.is_empty() => {
            found.push(format!("{} modified or untracked files", changes.lines().count()));
        }
        Some(_) => {}
    }
    if remote {
        match pull_requests(dir) {
            None => found.push("cannot list open pull requests".into()),
            Some(open) => found.extend(open),
        }
    }
    found
}

fn pull_requests(dir: &Path) -> Option<Vec<String>> {
    let url = git(dir, &["remote", "get-url", "origin"])?;
    let row = ".[] | [.number, .headRefName, .title] | @tsv";
    let list = [
        "pr",
        "list",
        "--repo",
        &url,
        "--state",
        "open",
        "--limit",
        "1000",
        "--json",
        "number,headRefName,title",
    ];
    let open = ask(dir, "gh", &[&list[..], &["--jq", row]].concat())?;
    let one = |l: &str| {
        let mut f = l.splitn(3, '\t');
        Some(format!(
            "open pull request #{} ({}): {}",
            f.next()?,
            f.next()?,
            f.next()?
        ))
    };
    Some(open.lines().filter_map(one).collect())
}
