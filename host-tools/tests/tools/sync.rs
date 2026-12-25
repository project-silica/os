use crate::bench::{Bench, Ran, git, rust_homes};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};

const PATCH: &str = "ws/target/cargo-patch.toml";
const HOOK: &str = "hooks/post-checkout";

struct Shop {
    b: Bench,
    alpha: String,
    dot: String,
    later: String,
}

fn commit(dir: &Path, what: &str) -> String {
    git(dir, &["add", "-A"]);
    git(dir, &["commit", "-qm", what]);
    git(dir, &["rev-parse", "HEAD"])
}

fn remote(b: &Bench, name: &str, package: Option<&str>) -> String {
    let at = format!("remotes/{name}");
    b.write(&format!("{at}/README.md"), &format!("# {name}\n"));
    if let Some(package) = package {
        let manifest = format!("[package]\nname = \"{package}\"\nversion = \"0.1.0\"\nedition = \"2021\"\n");
        b.write(&format!("{at}/Cargo.toml"), &manifest);
        b.write(&format!("{at}/src/lib.rs"), "\n");
    }
    git(&b.at(&at), &["init", "-q"]);
    let pin = commit(&b.at(&at), "first");
    b.write(&format!("{at}/second.txt"), "second\n");
    commit(&b.at(&at), "second");
    pin
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        b.env = rust_homes();
        b.write(".gitconfig", "[protocol \"file\"]\nallow = always\n");
        b.write("ws/MILESTONE", "0\n");
        let alpha = remote(&b, "alpha", Some("alpha-crate"));
        let dot = remote(&b, ".dot", None);
        let later = remote(&b, "later", Some("later-crate"));
        let shop = Shop { b, alpha, dot, later };
        shop.manifest(&shop.dot);
        git(&shop.at("os"), &["init", "-q"]);
        commit(&shop.at("os"), "fake");
        shop.b
            .write("ws/.gitignore", "/os/\n/alpha/\n/.dot/\n/later/\n/target\n");
        git(&shop.b.at("ws"), &["init", "-q"]);
        commit(&shop.b.at("ws"), "workshop");
        shop
    }

    fn synced(name: &str) -> Shop {
        let shop = Shop::new(name);
        shop.right(&[]);
        shop
    }

    fn manifest(&self, dot: &str) {
        let mut text = String::new();
        for (repo, named, milestone, pin) in [
            ("alpha", "alpha", 0, self.alpha.as_str()),
            (".dot", "\".dot\"", 0, dot),
            ("later", "later", 1, &self.later),
        ] {
            let url = self.url(repo);
            text.push_str(&format!(
                "[repos.{named}]\nurl = \"{url}\"\nmilestone = {milestone}\ncommit = \"{pin}\"\n\n"
            ));
        }
        self.b.write("ws/os/manifest.toml", &text);
    }

    fn url(&self, repo: &str) -> String {
        format!("file://{}/{repo}", self.b.path("remotes"))
    }

    fn at(&self, repo: &str) -> PathBuf {
        self.b.at("ws").join(repo)
    }

    fn head(&self, repo: &str) -> String {
        git(&self.at(repo), &["rev-parse", "HEAD"])
    }

    fn has(&self, repo: &str, pin: &str) -> bool {
        git(&self.at(repo), &["cat-file", "--batch-all-objects", "--batch-check"]).contains(pin)
    }

    fn right(&self, args: &[&str]) -> Ran {
        let ran = self.b.run(&[&["sync"], args].concat());
        assert_eq!((ran.code, ran.out.lines().last()), (0, Some("SYNC: OK")), "{}", ran.out);
        assert!(!ran.out.contains("ERROR:"), "{}", ran.out);
        ran
    }

    fn wrong(&self, args: &[&str], code: i32, says: &str) {
        let ran = self.b.run(&[&["sync"], args].concat());
        let errors: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("ERROR:")).collect();
        assert_eq!((ran.code, errors.len()), (code, 1), "{}", ran.out);
        assert!(errors[0].contains(says), "{says:?} in {}", errors[0]);
        assert!(!ran.out.contains("SYNC: OK"), "{}", ran.out);
    }

    fn no_leftovers(&self) {
        assert_eq!(fs::read_dir(self.b.at("ws/target/runs")).unwrap().count(), 0);
    }
}

#[test]
fn a_fresh_workshop_gets_each_repository_at_its_pin() {
    let shop = Shop::new("sync-fresh");
    let ran = shop.right(&[]);
    for repo in ["os", "alpha", ".dot"] {
        let line = format!("sync: HEAD {repo} {}", shop.head(repo));
        assert!(ran.out.lines().any(|l| l == line), "{line:?} in {}", ran.out);
    }
    let workshop = format!("sync: HEAD workshop {}", git(&shop.b.at("ws"), &["rev-parse", "HEAD"]));
    assert!(ran.out.lines().any(|l| l == workshop), "{}", ran.out);
    assert!(
        ran.out
            .contains(&format!("sync: cloned alpha at {}\n", &shop.alpha[..12]))
    );
    assert!(!ran.out.contains("later"), "{}", ran.out);
    assert_eq!(
        (shop.head("alpha"), shop.head(".dot")),
        (shop.alpha.clone(), shop.dot.clone())
    );
    assert_eq!(git(&shop.at("alpha"), &["symbolic-ref", "--short", "HEAD"]), "main");
    assert_eq!(git(&shop.at("alpha"), &["status", "--porcelain"]), "");
    assert!(shop.at("alpha").join("README.md").is_file());
    assert!(!shop.at("later").exists());
    let patch = format!(
        "[patch.\"{}\"]\nalpha-crate = {{ path = \"{}\" }}\n",
        shop.url("alpha"),
        shop.b.path("ws/alpha")
    );
    assert_eq!(fs::read_to_string(shop.b.at(PATCH)).unwrap(), patch);
    shop.no_leftovers();
}

#[test]
fn a_clone_that_is_there_is_left_as_it_is() {
    let shop = Shop::synced("sync-again");
    let alpha = shop.at("alpha");
    fs::write(alpha.join("local.txt"), "mine\n").unwrap();
    let mine = commit(&alpha, "local");
    fs::write(alpha.join("README.md"), "dirty\n").unwrap();
    git(&shop.at(".dot"), &["checkout", "-q", "-b", "topic"]);
    let ran = shop.right(&[]);
    assert!(
        ran.out.contains(&format!("sync: HEAD alpha {mine} modified\n")),
        "{}",
        ran.out
    );
    assert!(!ran.out.contains("cloned"), "{}", ran.out);
    assert_eq!(shop.head("alpha"), mine);
    assert!(alpha.join("local.txt").is_file());
    assert_eq!(fs::read_to_string(alpha.join("README.md")).unwrap(), "dirty\n");
    assert_eq!(git(&shop.at(".dot"), &["symbolic-ref", "--short", "HEAD"]), "topic");
}

#[test]
fn a_clone_without_its_pin_is_named_and_kept() {
    let shop = Shop::synced("sync-lonely");
    fs::remove_dir_all(shop.at(".dot")).unwrap();
    fs::create_dir(shop.at(".dot")).unwrap();
    git(&shop.at(".dot"), &["init", "-q"]);
    fs::write(shop.at(".dot").join("f"), "l\n").unwrap();
    let lonely = commit(&shop.at(".dot"), "l");
    shop.wrong(&[], 1, &format!(".dot lacks pinned commit {}", shop.dot));
    assert_eq!(shop.head(".dot"), lonely);
}

#[test]
fn a_clone_that_fails_leaves_nothing_and_holds_up_no_other() {
    let shop = Shop::new("sync-fails");
    shop.manifest("0123456789012345678901234567890123456789");
    shop.wrong(&[], 1, "cannot clone .dot from file://");
    assert!(!shop.at(".dot").exists());
    assert_eq!(shop.head("alpha"), shop.alpha);
    assert!(fs::read_to_string(shop.b.at(PATCH)).unwrap().contains("alpha-crate"));
    shop.no_leftovers();
    shop.manifest(&shop.dot);
    fs::rename(shop.b.at("remotes/.dot"), shop.b.at("away")).unwrap();
    shop.wrong(&[], 1, "cannot clone .dot from file://");
    assert!(!shop.at(".dot").exists());
    shop.no_leftovers();
}

#[test]
fn what_is_no_clone_is_never_written_over() {
    let shop = Shop::synced("sync-in-the-way");
    let dot = shop.at(".dot");
    let says = "exists and is not a clone of .dot; move it away";
    fs::remove_dir_all(&dot).unwrap();
    shop.b.write("ws/.dot/notes.txt", "precious");
    shop.wrong(&[], 1, says);
    assert_eq!(fs::read_to_string(dot.join("notes.txt")).unwrap(), "precious");
    fs::remove_dir_all(&dot).unwrap();
    fs::write(&dot, "a file").unwrap();
    shop.wrong(&[], 1, says);
    assert_eq!(fs::read_to_string(&dot).unwrap(), "a file");
    fs::remove_file(&dot).unwrap();
    symlink("nowhere", &dot).unwrap();
    shop.wrong(&[], 1, says);
    fs::remove_file(&dot).unwrap();
    fs::create_dir(&dot).unwrap();
    shop.right(&[]);
    assert_eq!(shop.head(".dot"), shop.dot);
}

#[test]
fn files_that_appear_while_it_clones_are_kept() {
    let shop = Shop::synced("sync-raced");
    let config = format!(
        "[core]\nhooksPath = {}\n[protocol \"file\"]\nallow = always\n",
        shop.b.path("hooks")
    );
    shop.b.write(".gitconfig", &config);
    for code in [1, 0] {
        fs::remove_dir_all(shop.at(".dot")).unwrap();
        let dot = shop.b.path("ws/.dot");
        let hook = format!("#!/bin/sh\nmkdir -p '{dot}'\necho concurrent >'{dot}/notes.txt'\nexit {code}\n");
        shop.b.write(HOOK, &hook);
        fs::set_permissions(shop.b.at(HOOK), fs::Permissions::from_mode(0o755)).unwrap();
        shop.wrong(&[], 1, "cannot clone .dot");
        assert_eq!(
            fs::read_to_string(shop.at(".dot").join("notes.txt")).unwrap(),
            "concurrent\n"
        );
        assert!(!shop.at(".dot").join(".git").exists());
        shop.no_leftovers();
    }
}

#[test]
fn a_repository_comes_with_its_milestone() {
    let shop = Shop::synced("sync-milestone");
    shop.b.write("ws/MILESTONE", "1\n");
    shop.right(&[]);
    assert_eq!(shop.head("later"), shop.later);
    let patch = fs::read_to_string(shop.b.at(PATCH)).unwrap();
    for (name, repo) in [("alpha-crate", "alpha"), ("later-crate", "later")] {
        let line = format!("{name} = {{ path = \"{}\" }}\n", shop.at(repo).display());
        assert!(patch.contains(&line), "{line:?} in {patch}");
    }
}

#[test]
fn only_an_update_fetches_and_it_moves_nothing() {
    let shop = Shop::synced("sync-update");
    shop.b.write("remotes/alpha/third.txt", "third\n");
    let third = commit(&shop.b.at("remotes/alpha"), "third");
    shop.right(&[]);
    assert!(!shop.has("alpha", &third));
    shop.right(&["--update"]);
    assert!(shop.has("alpha", &third));
    assert_eq!(shop.head("alpha"), shop.alpha);
    fs::rename(shop.b.at("remotes/alpha"), shop.b.at("away")).unwrap();
    let ran = shop.right(&["--update"]);
    assert!(ran.out.contains("SKIP: sync: cannot fetch alpha"), "{}", ran.out);
}

#[test]
fn a_crate_cargo_cannot_read_is_named() {
    let shop = Shop::synced("sync-unread");
    shop.b.write("ws/alpha/Cargo.toml", "[package\n");
    let ran = shop.right(&[]);
    assert!(ran.out.contains("SKIP: sync: cargo cannot read alpha"), "{}", ran.out);
    assert_eq!(fs::read_to_string(shop.b.at(PATCH)).unwrap(), "");
}

#[test]
fn the_build_directory_may_be_on_another_disk() {
    let shop = Shop::new("sync-disk");
    let far = PathBuf::from(format!("/dev/shm/silica-sync-{}", std::process::id()));
    fs::create_dir(&far).unwrap();
    symlink(&far, shop.at("target")).unwrap();
    fs::create_dir(shop.at(".dot")).unwrap();
    let disk = |dir: &Path| fs::metadata(dir).unwrap().dev();
    let apart = disk(&far) != disk(&shop.at("os"));
    let ran = shop.b.run(&["sync"]);
    fs::remove_dir_all(&far).unwrap();
    assert!(apart, "both are on one disk");
    assert_eq!(ran.code, 0, "{}", ran.out);
    assert_eq!(
        (shop.head("alpha"), shop.head(".dot")),
        (shop.alpha.clone(), shop.dot.clone())
    );
}

#[test]
fn an_argument_it_does_not_know_is_refused() {
    let shop = Shop::new("sync-arguments");
    for args in [&["--bogus"][..], &["--update", "--toolchain"], &[""]] {
        shop.wrong(args, 2, "usage: sync.sh [--update|--toolchain]");
    }
    assert!(!shop.at("alpha").exists());
}

#[test]
fn the_real_manifest_pins_published_commits() {
    let os = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/.."));
    let text = fs::read_to_string(os.join("manifest.toml")).unwrap();
    assert!(!text.contains("[repos.os]"));
    assert!(os.join("README.md").is_file());
    let workshop = std::env::var_os("SILICA_WS").map_or(os.join(".."), PathBuf::from);
    for repo in ["idl", "kernel", ".github"] {
        let heading = [format!("[repos.{repo}]\n"), format!("[repos.\"{repo}\"]\n")];
        let section = heading.iter().find_map(|h| text.split_once(h.as_str())).unwrap().1;
        let section: Vec<&str> = section.lines().take_while(|l| !l.starts_with('[')).collect();
        let url = format!("url = \"https://github.com/project-silica/{repo}\"");
        assert!(
            section.contains(&url.as_str()) && section.contains(&"milestone = 0"),
            "{section:?}"
        );
        let pin = section
            .iter()
            .find_map(|l| l.strip_prefix("commit = \"")?.strip_suffix('"'))
            .unwrap();
        assert!(
            pin.len() == 40 && pin.bytes().all(|b| b"0123456789abcdef".contains(&b)),
            "{pin}"
        );
        let clone = workshop.join(repo);
        if clone.join(".git").exists() {
            git(&clone, &["cat-file", "-e", &format!("{pin}:README.md")]);
        }
    }
}
