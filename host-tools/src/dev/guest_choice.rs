use devtools::git::quiet;
use devtools::guests::{Boot, INIT, Package, Test};
use devtools::workspace::{Repo, Workspace};
use std::collections::BTreeSet;
use std::fs;
use std::path::{Component, Path, PathBuf};

const BASE: &str = "SILICA_CHANGED_BASE";
const EVERY_GUEST: [&str; 4] = ["kernel", "boot-uefi", "silica-image", "silica-host"];
const EVERY_SYSTEM: [&str; 3] = ["devmgr", "logd", "virtio-blk"];
const ON_THE_BOARD: &str = "ahci";
const DESKTOP: &str = "desktop";
const SHOWS: [&str; 2] = [DESKTOP, "browser"];
const CRATE: &str = "{crate}";
const MANIFEST: &str = "Cargo.toml";
const LIST: &str = "workspace.toml";
const GUESTS: &str = "[package.metadata.silica.guest.";

pub enum Chosen {
    Every(String),
    These(BTreeSet<String>),
}

pub fn passes(packages: &[Package], boot: &Boot) -> Vec<String> {
    let of = |check: &String| {
        let start = format!("check:{check}");
        let starts = |p: &&Package| p.service.as_ref().is_some_and(|s| s.start == start);
        let mut names: Vec<String> = packages.iter().filter(starts).map(|p| p.name.clone()).collect();
        let start = format!("start={start}");
        let added = boot.services.iter().filter(|l| l.split(' ').any(|w| w == start));
        names.extend(added.filter_map(|l| l.split(' ').next()).map(String::from));
        names
    };
    boot.checks.iter().flat_map(of).collect()
}

fn plain(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => drop(out.pop()),
            other => out.push(other),
        }
    }
    out
}

fn owner<'a>(packages: &'a [Package], file: &Path) -> Option<&'a Package> {
    let around = packages.iter().filter(|p| file.starts_with(&p.dir));
    around.max_by_key(|p| p.dir.as_os_str().len())
}

fn files(test: &Test, boot: &Boot) -> Vec<PathBuf> {
    let named = boot.files.iter().chain(&boot.packages).map(|(_, path)| path);
    let texts = named.chain(&boot.machine).chain(&boot.image);
    let from = texts
        .flat_map(|t| t.split([' ', ',', '=']))
        .filter_map(|t| t.strip_prefix(CRATE));
    from.map(|rest| plain(&test.dir.join(rest.trim_start_matches('/'))))
        .collect()
}

pub fn astray(test: &Test, roots: &[PathBuf]) -> Option<String> {
    let mut files = test.boots.iter().flat_map(|b| files(test, b));
    let away = files.find(|file| !roots.iter().any(|root| file.starts_with(root)));
    away.map(|file| {
        format!(
            "{} is in no repository, so nobody would know which results stand when it changes",
            file.display()
        )
    })
}

fn shows(boot: &Boot) -> bool {
    let asks = |check: &String| SHOWS.contains(&check.as_str()) || check.starts_with("desktop_");
    boot.profile == DESKTOP || boot.checks.iter().any(asks)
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
        names.extend(boot.services.iter().flat_map(|s| s.split([' ', ',', '='])));
        names.extend(boot.files.iter().map(|(name, _)| name.as_str()));
        behind.extend(passes(packages, boot));
    }
    names.extend(behind.iter().map(String::as_str));
    let desktop = test.boots.iter().any(shows);
    let shown = |p: &Package| p.bundle || p.service.as_ref().is_some_and(|s| s.start == DESKTOP);
    let in_it = |p: &&Package| desktop && shown(p) || names.iter().any(|name| has(p, name));
    let mut open: Vec<&Package> = packages.iter().filter(in_it).collect();
    let held = test.boots.iter().flat_map(|b| files(test, b));
    open.extend(held.filter_map(|file| owner(packages, &file)));
    if test.program.is_some() {
        let own = packages.iter().filter(|p| p.dir == test.dir);
        let uses = own.flat_map(|p| &p.tests_use);
        open.extend(uses.flat_map(|dir| packages.iter().filter(move |p| p.dir == *dir)));
    }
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

pub fn unnamed(packages: &[Package], test: &Test, serial: &[String]) -> Vec<String> {
    let reach = reached(packages, test);
    let started = |line: &String| {
        let said = line.strip_prefix("devmgr: ")?;
        let device = said.contains(" class ") || said.starts_with("the TPM at ");
        device.then(|| said.rsplit(": ").next().unwrap_or(said).to_string())
    };
    let drivers: BTreeSet<String> = serial.iter().filter_map(started).collect();
    let missed = |driver: &String| {
        let mut of = packages.iter().filter(|p| has(p, driver));
        driver != ON_THE_BOARD && of.any(|p| !reach.contains(p.dir.as_path()))
    };
    let says =
        |d: String| format!("the driver {d} runs, and a change of it would not choose this test: also_for = [{d:?}]");
    drivers.into_iter().filter(missed).map(says).collect()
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
        let Some(owner) = owner(packages, file) else {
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

pub fn real(dir: PathBuf) -> PathBuf {
    dir.canonicalize().unwrap_or(dir)
}

pub fn ours(workspace: &Workspace) -> impl Iterator<Item = (&Repo, PathBuf)> {
    let ours = |(repo, dir): &(&Repo, PathBuf)| repo.upstream.is_none() && dir.join(MANIFEST).is_file();
    workspace.cloned().filter(ours).map(|(repo, dir)| (repo, real(dir)))
}

fn opens_a_table(line: &str) -> bool {
    let Some(inside) = line.trim_start().strip_prefix('[') else {
        return false;
    };
    let name = inside.trim_start_matches('[').trim_start();
    name.starts_with(|c: char| c.is_ascii_alphanumeric() || "_-".contains(c)) || !name.contains(',')
}

fn besides_guests(manifest: &str) -> Vec<&str> {
    let mut guest = false;
    let kept = manifest.lines().filter(|line| {
        if opens_a_table(line) {
            guest = line.starts_with(GUESTS);
        }
        !guest && !line.trim().is_empty()
    });
    kept.collect()
}

fn settings(list: &str) -> Vec<&str> {
    list.lines().filter(|line| !line.starts_with("commit = ")).collect()
}

fn same_settings(workspace: &Workspace) -> bool {
    let ask = |args: &[&str]| quiet(&workspace.root, args);
    let base = ask(&["merge-base", "HEAD", "origin/main"]).unwrap_or_else(|| "HEAD".into());
    let now = fs::read_to_string(workspace.root.join(LIST)).unwrap_or_default();
    ask(&["show", &format!("{base}:{LIST}")]).is_some_and(|old| settings(&old) == settings(&now))
}

pub fn in_guests<'a>(workspace: &'a Workspace, runner: &Path) -> Result<Vec<(&'a Repo, PathBuf)>, String> {
    let mut cloned: Vec<(&Repo, PathBuf)> = workspace.cloned().map(|(r, dir)| (r, real(dir))).collect();
    let own = cloned.iter().find(|(_, dir)| *dir == real(runner.into()));
    let (own, _) = own.ok_or_else(|| format!("{} is no repository of the workspace", runner.display()))?;
    let mut below = workspace.manifest.below(&own.name);
    below.insert(&own.name);
    cloned.retain(|(r, _)| below.contains(r.name.as_str()));
    Ok(cloned)
}

pub fn changed(workspace: &Workspace, runner: &Path, repo: Option<&str>) -> Result<Vec<PathBuf>, String> {
    if !same_settings(workspace) {
        return Err(format!("{LIST} changed in more than its pins"));
    }
    let mut all = Vec::new();
    let base = std::env::var(BASE).ok().filter(|b| !b.is_empty());
    for (each, dir) in &in_guests(workspace, runner)? {
        let base = base.as_ref().filter(|_| Some(each.name.as_str()) == repo);
        let from = base.unwrap_or(&each.commit);
        let files = since(dir, from).ok_or_else(|| format!("{} does not have the commit {from}", each.name))?;
        for file in files.iter().filter(|f| f.file_name().is_some_and(|n| n == MANIFEST)) {
            let inside = file.strip_prefix(dir).unwrap_or(file).display();
            let old = quiet(dir, &["show", &format!("{from}:{inside}")]);
            let now = fs::read_to_string(file).ok();
            let same = old
                .zip(now)
                .is_some_and(|(old, now)| besides_guests(&old) == besides_guests(&now));
            if !same {
                return Err(format!("{}/{inside} changed in more than its guest tests", each.name));
            }
        }
        all.extend(files);
    }
    Ok(all)
}

#[cfg(test)]
mod tests {
    use super::{
        Chosen, EVERY_GUEST, EVERY_SYSTEM, astray, besides_guests, changed, choose, lost, passes, reached, unnamed,
    };
    use devtools::files::Scratch;
    use devtools::git::git;
    use devtools::guests::{Boot, INIT, Package, Service, Test};
    use devtools::workspace::{Manifest, Workspace};
    use std::fs;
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
    fn a_driver_that_runs_is_one_that_chooses_the_test() {
        let serial = [
            "devmgr: 00:01.0 1af4:1042 class 01.00.00, 3 interrupts: virtio-blk",
            "devmgr: 00:02.0 1b36:0010 class 01.08.02, 65 interrupts: nvme",
            "devmgr: 00:1f.2 8086:2922 class 01.06.01, 1 interrupts: ahci",
            "devmgr: 00:1f.3 8086:2930 class 0c.05.00, 0 interrupts: no driver",
            "devmgr: restarting nvme for 00:02.0, as asked",
        ];
        let serial = serial.map(String::from);
        let mut all = system();
        all.push(package("system/ahci", &[], None));
        let [mut fs, _, nvme] = tests();
        assert_eq!(unnamed(&all, &nvme, &serial), [""; 0]);
        let why = "the driver nvme runs, and a change of it would not choose this test: also_for = [\"nvme\"]";
        assert_eq!(unnamed(&all, &fs, &serial), [why]);
        fs.also_for.push("nvme".into());
        assert_eq!(unnamed(&all, &fs, &serial), [""; 0]);
        assert_eq!(unnamed(&all, &tests()[0], &serial[4..]), [""; 0]);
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

    fn about(test: Test, file: &str) -> bool {
        let mut all = system();
        all.push(Package {
            bundle: true,
            ..package("system/files", &["system/rt"], None)
        });
        all.push(package("system/shelld", &[], Some(("desktop", "", &[]))));
        all.push(package("system/tools", &[], None));
        let owner = all.iter_mut().find(|p| p.name == "fscheck").unwrap();
        owner.tests_use.push(at("system/tools"));
        matches!(choose(&all, &[test], &[at(file)]), Chosen::These(names) if !names.is_empty())
    }

    #[test]
    fn what_only_the_image_holds_or_only_the_host_program_uses_chooses_the_test() {
        let boot = |boot: Boot| Test {
            boots: vec![Boot {
                root: INIT.into(),
                ..boot
            }],
            dir: at("system/fscheck"),
            ..test("one", "fscheck", &[], &[])
        };
        let text = |text: &str| vec![text.to_string()];
        let file = |name: &str, path: &str| vec![(name.to_string(), path.to_string())];
        let unused = "system/unused/src/main.rs";
        assert!(!about(boot(Boot::default()), unused));
        for holds in [
            Boot {
                services: text("other program=unused start=check:other"),
                ..Boot::default()
            },
            Boot {
                services: text("other program=init files=a,unused"),
                ..Boot::default()
            },
            Boot {
                files: file("unused", "{dir}/unused"),
                ..Boot::default()
            },
            Boot {
                files: file("list", "{crate}/../unused/list.txt"),
                ..Boot::default()
            },
            Boot {
                packages: file("app", "{crate}/../unused/app"),
                ..Boot::default()
            },
            Boot {
                machine: text("disk {crate}/../unused/disk.img"),
                ..Boot::default()
            },
        ] {
            assert!(about(boot(holds.clone()), unused), "{holds:?}");
        }
        for file in ["system/files/src/main.rs", "system/shelld/src/main.rs"] {
            assert!(!about(boot(Boot::default()), file), "{file}");
            for (profile, checks) in [("desktop", vec![]), ("", text("desktop")), ("", text("browser"))] {
                let profile = profile.to_string();
                assert!(
                    about(
                        boot(Boot {
                            profile,
                            checks,
                            ..Boot::default()
                        }),
                        file
                    ),
                    "{file}"
                );
            }
        }
        let hosted = |program: Option<&str>| Test {
            program: program.map(String::from),
            ..boot(Boot::default())
        };
        assert!(!about(hosted(None), "system/tools/src/lib.rs"));
        assert!(about(hosted(Some("load")), "system/tools/src/lib.rs"));
    }

    #[test]
    fn a_check_of_the_image_alone_passes_by_its_own_name() {
        let boot = Boot {
            checks: vec!["fs".into(), "guest".into()],
            services: vec!["guestcheck program=init start=check:guest".into()],
            ..Boot::default()
        };
        assert_eq!(passes(&system(), &boot), ["fscheck", "guestcheck"]);
    }

    #[test]
    fn a_file_outside_the_repositories_is_no_part_of_a_test() {
        let with = |path: &str| Test {
            boots: vec![Boot {
                files: vec![("a".into(), path.into())],
                ..Boot::default()
            }],
            dir: at("system/fsd"),
            ..Test::default()
        };
        let roots = [at("system"), at("os")];
        for path in ["{crate}/a", "{crate}/../../os/a", "{dir}/a", "{image}"] {
            assert_eq!(astray(&with(path), &roots), None, "{path}");
        }
        for path in ["{crate}/../../target/a", "{crate}/../../../a"] {
            assert!(
                astray(&with(path), &roots).unwrap().contains("is in no repository"),
                "{path}"
            );
        }
    }

    #[test]
    fn a_manifest_is_read_without_its_guest_tests() {
        let guest = "\n[package.metadata.silica.guest.up]\nport_type = [\n    [\"a\", 'b'],\n[\"c\", \"d\"],\n]\n";
        let more = "[package.metadata.silica.guest.up.each.a]\nsmp = 4\n";
        let deps = "[dependencies]\na = { path = \"a\" }\n";
        let bare = format!("[package]\nname = \"x\"\n\n{deps}");
        assert_eq!(
            besides_guests(&bare),
            ["[package]", "name = \"x\"", "[dependencies]", "a = { path = \"a\" }"]
        );
        for with in [
            format!("[package]\nname = \"x\"\n{guest}\n{more}\n{deps}"),
            format!("{bare}{guest}{more}"),
        ] {
            assert_eq!(besides_guests(&with), besides_guests(&bare), "{with}");
        }
        for table in [
            "[dependencies]",
            " [ dependencies ]",
            "[\"dependencies\"]",
            "[[bin]]",
            "[package.metadata.silica]",
        ] {
            let hidden = format!("{bare}{guest}{table}\nb = 1\n");
            assert_ne!(besides_guests(&hidden), besides_guests(&bare), "{table}");
        }
    }

    #[test]
    fn what_differs_is_found_wherever_a_guest_can_hold_it() {
        let scratch = Scratch::new(&std::env::temp_dir(), "differs").unwrap();
        let root = scratch.0.canonicalize().unwrap();
        let write = |file: &str, text: &str| {
            let file = root.join(file);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, text).unwrap();
        };
        let commit = |dir: &Path| {
            let as_me = ["-c", "user.name=t", "-c", "user.email=t@localhost"];
            for args in [
                &["init", "-q"][..],
                &["add", "-A"],
                &[&as_me[..], &["commit", "-qm", "x"]].concat(),
            ] {
                git(dir, args).unwrap();
            }
            git(dir, &["rev-parse", "HEAD"]).unwrap()
        };
        let guest = "\n[package.metadata.silica.guest.up]\nlines = [\"it is up\"]\n";
        let manifest = "[package]\nname = \"disk\"\n";
        let mut list = String::from("nightly = \"n\"\n");
        for (name, needs) in [
            ("libc", "upstream = \"u\"\nneeds = [\"system\"]\n"),
            ("system", ""),
            ("os", "needs = [\"system\", \"libc\"]\n"),
            ("above", "needs = [\"os\"]\n"),
        ] {
            write(&format!("{name}/disk/Cargo.toml"), &format!("{manifest}{guest}"));
            write(&format!("{name}/disk/src/main.rs"), "fn main() {}\n");
            let pin = commit(&root.join(name));
            list += &format!("\n[repos.{name}]\ngroup = \"core\"\ncommit = \"{pin}\"\n{needs}");
        }
        write(".gitignore", "/*/\n");
        write("workspace.toml", &list);
        commit(&root);
        let differs = || {
            let manifest = Manifest::parse(&fs::read_to_string(root.join("workspace.toml")).unwrap()).unwrap();
            let workspace = Workspace {
                root: root.clone(),
                manifest,
            };
            changed(&workspace, &root.join("os"), None).map(|all| {
                let inside = |f: &PathBuf| f.strip_prefix(&root).unwrap().display().to_string();
                all.iter().map(inside).collect::<Vec<_>>()
            })
        };
        assert_eq!(differs().unwrap(), [""; 0]);
        for file in ["libc/disk/src/main.rs", "system/disk/src/new.rs", "os/tools/a.sh"] {
            write(file, "new\n");
            assert_eq!(differs().unwrap(), [file]);
            let repo = root.join(file.split('/').next().unwrap());
            git(&repo, &["checkout", "-q", "--", "."]).unwrap();
            git(&repo, &["clean", "-fdq"]).unwrap();
        }
        write("above/disk/src/main.rs", "new\n");
        assert_eq!(differs().unwrap(), [""; 0]);
        fs::rename(root.join("system/disk/src/main.rs"), root.join("system/main.rs")).unwrap();
        assert_eq!(differs().unwrap(), ["system/disk/src/main.rs", "system/main.rs"]);
        fs::rename(root.join("system/main.rs"), root.join("system/disk/src/main.rs")).unwrap();
        write(
            "system/disk/Cargo.toml",
            &format!("{manifest}{}", guest.replace("up", "down")),
        );
        assert_eq!(differs().unwrap(), ["system/disk/Cargo.toml"]);
        write(
            "system/disk/Cargo.toml",
            &format!("{manifest}edition = \"2024\"\n{guest}"),
        );
        let more = "system/disk/Cargo.toml changed in more than its guest tests";
        assert_eq!(differs(), Err(more.into()));
        fs::remove_file(root.join("system/disk/Cargo.toml")).unwrap();
        assert_eq!(differs(), Err(more.into()));
        git(&root.join("system"), &["checkout", "-q", "--", "."]).unwrap();
        write("workspace.toml", &list.replace("\"n\"", "\"m\""));
        assert_eq!(differs(), Err("workspace.toml changed in more than its pins".into()));
        let gone = "0".repeat(40);
        let pin = git(&root.join("system"), &["rev-parse", "HEAD"]).unwrap();
        write("workspace.toml", &list.replace(&pin, &gone));
        let missing = differs().unwrap_err();
        assert!(
            missing.ends_with(&format!("does not have the commit {gone}")),
            "{missing}"
        );
    }
}
