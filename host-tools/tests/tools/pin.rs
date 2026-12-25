use crate::bench::{Bench, Ran, git};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

const MANIFEST: &str = "ws/os/manifest.toml";
const PINS: &str = "ws/bootstrap.pins";
const CLONED: [&str; 3] = ["spec", "idl", ".github"];

struct Shop(Bench);

fn commit(dir: &Path, file: &str, text: &str) {
    fs::write(dir.join(file), format!("{text}\n")).unwrap();
    git(dir, &["add", file]);
    git(dir, &["commit", "-qm", text]);
}

fn files(dir: &Path, all: &mut String) {
    let mut entries: Vec<_> = fs::read_dir(dir).unwrap().map(|e| e.unwrap().path()).collect();
    entries.sort();
    for entry in entries {
        if entry.ends_with(".git") || entry.ends_with("target") {
            continue;
        }
        if entry.is_dir() {
            files(&entry, all);
        } else {
            let text = fs::read(&entry).unwrap();
            all.push_str(&format!("{} {:?}\n", entry.display(), String::from_utf8_lossy(&text)));
        }
    }
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        for who in ["AUTHOR", "COMMITTER"] {
            b.env.push((format!("GIT_{who}_NAME"), "t".into()));
            b.env.push((format!("GIT_{who}_EMAIL"), "t@t.invalid".into()));
        }
        let shop = Shop(b);
        let mut manifest = "nightly = \"none\"\n".to_string();
        for repo in CLONED {
            shop.create(repo);
            let named = if repo == ".github" { "\".github\"" } else { repo };
            let first = git(&shop.dir(repo), &["rev-parse", "HEAD~1"]);
            manifest.push_str(&format!(
                "\n[repos.{named}]\nurl = \"https://example.invalid/{repo}\"\nmilestone = 0\ncommit = \"{first}\"  # old\n"
            ));
        }
        let none = "a".repeat(40);
        manifest.push_str(&format!(
            "\n[repos.kernel]\nurl = \"https://example.invalid/kernel\"\nmilestone = 1\ncommit = \"{none}\"\n"
        ));
        shop.0.write(MANIFEST, &manifest);
        fs::set_permissions(shop.0.at(MANIFEST), fs::Permissions::from_mode(0o664)).unwrap();
        let os = shop.dir("os");
        git(&os, &["init", "-q"]);
        fs::write(os.join("README"), "tools\n").unwrap();
        git(&os, &["add", "-A"]);
        git(&os, &["commit", "-qm", "base"]);
        CLONED.iter().for_each(|r| commit(&shop.dir(r), "f", "three"));
        shop
    }

    fn dir(&self, repo: &str) -> std::path::PathBuf {
        self.0.at("ws").join(repo)
    }

    fn create(&self, repo: &str) {
        let dir = self.dir(repo);
        fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q"]);
        commit(&dir, "f", &format!("{repo} one"));
        commit(&dir, "f", &format!("{repo} two"));
    }

    fn main(&self, repo: &str) -> String {
        git(&self.dir(repo), &["rev-parse", "refs/heads/main"])
    }

    fn pinned(&self, repo: &str) -> String {
        let text = fs::read_to_string(self.0.at(MANIFEST)).unwrap();
        let heading = [format!("[repos.{repo}]\n"), format!("[repos.\"{repo}\"]\n")];
        let section = heading.iter().find_map(|h| text.split_once(h.as_str())).unwrap().1;
        let commit = section.lines().find_map(|l| l.strip_prefix("commit = \"")).unwrap();
        commit.split('"').next().unwrap().to_string()
    }

    fn bootstrap(&self, repo: &str) -> Option<String> {
        let text = fs::read_to_string(self.0.at(PINS)).unwrap();
        text.lines()
            .find_map(|l| l.strip_prefix(&format!("{repo} ")))
            .map(String::from)
    }

    fn commits(&self) -> usize {
        git(&self.dir("os"), &["rev-list", "--count", "HEAD"]).parse().unwrap()
    }

    fn everything(&self) -> String {
        let mut all = String::new();
        files(&self.0.at("ws"), &mut all);
        for repo in ["spec", "idl", ".github", "kernel", "os"] {
            let dir = self.dir(repo);
            if dir.join(".git/HEAD").exists() && !dir.join(".git/index.broken").exists() {
                all.push_str(&fs::read_to_string(dir.join(".git/HEAD")).unwrap());
                all.push_str(&git(&dir, &["for-each-ref"]));
                all.push_str(&git(&dir, &["status", "--porcelain", "--untracked-files=all"]));
            }
        }
        all
    }

    fn right(&self, args: &[&str], last: &str) -> Ran {
        let ran = self.0.run(&[&["pin"], args].concat());
        assert_eq!((ran.code, ran.out.lines().last()), (0, Some(last)), "{}", ran.out);
        assert!(!ran.out.contains("ERROR:"), "{}", ran.out);
        ran
    }

    fn wrong(&self, args: &[&str], code: i32, says: &[&str]) {
        let before = self.everything();
        let ran = self.0.run(&[&["pin"], args].concat());
        assert_eq!(ran.code, code, "{}", ran.out);
        let errors: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("ERROR: pin: ")).collect();
        assert_eq!(errors.len(), says.len(), "{}", ran.out);
        for (error, says) in errors.iter().zip(says) {
            assert!(error.contains(says), "{says:?} in {error}");
        }
        assert!(!ran.out.contains("CHECK OK"), "{}", ran.out);
        assert_eq!(self.everything(), before, "something changed on an error");
    }
}

fn without_pins(manifest: &str) -> String {
    let line = |l: &str| match l.strip_prefix("commit = \"") {
        Some(rest) => format!("commit = X{}\n", &rest[40..]),
        None => format!("{l}\n"),
    };
    manifest.lines().map(line).collect()
}

#[test]
fn every_cloned_repository_is_pinned_at_its_main_in_one_commit() {
    let shop = Shop::new("pin-all");
    let os = shop.dir("os");
    let before = fs::read_to_string(shop.0.at(MANIFEST)).unwrap();
    fs::write(os.join("README"), "dirty\n").unwrap();
    fs::write(os.join("staged.txt"), "staged\n").unwrap();
    git(&os, &["add", "staged.txt"]);
    let commits = shop.commits();
    shop.right(&[], "PIN: spec idl .github");
    for repo in CLONED {
        assert_eq!(shop.pinned(repo), shop.main(repo), "{repo}");
        assert_eq!(git(&shop.dir(repo), &["status", "--porcelain"]), "", "{repo}");
    }
    assert_eq!(shop.pinned("kernel"), "a".repeat(40));
    let after = fs::read_to_string(shop.0.at(MANIFEST)).unwrap();
    assert_eq!(without_pins(&after), without_pins(&before));
    assert_eq!(after.matches("\"  # old\n").count(), 3);
    let mode = fs::metadata(shop.0.at(MANIFEST)).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o664);
    assert_eq!(shop.commits(), commits + 1);
    assert_eq!(git(&os, &["log", "-1", "--format=%s"]), "Pin spec idl .github");
    assert_eq!(git(&os, &["show", "--name-only", "--format=", "HEAD"]), "manifest.toml");
    assert_eq!(git(&os, &["diff", "--name-only"]), "README");
    assert_eq!(git(&os, &["diff", "--cached", "--name-only"]), "staged.txt");
}

#[test]
fn only_what_moved_on_main_is_pinned_again() {
    let shop = Shop::new("pin-again");
    shop.right(&[], "PIN: spec idl .github");
    let before = (shop.commits(), shop.everything());
    shop.right(&[], "PIN: unchanged");
    assert_eq!((shop.commits(), shop.everything()), before);
    let spec = shop.dir("spec");
    git(&spec, &["checkout", "-q", "-b", "side"]);
    commit(&spec, "f", "side");
    git(&spec, &["checkout", "-q", "--detach", "main"]);
    commit(&shop.dir("idl"), "f", "four");
    shop.right(&[], "PIN: idl");
    assert_eq!(shop.pinned("idl"), shop.main("idl"));
    assert_eq!(shop.pinned("spec"), shop.main("spec"));
    shop.create("kernel");
    shop.right(&[], "PIN: kernel");
    assert_eq!(shop.pinned("kernel"), shop.main("kernel"));
    let subject = git(&shop.dir("os"), &["log", "-1", "--format=%s"]);
    assert_eq!(subject, "Pin kernel");
}

#[test]
fn a_pin_that_cannot_be_made_changes_nothing() {
    let shop = Shop::new("pin-refused");
    let (os, idl) = (shop.dir("os"), shop.dir("idl"));
    let manifest = fs::read_to_string(shop.0.at(MANIFEST)).unwrap();
    shop.0.write(MANIFEST, &format!("{manifest}# edit\n"));
    shop.wrong(&[], 2, &["uncommitted"]);
    git(&os, &["checkout", "-q", "--", "manifest.toml"]);
    git(&idl, &["branch", "-m", "main", "other"]);
    shop.wrong(&[], 1, &["idl has no main"]);
    git(&idl, &["branch", "-m", "other", "main"]);
    let lock = os.join(".git/index.lock");
    fs::write(&lock, "").unwrap();
    shop.wrong(&[], 2, &["commit in os failed"]);
    fs::remove_file(&lock).unwrap();
    assert_eq!(git(&os, &["status", "--porcelain"]), "");
    let hook = os.join(".git/hooks/pre-commit");
    fs::create_dir_all(hook.parent().unwrap()).unwrap();
    fs::write(&hook, "#!/bin/sh\nexit 1\n").unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
    shop.wrong(&[], 2, &["commit in os failed"]);
    assert_eq!(git(&os, &["status", "--porcelain"]), "");
    fs::remove_file(&hook).unwrap();
    shop.right(&[], "PIN: spec idl .github");
}

#[test]
fn a_repository_whose_pin_has_no_place_in_the_manifest_is_an_error() {
    let shop = Shop::new("pin-no-place");
    let manifest = fs::read_to_string(shop.0.at(MANIFEST)).unwrap();
    let old = format!("commit = \"{}\"  # old\n", shop.pinned("idl"));
    for (line, code, says) in [
        ("", 1, "idl has no commit value"),
        ("commit = none\n", 2, "cannot set the pin of idl"),
    ] {
        shop.0.write(MANIFEST, &manifest.replace(&old, line));
        git(&shop.dir("os"), &["commit", "-qam", "no pin"]);
        shop.wrong(&[], code, &[says]);
    }
}

#[test]
fn arguments_it_does_not_know_are_refused() {
    let shop = Shop::new("pin-arguments");
    for args in [
        &["--bogus"][..],
        &["--check", "extra"],
        &["pin"],
        &["--check", "--check"],
        &["--toolchain", "--check", "--check"],
        &[""],
    ] {
        shop.wrong(args, 2, &["usage: pin.sh [--check] [--toolchain]"]);
    }
}

#[test]
fn a_check_names_each_clone_that_is_not_its_pin() {
    let shop = Shop::new("pin-check");
    let (spec, idl, os) = (shop.dir("spec"), shop.dir("idl"), shop.dir("os"));
    shop.right(&[], "PIN: spec idl .github");
    let before = shop.everything();
    shop.right(&["--check"], "PIN: CHECK OK");
    assert_eq!(shop.everything(), before);
    git(&spec, &["checkout", "-q", "--detach", &shop.pinned("spec")]);
    shop.right(&["--check"], "PIN: CHECK OK");
    commit(&idl, "f", "five");
    let ahead = format!(
        "idl is at {}, pinned {}",
        &shop.main("idl")[..12],
        &shop.pinned("idl")[..12]
    );
    shop.wrong(&["--check"], 1, &[&ahead]);
    git(&idl, &["reset", "-q", "--hard", "HEAD~1"]);
    fs::write(spec.join("f"), "changed\n").unwrap();
    fs::write(shop.dir(".github").join("untracked"), "u\n").unwrap();
    fs::write(os.join("untracked"), "u\n").unwrap();
    let modified = ["spec has modified", ".github has modified", "os has modified"];
    shop.wrong(&["--check"], 1, &modified);
    git(&spec, &["checkout", "-q", "--", "f"]);
    fs::remove_file(shop.dir(".github").join("untracked")).unwrap();
    fs::remove_file(os.join("untracked")).unwrap();
    let manifest = fs::read_to_string(shop.0.at(MANIFEST)).unwrap();
    shop.0.write(MANIFEST, &format!("{manifest}# x\n"));
    shop.wrong(&["--check"], 1, &["os has modified"]);
    git(&os, &["checkout", "-q", "--", "manifest.toml"]);
    fs::rename(&idl, shop.0.at("idl.away")).unwrap();
    fs::create_dir(&idl).unwrap();
    git(&idl, &["init", "-q"]);
    shop.wrong(&["--check"], 1, &["idl is at , pinned "]);
}

#[test]
fn a_check_wants_a_clone_from_its_milestone_on() {
    let shop = Shop::new("pin-milestone");
    shop.right(&[], "PIN: spec idl .github");
    shop.0.write("ws/MILESTONE", "1\n");
    shop.wrong(&["--check"], 1, &["kernel is not cloned"]);
    shop.0.write("ws/MILESTONE", "0\n");
    shop.right(&["--check"], "PIN: CHECK OK");
    fs::remove_file(shop.0.at("ws/MILESTONE")).unwrap();
    shop.right(&["--check"], "PIN: CHECK OK");
    shop.0.write("ws/MILESTONE", "soon\n");
    shop.wrong(&["--check"], 2, &["\"soon\" is not a number"]);
}

#[test]
fn the_pins_of_the_workshop_follow_the_manifest() {
    let shop = Shop::new("pin-bootstrap");
    let old = "a".repeat(40);
    let pins = format!("# pins\nspec {old}\nidl {old}\nos {old}\nother keepme\n");
    shop.0.write("pins", &pins);
    fs::remove_file(shop.0.at(PINS)).unwrap();
    std::os::unix::fs::symlink("../pins", shop.0.at(PINS)).unwrap();
    shop.right(&[], "PIN: bootstrap.pins spec idl os");
    for repo in ["spec", "idl"] {
        assert_eq!(shop.bootstrap(repo), Some(shop.pinned(repo)));
    }
    assert_eq!(shop.bootstrap("os"), Some(shop.main("os")));
    assert_eq!(shop.bootstrap("other").as_deref(), Some("keepme"));
    assert!(
        fs::read_to_string(shop.0.at("pins"))
            .unwrap()
            .starts_with("# pins\nspec ")
    );
    assert!(fs::symlink_metadata(shop.0.at(PINS)).unwrap().is_symlink());
    assert_eq!(shop.bootstrap(".github"), None);
    shop.right(&["--check"], "PIN: CHECK OK");
    let text = fs::read_to_string(shop.0.at(PINS)).unwrap();
    let behind = text.replace(&format!("idl {}", shop.pinned("idl")), &format!("idl {old}"));
    shop.0.write(PINS, &behind);
    let stale = format!(
        "bootstrap.pins has idl at aaaaaaaaaaaa, want {}",
        &shop.pinned("idl")[..12]
    );
    shop.wrong(&["--check"], 1, &[&stale]);
    let ran = shop.right(&[], "PIN: bootstrap.pins idl");
    assert!(ran.out.starts_with("PIN: unchanged\n"), "{}", ran.out);
    assert_eq!(fs::read_to_string(shop.0.at(PINS)).unwrap(), text);
}

#[test]
fn a_repository_git_cannot_read_is_not_clean() {
    let shop = Shop::new("pin-unreadable");
    shop.right(&[], "PIN: spec idl .github");
    fs::write(shop.dir("idl").join(".git/index"), "broken").unwrap();
    fs::write(shop.dir("idl").join(".git/index.broken"), "").unwrap();
    shop.wrong(&["--check"], 1, &["cannot inspect idl"]);
}
