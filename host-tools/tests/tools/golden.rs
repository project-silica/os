use crate::bench::{Bench, Ran, git};
use std::fs;
use std::os::unix::fs::symlink;

const CARGO: &str = r#"[ "$1" != metadata ] || { echo '{"packages":[]}'; exit; }
while [ "$1" != test ]; do shift; done
echo "cargo $(basename "$PWD") $* out=$SILICA_GOLDEN_OUT update=${SILICA_GOLDEN_UPDATE-unset}" >>"$FX/calls"
cat "$FX/host.says"
[ ! -s "$FX/host.says" ]
"#;
const TEST: &str = r#"echo "test.sh $* update=${SILICA_GOLDEN_UPDATE-unset}" >>"$FX/calls"
[ -z "${SILICA_GOLDEN_UPDATE:-}" ] || echo new >"$SILICA_WS/system/checks/desktopcheck/goldens/a.png"
cat "$FX/guest.says" >&2
[ ! -s "$FX/guest.says" ]
"#;

struct Shop {
    b: Bench,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
        for (key, value) in [("PATH", path), ("FX", b.path("")), ("SILICA_CONTAINED", "1".into())] {
            b.env.push((key.into(), value));
        }
        b.build_lib("");
        b.script("bin/cargo", CARGO);
        b.script("ws/os/tools/test.sh", TEST);
        for (dir, name) in [
            ("desktop/ui", "silica-ui"),
            ("desktop/shell", "shelld"),
            ("checks/desktopcheck", "desktopcheck"),
            ("target/x", "built"),
        ] {
            let manifest = format!("[package]\nname = \"{name}\"\n\n[[bin]]\nname = \"other\"\n");
            b.write(&format!("ws/system/{dir}/Cargo.toml"), &manifest);
            b.write(&format!("ws/system/{dir}/goldens/a.png"), "old\n");
        }
        b.write("ws/system/.gitignore", "target\n");
        let system = b.at("ws/system");
        git(&system, &["init", "-q"]);
        git(&system, &["add", "-A"]);
        git(&system, &["commit", "-qm", "fake"]);
        let shop = Shop { b };
        shop.says("host", "");
        shop.says("guest", "");
        shop
    }

    fn says(&self, which: &str, text: &str) {
        self.b.write(&format!("{which}.says"), text);
    }

    fn run(&self, args: &[&str]) -> Ran {
        self.b.write("calls", "");
        self.b.run(&[&["golden"], args].concat())
    }

    fn calls(&self) -> String {
        fs::read_to_string(self.b.at("calls")).unwrap()
    }

    fn log(&self, which: &str) -> String {
        self.b.path(&format!("ws/target/golden/{which}.log"))
    }

    fn host(&self, update: &str) -> String {
        let out = self.b.path("ws/target/golden");
        format!("cargo system test -q -p shelld -p silica-ui out={out} update={update}\n")
    }
}

fn is(ran: &Ran, code: i32, out: &str) {
    assert_eq!((ran.code, ran.out.as_str()), (code, out));
}

const HOST: &str = "golden: host: ok (shelld silica-ui)";
const GUEST: &str = "golden: guest: desktop ok";

#[test]
fn both_sides_are_compared_unless_one_is_asked_for() {
    let mut shop = Shop::new("golden-both");
    fs::rename(shop.b.at("ws/system"), shop.b.at("system")).unwrap();
    symlink("../system", shop.b.at("ws/system")).unwrap();
    let guest = "test.sh --guest desktop update=\n";
    is(&shop.run(&[]), 0, &format!("{HOST}\n{GUEST}\nRESULT: pass=2 fail=0\n"));
    assert_eq!(shop.calls(), shop.host("unset") + guest);
    is(&shop.run(&["--host"]), 0, &format!("{HOST}\nRESULT: pass=1 fail=0\n"));
    assert_eq!(shop.calls(), shop.host("unset"));
    is(&shop.run(&["--guest"]), 0, &format!("{GUEST}\nRESULT: pass=1 fail=0\n"));
    assert_eq!(shop.calls(), guest);
    shop.b.env.push(("SILICA_GOLDEN_UPDATE".into(), "1".into()));
    assert_eq!(shop.run(&[]).code, 0);
    assert_eq!(
        shop.calls(),
        shop.host("unset") + guest,
        "goldens change only with --update"
    );
}

#[test]
fn an_update_says_how_many_goldens_changed() {
    let shop = Shop::new("golden-update");
    let rewritten = "rewritten where changed";
    let changed = |n| format!("golden: {n} golden files changed in system (git -C system status -- '*goldens/*')");
    let want = format!(
        "{HOST}, {rewritten}\n{GUEST} ({rewritten})\n{}\nRESULT: pass=2 fail=0\n",
        changed(1)
    );
    shop.b.write("ws/system/desktop/ui/Cargo.lock", "");
    is(&shop.run(&["--update"]), 0, &want);
    assert_eq!(
        shop.calls(),
        shop.host("1") + "test.sh --guest desktop --fresh update=1\n"
    );
    shop.b.write("ws/system/desktop/ui/goldens/b.png", "new\n");
    let want = format!("{HOST}, {rewritten}\n{}\nRESULT: pass=1 fail=0\n", changed(2));
    is(&shop.run(&["--host", "--update"]), 0, &want);
}

#[test]
fn a_side_that_fails_says_why_and_the_other_still_runs() {
    let shop = Shop::new("golden-fails");
    let host = |why: &str| {
        shop.says("host", why);
        let ran = shop.run(&[]);
        assert_eq!(shop.calls().lines().count(), 2);
        ran
    };
    let long = "x".repeat(400);
    for (said, why) in [
        (
            "running 1 test\nthread 'a' panicked at src/lib.rs:1:2:\ngolden dock: 3 pixels differ\n",
            "golden dock: 3 pixels differ",
        ),
        (
            "warning: w\nerror: could not compile `shelld`\nerror: more\n",
            "error: could not compile `shelld`",
        ),
        (&format!("golden y: {long}\n"), &format!("golden y: {long}")[..300]),
    ] {
        let want = format!(
            "ERROR: golden: host: {why} (log: {})\n{GUEST}\nRESULT: pass=1 fail=1\n",
            shop.log("host")
        );
        is(&host(said), 1, &want);
    }
    shop.says("host", "");
    for (said, why) in [
        (
            "test: x\nERROR: system.amd64::desktop.golden: dock differs\nERROR: b\n",
            "ERROR: system.amd64::desktop.golden: dock differs",
        ),
        ("killed\n", "killed"),
    ] {
        shop.says("guest", said);
        let want = format!(
            "{HOST}\nERROR: golden: guest: {why} (log: {})\nRESULT: pass=1 fail=1\n",
            shop.log("guest")
        );
        is(&shop.run(&[]), 1, &want);
    }
}

#[test]
fn goldens_no_crate_would_compare_are_an_error() {
    let shop = Shop::new("golden-lost");
    shop.b.write("ws/system/desktop/lost/goldens/a.png", "");
    let want = format!(
        "ERROR: golden: host: {} belongs to no crate\nRESULT: pass=0 fail=1\n",
        shop.b.path("ws/system/desktop/lost/goldens")
    );
    is(&shop.run(&["--host"]), 1, &want);
    fs::remove_dir_all(shop.b.at("ws/system/desktop")).unwrap();
    let want = "golden: host: no crate keeps goldens\nRESULT: pass=0 fail=0\n";
    is(&shop.run(&["--host"]), 0, want);
    assert_eq!(shop.calls(), "");
}

#[test]
fn arguments_that_would_check_nothing_are_refused() {
    let shop = Shop::new("golden-arguments");
    let usage = "usage: golden.sh [--update] [--host | --guest]\nERROR: golden: unknown argument: --bogus\n";
    is(&shop.run(&["--host", "--bogus"]), 2, usage);
    let both = "ERROR: golden: --host and --guest leave nothing to check: give one, or neither for both\n";
    is(&shop.run(&["--host", "--guest"]), 2, both);
    assert_eq!(shop.calls(), "");
}
