use crate::workshop::Workshop;
use devtools::git::quiet;
use devtools::guests::{INIT, Package, Test};
use devtools::workspace::Repo;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

const BASE: &str = "SILICA_CHANGED_BASE";
const EVERY_GUEST: [&str; 4] = ["kernel", "boot-uefi", "silica-image", "silica-host"];
const EVERY_SYSTEM: [&str; 3] = ["devmgr", "logd", "virtio-blk"];

pub enum Chosen {
    Every(String),
    These(BTreeSet<String>),
}

pub fn passes(packages: &[Package], checks: &[String]) -> Vec<String> {
    let starts = |p: &&Package, check: &String| {
        let start = p.service.as_ref().and_then(|s| s.start.strip_prefix("check:"));
        start == Some(check)
    };
    let of = |check| packages.iter().filter(move |p| starts(p, check));
    checks.iter().flat_map(of).map(|p| p.name.clone()).collect()
}

fn has(package: &Package, name: &str) -> bool {
    package.name == name || package.programs.iter().any(|p| p == name)
}

pub fn reached<'a>(packages: &'a [Package], test: &Test) -> BTreeSet<&'a Path> {
    let mut names: Vec<&str> = EVERY_GUEST.to_vec();
    names.extend([test.package.as_str()]);
    names.extend(test.also_for.iter().map(String::as_str));
    let mut behind = Vec::new();
    for boot in &test.boots {
        names.push(&boot.root);
        if boot.root == INIT {
            names.extend(EVERY_SYSTEM);
        }
        names.extend(boot.drivers.iter().filter_map(|d| d.rsplit(' ').next()));
        behind.extend(passes(packages, &boot.checks));
    }
    names.extend(behind.iter().map(String::as_str));
    let mut open: Vec<&Package> = packages
        .iter()
        .filter(|p| names.iter().any(|name| has(p, name)))
        .collect();
    let mut seen = BTreeSet::new();
    while let Some(package) = open.pop() {
        if !seen.insert(package.dir.as_path()) {
            continue;
        }
        let with = package.service.iter().flat_map(|s| &s.with);
        for name in with {
            let provides = |p: &&Package| p.service.as_ref().is_some_and(|s| s.provides == *name);
            open.extend(packages.iter().filter(|p| provides(p) || has(p, name)));
        }
        open.extend(packages.iter().filter(|p| package.uses.contains(&p.dir)));
    }
    seen
}

pub fn lost(packages: &[Package]) -> Option<&'static str> {
    let mut all = EVERY_GUEST.iter().chain(&EVERY_SYSTEM);
    all.find(|name| !packages.iter().any(|p| p.name == **name)).copied()
}

pub fn choose(packages: &[Package], tests: &[Test], changed: &[PathBuf]) -> Chosen {
    let reach: Vec<(&Test, BTreeSet<&Path>)> = tests.iter().map(|t| (t, reached(packages, t))).collect();
    let mut chosen = BTreeSet::new();
    for file in changed {
        let name = file.file_name().unwrap_or_default().to_string_lossy();
        if name.ends_with(".md") || name.starts_with("LICENSE") {
            continue;
        }
        let around = packages.iter().filter(|p| file.starts_with(&p.dir));
        let Some(owner) = around.max_by_key(|p| p.dir.as_os_str().len()) else {
            return Chosen::Every(format!("{} is in no crate", file.display()));
        };
        let about = reach.iter().filter(|(_, dirs)| dirs.contains(owner.dir.as_path()));
        let mut about = about.map(|(test, _)| test.name.clone()).peekable();
        if about.peek().is_none() {
            return Chosen::Every(format!("no test is about {}, which changed", owner.name));
        }
        chosen.extend(about);
    }
    Chosen::These(chosen)
}

fn since(dir: &Path, base: &str) -> Option<Vec<PathBuf>> {
    let changed = quiet(dir, &["diff", "--name-only", "--no-renames", "--end-of-options", base])?;
    let new = quiet(dir, &["ls-files", "--others", "--exclude-standard"])?;
    Some(changed.lines().chain(new.lines()).map(|f| dir.join(f)).collect())
}

pub fn ours(workshop: &Workshop) -> impl Iterator<Item = (&Repo, PathBuf)> {
    let ours = |(repo, dir): &(&Repo, PathBuf)| repo.upstream.is_none() && dir.join("Cargo.toml").is_file();
    let real = |(repo, dir): (_, PathBuf)| (repo, dir.canonicalize().unwrap_or(dir));
    workshop.cloned().filter(ours).map(real)
}

pub fn changed(workshop: &Workshop, repo: Option<&str>) -> Result<Vec<PathBuf>, String> {
    let mut all = Vec::new();
    let base = std::env::var(BASE).ok().filter(|b| !b.is_empty());
    for (each, dir) in ours(workshop) {
        let base = base.as_ref().filter(|_| Some(each.name.as_str()) == repo);
        let from = base.unwrap_or(&each.commit);
        let files = since(&dir, from).ok_or_else(|| format!("{} does not have the commit {from}", each.name))?;
        all.extend(files);
    }
    Ok(all)
}

#[cfg(test)]
mod tests {
    use super::{Chosen, EVERY_GUEST, EVERY_SYSTEM, choose, lost, reached};
    use devtools::guests::{Boot, INIT, Package, Service, Test};
    use std::path::{Path, PathBuf};

    fn at(place: &str) -> PathBuf {
        Path::new("/ws").join(place)
    }

    fn package(place: &str, uses: &[&str], service: Option<(&str, &str, &[&str])>) -> Package {
        let (repo, name) = (place.split('/').next().unwrap(), place.rsplit('/').next().unwrap());
        let service = service.map(|(start, provides, with)| Service {
            start: start.into(),
            provides: provides.into(),
            with: with.iter().map(|w| w.to_string()).collect(),
        });
        Package {
            repo: repo.into(),
            name: name.into(),
            place: place.into(),
            dir: at(place),
            programs: vec![name.into()],
            uses: uses.iter().map(|u| at(u)).collect(),
            service,
            ..Package::default()
        }
    }

    fn system() -> Vec<Package> {
        let mut all = vec![
            package("kernel/kernel", &["kernel/core"], None),
            package("kernel/core", &[], None),
            package("kernel/boot-uefi", &[], None),
            package("os/silica-image", &[], None),
            package("os/silica-host", &["devtools"], None),
            package("devtools", &[], None),
            package("system", &[], None),
            package("system/init", &[], None),
            package("system/logd", &[], None),
            package("system/virtio-blk", &["system/queue"], None),
            package("system/queue", &[], None),
            package("system/rt", &[], None),
            package("system/nvme", &["system/queue"], None),
            package("system/unused", &[], None),
        ];
        let service = |place, uses, how| package(place, uses, Some(how));
        all.extend([
            service("system/devmgr", &["system/rt"], ("boot", "device.Manager", &[])),
            service(
                "system/fsd",
                &["system/fs"],
                ("boot", "fs.Directory", &["device.Manager"]),
            ),
            package("system/fs", &[], None),
            service("system/fscheck", &["system/rt"], ("check:fs", "", &["fs.Directory"])),
            service("system/netd", &[], ("boot", "net.Stack", &[])),
            service("system/netcheck", &[], ("check:net", "", &["netd"])),
        ]);
        all
    }

    fn test(name: &str, package: &str, checks: &[&str], drivers: &[&str]) -> Test {
        let boot = Boot {
            root: INIT.into(),
            checks: checks.iter().map(|c| c.to_string()).collect(),
            drivers: drivers.iter().map(|d| d.to_string()).collect(),
            ..Boot::default()
        };
        Test {
            name: name.into(),
            repo: "system".into(),
            package: package.into(),
            boots: vec![boot],
            ..Test::default()
        }
    }

    fn tests() -> [Test; 3] {
        [
            test("fs", "fsd", &["fs"], &[]),
            test("net", "netd", &["net"], &[]),
            test("nvme", "nvme", &[], &["class 01.08.02 nvme"]),
        ]
    }

    fn chosen(files: &[&str]) -> Result<Vec<String>, String> {
        let files: Vec<PathBuf> = files.iter().map(|f| at(f)).collect();
        match choose(&system(), &tests(), &files) {
            Chosen::Every(why) => Err(why),
            Chosen::These(names) => Ok(names.into_iter().collect()),
        }
    }

    #[test]
    fn a_test_is_about_what_its_guest_runs() {
        for (file, names) in [
            ("system/fs/src/tree.rs", &["fs"][..]),
            ("system/fscheck/src/main.rs", &["fs"]),
            ("system/fsd/Cargo.toml", &["fs"]),
            ("system/netcheck/src/main.rs", &["net"]),
            ("system/netd/src/main.rs", &["net"]),
            ("system/nvme/src/main.rs", &["nvme"]),
        ] {
            assert_eq!(chosen(&[file]).unwrap(), names, "{file}");
        }
        assert_eq!(chosen(&["system/fs/a.rs", "system/netd/b.rs"]).unwrap(), ["fs", "net"]);
    }

    #[test]
    fn what_is_in_every_guest_chooses_every_test() {
        for file in [
            "kernel/core/src/lib.rs",
            "kernel/kernel/src/main.rs",
            "system/queue/src/lib.rs",
            "system/rt/src/lib.rs",
            "system/init/src/main.rs",
            "devtools/src/guests.rs",
            "os/silica-host/src/dev/guests.rs",
        ] {
            assert_eq!(chosen(&[file]).unwrap(), ["fs", "net", "nvme"], "{file}");
        }
    }

    #[test]
    fn what_no_test_is_known_to_be_about_runs_everything() {
        assert_eq!(
            chosen(&["system/Cargo.lock"]),
            Err("no test is about system, which changed".into())
        );
        let unused = chosen(&["system/unused/src/lib.rs", "system/fs/src/tree.rs"]);
        assert_eq!(unused, Err("no test is about unused, which changed".into()));
        assert_eq!(
            chosen(&["os/tools/qemu.sh"]),
            Err("/ws/os/tools/qemu.sh is in no crate".into())
        );
        assert_eq!(chosen(&["system/README.md", "os/LICENSE-MIT"]).unwrap(), [""; 0]);
    }

    #[test]
    fn a_crate_that_a_test_names_beside_its_own_chooses_it() {
        let mut tests = tests();
        tests[1].also_for.push("unused".into());
        let choice = choose(&system(), &tests, &[at("system/unused/src/lib.rs")]);
        assert!(matches!(choice, Chosen::These(names) if names.iter().eq(["net"])));
    }

    #[test]
    fn the_crates_of_every_guest_are_there() {
        assert_eq!(lost(&system()), None);
        for gone in EVERY_GUEST.iter().chain(&EVERY_SYSTEM) {
            let rest: Vec<Package> = system().into_iter().filter(|p| p.name != *gone).collect();
            assert_eq!(lost(&rest), Some(*gone));
        }
        assert!(reached(&system(), &tests()[0]).contains(at("system/logd").as_path()));
    }
}
