use crate::bench::{Bench, Ran};
use std::fs;

const LIB: &str = r#"build() {
  echo "$*" >>"$FX/built"
  [ -z "${SYSTEM_FILES:-}" ] || echo "files $SYSTEM_FILES" >>"$FX/built"
  [ -z "${BROKEN:-}" ] || { printf 'fine\nerror: no such crate\n' >"$3.kernel"; return 1; }
  echo image >"$FX/$1.img"; echo "$FX/$1.img"
}
build_image() { build plain "$@"; }
build_system_image() { build system "$@"; }
build_desktop_image() { build desktop "$@"; }
build_server_image() { build server "$@"; }
host_tool() { echo "$FX/bin/$1"; }
host_ports() { echo 2222; }
host_3d() { [ -z "${NO_3D:-}" ] || { echo "no KVM here"; return 1; }; }
"#;
const QEMU: &str = r#"printf '%s\n' "$@" >"$FX/argv"
echo "GDK_BACKEND=${GDK_BACKEND:-}" >"$FX/environment"
while [ $# -gt 0 ]; do [ "$1" != --serial ] || serial=$2; shift; done
printf 'silica: started\r\n' >"$serial"
[ -z "${KEY:-}" ] || printf "remote: listening on port 22 (all), this machine's key is %s\r\n" "$KEY" >>"$serial"
[ -z "${KEY:-}" ] || for _ in $(seq 200); do [ "$(grep -c install "$FX/remote")" -lt "$BUNDLES" ] || break; sleep 0.05; done
exit "${ENDS:-0}"
"#;
const REMOTE: &str = r#"echo "$*" >>"$FX/remote"
case "$1" in
  keygen) echo secret >"$2" ;;
  public) echo "ed25519 owner" ;;
  *) echo "installed $(basename "$7")"; case "$7" in *bad*) exit 1 ;; esac ;;
esac
"#;

fn shop(name: &str, set: &[(&str, &str)]) -> Bench {
    let mut b = Bench::new(&format!("boot-{name}"));
    b.build_lib(LIB);
    b.script("ws/os/tools/qemu.sh", QEMU);
    b.script("bin/silica-remote", REMOTE);
    b.script(
        "bin/gptdisk",
        "echo \"$*\" >>\"$FX/gptdisk\"\nprintf 'a disk\\n' >\"$1\"\n",
    );
    b.script("bin/qemu-system-x86_64", "printf 'Available:\\nnone\\ngtk\\nsdl\\n'\n");
    for viewer in ["vmview", "vmwindow"] {
        b.script(
            &format!("bin/{viewer}"),
            &format!("printf '%s\\n' \"$@\" >\"$FX/{viewer}\"\n"),
        );
    }
    let path = format!("{}:{}", b.path("bin"), std::env::var("PATH").unwrap());
    for (key, value) in [("PATH", path), ("FX", b.path("")), ("SILICA_CONTAINED", "1".into())] {
        b.env.push((key.into(), value));
    }
    b.env.extend(set.iter().map(|(k, v)| (k.to_string(), v.to_string())));
    b
}

fn boot(b: &Bench, args: &[&str]) -> Ran {
    b.run(&[&["boot"], args].concat())
}

fn read(b: &Bench, file: &str) -> String {
    fs::read_to_string(b.at(file)).unwrap_or_default()
}

fn given(b: &Bench, flag: &str) -> Vec<String> {
    let argv = read(b, "argv");
    let argv: Vec<&str> = argv.lines().collect();
    let pairs = argv.windows(2).filter(|p| p[0] == flag);
    pairs.map(|p| p[1].to_string()).collect()
}

fn waited(b: &Bench, file: &str) -> String {
    for _ in 0..200 {
        let text = read(b, file);
        if !text.is_empty() {
            return text;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    panic!("{file} was never written");
}

fn bundle(b: &Bench, name: &str, key: &str) {
    for (file, text) in [("manifest", "m"), ("sig", "s"), ("pkg.keys", key)] {
        b.write(&format!("ws/target/bundles/{name}/{file}"), text);
    }
}

#[test]
fn an_image_is_built_booted_and_its_output_shown() {
    let b = shop("plain", &[]);
    let ran = boot(&b, &["--test", "caps", "--smp", "3", "--mem", "512"]);
    assert_eq!((ran.code, ran.out.as_str()), (0, "silica: started\r\n"));
    let built = read(&b, "built");
    assert!(built.starts_with("plain amd64 /"), "{built}");
    assert!(built.ends_with("build.log test=caps init\n"), "{built}");
    assert_eq!(given(&b, "--image"), [format!("{}/plain.img", b.path(""))]);
    assert_eq!(
        (given(&b, "--smp"), given(&b, "--mem")),
        (vec!["3".into()], vec!["512".into()])
    );
    let ran = boot(
        &b,
        &["--system", "--arch", "aarch64", "--root", "x", "--cmdline", "a b"],
    );
    assert_eq!(ran.code, 0);
    let built = read(&b, "built");
    let last = built.lines().last().unwrap();
    assert!(
        last.starts_with("system aarch64 /") && last.ends_with(" a b x"),
        "{last}"
    );
}

#[test]
fn a_guest_that_fails_ends_the_tool_with_its_status() {
    let b = shop("ends", &[("ENDS", "124")]);
    let ran = boot(&b, &[]);
    assert_eq!((ran.code, ran.out.as_str()), (124, "silica: started\r\n"));
}

#[test]
fn a_build_that_fails_shows_why() {
    let b = shop("broken", &[("BROKEN", "1")]);
    let ran = boot(&b, &["--desktop"]);
    assert_eq!(ran.code, 2);
    let want = "error: no such crate\nERROR: boot: desktop image build failed (logs: ";
    assert!(ran.out.starts_with(want), "{}", ran.out);
    assert!(!b.at("argv").exists());
}

#[test]
fn an_image_for_real_hardware_is_written_with_its_sum() {
    let b = shop("bare", &[]);
    let ran = boot(&b, &["--bare-metal-image", "out/usb.img"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    assert_eq!(read(&b, "out/usb.img"), "image\n");
    let sum = crate::bench::sum(b"image\n");
    let want = format!("BARE-METAL IMAGE: out/usb.img (6 bytes, arch=amd64, sha256={sum})\n");
    assert!(ran.out.starts_with(&want), "{}", ran.out);
    assert!(read(&b, "built").starts_with("server "));
    assert_eq!(boot(&b, &["--desktop", "--bare-metal-image", "usb.img"]).code, 0);
    assert!(read(&b, "built").contains("\ndesktop "));
    assert!(!b.at("argv").exists(), "nothing is booted");
}

#[test]
fn the_desktop_machine_keeps_its_keys_disk_and_bundles() {
    let key = "0a".repeat(32);
    let b = shop("window", &[("KEY", &key), ("BUNDLES", "3")]);
    bundle(&b, "a.pkg", "key one\n");
    bundle(&b, "b.pkg", "key one\n");
    bundle(&b, "bad.pkg", "key two\n");
    b.write("ws/target/bundles/half.pkg/manifest", "m");
    let ran = boot(&b, &["--desktop", "--vnc", "127.0.0.1:3", "--resolution", "1280x720"]);
    assert_eq!(ran.code, 0, "{}", ran.out);
    let vm = b.path("ws/target/desktop-vm");
    assert_eq!(read(&b, "ws/target/desktop-vm/pkg.keys"), "key one\nkey two\n");
    let owners = read(&b, "ws/target/desktop-vm/owners");
    assert!(owners.ends_with("\ned25519 owner host observe+packages idle=3600\n"));
    let files = format!("files remote.owners={vm}/owners pkg.keys={vm}/pkg.keys\n");
    assert!(read(&b, "built").ends_with(&files));
    assert_eq!(read(&b, "gptdisk"), format!("{vm}/data.img data 4096\n"));
    assert_eq!(given(&b, "--gpu-3d"), ["xres=1280,yres=720"]);
    assert_eq!(given(&b, "--display"), ["egl-headless"]);
    assert_eq!(given(&b, "--vnc"), ["127.0.0.1:3"]);
    assert_eq!(given(&b, "--net"), ["user:2222-22"]);
    assert_eq!(given(&b, "--mem"), ["4096"]);
    assert_eq!(given(&b, "--disk"), [format!("{vm}/data.img")]);
    assert!(given(&b, "--ready").is_empty());
    let remote = read(&b, "remote");
    let install = format!("-i {vm}/owner.key -m {key} 127.0.0.1:2222 install ");
    assert_eq!(remote.matches(&install).count(), 3, "{remote}");
    for line in [
        "SILICA DESKTOP VM: display=vnc=127.0.0.1:3 1280x720, 4096 MiB, kept in ",
        "  Connect VNC viewer to 127.0.0.1:3 (port 5900 for :0)\n",
        "boot.sh: installed a.pkg\n",
        "boot.sh: bad.pkg was not installed\n",
    ] {
        assert!(ran.out.contains(line), "{line}: {}", ran.out);
    }
    fs::remove_dir_all(b.at("ws/target/bundles")).unwrap();
    assert_eq!(boot(&b, &["--desktop", "--vnc", "x"]).code, 0);
    assert_eq!(read(&b, "remote").matches("keygen").count(), 1, "the key is kept");
    assert_eq!(read(&b, "gptdisk").lines().count(), 1, "the disk is kept");
}

#[test]
fn a_machine_without_remote_management_is_told() {
    let b = shop("unmanaged", &[]);
    bundle(&b, "a.pkg", "key\n");
    let ran = boot(&b, &["--desktop", "--gui", "--gpu-2d"]);
    assert_eq!(ran.code, 0);
    assert!(ran.out.contains("nothing installed (serial: "), "{}", ran.out);
    assert!(!read(&b, "remote").contains("install"));
}

#[test]
fn the_window_fits_the_hosts_display() {
    let b = shop("wayland", &[("WAYLAND_DISPLAY", "wayland-0")]);
    assert_eq!(boot(&b, &["--desktop", "--gui"]).code, 0);
    assert_eq!(given(&b, "--display"), ["egl-headless"]);
    let view = given(&b, "--vnc").remove(0);
    assert!(view.starts_with("unix:/") && view.ends_with("/vnc.sock,lock-key-sync=off"));
    let shown = waited(&b, "vmview");
    assert!(
        shown.contains("/vm.ready\n") && shown.ends_with("/vnc.sock\nSilica\n"),
        "{shown}"
    );
    let b = shop("x11", &[("DISPLAY", ":0")]);
    assert_eq!(boot(&b, &["--desktop", "--gui"]).code, 0);
    assert_eq!(given(&b, "--display"), ["gtk,gl=on"]);
    assert_eq!(read(&b, "environment"), "GDK_BACKEND=x11\n");
    let shown = waited(&b, "vmwindow");
    assert!(shown.contains("/vm.ready\n1920\n1080\n/"), "{shown}");
    let b = shop("neither", &[]);
    assert_eq!(boot(&b, &["--desktop", "--gui"]).code, 0);
    assert!(given(&b, "--ready").is_empty());
}

#[test]
fn a_host_without_3d_boots_without_it_unless_it_was_asked_for() {
    let b = shop("flat", &[("NO_3D", "1")]);
    let ran = boot(&b, &["--desktop", "--vnc", "x"]);
    assert_eq!(ran.code, 0);
    assert!(
        ran.out
            .contains("boot.sh: a machine without 3D graphics (no KVM here)\n")
    );
    assert_eq!(given(&b, "--display"), ["vnc=x"]);
    let gpu = "virtio-gpu-pci,xres=1920,yres=1080,edid=on,disable-legacy=on,iommu_platform=on";
    assert!(given(&b, "--device").contains(&gpu.into()));
    let ran = boot(&b, &["--desktop", "--gui", "--gpu-3d"]);
    let want = "ERROR: boot: --gpu-3d: no KVM here\n";
    assert_eq!((ran.code, ran.out.as_str()), (2, want));
}

#[test]
fn mistakes_are_told_before_anything_is_built() {
    let b = shop("mistakes", &[]);
    let wrong: [&[&str]; 7] = [
        &["--bogus"],
        &["--cmdline"],
        &["--test"],
        &["--smp"],
        &["--arch", "sparc"],
        &["--resolution", "99x100"],
        &["--vnc"],
    ];
    for args in wrong {
        let ran = boot(&b, args);
        assert_eq!(ran.code, 2, "{args:?}");
        assert!(ran.out.starts_with("ERROR: boot: "), "{}", ran.out);
    }
    assert!(!b.at("built").exists());
}
