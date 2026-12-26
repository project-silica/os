use crate::shell;
use crate::workshop::Workshop;
use devtools::files::{Scratch, entries, name, put, replace};
use devtools::{Done, Stop, stop};
use std::collections::BTreeMap;
use std::env;
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Condvar, Mutex};
use std::thread;
use std::time::Instant;

const PRUNED: [&str; 3] = ["vendor", "target", ".git"];
const DEEP: usize = 3;
const FLOORS: &str = "coverage-floor.tsv";
const KILLED: [i32; 2] = [124, 137];

#[derive(Clone, PartialEq)]
struct Target {
    id: String,
    repo: String,
    dir: PathBuf,
    name: String,
}

#[derive(PartialEq)]
enum Mode {
    Run,
    List,
    Report,
}

struct Asked {
    mode: Mode,
    repos: Vec<String>,
    targets: Vec<String>,
    shard: Option<(usize, usize)>,
    secs: u64,
    unit: u64,
    save: bool,
}

struct Fuzz {
    out: PathBuf,
    secs: u64,
    unit: u64,
    grace: u64,
    nightly: Option<(&'static str, String)>,
    build_limit: String,
    sanitizer: String,
    save: bool,
    cargo: BTreeMap<String, (PathBuf, PathBuf)>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Stats {
    cov: u64,
    ft: u64,
    corpus: u64,
    execs: u64,
}

struct Fault {
    whys: Vec<String>,
    seen: Stats,
    status: &'static str,
}

impl Fault {
    fn new(status: &'static str, seen: Stats, why: impl Into<String>) -> Fault {
        Fault {
            whys: vec![why.into()],
            seen,
            status,
        }
    }
}

struct Binary<'a> {
    dir: &'a Path,
    file: PathBuf,
}

impl Binary<'_> {
    fn run<I: AsRef<OsStr>>(&self, limit: u64, log: &Path, args: impl IntoIterator<Item = I>) -> i32 {
        let mut run = limited(&limit.to_string(), &self.file);
        run.args(args).env("RUST_BACKTRACE", "1").current_dir(self.dir);
        logged(&mut run, log)
    }
}

fn limited(limit: &str, program: &Path) -> Command {
    let mut run = Command::new("timeout");
    run.args(["-k", "10", limit]).arg(program);
    run
}

fn logged(run: &mut Command, log: &Path) -> i32 {
    let status = File::create(log).and_then(|out| {
        let err = out.try_clone()?;
        run.stdin(Stdio::null()).stdout(out).stderr(err).status()
    });
    match status {
        Ok(status) => status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or_default()),
        Err(e) => {
            let _ = fs::write(log, format!("error: {e}\n"));
            127
        }
    }
}

fn read(file: &Path) -> String {
    String::from_utf8_lossy(&fs::read(file).unwrap_or_default()).into_owned()
}

fn cut(text: &str, longest: usize) -> String {
    text.chars().take(longest).collect()
}

fn first_error(log: &Path) -> String {
    let text = read(log);
    let starts = |l: &&str| ["error", "ERROR", "Error"].iter().any(|e| l.starts_with(e));
    let named = |l: &&str| starts(l) || l.contains("panicked") || l.contains("assertion");
    cut(text.lines().find(named).unwrap_or_default(), 140)
}

fn number(text: &str) -> u64 {
    let end = text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len());
    text[..end].parse().unwrap_or(0)
}

fn stats(log: &str) -> Stats {
    let mut seen = Stats::default();
    for line in log.lines() {
        if let Some(executed) = line.strip_prefix("stat::number_of_executed_units:") {
            seen.execs = number(executed.trim_start());
        }
        let Some((_, after)) = line.split_once("cov: ") else {
            continue;
        };
        let words: Vec<&str> = after.split(' ').take(5).collect();
        let [cov, "ft:", ft, "corp:", corpus] = words[..] else {
            continue;
        };
        (seen.cov, seen.ft, seen.corpus) = (number(cov), number(ft), number(corpus));
        if let Some(count) = line.strip_prefix('#') {
            seen.execs = seen.execs.max(number(count));
        }
    }
    seen
}

fn sanitizer_error(line: &str) -> bool {
    let after = line
        .strip_prefix("==")
        .map(|l| l.trim_start_matches(|c: char| c.is_ascii_digit()));
    after.is_some_and(|l| l.starts_with("==ERROR"))
}

fn broken_seed(log: &str) -> Option<String> {
    log.lines()
        .any(|l| l.starts_with("SUMMARY: libFuzzer: ") || sanitizer_error(l))
        .then(|| {
            let told = |l: &&str| l.contains("panicked at") || sanitizer_error(l) || l.starts_with("SUMMARY");
            let lines: Vec<&str> = log.lines().skip_while(|l| !told(l)).take(2).collect();
            cut(&lines.join(" "), 160)
        })
}

fn why_crashed(log: &str) -> String {
    const SAID: [&str; 5] = [
        "ERROR: AddressSanitizer",
        "ERROR: LeakSanitizer",
        "ERROR: libFuzzer",
        "panicked at",
        "deadly signal",
    ];
    let line = log.lines().find(|l| SAID.iter().any(|s| l.contains(s)));
    cut(line.unwrap_or("see log"), 140)
}

fn floor(dir: &Path, target: &str) -> Option<u64> {
    let text = read(&dir.join(FLOORS));
    let mut rows = text.lines().filter_map(|l| l.split_once('\t'));
    rows.find(|(name, _)| *name == target)?.1.parse().ok()
}

fn names(dir: &Path) -> Vec<String> {
    let shown = |n: &String| !n.starts_with('.');
    entries(dir).iter().map(|f| name(f)).filter(shown).collect()
}

fn path_arg(flag: &str, dir: &Path) -> String {
    format!("{flag}{}/", dir.display())
}

impl Fuzz {
    fn seeds(&self, binary: &Binary, target: &Target, out: &Path) -> (u64, String) {
        let seeds = target.dir.join("corpus").join(&target.name);
        let log = out.join("seed.log");
        let _ = fs::remove_file(&log);
        if entries(&seeds).is_empty() {
            return (0, String::new());
        }
        let args = [
            "-runs=0".into(),
            format!("-timeout={}", self.unit),
            path_arg("-artifact_prefix=", &out.join("crashes")),
            seeds.display().to_string(),
        ];
        binary.run(self.unit * 4 + 300, &log, args);
        let said = read(&log);
        let reached = said.lines().filter_map(|l| l.split_once("INITED cov: ")).next_back();
        (reached.map_or(0, |(_, n)| number(n)), said)
    }

    fn build<'a>(&self, target: &'a Target, out: &Path) -> Result<Binary<'a>, Fault> {
        let (cargo, builds) = &self.cargo[&target.repo];
        let said = Command::new("rustc")
            .arg("-vV")
            .envs(self.nightly.clone())
            .current_dir(&target.dir)
            .output();
        let said = said
            .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
            .unwrap_or_default();
        let host = said.lines().find_map(|l| l.strip_prefix("host: "));
        let log = out.join("build.log");
        let mut build = limited(&self.build_limit, Path::new("cargo-fuzz"));
        build.args(["build", "--fuzz-dir"]).arg(&target.dir);
        build.arg("--target-dir").arg(builds);
        if let Some(host) = host {
            build.args(["--target", host]);
        }
        build
            .args(["-s", &self.sanitizer, &target.name])
            .env("CARGO", cargo)
            .envs(self.nightly.clone())
            .env("CARGO_TARGET_DIR", builds)
            .env("CARGO_TERM_COLOR", "never")
            .env("RUST_BACKTRACE", "1")
            .current_dir(&target.dir);
        let ended = logged(&mut build, &log);
        let file = builds.join(host.unwrap_or_default()).join("release").join(&target.name);
        let why = if ended != 0 {
            first_error(&log)
        } else if !file.is_file() {
            format!("no fuzz binary {} after the build", file.display())
        } else {
            return Ok(Binary { dir: &target.dir, file });
        };
        let why = format!("build failed: {why} (log: {})", log.display());
        Err(Fault::new("build-failed", Stats::default(), why))
    }

    fn replay(&self, binary: &Binary, target: &Target, out: &Path) -> Result<(), Fault> {
        let crashes = out.join("crashes");
        for known in names(&crashes) {
            let (file, log) = (crashes.join(&known), out.join("replay.log"));
            let args = [file.display().to_string(), format!("-timeout={}", self.unit)];
            if binary.run(self.unit + 60, &log, args) != 0 {
                let why = format!(
                    "known reproducer still fails: {} (rerun: fuzz.sh --target {}; log: {})",
                    file.display(),
                    target.id,
                    log.display()
                );
                return Err(Fault::new("known-crash", Stats::default(), why));
            }
            put(&file, &out.join("corpus").join(format!("regress-{known}")));
        }
        Ok(())
    }

    fn explore(&self, binary: &Binary, target: &Target, out: &Path) -> Result<Stats, Fault> {
        let (crashes, log, corpus) = (out.join("crashes"), out.join("run.log"), out.join("corpus"));
        let before = names(&crashes);
        let mut args = vec![corpus.display().to_string()];
        let seeds = target.dir.join("corpus").join(&target.name);
        args.extend(seeds.is_dir().then(|| seeds.display().to_string()));
        args.extend([
            format!("-max_total_time={}", self.secs),
            path_arg("-artifact_prefix=", &crashes),
            format!("-timeout={}", self.unit),
            "-print_final_stats=1".into(),
        ]);
        let limit = self.secs + self.grace;
        let ended = binary.run(limit, &log, args);
        let said = read(&log);
        let seen = stats(&said);
        let mut found = names(&crashes);
        found.retain(|f| !before.contains(f));
        let shown = log.display();
        if !found.is_empty() {
            let why = why_crashed(&said);
            let tell = |f: &String| {
                let kind = f.split('-').next().unwrap_or_default();
                let file = crashes.join(f);
                let (file, id) = (file.display(), &target.id);
                format!("{kind}: {why}; reproducer {file} (rerun: fuzz.sh --target {id}; log: {shown})")
            };
            return Err(Fault {
                whys: found.iter().map(tell).collect(),
                seen,
                status: "crash",
            });
        }
        if KILLED.contains(&ended) {
            let why = format!("timeout: no exit within {limit} s (log: {shown})");
            return Err(Fault::new("timeout", seen, why));
        }
        if ended != 0 {
            let first = first_error(&log);
            let why = format!("fuzzer exited with status {ended} and no reproducer: {first} (log: {shown})");
            return Err(Fault::new("failed", seen, why));
        }
        Ok(seen)
    }

    fn keep(
        &self,
        binary: &Binary,
        target: &Target,
        out: &Path,
        seen: Stats,
        floor: Option<u64>,
    ) -> Result<u64, Fault> {
        let seeds = target.dir.join("corpus").join(&target.name);
        let log = out.join("merge.log");
        let made = fs::create_dir_all(&seeds).is_ok();
        let args = [
            "-merge=1".into(),
            format!("-timeout={}", self.unit),
            seeds.display().to_string(),
            out.join("corpus").display().to_string(),
        ];
        if !made || binary.run(self.secs + self.grace, &log, args) != 0 {
            let why = format!("merge into {} failed (log: {})", seeds.display(), log.display());
            return Err(Fault::new("failed", seen, why));
        }
        let (reached, _) = self.seeds(binary, target, out);
        if let Some(floor) = floor.filter(|f| reached < *f) {
            let why = format!(
                "coverage dropped: after this run the committed seeds reach {reached} edges, still under the floor {floor} (the corpus keeps what was found: fuzz longer; log: {})",
                out.join("seed.log").display()
            );
            return Err(Fault::new("coverage-drop", Stats { cov: reached, ..seen }, why));
        }
        let file = target.dir.join(FLOORS);
        let written = self.alone().and_then(|_alone| {
            let text = read(&file);
            let other =
                |l: &&str| ![target.name.as_str(), "target"].contains(&l.split('\t').next().unwrap_or_default());
            let mut rows: Vec<String> = text.lines().filter(other).map(String::from).collect();
            rows.push(format!("{}\t{reached}", target.name));
            rows.sort();
            replace(&file, &format!("target\tedges\n{}\n", rows.join("\n")))
        });
        written.map_err(|why| Fault::new("failed", seen, why))?;
        Ok(reached)
    }

    fn explored(&self, target: &Target) -> Result<(Stats, u64, u64), Fault> {
        let none = |status, why: String| Fault::new(status, Stats::default(), why);
        let manifest = target.dir.join("Cargo.toml");
        if !read(&manifest).contains("libfuzzer-sys") {
            let why = format!("{} does not depend on libfuzzer-sys", manifest.display());
            return Err(none("invalid", why));
        }
        let out = self.out.join(&target.repo).join(target.id.replace(['/', ':'], "_"));
        for part in ["corpus", "crashes"] {
            let part = out.join(part);
            fs::create_dir_all(&part).map_err(|e| none("failed", format!("cannot create {}: {e}", part.display())))?;
        }
        let out = fs::canonicalize(&out).unwrap_or(out);
        let binary = self.build(target, &out)?;
        self.replay(&binary, target, &out)?;
        let floor = floor(&target.dir, &target.name);
        let (reached, said) = self.seeds(&binary, target, &out);
        let at = |status, why: String| {
            Fault::new(
                status,
                Stats {
                    cov: reached,
                    ..Stats::default()
                },
                why,
            )
        };
        let log = out.join("seed.log");
        if floor.unwrap_or(0) == 0 && !self.save {
            let why = format!(
                "no coverage floor: {} has no non-zero row for {} (run fuzz.sh --target {} --save and commit the corpus and floor)",
                target.dir.join(FLOORS).display(),
                target.name,
                target.id
            );
            return Err(at("no-floor", why));
        }
        if let Some(why) = broken_seed(&said) {
            return Err(at(
                "seed-crash",
                format!("a committed seed fails: {why} (log: {})", log.display()),
            ));
        }
        if let Some(floor) = floor.filter(|f| reached < *f && !self.save) {
            let why = format!(
                "coverage dropped: the committed seeds reach {reached} edges, the floor is {floor} (log: {})",
                log.display()
            );
            return Err(at("coverage-drop", why));
        }
        let seen = self.explore(&binary, target, &out)?;
        if self.save {
            let kept = self.keep(&binary, target, &out, seen, floor)?;
            return Ok((seen, kept, kept));
        }
        Ok((seen, floor.unwrap_or(0), reached))
    }

    fn alone(&self) -> Result<File, String> {
        let file = self.out.join(".lock");
        let lock = File::options().append(true).create(true).open(&file);
        let held = lock.and_then(|f| f.lock().map(|()| f));
        held.map_err(|e| format!("cannot lock {}: {e}", file.display()))
    }

    fn row(&self, id: &str, seen: Stats, status: &str) -> Result<(), String> {
        let file = self.out.join("coverage.tsv");
        let _alone = self.alone()?;
        let mut text = String::from("id\tedges\tfeatures\tcorpus\texecs\tstatus\n");
        if file.exists() {
            let old = fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
            for line in old
                .lines()
                .filter(|l| ![id, "id"].contains(&l.split('\t').next().unwrap_or_default()))
            {
                text += line;
                text.push('\n');
            }
        }
        let Stats { cov, ft, corpus, execs } = seen;
        text += &format!("{id}\t{cov}\t{ft}\t{corpus}\t{execs}\t{status}\n");
        replace(&file, &text)
    }

    fn target(&self, target: &Target) -> Result<String, Vec<String>> {
        let start = Instant::now();
        let id = &target.id;
        match self.explored(target) {
            Ok((seen, floor, reached)) => {
                let kept = self.row(id, seen, "ok");
                kept.map_err(|why| vec![format!("cannot publish coverage: {why}")])?;
                let Stats { cov, ft, corpus, execs } = seen;
                let took = start.elapsed().as_secs();
                Ok(format!(
                    "ok execs={execs} cov={cov} ft={ft} corpus={corpus} floor={floor} seeds={reached} time={took}s"
                ))
            }
            Err(Fault { mut whys, seen, status }) => {
                whys.extend(self.row(id, seen, status).err());
                Err(whys)
            }
        }
    }
}

struct Gate {
    free: Mutex<usize>,
    freed: Condvar,
}

struct Pass<'a>(&'a Gate);

impl Gate {
    fn enter(&self) -> Pass<'_> {
        let free = self.free.lock().unwrap_or_else(|e| e.into_inner());
        let mut free = self
            .freed
            .wait_while(free, |free| *free == 0)
            .unwrap_or_else(|e| e.into_inner());
        *free -= 1;
        Pass(self)
    }
}

impl Drop for Pass<'_> {
    fn drop(&mut self) {
        *self.0.free.lock().unwrap_or_else(|e| e.into_inner()) += 1;
        self.0.freed.notify_one();
    }
}

fn side_by_side<T: Sync, R: Send>(
    jobs: usize,
    all: &[T],
    work: impl Fn(&T) -> R + Sync,
    mut each: impl FnMut(&T, Option<R>),
) {
    let gate = Gate {
        free: Mutex::new(jobs.max(1)),
        freed: Condvar::new(),
    };
    thread::scope(|threads| {
        let mut started = Vec::new();
        for one in all {
            let pass = gate.enter();
            let work = &work;
            started.push((
                one,
                threads.spawn(move || {
                    let _pass = pass;
                    work(one)
                }),
            ));
        }
        for (one, thread) in started {
            each(one, thread.join().ok());
        }
    });
}

fn positive(text: &str) -> Option<u64> {
    let digits = !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit());
    text.parse().ok().filter(|n| digits && *n >= 1)
}

fn set(name: &str) -> Option<String> {
    env::var(name).ok().filter(|v| !v.is_empty())
}

fn setting(name: &str, default: u64) -> String {
    set(name).unwrap_or_else(|| default.to_string())
}

fn seconds(what: &str, text: &str) -> Result<u64, Stop> {
    match positive(text) {
        Some(n) => Ok(n),
        None => stop(format!("{what} must be a positive number of seconds, got '{text}'")),
    }
}

fn shard(text: &str) -> Result<(usize, usize), Stop> {
    let Some((k, n)) = text.split_once('/').filter(|(_, n)| !n.contains('/')) else {
        return stop(format!("--shard must be <k>/<n>, got '{text}'"));
    };
    match (positive(k), positive(n)) {
        (Some(k), Some(n)) if k <= n => Ok((k as usize, n as usize)),
        _ => stop(format!("--shard must be <k>/<n> with 1 <= k <= n, got '{text}'")),
    }
}

fn asked(workshop: &Workshop, args: &[String]) -> Result<Asked, Stop> {
    let mut asked = Asked {
        mode: Mode::Run,
        repos: Vec::new(),
        targets: Vec::new(),
        shard: None,
        secs: 0,
        unit: 0,
        save: false,
    };
    let (mut secs, mut unit) = (setting("SILICA_FUZZ_TIME", 60), setting("SILICA_FUZZ_UNIT_TIMEOUT", 30));
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let mut value = |what: &str| match args.next() {
            Some(value) => Ok(value.clone()),
            None => stop(format!("{arg} needs {what}")),
        };
        match arg.as_str() {
            "--repo" => asked.repos.push(value("a repository")?),
            "--target" => asked.targets.push(value("a target")?),
            "--shard" => asked.shard = Some(shard(&value("<k>/<n>")?)?),
            "--time" => secs = value("seconds")?,
            "--unit-timeout" => unit = value("seconds")?,
            "--save" => asked.save = true,
            "--list" => asked.mode = Mode::List,
            "--report" => asked.mode = Mode::Report,
            _ => return stop(format!("unknown argument {arg}")),
        }
    }
    asked.secs = seconds("--time", &secs)?;
    asked.unit = seconds("--unit-timeout", &unit)?;
    if let Some(repo) = asked.repos.iter().find(|r| !workshop.repos.contains(r)) {
        return stop(format!("unknown repo {repo}"));
    }
    if asked.repos.is_empty() {
        asked.repos = workshop.repos.clone();
    }
    Ok(asked)
}

fn fuzz_crates(dir: &Path, depth: usize, found: &mut Vec<PathBuf>) {
    for entry in entries(dir) {
        let is_dir = fs::symlink_metadata(&entry).is_ok_and(|m| m.is_dir());
        if !is_dir || PRUNED.contains(&name(&entry).as_str()) {
            continue;
        }
        let manifest = fs::symlink_metadata(entry.join("Cargo.toml"));
        if name(&entry) == "fuzz" && manifest.is_ok_and(|m| m.is_file()) {
            found.push(entry.clone());
        }
        if depth < DEEP {
            fuzz_crates(&entry, depth + 1, found);
        }
    }
}

fn declares(manifest: &str, target: &str) -> bool {
    let named = |l: &str| {
        let value = l.strip_prefix("name").and_then(|l| l.trim_start().strip_prefix('='));
        value.is_some_and(|v| v.trim_start().starts_with(&format!("\"{target}\"")))
    };
    !manifest.lines().any(|l| l.starts_with("[[bin]]")) || manifest.lines().any(named)
}

fn discover(workshop: &Workshop, repos: &[String]) -> Vec<Target> {
    let mut all = Vec::new();
    for repo in repos {
        let root = workshop.root.join(repo);
        let mut crates = Vec::new();
        fuzz_crates(&root, 1, &mut crates);
        for dir in crates {
            let manifest = read(&dir.join("Cargo.toml"));
            let of = dir
                .parent()
                .and_then(|c| c.strip_prefix(&root).ok())
                .unwrap_or(Path::new(""));
            for file in entries(&dir.join("fuzz_targets")) {
                let named = name(&file);
                let Some(target) = named.strip_suffix(".rs").filter(|_| file.is_file()) else {
                    continue;
                };
                if target.starts_with('.') || !declares(&manifest, target) {
                    continue;
                }
                all.push(Target {
                    id: format!("{}::{target}", Path::new(repo).join(of).display()).replace("/::", "::"),
                    repo: repo.clone(),
                    dir: dir.clone(),
                    name: target.into(),
                });
            }
        }
    }
    all.sort_by(|a, b| a.id.cmp(&b.id));
    all.dedup();
    all
}

fn chosen(all: Vec<Target>, asked: &Asked) -> Result<Vec<Target>, Stop> {
    let mut some = all;
    if !asked.targets.is_empty() {
        let all = std::mem::take(&mut some);
        for wanted in &asked.targets {
            let mut known = false;
            for target in all.iter().filter(|t| t.id == *wanted || t.name == *wanted) {
                known = true;
                if !some[..].contains(target) {
                    some.push(target.clone());
                }
            }
            if !known {
                return stop(format!("no fuzz target {wanted} (see fuzz.sh --list)"));
            }
        }
    }
    if let Some((k, n)) = asked.shard {
        some = some.into_iter().skip(k - 1).step_by(n).collect();
    }
    Ok(some)
}

fn told(workshop: &Workshop, function: &str, repo: &str) -> Result<String, String> {
    let out = shell::call(workshop, "fuzz", "")
        .args([function, repo])
        .stderr(Stdio::inherit())
        .output();
    let out = out.map_err(|e| format!("cannot run bash: {e}"))?;
    if !out.status.success() {
        return Err(format!("{function} {repo} failed"));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim_end().into())
}

fn cargo_for(workshop: &Workshop, cache: &Path, repo: &str) -> Result<PathBuf, String> {
    let cannot = |e: std::io::Error| format!("cannot write into {}: {e}", cache.display());
    fs::create_dir_all(cache.join("fuzz-target")).map_err(cannot)?;
    let patch = told(workshop, "write_cargo_patch", repo)?;
    let vendor = told(workshop, "merged_vendor", repo)?;
    let stage = Scratch::new(cache, ".fuzz-cargo")?;
    let (made, wrapper) = (stage.0.join("cargo"), cache.join("fuzz-cargo.sh"));
    let mut file = File::create(&made).map_err(cannot)?;
    writeln!(
        file,
        "#!/bin/sh\nexec cargo --config \"{patch}\" --config 'source.vendored-sources.directory=\"{vendor}\"' \"$@\""
    )
    .and_then(|()| file.set_permissions(fs::Permissions::from_mode(0o700)))
    .and_then(|()| fs::rename(&made, &wrapper))
    .map_err(cannot)?;
    Ok(wrapper)
}

pub fn run(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    let asked = asked(&workshop, args)?;
    let grace = seconds("SILICA_FUZZ_GRACE", &setting("SILICA_FUZZ_GRACE", 120))?;
    let place = workshop.out()?;
    let out = place.dir.join("fuzz");
    if asked.mode == Mode::Report {
        let file = out.join("coverage.tsv");
        match fs::read_to_string(&file) {
            Ok(text) => print!("{text}"),
            Err(_) => println!("fuzz: no coverage report yet ({})", file.display()),
        }
        return Ok(());
    }
    let targets = chosen(discover(&workshop, &asked.repos), &asked)?;
    if asked.mode == Mode::List {
        targets.iter().for_each(|t| println!("{}", t.id));
        return Ok(());
    }
    if targets.is_empty() {
        println!("fuzz: no fuzz targets in {}", asked.repos.join(" "));
        println!("RESULT: pass=0 fail=0 skipped=0 time=0");
        return Ok(());
    }
    shell::contain(&workshop, "fuzz", args)?;
    fs::create_dir_all(&out).map_err(|e| format!("cannot create {}: {e}", out.display()))?;
    let mut cargo = BTreeMap::new();
    for target in &targets {
        if !cargo.contains_key(&target.repo) {
            let cache = workshop.cache(&place, &target.repo);
            let wrapper = cargo_for(&workshop, &cache, &target.repo)?;
            cargo.insert(target.repo.clone(), (wrapper, cache.join("fuzz-target")));
        }
    }
    let nightly = workshop.setting("nightly");
    let fuzz = Fuzz {
        out,
        secs: asked.secs,
        unit: asked.unit,
        grace,
        nightly: (!nightly.is_empty()).then(|| ("RUSTUP_TOOLCHAIN", nightly.into())),
        build_limit: setting("SILICA_FUZZ_BUILD_LIMIT", 1800),
        sanitizer: set("SILICA_FUZZ_SANITIZER").unwrap_or("address".into()),
        save: asked.save,
        cargo,
    };
    let half = thread::available_parallelism().map_or(1, |n| n.get() as u64 / 2);
    let jobs = positive(&setting("SILICA_FUZZ_JOBS", half)).unwrap_or(1);
    let start = Instant::now();
    let (mut pass, mut fail) = (0, 0);
    side_by_side(
        jobs as usize,
        &targets,
        |t| fuzz.target(t),
        |target, ended| {
            let id = &target.id;
            match ended.unwrap_or_else(|| Err(vec!["worker ended without a result".into()])) {
                Ok(line) => {
                    println!("fuzz: {id}: {line}");
                    pass += 1;
                }
                Err(whys) => {
                    whys.iter().for_each(|why| println!("ERROR: fuzz: {id}: {why}"));
                    fail += 1;
                }
            }
        },
    );
    println!(
        "RESULT: pass={pass} fail={fail} skipped=0 time={}",
        start.elapsed().as_secs()
    );
    if fail == 0 { Ok(()) } else { Err(Stop::Failed) }
}

#[cfg(test)]
mod tests {
    use super::{Stats, broken_seed, side_by_side, stats};

    #[test]
    fn a_target_whose_worker_is_gone_is_told_apart_and_the_others_are_kept_in_order() {
        let mut ended = Vec::new();
        let work = |n: &u32| if *n == 2 { panic!("gone") } else { n * 10 };
        side_by_side(2, &[1, 2, 3, 4], work, |n, result| ended.push((*n, result)));
        assert_eq!(ended, [(1, Some(10)), (2, None), (3, Some(30)), (4, Some(40))]);
    }

    #[test]
    fn what_the_fuzzer_says_last_counts() {
        let log =
            "#1\tINITED cov: 5 ft: 6 corp: 1/1b lim: 4\n#37\tNEW    cov: 7 ft: 8 corp: 2/3b L: 2/2\n==1==ERROR: x\n";
        let seen = Stats {
            cov: 7,
            ft: 8,
            corpus: 2,
            execs: 37,
        };
        assert_eq!(stats(log), seen);
        let more = format!("{log}stat::number_of_executed_units: 4096\n");
        assert_eq!(stats(&more), Stats { execs: 4096, ..seen });
        assert_eq!(stats(""), Stats::default());
    }

    #[test]
    fn a_seed_that_breaks_the_target_is_said_with_the_line_after_it() {
        let log = "loading\nthread panicked at x.rs:1:1:\nit broke\nSUMMARY: libFuzzer: deadly signal\n";
        assert_eq!(broken_seed(log).unwrap(), "thread panicked at x.rs:1:1: it broke");
        assert_eq!(
            broken_seed("==12==ERROR: AddressSanitizer: x").unwrap(),
            "==12==ERROR: AddressSanitizer: x"
        );
        assert_eq!(broken_seed("panicked at nothing\nDONE"), None);
    }
}
