use crate::bench::{Bench, Ran, git};
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::process::Command;

const BUILD: &str = r#"
art_dir() { local d; d=$(cache_of kernel)/artifacts/$1; mkdir -p "$d"; echo "$d"; }
fake_build() {
  local stage=$1 log=$2 file=$3 n out main tool
  main=$(checkout_of kernel)/kernel/src/main.rs tool=$(checkout_of os)/tool.rs
  n=$(grep -c "^$stage " "$FX/calls"); n=$((n + 1))
  echo "$stage $n $(checkout_of kernel) $(checkout_of os) $(cache_of kernel) $LC_ALL ${CARGO_ENV[*]:-none} ${UNIT_DIR:-none}" >>"$FX/calls"
  { cat "$main" "$tool"; ls -A "$(checkout_of kernel)" "$(checkout_of kernel)/kernel/src"; } >>"$FX/seen"
  ls -A "$(dirname "$(checkout_of kernel)")" >"$FX/beside"
  echo "fake $stage log" >"$log"
  case " ${FAKE_FAIL:-} " in *" $stage:$n "*) printf 'warning: x\nerror: fake %s failure in build %s\nerror: more\n' "$stage" "$n" >"$log"; return 1 ;; esac
  case " ${FAKE_DEAD:-} " in *" $stage:$n "*) printf 'warning: x\nkilled\n' >"$log"; return 1 ;; esac
  out=$(art_dir amd64)/$file
  { printf 'fake\n%s\n' "$stage"; cat "$main" "$tool"
    case " ${FAKE_DIFF:-} " in *" $stage "*) echo "built in $(checkout_of kernel)" ;; esac
    case " ${FAKE_MORE:-} " in *" $stage:$n "*) echo more ;; esac; } >"$out"
  [ "${FAKE_NOFILE:-}" != "$stage:$n" ] || rm -f "$out"
  echo "$out"
}
build_kernel() { fake_build kernel "$2" kernel.elf; }
build_loader() { fake_build loader "$1" BOOTX64.EFI; }
build_image() { fake_build image "$2" disk.img; }
build_system_image() {
  [ "$(cat "$(checkout_of system)/input")" = service ] && [ "$(cat "$(checkout_of idl)/input")" = protocol ] || return 1
  [ "$(checkout_of system)" != "$WS/system" ] && [ "$(checkout_of idl)" != "$WS/idl" ] || return 1
  fake_build system "$2" system.img
}
"#;
const STAGES: [(&str, &str); 4] = [
    ("kernel", "kernel.elf"),
    ("loader", "BOOTX64.EFI"),
    ("image", "disk.img"),
    ("system", "system.img"),
];

struct Shop {
    b: Bench,
}

struct Call {
    stage: String,
    n: String,
    kernel: String,
    os: String,
    cache: String,
    rest: String,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        b.env = vec![
            ("SILICA_CONTAINED".into(), "1".into()),
            ("FX".into(), b.path("")),
            ("UNIT_DIR".into(), b.path("unit")),
        ];
        b.build_lib(BUILD);
        let mut listed = fs::read_to_string(b.at("ws/workspace.toml")).unwrap();
        for (repo, needs) in [
            ("kernel", ""),
            ("os", ""),
            ("idl", ""),
            ("system", ""),
            ("below", ""),
            (".github", "\"os\""),
        ] {
            if !listed.contains(&format!("[repos.\"{repo}\"]")) {
                let none = "0".repeat(40);
                listed.push_str(&format!(
                    "\n[repos.\"{repo}\"]\ngroup = \"core\"\ncommit = \"{none}\"\nneeds = [{needs}]\n"
                ));
            }
        }
        b.write("ws/workspace.toml", &listed);
        for (file, text) in [
            ("kernel/kernel/src/main.rs", "fn main() {}\n"),
            ("kernel/.gitignore", "target/\n"),
            ("kernel/target/junk.bin", "ignored\n"),
            ("os/tool.rs", "fn tool() {}\n"),
            ("idl/input", "protocol\n"),
            ("system/input", "service\n"),
            ("below/input", "a repository os came to need\n"),
            (".github/input", "one that needs os\n"),
        ] {
            b.write(&format!("ws/{file}"), text);
        }
        for repo in ["kernel", "os", "idl", "system", "below", ".github"] {
            let dir = b.at("ws").join(repo);
            git(&dir, &["init", "-q"]);
            git(&dir, &["add", "-A"]);
            git(&dir, &["commit", "-qm", "fake"]);
        }
        Shop { b }
    }

    fn run(&self, args: &[&str]) -> Ran {
        self.b.write("calls", "");
        self.b.write("seen", "");
        let ran = self.b.run(&[&["repro"], args].concat());
        let runs = fs::read_dir(self.b.at("ws/target/runs"));
        assert_eq!(runs.map_or(0, Iterator::count), 0, "the copies are left behind");
        ran
    }

    fn with(&mut self, key: &str, value: &str, args: &[&str]) -> Ran {
        self.b.env.push((key.into(), value.into()));
        let ran = self.run(args);
        self.b.env.pop();
        ran
    }

    fn calls(&self) -> Vec<Call> {
        let text = fs::read_to_string(self.b.at("calls")).unwrap();
        let call = |line: &str| {
            let mut words = line.splitn(6, ' ').map(String::from);
            let mut word = || words.next().unwrap();
            Call {
                stage: word(),
                n: word(),
                kernel: word(),
                os: word(),
                cache: word(),
                rest: word(),
            }
        };
        text.lines().map(call).collect()
    }

    fn built(&self) -> Vec<String> {
        self.calls().iter().map(|c| format!("{} {}", c.stage, c.n)).collect()
    }

    fn seen(&self) -> String {
        fs::read_to_string(self.b.at("seen")).unwrap()
    }

    fn status(&self) -> String {
        ["kernel", "os", "idl", "system"]
            .map(|r| git(&self.b.at("ws").join(r), &["status", "--porcelain", "--ignored"]))
            .join("\n")
    }

    fn kept(&self) -> Vec<String> {
        let mut kept = Vec::new();
        for (_, file) in STAGES {
            let dir = self.b.at("ws/target/logs/repro").join(file);
            for build in ["build1", "build2"] {
                if fs::metadata(dir.join(build)).is_ok_and(|m| m.len() > 0) {
                    kept.push(format!("{file}/{build}"));
                }
            }
        }
        kept
    }
}

fn same(files: &[(&str, &str)]) -> String {
    let mut lines = String::new();
    for (stage, file) in files {
        let text = format!("fake\n{stage}\nfn main() {{}}\nfn tool() {{}}\n");
        let sum = &crate::bench::sum(text.as_bytes())[..16];
        lines.push_str(&format!(
            "repro: {file} identical ({} bytes, sha256 {sum})\n",
            text.len()
        ));
    }
    lines
}

fn wrong(ran: &Ran, line: &str) {
    assert_eq!(ran.code, 1, "{}", ran.out);
    assert_eq!(ran.out.matches("ERROR").count(), 1, "{}", ran.out);
    let end = format!("ERROR: repro: {line}\nREPRO: FAILED\n");
    assert!(ran.out.ends_with(&end), "{end:?} in {}", ran.out);
    assert!(!ran.out.contains("REPRO: OK"));
}

#[test]
fn what_is_built_twice_the_same_is_said_to_be() {
    let shop = Shop::new("repro-same");
    let before = shop.status();
    let ran = shop.run(&[]);
    let want = same(&STAGES[..3]) + "REPRO: OK\n";
    assert_eq!((ran.code, ran.out), (0, want));
    let twice = ["kernel 1", "loader 1", "image 1", "kernel 2", "loader 2", "image 2"];
    assert_eq!(shop.built(), twice);
    assert_eq!(shop.status(), before);
    let ran = shop.run(&["--system"]);
    let want = same(&STAGES) + "REPRO: OK\n";
    assert_eq!((ran.code, ran.out), (0, want));
    assert_eq!(shop.calls().len(), 8);
}

#[test]
fn the_builds_share_no_directory_and_no_locale() {
    let mut shop = Shop::new("repro-apart");
    let path = format!("{}:{}", shop.b.path("bin"), std::env::var("PATH").unwrap());
    shop.b.env.push(("PATH".into(), path));
    let locales = "printf 'C\\nC.utf8\\nPOSIX\\naa_AA.utf8\\nbb_BB.utf8\\n'\n";
    shop.b.script("bin/locale", locales);
    assert_eq!(shop.run(&["--system"]).code, 0);
    let calls = shop.calls();
    let (first, second) = calls.split_at(4);
    for (build, locale) in [(first, "C"), (second, "aa_AA.utf8")] {
        for call in build {
            assert_eq!(call.rest, format!("{locale} none none"));
            assert_eq!(
                (&call.kernel, &call.os, &call.cache),
                (&build[0].kernel, &build[0].os, &build[0].cache)
            );
        }
    }
    let (first, second) = (&first[0], &second[0]);
    for (a, b, checkout) in [
        (&first.kernel, &second.kernel, "ws/kernel"),
        (&first.os, &second.os, "ws/os"),
        (&first.cache, &second.cache, "ws/target/cache"),
    ] {
        assert_ne!(a.len(), b.len(), "a length that shows in the output goes unseen");
        assert!([a, b].iter().all(|d| !d.starts_with(&shop.b.path(checkout))), "{a} {b}");
    }
    shop.b.script("bin/locale", "printf 'C\\nPOSIX\\n'\n");
    assert_eq!(shop.run(&[]).code, 0);
    assert!(shop.calls().iter().all(|c| c.rest.starts_with("C ")));
}

#[test]
fn what_is_not_committed_is_built_and_what_is_ignored_is_not() {
    let shop = Shop::new("repro-edited");
    shop.b.write("ws/kernel/gone.rs", "");
    let kernel = shop.b.at("ws/kernel");
    git(&kernel, &["add", "gone.rs"]);
    fs::remove_file(kernel.join("gone.rs")).unwrap();
    shop.b
        .write("ws/kernel/kernel/src/main.rs", "fn main() { edited(); }\n");
    shop.b.write("ws/kernel/kernel/src/new file.rs", "");
    symlink("main.rs", kernel.join("kernel/src/link.rs")).unwrap();
    let before = shop.status();
    let ran = shop.run(&[]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    let seen = shop.seen();
    for line in ["fn main() { edited(); }", "new file.rs", "link.rs", ".gitignore"] {
        assert!(seen.lines().any(|l| l == line), "{line} in {seen}");
    }
    for line in ["target", "gone.rs"] {
        assert!(seen.lines().all(|l| l != line), "{line} in {seen}");
    }
    assert_eq!(shop.status(), before);
}

#[test]
fn a_file_that_cannot_be_copied_ends_it() {
    let shop = Shop::new("repro-unread");
    shop.b.write("ws/idl/secret", "");
    let secret = shop.b.at("ws/idl/secret");
    fs::set_permissions(secret, fs::Permissions::from_mode(0o000)).unwrap();
    let ran = shop.run(&[]);
    wrong(&ran, "build 1: cannot copy idl: Permission denied (os error 13)");
    assert_eq!(shop.calls().len(), 0);
}

#[test]
fn the_first_thing_that_differs_is_named_and_both_are_kept() {
    let mut shop = Shop::new("repro-differs");
    for (differ, stage) in [
        ("kernel", 0),
        ("loader", 1),
        ("image", 2),
        ("image loader kernel", 0),
        ("image loader", 1),
        ("system", 3),
    ] {
        let (name, file) = STAGES[stage];
        let ran = shop.with("FAKE_DIFF", differ, &["--system"]);
        let kept = [format!("{file}/build1"), format!("{file}/build2")];
        assert_eq!(shop.kept(), kept);
        let dir = shop.b.at("ws/target/logs/repro").join(file);
        let compared = Command::new("cmp")
            .args(["build1", "build2"])
            .current_dir(&dir)
            .output()
            .unwrap();
        let place = String::from_utf8(compared.stdout).unwrap();
        let place = place.trim_end().strip_prefix("build1 build2 differ: ").unwrap();
        let [one, two] = kept.map(|k| fs::metadata(dir.with_file_name(&k)).unwrap().len());
        assert_ne!(one, two);
        let line = format!(
            "{file} differs between the two builds ({place}; sizes {one} and {two}; both kept in target/logs/repro/{file}/)"
        );
        wrong(&ran, &line);
        let before = STAGES[..stage]
            .iter()
            .filter(|(_, f)| ran.out.contains(&format!("{f} identical")));
        assert_eq!(before.count(), stage, "{name}: {}", ran.out);
    }
    let ran = shop.with("FAKE_MORE", "image:2", &[]);
    let size = same(&STAGES[2..3])
        .split(['(', ' '])
        .nth(4)
        .unwrap()
        .parse::<u64>()
        .unwrap();
    wrong(
        &ran,
        &format!(
            "disk.img differs between the two builds (one is the beginning of the other; sizes {size} and {}; both kept in target/logs/repro/disk.img/)",
            size + 5
        ),
    );
    assert_eq!(shop.run(&[]).code, 0);
    assert!(shop.kept().is_empty(), "a passing run keeps an earlier failure's files");
}

#[test]
fn a_build_that_fails_ends_it_with_the_builds_own_error() {
    let mut shop = Shop::new("repro-fails");
    let said = ["kernel", "loader", "disk image", "system image"];
    for (i, (stage, file)) in STAGES.into_iter().enumerate() {
        for n in [1, 2] {
            let which = format!("{stage}:{n}");
            let ran = shop.with("FAKE_FAIL", &which, &["--system"]);
            let what = said[i];
            wrong(
                &ran,
                &format!("build {n}: {what}: error: fake {stage} failure in build {n}"),
            );
            assert_eq!(shop.calls().len(), i + 1 + (n - 1) * 4, "it went on after {which}");
            let ran = shop.with("FAKE_DEAD", &which, &["--system"]);
            wrong(&ran, &format!("build {n}: {what}: killed"));
            let ran = shop.with("FAKE_NOFILE", &which, &["--system"]);
            wrong(&ran, &format!("build {n}: {file} was not produced"));
        }
    }
}

#[test]
fn nothing_is_built_without_every_checkout_or_with_other_arguments() {
    let shop = Shop::new("repro-refuses");
    for args in [
        &["--bogus"][..],
        &["extra"],
        &["--system", "extra"],
        &["extra", "--system"],
    ] {
        let ran = shop.run(args);
        let want = format!(
            "ERROR: repro: unknown argument {} (usage: repro.sh [--system])\n",
            args[0]
        );
        assert_eq!((ran.code, ran.out, shop.calls().len()), (2, want, 0));
    }
    fs::rename(shop.b.at("ws/system"), shop.b.at("away")).unwrap();
    let ran = shop.run(&[]);
    let want = "ERROR: repro: no checkout of system\n".to_string();
    assert_eq!((ran.code, ran.out, shop.calls().len()), (2, want, 0));
}

const LOADER: &str = r#"
. "$SILICA_TOOLS/lib/common.sh"
. "$SILICA_TOOLS/lib/build.sh"
cargo_run() { shift 2; printf 'ENV %s\n' "${CARGO_ENV[@]}"; printf 'ARG %s\n' "$@"; return 1; }
boot_keys() { echo /the/boot.keys; }
cargo() { [ "$1" = metadata ] && echo '{"packages":[{"name":"boot-uefi","features":{"harness":[]}},{"name":"kernel","features":{"harness":[]}},{"name":"other","features":{}}]}'; }
[ "$1" != server ] || export IMAGE_PROFILE=server
[ "$1" != caller ] || CARGO_ENV=("RUSTFLAGS=-C foo=bar" "KEEP=me")
before=${CARGO_ENV[*]:-}
build_loader "$TMPDIR/loader.log" 2>&1
[ "$before" = "${CARGO_ENV[*]:-}" ] && echo "caller's own"
"#;

#[test]
fn a_loader_is_built_without_a_time_or_a_path_in_it() {
    let shop = Shop::new("repro-loader");
    let tools = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools");
    for mode in ["none", "caller", "server"] {
        let out = Command::new("bash")
            .args(["-c", LOADER, &format!("{tools}/repro.sh"), mode])
            .env_clear()
            .env("PATH", std::env::var("PATH").unwrap())
            .env("TMPDIR", &shop.b.dir)
            .env("SILICA_TOOLS", tools)
            .env("SILICA_WS", shop.b.at("ws"))
            .env("SILICA_CONTAINED", "1")
            .output()
            .unwrap();
        let said = String::from_utf8(out.stdout).unwrap();
        let of = |start: &str| -> Vec<&str> { said.lines().filter_map(|l| l.strip_prefix(start)).collect() };
        let fixed = "-C link-arg=/debug:none -C link-arg=/timestamp:1";
        let flags = if mode == "caller" {
            format!("-C foo=bar {fixed}")
        } else {
            fixed.into()
        };
        assert_eq!(of("ENV RUSTFLAGS="), [flags], "{mode}: {said}");
        assert_eq!(of("ENV SILICA_BOOT_KEYS="), ["/the/boot.keys"], "{mode}: {said}");
        assert_eq!(of("ENV KEEP="), if mode == "caller" { vec!["me"] } else { vec![] });
        assert_eq!(of("caller's own"), [""], "{mode}: {said}");
        assert!(of("ARG ").contains(&"boot-uefi"), "{mode}: {said}");
        let (features, target) = match mode {
            "server" => (vec![], "/target-production"),
            _ => (vec!["boot-uefi/harness"], "/target"),
        };
        assert_eq!(of("ARG --features="), features, "{mode}: {said}");
        let dir = of("ENV CARGO_TARGET_DIR=");
        assert!(dir.len() == 1 && dir[0].ends_with(target), "{mode}: {said}");
    }
}

#[test]
fn a_build_has_every_repository_beside_it_that_does_not_need_os() {
    let shop = Shop::new("repro-beside");
    let ran = shop.run(&[]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    let beside = fs::read_to_string(shop.b.at("beside")).unwrap();
    let has = |repo: &str| beside.lines().any(|l| l == repo);
    let copied = ["kernel", "os", "idl", "system", "below"]
        .into_iter()
        .filter(|r| !has(r));
    assert_eq!(copied.collect::<Vec<_>>(), [""; 0], "not beside the build: {beside}");
    assert!(!has(".github"), "{beside}");
}
