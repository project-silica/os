use crate::bench::{Bench, Ran, sum};
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

const PARTS: [&str; 3] = [
    "llvm-silica",
    "sysroot-amd64-projectsilica-silica",
    "sysroot-aarch64-projectsilica-silica",
];
const CURL: &str = r#"while [ $# -gt 1 ]; do [ "$1" != -o ] || out=$2; shift; done
echo "$1" >>"$FX/urls"
[ -s "$FX/served" ] || exit 22
cp "$(cat "$FX/served")" "$out"
"#;
const RUSTUP: &str = "echo \"$*\" >>\"$FX/rustup\"\n[ ! -e \"$FX/no-rustup\" ]\n";
const INSTALLED: &str = "[toolchain] installed bootstrap-1\n";

struct Shop {
    b: Bench,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
        b.env = vec![("PATH".into(), path), ("FX".into(), b.path(""))];
        b.script("bin/curl", CURL);
        b.script("bin/rustup", RUSTUP);
        for part in PARTS {
            b.write(&format!("made/sdk/{part}/file"), "published\n");
        }
        b.script("made/sdk/native-rust/current/bin/rustc", "echo rustc 1\n");
        b.write("served", "");
        Shop { b }
    }

    fn publish(&self, name: &str, clang: &str) -> String {
        self.b.script("made/sdk/llvm-silica/bin/clang", clang);
        let file = self.b.path(name);
        let made = self.b.path("made");
        let tar = Command::new("tar")
            .args(["--zstd", "-C", &made, "-cf", &file, "sdk"])
            .status();
        assert!(tar.unwrap().success());
        self.serve(name)
    }

    fn serve(&self, name: &str) -> String {
        self.b.write("served", &self.b.path(name));
        sum(&fs::read(self.b.at(name)).unwrap())
    }

    fn pin(&self, release: &str, sum: &str) {
        let pin = format!("toolchain = \"{release}\"\ntoolchain_sha256 = \"{sum}\"\n\n[repos.idl]\n");
        self.b.write("ws/os/manifest.toml", &pin);
    }

    fn good(name: &str) -> (Shop, String) {
        let shop = Shop::new(name);
        let sum = shop.publish("good", "echo clang 1\n");
        shop.pin("bootstrap-1", &sum);
        (shop, sum)
    }

    fn run(&self) -> Ran {
        self.b.run(&["prebuilt"])
    }

    fn right(&self) {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.as_str()), (0, INSTALLED));
    }

    fn refused(&self, says: &str) {
        let ran = self.run();
        let want = format!("ERROR: toolchain: {says}\n");
        assert_eq!((ran.code, ran.out), (2, want));
        assert_eq!(names(&self.b.at("ws/target/toolchains")), [""; 0]);
        for file in ["ws/target/llvm-silica", "rustup"] {
            assert!(!self.b.at(file).exists(), "{file} is left behind");
        }
    }

    fn urls(&self) -> String {
        fs::read_to_string(self.b.at("urls")).unwrap_or_default()
    }
}

fn names(dir: &Path) -> Vec<String> {
    let all = fs::read_dir(dir).into_iter().flatten().flatten();
    all.map(|e| e.file_name().into_string().unwrap()).collect()
}

#[test]
fn the_toolchain_the_manifest_names_is_put_in_place_once() {
    let (shop, sum) = Shop::good("prebuilt-good");
    shop.b.write("ws/target/toolchains/.new.old/image/file", "cut short");
    shop.right();
    assert_eq!(names(&shop.b.at("ws/target/toolchains")), [sum.as_str()]);
    for part in PARTS {
        let at = shop.b.at("ws/target").join(part);
        let to = format!("toolchains/{sum}/sdk/{part}");
        assert_eq!(fs::read_link(&at).unwrap(), Path::new(&to));
        assert_eq!(fs::read_to_string(at.join("file")).unwrap(), "published\n");
    }
    let rust = shop
        .b
        .path(&format!("ws/target/toolchains/{sum}/sdk/native-rust/current"));
    let linked = format!("toolchain link silica-native {rust}\n");
    assert_eq!(fs::read_to_string(shop.b.at("rustup")).unwrap(), linked);
    let releases = "https://github.com/project-silica/toolchain/releases/download";
    let url = format!("{releases}/bootstrap-1/silica-bootstrap.tar.zst\n");
    assert_eq!(shop.urls(), url);
    shop.right();
    assert_eq!(shop.urls(), url, "it downloads what is installed");
    let next = shop.publish("next", "echo clang 2\n");
    shop.pin("bootstrap-1", &next);
    shop.right();
    let clang = fs::read_to_string(shop.b.at("ws/target/llvm-silica/bin/clang")).unwrap();
    assert!(clang.contains("clang 2"));
    assert_eq!(names(&shop.b.at("ws/target/toolchains")).len(), 2);
}

#[test]
fn what_is_not_the_named_toolchain_or_does_not_run_leaves_nothing() {
    let (shop, good) = Shop::good("prebuilt-refused");
    let unnamed = "os/manifest.toml names no published toolchain";
    let short = &good[1..];
    for (release, sum) in [
        ("bootstrap-1", short),
        ("bootstrap-1", &good.to_uppercase()),
        ("../1", &good),
        ("", &good),
    ] {
        shop.pin(release, sum);
        shop.refused(unnamed);
    }
    let elsewhere = format!("[repos.idl]\ntoolchain = \"bootstrap-1\"\ntoolchain_sha256 = \"{good}\"\n");
    shop.b.write("ws/os/manifest.toml", &elsewhere);
    shop.refused(unnamed);
    assert_eq!(shop.urls(), "");
    shop.pin("bootstrap-1", &good);
    shop.b.write("served", "");
    shop.refused("cannot download bootstrap-1");
    shop.b.write("other", "something else\n");
    let other = shop.serve("other");
    shop.refused("bootstrap-1 is not what os/manifest.toml names");
    shop.pin("bootstrap-1", &other);
    let ran = shop.run();
    let last = ran.out.lines().find(|l| l.starts_with("ERROR"));
    assert_eq!(
        (ran.code, last),
        (2, Some("ERROR: toolchain: cannot unpack bootstrap-1"))
    );
    let missing = "libmissing.so.2: cannot open shared object file";
    for (clang, says) in [
        (format!("echo {missing} >&2; exit 127\n"), missing),
        ("exit 1\n".into(), "llvm-silica/bin/clang failed"),
    ] {
        let foreign = shop.publish("foreign", &clang);
        shop.pin("bootstrap-1", &foreign);
        shop.refused(&format!("bootstrap-1 does not run on this machine: {says}"));
    }
}

#[test]
fn a_toolchain_built_here_is_left_alone() {
    let (shop, _) = Shop::good("prebuilt-own");
    for part in PARTS {
        let own = format!("ws/target/{part}/file");
        shop.b.write(&own, "mine\n");
        let ran = shop.run();
        let want = format!("ERROR: toolchain: target/{part} was built here: remove it to use the published one\n");
        assert_eq!((ran.code, ran.out), (2, want));
        assert_eq!(fs::read_to_string(shop.b.at(&own)).unwrap(), "mine\n");
        fs::remove_dir_all(shop.b.at("ws/target").join(part)).unwrap();
    }
    assert_eq!(shop.urls(), "");
    shop.right();
}

#[test]
fn a_rustup_that_cannot_link_it_is_an_error() {
    let (shop, _) = Shop::good("prebuilt-rustup");
    shop.b.write("no-rustup", "");
    let ran = shop.run();
    let want = "ERROR: toolchain: rustup cannot link silica-native\n";
    assert_eq!((ran.code, ran.out.as_str()), (2, want));
}

#[test]
fn it_waits_for_a_toolchain_that_is_being_built() {
    let (shop, _) = Shop::good("prebuilt-waits");
    let lock = shop.b.path("ws/target/toolchain.lock");
    fs::create_dir_all(shop.b.at("ws/target")).unwrap();
    let mut builder = Command::new("flock")
        .args([&lock, "sh", "-c", "echo locked; read -r _"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut locked = [0; 7];
    std::io::Read::read_exact(builder.stdout.as_mut().unwrap(), &mut locked).unwrap();
    thread::scope(|s| {
        let install = s.spawn(|| shop.right());
        thread::sleep(Duration::from_millis(500));
        let early = shop.urls();
        drop(builder.stdin.take());
        builder.wait().unwrap();
        install.join().unwrap();
        assert_eq!(early, "", "it did not wait");
    });
    assert_ne!(shop.urls(), "");
}

#[test]
fn toolchain_sh_hands_over_to_it_and_takes_nothing_with_it() {
    let (mut shop, _) = Shop::good("prebuilt-toolchain");
    shop.b.env.push(("SILICA_CONTAINED".into(), "1".into()));
    shop.b.build_lib("");
    let dev = concat!("exec '", env!("CARGO_BIN_EXE_dev"), "' prebuilt \"$@\"\n");
    shop.b.script("ws/os/tools/lib/prebuilt.sh", dev);
    let tool = shop.b.at("ws/os/tools/toolchain.sh");
    let real = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/toolchain.sh");
    let copied = Command::new("cp").arg(real).arg(&tool).status().unwrap();
    assert!(copied.success());
    for (args, code, says) in [
        (
            &["--prebuilt", "--arch", "amd64"][..],
            2,
            "ERROR: toolchain: --prebuilt takes nothing else\n",
        ),
        (&["--prebuilt"], 0, INSTALLED),
    ] {
        let mut toolchain = Command::new(&tool);
        toolchain.args(args).envs(shop.b.env.iter().map(|(k, v)| (k, v)));
        let toolchain = toolchain
            .env("SILICA_TOOLS", shop.b.at("ws/os/tools"))
            .env("SILICA_WS", shop.b.at("ws"))
            .env("TMPDIR", &shop.b.dir);
        let ran = toolchain.output().unwrap();
        let said = String::from_utf8(ran.stdout).unwrap();
        assert_eq!((ran.status.code(), said.as_str()), (Some(code), says));
    }
}
