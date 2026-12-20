#!/usr/bin/env bash
# Build an image and boot it in QEMU (serial console to stdout), or produce a
# bare-metal production UEFI disk image ready to flash to a USB stick.
#   boot.sh [--arch amd64|aarch64] [--system [--root <program>]] [--desktop [--gui | --vnc <addr>] [--gpu-3d | --gpu-2d] [--resolution <w>x<h>]] [--cmdline "<kernel command line>"] [--test <in-OS test>] [--smp <n>] [--mem <MiB>] [--timeout <s>] [--cpu <model>]
#   boot.sh --bare-metal-image <out.img> [--desktop] [--arch amd64|aarch64] [--cmdline "<kernel command line>"]
# --test NAME is short for --cmdline test=NAME. --system boots the system
# image (root task: the system repository's init) instead of the kernel's
# test image; --root names another program of that repository as the root
# task (systest: the tests between programs).
# --desktop builds the M6 desktop image profile; with --gui or --vnc <addr> it
# launches an interactive QEMU desktop VM with display, USB input, audio, and network.
# That machine is kept in target/desktop-vm across boots (its data disk: what
# is installed stays installed), its screen is --resolution (1920x1080 unless
# given), its GPU the host's where the host has one to share (--gpu-3d: or
# fail; --gpu-2d: a plain display), and every signed bundle in target/bundles ($SILICA_BUNDLES) is
# trusted and installed on it, servo's silica-browser.pkg among them. Its first
# boot is set up with the demo login: user silica, passphrase silica (typed
# into the first-boot screen once the session manager says it is unset).
# --bare-metal-image writes a production image (zero `harness`, DMAR RMRR
# reserved, GOP framebuffer + serial) to <out.img> without booting QEMU.
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"
cmdline="" pass=() builder=build_image root=init arch=amd64 bare_out="" bare_builder=build_server_image desktop_mode=0 gui_mode=0 vnc_addr="" resolution=1920x1080 gpu_3d=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cmdline) [ $# -ge 2 ] || die "--cmdline needs a value"; cmdline=$2; shift 2 ;;
    --test) [ $# -ge 2 ] || die "--test needs a name"; cmdline="test=$2"; shift 2 ;;
    --arch) [ $# -ge 2 ] || die "--arch needs a value"; arch=$2; shift 2 ;;
    --system) builder=build_system_image; shift ;;
    --desktop) desktop_mode=1; bare_builder=build_desktop_image; shift ;;
    --gui) gui_mode=1; shift ;;
    --vnc) [ $# -ge 2 ] || die "--vnc needs an address (e.g. 127.0.0.1:0)"; vnc_addr=$2; gui_mode=1; shift 2 ;;
    --gpu-3d) gpu_3d=1; shift ;;
    --gpu-2d) gpu_3d=0; shift ;;
    --resolution) [[ ${2:-} =~ ^[1-9][0-9]{2,3}x[1-9][0-9]{2,3}$ ]] || die "--resolution needs <width>x<height> (e.g. 2560x1440)"; resolution=$2; shift 2 ;;
    --bare-metal-image) [ $# -ge 2 ] || die "--bare-metal-image needs an output path"; bare_out=$2; shift 2 ;;
    --root) [ $# -ge 2 ] || die "--root needs a program name"; root=$2; shift 2 ;;
    --smp|--mem|--timeout|--cpu) [ $# -ge 2 ] || die "$1 needs a value"; pass+=("$1" "$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
case "$arch" in amd64|aarch64) ;; *) die "expected --arch amd64 or aarch64" ;; esac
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
if [ "$desktop_mode" = 1 ] && [ "$gui_mode" = 1 ]; then
  # The interactive desktop machine is one machine, kept across boots in
  # $OUTBASE/desktop-vm: its data disk (the package store's volume: what is
  # installed stays installed), its UEFI variables, and the key of its owner
  # (this host) for remote management. Every bundle under $SILICA_BUNDLES
  # (default $OUTBASE/bundles, where servo's packaging/pack.sh puts
  # silica-browser.pkg) is trusted by the image (its pkg.keys) and installed
  # through the machine's remote management service (`silica-remote
  # install`) once the machine is up: only files the store lacks are sent.
  vm=$OUTBASE/desktop-vm bundles=${SILICA_BUNDLES:-$OUTBASE/bundles}
  mkdir -p "$vm" || die "cannot make $vm"
  rmt=$(host_tool silica-remote "$log.remote") || die "silica-remote did not build (log: $log.remote)"
  gptdisk=$(host_tool gptdisk "$log.gpt") || die "gptdisk did not build (log: $log.gpt)"
  [ -f "$vm/owner.key" ] || "$rmt" keygen "$vm/owner.key" >/dev/null || die "silica-remote keygen failed"
  printf '# this host, the desktop machine'\''s owner: it installs software\n%s host observe+packages idle=3600\n' \
    "$("$rmt" public "$vm/owner.key")" >"$vm/owners" || die "cannot write $vm/owners"
  : >"$vm/pkg.keys"
  installs=()
  for b in "$bundles"/*.pkg; do
    [ -f "$b/manifest" ] && [ -f "$b/sig" ] && [ -f "$b/pkg.keys" ] || continue
    installs+=("$b")
    # Each signer once: the files are whole keys, compared byte for byte.
    k=$(cksum <"$b/pkg.keys" | cut -d' ' -f1)
    grep -qx "$k" "$vm/pkg.keys.signers" 2>/dev/null || { cat "$b/pkg.keys" >>"$vm/pkg.keys" && echo "$k" >>"$vm/pkg.keys.signers"; }
  done
  rm -f "$vm/pkg.keys.signers"
  files="remote.owners=$vm/owners"
  [ -s "$vm/pkg.keys" ] && files+=" pkg.keys=$vm/pkg.keys"
  img=$(SYSTEM_FILES="$files" build_desktop_image "$arch" "$log" "$cmdline") || {
    for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
    die "desktop image build failed (logs: $log*)"
  }
  [ -f "$vm/data.img" ] || "$gptdisk" "$vm/data.img" data 4096 >/dev/null || die "cannot make the data disk $vm/data.img"
  # On a Wayland desktop the screen is QEMU's headless one, shown in a
  # window of its own (vmview): QEMU's GTK window cannot show GL output there.
  disp="vnc=127.0.0.1:0"
  if [ -n "$vnc_addr" ]; then
    disp="vnc=$vnc_addr"
  elif [ -n "${WAYLAND_DISPLAY:-}" ]; then
    disp="view"
  elif "$QEMU_AMD64" -display help 2>&1 | grep -qx 'gtk'; then
    disp="gtk"
  elif "$QEMU_AMD64" -display help 2>&1 | grep -qx 'sdl'; then
    disp="sdl"
  fi
  # Seed the virtual head from --resolution. Later changes arrive through
  # the GPU's configuration interrupt or the active session's Displays pane.
  w=${resolution%x*} h=${resolution#*x}
  # The host's GPU, unless it has none for guests or --gpu-2d says not to.
  why="asked for"
  if [ "$gpu_3d" != 0 ]; then
    if why=$(host_3d); then gpu_3d=1
    elif [ "$gpu_3d" = 1 ]; then die "--gpu-3d: $why"
    else gpu_3d=0; fi
  fi
  if [ "$gpu_3d" = 1 ]; then
    gpu=(--gpu-3d "xres=$w,yres=$h")
    case "$disp" in
      vnc=*) gpu+=(--display egl-headless --vnc "${disp#vnc=}") ;;
      view) gpu+=(--display egl-headless --vnc "unix:$RUN/vnc.sock,lock-key-sync=off") ;;
      *) gpu+=(--display "$disp,gl=on") ;;
    esac
  else
    echo "boot.sh: a machine without 3D graphics ($why)"
    case "$disp" in
      view) gpu=(--display none --vnc "unix:$RUN/vnc.sock,lock-key-sync=off") ;;
      *) gpu=(--display "$disp") ;;
    esac
    gpu+=(--device "virtio-gpu-pci,xres=$w,yres=$h,edid=on,disable-legacy=on,iommu_platform=on")
  fi
  mem=4096
  for ((i = 0; i < ${#pass[@]}; i++)); do [ "${pass[i]}" = --mem ] && mem=${pass[i + 1]}; done
  port=$(host_ports 1) || die "no free host port for remote management"
  vmwin="" vmview=""
  qemu_env=()
  qemu_ready=()
  if [ "$disp" = view ]; then
    vmview=$(host_tool vmview "$log.vmview") || die "vmview did not build (log: $log.vmview)"
    qemu_ready=(--ready "$RUN/vm.ready")
  elif [[ "$disp" == gtk* ]] && [ -n "${DISPLAY:-}" ]; then
    vmwin=$(host_tool vmwindow "$log.vmwindow") || die "vmwindow did not build (log: $log.vmwindow)"
    qemu_env=(env "GDK_BACKEND=${GDK_BACKEND:-x11}")
    qemu_ready=(--ready "$RUN/vm.ready")
  fi
  echo "SILICA DESKTOP VM: display=$disp ${w}x${h}, ${mem} MiB, kept in $vm (log in: user silica, passphrase silica)"
  case "$disp" in vnc=*) echo "  Connect VNC viewer to ${disp#vnc=} (port 5900 for :0)" ;; esac
  "${qemu_env[@]+"${qemu_env[@]}"}" "$TOOLS/qemu.sh" --arch "$arch" --image "$img" --serial "$RUN/serial.log" \
    "${gpu[@]}" "${qemu_ready[@]+"${qemu_ready[@]}"}" --vga none --no-exit-device --smp 4 --timeout 86400 \
    --vars "$vm/vars.fd" --disk "$vm/data.img" \
    --type 'sessiond: ready \(configured.false=silica\nsilica\n' \
    --device qemu-xhci,id=xhci --device usb-kbd,bus=xhci.0 --device usb-tablet,bus=xhci.0 \
    --audiodev none,id=snd0 --device ich9-intel-hda --device hda-duplex,audiodev=snd0 \
    --net "user:$port-22" "${pass[@]+"${pass[@]}"}" --mem "$mem" &
  qemu=$!
  if [ -n "$vmview" ]; then
    "$vmview" "$RUN/vm.ready" "$RUN/vnc.sock" "Silica" &
  fi
  if [ -n "$vmwin" ]; then
    "$vmwin" "$RUN/vm.ready" "$w" "$h" "$RUN/serial.log" &
  fi
  # Install what is not installed, once the machine says its key (made on
  # the machine; its owner learns it from the machine's console).
  if [ ${#installs[@]} -gt 0 ]; then
    machine=""
    for i in $(seq 1800); do
      machine=$([ -f "$RUN/serial.log" ] && tr -d '\r' <"$RUN/serial.log" | sed -n 's/^remote: listening on port 22 .*this machine.s key is \([0-9a-f]\{64\}\)$/\1/p' | head -n 1)
      [ -n "$machine" ] && break
      kill -0 $qemu 2>/dev/null || break
      sleep 0.1
    done
    if [ -z "$machine" ]; then
      echo "boot.sh: the machine's remote management did not start: nothing installed (serial: $RUN/serial.log)" >&2
    else
      for b in "${installs[@]}"; do
        "$rmt" -i "$vm/owner.key" -m "$machine" "127.0.0.1:$port" install "$b" 2>&1 | sed "s/^/boot.sh: /"
        [ "${PIPESTATUS[0]}" = 0 ] || echo "boot.sh: $(basename "$b") was not installed" >&2
      done
    fi
  fi
  wait $qemu; rc=$?
  exit $rc
fi
if [ "$desktop_mode" = 1 ]; then
  img=$(build_desktop_image "$arch" "$log" "$cmdline") || {
    for f in "$log" "$log".*; do [ -f "$f" ] && grep -E -A12 '^(error|warning)' "$f" | head -80; done
    die "desktop image build failed (logs: $log*)"
  }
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
