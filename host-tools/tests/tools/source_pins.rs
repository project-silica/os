use crate::bench::{Bench, git};
use std::fs;
use std::path::Path;

const SOURCES: [&str; 4] = ["toolchain", "llvm-project", "mlibc", "rust"];
const MODULES: [&str; 2] = ["library/backtrace", "src/tools/cargo"];
const PINS: &str = "ws/bootstrap.pins";
const BOTH: [&[&str]; 2] = [&["pin", "--toolchain", "--check"], &["pin", "--toolchain"]];
const HELD: [&[&str]; 2] = [&["pin", "--toolchain", "--check"], &["sync", "--toolchain"]];

struct Shop {
    b: Bench,
    core: String,
    pins: String,
}

fn commit(dir: &Path, text: &str) {
    fs::write(dir.join("file"), format!("{text}\n")).unwrap();
    git(dir, &["add", "file"]);
    git(dir, &["commit", "-qm", text]);
}

impl Shop {
    fn new(name: &str) -> Shop {
        let b = Bench::new(name);
        b.write("ws/os/manifest.toml", "");
        git(&b.at("ws/os"), &["init", "-q"]);
        git(&b.at("ws/os"), &["add", "manifest.toml"]);
        git(&b.at("ws/os"), &["commit", "-qm", "os"]);
        let origin = b.path("origin");
        let ours = "https://github.com/project-silica/";
        let config = format!("[url \"file://{origin}/\"]\ninsteadOf = {ours}\n[protocol \"file\"]\nallow = always\n");
        b.write(".gitconfig", &config);
        let core = format!("os {}\n", git(&b.at("ws/os"), &["rev-parse", "HEAD"]));
        let mut pins = core.clone();
        for repo in ["backtrace", "cargo"].iter().chain(&SOURCES) {
            let dir = b.at("origin").join(format!("{repo}.git"));
            fs::create_dir_all(&dir).unwrap();
            git(&dir, &["init", "-q"]);
            if *repo == "rust" {
                let llvm = pins.lines().find_map(|l| l.strip_prefix("llvm-project ")).unwrap();
                let link = format!("160000,{llvm},src/llvm-project");
                git(&dir, &["update-index", "--add", "--cacheinfo", &link]);
                for (path, from) in MODULES.iter().zip(["backtrace", "cargo"]) {
                    let instead = format!("url.file://{origin}/.insteadOf={ours}");
                    let url = format!("{ours}{from}.git");
                    git(&dir, &["-c", &instead, "submodule", "add", "-q", &url, path]);
                }
                commit(&b.at("origin/cargo.git"), "newer");
            }
            commit(&dir, repo);
            if SOURCES.contains(repo) {
                pins.push_str(&format!("{repo} {}\n", git(&dir, &["rev-parse", "HEAD"])));
                commit(&dir, "newer");
            }
        }
        b.write(PINS, &pins);
        Shop { b, core, pins }
    }

    fn cloned(name: &str) -> Shop {
        let shop = Shop::new(name);
        shop.right(&["sync", "--toolchain"], "SYNC: OK");
        shop
    }

    fn dir(&self, repo: &str) -> std::path::PathBuf {
        self.b.at("ws").join(repo)
    }

    fn head(&self, repo: &str) -> String {
        git(&self.dir(repo), &["rev-parse", "HEAD"])
    }

    fn written(&self) -> String {
        fs::read_to_string(self.b.at(PINS)).unwrap()
    }

    fn right(&self, args: &[&str], last: &str) {
        let ran = self.b.run(args);
        assert_eq!((ran.code, ran.out.lines().last()), (0, Some(last)), "{}", ran.out);
    }

    fn wrong(&self, args: &[&str], says: &str) {
        let before = self.written();
        let ran = self.b.run(args);
        assert_eq!(ran.code, 2, "{args:?}: {}", ran.out);
        let error = ran.out.lines().rfind(|l| l.starts_with("ERROR: ")).unwrap();
        assert!(error.starts_with(&format!("ERROR: {}: ", args[0])), "{}", ran.out);
        assert!(error.contains(says), "{says:?} in {}", ran.out);
        assert_eq!(self.written(), before);
    }

    fn update(&self, repo: &str) {
        git(&self.dir(repo), &["fetch", "-q", "origin", "main"]);
        git(&self.dir(repo), &["merge", "-q", "--ff-only", "FETCH_HEAD"]);
    }
}

#[test]
fn the_sources_are_cloned_whole_at_their_pins_when_asked_for() {
    let shop = Shop::new("sources-cloned");
    shop.right(&["sync"], "SYNC: OK");
    assert!(!shop.dir("mlibc").exists());
    shop.right(&["pin", "--check"], "PIN: CHECK OK");
    shop.wrong(&["pin", "--toolchain", "--check"], "toolchain is not its own checkout");
    let without = shop.pins.replace("mlibc ", "other ");
    shop.b.write(PINS, &without);
    shop.wrong(&["sync", "--toolchain"], "incomplete compiler revisions");
    assert!(!shop.dir("toolchain").exists());
    shop.b.write(PINS, &shop.pins);
    fs::rename(shop.b.at("origin/backtrace.git"), shop.b.at("hidden.git")).unwrap();
    shop.wrong(&["sync", "--toolchain"], "backtrace and Cargo sources");
    assert!(!shop.dir("rust").exists());
    assert_eq!(fs::read_dir(shop.b.at("ws/target/runs")).unwrap().count(), 0);
    fs::rename(shop.b.at("hidden.git"), shop.b.at("origin/backtrace.git")).unwrap();
    shop.right(&["sync", "--toolchain"], "SYNC: OK");
    shop.right(&["pin", "--toolchain", "--check"], "PIN: CHECK OK");
    shop.right(&["pin", "--check", "--toolchain"], "PIN: CHECK OK");
    assert_eq!(fs::read_dir(shop.b.at("ws/target/runs")).unwrap().count(), 0);
    for repo in SOURCES {
        assert!(shop.pins.contains(&format!("{repo} {}\n", shop.head(repo))), "{repo}");
        assert_eq!(git(&shop.dir(repo), &["symbolic-ref", "--short", "HEAD"]), "main");
    }
    for path in MODULES {
        assert!(shop.dir("rust").join(path).join(".git").exists());
        let pinned = git(&shop.dir("rust"), &["rev-parse", &format!("HEAD:{path}")]);
        assert_eq!(shop.head(&format!("rust/{path}")), pinned);
    }
}

#[test]
fn pins_that_are_not_one_whole_revision_each_are_refused_and_kept() {
    let shop = Shop::cloned("sources-malformed");
    let line = |repo: &str| shop.pins.lines().find(|l| l.starts_with(repo)).unwrap();
    let (os, mlibc, rust) = (line("os "), line("mlibc "), line("rust "));
    for (from, to, says) in [
        (os, "", "valid os revision"),
        (os, "os invalid", "valid os revision"),
        (os, &format!("{os} extra"), "valid os revision"),
        (os, &format!("{os}\n{os}"), "valid os revision"),
        (mlibc, &format!("{mlibc} extra"), "valid mlibc revision"),
        (mlibc, &format!("{mlibc}\n{mlibc}"), "valid mlibc revision"),
        (rust, "rust bad", "valid rust revision"),
        (rust, "", "incomplete compiler revisions"),
    ] {
        shop.b.write(PINS, &shop.pins.replace(from, to));
        BOTH.iter().for_each(|args| shop.wrong(args, says));
    }
}

#[test]
fn a_repository_git_cannot_read_stops_the_check() {
    let shop = Shop::cloned("sources-unreadable");
    for (repo, code) in [("os", 1), ("mlibc", 2)] {
        let index = shop.dir(repo).join(".git/index");
        let whole = fs::read(&index).unwrap();
        fs::write(&index, "broken").unwrap();
        let ran = shop.b.run(&["pin", "--toolchain", "--check"]);
        assert_eq!(ran.code, code, "{}", ran.out);
        assert!(
            ran.out.contains(&format!("ERROR: pin: cannot inspect {repo}")),
            "{}",
            ran.out
        );
        fs::write(&index, whole).unwrap();
    }
    shop.right(&["pin", "--toolchain", "--check"], "PIN: CHECK OK");
}

#[test]
fn rusts_own_sources_are_checked_out_where_rust_pins_them() {
    let shop = Shop::cloned("sources-modules");
    let (rust, cargo) = (shop.dir("rust"), shop.dir("rust/src/tools/cargo"));
    let allow = ["-c", "protocol.file.allow=always"];
    git(&rust, &["submodule", "deinit", "-q", "--", "library/backtrace"]);
    HELD.iter()
        .for_each(|args| shop.wrong(args, "rust/library/backtrace must be checked out"));
    assert!(!rust.join("library/backtrace/.git").exists());
    let origin = format!(
        "url.file://{}/.insteadOf=https://github.com/project-silica/",
        shop.b.path("origin")
    );
    let update = [&allow[..], &["-c", &origin, "submodule", "update", "-q", "--init"]].concat();
    git(&rust, &[&update[..], &["--", "library/backtrace"]].concat());
    git(&cargo, &["-c", &origin, "fetch", "-q", "origin", "main"]);
    git(&cargo, &["checkout", "-q", "--detach", "FETCH_HEAD"]);
    for args in [&["pin", "--toolchain"][..], &["sync", "--toolchain"]] {
        shop.wrong(args, "rust has modified or untracked files");
    }
    assert_eq!(fs::read_to_string(cargo.join("file")).unwrap(), "newer\n");
    git(&rust, &[&update[..], &["--", "src/tools/cargo"]].concat());
    fs::write(cargo.join("untracked"), "").unwrap();
    shop.wrong(
        &["pin", "--toolchain", "--check"],
        "rust has modified or untracked files",
    );
    fs::remove_file(cargo.join("untracked")).unwrap();
    shop.right(&["pin", "--toolchain", "--check"], "PIN: CHECK OK");
}

#[test]
fn the_pins_of_the_sources_follow_their_mains_and_only_together() {
    let shop = Shop::cloned("sources-pinned");
    let says = "PIN: bootstrap.pins toolchain llvm-project mlibc rust";
    shop.b.write(PINS, &shop.core);
    shop.right(&["pin", "--toolchain"], says);
    assert_eq!(shop.written(), shop.pins);
    let file = shop.dir("mlibc").join("file");
    fs::write(&file, "changed\n").unwrap();
    BOTH.iter().for_each(|args| shop.wrong(args, "mlibc has modified"));
    git(&shop.dir("mlibc"), &["restore", "--", "file"]);
    let origin = format!(
        "url.file://{}/.insteadOf=https://github.com/project-silica/",
        shop.b.path("origin")
    );
    for repo in ["mlibc", "llvm-project"] {
        git(&shop.dir(repo), &["config", "protocol.file.allow", "always"]);
        let (key, value) = origin.rsplit_once('=').unwrap();
        git(&shop.dir(repo), &["config", key, value]);
    }
    shop.update("mlibc");
    HELD.iter().for_each(|args| shop.wrong(args, "mlibc is at "));
    assert_eq!(fs::read_to_string(&file).unwrap(), "newer\n");
    shop.right(&["pin", "--toolchain"], says);
    shop.right(&["pin", "--toolchain", "--check"], "PIN: CHECK OK");
    assert!(shop.written().starts_with(&shop.core));
    assert!(shop.written().contains(&format!("mlibc {}\n", shop.head("mlibc"))));
    shop.update("llvm-project");
    shop.wrong(&["pin", "--toolchain"], "LLVM gitlink does not match");
    git(&shop.dir("toolchain"), &["branch", "-m", "main", "other"]);
    shop.wrong(&["pin", "--toolchain"], "toolchain has no local main");
}
