use crate::bench::{Bench, Ran};
use std::fs;
use std::time::Instant;

const RUSTC: &str = r#"case "$*" in
  *-vV*) printf 'rustc 1.0.0\nhost: aarch64-unknown-linux-gnu\n'; echo "rustc $RUSTUP_TOOLCHAIN" >>"$FX/toolchains" ;;
  *"--print sysroot"*) echo "$FX/sysroot" ;;
esac
"#;
const CARGO: &str = r#"printf '%s\n' "$*" >>"$FX/cargo.argv"
"#;
const CARGO_FUZZ: &str = r#"[ "$1" = build ] || { echo "error: the fake cargo-fuzz only builds"; exit 2; }
shift
while [ $# -gt 0 ]; do
  case "$1" in
    --target-dir) tdir=$2; shift 2 ;;
    --target) triple=$2; shift 2 ;;
    --fuzz-dir | -s) shift 2 ;;
    *) name=$1; shift ;;
  esac
done
echo "cargo-fuzz $RUSTUP_TOOLCHAIN" >>"$FX/toolchains"
echo "CARGO=$CARGO target-dir=$tdir target=$triple name=$name" >>"$FX/builds"
case "$name" in
  buildfail_*) echo "error: could not compile \`fake\` due to 1 previous error" >&2; exit 101 ;;
  nothing_*) exit 0 ;;
esac
mkdir -p "$tdir/$triple/release"
cp "$FX/fuzzbin" "$tdir/$triple/release/$name"
"#;
const FUZZER: &str = r##"name=$(basename "$0")
echo "$name $*" >>"$FX/runs"
prefix= first= rest= mode=
for a; do
  case "$a" in
    -artifact_prefix=*) prefix=${a#-artifact_prefix=} ;;
    -runs=0) mode=seeds ;;
    -merge=1) mode=merge ;;
    -*) ;;
    *) if [ -z "$first" ]; then first=$a; else rest=$a; fi ;;
  esac
done
case "$mode" in
  seeds)
    if grep -rqs SEEDCRASH "$first"; then
      echo "thread '<unnamed>' panicked at fuzz_targets/x.rs:1:1:"; echo "a seed broke it"
      printf SEEDCRASH >"${prefix}crash-5eed"; echo "SUMMARY: libFuzzer: deadly signal"; exit 77
    fi
    n=$(ls "$first" | wc -l)
    echo "#$n	INITED cov: $((4 + n)) ft: $((4 + n)) corp: $n/${n}b exec/s: 0 rss: 30Mb"; exit 0 ;;
  merge) cp -n "$rest"/* "$first/" 2>/dev/null; exit 0 ;;
esac
if [ -f "$first" ]; then
  if grep -q CRASH "$first"; then echo "==1==ERROR: AddressSanitizer: replay of $first"; exit 77; fi
  echo "Executed $first in 0 ms"; exit 0
fi
case "$name" in
  hang_*) exec sleep 300 ;;
  odd_*) echo "error: odd"; exit 3 ;;
  crash_*)
    if [ ! -e "$FX/fixed" ]; then
      echo "#1	INITED cov: 5 ft: 5 corp: 1/1b lim: 4 exec/s: 0 rss: 30Mb"
      echo "#37	NEW    cov: 7 ft: 8 corp: 2/3b lim: 4 exec/s: 0 rss: 30Mb L: 2/2 MS: 1 ChangeBit-"
      echo "==1==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x1"
      printf CRASH >"${prefix}crash-deadbeef"
      echo "SUMMARY: AddressSanitizer: heap-buffer-overflow"
      exit 77
    fi ;;
esac
echo "#1	INITED cov: 5 ft: 5 corp: 1/1b lim: 4 exec/s: 0 rss: 30Mb"
echo "#100	NEW    cov: 9 ft: 12 corp: 3/20b lim: 4 exec/s: 0 rss: 30Mb L: 4/4 MS: 1 ChangeBit-"
echo "#4096	DONE   cov: 9 ft: 12 corp: 3/20b lim: 4 exec/s: 0 rss: 30Mb"
echo "stat::number_of_executed_units: 4096"
touch "$first/new-$$"
"##;
const CORE: &str = "ws/kernel/kernel-core/fuzz";
const OK: &str = "kernel/kernel-core::ok_parse";
const CRASH: &str = "kernel/kernel-core::crash_decode";
const ALL: [&str; 7] = [
    "kernel/bad::plain",
    "kernel/kernel-core::buildfail_x",
    CRASH,
    "kernel/kernel-core::hang_loop",
    OK,
    "kernel/withbin::declared",
    "os::ok_root",
];

struct Shop {
    b: Bench,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        b.build_lib("");
        let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
        for (key, value) in [("PATH", path), ("FX", b.path("")), ("SILICA_CONTAINED", "1".into())] {
            b.env.push((key.into(), value));
        }
        for (name, text) in [("rustc", RUSTC), ("cargo", CARGO), ("cargo-fuzz", CARGO_FUZZ)] {
            b.script(&format!("bin/{name}"), text);
        }
        b.script("fuzzbin", FUZZER);
        b.write(
            "ws/os/manifest.toml",
            "nightly = \"nightly-1\"\n\n[repos.kernel]\nurl = \"https://example.invalid/kernel\"\ncommit = \"x\"\n",
        );
        let shop = Shop { b };
        let fuzzed = "[dependencies]\nlibfuzzer-sys = \"0.4\"\n";
        let core = ["ok_parse", "crash_decode", "hang_loop", "buildfail_x"];
        shop.krate(CORE, fuzzed, &core);
        shop.krate("ws/kernel/bad/fuzz", "[dependencies]\n", &["plain"]);
        shop.krate("ws/os/fuzz", fuzzed, &["ok_root"]);
        for hidden in ["vendor/dep", "target", "a/b/c"] {
            shop.krate(&format!("ws/kernel/{hidden}/fuzz"), fuzzed, &["ghost"]);
        }
        let named = "[[bin]]\nname = \"declared\"\npath = \"fuzz_targets/declared.rs\"\n";
        shop.krate(
            "ws/kernel/withbin/fuzz",
            &format!("{fuzzed}{named}"),
            &["declared", "common"],
        );
        shop
    }

    fn krate(&self, dir: &str, manifest: &str, targets: &[&str]) {
        self.b.write(&format!("{dir}/Cargo.toml"), manifest);
        let mut floors = String::from("target\tedges\n");
        for target in targets {
            self.b
                .write(&format!("{dir}/fuzz_targets/{target}.rs"), "fn main() {}\n");
            self.b.write(
                &format!("{dir}/corpus/{target}/seed-{target}"),
                &format!("seed {target}\n"),
            );
            floors += &format!("{target}\t5\n");
        }
        self.b.write(&format!("{dir}/coverage-floor.tsv"), &floors);
    }

    fn run(&self, args: &[&str]) -> Ran {
        for log in ["runs", "builds"] {
            self.b.write(log, "");
        }
        self.b.run(&[&["fuzz"], args].concat())
    }

    fn read(&self, file: &str) -> String {
        fs::read_to_string(self.b.at(file)).unwrap_or_default()
    }

    fn floors(&self, from: &str, to: &str) {
        let file = format!("{CORE}/coverage-floor.tsv");
        let text = self.read(&file);
        assert!(text.contains(from), "{text}");
        self.b.write(&file, &text.replace(from, to));
    }

    fn names(&self, dir: &str) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(self.b.at(dir))
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }
}

impl Ran {
    fn is(&self, code: i32, errors: usize) -> &Ran {
        let told = self.out.lines().filter(|l| l.starts_with("ERROR:")).count();
        assert_eq!((self.code, told), (code, errors), "{}", self.out);
        self
    }

    fn says(&self, parts: &[&str]) -> &Ran {
        let whole = |l: &str| {
            let mut at = 0;
            parts.iter().all(|p| {
                let found = l[at..].find(p);
                at += found.unwrap_or(0) + p.len() * usize::from(found.is_some());
                found.is_some()
            }) && l.starts_with(parts[0])
        };
        assert!(self.out.lines().any(whole), "no line with {parts:?}: {}", self.out);
        self
    }
}

#[test]
fn fuzz_lists_its_targets_and_shards_them_without_overlap() {
    let shop = Shop::new("fuzz-list");
    let lines = |args: &[&str]| {
        let ran = shop.run(args);
        ran.is(0, 0);
        ran.out.lines().map(String::from).collect::<Vec<_>>()
    };
    assert_eq!(lines(&["--list"]), ALL);
    assert_eq!(lines(&["--list", "--repo", "os"]), ["os::ok_root"]);
    let (one, two) = (
        lines(&["--list", "--shard", "1/2"]),
        lines(&["--list", "--shard", "2/2"]),
    );
    assert!(one.iter().all(|t| !two.contains(t)));
    let mut both = [one, two].concat();
    both.sort();
    assert_eq!(both, ALL);
}

#[test]
fn fuzz_runs_a_target_for_its_time_and_keeps_what_it_finds_out_of_the_checkout() {
    let shop = Shop::new("fuzz-run");
    let checkout = |dir: &str| [shop.names(&format!("{dir}/corpus/ok_parse")), shop.names(dir)];
    let before = checkout(CORE);
    let ran = shop.run(&["--target", OK, "--time", "5"]);
    ran.is(0, 0)
        .says(&["fuzz: kernel/kernel-core::ok_parse: ok execs=4096 cov=9 ft=12 corpus=3 floor=5 seeds=5 time="])
        .says(&["RESULT: pass=1 fail=0 skipped=0 time="]);
    assert!(ran.out.lines().count() <= 3, "{}", ran.out);
    assert_eq!(checkout(CORE), before);
    let place = shop.b.path("ws/target/fuzz/kernel/kernel_kernel-core__ok_parse");
    let runs = shop.read("runs");
    let explored = runs.lines().find(|l| l.contains("-max_total_time=5")).unwrap();
    for part in [
        format!("ok_parse {place}/corpus {}/{CORE}/corpus/ok_parse ", shop.b.path("")),
        format!("-artifact_prefix={place}/crashes/ "),
        "-timeout=30 ".into(),
    ] {
        assert!(
            explored.replace("//", "/").contains(&part.replace("//", "/")),
            "{part}: {explored}"
        );
    }
    let builds = shop.read("builds");
    assert!(
        builds.contains("target=aarch64-unknown-linux-gnu name=ok_parse"),
        "{builds}"
    );
    assert_eq!(shop.read("toolchains"), "rustc nightly-1\ncargo-fuzz nightly-1\n");
    let wrapper = builds.strip_prefix("CARGO=").unwrap().split(' ').next().unwrap();
    let mut cargo = std::process::Command::new(wrapper);
    let path = &shop.b.env[0].1;
    assert!(
        cargo
            .args(["build", "-q"])
            .env("PATH", path)
            .env("FX", shop.b.path(""))
            .status()
            .unwrap()
            .success()
    );
    let argv = shop.read("cargo.argv");
    let said = argv.lines().last().unwrap();
    assert!(said.starts_with("--config ") && said.ends_with(" build -q"), "{said}");
    assert!(
        said.contains("/cargo-patch.toml --config source.vendored-sources.directory=\""),
        "{said}"
    );

    let row = format!("{OK}\t9\t12\t3\t4096\tok");
    assert!(shop.read("ws/target/fuzz/coverage.tsv").lines().any(|l| l == row));
    shop.run(&["--report"]).is(0, 0).says(&[&row]);
    shop.run(&["--target", "ok_parse", "--time", "5", "--unit-timeout", "7"])
        .is(0, 0);
    assert!(shop.read("runs").contains("-timeout=7 "));
    let kept = shop.names("ws/target/fuzz/kernel/kernel_kernel-core__ok_parse/corpus");
    assert_eq!(kept.iter().filter(|n| n.starts_with("new-")).count(), 2, "{kept:?}");
}

#[test]
fn fuzz_refuses_seeds_that_reach_less_than_the_floor() {
    let shop = Shop::new("fuzz-floor");
    shop.floors("ok_parse\t5\n", "ok_parse\t50\n");
    let least = "the committed seeds reach 5 edges, the floor is 50";
    shop.run(&["--target", "ok_parse", "--time", "5"])
        .is(1, 1)
        .says(&["ERROR: fuzz: kernel/kernel-core::ok_parse: coverage dropped: ", least]);
    assert!(!shop.read("runs").contains("-max_total_time"));

    let under = "after this run the committed seeds reach 6 edges, still under the floor 50";
    shop.run(&["--target", "ok_parse", "--time", "5", "--save"])
        .is(1, 1)
        .says(&["ERROR: fuzz: kernel/kernel-core::ok_parse: coverage dropped: ", under]);
    assert!(shop.read("runs").contains("-max_total_time"));
    assert!(
        shop.read(&format!("{CORE}/coverage-floor.tsv"))
            .contains("ok_parse\t50\n")
    );
    assert_eq!(shop.names(&format!("{CORE}/corpus/ok_parse")).len(), 2);

    for none in ["", "ok_parse\t0\n"] {
        let shop = Shop::new("fuzz-no-floor");
        shop.floors("ok_parse\t5\n", none);
        shop.run(&["--target", "ok_parse", "--time", "5"]).is(1, 1).says(&[
            "ERROR: fuzz: kernel/kernel-core::ok_parse: no coverage floor: ",
            "coverage-floor.tsv has no non-zero row for ok_parse",
        ]);
    }
}

#[test]
fn fuzz_saves_what_it_found_with_the_floor_it_reaches() {
    let shop = Shop::new("fuzz-save");
    shop.floors("ok_parse\t5\n", "");
    shop.run(&["--target", "ok_parse", "--time", "5", "--save"]).is(0, 0);
    let seeds = format!("{CORE}/corpus/ok_parse");
    let names = shop.names(&seeds);
    assert!(names.len() == 2 && names[0].starts_with("new-"), "{names:?}");
    assert_eq!(shop.read(&format!("{seeds}/seed-ok_parse")), "seed ok_parse\n");
    let merge = format!("{} ", shop.b.path(&seeds));
    assert!(
        shop.read("runs")
            .lines()
            .any(|l| l.contains("-merge=1 ") && l.contains(&merge))
    );
    let floors = "target\tedges\nbuildfail_x\t5\ncrash_decode\t5\nhang_loop\t5\nok_parse\t6\n";
    assert_eq!(shop.read(&format!("{CORE}/coverage-floor.tsv")), floors);
    shop.run(&["--target", "ok_parse", "--time", "5"])
        .is(0, 0)
        .says(&["fuzz: ", "floor=6 seeds=6 "]);
}

#[test]
fn fuzz_keeps_a_crash_until_it_is_fixed_and_then_as_a_seed() {
    let shop = Shop::new("fuzz-crash");
    let place = "ws/target/fuzz/kernel/kernel_kernel-core__crash_decode";
    let file = format!("{place}/crashes/crash-deadbeef");
    let reproducer = format!("reproducer {} ", shop.b.path(&file));
    let args = ["--target", CRASH, "--time", "5"];
    shop.run(&args)
        .is(1, 1)
        .says(&[
            "ERROR: fuzz: kernel/kernel-core::crash_decode: crash: ",
            "AddressSanitizer",
            &reproducer,
        ])
        .says(&["RESULT: pass=0 fail=1 "]);
    assert_eq!(shop.read(&file), "CRASH");
    let row = format!("{CRASH}\t7\t8\t2\t37\tcrash");
    let table = shop.read("ws/target/fuzz/coverage.tsv");
    assert!(table.lines().any(|l| l == row), "{table}");
    shop.run(&args)
        .is(1, 1)
        .says(&["ERROR: fuzz: ", "known reproducer still fails: ", "crash-deadbeef"]);
    assert_eq!(shop.read("runs").lines().count(), 1);
    for file in [&file, "fixed"] {
        shop.b.write(file, "fixed\n");
    }
    shop.run(&args).is(0, 0);
    assert!(!shop.b.at(&file).exists());
    assert_eq!(shop.read(&format!("{place}/corpus/regress-crash-deadbeef")), "fixed\n");
}

#[test]
fn fuzz_tells_a_broken_seed_from_a_new_crash() {
    let shop = Shop::new("fuzz-seed");
    let bad = format!("{CORE}/corpus/ok_parse/seed-bad");
    shop.b.write(&bad, "SEEDCRASH\n");
    shop.run(&["--target", "ok_parse", "--time", "1"]).is(1, 1).says(&[
        "ERROR: fuzz: kernel/kernel-core::ok_parse: a committed seed fails: ",
        "a seed broke it",
    ]);
    assert!(!shop.names(CORE).iter().any(|n| n.starts_with("crash-")));
    let crashes = "ws/target/fuzz/kernel/kernel_kernel-core__ok_parse/crashes";
    assert_eq!(shop.names(crashes), ["crash-5eed"]);
}

#[test]
fn fuzz_says_why_a_target_did_not_run_to_its_end() {
    let mut shop = Shop::new("fuzz-ends");
    let more = ["ok_parse", "hang_loop", "buildfail_x", "nothing_x", "odd_x"];
    shop.krate(CORE, "libfuzzer-sys = \"0.4\"\n", &more);
    for (target, why) in [
        ("buildfail_x", "build failed: error: could not compile"),
        ("nothing_x", "build failed: no fuzz binary "),
        ("kernel/bad::plain", "does not depend on libfuzzer-sys"),
    ] {
        shop.run(&["--target", target, "--time", "5"])
            .is(1, 1)
            .says(&["ERROR: fuzz: kernel/", why]);
        assert_eq!(shop.read("runs"), "", "{target}");
    }
    shop.run(&["--target", "odd_x", "--time", "5"]).is(1, 1).says(&[
        "ERROR: fuzz: ",
        "odd_x: fuzzer exited with status 3 and no reproducer: error: odd",
    ]);
    shop.b.env.push(("SILICA_FUZZ_GRACE".into(), "1".into()));
    let start = Instant::now();
    shop.run(&["--target", "hang_loop", "--time", "1"])
        .is(1, 1)
        .says(&["ERROR: fuzz: ", "hang_loop: timeout: no exit within 2 s"]);
    assert!(start.elapsed().as_secs() < 60);
}

#[test]
fn fuzz_prints_targets_in_order_and_counts_coverage_it_cannot_publish_as_a_failure() {
    let mut shop = Shop::new("fuzz-side");
    shop.b.env.push(("SILICA_FUZZ_JOBS".into(), "4".into()));
    let ran = shop.run(&["--target", "ok_root", "--target", "ok_parse", "--time", "1"]);
    ran.is(0, 0).says(&["RESULT: pass=2 fail=0 "]);
    let first = |l: &str| l.split(": ").nth(1).unwrap().to_string();
    let order: Vec<String> = ran.out.lines().filter(|l| l.starts_with("fuzz: ")).map(first).collect();
    assert_eq!(order, ["os::ok_root", OK]);
    fs::remove_file(shop.b.at("ws/target/fuzz/coverage.tsv")).unwrap();
    fs::create_dir(shop.b.at("ws/target/fuzz/coverage.tsv")).unwrap();
    shop.run(&["--target", "ok_parse", "--time", "1"])
        .is(1, 1)
        .says(&["ERROR: fuzz: kernel/kernel-core::ok_parse: cannot publish coverage"])
        .says(&["RESULT: pass=0 fail=1 skipped=0 "]);
    assert!(shop.names("ws/target/fuzz/coverage.tsv").is_empty());
    fs::remove_dir_all(shop.b.at("ws/os/fuzz")).unwrap();
    shop.run(&["--repo", "os"])
        .is(0, 0)
        .says(&["fuzz: no fuzz targets in os"])
        .says(&["RESULT: pass=0 fail=0 "]);
}

#[test]
fn fuzz_refuses_what_it_was_not_made_for() {
    let shop = Shop::new("fuzz-usage");
    for args in [
        "--bogus",
        "--time 0",
        "--time x",
        "--time",
        "--repo nope",
        "--target nope",
        "--unit-timeout -1",
        "--shard",
        "--shard 0/2",
        "--shard 3/2",
        "--shard 1/0",
        "--shard abc",
        "--shard 1/2/3",
    ] {
        let args: Vec<&str> = args.split(' ').collect();
        shop.run(&args).is(2, 1).says(&["ERROR: fuzz: "]);
    }
}
