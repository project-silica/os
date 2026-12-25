use crate::bench::{Bench, Ran};
use std::fs;
use std::os::unix::fs::symlink;
use std::process::Command;

const OURS: &str = "https://github.com/project-silica";

struct Shop(Bench);

fn krate(b: &Bench, dir: &str, name: &str, rest: &str) {
    b.write(&format!("{dir}/src/lib.rs"), "");
    let package = format!("[package]\nname = \"{name}\"\nversion = \"0.1.0\"\nedition = \"2021\"\n");
    b.write(
        &format!("{dir}/Cargo.toml"),
        &format!("{package}\n[dependencies]\n{rest}\n"),
    );
}

fn usual(repo: &str) -> (&'static str, String) {
    match repo {
        "idl" => ("idlc", String::new()),
        "kernel" => {
            let own = "kernel-core = { path = \"kernel-core\" }\nlibsys = { path = \"libsys\" }";
            ("kernel", format!("{own}\nidlc = {{ git = \"{OURS}/idl\" }}"))
        }
        "system" => {
            let ours = format!(
                "libsys = {{ git = \"{OURS}/kernel\" }}\nidlc = {{ git = \"{OURS}/idl.git\", branch = \"main\" }}"
            );
            let others = "helper = { path = \"crates/helper\" }\nserde = \"1\"";
            (
                "system",
                format!("{ours}\n{others}\nelsewhere = {{ git = \"https://example.invalid/someone/os\" }}"),
            )
        }
        _ => ("drivers", format!("idlc = {{ git = \"{OURS}/idl\" }}")),
    }
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        for key in ["CARGO_HOME", "RUSTUP_HOME"] {
            let default = || format!("{}/.{}", std::env::var("HOME").unwrap(), key[..5].to_lowercase());
            let default = || default().replace("rustu", "rustup");
            b.env
                .push((key.into(), std::env::var(key).unwrap_or_else(|_| default())));
        }
        let mut manifest = String::new();
        for repo in ["spec", "idl", "kernel", "system", "drivers"] {
            let url = match repo {
                "drivers" => "https://git.example.invalid/silica/drivers.git".to_string(),
                _ => format!("{OURS}/{repo}"),
            };
            manifest.push_str(&format!("[repos.{repo}]\nurl = \"{url}\"\ncommit = \"x\"\n\n"));
            fs::create_dir_all(b.at("ws").join(repo)).unwrap();
        }
        b.write("ws/os/manifest.toml", &manifest);
        krate(&b, "ws/kernel/kernel-core", "kernel-core", "");
        krate(
            &b,
            "ws/kernel/libsys",
            "libsys",
            "kernel-core = { path = \"../kernel-core\" }",
        );
        krate(
            &b,
            "ws/kernel/accel",
            "silica-accel",
            "kernel-core = { path = \"../kernel-core\" }",
        );
        krate(&b, "ws/kernel/boot", "boot", "");
        krate(&b, "ws/system/crates/helper", "helper", "");
        let shop = Shop(b);
        ["idl", "kernel", "system", "drivers"]
            .iter()
            .for_each(|r| shop.with(r, ""));
        shop
    }

    fn with(&self, repo: &str, more: &str) {
        let (name, dependencies) = usual(repo);
        krate(&self.0, &format!("ws/{repo}"), name, &format!("{dependencies}\n{more}"));
    }

    fn run(&self) -> Ran {
        self.0.run(&["check-deps"])
    }

    fn right(&self, what: &str) {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.as_str()), (0, "CHECK-DEPS: OK\n"), "{what}");
    }

    fn wrong(&self, what: &str, says: &[&str]) {
        let ran = self.run();
        assert_eq!(
            (ran.code, ran.out.matches("ERROR:").count()),
            (1, 1),
            "{what}: {}",
            ran.out
        );
        let line = ran.out.lines().find(|l| l.starts_with("ERROR: check-deps: ")).unwrap();
        says.iter()
            .for_each(|s| assert!(line.contains(s), "{what}: {s:?} in {line}"));
        assert!(!ran.out.contains("CHECK-DEPS: OK"), "{what}");
    }

    fn permits(&self, repo: &str, dependency: &str) {
        self.with(repo, dependency);
        self.right(dependency);
        self.with(repo, "");
    }

    fn forbids(&self, repo: &str, dependency: &str, what: &str) {
        self.with(repo, dependency);
        self.wrong(dependency, &[&format!("{repo}/"), what]);
        self.with(repo, "");
    }
}

fn git(repo: &str) -> String {
    format!("{{ git = \"{OURS}/{repo}\" }}")
}

#[test]
fn each_repository_uses_only_those_below_it() {
    let s = Shop::new("deps-direction");
    s.right("a workshop as it should be");
    for (repo, name, to) in [
        ("idl", "libsys", "kernel"),
        ("idl", "again", "idl"),
        ("idl", "tool", "os"),
        ("kernel", "svc", "system"),
        ("kernel", "k2", "kernel"),
        ("kernel", "tool", "os"),
        ("system", "kernel-core", "kernel"),
        ("system", "d", "drivers"),
        ("system", "s", "spec"),
        ("system", "tool", "os"),
        ("drivers", "svc", "system"),
        ("drivers", "w", "workshop"),
    ] {
        s.forbids(repo, &format!("{name} = {}", git(to)), &format!("{to}/{name}"));
    }
    s.forbids(
        "system",
        "d = { git = \"https://git.example.invalid/silica/drivers\" }",
        "drivers/d",
    );
    s.permits(
        "system",
        &format!("libsys2 = {{ package = \"libsys\", git = \"{OURS}/kernel\", rev = \"abc\" }}"),
    );
    s.permits(
        "kernel",
        &format!("idl2 = {{ package = \"idlc\", git = \"{OURS}/idl\", branch = \"main\" }}"),
    );
    s.permits("drivers", &format!("libsys = {{ git = \"{OURS}/kernel.git\" }}"));
    s.permits(
        "drivers",
        "o = { git = \"https://example.invalid/silica/os\" }\nw = \"2\"",
    );
}

#[test]
fn a_dependency_is_judged_by_its_package_and_kind_does_not_matter() {
    let s = Shop::new("deps-kinds");
    s.forbids(
        "system",
        &format!("lib2 = {{ package = \"kernel-core\", git = \"{OURS}/kernel\" }}"),
        "kernel/kernel-core",
    );
    for heading in [
        "[build-dependencies]",
        "[dev-dependencies]",
        "[target.'cfg(unix)'.dependencies]",
    ] {
        s.forbids("system", &format!("{heading}\ntool = {}", git("os")), "os/tool");
    }
    s.forbids(
        "system",
        &format!("tool = {{ git = \"{OURS}/os\", optional = true }}"),
        "os/tool",
    );
    s.forbids(
        "system",
        &format!("tool = {{ git = \"{OURS}/os\", tag = \"v1\" }}"),
        "os/tool",
    );
    for url in [
        "https://github.com/project-silica/os.git",
        "https://github.com/project-silica/os/",
        "https://github.com/Project-Silica/OS",
        "ssh://git@github.com/project-silica/os",
        "http://github.com/project-silica/os",
        "https://www.github.com/project-silica/os",
    ] {
        s.forbids("system", &format!("tool = {{ git = \"{url}\" }}"), "os/tool");
    }
}

#[test]
fn instructions_of_the_processor_are_for_programs_only() {
    let s = Shop::new("deps-accel");
    s.permits("system", "silica-accel = { path = \"../kernel/accel\" }");
    s.permits("drivers", &format!("silica-accel = {}", git("kernel")));
    s.forbids("kernel", "silica-accel = { path = \"accel\" }", "silica-accel");
    s.forbids(
        "kernel",
        "fast = { package = \"silica-accel\", path = \"accel\", optional = true }",
        "silica-accel",
    );
    s.forbids(
        "kernel",
        "[target.'cfg(unix)'.build-dependencies]\nsilica-accel = { path = \"accel\" }",
        "silica-accel",
    );
    for via in ["libsys", "boot"] {
        let manifest = s.0.at(&format!("ws/kernel/{via}/Cargo.toml"));
        let before = fs::read_to_string(&manifest).unwrap();
        krate(
            &s.0,
            &format!("ws/kernel/{via}"),
            via,
            "silica-accel = { path = \"../accel\" }",
        );
        s.wrong(via, &[&format!("kernel/{via}"), "silica-accel"]);
        fs::write(&manifest, before).unwrap();
    }
}

#[test]
fn a_path_is_judged_by_where_it_leads() {
    let s = Shop::new("deps-paths");
    krate(&s.0, "outside", "outside", "");
    s.permits(
        "system",
        "libsys3 = { package = \"libsys\", path = \"../kernel/libsys\" }",
    );
    s.permits("system", "other = { path = \"../idl\" }");
    s.permits("system", "again = { package = \"helper\", path = \"crates/helper\" }");
    s.forbids(
        "system",
        "kc = { package = \"kernel-core\", path = \"../kernel/kernel-core\" }",
        "kernel/kernel-core",
    );
    s.forbids("idl", "libsys = { path = \"../kernel/libsys\" }", "kernel/libsys");
    s.forbids(
        "system",
        &format!("other = {{ path = \"{}\" }}", s.0.path("outside")),
        "other leaves",
    );
    s.forbids("system", "other = { path = \"crates/../../drivers\" }", "drivers/other");
    s.forbids(
        "kernel",
        "[dev-dependencies]\nother = { path = \"../system\" }",
        "system/other",
    );
    symlink(s.0.at("outside"), s.0.at("ws/system/crates/link")).unwrap();
    s.forbids("system", "other = { path = \"crates/link\" }", "other leaves");
}

#[test]
fn every_manifest_is_read_and_one_that_cannot_be_is_named() {
    let s = Shop::new("deps-manifests");
    let kernel = format!("libsys = {}", git("kernel"));
    krate(&s.0, "ws/idl/fuzz", "fuzz", &format!("{kernel}\n[workspace]"));
    s.wrong("a workspace of its own", &["idl/fuzz", "kernel/libsys"]);
    fs::remove_dir_all(s.0.at("ws/idl/fuzz")).unwrap();
    krate(&s.0, "ws/idl/vendor/x", "x", &kernel);
    krate(&s.0, "ws/idl/target/x", "x", &kernel);
    s.right("what is vendored or built is not ours");
    s.with("kernel", "[workspace]\nmembers = [\"libsys\", \"kernel-core\"]");
    let libsys = fs::read_to_string(s.0.at("ws/kernel/libsys/Cargo.toml")).unwrap();
    krate(&s.0, "ws/kernel/libsys", "libsys", &format!("svc = {}", git("system")));
    s.wrong("a member is reported once", &["kernel/libsys", "system/svc"]);
    fs::write(s.0.at("ws/kernel/libsys/Cargo.toml"), libsys).unwrap();
    s.with("kernel", "");
    s.0.write("ws/system/templates/app/Cargo.toml", "name = {{name}}\n");
    let ran = s.run();
    assert!(
        ran.code == 0
            && ran
                .out
                .contains("WARNING: check-deps: system: cannot read templates/app/Cargo.toml"),
        "{}",
        ran.out
    );
    fs::remove_dir_all(s.0.at("ws/system/templates")).unwrap();
    s.0.write("ws/drivers/Cargo.toml", "this is not toml [\n");
    s.wrong("a repository's own", &["drivers: cargo metadata failed"]);
}

#[test]
fn every_violation_is_named() {
    let s = Shop::new("deps-several");
    s.with("idl", &format!("libsys = {}", git("kernel")));
    s.with("system", &format!("tool = {}", git("os")));
    s.with("drivers", "other = { path = \"../system\" }");
    let ran = s.run();
    assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (1, 3), "{}", ran.out);
    for what in ["kernel/libsys", "os/tool", "system/other"] {
        assert!(ran.out.contains(what), "{what} in {}", ran.out);
    }
    let ran = s.0.run(&["check-deps", "bogus"]);
    assert!(
        ran.code == 2 && ran.out.contains("bogus") && !ran.out.contains("CHECK-DEPS: OK"),
        "{}",
        ran.out
    );
}

fn sum(text: &str) -> String {
    let out = Command::new("sh")
        .args(["-c", "printf %s \"$0\" | sha256sum | cut -c1-64", text])
        .output()
        .unwrap();
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

#[test]
fn a_vendored_crate_is_the_published_one() {
    let s = Shop::new("deps-vendored");
    let dir = "ws/system/vendor/dep";
    let (source, manifest, package) = ("pub fn f() {}", "[package]\nname = \"dep\"", sum("dep"));
    let files = format!(
        "\"Cargo.toml\":\"{}\",\"src/lib.rs\":\"{}\"",
        sum(manifest),
        sum(source)
    );
    let registry = "source = \"registry+https://github.com/rust-lang/crates.io-index\"";
    let lock = format!("version = 4\n\n[[package]]\nname = \"dep\"\nversion = \"1.0.0\"\n{registry}\n");
    let lay = |files: &str, package: &str| {
        let _ = fs::remove_dir_all(s.0.at("ws/system/vendor"));
        s.0.write(&format!("{dir}/src/lib.rs"), source);
        s.0.write(&format!("{dir}/Cargo.toml"), manifest);
        s.0.write(
            &format!("{dir}/.cargo-checksum.json"),
            &format!("{{\"files\":{{{files}}}{package}}}"),
        );
        s.0.write(
            "ws/system/Cargo.lock",
            &format!("{lock}checksum = \"{}\"\n", sum("dep")),
        );
    };
    let named = format!(",\"package\":\"{package}\"");
    lay(&files, &named);
    s.right("a published crate");
    s.0.write(&format!("{dir}/src/lib.rs"), "pub fn f() { }");
    s.wrong("an edited file", &["vendor/dep/src/lib.rs is not the published file"]);
    fs::remove_file(s.0.at(&format!("{dir}/src/lib.rs"))).unwrap();
    s.wrong("a missing file", &["vendor/dep/src/lib.rs is not the published file"]);
    lay(&files, &named);
    s.0.write(&format!("{dir}/src/extra.rs"), "x");
    s.wrong("an added file", &["vendor/dep/src/extra.rs is not the published file"]);
    lay("", &named);
    s.wrong(
        "an emptied list",
        &["vendor/dep/src/lib.rs is code in a crate that lists no files"],
    );
    s.0.write(&format!("{dir}/src/lib.rs"), &["//", " a stub\n"].concat());
    s.right("a stub");
    lay(&files, "");
    s.wrong("no package checksum", &["vendor/dep is not a package"]);
    lay(&files, &format!(",\"package\":\"{}\"", sum("other")));
    s.wrong("another package's checksum", &["vendor/dep is not a package"]);
    fs::remove_dir_all(s.0.at("ws/system/vendor")).unwrap();
    s.0.write("ws/system/Cargo.lock", &lock);
    s.wrong(
        "a lock file without a checksum",
        &["Cargo.lock: \"dep\" has no checksum"],
    );
}
