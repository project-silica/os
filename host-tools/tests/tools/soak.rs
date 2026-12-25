use crate::bench::{Bench, Ran};
use std::fs;

const LIB: &str = r#"build_system_image() { echo "$* files=$SYSTEM_FILES" >"$FX/built"; cat "${SYSTEM_FILES#*=}" >"$FX/owners"; echo "$FX/disk.img"; }
host_tool() { echo "$FX/bin/$1"; }
host_ports() { echo 4000; }
"#;
const QEMU: &str = r#"echo "$*" >"$FX/argv"
echo $$ >"$FX/pid"
while [ $# -gt 0 ]; do [ "$1" != --serial ] || serial=$2; shift; done
echo "$serial" >"$FX/serial"
[ "${FAKE:-}" != dead ] || exit 1
printf "silica: started\r\nremote: listening on port 22 (all), this machine's key is %064d\r\n" 7 >>"$serial"
exec sleep 60
"#;
const CLI: &str = r#"shift 8
echo "$*" >>"$FX/asked"
serial=$(cat "$FX/serial")
rounds=$(grep -c '^status' "$FX/asked")
held=1000 free=9000000
case "${FAKE:-}:$1" in
  refused:net) echo "no such right" >&2; exit 3 ;;
  crash:restart) echo 'AUDIT: init crash service=httpd reason=x' >>"$serial" ;;
  panic:--limit) echo 'PANIC: x' >>"$serial" ;;
  *:start | *:restart) printf 'httpd: listening on port 80\r\n' >>"$serial" ;;
  leak:status) held=$((rounds * 700000)) ;;
  fat:status) held=300000000 ;;
  blind:status) echo '{"ok":true}'; exit 0 ;;
esac
[ "$1" != status ] || echo "{\"memory_held\":$held,\"memory_free\":$free}"
"#;

fn soak(name: &str, args: &[&str]) -> (Bench, Ran) {
    let mut b = Bench::new(&format!("soak-{name}"));
    b.build_lib(LIB);
    b.script("ws/os/tools/qemu.sh", QEMU);
    b.script("bin/silica-remote", "echo secret >\"$2\"\necho 'ed25519 owner'\n");
    b.script("bin/silica", CLI);
    b.script("bin/httpload", "echo \"$*\" >>\"$FX/load\"\nsleep 0.2\n");
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    for (key, value) in [
        ("PATH", path),
        ("FX", b.path("")),
        ("FAKE", name.into()),
        ("SILICA_CONTAINED", "1".into()),
    ] {
        b.env.push((key.into(), value));
    }
    let ran = b.run(&[&["soak"], args].concat());
    (b, ran)
}

fn read(b: &Bench, file: &str) -> String {
    fs::read_to_string(b.at(file)).unwrap_or_default()
}

fn alive(b: &Bench) -> bool {
    let pid = read(b, "pid");
    let state = fs::read_to_string(format!("/proc/{}/stat", pid.trim())).unwrap_or_default();
    !state.is_empty() && !state.contains(") Z ")
}

#[test]
fn a_server_that_keeps_its_memory_passes() {
    let (b, ran) = soak("sound", &["--seconds", "2"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    assert!(ran.out.starts_with("SOAK: PASS ("), "{}", ran.out);
    assert!(ran.out.ends_with("s, held=1000B, free=9000000B)\n"), "{}", ran.out);
    assert_eq!(
        read(&b, "owners"),
        "ed25519 owner soak-owner observe+control controls=* idle=120\n"
    );
    assert!(read(&b, "built").contains("checks= init files=remote.owners=/"));
    let argv = read(&b, "argv");
    assert!(argv.contains("--timeout 122 --net user:4000-22,4001-80"), "{argv}");
    let asked = read(&b, "asked");
    let first: Vec<&str> = asked.lines().take(6).collect();
    assert_eq!(
        first,
        [
            "start httpd",
            "status",
            "status",
            "net",
            "--limit 8 logs",
            "crash httpd"
        ]
    );
    assert!(asked.contains("\nrestart httpd\n"));
    assert!(read(&b, "load").starts_with("4001 16 4\n"));
    assert!(!alive(&b));
    let run = fs::read_dir(b.at("ws/target/runs")).unwrap().next().unwrap().unwrap();
    let left: Vec<String> = fs::read_dir(run.path())
        .unwrap()
        .map(|f| f.unwrap().file_name().into_string().unwrap())
        .collect();
    assert!(
        !left.iter().any(|f| f.starts_with("keys")),
        "the owner's key stays: {left:?}"
    );
}

#[test]
fn every_failure_is_told_and_its_logs_kept() {
    for (fake, why) in [
        (
            "dead",
            "the machine ended before its remote management started (iteration 0",
        ),
        ("refused", "remote net failed: no such right (iteration 1"),
        ("crash", "AUDIT: init crash service=httpd reason=x (iteration 3"),
        ("panic", "the kernel panicked (iteration 1"),
        ("leak", "memory_held grew from 700000 to 2100000 (iteration 2"),
        (
            "fat",
            "idle held memory 300000000 exceeds its budget of 201326592 (iteration 0",
        ),
        ("blind", "the machine's status has no memory counters: {\"ok\":true}"),
    ] {
        let (b, ran) = soak(fake, &["--seconds", "20"]);
        assert_eq!(ran.code, 1, "{fake}: {}", ran.out);
        assert!(
            ran.out.starts_with(&format!("ERROR: soak: {why}")),
            "{fake}: {}",
            ran.out
        );
        let logs = ran.out.trim_end().rsplit_once("logs: ").unwrap().1;
        let logs = logs.trim_end_matches(')');
        assert!(fs::exists(format!("{logs}/qemu.log")).unwrap(), "{logs}");
        assert!(!alive(&b), "{fake}");
    }
}

#[test]
fn mistakes_are_told_before_anything_is_built() {
    let wrong: [&[&str]; 5] = [
        &["--bogus"],
        &["--seconds"],
        &["--seconds", "x"],
        &["--hours", "0"],
        &["--hours", "18446744073709551615"],
    ];
    for args in wrong {
        let (b, ran) = soak("mistakes", args);
        assert_eq!(ran.code, 2, "{args:?}: {}", ran.out);
        assert!(!b.at("built").exists());
    }
    let (_b, ran) = soak("help", &["--help"]);
    assert!(ran.code == 0 && ran.out.starts_with("usage: "), "{}", ran.out);
}
