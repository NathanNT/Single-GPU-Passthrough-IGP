#!/bin/bash
# Runs the scripts against a fake PC built in a temporary folder. Needs neither root nor a GPU.
set -uo pipefail

REPO=$(dirname "$(dirname "$(readlink -f "$0")")")
WORK=$(mktemp -d)
trap 'rm -rf "${WORK:?}"' EXIT
FAILED=0
TESTS=0

# --- Fake PC --------------------------------------------------------------------------------

# device ADDRESS VENDOR DEVICE CLASS DRIVER GROUP
device() {
    local dir="$GP_ROOT/sys/bus/pci/devices/$1" group="$GP_ROOT/sys/kernel/iommu_groups/$6"
    mkdir -p "$dir" "$GP_ROOT/sys/bus/pci/drivers/$5"
    echo "0x$2" >"$dir/vendor"; echo "0x$3" >"$dir/device"; echo "0x$4" >"$dir/class"
    echo 0 >"$dir/boot_vga"; echo "$5" >"$dir/.natural"; : >"$dir/driver_override"
    [[ $5 == none ]] || ln -s "$GP_ROOT/sys/bus/pci/drivers/$5" "$dir/driver"
    if [[ $6 != none ]]; then
        mkdir -p "$group/devices"
        ln -s "$dir" "$group/devices/$1"
        ln -s "$group" "$dir/iommu_group"
    fi
}

# new_pc INTEL|AMD iommu|no-iommu : an integrated GPU and a Radeon with two extra functions
new_pc() {
    local g=none h=none b=none
    export GP_ROOT="$WORK/pc$((TESTS + 1))-$RANDOM"
    mkdir -p "$GP_ROOT"/{proc,etc/default,var/log,run,etc/libvirt/hooks} "$GP_ROOT"/sys/class/vtconsole/vtcon{0,1}
    if [[ $2 == iommu ]]; then g=14 h=0 b=1; fi
    if [[ $1 == INTEL ]]; then
        printf 'vendor_id\t: GenuineIntel\nflags\t\t: fpu vmx sse\n' >"$GP_ROOT/proc/cpuinfo"
        IGPU=0000:00:02.0
        device "$IGPU" 8086 a780 030000 i915 "$h"
    else
        printf 'vendor_id\t: AuthenticAMD\nflags\t\t: fpu svm\n' >"$GP_ROOT/proc/cpuinfo"
        IGPU=0000:0e:00.0
        device "$IGPU" 1002 164e 030000 amdgpu "$h"
        device 0000:0e:00.2 1022 1649 108000 ccp "$h"
    fi
    device 0000:00:01.0 8086 a70d 060400 pcieport "$b"
    device 0000:03:00.0 1002 73ff 030000 amdgpu "$g"
    device 0000:03:00.1 1002 ab28 040300 snd_hda_intel "$g"
    mkdir -p "$GP_ROOT/sys/bus/pci/devices/$IGPU/drm/card1/card1-DP-1" "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/drm/card0"
    echo connected >"$GP_ROOT/sys/bus/pci/devices/$IGPU/drm/card1/card1-DP-1/status"
    echo '(S) dummy device' >"$GP_ROOT/sys/class/vtconsole/vtcon0/name"; echo 0 >"$GP_ROOT/sys/class/vtconsole/vtcon0/bind"
    echo '(M) frame buffer device' >"$GP_ROOT/sys/class/vtconsole/vtcon1/name"; echo 1 >"$GP_ROOT/sys/class/vtconsole/vtcon1/bind"
    echo 'root=/dev/sda2 quiet' >"$GP_ROOT/proc/cmdline"
    echo 'MemTotal: 33554432 kB' >"$GP_ROOT/proc/meminfo"
    printf 'GRUB_TIMEOUT=5\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash" # mine\n' >"$GP_ROOT/etc/default/grub"
    : >"$GP_ROOT/calls"
    : >"$GP_ROOT/desktop-active"
    COMMANDS="apt-get update-grub grub-mkconfig"
    mkdir -p "$GP_ROOT/usr/share/initramfs-tools"; : >"$GP_ROOT/usr/share/initramfs-tools/hook-functions"
}

# Every external command that could change the machine is replaced by a recorder.
mkdir "$WORK/bin"
for name in apt-get pacman dnf zypper update-grub grub-mkconfig grub2-mkconfig grubby kernelstub mkinitcpio dracut \
    update-initramfs reinstall-kernels kernel-install modprobe usermod restorecon loginctl virt-install; do
    # shellcheck disable=SC2016
    printf '#!/bin/bash\necho "%s $*" >>"$GP_ROOT/calls"\n' "$name" >"$WORK/bin/$name"
done
cat >"$WORK/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$GP_ROOT/calls"
case "$*" in
    "is-active --quiet display-manager.service") [[ -e $GP_ROOT/desktop-active ]] ;;
    "stop display-manager.service") rm -f "$GP_ROOT/desktop-active" ;;
    "start --no-block display-manager.service") : >"$GP_ROOT/desktop-active" ;;
    is-active*|is-enabled*) exit 1 ;;
esac
STUB
cat >"$WORK/bin/virsh" <<'STUB'
#!/bin/bash
shift 2
echo "virsh $*" >>"$GP_ROOT/calls"
xml="$GP_ROOT/vm.xml"
case $1 in
    list) printf 'win11\n\n' ;;
    dominfo) [[ $2 == win11 ]] ;;
    dumpxml) cat "$xml" 2>/dev/null; exit 0 ;;
    attach-device) cat "$3" >>"$xml" ;;
    detach-device) grep -vxF -f "$3" "$xml" >"$xml.new"; mv "$xml.new" "$xml" ;;
esac
STUB
chmod +x "$WORK"/bin/*
export PATH="$WORK/bin:$PATH"

# Loads the real scripts, then replaces only what a fake PC cannot do.
cat >"$WORK/load.sh" <<'LOAD'
source "$REPO/gpu-passthrough"
require_root() { :; }
have() { [[ " $COMMANDS " == *" $1 "* ]]; }
# The kernel's side of driver binding.
sys_write() {
    local dev wanted
    echo "write ${1#"$GP_ROOT"} $2" >>"$GP_ROOT/calls"
    case $1 in
        */driver/unbind) rm "${1%/unbind}" ;;
        */drivers_probe)
            dev="$PCI/$2"
            wanted=$(<"$dev/driver_override")
            wanted=${wanted:-$(<"$dev/.natural")}
            [[ $2 == "${BROKEN_DEVICE:-}" && $wanted == vfio-pci ]] && return 0
            mkdir -p "$SYS/bus/pci/drivers/$wanted"
            ln -s "$SYS/bus/pci/drivers/$wanted" "$dev/driver" ;;
        *) printf '%s\n' "$2" >"$1" ;;
    esac
}
LOAD
export REPO WORK COMMANDS
# Separate processes, so that errors stop the scripts exactly as they do for real.
# shellcheck disable=SC2016
run() { bash -c 'source "$WORK/load.sh"; main "$@"' test "$@" >"$WORK/out" 2>&1 </dev/null; }
# shellcheck disable=SC2016
hook() { bash -c 'source "$WORK/load.sh"; set +e; hook_main "$@"' test "$@" >"$WORK/out" 2>&1 <"$GP_ROOT/vm.xml"; }
driver() { basename "$(readlink "$GP_ROOT/sys/bus/pci/devices/$1/driver")"; }
called() { grep -qF -- "$1" "$GP_ROOT/calls"; }

# --- Checks ---------------------------------------------------------------------------------

check() {
    TESTS=$((TESTS + 1))
    if "${@:2}"; then return 0; fi
    FAILED=$((FAILED + 1))
    printf 'FAILED: %s\n' "$1"
    sed 's/^/    | /' "$WORK/out" 2>/dev/null
}
not() { ! "$@"; }
says() { grep -qF -- "$1" "$WORK/out"; }
file_has() { grep -qF -- "$2" "$GP_ROOT/$1"; }
configure() { printf 'GPU=0000:03:00.0\nMODE=%s\n' "$1" >"$GP_ROOT/etc/gpu-passthrough.conf"; }

# Detection
for cpu in INTEL AMD; do
    new_pc $cpu iommu
    check "$cpu: dry run works" run setup --dry-run
    check "$cpu: picks the Radeon" says "0000:03:00.0"
    check "$cpu: default mode is reserved" says "reserve the card"
    check "$cpu: dry run changes nothing" not test -s "$GP_ROOT/calls"
    check "$cpu: dry run writes nothing" not test -e "$GP_ROOT/etc/gpu-passthrough.conf"
    check "$cpu: refuses the integrated GPU" not run setup --dry-run --gpu "$IGPU"
    check "$cpu: refuses a device that is not a GPU" not run setup --dry-run --gpu 0000:03:00.1
done
check "refuses an unknown mode" not run setup --dry-run --mode other
check "asks before changing anything" not run setup
check "no answer means no change" says "nothing was changed"

new_pc INTEL iommu
device 0000:04:00.0 144d a80a 010802 nvme 14
check "refuses a shared IOMMU group" not run setup --dry-run
check "names the device in the way" says "0000:04:00.0"

new_pc INTEL iommu
device 0000:05:00.0 1002 73ff 030000 amdgpu 20
check "two cards: must choose with --yes" not run setup --yes
check "two identical cards cannot be reserved" not run setup --dry-run --gpu 0000:03:00.0
check "two identical cards can be shared" run setup --dry-run --gpu 0000:03:00.0 --mode shared

new_pc INTEL iommu
rm -r "$GP_ROOT/sys/bus/pci/devices/$IGPU"
check "only GPU cannot be reserved" not run setup --dry-run
check "only GPU can be shared" run setup --dry-run --mode shared

new_pc INTEL iommu
echo 1 >"$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/boot_vga"
echo disconnected >"$GP_ROOT/sys/bus/pci/devices/$IGPU/drm/card1/card1-DP-1/status"
run setup --dry-run
check "warns about the BIOS primary display" says "primary display"
check "warns about the missing monitor" says "no monitor"

# Setup in two steps, then uninstall
new_pc INTEL no-iommu
cp "$GP_ROOT/etc/default/grub" "$WORK/grub.orig"
check "setup without IOMMU" run setup --yes
check "asks for a reboot" says "Reboot, then run"
check "GRUB arguments added" file_has etc/default/grub 'DEFAULT="quiet splash intel_iommu=on iommu=pt" # mine'
check "GRUB regenerated" called update-grub
check "card not reserved yet" not test -e "$GP_ROOT/etc/modprobe.d/gpu-passthrough.conf"
echo 'quiet intel_iommu=on iommu=pt' >"$GP_ROOT/proc/cmdline"
check "stops if the BIOS blocks the IOMMU" not run setup --yes
check "explains the BIOS setting" says "VT-d"
for d in 0000:03:00.0 0000:03:00.1; do
    mkdir -p "$GP_ROOT/sys/kernel/iommu_groups/14/devices"
    ln -s "$GP_ROOT/sys/bus/pci/devices/$d" "$GP_ROOT/sys/kernel/iommu_groups/14/devices/$d"
    ln -s "$GP_ROOT/sys/kernel/iommu_groups/14" "$GP_ROOT/sys/bus/pci/devices/$d/iommu_group"
done
check "second setup" run setup --yes
check "IDs reserved" file_has etc/modprobe.d/gpu-passthrough.conf "ids=1002:73ff,1002:ab28"
check "initramfs rebuilt" called "update-initramfs -u"
check "hook installed" test -x "$GP_ROOT/etc/libvirt/hooks/qemu.d/gpu-passthrough"
check "status fails before the reboot" not run status
for d in 0000:03:00.0 0000:03:00.1; do
    mkdir -p "$GP_ROOT/sys/bus/pci/drivers/vfio-pci"
    ln -sfn "$GP_ROOT/sys/bus/pci/drivers/vfio-pci" "$GP_ROOT/sys/bus/pci/devices/$d/driver"
done
check "status is fine after the reboot" run status
check "uninstall" run uninstall --yes
check "GRUB restored" cmp -s "$WORK/grub.orig" "$GP_ROOT/etc/default/grub"
check "nothing left in /etc" test -z "$(find "$GP_ROOT/etc" -name '*gpu-passthrough*')"
check "program removed" not test -e "$GP_ROOT/usr/local/lib/gpu-passthrough"

new_pc AMD no-iommu
check "AMD without IOMMU points to the BIOS" not run setup --yes
check "AMD: nothing installed" not test -s "$GP_ROOT/calls"

# Bootloaders and initramfs tools
new_pc INTEL no-iommu
rm "$GP_ROOT/etc/default/grub"; COMMANDS="pacman mkinitcpio"
check "unknown bootloader stops first" not run setup --yes
check "unknown bootloader: nothing installed" not test -s "$GP_ROOT/calls"
mkdir -p "$GP_ROOT/boot/loader/entries"
printf 'title Arch\nlinux /vmlinuz\noptions root=/dev/sda2 rw\n' >"$GP_ROOT/boot/loader/entries/arch.conf"
check "systemd-boot" run setup --yes
check "systemd-boot entry edited" file_has boot/loader/entries/arch.conf "options root=/dev/sda2 rw intel_iommu=on iommu=pt"
check "systemd-boot undone" run uninstall --yes
check "systemd-boot entry restored" not file_has boot/loader/entries/arch.conf iommu

new_pc INTEL no-iommu
COMMANDS="dnf grubby dracut"; rm -r "${GP_ROOT:?}/usr/share"
run setup --yes
check "Fedora uses grubby" called "grubby --update-kernel=ALL --args=intel_iommu=on iommu=pt"

for tool in mkinitcpio dracut; do
    new_pc INTEL iommu
    COMMANDS="pacman $tool"; rm -r "${GP_ROOT:?}/usr/share"
    check "$tool: setup" run setup --yes
    check "$tool: called" called "$tool "
done
new_pc INTEL iommu
mkdir -p "$GP_ROOT/lib/modules/$(uname -r)"
echo 'kernel/drivers/vfio/pci/vfio-pci.ko' >"$GP_ROOT/lib/modules/$(uname -r)/modules.builtin"
run setup --yes
check "built-in vfio-pci uses kernel arguments" file_has etc/default/grub "vfio-pci.ids=1002:73ff,1002:ab28"

# Old version
new_pc INTEL iommu
old="$GP_ROOT/etc/libvirt/hooks/qemu.d/win10/prepare/begin/load-vfio.sh"
mkdir -p "${old%/*}"; echo old >"$old"
check "setup over the old version" run setup --yes --mode shared
check "old hook retired" not test -e "$old"
check "old hook kept" test -e "$GP_ROOT/var/lib/gpu-passthrough/old-version/etc/libvirt/hooks/qemu.d/win10/prepare/begin/load-vfio.sh"

# Giving the card to a VM
configure shared
check "attach" run attach
check "attach twice" run attach win11
check "both functions attached once" test "$(grep -c hostdev "$GP_ROOT/vm.xml")" = 2
check "unknown VM refused" not run attach nope
check "detach" run detach win11
check "VM has nothing left" not test -s "$GP_ROOT/vm.xml"
run attach

# Life of a VM, shared mode
for cpu in INTEL AMD; do
    new_pc $cpu iommu; configure shared; run attach
    check "$cpu: prepare" hook win11 prepare begin
    check "$cpu: card on vfio-pci" test "$(driver 0000:03:00.0) $(driver 0000:03:00.1)" = "vfio-pci vfio-pci"
    check "$cpu: integrated GPU untouched" test "$(driver "$IGPU")" = "$(<"$GP_ROOT/sys/bus/pci/devices/$IGPU/.natural")"
    check "$cpu: desktop stopped" not test -e "$GP_ROOT/desktop-active"
    check "$cpu: consoles are back" test "$(<"$GP_ROOT/sys/class/vtconsole/vtcon1/bind")" = 1
    check "$cpu: second VM refused" not hook other prepare begin
    hook other release end
    check "$cpu: refused VM does not free the card" test "$(driver 0000:03:00.0)" = vfio-pci
    hook win11 started begin
    check "$cpu: desktop is back while the VM runs" test -e "$GP_ROOT/desktop-active"
    hook win11 release end
    check "$cpu: card returned" test "$(driver 0000:03:00.0) $(driver 0000:03:00.1)" = "amdgpu snd_hda_intel"
    check "$cpu: no state left" test -z "$(ls "$GP_ROOT/run/gpu-passthrough")"
done

new_pc INTEL iommu; configure shared; echo '<domain/>' >"$GP_ROOT/vm.xml"
hook other prepare begin
check "VMs without the card are ignored" not test -s "$GP_ROOT/calls"

new_pc INTEL iommu; configure shared; run attach
mkdir -p "$GP_ROOT/proc/4242/fd"; ln -s /dev/dri/card0 "$GP_ROOT/proc/4242/fd/7"; echo game >"$GP_ROOT/proc/4242/comm"
export GP_FREE_TIMEOUT=1
check "card in use: VM refused" not hook win11 prepare begin
check "card in use: names the program" says "game(4242)"
check "card in use: driver untouched" test "$(driver 0000:03:00.0)" = amdgpu
check "card in use: desktop restarted" test -e "$GP_ROOT/desktop-active"
unset GP_FREE_TIMEOUT

new_pc INTEL iommu; configure shared; run attach
export BROKEN_DEVICE=0000:03:00.1
check "failed handover: VM refused" not hook win11 prepare begin
check "failed handover: card returned" test "$(driver 0000:03:00.0) $(driver 0000:03:00.1)" = "amdgpu snd_hda_intel"
check "failed handover: desktop restarted" test -e "$GP_ROOT/desktop-active"
unset BROKEN_DEVICE

new_pc INTEL iommu; configure shared; run attach
rm -r "$GP_ROOT/sys/bus/pci/devices/$IGPU"
hook win11 prepare begin; hook win11 started begin
check "only GPU: desktop waits" not test -e "$GP_ROOT/desktop-active"
hook win11 release end
check "only GPU: desktop returns" test -e "$GP_ROOT/desktop-active"

# NVIDIA modules must be unloaded before, and reloaded after the card is back
new_pc INTEL iommu; configure shared; run attach
echo nvidia >"$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/.natural"
mkdir -p "$GP_ROOT/sys/bus/pci/drivers/nvidia"
ln -sfn "$GP_ROOT/sys/bus/pci/drivers/nvidia" "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/driver"
mkdir -p "$GP_ROOT"/sys/module/{nvidia_uvm,nvidia_drm,nvidia_modeset}
check "NVIDIA: prepare" hook win11 prepare begin
check "NVIDIA: modules unloaded" called "modprobe -r nvidia_drm"
hook win11 release end
check "NVIDIA: card returned" test "$(driver 0000:03:00.0)" = nvidia
check "NVIDIA: display module loaded last" test \
    "$(grep -n 'modprobe nvidia_drm' "$GP_ROOT/calls" | cut -d: -f1)" -gt "$(grep -n 'drivers_probe 0000:03:00.0' "$GP_ROOT/calls" | tail -1 | cut -d: -f1)"

# Reserved mode never touches the desktop
new_pc INTEL iommu; configure reserved; run attach; : >"$GP_ROOT/calls"
check "reserved: refused when the card is not reserved" not hook win11 prepare begin
for d in 0000:03:00.0 0000:03:00.1; do
    mkdir -p "$GP_ROOT/sys/bus/pci/drivers/vfio-pci"
    ln -sfn "$GP_ROOT/sys/bus/pci/drivers/vfio-pci" "$GP_ROOT/sys/bus/pci/devices/$d/driver"
done
check "reserved: prepare" hook win11 prepare begin
hook win11 started begin; hook win11 release end
check "reserved: desktop untouched" not called display-manager
check "reserved: card stays reserved" test "$(driver 0000:03:00.0)" = vfio-pci

# Other commands
new_pc INTEL iommu
: >"$WORK/windows.iso"
check "create-vm" run create-vm win11 "$WORK/windows.iso" --disk 80
check "create-vm settings" called "--memory 16384"
mkdir -p "$GP_ROOT/dev/input/by-id"; : >"$GP_ROOT/dev/input/by-id/usb-K-event-kbd"; : >"$GP_ROOT/dev/input/by-id/usb-M-event-mouse"
check "input" run input
check "input shares both" test "$(grep -c evdev "$GP_ROOT/vm.xml")" = 2
check "input refuses a second time" not run input
check "help" run help
check "unknown command" not run nope

printf '%d checks, %d failed\n' "$TESTS" "$FAILED"
(( FAILED == 0 ))
