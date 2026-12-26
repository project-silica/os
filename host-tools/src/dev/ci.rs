use crate::workshop::Workshop;
use devtools::{Done, Stop};
use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::Command;
use std::time::Instant;

const USAGE: &str = "usage: ci.sh fast|nightly [--repo <repo>]";
const ERRORS_SHOWN: usize = 40;

struct Ci {
    workshop: Workshop,
    logs: PathBuf,
    tier: String,
    good: bool,
}

impl Ci {
    fn step(&mut self, name: &str, tool: &str, args: &[&str]) -> Result<(), String> {
        let start = Instant::now();
        let tool = self.workshop.os.join("tools").join(tool);
        let line = format!("ci: {}: {name}", self.tier);
        if !fs::metadata(&tool).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0) {
            println!("ERROR: ci: {name}: {} is missing or not executable", tool.display());
            println!("{line}: FAILED");
            self.good = false;
            return Ok(());
        }
        let log = self.logs.join(format!("{}.{name}.log", self.tier));
        let cannot = |e| format!("cannot run {} into {}: {e}", tool.display(), log.display());
        let out = fs::File::create(&log).map_err(cannot)?;
        let also = out.try_clone().map_err(cannot)?;
        let mut run = Command::new(&tool);
        run.args(args).env("SILICA_WS", &self.workshop.root);
        let status = run.stdout(out).stderr(also).status().map_err(cannot)?;
        let took = start.elapsed().as_secs();
        if status.success() {
            println!("{line}: ok ({took}s)");
            return Ok(());
        }
        self.good = false;
        let code = status.code().unwrap_or(128 + status.signal().unwrap_or(0));
        println!("{line}: FAILED status {code} ({took}s, log: {})", log.display());
        let said = fs::read(&log).map_err(|e| format!("cannot read {}: {e}", log.display()))?;
        let said = String::from_utf8_lossy(&said);
        let errors: Vec<&str> = said.lines().filter(|l| l.starts_with("ERROR:")).collect();
        errors.iter().take(ERRORS_SHOWN).for_each(|e| println!("{e}"));
        if errors.is_empty() {
            let log = log.display();
            println!("ERROR: ci: {name} failed with status {code} and no ERROR line (log: {log})");
        }
        Ok(())
    }
}

fn asked(args: &[String]) -> Result<(String, Option<&str>), String> {
    let (mut tier, mut repo) = (None, None);
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match (arg.as_str(), &tier) {
            ("fast" | "nightly", None) => tier = Some(arg.clone()),
            ("fast" | "nightly", Some(first)) => return Err(format!("one tier only ({first} and {arg})")),
            ("--repo", _) => repo = Some(args.next().ok_or("--repo needs a repository")?.as_str()),
            _ => return Err(format!("unknown argument {arg} ({USAGE})")),
        }
    }
    Ok((tier.ok_or(USAGE)?, repo.filter(|r| !r.is_empty())))
}

fn budget() -> Result<u64, String> {
    match env::var("SILICA_CI_FAST_BUDGET").ok().filter(|v| !v.is_empty()) {
        None => Ok(300),
        Some(text) => text
            .parse()
            .map_err(|_| format!("SILICA_CI_FAST_BUDGET is no number of seconds: {text}")),
    }
}

pub fn run(args: &[String]) -> Done {
    let (tier, repo) = asked(args)?;
    let budget = budget()?;
    let workshop = Workshop::find()?;
    let logs = workshop.out()?.dir.join("logs/ci");
    fs::create_dir_all(&logs).map_err(|e| format!("cannot create {}: {e}", logs.display()))?;
    let start = Instant::now();
    let fast = tier == "fast";
    let mut test = vec![if fast { "--fast" } else { "--deep" }];
    test.extend(repo.iter().flat_map(|r| ["--repo", r]));
    let mut ci = Ci {
        workshop,
        logs,
        tier,
        good: true,
    };
    ci.step("test", "test.sh", &test)?;
    if fast {
        ci.step("deps", "check-deps.sh", &[])?;
    }
    let took = start.elapsed().as_secs();
    if fast && took > budget {
        println!("WARNING: ci: the fast tier took {took}s, over the {budget}s pre-merge budget");
    }
    let how = if ci.good { "OK" } else { "FAILED" };
    println!("CI: {} {how} ({took}s)", ci.tier);
    if ci.good { Ok(()) } else { Err(Stop::Failed) }
}
