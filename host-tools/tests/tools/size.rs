use crate::bench::{Bench, Ran, sum};
use std::fs;
use std::os::unix::fs::symlink;
use std::process::Command;

const LIB: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/lib");
const ELF: &str = "kernel.elf";
const SYSCALLS: &str = "ws/kernel/kernel-core/src/syscall.rs";
const OBJECTS: &str = "ws/kernel/kernel-core/src/object.rs";

struct Shop {
    b: Bench,
    art: String,
}

fn run(program: &str, args: &[&str]) {
    let out = Command::new(program).args(args).output().unwrap();
    let said = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "{program} {args:?}: {said}");
}

fn enum_of(name: &str, count: usize) -> String {
    let mut text = format!("pub enum {name} {{\n");
    for i in 0..count {
        let line = match i % 4 {
            0 => format!("    V{i},\n"),
            1 => format!("    V{i} = {i},\n"),
            2 => format!("    V{i} {{ a: u32, b: u32 }},\n"),
            _ => format!("    V{i} = {{\n        Zero\n    }},\n"),
        };
        text.push_str(&line);
    }
    text + "}\npub enum Other {\n    A,\n    B,\n}\n"
}

impl Shop {
    fn new(name: &str, milestone: u32) -> Shop {
        let b = Bench::new(name);
        b.write("kernel", &b.path("ws/kernel"));
        let kernel = fs::read(b.at("kernel")).unwrap();
        let art = format!("ws/target/cache/kernel-{}/artifacts/amd64", &sum(&kernel)[..16]);
        let shop = Shop { b, art };
        shop.milestone(milestone);
        for file in ["kernel-core/src/lib.rs", "kernel/src/main.rs", "kernel/arch/amd64/a.rs"] {
            shop.b.write(&format!("ws/kernel/{file}"), "let x = 1;\n");
        }
        shop.b.write(SYSCALLS, &enum_of("Syscall", 10));
        shop.b.write(OBJECTS, &enum_of("ObjectType", 5));
        shop
    }

    fn good(name: &str, milestone: u32) -> Shop {
        let shop = Shop::new(name, milestone);
        shop.elf(100_000, 100_000, 20_000);
        shop
    }

    fn milestone(&self, milestone: u32) {
        self.b.write("ws/MILESTONE", &format!("{milestone}\n"));
    }

    fn made(&self, file: &str) -> String {
        format!("{}/{file}", self.art)
    }

    fn elf(&self, text: usize, rodata: usize, fast: usize) {
        self.b
            .write("k.s", &format!(".text\n.globl start\nstart:\n.space {text}\n"));
        fs::create_dir_all(self.b.at(&self.art)).unwrap();
        run("as", &["--64", "-o", &self.b.path("k.o"), &self.b.path("k.s")]);
        self.objcopy(&["--remove-section", ".data", "--remove-section", ".bss"], "k.o");
        self.section(".rodata", rodata, "readonly,data");
        self.section(FAST, fast, "readonly,code");
    }

    fn objcopy(&self, args: &[&str], from: &str) {
        let (from, to) = (self.b.path(from), self.b.path(&self.made(ELF)));
        run("objcopy", &[args, &[&from, &to]].concat());
    }

    fn section(&self, name: &str, size: usize, flags: &str) {
        if size == 0 {
            return;
        }
        self.b.write("part", &"\0".repeat(size));
        let add = format!("{name}={}", self.b.path("part"));
        let flags = format!("{name}=alloc,load,{flags}");
        let args = [
            "--remove-section",
            name,
            "--add-section",
            &add,
            "--set-section-flags",
            &flags,
        ];
        self.objcopy(&args, &self.made(ELF));
    }

    fn image(&self, file: &str, size: u64) {
        if file == "server.img" {
            self.b.write(&self.made("server.img.files"), &format!("{size}\n"));
        } else {
            let to = self.b.at(&self.made(file));
            fs::File::create(to).unwrap().set_len(size).unwrap();
        }
    }

    fn no_image(&self, file: &str) {
        let file = if file == "server.img" { "server.img.files" } else { file };
        fs::remove_file(self.b.at(&self.made(file))).unwrap();
    }

    fn run(&self) -> Ran {
        self.b.run(&["size"])
    }

    fn right(&self, says: &[&str]) {
        let ran = self.run();
        assert_eq!((ran.code, ran.out.matches("ERROR").count()), (0, 0), "{}", ran.out);
        assert!(ran.out.ends_with("\nSIZE: PASS\n"), "{}", ran.out);
        for line in says {
            assert!(ran.out.lines().any(|l| l == *line), "{line:?} in {}", ran.out);
        }
    }

    fn wrong(&self, says: &[&str]) {
        let ran = self.run();
        let errors: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("ERROR")).collect();
        assert_eq!((ran.code, errors.as_slice()), (1, says), "{}", ran.out);
        assert!(ran.out.ends_with("\nSIZE: FAIL\n"), "{}", ran.out);
    }
}

const FAST: &str = ".text.fast";

#[test]
fn what_is_not_built_yet_is_skipped_until_its_milestone() {
    let shop = Shop::new("size-nothing", 0);
    let ran = shop.run();
    let want = "SKIP: size: kernel image (amd64): not built yet (required from M1)
SKIP: size: kernel + core servers resident text: not built yet (required from M5)
SKIP: size: minimal server image: not built yet (required from M4)
SKIP: size: desktop image: not built yet (required from M6)
size: syscalls: 10/32
size: kernel object types: 5/10
size: kernel heap allocations: 0/0
SIZE: PASS
";
    assert_eq!((ran.code, ran.out.as_str()), (0, want));
    shop.milestone(1);
    shop.wrong(&["ERROR: size: kernel image (amd64): artifact missing (required from M1)"]);
    shop.elf(100_000, 100_000, 0);
    shop.right(&["SKIP: size: IPC fast path section .text.fast: not built yet (required from M2)"]);
    shop.milestone(2);
    shop.wrong(&["ERROR: size: IPC fast path section .text.fast: artifact missing (required from M2)"]);
}

#[test]
fn the_kernel_fits_or_is_refused_at_any_milestone() {
    let shop = Shop::new("size-kernel", 1);
    shop.elf(131_072, 131_072, 0);
    shop.right(&[
        "size: kernel text+rodata (amd64): 262144/262144 bytes",
        "size: kernel data+bss (amd64): 0/1048576 bytes",
    ]);
    shop.section(".rodata", 131_073, "readonly,data");
    let over = "ERROR: size: kernel text+rodata (amd64): 262145 over budget 262144 bytes";
    shop.wrong(&[over]);
    shop.milestone(0);
    shop.wrong(&[over]);
    shop.elf(262_144, 0, 0);
    shop.section(".data", 100_000, "data");
    shop.right(&["size: kernel data+bss (amd64): 100000/1048576 bytes"]);
    shop.section(".data", 1_048_577, "data");
    shop.wrong(&["ERROR: size: kernel data+bss (amd64): 1048577 over budget 1048576 bytes"]);
}

#[test]
fn the_production_kernel_and_every_other_architecture_are_measured() {
    let shop = Shop::good("size-kernels", 1);
    let other = shop.b.at(&shop.art.replace("/amd64", "/aarch64"));
    fs::create_dir_all(&other).unwrap();
    fs::copy(shop.b.at(&shop.made(ELF)), other.join(ELF)).unwrap();
    shop.right(&["size: kernel text+rodata (aarch64): 220000/262144 bytes"]);
    let production = shop.b.at(&shop.made("production"));
    fs::create_dir_all(&production).unwrap();
    fs::rename(shop.b.at(&shop.made(ELF)), production.join(ELF)).unwrap();
    shop.elf(300_000, 0, 0);
    shop.right(&["size: kernel text+rodata (amd64): 220000/262144 bytes"]);
    fs::copy(shop.b.at(&shop.made(ELF)), other.join(ELF)).unwrap();
    shop.wrong(&["ERROR: size: kernel text+rodata (aarch64): 300000 over budget 262144 bytes"]);
}

#[test]
fn the_fast_path_fits_or_is_refused_at_any_milestone() {
    let shop = Shop::new("size-fast", 2);
    shop.elf(1000, 1000, 32_768);
    shop.right(&["size: IPC fast path + context switch + syscall entry: 32768/32768 bytes"]);
    shop.section(FAST, 32_769, "readonly,code");
    let over = "ERROR: size: IPC fast path + context switch + syscall entry: 32769 over budget 32768 bytes";
    shop.wrong(&[over]);
    shop.milestone(1);
    shop.wrong(&[over]);
}

#[test]
fn a_kernel_with_an_allocator_is_refused() {
    let shop = Shop::good("size-allocator", 1);
    for symbol in [
        "__rust_alloc",
        "_RNvCs1_7___rustc12___rust_realloc",
        "__rg_alloc_zeroed",
    ] {
        shop.elf(1000, 1000, 0);
        let add = format!("{symbol}=.text:0,global,function");
        shop.objcopy(&["--add-symbol", &add], &shop.made(ELF));
        shop.wrong(&["ERROR: size: kernel heap: the amd64 kernel links an allocator (ceiling 0)"]);
    }
    shop.elf(1000, 1000, 0);
    let add = "__rust_alloc_error_handler=.text:0,global,function";
    shop.objcopy(&["--add-symbol", add], &shop.made(ELF));
    shop.right(&[]);
}

#[test]
fn a_kernel_that_cannot_be_measured_is_refused() {
    let shop = Shop::good("size-unread", 1);
    let elf = shop.b.at(&shop.made(ELF));
    let whole = fs::read(&elf).unwrap();
    let cannot = format!("ERROR: size: kernel image (amd64): cannot read {}", elf.display());
    for part in [&whole[..0], &whole[..40], &whole[..whole.len() - 100], &[b'x'; 5000]] {
        fs::write(&elf, part).unwrap();
        shop.wrong(&[&cannot]);
    }
    fs::write(&elf, whole).unwrap();
    shop.objcopy(&["--strip-all"], &shop.made(ELF));
    shop.wrong(&["ERROR: size: kernel heap: the amd64 kernel has no symbols to look at"]);
}

#[test]
fn an_image_is_skipped_required_and_held_to_its_size() {
    let shop = Shop::good("size-images", 1);
    let images = [
        (
            "core-text.bin",
            2_097_152,
            5,
            ["kernel + core servers resident text"; 2],
        ),
        (
            "server.img",
            16_777_216,
            4,
            ["minimal server image", "minimal server image (its files)"],
        ),
        ("desktop.img", 134_217_728, 6, ["desktop image"; 2]),
    ];
    for (file, limit, from, [name, measured]) in images {
        images.iter().for_each(|(other, ..)| shop.image(other, 1000));
        shop.no_image(file);
        shop.milestone(from - 1);
        shop.right(&[&format!("SKIP: size: {name}: not built yet (required from M{from})")]);
        shop.milestone(from);
        shop.wrong(&[&format!(
            "ERROR: size: {name}: artifact missing (required from M{from})"
        )]);
        shop.image(file, limit);
        shop.right(&[&format!("size: {measured}: {limit}/{limit} bytes")]);
        shop.image(file, limit + 1);
        let over = format!("ERROR: size: {measured}: {} over budget {limit} bytes", limit + 1);
        shop.wrong(&[&over]);
        shop.milestone(from - 1);
        shop.wrong(&[&over]);
    }
    images.iter().for_each(|(file, limit, ..)| shop.image(file, *limit));
    shop.milestone(9);
    shop.right(&[]);
    assert!(!shop.run().out.contains("SKIP"));
    let files = shop.made("server.img.files");
    shop.b.write(&files, "none\n");
    shop.wrong(&[&format!(
        "ERROR: size: minimal server image: no size in {}",
        shop.b.path(&files)
    )]);
}

#[test]
fn the_interface_stays_within_its_ceilings() {
    let shop = Shop::good("size-interface", 1);
    let cases = [
        (SYSCALLS, "Syscall", "syscalls", 32),
        (OBJECTS, "ObjectType", "kernel object types", 10),
    ];
    for (file, name, what, limit) in cases {
        shop.b.write(file, &enum_of(name, limit));
        shop.right(&[&format!("size: {what}: {limit}/{limit}")]);
        shop.b.write(file, &enum_of(name, limit + 1));
        shop.wrong(&[&format!("ERROR: size: {what}: {} over budget {limit}", limit + 1)]);
        shop.b.write(file, &enum_of(name, 1));
    }
    shop.b.write("ws/kernel/abi/src/lib.rs", &enum_of("Syscall", 30));
    shop.right(&["size: syscalls: 31/32"]);
}

#[test]
fn the_kernel_source_allocates_nowhere_but_in_its_tests() {
    let shop = Shop::good("size-heap", 1);
    let files = [
        "abi/src/a.rs",
        "formats/src/a.rs",
        "kernel/arch/amd64/a.rs",
        "kernel/src/main.rs",
    ];
    let refused = |files: &[&str]| {
        let files: Vec<String> = files.iter().map(|f| shop.b.path(&format!("ws/kernel/{f}"))).collect();
        let files = files.join(" ");
        shop.wrong(&[&format!(
            "ERROR: size: kernel heap: allocation in kernel source: {files} (ceiling 0)"
        )]);
    };
    let write = |file: &str, text: &str| shop.b.write(&format!("ws/kernel/{file}"), text);
    for text in [
        "extern crate alloc;",
        "#[global_allocator]",
        "let v = alloc::vec::Vec::new();",
        "use core::alloc::Layout;",
    ] {
        for file in files {
            write(file, text);
            refused(&[file]);
            write(file, "let x = my_alloc::take();\n");
        }
    }
    shop.right(&["size: kernel heap allocations: 0/0"]);
    write("kernel-core/src/tests/h.rs", "extern crate alloc;\n");
    shop.right(&["size: kernel heap allocations: 0/0"]);
    files.iter().for_each(|f| write(f, "extern crate alloc;\n"));
    refused(&[files[0], files[1], files[3]]);
}

#[test]
fn a_workshop_below_a_directory_called_tests_is_no_test() {
    let mut b = Bench::new("size-below-tests");
    b.env.push(("SILICA_WS".into(), b.path("tests/ws")));
    let file = "tests/ws/kernel/kernel/src/main.rs";
    b.write(file, "extern crate alloc;\n");
    let ran = b.run(&["size"]);
    let want = format!("allocation in kernel source: {} (ceiling 0)\n", b.path(file));
    assert_eq!((ran.code, ran.out.contains(&want)), (1, true), "{}", ran.out);
}

#[test]
fn a_kernel_without_sources_has_nothing_to_count() {
    let shop = Shop::good("size-no-source", 1);
    fs::remove_dir_all(shop.b.at("ws/kernel")).unwrap();
    assert!(!shop.run().out.contains("syscalls"));
    fs::create_dir_all(shop.b.at("ws/kernel/kernel")).unwrap();
    shop.b.write("stray.rs", "extern crate alloc;\n");
    shop.right(&["size: syscalls: 0/32", "size: kernel heap allocations: 0/0"]);
}

#[test]
fn everything_wrong_is_said_at_once() {
    let shop = Shop::new("size-several", 1);
    shop.elf(200_000, 100_000, 0);
    let add = "__rust_alloc=.text:0,global,function";
    shop.objcopy(&["--add-symbol", add], &shop.made(ELF));
    shop.b.write(SYSCALLS, &enum_of("Syscall", 40));
    shop.wrong(&[
        "ERROR: size: kernel text+rodata (amd64): 300000 over budget 262144 bytes",
        "ERROR: size: kernel heap: the amd64 kernel links an allocator (ceiling 0)",
        "ERROR: size: syscalls: 40 over budget 32",
    ]);
}

#[test]
fn it_changes_nothing_and_takes_no_arguments() {
    let shop = Shop::good("size-again", 1);
    let first = shop.run().out;
    let files = || {
        let mut list = Command::new("find");
        let list = list.arg(shop.b.at("ws")).args(["-type", "f", "-printf", "%p %s %T@\n"]);
        String::from_utf8(list.output().unwrap().stdout).unwrap()
    };
    let before = files();
    assert_eq!(shop.run().out, first);
    assert_eq!(files(), before);
    let ran = shop.b.run(&["size", "--bogus"]);
    let want = "ERROR: size: unknown argument: --bogus\n";
    assert_eq!((ran.code, ran.out.as_str()), (2, want));
}

fn with_a_build(name: &str, build: &str) -> Shop {
    let shop = Shop::good(name, 1);
    let lib = shop.b.at("ws/os/tools/lib");
    fs::create_dir_all(&lib).unwrap();
    symlink(format!("{LIB}/common.sh"), lib.join("common.sh")).unwrap();
    shop.b.write("ws/os/tools/lib/build.sh", build);
    shop.b.write("ws/system/Cargo.toml", "");
    shop
}

#[test]
fn the_server_image_is_built_before_it_is_measured() {
    let build = r#"build_server_image() {
  echo "$TOOL_NAME: $*" >"$2"; echo not for people
  [ ! -e "$WS/broken" ] || return 1
  echo 4242 >"$(cache_of kernel)/artifacts/$1/server.img.files"
}
"#;
    let mut shop = with_a_build("size-build", build);
    shop.b.env.push(("SILICA_CONTAINED".into(), "1".into()));
    shop.right(&["size: minimal server image (its files): 4242/16777216 bytes"]);
    assert!(!shop.run().out.contains("not for people"));
    let log = "ws/target/size.server-image.log";
    let said = fs::read_to_string(shop.b.at(log)).unwrap();
    assert_eq!(said, format!("size: amd64 {}\n", shop.b.path(log)));
    shop.b.write("ws/broken", "");
    shop.wrong(&[&format!(
        "ERROR: size: minimal server image: the build failed (log: {})",
        shop.b.path(log)
    )]);
}

#[test]
fn it_builds_in_a_memory_scope_of_its_own() {
    let mut shop = with_a_build("size-scope", "build_server_image() { :; }\n");
    let path = format!("{}:{}", shop.b.path("bin"), std::env::var("PATH").unwrap());
    shop.b.env.push(("PATH".into(), path));
    shop.b.script("bin/systemctl", "");
    let scoped = shop.b.path("scoped");
    let scope =
        format!("echo \"$SILICA_CONTAINED $*\" >>'{scoped}'\nwhile [ \"$1\" != -- ]; do shift; done\nshift; \"$@\"\n");
    shop.b.script("bin/systemd-run", &scope);
    let dev = concat!("exec '", env!("CARGO_BIN_EXE_dev"), "' size \"$@\"\n");
    shop.b.script("ws/os/tools/size.sh", dev);
    shop.right(&[]);
    assert_eq!(shop.run().out.matches("SIZE: PASS").count(), 1);
    let scopes = fs::read_to_string(scoped).unwrap();
    assert_eq!(scopes.lines().count(), 2);
    for part in ["1 --user --scope ", " --unit=silica-size-", " MemoryMax="] {
        assert!(scopes.lines().all(|l| l.contains(part)), "{part} in {scopes}");
    }
}
