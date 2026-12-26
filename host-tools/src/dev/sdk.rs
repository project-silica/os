use crate::workshop::Workshop;
use devtools::{Done, Stop, stop};
use std::env;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

const USAGE: &str = "usage: sdk.sh build <app-dir> [--arch amd64|aarch64] [--debug]";

fn refuse(why: &str) -> Done {
    eprintln!("{why}");
    Err(Stop::Told(2))
}

fn target_dir() -> Option<PathBuf> {
    env::var_os("CARGO_TARGET_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

fn become_program(program: &mut Command) -> Done {
    let failed = program.exec();
    stop(format!("cannot run {}: {failed}", program.get_program().display()))
}

fn build(workshop: &Workshop, args: &[String]) -> Done {
    let [app, args @ ..] = args else {
        return refuse(USAGE);
    };
    let (mut arch, mut release) = ("amd64", true);
    let mut args = args.iter().map(String::as_str);
    let mut rest = args.clone();
    while let Some(arg) = args.next() {
        match arg {
            "--debug" => release = false,
            "--arch" => match args.next() {
                Some(named @ ("amd64" | "aarch64")) => arch = named,
                _ => return refuse("error: expected --arch amd64 or aarch64"),
            },
            _ => break,
        }
        rest = args.clone();
    }
    let vendored = workshop.root.join("system/vendor");
    let mut cargo = Command::new(workshop.os.join("tools/silica-cargo.sh"));
    cargo
        .args(["--freestanding", "build", "--manifest-path"])
        .arg(Path::new(app).join("Cargo.toml"))
        .arg("--offline")
        .args(release.then_some("--release"))
        .args(["--target", &format!("{arch}-projectsilica-silica")])
        .args(["--config", "source.crates-io.replace-with=\"vendored-sources\""])
        .arg("--config")
        .arg(format!("source.vendored-sources.directory=\"{}\"", vendored.display()))
        .args(rest)
        .env("SILICA_WS", &workshop.root)
        .env("SILICA_ROOT", &workshop.root)
        .env(
            "CARGO_TARGET_DIR",
            target_dir().unwrap_or(Path::new(app).join("target")),
        );
    become_program(&mut cargo)
}

pub fn run(args: &[String]) -> Done {
    let workshop = Workshop::find()?;
    if let Some(("build", args)) = args.split_first().map(|(first, rest)| (first.as_str(), rest)) {
        return build(&workshop, args);
    }
    let target = target_dir().unwrap_or(workshop.root.join("target/host-tools"));
    let target = std::path::absolute(&target).map_err(|e| format!("{}: {e}", target.display()))?;
    let made = Command::new("cargo")
        .args(["build", "--bin", "silica-sdk", "--offline", "--quiet"])
        .current_dir(workshop.os.join("host-tools"))
        .env("CARGO_TARGET_DIR", &target)
        .status()
        .map_err(|e| format!("cannot run cargo: {e}"))?;
    if !made.success() {
        return Err(Stop::Told(made.code().map_or(1, |c| c as u8)));
    }
    let mut sdk = Command::new(target.join("debug/silica-sdk"));
    become_program(sdk.args(args).env("SILICA_ROOT", &workshop.root))
}
