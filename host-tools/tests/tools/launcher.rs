use crate::bench::Bench;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::process::{Command, Stdio};

const COMPILER: &str = r#"#!/bin/sh
while [ $# -gt 1 ]; do [ "$1" = -o ] && out=$2; shift; done
part=$(dirname "$out")/part.o
[ ! -e "$part" ] || { echo "two compilers share $part"; exit 1; }
: >"$part"
sleep 0.3
rm "$part"
printf '#!/bin/sh\necho "ran $*"\n' >"$out"
chmod 700 "$out"
"#;

fn launcher(name: &str) -> Bench {
    let b = Bench::new(name);
    b.write("ws/os/host-tools/src/dev/main.rs", "fn main() {}");
    b.write("bin/rustc", COMPILER);
    let launcher = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/dev");
    fs::copy(launcher, b.at("ws/os/tools/dev")).unwrap();
    for f in ["bin/rustc", "ws/os/tools/dev"] {
        fs::set_permissions(b.at(f), fs::Permissions::from_mode(0o700)).unwrap();
    }
    symlink("dev", b.at("ws/os/tools/gc.sh")).unwrap();
    b
}

#[test]
fn tools_started_together_each_compile_apart() {
    let b = launcher("launcher");
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    let start = || {
        let mut tool = Command::new(b.at("ws/os/tools/gc.sh"));
        tool.arg("now")
            .env("PATH", &path)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        tool.spawn().unwrap()
    };
    let started: Vec<_> = (0..16).map(|_| start()).collect();
    for tool in started {
        let ran = tool.wait_with_output().unwrap();
        assert_eq!(
            String::from_utf8_lossy(&ran.stdout),
            "ran gc now\n",
            "{}",
            String::from_utf8_lossy(&ran.stderr)
        );
    }
    let left = fs::read_dir(b.at("ws/os/target/dev")).unwrap().count();
    assert_eq!(left, 1, "only the finished program stays");
}

#[test]
fn a_machine_without_a_compiler_is_told_to_get_one() {
    let b = launcher("launcher-bare");
    for tool in ["sh", "basename", "cat", "cut", "dirname", "readlink", "sha256sum"] {
        let found = std::env::split_paths(&std::env::var_os("PATH").unwrap())
            .map(|dir| dir.join(tool))
            .find(|f| f.is_file());
        fs::create_dir_all(b.at("bare")).unwrap();
        symlink(found.unwrap(), b.at("bare").join(tool)).unwrap();
    }
    let ran = Command::new(b.at("ws/os/tools/gc.sh"))
        .env("PATH", b.at("bare"))
        .output()
        .unwrap();
    let said = String::from_utf8(ran.stdout).unwrap();
    let want = "ERROR: gc: rustc is not installed (fix: install rustup)\n";
    assert_eq!((ran.status.code(), said.as_str()), (Some(2), want));
}

#[test]
fn what_an_app_developer_makes_keeps_their_own_permissions() {
    let b = launcher("launcher-umask");
    b.write("bin/rustc", &COMPILER.replace("echo \"ran $*\"", "umask"));
    symlink("dev", b.at("ws/os/tools/sdk.sh")).unwrap();
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    for (tool, want) in [("gc", "0077\n"), ("sdk", "0022\n")] {
        let tool = b.path(&format!("ws/os/tools/{tool}.sh"));
        let ran = Command::new("sh")
            .args(["-c", "umask 022; exec \"$0\"", &tool])
            .env("PATH", &path)
            .output()
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&ran.stdout), want);
    }
}
