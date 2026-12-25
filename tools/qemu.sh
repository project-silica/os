#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
user_forwards() {
  local spec=${1#user} f out=""
  spec=${spec#:}
  [ -n "$spec" ] || return 0
  for f in ${spec//,/ }; do
    [[ "$f" =~ ^[0-9]+-[0-9]+$ ]] || die "--net user: a forward is <host port>-<guest port>, not $f"
    out+=",hostfwd=tcp:127.0.0.1:${f%-*}-:${f#*-}"
  done
  printf '%s' "$out"
}

orig_args=("$@")
nvme_props="" nvme_ns=() drives=() nvme_snapshot=on
traced=() qmp=""
varsfile="" no_rng="" tpm="" cport="" maxcpus="" cpu_model="" disk_props="" emulator="" hotplug="" net="" capture="" arch=amd64 el2="" plic="" image="" serial="" timeout=60 quiet=0 nic=virtio shot="" shot_after=5 smp=1 mem=256 pin="" stamp="" iommu=default memfd_share="" gpu_3d="" devices=() until="" exitdev=1 noreboot=-no-reboot nvme="" disk2="" on=() typing=() port_typing=() display_arg="none" vga_arg="" ready=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch|--image|--serial|--timeout|--quiet|--nic|--screendump|--screendump-after|--smp|--mem|--pin|--stamp|--device|--object|--audiodev|--until|--nvme|--disk|--on|--type|--net|--capture|--hotplug|--emulator|--disk-props|--console-port|--port-type|--cpu|--maxcpus|--vars|--tpm|--display|--vnc|--gpu-3d|--vga|--ready|--iommu)
      [ $# -ge 2 ] || die "$1 needs a value" ;;
  esac
  case "$1" in
    --arch) arch=$2; shift 2 ;;
    --display) display_arg=$2; shift 2 ;;
    --vnc) devices+=(-vnc "$2"); shift 2 ;;
    --gpu-3d)
      gpu_3d=1 memfd_share=1
      devices+=(-device "virtio-gpu-gl-pci,venus=on,blob=on,hostmem=256M,edid=on,disable-legacy=on,iommu_platform=on${2:+,$2}"); shift 2 ;;
    --vga) vga_arg=$2; shift 2 ;;
    --ready) ready=$2; shift 2 ;;
    --qmp) qmp=qmp.sock; shift ;;
    --el2) el2=1; shift ;;
    --plic) plic=1; shift ;;
    --cpu) cpu_model=$2; shift 2 ;;
    --maxcpus) maxcpus=$2; shift 2 ;;
    --image) image=$2; shift 2 ;;
    --serial) serial=$2; shift 2 ;;
    --timeout) timeout=$2; shift 2 ;;
    --quiet) quiet=$2; shift 2 ;;
    --nic) nic=$2; shift 2 ;;
    --screendump) shot=$2; shift 2 ;;
    --screendump-after) shot_after=$2; shift 2 ;;
    --smp) smp=$2; shift 2 ;;
    --mem) mem=$2; shift 2 ;;
    --pin) pin=$2; shift 2 ;;
    --stamp) stamp=$2; shift 2 ;;
    --no-iommu) iommu=""; shift ;;
    --iommu) iommu=$2; shift 2 ;;
    --memfd-share) memfd_share=1; shift ;;
    --no-exit-device) exitdev=""; shift ;;
    --reboot) noreboot=""; shift ;;
    --device) devices+=(-device "$2"); shift 2 ;;
    --object) devices+=(-object "$2"); shift 2 ;;
    --audiodev) devices+=(-audiodev "$2"); shift 2 ;;
    --until) until=$2; shift 2 ;;
    --nvme) nvme=$2; shift 2 ;;
    --net) net=$2; shift 2 ;;
    --capture) capture=$2; shift 2 ;;
    --hotplug) hotplug=$2; shift 2 ;;
    --console-port) cport=$2; shift 2 ;;
    --vars) varsfile=$2; shift 2 ;;
    --no-rng) no_rng=1; shift ;;
    --tpm) tpm=$2; shift 2 ;;
    --port-type) port_typing+=("$2"); shift 2 ;;
    --emulator) emulator=$2; shift 2 ;;
    --disk-props) disk_props=$2; shift 2 ;;
    --disk) disk2=$2; shift 2 ;;
    --nvme-disk) [ $# -ge 2 ] || die "$1 needs a value"; nvme=$2 nvme_snapshot=off; shift 2 ;;
    --nvme-props) [ $# -ge 2 ] || die "$1 needs a value"; nvme_props=$2; shift 2 ;;
    --nvme-ns) [ $# -ge 2 ] || die "$1 needs a value"; nvme_ns+=("$2"); shift 2 ;;
    --drive) [ $# -ge 2 ] && [[ $2 == ?*=?* ]] || die "--drive needs <id>=<disk image>"; drives+=("$2"); shift 2 ;;
    --on) on+=("$2"); shift 2 ;;
    --trace) traced+=("$2"); shift 2 ;;
    --type) typing+=("$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -n "$image" ] || die "--image is required"
[ -z "$qmp" ] || [ -n "$ready" ] || die "--qmp requires --ready"
[ -f "$image" ] || die "image $image not found"
for n in "$timeout" "$quiet" "$shot_after" "$smp" "$mem"; do
  case "$n" in ''|*[!0-9]*) die "not a number: $n" ;; esac
done
[ "$timeout" -ge 1 ] && [ "$smp" -ge 1 ] && [ "$mem" -ge 1 ] || die "--timeout, --smp and --mem must be at least 1"
new_run
[ -n "$serial" ] || serial=$RUN/serial.log
[ -n "$stamp" ] || [ -z "${SILICA_STAMP:-}" ] || stamp=$serial.stamps

code=$(firmware_of "$arch" code) || die "no UEFI firmware for $arch (run tools/init.sh)"
vars=$(firmware_of "$arch" vars) || die "no UEFI variable store for $arch"
if [ -n "$varsfile" ]; then
  [ -f "$varsfile" ] || cp "$vars" "$varsfile" || die "cannot make the variable store $varsfile"
  ln -sf "$(realpath "$varsfile")" "$RUN/vars.fd"
else
  cp "$vars" "$RUN/vars.fd"
fi
mon=monitor.sock
for v in image serial shot stamp nvme disk2 hotplug tpm cport ready; do
  case "${!v}" in ''|/*) ;; *) printf -v "$v" '%s' "$PWD/${!v}" ;; esac
done
for k in "${!drives[@]}"; do
  d=${drives[$k]#*=}; [ -f "$d" ] || die "--drive: image $d not found"
  case "$d" in /*) ;; *) drives[$k]="${drives[$k]%%=*}=$PWD/$d" ;; esac
done
nicprops=""; case "$nic" in *,*) nicprops=,${nic#*,}; nic=${nic%%,*} ;; esac
case "$nic" in
  virtio) nicdev=virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on ;;
  e1000e) nicdev=e1000e,netdev=net0 ;;
  *) die "--nic: virtio or e1000e, not $nic" ;;
esac
nicdev=$nicdev$nicprops
case "$arch:$iommu" in
  amd64:default) iommu=vtd ;;
  aarch64:default | riscv64:default) iommu="" ;;
  *: | amd64:vtd | amd64:amd | amd64:amd,* | aarch64:smmuv3 | riscv64:riscv | riscv64:riscv,*) ;;
  *) die "--iommu: vtd or amd on amd64, smmuv3 on aarch64, riscv on riscv64, not $iommu on $arch" ;;
esac
case "$arch" in
  amd64)
    bin=$QEMU_AMD64
    if [ -n "$cpu_model" ]; then
      accel=(-machine q35 -cpu "$cpu_model")
    elif have_kvm; then
      accel=(-machine "q35,accel=kvm" -cpu host)
    elif [ -n "${SILICA_REQUIRE_KVM:-}" ]; then
      die "KVM required: check /dev/kvm read and write access and unset SILICA_NO_KVM"
    else
      accel=(-machine q35 -cpu max)
    fi
    extra=(); [ -z "$exitdev" ] || extra=(-device isa-debug-exit,iobase=0xf4,iosize=0x04)
    disk=(-object iothread,id=io0 -device "virtio-blk-pci,drive=boot,iothread=io0,disable-legacy=on${iommu:+,iommu_platform=on}${disk_props:+,$disk_props}")
    [ "${accel[1]}" = q35 ] && disk=(-device "virtio-blk-pci,drive=boot,disable-legacy=on${iommu:+,iommu_platform=on}${disk_props:+,$disk_props}")
    if [ -n "$iommu" ]; then
      case "$iommu" in
        vtd) extra+=(-device intel-iommu,aw-bits=48,intremap=on,eim=on) ;;
        amd*) extra+=(-device "amd-iommu,intremap=on,xtsup=on,dma-remap=on${iommu#amd}") ;;
      esac
      [ "${accel[1]}" = q35,accel=kvm ] && accel[1]=q35,accel=kvm,kernel-irqchip=split
    fi
    if [ -n "$cport" ]; then
      if [ ${#port_typing[@]} -eq 0 ]; then
        extra+=(-chardev "file,id=cport,path=${cport//,/,,}")
      else
        extra+=(-chardev "pipe,id=cport,path=$RUN/cport")
      fi
      extra+=(-device "virtio-serial-pci,disable-legacy=on${iommu:+,iommu_platform=on}" -device virtconsole,chardev=cport,nr=0)
    fi
    [ -z "$disk2" ] || extra+=(-drive "format=raw,file=$disk2,if=none,id=disk2" -device "virtio-blk-pci,drive=disk2,disable-legacy=on${iommu:+,iommu_platform=on}")
    [ -z "$hotplug" ] || extra+=(-global ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off -device pcie-root-port,id=hp0,chassis=1,slot=1,mem-reserve=8M,pref64-reserve=64M
      -drive "format=raw,file=$hotplug,if=none,id=hot")
    case "$net" in
      "") ;;
      user|user:*) extra+=(-netdev "user,id=net0$(user_forwards "$net")" -device "$nicdev")
        [ -z "$capture" ] || extra+=(-object "filter-dump,id=capture,netdev=net0,file=$capture,maxlen=96") ;;
      tap:*) extra+=(-netdev "tap,id=net0,ifname=${net#tap:},script=no,downscript=no,vhost=on" -device "$nicdev") ;;
      *) die "--net: user[:<host port>-<guest port>,...] or tap:<interface>, not $net" ;;
    esac ;;
  aarch64)
    bin=qemu-system-aarch64
    accel=(-machine "virt,gic-version=3${el2:+,virtualization=on}${iommu:+,iommu=$iommu}" -cpu max)
    [ -z "$cpu_model" ] || accel=(-machine "virt,gic-version=3${el2:+,virtualization=on}${iommu:+,iommu=$iommu}" -cpu "$cpu_model")
    extra=(-semihosting-config enable=on,target=native,userspace=on,chardev=con)
    [ -z "$disk2" ] || extra+=(-drive "format=raw,file=$disk2,if=none,id=disk2" -device "virtio-blk-pci,drive=disk2${iommu:+,disable-legacy=on,iommu_platform=on}")
    case "$net" in
      "") ;;
      user|user:*) extra+=(-netdev "user,id=net0$(user_forwards "$net")" -device "$([ -n "$iommu" ] && echo "$nicdev" || echo "${nicdev/,iommu_platform=on/}")") ;;
      *) die "--net: an aarch64 machine has the user network only, not $net" ;;
    esac
    disk=(-device "virtio-blk-pci,drive=boot${iommu:+,disable-legacy=on,iommu_platform=on}") ;;
  riscv64)
    bin=qemu-system-riscv64
    aia=aplic-imsic; [ -z "$plic" ] || aia=none
    accel=(-machine "virt,acpi=on,aia=$aia${iommu:+,iommu-sys=on}" -cpu "${cpu_model:-max}")
    extra=(-semihosting-config enable=on,target=native,userspace=on,chardev=con)
    for d in ${iommu:+off=off} $(tr , " " <<<"${iommu#riscv}"); do extra+=(-global "riscv-iommu-device.$d"); done
    [ -n "$no_rng" ] || extra+=(-device virtio-rng-pci)
    [ -z "$net$disk2" ] || die "a riscv64 machine has its boot disk only"
    disk=(-device "virtio-blk-pci,drive=boot${iommu:+,disable-legacy=on,iommu_platform=on}") ;;
  *) die "unsupported architecture $arch" ;;
esac
command -v "$bin" >/dev/null || die "$bin is not installed (run tools/init.sh)"
if [ -n "$gpu_3d" ] && [[ "${accel[1]}" == q35,accel=kvm* ]]; then
  accel[1]=${accel[1]/,accel=kvm/}
  accel+=(-accel kvm,honor-guest-pat=on)
fi
if [ -n "$memfd_share" ]; then
  accel[1]+=",memory-backend=mem0"
  extra+=(-object "memory-backend-memfd,id=mem0,size=${mem}M,share=on")
fi
for d in "${drives[@]+"${drives[@]}"}"; do extra+=(-drive "format=raw,file=${d#*=},if=none,id=${d%%=*},snapshot=on"); done
[ -z "$nvme" ] || extra+=(-drive "format=raw,file=$nvme,if=none,id=nvm,snapshot=$nvme_snapshot")
[ -z "$nvme" ] && [ ${#nvme_ns[@]} = 0 ] || extra+=(-device "nvme,id=nvme0,serial=silica-nvme${nvme:+,drive=nvm}${nvme_props:+,$nvme_props}")
for ns in "${nvme_ns[@]+"${nvme_ns[@]}"}"; do extra+=(-device "nvme-ns,bus=nvme0,$ns"); done

if [ -n "$tpm" ]; then
  [ "$arch" = amd64 ] || die "--tpm: only amd64 machines have one here"
  command -v swtpm >/dev/null || die "swtpm is not installed (run tools/init.sh)"
  mkdir -p "$tpm" || die "cannot make the TPM's directory $tpm"
  ( cd "$RUN" && exec setpriv --pdeathsig KILL swtpm socket --tpm2 --tpmstate "dir=$tpm" --ctrl type=unixio,path=tpm.sock --terminate ) >"$RUN/swtpm.out" 2>&1 &
  for _ in $(seq 100); do [ -S "$RUN/tpm.sock" ] && break; sleep 0.05; done
  [ -S "$RUN/tpm.sock" ] || die "swtpm did not start: $(head -n 3 "$RUN/swtpm.out")"
  extra+=(-chardev socket,id=tpmc,path=tpm.sock -tpmdev emulator,id=tpm0,chardev=tpmc -device tpm-crb,tpmdev=tpm0)
fi

vga=(-vga none); [ -n "$shot" ] && vga=(-vga std); [ -n "$vga_arg" ] && vga=(-vga "$vga_arg")
: >"$serial" || die "cannot write $serial"
run=()
[ -z "$emulator" ] || [ -n "$pin" ] || die "--emulator needs --pin"
if [ -n "$pin" ]; then
  command -v taskset >/dev/null || die "--pin requires taskset"
  initial=$pin
  if [ -n "$emulator" ]; then
    IFS=, read -ra cpus <<<"$pin"
    IFS=, read -r io_cpu net_cpu others <<<"$emulator"
    net_cpu=${net_cpu:-$io_cpu}
    others=${others:-$emulator}
    for group in "${cpus[@]}" "$io_cpu" "$net_cpu" "$others"; do
      taskset -c "$group" true 2>/dev/null || die "unavailable CPU assignment '$group'"
    done
    initial=$others
  fi
  run=(taskset -c "$initial")
fi
serial_arg="file:$serial" stamper=""
[ -z "$stamp" ] && [ "$arch" != riscv64 ] || serial_arg=stdio
drain_serial() {
  [ -n "$stamper" ] || return 0
  wait "$stamper" || die "cannot record $serial and $stamp"
  stamper=""
}
keep_trace() {
  local t
  for t in "${traced[@]+"${traced[@]}"}"; do grep -a "^$t" "$RUN/qemu-reset.log" 2>/dev/null; done >"$serial.trace"
}
serial_dev=(-serial "$serial_arg")
if [ "$arch" != amd64 ]; then
  case "$serial_arg" in
    file:*) backend="file,path=${serial_arg#file:}" ;;
    *) backend="stdio,signal=off" ;;
  esac
  serial_dev=(-chardev "$backend,id=con,mux=on" -serial chardev:con)
  [ "$arch" != aarch64 ] || serial_dev+=(-serial null)
fi
cport_copy=""
if [ -n "$cport" ] && [ ${#port_typing[@]} -gt 0 ]; then
  mkfifo "$RUN/cport.in" "$RUN/cport.out" || die "cannot make the console port's pipes"
  : >"$cport"
  { cat <"$RUN/cport.out" >>"$cport"; } &
  cport_copy=$!
fi
why_stopped=(-trace enable=qemu_system_shutdown_request -trace enable=runstate_set -trace enable=watchdog_perform_action -trace enable=tco_timer_expired)
[ -z "$qmp" ] || extra+=(-qmp "unix:$qmp,server=on,wait=off")
for t in "${traced[@]+"${traced[@]}"}"; do why_stopped+=(-trace "enable=$t"); done
command -v setpriv >/dev/null || die "setpriv (util-linux) is needed: the guest must die with its harness"
if [ -n "$stamp" ]; then
  [ ! "$serial" -ef "$stamp" ] || die "--serial and --stamp need different files"
  mkfifo "$RUN/serial.fifo" || die "cannot create a fifo in $RUN"
  printf '%s QEMU START\n' "$EPOCHREALTIME" >"$stamp" || die "cannot write $stamp"
  ( tee -a -- "$serial" <"$RUN/serial.fifo" |
      while IFS= read -r line || [ -n "$line" ]; do
        printf '%s %s\n' "$EPOCHREALTIME" "$line" || exit 1
      done >>"$stamp" ) &
  stamper=$!
  exec {serial_fd}>"$RUN/serial.fifo" || die "cannot open the serial pipe"
fi
( if [ -n "$stamp" ]; then exec >&"$serial_fd"; exec {serial_fd}>&-
  elif [ "$serial_arg" = stdio ]; then exec >>"$serial"; fi
  cd "$RUN" && TMPDIR=$RUN exec setpriv --pdeathsig KILL "${run[@]+"${run[@]}"}" "$bin" -nodefaults ${noreboot} -display "$display_arg" -d cpu_reset -D "$RUN/qemu-reset.log" "${why_stopped[@]}" "${accel[@]}" -smp "$smp${maxcpus:+,maxcpus=$maxcpus}" -m "$mem" \
  "${serial_dev[@]}" -monitor "unix:$mon,server,nowait" \
  -drive "if=pflash,format=raw,readonly=on,file=$code" -drive "if=pflash,format=raw,file=$RUN/vars.fd" \
  -drive "format=raw,file=$image,if=none,id=boot,snapshot=on,aio=io_uring" "${disk[@]}" "${vga[@]}" "${extra[@]}" "${devices[@]+"${devices[@]}"}" ) 2>"$RUN/qemu.out" &
pid=$!
[ -z "$stamp" ] || exec {serial_fd}>&-
trap 'kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; drain_serial; exit 143' TERM INT
if [ -n "$ready" ]; then
  {
    printf 'pid=%s\nmonitor=%s\n' "$pid" "$RUN/$mon"
    if [ -n "$qmp" ]; then printf 'qmp=%s\n' "$RUN/$qmp"; fi
  } >"$ready.tmp" && mv "$ready.tmp" "$ready" || die "cannot publish $ready"
fi

if [ -n "$pin" ] && [ -n "$emulator" ]; then
  (
    taskset -p -c "$others" "$BASHPID" >/dev/null 2>&1
    declare -A placed=()
    n=0
    while kill -0 "$pid" 2>/dev/null; do
      for c in /proc/$pid/task/*/comm; do
        tid=${c%/*}; tid=${tid##*/}
        IFS= read -r name <"$c" || continue
        if [[ $name =~ ^CPU\ ([0-9]+)/(KVM|TCG)$ ]]; then
          to=${cpus[$((10#${BASH_REMATCH[1]} % ${#cpus[@]}))]}
        else
          case "$name" in
            "IO "*) to=$io_cpu ;;
            vhost-*) to=$net_cpu ;;
            *) to=$others ;;
          esac
        fi
        [ "${placed[$tid]:-}" != "$to" ] || continue
        taskset -p -c "$to" "$tid" >/dev/null 2>&1 && placed[$tid]=$to
      done
      n=$((n + 1)); sleep "$([ $n -lt 100 ] && echo 0.02 || echo 0.2)"
    done
  ) </dev/null >/dev/null 2>&1 &
fi

shotpid=""
if [ -n "$shot" ]; then
  : >"$shot"
  ( cd "$RUN" && sleep "$shot_after"
    printf 'screendump %s\n' "$shot" | socat -T5 - "UNIX-CONNECT:$mon" >/dev/null 2>&1 ) >/dev/null 2>&1 &
  shotpid=$!
fi
stop_shot() {
  [ -z "$cport_copy" ] || { sleep 0.2; kill "$cport_copy" 2>/dev/null; wait "$cport_copy" 2>/dev/null; cport_copy=""; }
  [ -n "$shotpid" ] || return 0
  pkill -P "$shotpid" 2>/dev/null; kill "$shotpid" 2>/dev/null; wait "$shotpid" 2>/dev/null; return 0
}

waited=0 fw=0 fw_limit=${SILICA_FW_TIMEOUT:-120} started=0 last_size=-1 still=0 silent=""
while kill -0 "$pid" 2>/dev/null; do
  if [ $started = 0 ]; then
    if [ $((fw % 10)) = 0 ] && grep -aq "BdsDxe: starting\|Booting\|silica:\|ERROR: loader" "$serial" 2>/dev/null; then started=1
    elif [ "$fw" -lt $((fw_limit * 10)) ]; then fw=$((fw + 1)); sleep 0.1; continue
    else started=1; waited=$((timeout * 10)); fi
  fi
  if [ "$quiet" -gt 0 ] && [ $((waited % 10)) = 0 ]; then
    size=$(stat -c %s "$serial" 2>/dev/null || echo 0)
    if [ "$size" != "$last_size" ]; then last_size=$size still=0; else still=$((still + 1)); fi
    [ "$still" -lt "$quiet" ] || silent=1
  fi
  if [ "$waited" -ge $((timeout * 10)) ] || [ -n "$silent" ]; then
    kernel_ran=; grep -aq "^silica:" "$serial" 2>/dev/null && kernel_ran=1
    { for t in /proc/$pid/task/*; do
        printf '%s %s %s %s\n' "${t##*/}" "$(tr ' ' _ <"$t/comm" 2>/dev/null)" \
          "$(awk '{print $3}' "$t/stat" 2>/dev/null)" "$(cat "$t/wchan" 2>/dev/null)"
      done
      command -v eu-stack >/dev/null && timeout 20 eu-stack -p "$pid" 2>&1; } >"$serial.stacks"
    if [ -S "$RUN/$mon" ] && command -v socat >/dev/null; then
      sample='p/x $pc'; [ "$arch" != amd64 ] && sample='info registers'
      (cd "$RUN" && {
        for _ in 1 2 3 4 5 6 7 8; do printf '%s\n' "$sample"; sleep 0.125; done
        printf '%s\n' 'stop' 'info registers -a' 'x/24i $pc-0x40' 'info pic'
        sleep 0.5
      } | timeout 5 socat -t2 - "UNIX-CONNECT:$mon") >"$serial.monitor" 2>/dev/null
      lr=$(grep -m1 -o 'X30=[0-9a-f]*' "$serial.monitor" | cut -d= -f2)
      [ -n "$lr" ] && (cd "$RUN" && printf 'x/16i 0x%s-0x20\n' "$lr" |
        timeout 2 socat -t1 - "UNIX-CONNECT:$mon") >>"$serial.monitor" 2>/dev/null
      sed -i '/\x1b\[K/d' "$serial.monitor"
    fi
    kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; stop_shot
    drain_serial
    where="" after=$timeout firmware_stall=""
    if ! grep -aq "BdsDxe: starting\|Booting\|silica:\|ERROR: loader" "$serial" 2>/dev/null; then
      where=" in the firmware: it never started the loader"
      after=$fw_limit
      firmware_stall=1
    elif ! grep -aq "^silica:" "$serial" 2>/dev/null; then where=" before the kernel's first line"
    elif [ -z "$kernel_ran" ]; then
      where=" in the firmware's exit: the kernel started when the monitor looked"
      firmware_stall=1
    fi
    if [ -n "$firmware_stall" ] && [ -z "${SILICA_FW_RETRIED:-}" ]; then
      echo "qemu: $arch: stalled for ${after}s$where; booting once more"
      SILICA_FW_RETRIED=1 exec "$0" "${orig_args[@]}"
    fi
    if [ -n "$silent" ]; then echo "ERROR: qemu: $arch: no output for ${quiet}s$where (serial: $serial)"
    else echo "ERROR: qemu: $arch: timeout after ${after}s$where (serial: $serial)"; fi
    exit 124
  fi
  if [ -n "$until" ] || (( ${#on[@]} + ${#typing[@]} + ${#port_typing[@]} )); then
    sample=$(tr -d '\r\0' <"$serial") || die "cannot read $serial"
  fi
  for k in "${!on[@]}"; do
    rule=${on[$k]}
    if grep -aqE -- "${rule%%=*}" <<<"$sample"; then
      { printf '>>> %s\n' "${rule#*=}"; (cd "$RUN" && printf '%s\n' "${rule#*=}" | timeout 5 socat -t1 - "UNIX-CONNECT:$mon"); } >>"$serial.on" 2>&1
      unset "on[$k]"
    fi
  done
  for k in "${!port_typing[@]}"; do
    rule=${port_typing[$k]}
    if grep -aqE -- "${rule%%=*}" <<<"$sample"; then
      unset "port_typing[$k]"
      printf '%b' "${rule#*=}" >"$RUN/cport.in"
    fi
  done
  for k in "${!typing[@]}"; do
    rule=${typing[$k]}
    if grep -aqE -- "${rule%%=*}" <<<"$sample"; then
      unset "typing[$k]"
      text=${rule#*=}
      ( cd "$RUN" && {
          for ((c = 0; c < ${#text}; c++)); do
            ch=${text:c:1}
            [ "$ch${text:c+1:1}" = '\n' ] && { ch=ret; c=$((c + 1)); }
            case "$ch" in
              ret) key=ret ;;
              [a-z0-9]) key=$ch ;; [A-Z]) key=shift-${ch,,} ;; ' ') key=spc ;; '-') key=minus ;; '.') key=dot ;;
              '/') key=slash ;; ':') key=shift-semicolon ;; '_') key=shift-minus ;; '@') key=shift-2 ;; *) continue ;;
            esac
            printf 'sendkey %s 10\n' "$key"; sleep 0.015
          done
          sleep 0.1
        } | timeout 30 socat -t1 - "UNIX-CONNECT:$mon" >/dev/null 2>&1 ) &
    fi
  done
  if [ -n "$until" ] && grep -aqE -- "$until" <<<"$sample"; then
    kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; stop_shot
    drain_serial
    keep_trace
    exit 0
  fi
  sleep 0.1; waited=$((waited + 1))
done
wait "$pid"; rc=$?
keep_trace
stop_shot
drain_serial
if [ -z "$exitdev" ] && [ "$rc" = 0 ]; then exit 0; fi
if [ "$rc" != 33 ]; then
  if [ "$rc" != 1 ] && [ $((rc & 1)) = 1 ]; then why="guest exit code $((rc >> 1)) via debug-exit (exit status $rc)"
  else
    at=$(grep -a '^RIP=' "$RUN/qemu-reset.log" 2>/dev/null | tail -n "$smp" | awk '{ print $1 }' | sort | uniq -c | awk '{ printf "%s x%s ", $2, $1 }')
    local_stderr=""
    [ -s "$RUN/qemu.out" ] && cp "$RUN/qemu.out" "$serial.stderr" && local_stderr=" (stderr: $serial.stderr)"
    stopped=$( { grep -ahE '^(qemu_system_shutdown_request|watchdog_perform_action|tco_timer_expired)' "$RUN/qemu-reset.log" | head -3
      grep -ah '^runstate_set' "$RUN/qemu-reset.log" | tail -1; } 2>/dev/null | tr '\n' ' ')
    if [[ "$stopped" == *"new_state 11 (shutdown)"* && "$stopped" != *qemu_system_shutdown_request* ]] &&
      ! grep -aq 'terminating on signal' "$RUN/qemu.out" 2>/dev/null; then
      stopped+="(nothing asked it to stop and no signal came: the guest reset itself, a triple fault or a reset port) "
    fi
    why="qemu exited with status $rc, not through the debug-exit device: $(tail -c 200 "$RUN/qemu.out" | tr '\n' ' ')${stopped:+[$stopped] }${at:+(the machine reset; processors at $at; registers: $RUN/qemu-reset.log)}$local_stderr"
  fi
  echo "ERROR: qemu: $arch: $why (serial: $serial)"
  exit 1
fi
if [ -n "$shot" ] && [ ! -s "$shot" ]; then
  echo "ERROR: qemu: $arch: screendump $shot was not taken (guest exited before ${shot_after}s or the monitor failed)"
  exit 1
fi
exit 0
