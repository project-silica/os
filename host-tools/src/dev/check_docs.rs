use crate::files::{under, walk};
use crate::workshop::Workshop;
use crate::{Done, Stop, stop};
use std::fs;
use std::path::Path;
use std::process::Command;

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        println!("usage: check-docs.sh");
        return stop(format!("unknown argument: {arg}"));
    }
    let workshop = Workshop::find()?;
    let mut bad = unsafe_modules(&workshop.root);
    bad.extend(copied_sources(&workshop.root));
    for repo in &workshop.repos {
        bad.extend(references(&workshop.root, repo));
    }
    bad.iter().for_each(|b| println!("ERROR: check-docs: {b}"));
    if !bad.is_empty() {
        return Err(Stop::Failed);
    }
    println!("CHECK-DOCS: OK");
    Ok(())
}

fn cells(line: &str) -> Vec<&str> {
    line.split('|').skip(1).map(str::trim).collect()
}

fn unsafe_modules(root: &Path) -> Vec<String> {
    let file = "spec/UNSAFE_MODULES.md";
    let Ok(text) = fs::read_to_string(root.join(file)) else {
        return vec![format!("{file}: missing machine-parsed unsafe allowlist")];
    };
    let row = |l: &str| l.starts_with('|') && cells(l).len() > 1;
    let heading = |l: &str| row(l) && cells(l)[..2] == ["Repo", "Path"];
    let ruler = |l: &str| {
        row(l)
            && cells(l)[..2]
                .iter()
                .all(|c| !c.is_empty() && c.bytes().all(|b| b == b'-'))
    };
    if !text.lines().any(heading) || !text.lines().any(ruler) {
        return vec![format!(
            "{file}: missing markdown table header/separator (| Repo | Path | ...)"
        )];
    }
    let mut bad = Vec::new();
    for (number, line) in (1..)
        .zip(text.lines())
        .filter(|(_, l)| l.starts_with('|') && !heading(l) && !ruler(l))
    {
        let cells = cells(line);
        if cells.len() < 4 {
            bad.push(format!("{file}: line {number}: expected 3 table columns"));
            continue;
        }
        let (repo, path) = (cells[0], cells[1]);
        let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b);
        if repo.is_empty() || !repo.bytes().all(plain) {
            bad.push(format!("{file}: line {number}: invalid repo name \"{repo}\""));
        }
        if path.split('`').nth(1).is_none_or(str::is_empty) || path.matches('`').count() < 2 {
            bad.push(format!("{file}: line {number}: missing backticked path in \"{path}\""));
        }
    }
    bad
}

fn copied_sources(root: &Path) -> Vec<String> {
    let mut bad = Vec::new();
    walk(&root.join("docs"), &|_| true, &mut |doc| {
        if doc.extension().is_none_or(|e| e != "md") {
            return;
        }
        let text = fs::read_to_string(doc).unwrap_or_default();
        let name = under(doc, root).display();
        let mut open: Option<(usize, &str, String)> = None;
        for (number, line) in (1..).zip(text.lines()) {
            match &mut open {
                None => {
                    let path = line
                        .strip_prefix("```rust file=")
                        .filter(|p| !p.is_empty() && !p.contains(' '));
                    open = path.map(|p| (number, p, String::new()));
                }
                Some((start, path, copy)) if line.starts_with("```") => {
                    let source = fs::read_to_string(root.join(*path)).unwrap_or_default();
                    if source.is_empty() {
                        bad.push(format!(
                            "{name}: line {start}: file={path}: no such file (or it is empty)"
                        ));
                    } else if source.trim_end_matches('\n') != copy.trim_end_matches('\n') {
                        let copy = "(copy the file into the doc)";
                        bad.push(format!("{name}: line {start}: the block differs from {path} {copy}"));
                    }
                    open = None;
                }
                Some((_, _, copy)) => {
                    copy.push_str(line);
                    copy.push('\n');
                }
            }
        }
    });
    bad
}

fn documents_named(line: &str) -> Vec<&str> {
    let word = |b: u8| b.is_ascii_alphanumeric() || b == b'_';
    let bytes = line.as_bytes();
    let mut named = Vec::new();
    for (at, _) in ["spec/", "docs/"].iter().flat_map(|d| line.match_indices(d)) {
        let stem = at + 5;
        let end = stem + bytes[stem..].iter().take_while(|b| word(**b) || **b == b'-').count();
        let kind = ["md", "toml"]
            .iter()
            .find(|k| line[end..].strip_prefix('.').is_some_and(|r| r.starts_with(**k)));
        let Some(kind) = kind else { continue };
        let after = end + 1 + kind.len();
        let whole = end > stem && (at == 0 || !word(bytes[at - 1])) && bytes.get(after).is_none_or(|b| !word(*b));
        if whole {
            named.push(&line[at..after]);
        }
    }
    named
}

fn references(root: &Path, repo: &str) -> Vec<String> {
    let dir = root.join(repo);
    if !dir.join(".git").exists() {
        return Vec::new();
    }
    let list = Command::new("git").args(["ls-files", "-z"]).current_dir(&dir).output();
    let list = match list {
        Ok(list) if list.status.success() => String::from_utf8_lossy(&list.stdout).into_owned(),
        _ => return vec![format!("{repo}: git cannot list its files")],
    };
    let mut bad = Vec::new();
    for file in list.split('\0').filter(|f| !f.is_empty() && !f.starts_with("vendor/")) {
        let path = dir.join(file);
        if fs::symlink_metadata(&path).is_ok_and(|m| m.is_symlink()) {
            continue;
        }
        let Ok(bytes) = fs::read(&path) else { continue };
        if bytes.iter().take(8000).any(|b| *b == 0) {
            continue;
        }
        for (number, line) in (1..).zip(String::from_utf8_lossy(&bytes).lines()) {
            for doc in documents_named(line) {
                if !root.join(doc).exists() && !dir.join(doc).exists() {
                    bad.push(format!("{repo}/{file}:{number}: names {doc}, which does not exist"));
                }
            }
        }
    }
    bad
}

#[cfg(test)]
mod tests {
    use super::documents_named;

    #[test]
    fn a_document_is_named_by_its_whole_path() {
        let line = "see `S/A_b-1.md`, xS/B.md, D/C.toml. D/D.mdx S/.md D/é.md"
            .replace("S/", "spec/")
            .replace("D/", "docs/");
        assert_eq!(
            documents_named(&line),
            [concat!("spec", "/A_b-1.md"), concat!("docs", "/C.toml")]
        );
    }
}
