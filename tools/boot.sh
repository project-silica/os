#!/usr/bin/env bash
# Build an image and boot it in QEMU (serial console to stdout), or produce a
# bare-metal production UEFI disk image ready to flash to a USB stick.
#   boot.sh [--arch x86_64|aarch64] [--system [--root <program>]] [--cmdline "<kernel command line>"] [--test <in-OS test>] [--smp <n>] [--mem <MiB>] [--timeout <s>] [--cpu <model>]
#   boot.sh --bare-metal-image <out.img> [--desktop] [--arch x86_64|aarch64] [--cmdline "<kernel command line>"]
# --test NAME is short for --cmdline test=NAME. --system boots the system
# image (root task: the system repository's init) instead of the kernel's
# test image; --root names another program of that repository as the root
# task (systest: the tests between programs).
# --bare-metal-image writes a production image (zero `harness`, DMAR RMRR
# reserved, GOP framebuffer + serial) to <out.img> without booting QEMU.
# Add --desktop to build the M6 desktop image profile.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
cmdline="" pass=() builder=build_image root=init arch=x86_64 bare_out="" bare_builder=build_server_image
while [ $# -gt 0 ]; do
  case "$1" in
    --cmdline) [ $# -ge 2 ] || die "--cmdline needs a value"; cmdline=$2; shift 2 ;;
    --test) [ $# -ge 2 ] || die "--test needs a name"; cmdline="test=$2"; shift 2 ;;
    --arch) [ $# -ge 2 ] || die "--arch needs a value"; arch=$2; shift 2 ;;
    --system) builder=build_system_image; shift ;;
    --desktop) bare_builder=build_desktop_image; shift ;;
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
img=$($builder "$arch" "$log" "$cmdline" "$root") || {
  for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
  die "image build failed (logs: $log*)"
}
"$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$RUN/serial.log" "${pass[@]+"${pass[@]}"}"; rc=$?
cat "$RUN/serial.log"
exit $rc
