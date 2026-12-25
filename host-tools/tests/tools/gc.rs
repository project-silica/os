use crate::bench::Bench;
use std::fs;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, SystemTime};

fn age(path: &Path, minutes: u64) {
    let when = SystemTime::now() - Duration::from_secs(minutes * 60);
    fs::File::open(path).unwrap().set_modified(when).unwrap();
}

fn filled(name: &str) -> Bench {
    let b = Bench::new(name);
    for (dir, minutes) in [
        ("runs/old", 90),
        ("runs/new", 5),
        ("logs/old", 9 * 24 * 60),
        ("logs/new", 60),
        ("logs/bench", 90 * 24 * 60),
        ("cache/gone-0123456789abcdef", 1),
    ] {
        b.write(&format!("ws/target/{dir}/file"), &"x".repeat(100_000));
        age(&b.at(&format!("ws/target/{dir}")), minutes);
    }
    b.write("silica-patch.1.toml", "");
    b.write("silica-patch.2.toml", "");
    age(&b.at("silica-patch.1.toml"), 90);
    b
}

fn left(b: &Bench) -> Vec<String> {
    let mut left = Vec::new();
    for dir in ["ws/target/runs", "ws/target/logs", "ws/target/cache", "."] {
        for e in fs::read_dir(b.at(dir)).unwrap().flatten() {
            let name = e.file_name().into_string().unwrap();
            if name != "ws" {
                left.push(name);
            }
        }
    }
    left.sort();
    left
}

#[test]
fn old_runs_logs_and_patches_go_and_the_rest_stays() {
    let b = filled("gc-old");
    let everything = left(&b);
    let dry = b.run(&["gc", "--dry-run"]);
    assert_eq!(dry.code, 0, "{}", dry.out);
    assert!(
        dry.out.contains("would free") && dry.out.contains("across 3 entries"),
        "{}",
        dry.out
    );
    assert_eq!(left(&b), everything);
    let ran = b.run(&["gc", "--json"]);
    assert!(
        ran.out
            .starts_with("{\"ok\":true,\"dry_run\":false,\"removed\":3,\"freed_kb\":2"),
        "{}",
        ran.out
    );
    assert_eq!(
        left(&b),
        ["bench", "gone-0123456789abcdef", "new", "new", "silica-patch.2.toml"]
    );
}

#[test]
fn a_cache_goes_only_when_no_checkout_here_uses_it() {
    let b = filled("gc-caches");
    let sum = Command::new("sh")
        .args(["-c", "printf %s \"$0\" | sha256sum | cut -c1-16", &b.path("ws/kernel")])
        .output();
    let ours = format!("kernel-{}", String::from_utf8(sum.unwrap().stdout).unwrap().trim());
    b.write(&format!("ws/target/cache/{ours}/file"), "x");
    assert_eq!(b.run(&["gc", "--caches"]).code, 0);
    assert_eq!(left(&b), ["bench", ours.as_str(), "new", "new", "silica-patch.2.toml"]);
}

#[test]
fn all_takes_every_run_and_directories_nobody_may_write() {
    let b = filled("gc-all");
    let mut locked = fs::metadata(b.at("ws/target/runs/new")).unwrap().permissions();
    locked.set_readonly(true);
    fs::set_permissions(b.at("ws/target/runs/new"), locked).unwrap();
    let ran = b.run(&["gc", "--all"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    assert_eq!(left(&b), ["bench", "new", "silica-patch.2.toml"]);
}

#[test]
fn what_it_does_not_understand_it_refuses() {
    let b = filled("gc-refuses");
    let everything = left(&b);
    for args in [
        &["gc", "--runs-mins"][..],
        &["gc", "--logs-days", "x"],
        &["gc", "--bogus"],
    ] {
        let ran = b.run(args);
        assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (2, 1), "{}", ran.out);
    }
    assert_eq!(left(&b), everything);
}

#[test]
fn a_run_in_use_stays_however_old_it_is() {
    let mut b = filled("gc-in-use");
    b.build_lib("");
    b.env.push(("SILICA_CONTAINED".into(), "1".into()));
    let runs = b.at("ws/target/runs");
    b.write("ws/target/runs/busy/in-use", "");
    let held = fs::File::open(runs.join("busy/in-use")).unwrap();
    held.lock().unwrap();
    b.write("ws/target/runs/left/in-use", "");
    let old = |name: &str| age(&runs.join(name), 7 * 60);
    let has = |name: &str| runs.join(name).exists();
    ["busy", "left", "old"].iter().for_each(|name| old(name));
    let boot = b.run(&["boot", "--cmdline", "x"]);
    assert_eq!(boot.code, 2, "{}", boot.out);
    assert_eq!((has("busy"), has("left"), has("old")), (true, false, false));
    b.write("ws/target/runs/left/in-use", "");
    ["busy", "left"].iter().for_each(|name| old(name));
    let shell = Command::new("bash")
        .args(["-c", ". \"$0\"; new_run; sleep 0", &b.path("ws/os/tools/lib/common.sh")])
        .env("SILICA_WS", b.at("ws"))
        .env("SILICA_CONTAINED", "1")
        .env("TMPDIR", b.at(""))
        .status();
    assert!(shell.unwrap().success());
    assert_eq!((has("busy"), has("left")), (true, false));
    assert_eq!(b.run(&["gc", "--all"]).code, 0);
    assert!(has("busy") && !has("new"));
    drop(held);
    assert_eq!(b.run(&["gc", "--all"]).code, 0);
    assert!(!has("busy"));
}
