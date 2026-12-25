mod common;

use common::{Bench, Ran};
use std::fs;
use std::process::Command;

const PROGRAM: &str = r#"#![no_std]
#![no_main]
#[panic_handler]
fn on_panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}
#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn known_leaf(x: u64) -> u64 {
    core::hint::black_box(x) + 1
}
#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn known_caller(x: u64) -> u64 {
    known_leaf(x)
}
#[unsafe(no_mangle)]
pub extern "C" fn _start() -> ! {
    let _ = known_caller(3);
    loop {}
}
"#;
const LEAF_LINE: u32 = 11;
const CALL_LINE: u32 = 17;

fn ask(program: &str, args: &[&str]) -> String {
    let out = Command::new(program).args(args).output().unwrap();
    assert!(
        out.status.success(),
        "{program}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap()
}

fn build(b: &Bench, name: &str, extra: &[&str]) -> String {
    b.write("prog.rs", PROGRAM);
    let (source, elf) = (b.path("prog.rs"), b.path(name));
    let base = [
        "--edition=2024",
        "-g",
        "-Copt-level=0",
        "-Cpanic=abort",
        "-Crelocation-model=static",
        "-Clink-arg=-nostartfiles",
        "-Clink-arg=-static",
        "-Clink-arg=-no-pie",
    ];
    ask("rustc", &[&base[..], extra, &[&source, "-o", &elf]].concat());
    elf
}

fn high(b: &Bench) -> String {
    build(
        b,
        "high.elf",
        &["-Ccode-model=kernel", "-Clink-arg=-Wl,--image-base=0xffffffff80000000"],
    )
}

fn symbol(elf: &str, name: &str) -> u64 {
    let table = ask("nm", &[elf]);
    let line = table.lines().find(|l| l.ends_with(&format!(" {name}"))).unwrap();
    u64::from_str_radix(line.split(' ').next().unwrap(), 16).unwrap()
}

fn after_the_call(elf: &str) -> u64 {
    let code = ask(
        "objdump",
        &["-d", "--no-show-raw-insn", "--disassemble=known_caller", elf],
    );
    let mut lines = code
        .lines()
        .skip_while(|l| !(l.contains("call") && l.contains("<known_leaf>")));
    let next = lines.nth(1).unwrap().trim();
    u64::from_str_radix(next.split(':').next().unwrap(), 16).unwrap()
}

fn right(ran: &Ran) {
    assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (0, 0), "{}", ran.out);
}

fn refused(ran: &Ran) {
    assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (2, 1), "{}", ran.out);
}

fn decoded(out: &str) -> Vec<&str> {
    out.lines()
        .filter(|l| l.starts_with("    ") && l.contains(" at "))
        .collect()
}

#[test]
fn addresses_decode_to_function_and_line() {
    let mut b = Bench::new("symbolize-addresses");
    let (high, low) = (high(&b), build(&b, "low.elf", &[]));
    let (leaf, caller, low_leaf) = (
        symbol(&high, "known_leaf"),
        symbol(&high, "known_caller"),
        symbol(&low, "known_leaf"),
    );
    for tool in [None, Some("addr2line")] {
        b.env = tool
            .map(|t| ("SILICA_ADDR2LINE".to_string(), t.to_string()))
            .into_iter()
            .collect();
        let ran = b.run(&["symbolize", "--elf", &high, "--addr", &format!("{leaf:#x}")]);
        right(&ran);
        assert!(ran.out.starts_with(&format!("{leaf:#x} known_leaf at ")), "{}", ran.out);
        assert!(
            ran.out.ends_with(&format!("prog.rs:{LEAF_LINE}\n")) && ran.out.lines().count() == 1,
            "{}",
            ran.out
        );

        let ran = b.run(&[
            "symbolize",
            "--elf",
            &high,
            "--addr",
            &format!("{:#x}", leaf + 4),
            &format!("{caller:x}"),
        ]);
        right(&ran);
        assert!(
            ran.out.contains("known_leaf at ") && ran.out.contains(&format!("{caller:x} known_caller at ")),
            "{}",
            ran.out
        );

        let ran = b.run(&[
            "symbolize",
            "--elf",
            &high,
            "--addr",
            "0xffffffffdead0000",
            &format!("{leaf:#x}"),
            "0x10",
        ]);
        assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (1, 2), "{}", ran.out);
        assert!(
            ran.out.contains("symbolize: 0xffffffffdead0000: ") && ran.out.contains("known_leaf at "),
            "{}",
            ran.out
        );

        let ran = b.run(&["symbolize", "--elf", &low, "--addr", &format!("{low_leaf:#x}")]);
        right(&ran);
        let moved = format!("{:#x}", low_leaf + 0x1000);
        let ran = b.run(&["symbolize", "--elf", &low, "--bias", "0x1000", "--addr", &moved]);
        right(&ran);
        assert!(ran.out.starts_with(&format!("{moved} known_leaf at ")), "{}", ran.out);
    }
}

#[test]
fn a_log_is_kept_and_each_code_address_is_decoded_under_its_line() {
    let b = Bench::new("symbolize-log");
    let elf = high(&b);
    let (leaf, caller, back) = (
        symbol(&elf, "known_leaf"),
        symbol(&elf, "known_caller"),
        after_the_call(&elf),
    );
    let inside = caller + 4;
    let log = format!(
        "BOOT start\nkernel panic: assertion failed at kernel/src/x.rs:10:5\n\
         rip={leaf:#x} rsp=0xffff800000001000 rflags=0x00000246 code=0x10\nbacktrace:\n\
         #0 {leaf:#x}\n#1 {back:#x}\n#2: {inside:x}\n  frame 0x1 is not an address and neither is 0x0\n\
         no addresses on this line\n"
    );
    b.write("serial.log", &log);
    let ran = b.run(&["symbolize", "--elf", &elf, "serial.log"]);
    right(&ran);
    let shown = decoded(&ran.out);
    let kept: Vec<&str> = ran.out.lines().filter(|l| !shown.contains(l)).collect();
    assert_eq!(kept, log.lines().collect::<Vec<_>>());
    assert_eq!(shown.len(), 4, "{}", ran.out);
    let lines: Vec<&str> = ran.out.lines().collect();
    let under = |start: &str| lines[lines.iter().position(|l| l.starts_with(start)).unwrap() + 1];
    let at_leaf = format!("    {leaf:#x} known_leaf at ");
    assert!(under("rip=").starts_with(&at_leaf) && under("rip=").ends_with(&format!("prog.rs:{LEAF_LINE}")));
    assert!(under("#0 ").starts_with(&at_leaf));
    assert!(
        under("#1 ").starts_with(&format!("    {back:#x} known_caller at ")),
        "{}",
        ran.out
    );
    assert!(under("#1 ").ends_with(&format!("prog.rs:{CALL_LINE}")), "{}", ran.out);
    assert!(
        under("#2: ").starts_with(&format!("    {inside:x} known_caller at ")),
        "{}",
        ran.out
    );

    for args in [&["symbolize", "--elf", &elf][..], &["symbolize", "--elf", &elf, "-"]] {
        assert_eq!(b.feed(args, Some("serial.log")).out, ran.out);
    }
    for text in ["BOOT OK\nhello 0x10 world\n", ""] {
        b.write("plain.log", text);
        let ran = b.run(&["symbolize", "--elf", &elf, "plain.log"]);
        right(&ran);
        assert_eq!(ran.out, text);
    }
    b.write("crlf.log", &format!("rip={leaf:#x}\r\n#0 {leaf:#x}\r\n"));
    let ran = b.run(&["symbolize", "--elf", &elf, "crlf.log"]);
    right(&ran);
    assert_eq!(decoded(&ran.out).len(), 2, "{}", ran.out);
}

#[test]
fn the_kernel_last_built_for_the_architecture_is_the_default() {
    let b = Bench::new("symbolize-default");
    let leaf = format!("{:#x}", symbol(&high(&b), "known_leaf"));
    let low = build(&b, "low.elf", &[]);
    let kernel = b.path("ws/kernel");
    let sum = ask("sh", &["-c", "printf %s \"$0\" | sha256sum | cut -c1-16", &kernel]);
    let artifacts = format!("ws/target/cache/kernel-{}/artifacts", sum.trim());
    for arch in ["amd64", "aarch64"] {
        fs::create_dir_all(b.at(&format!("{artifacts}/{arch}"))).unwrap();
    }
    fs::copy(b.at("high.elf"), b.at(&format!("{artifacts}/amd64/kernel.elf"))).unwrap();
    let ran = b.run(&["symbolize", "--addr", &leaf]);
    right(&ran);
    assert!(ran.out.contains("known_leaf at "), "{}", ran.out);
    let ran = b.run(&["symbolize", "--arch", "aarch64", "--addr", &leaf]);
    refused(&ran);
    assert!(ran.out.contains("artifacts/aarch64/kernel.elf"), "{}", ran.out);
    fs::copy(&low, b.at(&format!("{artifacts}/aarch64/kernel.elf"))).unwrap();
    let leaf = format!("{:#x}", symbol(&low, "known_leaf"));
    right(&b.run(&["symbolize", "--arch", "aarch64", "--addr", &leaf]));
}

#[test]
fn what_it_does_not_understand_it_refuses() {
    let mut b = Bench::new("symbolize-refuses");
    let elf = high(&b);
    b.write("serial.log", "x\n");
    let none = b.path("none.elf");
    for args in [
        &["--elf", &elf, "--bogus"][..],
        &["--elf", &none, "--addr", "0x100000"],
        &["--elf", &elf, "none.log"],
        &["--elf", &elf, "--addr"],
        &["--elf", &elf, "--addr", "zzzz"],
        &["--elf", &elf, "--bias", "xyz", "--addr", "0x100000"],
        &["--elf", &elf, "serial.log", "--addr", "0x100000"],
        &["--elf", &elf, "serial.log", "serial.log"],
        &["--elf", &elf, "--arch"],
        &["--elf", &elf, "--arch", "../x"],
    ] {
        refused(&b.run(&[&["symbolize"], args].concat()));
    }
    b.env.push(("SILICA_ADDR2LINE".into(), "no-such-addr2line-tool".into()));
    refused(&b.run(&["symbolize", "--elf", &elf, "--addr", "0x100000"]));
}
