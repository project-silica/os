use crate::workshop::Workshop;
use devtools::files::{entries, name, walk};
use devtools::{Done, Stop, stop};
use std::fs;
use std::path::{Path, PathBuf};

const OURS: [&str; 28] = [
    "os/tools/lib/build.sh",
    "os/host-tools/src/dev/sdk.rs",
    "os/tools/silica-cargo.sh",
    "os/tools/lib/freestanding.sh",
    "os/tools/toolchain.sh",
    "mlibc/tools",
    "mlibc/sysdeps/silica",
    "llvm-project/silica",
    "rust/compiler/rustc_target/src/spec/base/silica.rs",
    "media/.cargo",
    "media/cmake",
    "media/crates",
    "media/patches",
    "gpu/.cargo",
    "gpu/crates",
    "gpu/include",
    "gpu/patches",
    "gpu/src",
    "gpu/tests",
    "gpu/tools",
    "servo/.cargo",
    "servo/cmake",
    "servo/tools",
    "servo/patches",
    "servo/ports/servoshell/silica",
    "servo/components/media/backends/silica",
    "servo/third_party/surfman/src/silica",
    "servo/third_party/ipc-channel/src/platform/silica",
];
const RUST_TARGETS: &str = "rust/compiler/rustc_target/src/spec/targets";
const LIBC: &str = "mlibc/sysdeps/silica";
const STUBS: [&str; 10] = [
    "libm.a",
    "libpthread.a",
    "librt.a",
    "libdl.a",
    "libutil.a",
    "libresolv.a",
    "libssp.a",
    "libssp_nonshared.a",
    "libstdc++.a",
    "crt0.o",
];

type Rule = (&'static str, Vec<PathBuf>, fn(&str) -> bool);

fn any(line: &str, all: &[&str]) -> bool {
    all.iter().any(|one| line.contains(one))
}

fn single_spaced(line: &str) -> String {
    line.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn has_words(line: &str, words: &str) -> bool {
    let part = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
    line.match_indices(words)
        .any(|(at, _)| !part(line[..at].chars().next_back()) && !part(line[at + words.len()..].chars().next()))
}

fn hermit(line: &str) -> bool {
    let bare: String = line.split_whitespace().collect();
    any(&bare, &["\"os\":\"hermit\"", "silica-hosted.json"])
}

fn generic(line: &str) -> bool {
    any(line, &["unknown-none", "generic-gnu"])
}

fn cmake(line: &str) -> bool {
    let line = single_spaced(line);
    ["Generic", "Linux"].iter().any(|system| {
        line.contains(&format!("CMAKE_SYSTEM_NAME={system}"))
            || line.contains(&format!("set(CMAKE_SYSTEM_NAME {system})"))
    })
}

fn macros(line: &str) -> bool {
    let sources = [
        "-D_GNU_SOURCE",
        "-D_DEFAULT_SOURCE",
        "-D_BSD_SOURCE",
        "-D_XOPEN_SOURCE",
        "-D_POSIX_C_SOURCE",
    ];
    any(line, &["-D__linux__", "-D__unix__"]) || any(line, &sources)
}

fn gnu(line: &str) -> bool {
    single_spaced(line).contains("#define _GNU_SOURCE")
}

fn bare_metal(line: &str) -> bool {
    line.contains("COMPILER_RT_BAREMETAL_BUILD")
}

fn ambient(line: &str) -> bool {
    let etc = [
        "hosts",
        "resolv.conf",
        "passwd",
        "group",
        "protocols",
        "services",
        "localtime",
    ];
    let dev = ["urandom", "ptmx", "shm", "tty", "null"];
    let after = |dir: &str, names: &[&str]| {
        line.match_indices(dir)
            .any(|(at, _)| names.iter().any(|n| line[at + dir.len()..].starts_with(n)))
    };
    after("/etc/", &etc) || after("/dev/", &dev) || line.contains("/proc/self")
}

fn fetches(line: &str) -> bool {
    has_words(&single_spaced(line), "git clone") || has_words(line, "curl") || has_words(line, "wget")
}

fn home(line: &str) -> bool {
    line.match_indices("/home/").any(|(at, dir)| {
        let user = &line[at + dir.len()..];
        user.find(|c: char| !(c.is_ascii_alphanumeric() || "._-".contains(c)))
            .is_some_and(|n| n > 0 && user[n..].starts_with('/'))
    })
}

fn rules(root: &Path) -> Vec<Rule> {
    let at = |paths: &[&str]| paths.iter().map(|p| root.join(p)).collect::<Vec<_>>();
    let targets = entries(&root.join(RUST_TARGETS))
        .into_iter()
        .filter(|f| name(f).ends_with("_silica.rs"));
    let ours: Vec<PathBuf> = at(&OURS).into_iter().chain(targets).collect();
    let and = |more: &[&str]| ours.iter().cloned().chain(at(more)).collect::<Vec<_>>();
    let kernel = and(&["kernel/targets"]);
    let toolchain = at(&["os/tools/toolchain.sh", "llvm-project/silica"]);
    let fetchers = at(&["mlibc/tools", "os/tools/toolchain.sh", "gpu/tools", "servo/tools"]);
    vec![
        (
            "hermit target masquerade (\"os\": \"hermit\" / silica-hosted)",
            kernel.clone(),
            hermit,
        ),
        (
            "bare-metal/generic target masquerade (unknown-none-elf / generic-gnu)",
            kernel,
            generic,
        ),
        ("CMake Generic/Linux masquerade", ours.clone(), cmake),
        (
            "another system's macro (-D__linux__ / -D_*_SOURCE)",
            ours.clone(),
            macros,
        ),
        (
            "another system's macro (#define _GNU_SOURCE)",
            [toolchain.clone(), at(&["mlibc/tools", LIBC])].concat(),
            gnu,
        ),
        (
            "baremetal compiler-rt workaround (COMPILER_RT_BAREMETAL_BUILD)",
            toolchain,
            bare_metal,
        ),
        (
            "ambient Linux/Unix path in Silica sysdeps/toolchain",
            at(&[LIBC, "llvm-project/silica"]),
            ambient,
        ),
        ("build-time network fetch (git clone / curl / wget)", fetchers, fetches),
        (
            "hardcoded home directory",
            and(&["os/tools", "os/host-tools/src/dev"]),
            home,
        ),
    ]
}

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        return stop(format!("unknown argument: {arg}"));
    }
    let root = Workshop::find()?.root.clone();
    let mut bad: Vec<String> = Vec::new();
    for (label, places, wrong) in rules(&root) {
        let mut hits = Vec::new();
        for place in places {
            walk(&fs::canonicalize(&place).unwrap_or(place), &|_| true, &mut |file| {
                let text = fs::read(file).unwrap_or_default();
                let text = String::from_utf8_lossy(&text);
                let found = (1..).zip(text.lines()).filter(|(_, l)| wrong(l));
                hits.extend(found.map(|(n, l)| format!("{}:{n}:{l}", file.display())));
            });
        }
        if !hits.is_empty() {
            hits.dedup();
            bad.push(format!("{label}:\n{}", hits.join("\n")));
        }
    }
    let headers = root.join(LIBC).join("include");
    let mut borrowed = Vec::new();
    walk(&headers, &|_| true, &mut |file| {
        if let Ok(to) = fs::read_link(file) {
            borrowed.push(format!("{} -> {}", file.display(), to.display()));
        }
    });
    if !borrowed.is_empty() {
        bad.push(format!(
            "the C library's headers are another system's:\n{}",
            borrowed.join("\n")
        ));
    }
    for sysroot in entries(&root.join("target"))
        .into_iter()
        .filter(|d| name(d).starts_with("sysroot-"))
    {
        let stubs = STUBS.iter().map(|s| sysroot.join("lib").join(s)).filter(|s| s.exists());
        bad.extend(stubs.map(|s| format!("forbidden dummy stub archive present in {}", s.display())));
    }
    let profiles = entries(&root.join("kernel/targets"))
        .into_iter()
        .filter(|f| f.extension().is_some_and(|e| e == "json"));
    bad.extend(profiles.map(|f| format!("target profile outside the compiler: {}", f.display())));
    if bad.is_empty() {
        println!("target-purity: ok");
        return Ok(());
    }
    bad.iter().for_each(|b| println!("ERROR: target-purity: {b}"));
    Err(Stop::Failed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_rule_knows_what_it_forbids() {
        type Case = (fn(&str) -> bool, &'static [&'static str], &'static [&'static str]);
        let cases: [Case; 9] = [
            (
                hermit,
                &["\"os\" :  \"hermit\"", "x silica-hosted.json"],
                &["\"os\": \"silica\"", "silica-hosted"],
            ),
            (
                generic,
                &["amd64-unknown-none", "x-generic-gnu"],
                &["projectsilica-silica"],
            ),
            (
                cmake,
                &["-DCMAKE_SYSTEM_NAME=Linux", "set(CMAKE_SYSTEM_NAME   Generic)"],
                &["CMAKE_SYSTEM_NAME=Silica"],
            ),
            (
                macros,
                &["-D__linux__=1", "-D_POSIX_C_SOURCE=2"],
                &["-DX_SOURCE", "_GNU_SOURCE"],
            ),
            (gnu, &["#define   _GNU_SOURCE"], &["#ifdef _GNU_SOURCE"]),
            (bare_metal, &["-DCOMPILER_RT_BAREMETAL_BUILD=ON"], &["COMPILER_RT"]),
            (
                ambient,
                &["open(\"/etc/hosts\")", "/dev/null", "/proc/self/maps"],
                &["/etc/x", "/dev/x hosts"],
            ),
            (
                fetches,
                &["git  clone x", "(curl -f)", "wget"],
                &["libcurl", "curl_easy", "git cloned"],
            ),
            (
                home,
                &[concat!("/home", "/a.b-c/x")],
                &["/home/", "/home/$USER/x", "/home/a"],
            ),
        ];
        for (rule, wrong, right) in cases {
            wrong.iter().for_each(|l| assert!(rule(l), "{l}"));
            right.iter().for_each(|l| assert!(!rule(l), "{l}"));
        }
    }
}
