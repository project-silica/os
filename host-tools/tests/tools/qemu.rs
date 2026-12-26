use crate::bench::{Bench, Ran};
use std::fs;
use std::os::unix::fs::symlink;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const QEMU: &str = r##"printf '%s\n' "$@" >"$FX/argv"
echo $$ >"$FX/pid"
env >"$FX/environment"
serial= mon= dev=
while [ $# -gt 0 ]; do
  case "$1" in
    -serial) case "$2" in null | chardev:*) ;; *) serial=${2#file:} ;; esac; shift 2 ;;
    -monitor) mon=${2#unix:}; mon=${mon%%,*}; shift 2 ;;
    *) shift ;;
  esac
done
say() { printf "$@" >>"$serial"; }
case "$FAKE" in
  prompt) [ "$serial" = stdio ] || exit 2; printf 'silica: ready\r\n\0silica> '; exec sleep 300 ;;
  bare) printf 'silica: over stdout\n'; exit 33 ;;
esac
say 'hello from the fake guest\n'
case "$FAKE" in
  place:*)
    main=${FAKE#place:} vcpu=${main#*:} main=${main%%:*}
    move_to() {
      printf '%s' "$1" >/proc/$$/comm
      for _ in $(seq 150); do
        if grep -q "^Cpus_allowed_list:[[:space:]]*$2\$" /proc/$$/status; then say '%s\n' "$1 $2"; return; fi
        sleep 0.02
      done
      say '%s\n' "wrong placement for $1"; exit 35
    }
    move_to worker "$main"
    move_to "CPU 0/TCG" "$vcpu"
    move_to "CPU 1/KVM" "$main"
    move_to "CPU 0/KVM" "$vcpu"
    exit 33 ;;
  exit:*) exit "${FAKE#exit:}" ;;
  signal:*) kill "-${FAKE#signal:}" $$ ;;
  reset) log=$(sed -n '/^-D$/{n;p}' "$FX/argv")
    printf 'RIP=0010 CS\nRIP=0010 CS\nrunstate_set 1 new_state 11 (shutdown)\n' >"$log"; echo gone >&2; exit 0 ;;
  hang) say 'BdsDxe: starting Boot0001\n'; exec sleep 300 ;;
  kernel) say 'silica: started\n'; exec sleep 300 ;;
  talk) say 'BdsDxe: starting Boot0001\n'
    for i in $(seq 12); do say 'still going %s\n' "$i"; sleep 0.5; done
    exec sleep 300 ;;
  firmware) exec sleep 300 ;;
  leaving) say 'BdsDxe: starting Boot0001\n'; export SERIAL=$serial
    exec socat "UNIX-LISTEN:$mon,fork" EXEC:monitor-command ;;
  trigger) export SERIAL=$serial
    (while [ ! -S "$mon" ]; do sleep 0.01; done; say 'silica: ready\n') &
    exec socat -T10 "UNIX-LISTEN:$mon,fork" EXEC:monitor-command ;;
  typed) (while [ ! -S "$mon" ]; do sleep 0.01; done; say 'silica: login\n') &
    socat -u "UNIX-LISTEN:$mon" - >>"$serial"; exit 33 ;;
  port) exec 7<>cport.in 8<>cport.out; say 'silica: port\n'; head -n 1 <&7 >&8; exit 33 ;;
  shot:*) line=$(socat -T10 "UNIX-LISTEN:$mon" - 2>/dev/null | head -1)
    printf 'P6\n1 1\n255\n\0\0\0' >"${line#screendump }"; exit "${FAKE#shot:}" ;;
esac
"##;
const MONITOR: &str = r#"read -r command
case "$command" in
  finish) echo done >>"$SERIAL" ;;
  capture) echo captured >>"$SERIAL" ;;
  p/x*) echo 'silica: ready' >>"$SERIAL" ;;
  *) exit 1 ;;
esac
"#;
const TASKSET: &str = r#"if [ "$1" = -c ] && [ "$3" != true ]; then
  main=${FAKE#place:} main=${main%%:*}
  for _ in $(seq 150); do
    if grep -q "^Cpus_allowed_list:[[:space:]]*$main\$" /proc/$$/status; then echo placed >"$FX/early"; break; fi
    sleep 0.02
  done
fi
exec host-taskset "$@"
"#;
const VARS: &str = "fw/usr/share/OVMF/OVMF_VARS_4M.fd";
const CODE: &str = "fw/usr/share/OVMF/OVMF_CODE_4M.fd";

struct Shop {
    b: Bench,
}

fn shop(name: &str, fake: &str) -> Shop {
    let mut b = Bench::new(&format!("qemu-{name}"));
    b.write(CODE, "code");
    b.write(VARS, "vars");
    for (dir, code, vars) in [
        ("AAVMF", "AAVMF_CODE", "AAVMF_VARS"),
        ("qemu-efi-riscv64", "RISCV_VIRT_CODE", "RISCV_VIRT_VARS"),
    ] {
        b.write(&format!("fw/usr/share/{dir}/{code}.fd"), "code");
        b.write(&format!("fw/usr/share/{dir}/{vars}.fd"), "vars");
    }
    b.write("disk.img", "disk");
    for arch in ["x86_64", "aarch64", "riscv64"] {
        b.script(&format!("bin/qemu-system-{arch}"), QEMU);
    }
    b.script("bin/monitor-command", MONITOR);
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    for (key, value) in [
        ("PATH", path),
        ("FX", b.path("")),
        ("FAKE", fake.into()),
        ("SILICA_CONTAINED", "1".into()),
        ("SILICA_NO_KVM", "1".into()),
        ("SILICA_FW_ROOT", b.path("fw")),
    ] {
        b.env.push((key.into(), value));
    }
    Shop { b }
}

fn set(shop: &mut Shop, key: &str, value: &str) {
    shop.b.env.push((key.into(), value.into()));
}

impl Shop {
    fn run(&self, args: &[&str]) -> Ran {
        self.b.write("argv", "");
        self.b.run(&[&["qemu"], args].concat())
    }

    fn boot(&self, args: &[&str]) -> Ran {
        self.run(
            &[
                &["--image", "disk.img", "--serial", "serial.log", "--timeout", "20"],
                args,
            ]
            .concat(),
        )
    }

    fn read(&self, file: &str) -> String {
        String::from_utf8_lossy(&fs::read(self.b.at(file)).unwrap_or_default()).into_owned()
    }

    fn argv(&self) -> Vec<String> {
        self.read("argv").lines().map(String::from).collect()
    }

    fn given(&self, flag: &str) -> Vec<String> {
        let argv = self.argv();
        let pairs = argv.windows(2).filter(|p| p[0] == flag);
        pairs.map(|p| p[1].clone()).collect()
    }

    fn alive(&self) -> bool {
        let pid = self.read("pid");
        let state = fs::read_to_string(format!("/proc/{}/stat", pid.trim())).unwrap_or_default();
        !state.is_empty() && !state.contains(") Z ")
    }
}

fn is(ran: &Ran, code: i32, errors: usize) {
    let told = ran.out.lines().filter(|l| l.starts_with("ERROR:")).count();
    assert_eq!((ran.code, told), (code, errors), "{}", ran.out);
}

fn spare_processors() -> Option<(String, String)> {
    let status = fs::read_to_string("/proc/self/status").unwrap();
    let list = status.lines().find_map(|l| l.strip_prefix("Cpus_allowed_list:"))?;
    let ends = |part: &str| {
        let (from, to) = part.split_once('-').unwrap_or((part, part));
        from.parse::<u32>().unwrap()..=to.parse::<u32>().unwrap()
    };
    let mut all = list.trim().split(',').flat_map(ends);
    Some((all.next()?.to_string(), all.next()?.to_string()))
}

#[test]
fn a_guest_that_passes_is_silent_and_its_serial_output_is_new() {
    let s = shop("pass", "exit:33");
    s.b.write("serial.log", "stale\n");
    let ran = s.boot(&[]);
    is(&ran, 0, 0);
    assert_eq!(ran.out, "");
    assert_eq!(s.read("serial.log"), "hello from the fake guest\n");
    assert!(s.given("-qmp").is_empty());
    assert_eq!(s.given("-display"), ["none"]);
    assert_eq!(s.given("-vga"), ["none"]);
    let argv = s.argv();
    for flag in ["-no-reboot", "-nodefaults", "isa-debug-exit,iobase=0xf4,iosize=0x04"] {
        assert!(argv.iter().any(|a| a == flag), "{flag}");
    }
    let image = format!(
        "format=raw,file={},if=none,id=boot,snapshot=on,aio=io_uring",
        s.b.path("disk.img")
    );
    assert!(s.given("-drive").contains(&image));
    assert_eq!(s.given("-serial"), [format!("file:{}", s.b.path("serial.log"))]);
    let monitor = &s.given("-monitor")[0];
    assert_eq!(monitor, "unix:monitor.sock,server,nowait");
}

#[test]
fn a_run_without_a_serial_file_keeps_one_of_its_own() {
    let s = shop("own-serial", "exit:33");
    is(&s.run(&["--image", "disk.img"]), 0, 0);
    let serial = s.given("-serial").remove(0);
    let file = serial.strip_prefix("file:").unwrap();
    assert!(file.ends_with("/serial.log"));
    assert_eq!(fs::read_to_string(file).unwrap(), "hello from the fake guest\n");
}

#[test]
fn every_line_is_timed_and_the_bytes_stay_as_they_came() {
    let s = shop("stamp", "prompt");
    is(&s.boot(&["--stamp", "times", "--until", "^silica> $"]), 0, 0);
    assert_eq!(s.read("serial.log"), "silica: ready\r\n\0silica> ");
    let times = s.read("times");
    let rows: Vec<(&str, &str)> = times
        .split_terminator('\n')
        .map(|l| l.split_once(' ').unwrap())
        .collect();
    let said: Vec<&str> = rows.iter().map(|r| r.1).collect();
    assert_eq!(said, ["QEMU START", "silica: ready\r", "silica> "]);
    for (time, _) in rows {
        let (seconds, micros) = time.split_once('.').unwrap();
        assert!(seconds.parse::<u64>().unwrap() > 1_700_000_000 && micros.len() == 6);
    }
    assert!(!s.alive());
    let ran = s.boot(&["--stamp", "serial.log"]);
    is(&ran, 2, 1);
}

#[test]
fn a_setting_times_the_lines_of_every_run() {
    let mut s = shop("stamp-setting", "prompt");
    set(&mut s, "SILICA_STAMP", "1");
    is(&s.boot(&["--until", "^silica> $"]), 0, 0);
    assert!(s.read("serial.log.stamps").contains(" silica> "));
}

#[test]
fn threads_go_to_the_processors_they_were_given() {
    let Some((main, other)) = spare_processors() else {
        return;
    };
    let s = shop("place", &format!("place:{main}:{other}"));
    let path = std::env::var_os("PATH").unwrap();
    let real = std::env::split_paths(&path)
        .map(|d| d.join("taskset"))
        .find(|f| f.is_file());
    symlink(real.unwrap(), s.b.at("bin/host-taskset")).unwrap();
    s.b.script("bin/taskset", TASKSET);
    let pin = format!("{other},{main}");
    is(&s.boot(&["--smp", "2", "--pin", &pin, "--emulator", &main]), 0, 0);
    assert_eq!(s.read("early"), "placed\n", "threads were not moved before QEMU began");
    let serial = s.read("serial.log");
    for (thread, at) in [("CPU 0/TCG", &other), ("CPU 1/KVM", &main), ("CPU 0/KVM", &other)] {
        assert!(serial.contains(&format!("{thread} {at}\n")), "{serial}");
    }
    let wrong = format!("{other},invalid");
    is(&s.boot(&["--pin", &wrong, "--emulator", &main]), 2, 1);
    assert!(s.argv().is_empty(), "started with a processor that does not exist");
    is(&s.boot(&["--emulator", &main]), 2, 1);
}

#[test]
fn the_machine_monitor_is_private_and_named_when_ready() {
    let s = shop("ready", "exit:33");
    is(&s.boot(&["--qmp"]), 2, 1);
    is(&s.boot(&["--ready", "ready", "--qmp"]), 0, 0);
    assert_eq!(s.given("-qmp"), ["unix:qmp.sock,server=on,wait=off"]);
    let ready = s.read("ready");
    let value = |key: &str| ready.lines().find_map(|l| l.strip_prefix(key).map(String::from));
    assert_eq!(value("pid=").unwrap(), s.read("pid").trim());
    let monitor = value("monitor=").unwrap();
    let run = monitor.strip_suffix("/monitor.sock").unwrap();
    assert_eq!(value("qmp=").unwrap(), format!("{run}/qmp.sock"));
    is(&s.boot(&["--ready", "ready"]), 0, 0);
    assert!(!s.read("ready").contains("qmp="));
}

#[test]
fn a_guest_that_fails_is_told_with_its_status_and_serial_file() {
    let s = shop("fail", "exit:3");
    let ran = s.boot(&[]);
    is(&ran, 1, 1);
    let want = format!(
        "ERROR: qemu: amd64: guest exit code 1 via debug-exit (exit status 3) (serial: {})\n",
        s.b.path("serial.log")
    );
    assert_eq!(ran.out, want);
    for (n, fake) in ["exit:35", "exit:0", "exit:2", "exit:1"].iter().enumerate() {
        is(&shop(&format!("fail-{n}"), fake).boot(&[]), 1, 1);
    }
    is(&shop("fail-allowed", "exit:0").boot(&["--no-exit-device"]), 0, 0);
}

#[test]
fn an_emulator_that_a_signal_ends_is_not_taken_for_a_guest_that_failed() {
    let ran = shop("signal", "signal:SEGV").boot(&[]);
    is(&ran, 1, 1);
    assert!(ran.out.contains("qemu exited with status 139"), "{}", ran.out);
}

#[test]
fn a_guest_that_resets_itself_is_told_with_where_it_was() {
    let s = shop("reset", "reset");
    let ran = s.boot(&["--smp", "2"]);
    is(&ran, 1, 1);
    for part in [
        "qemu exited with status 0, not through the debug-exit device: gone ",
        "the guest reset itself",
        "processors at RIP=0010 x2;",
        "serial.log.stderr",
    ] {
        assert!(ran.out.contains(part), "{part}: {}", ran.out);
    }
    assert_eq!(s.read("serial.log.stderr"), "gone\n");
}

#[test]
fn a_guest_that_hangs_ends_at_its_limit() {
    let s = shop("hang", "hang");
    let began = Instant::now();
    let ran = s.run(&["--image", "disk.img", "--serial", "serial.log", "--timeout", "2"]);
    let took = began.elapsed().as_secs();
    is(&ran, 124, 1);
    assert!(ran.out.contains("timeout after 2s before the kernel's first line"));
    assert!(ran.out.contains(&s.b.path("serial.log")));
    assert!(!ran.out.contains("booting once more"));
    assert!((2..=8).contains(&took), "{took}");
    assert!(!s.alive());
    let stacks = s.read("serial.log.stacks");
    assert!(
        stacks.starts_with(&format!("{} sleep S ", s.read("pid").trim())),
        "{stacks}"
    );
    let ran = shop("hang-kernel", "kernel").run(&["--image", "disk.img", "--timeout", "1"]);
    is(&ran, 124, 1);
    assert!(ran.out.contains("timeout after 1s (serial: "), "{}", ran.out);
}

#[test]
fn a_guest_that_falls_silent_ends_and_one_that_talks_goes_on() {
    let s = shop("silent", "talk");
    let began = Instant::now();
    let ran = s.boot(&["--timeout", "60", "--quiet", "2"]);
    let took = began.elapsed().as_secs();
    is(&ran, 124, 1);
    assert!(ran.out.contains("no output for 2s"), "{}", ran.out);
    assert!((7..=14).contains(&took), "{took}");
    assert!(s.read("serial.log").contains("still going 12\n"));
    assert!(!s.alive());
}

#[test]
fn a_firmware_that_stalls_is_tried_once_more() {
    let mut s = shop("firmware", "firmware");
    set(&mut s, "SILICA_FW_TIMEOUT", "1");
    let ran = s.boot(&["--timeout", "60"]);
    is(&ran, 124, 1);
    let place = "in the firmware: it never started the loader";
    let first = format!("qemu: amd64: stalled for 1s {place}; booting once more\n");
    assert!(ran.out.starts_with(&first), "{}", ran.out);
    assert!(ran.out.contains(&format!("timeout after 1s {place}")), "{}", ran.out);
    assert!(!s.alive());
    set(&mut s, "SILICA_FW_RETRIED", "1");
    assert!(!s.boot(&[]).out.contains("booting once more"));
}

#[test]
fn a_stall_that_the_monitor_ends_is_tried_once_more() {
    let s = shop("leaving", "leaving");
    let ran = s.boot(&["--timeout", "2"]);
    is(&ran, 124, 1);
    let place = "in the firmware's exit: the kernel started when the monitor looked";
    assert!(ran.out.contains(&format!("stalled for 2s {place}; booting once more")));
    assert!(ran.out.contains(&format!("timeout after 2s {place}")), "{}", ran.out);
    assert!(s.read("serial.log").contains("hello from the fake guest\n"));
}

#[test]
fn acceleration_is_used_when_asked_for_and_refused_when_missing() {
    let mut s = shop("kvm", "exit:33");
    set(&mut s, "SILICA_REQUIRE_KVM", "1");
    is(&s.boot(&[]), 2, 1);
    assert!(s.argv().is_empty());
    is(&s.boot(&["--cpu", "max"]), 0, 0);
    assert_eq!(
        (s.given("-cpu"), s.given("-machine")),
        (vec!["max".into()], vec!["q35".into()])
    );
    let kvm = fs::OpenOptions::new().read(true).write(true).open("/dev/kvm");
    if kvm.is_err() {
        return;
    }
    set(&mut s, "SILICA_NO_KVM", "");
    is(&s.boot(&[]), 0, 0);
    assert_eq!(s.given("-cpu"), ["host"]);
    assert_eq!(s.given("-machine"), ["q35,accel=kvm,kernel-irqchip=split"]);
    is(&s.boot(&["--no-iommu"]), 0, 0);
    assert_eq!(s.given("-machine"), ["q35,accel=kvm"]);
    is(&s.boot(&["--mem", "512", "--gpu-3d", "xres=1280"]), 0, 0);
    assert_eq!(s.given("-machine"), ["q35,kernel-irqchip=split,memory-backend=mem0"]);
    assert_eq!(s.given("-accel"), ["kvm,honor-guest-pat=on"]);
}

#[test]
fn memory_and_processors_are_passed_on() {
    let s = shop("size", "exit:33");
    is(
        &s.boot(&["--smp", "3", "--mem", "512", "--maxcpus", "8", "--memfd-share"]),
        0,
        0,
    );
    assert_eq!(s.given("-smp"), ["3,maxcpus=8"]);
    assert_eq!(s.given("-m"), ["512"]);
    assert_eq!(s.given("-machine"), ["q35,memory-backend=mem0"]);
    let shared = "memory-backend-memfd,id=mem0,size=512M,share=on".to_string();
    assert!(s.given("-object").contains(&shared));
    is(&s.boot(&["--mem", "512", "--gpu-3d", "xres=1280"]), 0, 0);
    let gpu = s.given("-device");
    let gpu = gpu.iter().find(|d| d.starts_with("virtio-gpu-gl-pci,venus=on,"));
    assert!(gpu.unwrap().ends_with(",xres=1280"));
    assert_eq!(s.given("-machine"), ["q35,memory-backend=mem0"]);
}

#[test]
fn every_device_has_the_slot_it_always_had() {
    let s = shop("slots", "exit:33");
    for file in ["b.img", "hot.img", "nvme.img", "ns.img"] {
        s.b.write(file, "x");
    }
    let args = [
        "--disk",
        "b.img",
        "--hotplug",
        "hot.img",
        "--net",
        "user:8080-80,2222-22",
    ];
    let more = [
        "--nvme",
        "nvme.img",
        "--drive",
        "ns1=ns.img",
        "--nvme-ns",
        "drive=ns1,nsid=2",
    ];
    let last = ["--console-port", "port", "--device", "last", "--nvme-props", "mdts=5"];
    is(&s.boot(&[&args[..], &more, &last].concat()), 0, 0);
    let kinds: Vec<String> = s
        .given("-device")
        .iter()
        .map(|d| d.split(',').take(2).collect::<Vec<_>>().join(","))
        .collect();
    let want = [
        "virtio-blk-pci,drive=boot",
        "isa-debug-exit,iobase=0xf4",
        "intel-iommu,aw-bits=48",
        "virtio-serial-pci,disable-legacy=on",
        "virtconsole,chardev=cport",
        "virtio-blk-pci,drive=disk2",
        "pcie-root-port,id=hp0",
        "virtio-net-pci,netdev=net0",
        "nvme,id=nvme0",
        "nvme-ns,bus=nvme0",
        "last",
    ];
    assert_eq!(kinds, want);
    let net = "user,id=net0,hostfwd=tcp:127.0.0.1:8080-:80,hostfwd=tcp:127.0.0.1:2222-:22";
    assert_eq!(s.given("-netdev"), [net]);
    assert!(
        s.given("-device")
            .contains(&"nvme,id=nvme0,serial=silica-nvme,drive=nvm,mdts=5".into())
    );
}

#[test]
fn a_disk_is_written_only_when_it_is_the_one_to_keep() {
    let s = shop("disks", "exit:33");
    let nvme = |s: &Shop| s.given("-drive").into_iter().find(|d| d.contains("id=nvm")).unwrap();
    is(&s.boot(&["--nvme", "disk.img"]), 0, 0);
    assert!(nvme(&s).ends_with(",snapshot=on"));
    is(&s.boot(&["--nvme-disk", "disk.img"]), 0, 0);
    assert!(nvme(&s).ends_with(",snapshot=off"));
    is(&s.boot(&["--vars", "kept.fd"]), 0, 0);
    assert_eq!(s.read("kept.fd"), "vars");
    s.b.write("kept.fd", "changed");
    is(&s.boot(&["--vars", "kept.fd"]), 0, 0);
    assert_eq!(s.read("kept.fd"), "changed");
}

#[test]
fn iommus_belong_to_their_machines() {
    let s = shop("iommu", "exit:33");
    let has = |s: &Shop, want: &str| s.argv().iter().any(|a| a == want);
    is(&s.boot(&["--iommu", "amd,xtsup=off"]), 0, 0);
    assert!(has(&s, "amd-iommu,intremap=on,xtsup=on,dma-remap=on,xtsup=off"));
    is(&s.boot(&["--no-iommu"]), 0, 0);
    let names = ["iommu_platform", "intel-iommu", "amd-iommu"];
    assert!(!s.argv().iter().any(|a| names.iter().any(|n| a.contains(n))));
    is(&s.boot(&["--arch", "aarch64", "--iommu", "smmuv3", "--el2"]), 0, 0);
    assert!(has(&s, "virt,gic-version=3,virtualization=on,iommu=smmuv3"));
    is(&s.boot(&["--arch", "riscv64", "--iommu", "riscv,intremap=off"]), 0, 0);
    assert!(has(&s, "virt,acpi=on,aia=aplic-imsic,iommu-sys=on"));
    let globals = ["riscv-iommu-device.off=off", "riscv-iommu-device.intremap=off"];
    assert_eq!(s.given("-global"), globals);
    for (arch, kind) in [
        ("amd64", "smmuv3"),
        ("amd64", "amdx"),
        ("aarch64", "vtd"),
        ("riscv64", "amd"),
    ] {
        is(&s.boot(&["--arch", arch, "--iommu", kind]), 2, 1);
    }
}

#[test]
fn the_other_machines_have_their_own_console_and_devices() {
    let s = shop("arches", "bare");
    is(&s.boot(&["--arch", "riscv64", "--plic"]), 0, 0);
    assert_eq!(s.read("serial.log"), "silica: over stdout\n");
    assert_eq!(s.given("-machine"), ["virt,acpi=on,aia=none"]);
    assert_eq!(s.given("-chardev"), ["stdio,signal=off,id=con,mux=on"]);
    assert!(s.given("-device").contains(&"virtio-rng-pci".into()));
    is(&s.boot(&["--arch", "riscv64", "--no-rng"]), 0, 0);
    assert_eq!(s.given("-device"), ["virtio-blk-pci,drive=boot"]);
    is(&s.boot(&["--arch", "riscv64", "--net", "user"]), 2, 1);
    is(
        &s.boot(&["--arch", "aarch64", "--net", "user", "--nic", "e1000e,mac=x"]),
        0,
        0,
    );
    assert_eq!(s.given("-serial"), ["chardev:con", "null"]);
    assert!(s.given("-device").contains(&"e1000e,netdev=net0,mac=x".into()));
    is(&s.boot(&["--arch", "aarch64", "--net", "user"]), 0, 0);
    let nic = "virtio-net-pci,netdev=net0,disable-legacy=on";
    assert!(s.given("-device").contains(&nic.into()));
    is(&s.boot(&["--arch", "aarch64", "--net", "tap:x"]), 2, 1);
}

#[test]
fn the_last_line_still_runs_its_command_before_the_end() {
    let s = shop("trigger", "trigger");
    let on = [
        "--on",
        "^done$=capture",
        "--on",
        "^silica: ready$=finish",
        "--until",
        "^done$",
    ];
    is(&s.boot(&on), 0, 0);
    let captured = s.read("serial.log").lines().filter(|l| *l == "captured").count();
    assert_eq!(captured, 1);
    assert_eq!(s.read("serial.log.on"), ">>> finish\n>>> capture\n");
}

#[test]
fn text_is_typed_on_the_keyboard_once() {
    let s = shop("typed", "typed");
    is(&s.boot(&["--type", "^silica: login$=aB\\n"]), 0, 0);
    let keys: Vec<String> = s
        .read("serial.log")
        .lines()
        .filter(|l| l.starts_with("sendkey"))
        .map(String::from)
        .collect();
    assert_eq!(keys, ["sendkey a 10", "sendkey shift-b 10", "sendkey ret 10"]);
}

#[test]
fn text_goes_into_the_console_port_and_its_answer_is_kept() {
    let s = shop("port", "port");
    let args = ["--console-port", "port.log", "--port-type", "^silica: port$=echo a\\n"];
    is(&s.boot(&args), 0, 0);
    assert_eq!(s.read("port.log"), "echo a\n");
    let chardev = s.given("-chardev").remove(0);
    assert!(chardev.starts_with("pipe,id=cport,path=/"), "{chardev}");
}

#[test]
fn a_trace_is_kept_when_one_was_asked_for() {
    let s = shop("trace", "reset");
    is(&s.boot(&[]), 1, 1);
    assert!(!s.b.at("serial.log.trace").exists());
    is(&s.boot(&["--trace", "runstate_set"]), 1, 1);
    let kept = s.read("serial.log.trace");
    assert_eq!(kept, "runstate_set 1 new_state 11 (shutdown)\n");
    assert!(s.given("-trace").contains(&"enable=runstate_set".into()));
}

#[test]
fn a_picture_is_taken_or_its_absence_told() {
    let s = shop("shot", "shot:33");
    let args = ["--screendump", "shot.ppm", "--screendump-after", "1"];
    is(&s.boot(&args), 0, 0);
    assert!(s.read("shot.ppm").starts_with("P6"));
    assert_eq!(s.given("-vga"), ["std"]);
    let s = shop("shot-late", "exit:33");
    let began = Instant::now();
    let ran = s.boot(&["--screendump", "shot.ppm", "--screendump-after", "30"]);
    is(&ran, 1, 1);
    assert!(began.elapsed() < Duration::from_secs(10));
}

#[test]
fn mistakes_are_told_before_a_machine_starts() {
    let s = shop("mistakes", "exit:33");
    let wrong: [&[&str]; 13] = [
        &["--timeout", "5"],
        &["--image", "nowhere.img"],
        &["--image", "disk.img", "--bogus"],
        &["--image", "disk.img", "--bogus", "x"],
        &["--image", "disk.img", "--arch", "sparc"],
        &["--image", "disk.img", "--timeout", "abc"],
        &["--image", "disk.img", "--timeout", "+5"],
        &["--image", "disk.img", "--timeout"],
        &["--image", "disk.img", "--smp", "0"],
        &["--image", "disk.img", "--nic", "ne2000"],
        &["--image", "disk.img", "--net", "user:80"],
        &["--image", "disk.img", "--drive", "x=nowhere.img"],
        &["--image", "disk.img", "--drive", "disk.img"],
    ];
    for args in wrong {
        is(&s.run(args), 2, 1);
        assert!(s.argv().is_empty(), "{args:?}");
    }
    for lost in [VARS, CODE] {
        fs::remove_file(s.b.at(lost)).unwrap();
        is(&s.boot(&[]), 2, 1);
    }
}

fn launched(s: &Shop, name: &str) -> Child {
    let tools = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/dev");
    let copied = Command::new("cp").arg(tools).arg(s.b.at("ws/os/tools/dev")).status();
    assert!(copied.unwrap().success());
    symlink("dev", s.b.at("ws/os/tools/qemu.sh")).unwrap();
    s.b.write("ws/os/host-tools/src/dev/main.rs", name);
    s.b.write("ws/devtools/src/lib.rs", "");
    s.b.script(
        "bin/rustc",
        &format!(
            "while [ $# -gt 1 ]; do [ \"$1\" = -o ] && out=$2; shift; done\nln -s '{}' \"$out\"\n",
            env!("CARGO_BIN_EXE_dev")
        ),
    );
    Command::new(s.b.at("ws/os/tools/qemu.sh"))
        .args(["--image", "disk.img", "--serial", "serial.log"])
        .current_dir(s.b.at(""))
        .env_clear()
        .env("HOME", s.b.at(""))
        .envs(s.b.env.iter().map(|(k, v)| (k, v)))
        .env("SILICA_WS", s.b.at("ws"))
        .env("TMPDIR", s.b.at(""))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap()
}

#[test]
fn a_run_that_is_told_to_stop_returns_when_its_guest_is_gone() {
    let s = shop("told", "hang");
    let mut run = launched(&s, "told");
    let began = Instant::now();
    while !s.read("serial.log").contains("BdsDxe") {
        assert!(began.elapsed() < Duration::from_secs(20) && run.try_wait().unwrap().is_none());
        thread::sleep(Duration::from_millis(20));
    }
    assert!(s.alive());
    let told = Command::new("kill").arg(run.id().to_string()).status();
    assert!(told.unwrap().success());
    let ended = run.wait_with_output().unwrap();
    assert_eq!((ended.status.code(), ended.stdout.len()), (Some(143), 0));
    assert!(!s.alive());
    let left = fs::read_dir(s.b.at("")).unwrap().flatten();
    let left = left.filter(|f| f.file_name().to_string_lossy().starts_with("silica-stop"));
    assert_eq!(left.count(), 0);
    assert!(!s.read("environment").contains("SILICA_STOP"));
}

#[test]
fn a_run_through_the_launcher_ends_with_the_guests_result() {
    for (fake, code) in [("exit:33", 0), ("exit:3", 1), ("signal:KILL", 1)] {
        let s = shop(&format!("launched-{code}-{}", fake.len()), fake);
        let ended = launched(&s, fake).wait_with_output().unwrap();
        assert_eq!(ended.status.code(), Some(code));
    }
}

#[test]
fn a_real_emulator_with_nothing_to_boot_ends_at_its_limit() {
    let mut s = shop("real", "");
    for arch in ["x86_64", "aarch64", "riscv64"] {
        fs::remove_file(s.b.at(&format!("bin/qemu-system-{arch}"))).unwrap();
    }
    let has = Command::new("qemu-system-x86_64").arg("--version").output().is_ok();
    let firmware = ["OVMF/OVMF_CODE_4M.fd", "edk2/x64/OVMF_CODE.4m.fd", "OVMF/OVMF_CODE.fd"]
        .iter()
        .any(|f| fs::exists(format!("/usr/share/{f}")).unwrap());
    if !has || !firmware {
        return;
    }
    fs::write(s.b.at("blank.img"), vec![0; 1 << 20]).unwrap();
    for (key, value) in [
        ("SILICA_FW_ROOT", ""),
        ("SILICA_FW_TIMEOUT", "12"),
        ("SILICA_FW_RETRIED", "1"),
    ] {
        set(&mut s, key, value);
    }
    let shot = ["--screendump", "real.ppm", "--screendump-after", "4"];
    let args = ["--image", "blank.img", "--serial", "serial.log", "--timeout", "12"];
    is(&s.run(&[&args[..], &shot].concat()), 124, 1);
    assert!(s.b.at("serial.log").exists());
    assert!(s.read("real.ppm").starts_with("P6"));
    assert!(s.read("serial.log.monitor").contains("RIP="));
}
