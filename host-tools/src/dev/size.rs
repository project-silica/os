use crate::elf::{Section, sections, symbols};
use crate::shell;
use crate::workshop::Workshop;
use devtools::files::walk;
use devtools::{Done, Stop, stop};
use std::fs;
use std::path::Path;
use std::process::Stdio;

const CODE: [&str; 2] = [".text", ".rodata"];
const DATA: [&str; 2] = [".data", ".bss"];
const FAST: &str = ".text.fast";
const MIB: u64 = 1 << 20;

struct Look {
    milestone: u32,
    good: bool,
}

impl Look {
    fn bad(&mut self, what: &str) {
        println!("ERROR: size: {what}");
        self.good = false;
    }

    fn missing(&mut self, what: &str, from: u32) {
        if self.milestone >= from {
            self.bad(&format!("{what}: artifact missing (required from M{from})"));
        } else {
            println!("SKIP: size: {what}: not built yet (required from M{from})");
        }
    }

    fn check(&mut self, what: &str, size: u64, limit: u64, unit: &str) {
        if size <= limit {
            println!("size: {what}: {size}/{limit}{unit}");
        } else {
            self.bad(&format!("{what}: {size} over budget {limit}{unit}"));
        }
    }

    fn kernel(&mut self, artifacts: &Path, arch: &str) {
        let places = ["production/kernel.elf", "kernel.elf"].map(|f| artifacts.join(arch).join(f));
        let Some(file) = places.iter().find(|f| f.is_file()) else {
            if arch == "amd64" {
                self.missing("kernel image (amd64)", 1);
            }
            return;
        };
        let elf = fs::read(file).unwrap_or_default();
        let Some(parts) = sections(&elf) else {
            return self.bad(&format!("kernel image ({arch}): cannot read {}", file.display()));
        };
        let what = format!("kernel text+rodata ({arch})");
        self.check(&what, sum(&parts, &CODE), 256 << 10, " bytes");
        self.check(&format!("kernel data+bss ({arch})"), sum(&parts, &DATA), MIB, " bytes");
        if arch == "amd64" {
            match sum(&parts, &[FAST]) {
                0 => self.missing("IPC fast path section .text.fast", 2),
                fast => {
                    let what = "IPC fast path + context switch + syscall entry";
                    self.check(what, fast, 32 << 10, " bytes");
                }
            }
        }
        match symbols(&elf, &parts) {
            None => self.bad(&format!("kernel heap: the {arch} kernel has no symbols to look at")),
            Some(symbols) if symbols.iter().any(|s| allocates(s)) => {
                self.bad(&format!(
                    "kernel heap: the {arch} kernel links an allocator (ceiling 0)"
                ));
            }
            Some(_) => {}
        }
    }

    fn file(&mut self, what: &str, file: &Path, limit: u64, from: u32) {
        match fs::metadata(file) {
            Ok(file) if file.is_file() => self.check(what, file.len(), limit, " bytes"),
            _ => self.missing(what, from),
        }
    }

    fn server_image(&mut self, files: &Path) {
        let Ok(text) = fs::read_to_string(files) else {
            return self.missing("minimal server image", 4);
        };
        match text.trim().parse() {
            Ok(size) => self.check("minimal server image (its files)", size, 16 * MIB, " bytes"),
            Err(_) => self.bad(&format!("minimal server image: no size in {}", files.display())),
        }
    }

    fn source(&mut self, kernel: &Path) {
        let mut text = String::new();
        for dir in ["abi/src", "kernel-core/src"] {
            walk(&kernel.join(dir), &|_| true, &mut |f| {
                if f.extension().is_some_and(|e| e == "rs") {
                    text.push_str(&String::from_utf8_lossy(&fs::read(f).unwrap_or_default()));
                    text.push('\n');
                }
            });
        }
        self.check("syscalls", variants(&text, "Syscall"), 32, "");
        self.check("kernel object types", variants(&text, "ObjectType"), 10, "");
        let mut heap = Vec::new();
        for dir in ["abi/src", "formats/src", "kernel-core/src", "kernel/src", "kernel/arch"] {
            walk(&kernel.join(dir), &|name| name != "tests", &mut |f| {
                let text = fs::read(f).unwrap_or_default();
                if String::from_utf8_lossy(&text).lines().any(uses_heap) {
                    heap.push(f.display().to_string());
                }
            });
        }
        if heap.is_empty() {
            println!("size: kernel heap allocations: 0/0");
        } else {
            heap.truncate(3);
            let heap = heap.join(" ");
            self.bad(&format!("kernel heap: allocation in kernel source: {heap} (ceiling 0)"));
        }
    }
}

fn sum(parts: &[Section], names: &[&str]) -> u64 {
    let named = |s: &&Section| names.iter().any(|n| s.name.starts_with(n));
    parts.iter().filter(named).map(|s| s.size).sum()
}

fn allocates(symbol: &str) -> bool {
    let ends = ["__rust_alloc", "__rust_alloc_zeroed", "__rust_realloc"];
    ends.iter().any(|e| symbol.ends_with(e)) || symbol.contains("__rg_alloc")
}

fn uses_heap(line: &str) -> bool {
    let word = |c: char| c.is_alphanumeric() || c == '_';
    let apart = |(at, _): (usize, _)| !line[..at].ends_with(word);
    ["extern crate alloc", "global_allocator"]
        .iter()
        .any(|w| line.contains(w))
        || line.match_indices("alloc::").any(apart)
}

fn blank(c: char) -> bool {
    c == ' ' || c == '\t'
}

fn opens(line: &str, name: &str) -> bool {
    line.split("enum").skip(1).any(|rest| {
        let named = rest.trim_start_matches(blank);
        let after = named.strip_prefix(name).filter(|_| named.len() < rest.len());
        after.is_some_and(|a| a.trim_start_matches(blank).starts_with('{'))
    })
}

fn is_variant(line: &str) -> bool {
    let line = line.trim_start_matches(blank);
    let rest = line.trim_start_matches(|c: char| c.is_ascii_alphanumeric() || c == '_');
    let next = rest.trim_start_matches(blank).chars().next();
    line.starts_with(|c: char| c.is_ascii_uppercase()) && next.is_none_or(|c| ",=({".contains(c))
}

fn variants(text: &str, name: &str) -> u64 {
    let (mut count, mut depth, mut inside) = (0, 0, false);
    for line in text.lines() {
        if opens(line, name) {
            (inside, depth) = (true, 0);
        }
        if !inside {
            continue;
        }
        count += u64::from(depth == 1 && is_variant(line));
        let (open, close) = (line.matches('{').count(), line.matches('}').count());
        depth += open as i64 - close as i64;
        inside = depth > 0 || open + close == 0;
    }
    count
}

pub fn run(args: &[String]) -> Done {
    if let Some(arg) = args.first() {
        return stop(format!("unknown argument: {arg}"));
    }
    let workshop = Workshop::find()?;
    let mut look = Look {
        milestone: workshop.milestone()?,
        good: true,
    };
    let builds = workshop.root.join("system/Cargo.toml").is_file();
    if builds {
        shell::contain(&workshop, "size", args)?;
    }
    let out = workshop.out()?;
    if builds {
        let log = out.dir.join("size.server-image.log");
        let mut build = shell::call(&workshop, "size", "");
        let built = build
            .args(["build_server_image", "amd64"])
            .arg(&log)
            .stdout(Stdio::null())
            .status();
        if !built.is_ok_and(|s| s.success()) {
            look.bad(&format!(
                "minimal server image: the build failed (log: {})",
                log.display()
            ));
        }
    }
    let artifacts = workshop.cache(&out, "kernel").join("artifacts");
    for arch in ["amd64", "aarch64", "riscv64"] {
        look.kernel(&artifacts, arch);
    }
    let images = artifacts.join("amd64");
    let what = "kernel + core servers resident text";
    look.file(what, &images.join("core-text.bin"), 2 * MIB, 5);
    look.server_image(&images.join("server.img.files"));
    look.file("desktop image", &images.join("desktop.img"), 128 * MIB, 6);
    let kernel = workshop.root.join("kernel");
    if kernel.is_dir() {
        look.source(&kernel);
    }
    println!("SIZE: {}", if look.good { "PASS" } else { "FAIL" });
    if look.good { Ok(()) } else { Err(Stop::Failed) }
}
