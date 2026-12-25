use crate::bench::{Bench, Ran};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::time::SystemTime;

struct Shop {
    b: Bench,
    near: String,
    far: String,
}

fn sum(file: &str) -> String {
    let out = Command::new("sha256sum").arg(file).output().unwrap();
    String::from_utf8(out.stdout).unwrap()[..64].to_string()
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        for name in ["near", "far"] {
            let dir = format!("{name}-1.0.0+x");
            b.write(&format!("{dir}/lib.rs"), "one\ntwo\nthree\n");
            b.write(&format!("crates/{name}.crate"), "");
            let mut tar = Command::new("tar");
            tar.arg("-czf").arg(b.at(&format!("crates/{name}.crate")));
            assert!(tar.arg("-C").arg(&b.dir).arg(&dir).status().unwrap().success());
        }
        let cache = b.at("home/registry/cache/index");
        fs::create_dir_all(&cache).unwrap();
        fs::copy(b.at("crates/near.crate"), cache.join("near-1.0.0+x.crate")).unwrap();
        let (fetched, far) = (b.path("fetched"), b.path("crates/far.crate"));
        let curl = format!(
            "#!/bin/sh\nfor url; do :; done\necho \"$url\" >>'{fetched}'\nwhile [ \"$1\" != -o ]; do shift; done\ncp '{far}' \"$2\"\n"
        );
        b.write("bin/curl", &curl);
        fs::set_permissions(b.at("bin/curl"), fs::Permissions::from_mode(0o755)).unwrap();
        let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
        for (key, value) in [
            ("PATH", path),
            ("CARGO_HOME", b.path("home")),
            ("SILICA_CRATES", b.path("patches")),
        ] {
            b.env.push((key.into(), value));
        }
        let mut lock = String::new();
        for (name, version) in [
            ("near", "1.0.0+x"),
            ("other", "1.0.0"),
            ("far", "1.0.0+x"),
            ("near", "2.1.0"),
        ] {
            lock.push_str(&format!("[[package]]\nname = \"{name}\"\nversion = \"{version}\"\n\n"));
        }
        b.write("Cargo.lock", &lock);
        let (near, far) = (sum(&b.path("crates/near.crate")), sum(&far));
        let shop = Shop { b, near, far };
        shop.patch("near", &shop.near, "two", "TWO");
        shop.patch("far", &shop.far, "two", "2");
        shop
    }

    fn made(name: &str) -> Shop {
        let shop = Shop::new(name);
        shop.right();
        shop
    }

    fn patch(&self, name: &str, sum: &str, from: &str, to: &str) {
        let change = format!("--- a/lib.rs\n+++ b/lib.rs\n@@ -1,3 +1,3 @@\n one\n-{from}\n+{to}\n three\n");
        let text = format!("crate {name} 1.0.0+x {sum}\n{change}");
        self.b.write(&format!("patches/{name}.patch"), &text);
    }

    fn run(&self) -> Ran {
        self.b
            .run(&["patched-crates", &self.b.path("Cargo.lock"), &self.b.path("out")])
    }

    fn right(&self) {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.as_str()), (0, ""));
        self.no_leftovers();
    }

    fn wrong(&self, code: i32, says: &str) {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (code, 1), "{}", ran.out);
        assert!(ran.out.contains(says), "{says:?} in {}", ran.out);
        self.no_leftovers();
    }

    fn line(&self, name: &str) -> String {
        let text = fs::read_to_string(self.b.at(&format!("out/{name}/lib.rs"))).unwrap();
        text.lines().nth(1).unwrap().to_string()
    }

    fn fetched(&self) -> String {
        fs::read_to_string(self.b.at("fetched")).unwrap()
    }

    fn no_leftovers(&self) {
        for entry in fs::read_dir(self.b.at("out")).unwrap() {
            let name = entry.unwrap().file_name().into_string().unwrap();
            assert!(!name.starts_with('.'), "{name} is left");
        }
    }
}

#[test]
fn a_kept_crate_and_a_fetched_one_are_patched() {
    let shop = Shop::made("crates-patched");
    assert_eq!((shop.line("near"), shop.line("far")), ("TWO".into(), "2".into()));
    let url = concat!("https://static.crates.io/crates/far/", "far-1.0.0+x.crate\n");
    assert_eq!(shop.fetched(), url);
    let out = shop.b.path("out");
    let config = format!(
        "[patch.crates-io]\n\"far\" = {{ package = \"far\", path = \"{out}/far\" }}\n\"near\" = {{ package = \"near\", path = \"{out}/near\" }}\n"
    );
    assert_eq!(fs::read_to_string(shop.b.at("out/config.toml")).unwrap(), config);
}

#[test]
fn a_version_no_patch_is_for_is_said_and_left() {
    let shop = Shop::new("crates-other");
    shop.b
        .write("other.lock", "[[package]]\nname = \"near\"\nversion = \"1.4.0\"\n");
    let lock = shop.b.path("other.lock");
    let ran = shop.b.run(&["patched-crates", &lock, &shop.b.path("none")]);
    let note = format!("note: {lock} has near 1.4.0; Silica changes 1.0.0+x\n");
    assert_eq!((ran.code, ran.out), (0, note));
    let config = fs::read_to_string(shop.b.at("none/config.toml")).unwrap();
    assert_eq!(config, "[patch.crates-io]\n");
}

#[test]
fn only_what_changed_is_made_again() {
    let shop = Shop::made("crates-again");
    let changed = |file: &str| fs::metadata(shop.b.at(file)).unwrap().modified().unwrap();
    let times = || -> Vec<SystemTime> {
        [
            "out",
            "out/config.toml",
            "out/near",
            "out/near/lib.rs",
            "out/far",
            "out/far/lib.rs",
        ]
        .map(changed)
        .to_vec()
    };
    let before = times();
    shop.right();
    assert_eq!(times(), before);
    shop.patch("near", &shop.near, "two", "zwei");
    shop.right();
    assert_eq!((shop.line("near"), shop.line("far")), ("zwei".into(), "2".into()));
    assert_eq!(shop.fetched().lines().count(), 1);
}

#[test]
fn a_crate_that_is_not_the_one_patched_is_refused() {
    let shop = Shop::made("crates-sums");
    let empty = sum("/dev/null");
    shop.patch("near", &empty, "two", "drei");
    shop.wrong(1, "near 1.0.0+x is not the crate");
    assert_eq!(shop.line("near"), "TWO");
    shop.patch("near", &shop.near, "two", "TWO");
    shop.patch("far", &empty, "two", "3");
    shop.wrong(1, "far 1.0.0+x is not the crate");
    assert_eq!(shop.line("far"), "2");
}

#[test]
fn a_patch_that_does_not_fit_or_names_no_crate_is_refused() {
    let shop = Shop::made("crates-unfit");
    shop.patch("far", &shop.far, "deux", "2");
    shop.wrong(1, "far.patch does not apply");
    assert_eq!(shop.line("far"), "2");
    let text = fs::read_to_string(shop.b.at("patches/far.patch")).unwrap();
    shop.b.write("patches/far.patch", text.split_once('\n').unwrap().1);
    shop.wrong(2, "far.patch: its first line does not name a crate");
    for patch in ["far", "near"] {
        fs::remove_file(shop.b.at(&format!("patches/{patch}.patch"))).unwrap();
    }
    shop.wrong(2, "no patches in");
}

#[test]
fn a_crate_that_cannot_be_fetched_is_named() {
    let shop = Shop::new("crates-offline");
    shop.b.write("bin/curl", "#!/bin/sh\nexit 6\n");
    shop.wrong(1, "cannot fetch https://static.crates.io/crates/far/");
    assert!(!shop.b.at("out/config.toml").exists());
}

#[test]
fn it_takes_a_lock_file_and_a_directory() {
    let shop = Shop::new("crates-arguments");
    let (lock, out) = (shop.b.path("Cargo.lock"), shop.b.path("out"));
    for args in [
        &[][..],
        &[lock.as_str()],
        &[&lock, &out, "more"],
        &[&shop.b.path("none"), &out],
    ] {
        let ran = shop.b.run(&[&["patched-crates"], args].concat());
        assert_eq!(ran.code, 2);
        assert!(ran.out.starts_with("ERROR: patched-crates: usage: "), "{}", ran.out);
    }
}
