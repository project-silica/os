use crate::guest_boot::{Place, fault, forget, settle};
use crate::guest_choice::{Chosen, astray, changed, choose, in_guests, lost, ours, reached};
use crate::guest_judge;
use crate::guest_kept::{Keeping, Kept};
use crate::init;
use crate::workshop::Workshop;
use crate::{qemu, runs, shell};
use devtools::files::{entries, name};
use devtools::guest::{self, Verdict, beside};
use devtools::guests::{ARCHES, Package, Test, declared, unheard_words, unread};
use devtools::lines::Held;
use devtools::{Done, Stop, stop};
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::Instant;

const USAGE: &str = "usage: dev test --guest [NAME...|all] [--arch amd64|aarch64|riscv64|all] [--repo REPOSITORY] \
                     [--nightly] [--fresh] [--plan] [--names] [--into RUN]";
const PIECES: &str = "SILICA_GUEST_PIECES";
const TOLD: usize = 4;
const KVM: &str = "kvm";
const LENT: [&str; 3] = [KVM, "3d", "sudo"];
const HOST: &str = "case $1 in kvm) have_kvm || echo \"no KVM here\" ;; 3d) host_3d ;; \
                    sudo) sudo -n true 2>/dev/null || echo \"sudo asks for a password\" ;; \
                    *) command -v -- \"$1\" >/dev/null || echo \"$1 is not installed\" ;; esac; :";

#[derive(Debug, Default, PartialEq)]
struct Asked {
    names: Vec<String>,
    arches: Vec<String>,
    repo: Option<String>,
    into: Option<PathBuf>,
    nightly: bool,
    fresh: bool,
    plan: bool,
    list: bool,
}

fn options(args: &[String]) -> Result<Asked, String> {
    let mut asked = Asked::default();
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let mut value = || {
            args.next()
                .cloned()
                .ok_or_else(|| format!("{arg} needs a value ({USAGE})"))
        };
        match arg.as_str() {
            "--arch" => match value()?.as_str() {
                "all" => asked.arches = ARCHES.map(String::from).into(),
                arch if ARCHES.contains(&arch) => asked.arches.push(arch.into()),
                other => return Err(format!("no machine is named {other} ({USAGE})")),
            },
            "--repo" => asked.repo = Some(value()?),
            "--into" => asked.into = Some(value()?.into()),
            "--nightly" => asked.nightly = true,
            "--fresh" => asked.fresh = true,
            "--plan" => asked.plan = true,
            "--names" => asked.list = true,
            other if other.starts_with('-') => return Err(format!("unknown argument {other} ({USAGE})")),
            name => asked.names.push(name.into()),
        }
    }
    Ok(asked)
}

fn read(workshop: &Workshop) -> Result<(Vec<Package>, Vec<Test>), Stop> {
    let mut packages = Vec::new();
    for (repo, dir) in ours(workshop) {
        packages.extend(Package::all(&repo.name, &dir)?);
    }
    let inside = in_guests(workshop, &workshop.os)?;
    let apart = inside.iter().flat_map(|(r, dir)| unread(&r.name, dir, &packages));
    let mut faults: Vec<String> = apart.collect();
    let tests = declared(&packages).unwrap_or_else(|all| {
        faults.extend(all);
        Vec::new()
    });
    faults.extend(unheard_words(&tests, &packages));
    let roots: Vec<PathBuf> = inside.into_iter().map(|(_, dir)| dir).collect();
    for test in &tests {
        let boots = test.boots.iter().filter_map(fault);
        let whole = astray(test, &roots).into_iter().chain(unknown_need(test));
        let about = |why| format!("{}: {}: {why}", test.package, test.name);
        faults.extend(boots.chain(whole).map(about));
    }
    if faults.is_empty() {
        return Ok((packages, tests));
    }
    faults.iter().for_each(|f| println!("ERROR: guests: {f}"));
    stop("nothing was run: a declaration has a mistake")
}

fn unknown_need(test: &Test) -> Option<String> {
    let known = |what: &&String| !LENT.contains(&what.as_str()) && !init::installs(what);
    let what = test.needs_host.iter().find(known)?;
    Some(format!(
        "needs_host: {what:?} is neither {} nor a program that tools/init.sh asks for, so the test would be \
         skipped for ever",
        LENT.join(", ")
    ))
}

type Unit<'a> = (&'a Test, String);

fn units<'a>(asked: &Asked, tests: &'a [Test], chosen: Option<&dyn Fn(&str) -> bool>) -> Result<Vec<Unit<'a>>, String> {
    let named = |t: &&Test| asked.names.contains(&t.name);
    let everything = asked.names.iter().any(|n| n == "all");
    let unknown = asked
        .names
        .iter()
        .find(|n| *n != "all" && !tests.iter().any(|t| t.name == **n));
    if let Some(name) = unknown {
        return Err(format!("no guest test is named {name}"));
    }
    let first = [ARCHES[0].to_string()];
    let arches = if asked.arches.is_empty() {
        &first[..]
    } else {
        &asked.arches
    };
    let mut units = Vec::new();
    for test in tests {
        let by_name = named(&test);
        let chosen = match chosen {
            Some(c) => c(&test.name),
            None => everything,
        };
        if !by_name && (!chosen || test.nightly && !asked.nightly) {
            continue;
        }
        let mut on: Vec<&String> = test.arch.iter().filter(|a| arches.contains(a)).collect();
        if by_name && on.is_empty() {
            if !asked.arches.is_empty() {
                return Err(format!("{} runs on {} alone", test.name, test.arch.join(" and ")));
            }
            on = test.arch.iter().collect();
        }
        units.extend(on.into_iter().map(|arch| (test, arch.clone())));
    }
    units.sort_by_key(|(test, _)| !test.alone);
    Ok(units)
}

fn share<T>(all: Vec<T>, k: usize, n: usize) -> Vec<T> {
    let mine = all.into_iter().enumerate().filter(|(at, _)| at % n == k - 1);
    mine.map(|(_, one)| one).collect()
}

struct Row {
    how: &'static str,
    arch: String,
    name: String,
    why: String,
    seconds: u64,
    held: bool,
}

struct Guests<'a> {
    workshop: &'a Workshop,
    packages: &'a [Package],
    run: &'a Path,
    logs: PathBuf,
}

fn clip(bad: &[String], log: Option<&Path>) -> String {
    if bad.is_empty() {
        return String::new();
    }
    let more = bad.len().saturating_sub(TOLD);
    let more = if more == 0 {
        String::new()
    } else {
        format!("; and {more} more")
    };
    let told = bad[..bad.len().min(TOLD)].join("; ").replace(['\t', '\n'], " ");
    let at = log.map(|log| format!(" (serial: {})", log.display()));
    format!("{told}{more}{}", at.unwrap_or_default())
}

impl Guests<'_> {
    fn stem(&self, test: &Test, arch: &str) -> PathBuf {
        self.logs.join(format!("guest.{arch}")).join(&test.name)
    }

    fn lacks(&self, test: &Test) -> Option<String> {
        test.needs_host.iter().find_map(|what| {
            let asked = shell::with(self.workshop, "guests", HOST).arg(what).output();
            let said = asked.map_or_else(|e| e.to_string(), |o| String::from_utf8_lossy(&o.stdout).trim().into());
            Some(said).filter(|s| !s.is_empty())
        })
    }

    fn program(&self, place: &Place, test: &Test, program: &str) -> Result<(Vec<String>, PathBuf), String> {
        let stem = self.stem(test, place.arch);
        let built = place.program(test, program, &beside(&stem, "tools"))?;
        let log = beside(&stem, "log");
        let cannot = |e: std::io::Error| format!("cannot start {program}: {e}");
        let out = File::create(&log).map_err(cannot)?;
        let mut run = qemu::dying("TERM", built);
        run.env(guest::RUNNER, self.workshop.os.join("tools/dev"))
            .env(guest::NAME, &test.name)
            .env(guest::ARCH, place.arch)
            .env(guest::DIR, place.dir)
            .env(guest::LOGS, &stem)
            .env(PIECES, place.pieces)
            .env("SILICA_WS", &self.workshop.root);
        let run = run
            .stdin(Stdio::null())
            .stdout(out.try_clone().map_err(cannot)?)
            .stderr(out);
        let ended = run.current_dir(place.dir).status().map_err(cannot)?;
        let said = fs::read_to_string(&log).unwrap_or_default();
        let mut bad = guest_judge::program(&test.tests, ended.success(), &said);
        let begun = entries(place.dir)
            .into_iter()
            .filter(|f| f.extension().is_some_and(|e| e == "run"));
        let mut judged = Vec::new();
        for part in begun.map(|f| f.with_extension("")) {
            match Verdict::read(&part) {
                Some(verdict) => {
                    let about = |why: &String| format!("{}: {why}", name(&part));
                    bad.extend(verdict.bad.iter().map(about));
                    judged.push(verdict.guest);
                }
                None => bad.push(format!(
                    "{} was not judged: the program must wait for its end",
                    name(&part)
                )),
            }
        }
        let never = test.boots.iter().filter(|b| !judged.contains(&b.name));
        bad.extend(never.map(|b| format!("the guest {} was never booted", b.name)));
        Ok((bad, log))
    }

    fn one(&self, test: &Test, arch: &str) -> (&'static str, String) {
        if let Some(why) = self.lacks(test) {
            let must = env::var_os("SILICA_REQUIRE_KVM").is_some_and(|v| !v.is_empty());
            let must = must && test.needs_host.iter().any(|w| w == KVM) && !init::kvm();
            return (if must { "fail" } else { "skip" }, why);
        }
        let stem = self.stem(test, arch);
        let dir = self.run.join(format!("guest.{arch}.{}", test.name));
        let made = fs::create_dir_all(&dir).and_then(|()| fs::create_dir_all(stem.parent().unwrap_or(&stem)));
        if let Err(e) = made {
            return ("fail", format!("cannot make {}: {e}", dir.display()));
        }
        let place = Place {
            workshop: self.workshop,
            packages: self.packages,
            pieces: self.run,
            arch,
            dir: &dir,
        };
        let (bad, log) = match &test.program {
            Some(program) => self
                .program(&place, test, program)
                .unwrap_or_else(|why| (vec![why], beside(&stem, "log"))),
            None => {
                let one = |boot| place.boot(test, boot, "guest", &stem, Held::new()).bad;
                (test.boots.iter().flat_map(one).collect(), beside(&stem, "log"))
            }
        };
        let good = bad.is_empty();
        settle(&dir, !good);
        if !good {
            let _ = fs::write(beside(&stem, "why"), bad.join("\n") + "\n");
        } else if env::var_os("SILICA_KEEP_RUN").is_none() {
            let _ = fs::remove_dir_all(&dir);
        }
        (
            if good { "pass" } else { "fail" },
            clip(&bad, Some(log.as_path()).filter(|l| l.is_file())),
        )
    }

    fn all(&self, units: &[Unit], jobs: usize, kept: &Keeping, fresh: bool, tell: &(dyn Fn(&Row) + Sync)) -> Vec<Row> {
        let alone = units.iter().take_while(|(test, _)| test.alone).count();
        let rows = Mutex::new(Vec::new());
        let work = |(test, arch): &Unit| {
            let unit = format!("guest.{arch}/{}", test.name);
            let start = Instant::now();
            let held = !fresh && kept.holds(arch, &unit);
            let (how, why) = if held {
                ("pass", String::new())
            } else {
                self.one(test, arch)
            };
            let row = Row {
                how,
                arch: arch.clone(),
                name: test.name.clone(),
                why,
                seconds: start.elapsed().as_secs(),
                held,
            };
            if how == "pass" && !held {
                kept.passed(arch, &unit, &line(&row), row.seconds);
            }
            tell(&row);
            rows.lock().unwrap_or_else(|e| e.into_inner()).push(row);
        };
        units[..alone].iter().for_each(&work);
        let next = AtomicUsize::new(alone);
        thread::scope(|scope| {
            for _ in 0..jobs.min(units.len() - alone) {
                scope.spawn(|| {
                    while let Some(unit) = units.get(next.fetch_add(1, Ordering::Relaxed)) {
                        work(unit);
                    }
                });
            }
        });
        rows.into_inner().unwrap_or_else(|e| e.into_inner())
    }
}

fn line(row: &Row) -> String {
    format!("{}\tguest.{}\t{}\t{}", row.how, row.arch, row.name, row.why)
}

fn append(file: &Path, lines: &[String]) -> Result<(), String> {
    let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
    let written = OpenOptions::new().create(true).append(true).open(file);
    let written = written.and_then(|mut f| f.write_all(text.as_bytes()));
    written.map_err(|e| format!("cannot write {}: {e}", file.display()))
}

fn uses_repo(packages: &[Package], test: &Test, repo: &str) -> bool {
    let reach = reached(packages, test);
    test.repo == repo
        || packages
            .iter()
            .any(|p| p.repo == repo && reach.contains(p.dir.as_path()))
}

fn differs(workshop: &Workshop, asked: &Asked, packages: &[Package], tests: &[Test]) -> Chosen {
    match changed(workshop, &workshop.os, asked.repo.as_deref()) {
        Ok(files) => choose(packages, tests, &files),
        Err(why) => Chosen::Every(why),
    }
}

pub fn run(args: &[String]) -> Done {
    let asked = options(args)?;
    let workshop = Workshop::find()?;
    if let Some(repo) = &asked.repo {
        workshop
            .manifest
            .repo(repo)
            .ok_or_else(|| format!("{repo} is no repository"))?;
    }
    let (packages, tests) = read(&workshop)?;
    if asked.list {
        tests.iter().for_each(|t| println!("{} {}", t.name, t.arch.join(" ")));
        return Ok(());
    }
    if let Some(name) = lost(&packages) {
        return stop(format!(
            "every guest is about the crate {name}, and no repository here has it"
        ));
    }
    if tests.is_empty() {
        return stop("no crate declares a guest test");
    }
    shell::contain(&workshop, "guests", args)?;
    forget();
    let start = Instant::now();
    let in_repo = |name: &str| {
        asked.repo.as_ref().is_none_or(|repo| {
            tests
                .iter()
                .find(|t| t.name == name)
                .is_some_and(|t| uses_repo(&packages, t, repo))
        })
    };
    let units = if asked.names.is_empty() {
        match differs(&workshop, &asked, &packages, &tests) {
            Chosen::Every(why) => {
                println!("guests: {why}: everything runs");
                units(&asked, &tests, Some(&in_repo))?
            }
            Chosen::These(names) => {
                println!("guests: what differs is about {} of {} tests", names.len(), tests.len());
                units(&asked, &tests, Some(&|n| names.contains(n) && in_repo(n)))?
            }
        }
    } else {
        let all = asked.names.iter().any(|n| n == "all");
        let filter = asked
            .repo
            .as_ref()
            .filter(|_| all)
            .map(|_| &in_repo as &dyn Fn(&str) -> bool);
        units(&asked, &tests, filter)?
    };
    let out = workshop.out()?.dir;
    let mut own = None;
    let run: PathBuf = match &asked.into {
        Some(run) => run.clone(),
        None => own.insert(runs::start(&out.join("runs"), "guests")?).to_path_buf(),
    };
    let mut kept = BTreeMap::new();
    let (mut jobs, mut mine) = (1, (1, 1));
    for (_, arch) in &units {
        if !kept.contains_key(arch) {
            let (store, limits) = Kept::open(&workshop, &run, arch)?;
            (jobs, mine) = (limits.jobs, limits.share);
            kept.insert(arch.clone(), store);
        }
    }
    let key = |arch: &str| Kept::open(&workshop, &run, arch).ok().map(|(kept, _)| kept.key());
    let kept = Keeping::new(kept, name(&run), &key);
    let units = share(units, mine.0, mine.1);
    let by_name = asked.names.iter().any(|n| n != "all");
    let fresh = asked.fresh || by_name || env::var("SILICA_FRESH").is_ok_and(|v| v == "1");
    if asked.plan {
        for (test, arch) in &units {
            let unit = format!("guest.{arch}/{}", test.name);
            let held = !fresh && kept.holds(arch, &unit);
            println!(
                "plan: guest.{arch}::{}: {}",
                test.name,
                if held { "passed on these inputs" } else { "to run" }
            );
        }
        return Ok(());
    }
    let guests = Guests {
        workshop: &workshop,
        packages: &packages,
        run: &run,
        logs: out.join("logs").join(name(&run)),
    };
    let quiet = asked.into.is_some();
    let ended = |moved: usize| match moved {
        0 => (),
        n => println!("guests: {n} results are not kept: a source or a tool changed while the guests ran"),
    };
    let rows = guests.all(&units, jobs, &kept, fresh, &|row| {
        if !quiet && row.how == "pass" && !row.held {
            println!("guest.{}::{}: ok ({} s)", row.arch, row.name, row.seconds);
        }
    });
    ended(kept.end());
    if quiet {
        append(&run.join("results.tsv"), &rows.iter().map(line).collect::<Vec<_>>())?;
        let unit = |row: &Row| match row.held {
            true => format!("held\tguest.{}/{}", row.arch, row.name),
            false => format!("ran\tguest.{}/{}\t{}\t0", row.arch, row.name, row.seconds),
        };
        append(&run.join("units.tsv"), &rows.iter().map(unit).collect::<Vec<_>>())?;
        return Ok(());
    }
    let count = |how: &str| rows.iter().filter(|r| r.how == how).count();
    let (held, failed) = (rows.iter().filter(|r| r.held).count(), count("fail"));
    if held > 0 {
        println!("guests: {held} passed on these inputs before (--fresh runs them again)");
    }
    for (how, word) in [("skip", "SKIP"), ("fail", "ERROR")] {
        for row in rows.iter().filter(|r| r.how == how) {
            println!("{word}: guest.{}::{}: {}", row.arch, row.name, row.why);
        }
    }
    println!(
        "RESULT: pass={} fail={failed} skipped={} time={}",
        count("pass"),
        count("skip"),
        start.elapsed().as_secs()
    );
    if failed == 0 { Ok(()) } else { Err(Stop::Failed) }
}

fn given(name: &str) -> Result<String, String> {
    env::var(name).map_err(|_| format!("{name} is not set: this is started by a guest test's program"))
}

fn within<T>(
    act: impl FnOnce(&Place, &Path) -> Result<T, Stop>,
    packages: &[Package],
    workshop: &Workshop,
) -> Result<T, Stop> {
    let (pieces, dir) = (PathBuf::from(given(PIECES)?), PathBuf::from(given(guest::DIR)?));
    let (arch, logs) = (given(guest::ARCH)?, PathBuf::from(given(guest::LOGS)?));
    let place = Place {
        workshop,
        packages,
        pieces: &pieces,
        arch: &arch,
        dir: &dir,
    };
    act(&place, &logs)
}

pub fn boot(args: &[String]) -> Done {
    let [guest, part, with @ ..] = args else {
        return stop("usage: guest-boot GUEST PART [NAME=VALUE...]");
    };
    let mut held = Held::new();
    for pair in with {
        let (name, value) = pair.split_once('=').ok_or_else(|| format!("{pair} is no NAME=VALUE"))?;
        held.insert(name.into(), value.into());
    }
    let workshop = Workshop::find()?;
    let (packages, tests) = read(&workshop)?;
    let wanted = given(guest::NAME)?;
    let test = tests.iter().find(|t| t.name == wanted);
    let test = test.ok_or_else(|| format!("no guest test is named {wanted}"))?;
    let boot = test.boots.iter().find(|b| b.name == *guest);
    let boot = boot.ok_or_else(|| format!("{wanted} declares no guest {guest}"))?;
    let act = |place: &Place, logs: &Path| {
        let verdict = place.boot(test, boot, part, &beside(logs, part), held);
        verdict.write(&place.dir.join(part))?;
        verdict.bad.iter().for_each(|why| println!("ERROR: {guest}: {why}"));
        if verdict.bad.is_empty() {
            Ok(())
        } else {
            Err(Stop::Failed)
        }
    };
    within(act, &packages, &workshop)
}

pub fn pieces(args: &[String]) -> Done {
    let [kind] = args else {
        return stop("usage: guest-pieces kernel|system");
    };
    let workshop = Workshop::find()?;
    let act = |place: &Place, logs: &Path| Ok(place.pieces(kind, &beside(logs, "pieces"))?);
    let made = within(act, &[], &workshop)?;
    println!("{}", made.display());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{Asked, clip, options, share, units, unknown_need};
    use devtools::guests::Test;
    use std::path::Path;

    fn asked(args: &[&str]) -> Asked {
        options(&args.iter().map(|a| a.to_string()).collect::<Vec<_>>()).unwrap()
    }

    #[test]
    fn every_share_together_is_everything_once() {
        for n in 1..9 {
            let all: Vec<usize> = (0..23).collect();
            let mut shares: Vec<usize> = (1..=n).flat_map(|k| share(all.clone(), k, n)).collect();
            shares.sort_unstable();
            assert_eq!(shares, all, "{n} shares");
        }
    }

    #[test]
    fn a_failure_names_its_first_reasons_and_where_the_rest_is() {
        let bad: Vec<String> = (1..=6).map(|n| format!("why {n}\tso")).collect();
        let told = clip(&bad, Some(Path::new("/logs/x.log")));
        assert_eq!(
            told,
            "why 1 so; why 2 so; why 3 so; why 4 so; and 2 more (serial: /logs/x.log)"
        );
        assert_eq!(clip(&bad[..1], None), "why 1 so");
        assert_eq!(clip(&[], None), "");
    }

    fn chosen(args: &[&str], differs: Option<&dyn Fn(&str) -> bool>) -> Result<Vec<String>, String> {
        let test = |name: &str, arch: &[&str]| Test {
            name: name.into(),
            arch: arch.iter().map(|a| a.to_string()).collect(),
            nightly: name == "slow",
            alone: name == "timed",
            ..Test::default()
        };
        let all = [
            test("up", &["amd64", "riscv64"]),
            test("slow", &["amd64"]),
            test("timed", &["amd64"]),
            test("smmu", &["aarch64"]),
        ];
        let units = units(&asked(args), &all, differs)?;
        Ok(units.iter().map(|(t, arch)| format!("{} {arch}", t.name)).collect())
    }

    #[test]
    fn a_name_runs_its_test_and_everything_runs_what_the_machine_can() {
        for (args, runs) in [
            (&["up"][..], &["up amd64"][..]),
            (&["slow"], &["slow amd64"]),
            (&["smmu"], &["smmu aarch64"]),
            (&["all"], &["timed amd64", "up amd64"]),
            (&["all", "--nightly"], &["timed amd64", "up amd64", "slow amd64"]),
            (
                &["all", "--arch", "all"],
                &["timed amd64", "up amd64", "up riscv64", "smmu aarch64"],
            ),
            (&["all", "slow"], &["timed amd64", "up amd64", "slow amd64"]),
        ] {
            assert_eq!(chosen(args, None).unwrap(), runs, "{args:?}");
        }
        assert_eq!(chosen(&["up", "dwon"], None), Err("no guest test is named dwon".into()));
        for args in [["smmu", "--arch", "amd64"], ["smmu", "--arch", "riscv64"]] {
            assert_eq!(chosen(&args, None), Err("smmu runs on aarch64 alone".into()));
        }
        let about = |name: &str| ["up", "slow"].contains(&name);
        assert_eq!(chosen(&[], Some(&about)).unwrap(), ["up amd64"]);
        assert_eq!(
            chosen(&["--nightly"], Some(&about)).unwrap(),
            ["up amd64", "slow amd64"]
        );
    }

    #[test]
    fn a_need_that_no_machine_can_meet_is_a_fault_and_not_a_skip() {
        let needs = |what: &str| Test {
            needs_host: vec![what.into()],
            ..Test::default()
        };
        for known in ["kvm", "3d", "sudo", "swtpm", "mkfs.fat"] {
            assert_eq!(unknown_need(&needs(known)), None);
        }
        for wrong in ["KVM", "swptm", "sh", ""] {
            assert!(unknown_need(&needs(wrong)).is_some(), "{wrong}");
        }
    }

    #[test]
    fn an_option_that_is_not_known_is_an_error() {
        for wrong in ["--guests", "--arch", "--into"] {
            assert!(options(&[wrong.into()]).is_err(), "{wrong}");
        }
        assert!(options(&["--arch".into(), "z80".into()]).is_err());
        assert_eq!(asked(&["up", "--fresh"]).names, ["up"]);
        assert_eq!(asked(&["--arch", "all"]).arches.len(), 3);
    }
}
