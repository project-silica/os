use crate::bench::{Bench, Ran};
use std::fs;

const TEST: &str = r#"echo "test.sh $* fuzz=${SILICA_FUZZ_TIME:-}" >>"$FX/calls"
sleep "${FAKE_SLEEP:-0}"
echo "os.tools: pass=3 fail=0 skipped=0"
case "${FAKE_TEST:-}" in
  fails) echo "ERROR: os.tools::tools/tests/x.sh: boom in test"; echo "RESULT: pass=3 fail=1 skipped=0 time=1"; exit 1 ;;
  dies) kill -9 $$ ;;
  noise) for i in $(seq 60); do echo "ERROR: noise $i" >&2; done; exit 3 ;;
esac
"#;
const DEPS: &str = r#"echo "check-deps.sh $*" >>"$FX/calls"
[ -z "${FAKE_DEPS:-}" ] || { echo "ERROR: check-deps: kernel/x depends on os/y"; exit 1; }
"#;

struct Shop {
    b: Bench,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        b.script("ws/os/tools/test.sh", TEST);
        b.script("ws/os/tools/check-deps.sh", DEPS);
        b.env.push(("FX".into(), b.path("")));
        Shop { b }
    }

    fn run(&self, args: &[&str]) -> Ran {
        self.b.write("calls", "");
        let mut ran = self.b.run(&[&["ci"], args].concat());
        for seconds in 0..100 {
            ran.out = ran.out.replace(&format!("({seconds}s"), "(Ns");
        }
        ran
    }

    fn with(&mut self, env: &[(&str, &str)], args: &[&str]) -> Ran {
        let before = self.b.env.len();
        self.b
            .env
            .extend(env.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        let ran = self.run(args);
        self.b.env.truncate(before);
        ran
    }

    fn calls(&self) -> String {
        fs::read_to_string(self.b.at("calls")).unwrap()
    }

    fn log(&self, name: &str) -> String {
        self.b.path(&format!("ws/target/logs/ci/{name}.log"))
    }
}

fn is(ran: &Ran, code: i32, out: &str) {
    assert_eq!((ran.code, ran.out.as_str()), (code, out));
}

#[test]
fn each_tier_runs_its_steps_and_keeps_what_they_say() {
    let mut shop = Shop::new("ci-green");
    let ran = shop.run(&["fast"]);
    is(
        &ran,
        0,
        "ci: fast: test: ok (Ns)\nci: fast: deps: ok (Ns)\nCI: fast OK (Ns)\n",
    );
    assert_eq!(shop.calls(), "test.sh --fast fuzz=\ncheck-deps.sh \n");
    let kept = fs::read_to_string(shop.log("fast.test")).unwrap();
    assert_eq!(kept, "os.tools: pass=3 fail=0 skipped=0\n");
    let ran = shop.with(&[("SILICA_FUZZ_TIME", "7")], &["nightly"]);
    is(&ran, 0, "ci: nightly: test: ok (Ns)\nCI: nightly OK (Ns)\n");
    assert_eq!(shop.calls(), "test.sh --deep fuzz=7\n");
}

#[test]
fn a_repository_is_passed_to_the_tests_alone() {
    let shop = Shop::new("ci-repo");
    for args in [["fast", "--repo", "kernel"], ["--repo", "kernel", "fast"]] {
        assert_eq!(shop.run(&args).code, 0);
        assert_eq!(shop.calls(), "test.sh --fast --repo kernel fuzz=\ncheck-deps.sh \n");
    }
    assert_eq!(shop.run(&["nightly", "--repo", "kernel"]).code, 0);
    assert_eq!(shop.calls(), "test.sh --deep --repo kernel fuzz=\n");
    assert_eq!(shop.run(&["nightly", "--repo", ""]).code, 0);
    assert_eq!(shop.calls(), "test.sh --deep fuzz=\n");
}

#[test]
fn a_step_that_fails_shows_its_errors_and_the_next_still_runs() {
    let mut shop = Shop::new("ci-red");
    let boom = "ERROR: os.tools::tools/tests/x.sh: boom in test";
    let deps = "ERROR: check-deps: kernel/x depends on os/y";
    let failed = |tier: &str, name: &str, status: i32, line: &str| {
        let log = shop.log(&format!("{tier}.{name}"));
        format!("ci: {tier}: {name}: FAILED status {status} (Ns, log: {log})\n{line}\n")
    };
    let test_failed = failed("fast", "test", 1, boom);
    let deps_failed = failed("fast", "deps", 1, deps);
    let night_failed = failed("nightly", "test", 1, boom);
    let dead = format!(
        "ERROR: ci: test failed with status 137 and no ERROR line (log: {})",
        shop.log("nightly.test")
    );
    let died = failed("nightly", "test", 137, &dead);
    let noise: Vec<String> = (1..=40).map(|i| format!("ERROR: noise {i}")).collect();
    let noisy = failed("nightly", "test", 3, &noise.join("\n"));
    let (test, deps) = (("FAKE_TEST", "fails"), ("FAKE_DEPS", "1"));
    let ran = shop.with(&[test], &["fast"]);
    is(
        &ran,
        1,
        &format!("{test_failed}ci: fast: deps: ok (Ns)\nCI: fast FAILED (Ns)\n"),
    );
    assert_eq!(shop.calls(), "test.sh --fast fuzz=\ncheck-deps.sh \n");
    let ran = shop.with(&[deps], &["fast"]);
    is(
        &ran,
        1,
        &format!("ci: fast: test: ok (Ns)\n{deps_failed}CI: fast FAILED (Ns)\n"),
    );
    let ran = shop.with(&[test, deps], &["fast"]);
    is(&ran, 1, &format!("{test_failed}{deps_failed}CI: fast FAILED (Ns)\n"));
    for (how, said) in [("fails", night_failed), ("dies", died), ("noise", noisy)] {
        let ran = shop.with(&[("FAKE_TEST", how)], &["nightly"]);
        is(&ran, 1, &format!("{said}CI: nightly FAILED (Ns)\n"));
    }
}

#[test]
fn a_step_that_is_missing_or_does_not_run_fails() {
    let shop = Shop::new("ci-missing");
    let deps = shop.b.at("ws/os/tools/check-deps.sh");
    let want = format!(
        "ci: fast: test: ok (Ns)\nERROR: ci: deps: {} is missing or not executable\nci: fast: deps: FAILED\nCI: fast FAILED (Ns)\n",
        deps.display()
    );
    fs::remove_file(&deps).unwrap();
    is(&shop.run(&["fast"]), 1, &want);
    shop.b.write("ws/os/tools/check-deps.sh", DEPS);
    is(&shop.run(&["fast"]), 1, &want);
    shop.b.script("ws/os/tools/check-deps.sh", DEPS);
    assert_eq!(shop.run(&["fast"]).code, 0);
}

#[test]
fn a_slow_fast_tier_is_a_warning() {
    let mut shop = Shop::new("ci-slow");
    let slow = [("FAKE_SLEEP", "2"), ("SILICA_CI_FAST_BUDGET", "1")];
    let ran = shop.with(&slow, &["fast"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    let warned = ran.out.lines().filter(|l| l.starts_with("WARNING")).collect::<Vec<_>>();
    let [warning] = warned[..] else { panic!("{}", ran.out) };
    assert!(warning.starts_with("WARNING: ci: the fast tier took "), "{warning}");
    assert!(warning.ends_with("s, over the 1s pre-merge budget"), "{warning}");
    assert!(!shop.with(&slow, &["nightly"]).out.contains("WARNING"));
    let ran = shop.with(&[("SILICA_CI_FAST_BUDGET", "soon")], &["fast"]);
    let want = "ERROR: ci: SILICA_CI_FAST_BUDGET is no number of seconds: soon\n";
    is(&ran, 2, want);
    assert_eq!(shop.calls(), "");
}

#[test]
fn it_takes_one_tier_and_one_repository() {
    let shop = Shop::new("ci-arguments");
    let usage = "usage: ci.sh fast|nightly [--repo <repo>]";
    for (args, says) in [
        (&[][..], usage),
        (&["weekly"], &format!("unknown argument weekly ({usage})")),
        (&["fast", "nightly"], "one tier only (fast and nightly)"),
        (&["fast", "--bogus"], &format!("unknown argument --bogus ({usage})")),
        (&["fast", "--repo"], "--repo needs a repository"),
        (&["--repo", "kernel"], usage),
    ] {
        is(&shop.run(args), 2, &format!("ERROR: ci: {says}\n"));
        assert_eq!(shop.calls(), "");
    }
}
