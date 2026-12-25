use crate::bench::{Bench, Ran};
use std::fs;

const LIB: &str = r#"build_image() { echo "$1 $3 kernel=${SRC[kernel]:-}" >>"$FX/built"; echo "$FX/disk.img"; }
build_system_image() { echo "system $1 $3 $4" >>"$FX/built"; echo "$FX/disk.img"; }
host_tool() { echo "$FX/bin/$1"; }
art_dir() { echo "$FX/art"; }
fastest_cpus() { echo "3-$1"; }
"#;
const EMULATOR: &str = r#"echo "$*" >>"$FX/argv"
while [ $# -gt 0 ]; do
  case "$1" in
    -serial) serial=${2#file:} ;;
    -plugin) counts=${2#*out=}; counts=${counts%%,*} ;;
  esac
  shift
done
[ "${FAKE:-}" != silent ] || exit 0
printf 'BdsDxe: starting x\r\nclock 5 Hz, kernel slide 0x100000\r\nBENCH ipc 7\r\nBENCH DONE\r\n' >"$serial"
[ "${FAKE:-}" != uncounted ] || exit 0
printf 'ffffffff80100010 30000\nffffffff80100020 50000\nffffffff80100025 10000\n' >"$counts"
"#;
const NM: &str = r#"case "$*" in
  *kernel.elf) printf 'ffffffff80000000 T start\nffffffff80000018 D data\nffffffff80000020 t run two\n' ;;
  *fsd.elf) printf '0000000000001000 T read\n' ;;
  *fsbench.elf) printf '0000000000002000 T main\n' ;;
esac
"#;
const GUEST: &str = r#"echo "$*" >"$FX/argv"
while [ $# -gt 0 ]; do
  case "$1" in --serial) serial=$2 ;; --ready) ready=$2 ;; esac
  shift
done
[ "${FAKE:-}" != dead ] || exit 1
echo "clock 5 Hz, kernel slide 0x100000" >"$serial"
echo "pid=4242" >"$ready"
sleep 0.1
printf 'block_many_pages PASS\nfsbench: profile start\n' >>"$serial"
for n in $(seq 500); do [ ! -e "$FX/measuring" ] || break; sleep 0.01; done
printf 'BENCH blk_read4k_qd1 9 us\nfsbench: profile end\n' >>"$serial"
[ "${FAKE:-}" = kernel ] || for n in $(seq 500); do [ ! -e "$FX/measured" ] || break; sleep 0.01; done
echo "BENCH DONE" >>"$serial"
"#;
const PERF: &str = r#"echo "$*" >>"$FX/perf"
case "$1" in
  script)
    for at in ffffffff80100011 ffffffff80100012 ffffffff80100030 1004 2004 2008; do
      echo "1 2 0x7f [0x28]: PERF_RECORD_SAMPLE(IP, 0x4005): 12/34: 0x$at period: 10007 addr: 0"
    done
    exit 0 ;;
  stat) for e in cycles:100 instructions:200 cache-misses:1 branch-misses:2 dTLB-load-misses:3; do echo "${e#*:},,${e%:*}:G,1,100.00,,"; done ;;
esac
touch "$FX/measuring"
[ "${FAKE:-}" != kernel ] || exit 0
trap 'touch "$FX/measured"; exit 0' INT
for n in $(seq 200); do sleep 0.05; done
exit 1
"#;

fn shop(name: &str, fake: &str) -> Bench {
    let mut b = Bench::new(&format!("profile-{name}"));
    b.build_lib(LIB);
    b.script("ws/os/tools/qemu.sh", GUEST);
    b.write("ws/os/tools/profile/insncount.c", "");
    b.script("bin/qemu-system-x86_64", EMULATOR);
    b.script("bin/nm", NM);
    b.script("bin/addr2line", "sed 's/0xffffffff8/at /; s/$/ (discriminator 3)/'\n");
    b.script("bin/perf", PERF);
    b.script(
        "bin/sudo",
        "[ \"$1\" != -n ] || shift\nexec env --default-signal=INT \"$@\"\n",
    );
    b.script("bin/pkg-config", "echo '-lglib -I/x'\n");
    b.script("bin/gcc", "echo \"$*\" >>\"$FX/gcc\"\n: >\"$5\"\n");
    b.script("bin/gptdisk", "echo \"$*\" >\"$FX/disk\"\n");
    for file in ["OVMF_CODE_4M.fd", "OVMF_VARS_4M.fd"] {
        b.write(&format!("fw/usr/share/OVMF/{file}"), "");
    }
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    for (key, value) in [
        ("PATH", path),
        ("FX", b.path("")),
        ("FAKE", fake.into()),
        ("SILICA_FW_ROOT", b.path("fw")),
        ("SILICA_CONTAINED", "1".into()),
    ] {
        b.env.push((key.into(), value));
    }
    b
}

fn read(b: &Bench, file: &str) -> String {
    fs::read_to_string(b.at(file)).unwrap_or_default()
}

fn profile(b: &Bench, args: &[&str]) -> Ran {
    b.run(&[&["profile"], args].concat())
}

fn has_kvm() -> bool {
    let kvm = fs::OpenOptions::new().read(true).write(true).open("/dev/kvm");
    kvm.is_ok()
}

#[test]
fn instructions_are_counted_and_named() {
    let b = shop("counts", "");
    let ran = profile(&b, &["--count", "--bench", "call", "--times", "9"]);
    assert_eq!((ran.code, ran.out.as_str()), (0, "COUNT 90000\n"));
    assert_eq!(read(&b, "built"), "amd64 bench=call:9 kernel=\n");
    let argv = read(&b, "argv");
    let out = b.path("ws/target/profile");
    assert!(
        argv.contains("-accel tcg,one-insn-per-tb=on -icount shift=0,sleep=off -smp 2 -m 512"),
        "{argv}"
    );
    assert!(
        argv.contains(&format!("-plugin {out}/libinsncount.so,out={out}/counts,cpu=0")),
        "{argv}"
    );
    assert!(argv.contains("disk.img,if=virtio,snapshot=on"), "{argv}");

    let named = profile(&b, &["--per", "10000", "--image", "/given.img"]);
    assert_eq!(named.out, "      1 BENCH ipc 7\n6 run_two\n3 start\nTOTAL 9\n");
    assert!(read(&b, "argv").contains("file=/given.img,"));
    assert_eq!(read(&b, "built").lines().count(), 1);
    assert_eq!(read(&b, "gcc").lines().count(), 1, "the plugin is built once");

    let most = profile(&b, &["--per", "10000", "--top", "1"]);
    assert_eq!(most.out, "      1 BENCH ipc 7\n6 run_two\nTOTAL 9\n");
    let lines = profile(&b, &["--per", "10000", "--lines"]);
    assert_eq!(
        lines.out,
        "      1 BENCH ipc 7\n5 at 0000020\n3 at 0000010\n1 at 0000025\nTOTAL 9\n"
    );
}

#[test]
fn another_kernel_can_be_measured() {
    let b = shop("other", "");
    b.write("it's/kernel/x", "");
    let ran = profile(&b, &["--count", "--kernel", &b.path("it's/kernel")]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    assert!(read(&b, "built").ends_with(&format!("kernel={}\n", b.path("it's/kernel"))));
}

#[test]
fn a_run_without_results_is_not_a_profile() {
    for (fake, why) in [
        ("silent", "the benchmark did not finish (serial: "),
        ("uncounted", "nothing was counted (see "),
    ] {
        let ran = profile(&shop(fake, fake), &["--count"]);
        assert!(ran.code == 2 && ran.out.contains(why), "{fake}: {}", ran.out);
    }
    for args in [
        &["--count", "--kvm"][..],
        &["--bogus"],
        &["--times"],
        &["--times", "0"],
        &["--top", "x"],
        &["--kernel", "/nowhere"],
    ] {
        let b = shop("mistakes", "");
        let ran = profile(&b, args);
        assert_eq!(ran.code, 2, "{args:?}: {}", ran.out);
        assert!(!b.at("built").exists());
    }
    let mut b = shop("no-kvm", "");
    b.env.push(("SILICA_NO_KVM".into(), "1".into()));
    assert!(profile(&b, &["--kvm"]).out.contains("KVM is not available"));
}

#[test]
fn a_real_machine_is_sampled_between_its_marks() {
    if !has_kvm() {
        return;
    }
    let b = shop("files", "");
    let ran = profile(&b, &["--fs-meta"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    let want =
        "      1 BENCH blk_read4k_qd1 9 us\n33.3 fsbench:main\n33.3 start\n16.7 fsd:read\n16.7 run_two\nTOTAL 6\n";
    assert_eq!(ran.out, want);
    assert_eq!(
        read(&b, "built"),
        "system amd64 checks=fsbench off=netd bench fsbench.profile=meta init\n"
    );
    let argv = read(&b, "argv");
    assert!(
        argv.contains("--smp 2") && argv.contains("--pin 3-2") && argv.contains("/fs.disk"),
        "{argv}"
    );
    let perf = read(&b, "perf");
    assert!(
        perf.starts_with("record -q -e ") && perf.contains(" -c 10007 -p 4242 -o "),
        "{perf}"
    );
    assert_eq!(read(&b, "ws/target/profile/uaddrs").lines().count(), 3);

    let b = shop("blocks", "");
    let ran = profile(&b, &["--system"]);
    assert!(
        ran.out.contains("\n50.0 <user>\n33.3 start\n16.7 run_two\nTOTAL 6\n"),
        "{}",
        ran.out
    );
    assert!(read(&b, "argv").contains("--disk-props event_idx=off"));

    let b = shop("kernel", "kernel");
    let ran = profile(&b, &["--kvm"]);
    assert!(
        ran.out.ends_with("\n66.7 start\n33.3 run_two\nTOTAL 3\n"),
        "{}",
        ran.out
    );
    assert_eq!(read(&b, "built"), "amd64 bench=ipc:300 kernel=\n");
}

#[test]
fn a_roofline_is_what_the_counters_say() {
    if !has_kvm() {
        return;
    }
    let b = shop("roofline", "kernel");
    let ran = profile(&b, &["--roofline"]);
    let line = "ROOFLINE cycles=100 instructions=200 ipc=2.00 cache_mpki=5.00 branch_mpki=10.00 dtlb_mpki=15.00\n";
    assert_eq!(
        (ran.code, ran.out),
        (0, format!("BENCH blk_read4k_qd1 9 us\nBENCH DONE\n{line}"))
    );
    let ran = profile(&shop("dead", "dead"), &["--kvm"]);
    assert!(
        ran.code == 2 && ran.out.contains("QEMU did not start (log: "),
        "{}",
        ran.out
    );
}
