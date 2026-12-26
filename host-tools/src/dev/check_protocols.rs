use crate::workshop::Workshop;
use devtools::files::{Scratch, walk};
use devtools::git::{git, quiet};
use devtools::workspace::{FILE, Manifest, Out};
use devtools::{Done, Stop, stop};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const PROTOCOLS: &str = "protocols/silica";
const FROZEN_FROM: u32 = 9;

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        return stop(format!("unknown argument: {arg}"));
    }
    let workshop = Workshop::find()?;
    let out = workshop.out()?;
    let idl = workshop.root.join("idl");
    let pins = pins(&workshop)?;
    let retire = milestone(&workshop.root)? < FROZEN_FROM;
    let scratch = Scratch::new(&out.dir.join("runs"), "idl-compat")?;
    let compiler = compiler(&workshop, &out, &idl)?;
    let mut current = Vec::new();
    walk(&idl.join(PROTOCOLS), &|_| true, &mut |f| {
        if f.extension().is_some_and(|e| e == "idl") {
            current.push(f.to_path_buf());
        }
    });
    if current.is_empty() {
        return stop(format!("no current protocols under {}", idl.join(PROTOCOLS).display()));
    }
    succeeds(Command::new(&compiler).arg("check").args(&current))?;
    for pin in pins {
        let Some(published) = git(&idl, &["ls-tree", "-rz", "--name-only", &pin, "--", PROTOCOLS]) else {
            return stop(format!("cannot list the protocols published at {pin}"));
        };
        let mut count = 0;
        for path in published.split('\0').filter(|p| p.ends_with(".idl")) {
            if !idl.join(path).exists() {
                let how = "retire a protocol by keeping its file with every method reserved at its ordinal";
                return stop(format!("{path}, published at {pin}, is gone: {how}"));
            }
            let old = scratch.0.join("old.idl");
            let Some(text) = git(&idl, &["show", &format!("{pin}:{path}")]) else {
                return stop(format!("cannot read {path} at {pin}"));
            };
            fs::write(&old, text).map_err(|e| format!("cannot write {}: {e}", old.display()))?;
            let mut check = Command::new(&compiler);
            check.arg("check-compat").args(retire.then_some("--retire"));
            succeeds(check.arg(&old).arg(idl.join(path)).stdout(Stdio::null()))?;
            count += 1;
        }
        if count == 0 {
            return stop(format!("no published protocols at {pin}"));
        }
        let allowed = if retire { " (retirements allowed until M9)" } else { "" };
        println!("protocols: {count} compatible with {pin}{allowed}");
    }
    Ok(())
}

fn pins(workshop: &Workshop) -> Result<Vec<String>, String> {
    let published = quiet(&workshop.root, &["show", &format!("refs/remotes/origin/main:{FILE}")]);
    let published = published.map(|text| Manifest::parse(&text)).transpose()?;
    let manifests = published.iter().chain([&workshop.manifest]);
    let mut pins: Vec<String> = manifests.filter_map(|m| Some(m.repo("idl")?.commit.clone())).collect();
    pins.dedup();
    if pins.is_empty() {
        return Err(format!("{FILE} lists no idl"));
    }
    Ok(pins)
}

fn read(file: &Path) -> Result<String, String> {
    fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))
}

fn milestone(root: &Path) -> Result<u32, String> {
    let file = root.join("MILESTONE");
    let digits: String = read(&file)?.chars().filter(char::is_ascii_digit).collect();
    digits
        .parse()
        .map_err(|_| format!("no milestone in {}", file.display()))
}

fn succeeds(command: &mut Command) -> Done {
    match command.status() {
        Ok(status) if status.success() => Ok(()),
        Ok(_) => Err(Stop::Failed),
        Err(e) => stop(format!("cannot run {}: {e}", command.get_program().display())),
    }
}

fn compiler(workshop: &Workshop, out: &Out, idl: &Path) -> Result<PathBuf, Stop> {
    let target = workshop.cache(out, "idl").join("target");
    let build = Command::new("cargo")
        .args(["build", "-p", "silica-idlc", "--bin", "silica-idlc"])
        .current_dir(idl)
        .env("CARGO_TARGET_DIR", &target)
        .env("CARGO_TERM_COLOR", "never")
        .env("CARGO_NET_OFFLINE", "true")
        .env("RUSTC_WRAPPER", "")
        .env("TMPDIR", &out.scratch)
        .output()
        .map_err(|e| format!("cannot run cargo: {e}"))?;
    if !build.status.success() {
        print!("{}", String::from_utf8_lossy(&build.stderr));
        return Err(Stop::Failed);
    }
    Ok(target.join("debug/silica-idlc"))
}
