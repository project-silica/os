use crate::bench::{Bench, Ran};
use std::fs;

const CARGO: &str = r#"echo "cargo $PWD $CARGO_TARGET_DIR $*" >>"$FX/calls"
[ -z "${FAKE_BROKEN:-}" ] || { echo "error: broken" >&2; exit 101; }
mkdir -p "$CARGO_TARGET_DIR/debug"
cp "$FX/sdk" "$CARGO_TARGET_DIR/debug/silica-sdk"
"#;
const SDK: &str = r#"echo "sdk $PWD root=$SILICA_ROOT $*"
exit 7
"#;
const COMPILE: &str = r#"for arg; do echo "[$arg]"; done
echo "$PWD ws=$SILICA_WS root=$SILICA_ROOT target=$CARGO_TARGET_DIR"
exit 5
"#;

fn shop(name: &str) -> Bench {
    let mut b = Bench::new(name);
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    b.env = vec![("PATH".into(), path), ("FX".into(), b.path(""))];
    b.script("bin/cargo", CARGO);
    b.script("sdk", SDK);
    b.script("ws/os/tools/silica-cargo.sh", COMPILE);
    fs::create_dir_all(b.at("ws/os/host-tools")).unwrap();
    b
}

fn is(ran: &Ran, code: i32, out: &str) {
    assert_eq!((ran.code, ran.out.as_str()), (code, out));
}

fn compiled(b: &Bench, app: &str, target: &str, asked: &[&str], rest: &[&str]) -> String {
    let vendored = b.path("ws/system/vendor");
    let mut out = String::new();
    for arg in [
        "--freestanding",
        "build",
        "--manifest-path",
        &format!("{app}/Cargo.toml"),
    ]
    .iter()
    .chain(asked)
    .chain(&[
        "--config",
        "source.crates-io.replace-with=\"vendored-sources\"",
        "--config",
        &format!("source.vendored-sources.directory=\"{vendored}\""),
    ])
    .chain(rest)
    {
        out.push_str(&format!("[{arg}]\n"));
    }
    let (here, ws) = (b.dir.display(), b.path("ws"));
    out + &format!("{here} ws={ws} root={ws} target={target}\n")
}

#[test]
fn an_app_is_built_for_the_system_from_the_vendored_sources() {
    let mut b = shop("sdk-build");
    let amd64 = ["--offline", "--release", "--target", "amd64-projectsilica-silica"];
    let arm = ["--offline", "--release", "--target", "aarch64-projectsilica-silica"];
    let debug = ["--offline", "--target", "aarch64-projectsilica-silica"];
    for (args, asked, rest) in [
        (&["my app"][..], &amd64[..], &[][..]),
        (&["my app", "--arch", "aarch64"], &arm, &[]),
        (&["my app", "--debug", "--arch", "aarch64"], &debug, &[]),
        (
            &["my app", "--arch", "amd64", "--features", "a b", "--debug"],
            &amd64,
            &["--features", "a b", "--debug"],
        ),
    ] {
        let ran = b.run(&[&["sdk", "build"], args].concat());
        is(&ran, 5, &compiled(&b, "my app", "my app/target", asked, rest));
    }
    b.env.push(("CARGO_TARGET_DIR".into(), "elsewhere".into()));
    let ran = b.run(&["sdk", "build", "app"]);
    is(&ran, 5, &compiled(&b, "app", "elsewhere", &amd64, &[]));
}

#[test]
fn a_build_of_nothing_or_for_another_machine_is_refused() {
    let b = shop("sdk-refuse");
    let usage = "usage: sdk.sh build <app-dir> [--arch amd64|aarch64] [--debug]\n";
    is(&b.run(&["sdk", "build"]), 2, usage);
    for args in [&["--arch"][..], &["--arch", "riscv64"], &["--debug", "--arch", ""]] {
        let ran = b.run(&[&["sdk", "build", "app"], args].concat());
        is(&ran, 2, "error: expected --arch amd64 or aarch64\n");
    }
}

#[test]
fn every_other_word_is_for_the_program_built_from_its_present_source() {
    let mut b = shop("sdk-program");
    let (here, ws) = (b.path(""), b.path("ws"));
    let here = here.trim_end_matches('/').to_string();
    for args in [&["new", "a b", "to"][..], &[], &["pack", "x"]] {
        let ran = b.run(&[&["sdk"], args].concat());
        is(&ran, 7, &format!("sdk {here} root={ws} {}\n", args.join(" ")));
    }
    let made = |target: &str| format!("cargo {ws}/os/host-tools {target} build --bin silica-sdk --offline --quiet\n");
    let calls = || fs::read_to_string(b.at("calls")).unwrap();
    assert_eq!(calls(), made(&format!("{ws}/target/host-tools")).repeat(3));
    b.script("sdk", "echo changed\n");
    is(&b.run(&["sdk", "new"]), 0, "changed\n");
    fs::remove_file(b.at("calls")).unwrap();
    b.env.push(("CARGO_TARGET_DIR".into(), "elsewhere".into()));
    is(&b.run(&["sdk", "new"]), 0, "changed\n");
    let calls = fs::read_to_string(b.at("calls")).unwrap();
    assert_eq!(calls, made(&format!("{here}/elsewhere")));
    b.env.push(("FAKE_BROKEN".into(), "1".into()));
    is(&b.run(&["sdk", "new"]), 101, "error: broken\n");
}
