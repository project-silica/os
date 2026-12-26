use crate::workshop::Workshop;
use devtools::files::{Scratch, entries, name};
use devtools::{Done, Stop, stop};
use std::fs;
use std::io;
use std::os::unix::fs::symlink;
use std::path::Path;
use std::process::Command;

const RELEASES: &str = "https://github.com/project-silica/toolchain/releases/download";
const PARTS: [&str; 3] = [
    "llvm-silica",
    "sysroot-amd64-projectsilica-silica",
    "sysroot-aarch64-projectsilica-silica",
];
const COMPILERS: [&str; 2] = ["native-rust/current/bin/rustc", "llvm-silica/bin/clang"];
const RUST: &str = "sdk/native-rust/current";
const STAGE: &str = ".new";

pub fn run(args: &[String]) -> Done {
    match install(args) {
        Err(Stop::Because(why)) => {
            println!("ERROR: toolchain: {why}");
            Err(Stop::Told(2))
        }
        done => done,
    }
}

fn install(args: &[String]) -> Done {
    if !args.is_empty() {
        return stop("--prebuilt takes nothing else");
    }
    let workshop = Workshop::find()?;
    let (release, sum) = (workshop.setting("toolchain"), workshop.setting("toolchain_sha256"));
    let named = |b: u8| b.is_ascii_alphanumeric() || b == b'.' || b == b'-';
    let hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    if release.is_empty() || !release.bytes().all(named) || sum.len() != 64 || !sum.bytes().all(hex) {
        return stop("workspace.toml names no published toolchain");
    }
    let target = workshop.root.join("target");
    let all = target.join("toolchains");
    fs::create_dir_all(&all).map_err(|e| format!("cannot create {}: {e}", all.display()))?;
    let lock = target.join("toolchain.lock");
    let held = fs::File::options().create(true).append(true).open(&lock);
    let held = held.and_then(|f| f.lock().map(|()| f));
    let _held = held.map_err(|e| format!("cannot lock {}: {e}", lock.display()))?;
    for part in PARTS {
        let at = target.join(part);
        if at.exists() && !at.is_symlink() {
            return stop(format!(
                "target/{part} was built here: remove it to use the published one"
            ));
        }
    }
    for left in entries(&all).iter().filter(|d| name(d).starts_with(STAGE)) {
        fs::remove_dir_all(left).map_err(|e| format!("cannot remove {}: {e}", left.display()))?;
    }
    let installed = all.join(sum);
    if !installed.is_dir() {
        fetch(&all, release, sum, &installed)?;
    }
    for part in PARTS {
        let to = format!("toolchains/{sum}/sdk/{part}");
        link(&target, part, &to).map_err(|e| format!("cannot put target/{part} in place: {e}"))?;
    }
    let mut rustup = Command::new("rustup");
    rustup
        .args(["toolchain", "link", "silica-native"])
        .arg(installed.join(RUST));
    if !succeeds(&mut rustup) {
        return stop("rustup cannot link silica-native");
    }
    println!("[toolchain] installed {release}");
    Ok(())
}

fn fetch(all: &Path, release: &str, sum: &str, installed: &Path) -> Result<(), String> {
    let stage = Scratch::new(all, STAGE)?;
    let (archive, image) = (stage.0.join("archive"), stage.0.join("image"));
    let mut curl = Command::new("curl");
    curl.args(["-fsSL", "--retry", "3", "-o"]).arg(&archive);
    curl.arg(format!("{RELEASES}/{release}/silica-bootstrap.tar.zst"));
    if !succeeds(&mut curl) {
        return Err(format!("cannot download {release}"));
    }
    let read = Command::new("sha256sum").arg("--").arg(&archive).output();
    let read = read.map_err(|e| format!("cannot run sha256sum: {e}"))?;
    if !read.status.success() || !read.stdout.starts_with(sum.as_bytes()) {
        return Err(format!("{release} is not what workspace.toml names"));
    }
    fs::create_dir(&image).map_err(|e| format!("cannot create {}: {e}", image.display()))?;
    let mut tar = Command::new("tar");
    tar.args(["--zstd", "--no-same-owner", "--same-permissions", "-C"]);
    if !succeeds(tar.arg(&image).arg("-xf").arg(&archive)) {
        return Err(format!("cannot unpack {release}"));
    }
    for compiler in COMPILERS {
        let ran = Command::new(image.join("sdk").join(compiler)).arg("--version").output();
        let said = match ran {
            Ok(ran) if ran.status.success() => continue,
            Ok(ran) => String::from_utf8_lossy(&[ran.stdout, ran.stderr].concat())
                .trim_end()
                .to_string(),
            Err(e) => format!("{compiler}: {e}"),
        };
        let said = if said.is_empty() {
            format!("{compiler} failed")
        } else {
            said
        };
        return Err(format!("{release} does not run on this machine: {said}"));
    }
    fs::rename(&image, installed).map_err(|e| format!("cannot put {release} in place: {e}"))
}

fn succeeds(command: &mut Command) -> bool {
    command.status().is_ok_and(|s| s.success())
}

fn link(target: &Path, part: &str, to: &str) -> io::Result<()> {
    let stage = target.join(format!(".{part}.{}", std::process::id()));
    let _ = fs::remove_file(&stage);
    symlink(to, &stage)?;
    fs::rename(&stage, target.join(part))
}
