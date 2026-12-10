#!/usr/bin/env bash
# Build an image and boot it in QEMU (serial console to stdout), or produce a
# bare-metal production UEFI disk image ready to flash to a USB stick.
#   boot.sh [--arch x86_64|aarch64] [--system [--root <program>]] [--desktop [--gui | --vnc <addr>]] [--cmdline "<kernel command line>"] [--test <in-OS test>] [--smp <n>] [--mem <MiB>] [--timeout <s>] [--cpu <model>]
#   boot.sh --bare-metal-image <out.img> [--desktop] [--arch x86_64|aarch64] [--cmdline "<kernel command line>"]
# --test NAME is short for --cmdline test=NAME. --system boots the system
# image (root task: the system repository's init) instead of the kernel's
# test image; --root names another program of that repository as the root
# task (systest: the tests between programs).
# --desktop builds the M6 desktop image profile; with --gui or --vnc <addr> it
# launches an interactive QEMU desktop VM with display, USB input, audio, and network.
# --bare-metal-image writes a production image (zero `harness`, DMAR RMRR
# reserved, GOP framebuffer + serial) to <out.img> without booting QEMU.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
cmdline="" pass=() builder=build_image root=init arch=x86_64 bare_out="" bare_builder=build_server_image desktop_mode=0 gui_mode=0 vnc_addr=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cmdline) [ $# -ge 2 ] || die "--cmdline needs a value"; cmdline=$2; shift 2 ;;
    --test) [ $# -ge 2 ] || die "--test needs a name"; cmdline="test=$2"; shift 2 ;;
    --arch) [ $# -ge 2 ] || die "--arch needs a value"; arch=$2; shift 2 ;;
    --system) builder=build_system_image; shift ;;
    --desktop) desktop_mode=1; bare_builder=build_desktop_image; shift ;;
    --gui) gui_mode=1; shift ;;
    --vnc) [ $# -ge 2 ] || die "--vnc needs an address (e.g. 127.0.0.1:0)"; vnc_addr=$2; gui_mode=1; shift 2 ;;
    --bare-metal-image) [ $# -ge 2 ] || die "--bare-metal-image needs an output path"; bare_out=$2; shift 2 ;;
    --root) [ $# -ge 2 ] || die "--root needs a program name"; root=$2; shift 2 ;;
    --smp|--mem|--timeout|--cpu) [ $# -ge 2 ] || die "$1 needs a value"; pass+=("$1" "$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
new_run
log=$RUN/build.log
if [ -n "$bare_out" ]; then
  img=$("$bare_builder" "$arch" "$log" "$cmdline") || {
    for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
    die "bare-metal image build failed (logs: $log*)"
  }
  mkdir -p "$(dirname "$bare_out")"
  cp "$img" "$bare_out" || die "cannot write $bare_out"
  sha=$(sha256sum "$bare_out" | awk '{print $1}')
  sz=$(stat -c %s "$bare_out")
  echo "BARE-METAL IMAGE: $bare_out ($sz bytes, arch=$arch, sha256=$sha)"
  echo "  Flash USB:  sudo dd if=$bare_out of=/dev/sdX bs=4M conv=fsync status=progress"
  echo "  Pre-flight: 64-bit UEFI (no CSM), VT-d/IOMMU enabled, Secure Boot off (or enroll boot key), GOP display or 115200 8N1 serial."
  exit 0
fi
if [ "$desktop_mode" = 1 ]; then
  img=$(build_desktop_image "$arch" "$log" "$cmdline") || {
    for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
    die "desktop image build failed (logs: $log*)"
  }
  if [ "$gui_mode" = 1 ]; then
    disp="vnc=127.0.0.1:0"
    if [ -n "$vnc_addr" ]; then
      disp="vnc=$vnc_addr"
    elif qemu-system-x86_64 -display help 2>&1 | grep -qx 'gtk'; then
      disp="gtk"
    elif qemu-system-x86_64 -display help 2>&1 | grep -qx 'sdl'; then
      disp="sdl"
    fi
    gfx=(--vga std)
    if qemu-system-x86_64 -device help 2>&1 | grep -q 'name "virtio-gpu-pci"'; then
      gfx=(--device virtio-gpu-pci,max_outputs=1,disable-legacy=on,iommu_platform=on)
    fi
    echo "SILICA DESKTOP VM: display=$disp (login: silica / silica)"
    case "$disp" in vnc=*) echo "  Connect VNC viewer to ${disp#vnc=} (port 5900 for :0)" ;; esac
    "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$RUN/serial.log" \
      --display "$disp" "${gfx[@]}" --no-exit-device --smp 4 --mem 512 --timeout 3600 \
      --device qemu-xhci,id=xhci --device usb-kbd,bus=xhci.0 --device usb-tablet,bus=xhci.0 \
      --audiodev none,id=snd0 --device ich9-intel-hda --device hda-duplex,audiodev=snd0 \
      --net user "${pass[@]+"${pass[@]}"}"; rc=$?
    cat "$RUN/serial.log"
    exit $rc
  fi
  "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$RUN/serial.log" --no-exit-device --smp 2 --mem 512 --vga std "${pass[@]+"${pass[@]}"}"; rc=$?
  cat "$RUN/serial.log"
  exit $rc
fi
img=$($builder "$arch" "$log" "$cmdline" "$root") || {
  for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
  die "image build failed (logs: $log*)"
}
"$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$RUN/serial.log" "${pass[@]+"${pass[@]}"}"; rc=$?
cat "$RUN/serial.log"
exit $rc
