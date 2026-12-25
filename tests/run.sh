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
    printf '#!/bin/bash\necho "%s $*" >>"$GP_ROOT/calls"\n[[ ! -e $GP_ROOT/fail-%s ]]\n' "$name" "$name" >"$WORK/bin/$name"
done
cat >"$WORK/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$GP_ROOT/calls"
case "$*" in
    "is-active --quiet display-manager.service") [[ -e $GP_ROOT/desktop-active ]] ;;
    "stop display-manager.service") [[ ! -e $GP_ROOT/fail-stop ]] && rm -f "$GP_ROOT/desktop-active" ;;
    "start --no-block display-manager.service") [[ ! -e $GP_ROOT/fail-start ]] && : >"$GP_ROOT/desktop-active" ;;
    "is-active --quiet nvidia-persistenced.service") [[ -e $GP_ROOT/persistenced ]] ;;
    "stop nvidia-persistenced.service") rm -f "$GP_ROOT/persistenced" "$GP_ROOT/proc/994/fd/6" ;;
    "start --no-block nvidia-persistenced.service") : >"$GP_ROOT/persistenced" ;;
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
    dumpxml) [[ ! -e $GP_ROOT/fail-dump ]] || exit 1; cat "$xml" 2>/dev/null; exit 0 ;;
    attach-device)
        if [[ -f $GP_ROOT/fail-attach ]] && grep -qF -f "$GP_ROOT/fail-attach" "$3"; then exit 1; fi
        cat "$3" >>"$xml" ;;
    detach-device)
        if [[ -f $GP_ROOT/fail-detach ]] && grep -qF -f "$GP_ROOT/fail-detach" "$3"; then exit 1; fi
        grep -vxF -f "$3" "$xml" >"$xml.new"; mv "$xml.new" "$xml" ;;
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
        */vtconsole/*/bind)
            [[ -e $GP_ROOT/fail-console-$2 ]] && return 1
            echo "$2" >"$1" ;;
        */driver/unbind) rm "${1%/unbind}" ;;
        */drivers_probe)
            dev="$PCI/$2"
            wanted=$(<"$dev/driver_override")
            wanted=${wanted:-$(<"$dev/.natural")}
            [[ $wanted == amdgpu && -f $GP_ROOT/fail-restore ]] && return 1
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
hook() { timeout 30 bash -c 'source "$WORK/load.sh"; set +e; hook_main "$@"' test "$@" >"$WORK/out" 2>&1 <"$GP_ROOT/vm.xml"; }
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
configure() {
    printf 'GPU=0000:03:00.0\nMODE=%s\nGPU_SIGNATURE="0:1002:73ff:0x030000 1:1002:ab28:0x040300"\n' "$1" >"$GP_ROOT/etc/gpu-passthrough.conf"
}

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

# Other devices have groups, but the GPU itself does not.
new_pc INTEL iommu
rm "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/iommu_group" "$GP_ROOT/sys/kernel/iommu_groups/14/devices/0000:03:00.0"
check "refuses a GPU without an IOMMU group" not run setup --dry-run
check "names the ungrouped GPU" says "0000:03:00.0 has no IOMMU group"
mkdir -p "$GP_ROOT/sys/kernel/iommu_groups/15/devices"
ln -s "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0" "$GP_ROOT/sys/kernel/iommu_groups/15/devices/0000:03:00.0"
ln -s "$GP_ROOT/sys/kernel/iommu_groups/15" "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/iommu_group"
check "GPU and audio can have separate isolated groups" run setup --dry-run

# A missing group on just the audio function must also block the handover.
new_pc INTEL iommu
check "shared setup before losing the audio group" run setup --mode shared --yes
run attach
: >"$GP_ROOT/calls"
rm "$GP_ROOT/sys/bus/pci/devices/0000:03:00.1/iommu_group" "$GP_ROOT/sys/kernel/iommu_groups/14/devices/0000:03:00.1"
check "shared setup refuses ungrouped audio" not run setup --mode shared --yes
check "setup stops before making changes" not test -s "$GP_ROOT/calls"
check "status rejects ungrouped audio" not run status
check "status names the ungrouped function" says "0000:03:00.1 has no IOMMU group"
check "hook refuses ungrouped audio" not hook win11 prepare begin
check "hook never stops the desktop" not called "stop display-manager.service"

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
check "reserved needs a connected host screen" not run setup --yes
echo connected >"$GP_ROOT/sys/bus/pci/devices/$IGPU/drm/card1/card1-DP-1/status"
rm "$GP_ROOT/sys/bus/pci/devices/$IGPU/driver"
check "reserved needs a working display driver" not run setup --yes
check "display checks precede any change" not test -s "$GP_ROOT/calls"
check "shared still allows a single usable display" run setup --mode shared --dry-run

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
check "installed command reads the saved configuration" bash "$GP_ROOT/usr/local/lib/gpu-passthrough/gpu-passthrough" status
run attach
# Redirect only the installed hook's absolute imports into the simulated PC.
sed "s|^source /usr/local/|source \"\$GP_ROOT\"/usr/local/|" "$GP_ROOT/etc/libvirt/hooks/qemu.d/gpu-passthrough" >"$WORK/installed-hook"
: >"$GP_ROOT/calls"
check "installed hook handles prepare" bash "$WORK/installed-hook" win11 prepare begin - <"$GP_ROOT/vm.xml"
check "installed hook recorded ownership" file_has run/gpu-passthrough/vm win11
check "installed hook handles release" bash "$WORK/installed-hook" win11 release end - <"$GP_ROOT/vm.xml"
check "installed hook never calls virsh" not called virsh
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
printf 'title Other\nefi /EFI/other.efi\n' >"$GP_ROOT/boot/loader/entries/other.conf"
check "no editable Linux boot entry" not run setup --dry-run
printf 'title Multi\nlinux /vmlinuz\noptions quiet iommu=pt\noptions root=UUID=abc\n' >"$GP_ROOT/boot/loader/entries/multi.conf"
cp "$GP_ROOT/boot/loader/entries/multi.conf" "$WORK/multi.orig"
printf 'title Arch\nlinux /vmlinuz\noptions root=/dev/sda2 rw\n' >"$GP_ROOT/boot/loader/entries/arch.conf"
printf 'title Minimal\nlinux /vmlinuz\n' >"$GP_ROOT/boot/loader/entries/min.conf"
printf 'title Custom\nlinux /vmlinuz\noptions quiet iommu=pt\n' >"$GP_ROOT/boot/loader/entries/custom.conf"
check "systemd-boot" run setup --yes
check "systemd-boot entry edited" file_has boot/loader/entries/arch.conf "options root=/dev/sda2 rw intel_iommu=on iommu=pt"
check "systemd-boot creates missing options" file_has boot/loader/entries/min.conf "options intel_iommu=on iommu=pt"
check "multiple options lines: add only once" test "$(grep -c intel_iommu "$GP_ROOT/boot/loader/entries/multi.conf")" = 1
check "multiple options lines: no duplicate user option" test "$(grep -c iommu=pt "$GP_ROOT/boot/loader/entries/multi.conf")" = 1
check "systemd-boot undone" run uninstall --yes
check "systemd-boot entry restored" not file_has boot/loader/entries/arch.conf iommu
check "systemd-boot removes created line" not file_has boot/loader/entries/min.conf options
check "systemd-boot preserves existing option per entry" file_has boot/loader/entries/custom.conf "options quiet iommu=pt"
check "multiple options lines fully restored" cmp -s "$WORK/multi.orig" "$GP_ROOT/boot/loader/entries/multi.conf"

new_pc INTEL no-iommu
echo 'GRUB_CMDLINE_LINUX_DEFAULT="quiet" # keep "custom"' >"$GP_ROOT/etc/default/grub"
cp "$GP_ROOT/etc/default/grub" "$WORK/grub-comment"
check "GRUB quoted comment" run setup --yes
check "GRUB edits the value before the comment" file_has etc/default/grub 'DEFAULT="quiet intel_iommu=on iommu=pt" # keep "custom"'
run uninstall --yes
check "GRUB quoted comment restored" cmp -s "$WORK/grub-comment" "$GP_ROOT/etc/default/grub"

new_pc INTEL no-iommu
echo 'GRUB_CMDLINE_LINUX_DEFAULT="quiet iommu=pt" # mine' >"$GP_ROOT/etc/default/grub"
: >"$GP_ROOT/fail-update-grub"
check "reports GRUB regeneration failure" not run setup --yes
rm "$GP_ROOT/fail-update-grub"
echo 'GRUB_TIMEOUT=8' >>"$GP_ROOT/etc/default/grub"
check "undo even after failed update-grub" run uninstall --yes
check "GRUB keeps original arguments" file_has etc/default/grub 'DEFAULT="quiet iommu=pt" # mine'
check "GRUB keeps later edits" file_has etc/default/grub 'GRUB_TIMEOUT=8'

new_pc INTEL no-iommu
echo 'GRUB_CMDLINE_LINUX_DEFAULT="iommu=pt quiet"' >"$GP_ROOT/etc/default/grub"
run setup --yes; run setup --yes; run uninstall --yes
check "repeated setup never claims pre-existing GRUB options" file_has etc/default/grub 'DEFAULT="iommu=pt quiet"'

new_pc INTEL iommu
run setup --yes
: >"$GP_ROOT/fail-update-initramfs"
check "uninstall fails if rebuild fails" not run uninstall --yes
check "uninstall retries a failed rebuild" not run uninstall --yes
rm "$GP_ROOT/fail-update-initramfs"; : >"$GP_ROOT/calls"
check "uninstall succeeds after repair" run uninstall --yes
check "uninstall actually regenerated the image" called "update-initramfs -u"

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
mkdir -p "$GP_ROOT/sys/bus/pci/drivers/vfio-pci"
ln -sfn "$GP_ROOT/sys/bus/pci/drivers/vfio-pci" "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/driver"
check "switch to shared" run setup --yes --mode shared
check "switch requests reboot" says Reboot
check "switch removes built-in reservation" not file_has etc/default/grub "vfio-pci.ids="
check "shared isn't ready until reboot" not run status
run attach; : >"$GP_ROOT/calls"
check "shared refuses a still reserved card" not hook win11 prepare begin
check "no desktop interruption before reboot" not called "stop display-manager"
ln -sfn "$GP_ROOT/sys/bus/pci/drivers/amdgpu" "$GP_ROOT/sys/bus/pci/devices/0000:03:00.0/driver"
check "shared ready after reboot" run status
echo 'quiet vfio-pci.ids=1002:73ff,1002:ab28' >"$GP_ROOT/proc/cmdline"
check "switch back while old kernel arguments still active" run setup --mode reserved --yes
check "reservation persisted for next boot" file_has etc/default/grub "vfio-pci.ids=1002:73ff,1002:ab28"
device 0000:05:00.0 10de a100 030000 nvidia 15
check "select a new card with built-in VFIO" run setup --yes --gpu 0000:05:00.0
check "old IDs released" not file_has etc/default/grub "vfio-pci.ids=1002:"
check "new IDs reserved" file_has etc/default/grub "vfio-pci.ids=10de:a100"
rm "$GP_ROOT/etc/default/grub"
echo quiet >"$GP_ROOT/proc/cmdline"
check "built-in VFIO needs a known bootloader for new IDs" not run setup --dry-run --gpu 0000:03:00.0 --mode reserved
check "built-in VFIO explains bootloader requirement" says "unknown bootloader"

# Removing a built-in reservation must leave the first setup step intact.
new_pc INTEL no-iommu
run setup --yes
echo 'quiet intel_iommu=on iommu=pt' >"$GP_ROOT/proc/cmdline"
mkdir -p "$GP_ROOT/lib/modules/$(uname -r)" "$GP_ROOT/sys/kernel/iommu_groups/14/devices"
echo 'kernel/drivers/vfio/pci/vfio-pci.ko' >"$GP_ROOT/lib/modules/$(uname -r)/modules.builtin"
for d in 0000:03:00.0 0000:03:00.1; do
    ln -s "$GP_ROOT/sys/bus/pci/devices/$d" "$GP_ROOT/sys/kernel/iommu_groups/14/devices/$d"
    ln -s "$GP_ROOT/sys/kernel/iommu_groups/14" "$GP_ROOT/sys/bus/pci/devices/$d/iommu_group"
done
check "two-step reserved with built-in VFIO" run setup --yes
check "two-step reserved sets VFIO arguments" file_has etc/default/grub "vfio-pci.ids="
check "two-step switch to shared" run setup --yes --mode shared
check "shared preserves IOMMU arguments" file_has etc/default/grub 'intel_iommu=on iommu=pt"'
check "shared removes VFIO arguments only" not file_has etc/default/grub "vfio-pci.ids="
check "two-step uninstall" run uninstall --yes
check "uninstall finally removes IOMMU arguments" not file_has etc/default/grub iommu

new_pc INTEL no-iommu
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet\tiommu=pt  splash"\n' >"$GP_ROOT/etc/default/grub"
cp "$GP_ROOT/etc/default/grub" "$WORK/original-spacing"
run setup --yes; run uninstall --yes
check "GRUB preserves tabs and spacing" cmp -s "$WORK/original-spacing" "$GP_ROOT/etc/default/grub"

new_pc INTEL no-iommu
rm "$GP_ROOT/etc/default/grub"; mkdir -p "$GP_ROOT/etc/kernel"
echo 'root=/dev/sda2 quiet iommu=pt' >"$GP_ROOT/etc/kernel/cmdline"
cp "$GP_ROOT/etc/kernel/cmdline" "$WORK/original-cmdline"
check "kernel cmdline setup" run setup --yes
check "kernel cmdline adds only missing argument" file_has etc/kernel/cmdline "quiet iommu=pt intel_iommu=on"
check "kernel cmdline uninstall" run uninstall --yes
check "kernel cmdline preserved" cmp -s "$WORK/original-cmdline" "$GP_ROOT/etc/kernel/cmdline"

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

# Device changes must be reversible without deleting pre-existing devices.
new_pc INTEL iommu; configure shared
echo "function='0x1'" >"$GP_ROOT/fail-attach"
check "audio failure reported" not run attach
check "audio failure rolls back GPU" not test -s "$GP_ROOT/vm.xml"
rm "$GP_ROOT/fail-attach"
check "attach can be retried" run attach
echo "function='0x1'" >"$GP_ROOT/fail-detach"
check "partial detach fails" not run detach
check "partial detach restores both devices" test "$(grep -c hostdev "$GP_ROOT/vm.xml")" = 2
rm "$GP_ROOT/fail-detach"
run detach; run attach
sed -i '2d' "$GP_ROOT/vm.xml"
echo "function='0x1'" >"$GP_ROOT/fail-attach"
check "partial VM still reports audio failure" not run attach
check "pre-existing GPU retained" file_has vm.xml "function='0x0'"
check "hook refuses partial passthrough" not hook win11 prepare begin
check "partial VM leaves desktop untouched" not called "stop display-manager"
: >"$GP_ROOT/fail-dump"; : >"$GP_ROOT/calls"
check "cannot attach without reading existing XML" not run attach
check "dump error did not change VM" not called "virsh attach-device"

new_pc INTEL iommu
mkdir -p "$GP_ROOT/dev/input/by-id"
: >"$GP_ROOT/dev/input/by-id/usb-K-event-kbd"; : >"$GP_ROOT/dev/input/by-id/usb-M-event-mouse"
echo event-mouse >"$GP_ROOT/fail-attach"
check "mouse failure reported" not run input
check "mouse failure rolls back keyboard" not test -s "$GP_ROOT/vm.xml"
rm "$GP_ROOT/fail-attach"
check "input can be retried" run input

new_pc INTEL iommu; configure shared
echo "function='0x1'" >"$GP_ROOT/fail-attach"
echo "function='0x0'" >"$GP_ROOT/fail-detach"
check "rollback failure reported" not run attach
check "rollback failure explains manual repair" says "virt-manager"

# Saved PCI addresses can refer to a different device after a hardware change.
new_pc INTEL iommu
run setup --mode shared --yes; run attach
dev="$GP_ROOT/sys/bus/pci/devices/0000:03:00.0"
echo 0x020000 >"$dev/class"; : >"$GP_ROOT/calls"
check "network card at old GPU address: status" not run status
check "network card at old GPU address: attach" not run attach
check "network card at old GPU address: hook" not hook win11 prepare begin
check "replacement never detached" not called "driver/unbind"
check "replacement leaves desktop running" not called "stop display-manager"
check "stale GPU can be removed from inactive XML" run detach
check "both stale functions removed" not test -s "$GP_ROOT/vm.xml"
check "detach leaves replacement alone" not called "driver/unbind"
echo 0x030000 >"$dev/class"; echo 0xffff >"$dev/device"
check "different GPU at same address" not run attach
check "setup requires explicit selection for replacement" not run setup --yes
echo 0x73ff >"$dev/device"; run attach; echo 0xffff >"${dev%.*}.1/device"
check "replacement audio function" not hook win11 prepare begin

new_pc INTEL iommu
printf 'GPU=0000:03:00.0\nMODE=shared\n' >"$GP_ROOT/etc/gpu-passthrough.conf"
check "legacy config must be verified before attach" not run attach
check "setup upgrades old config" run setup --yes
check "upgraded config usable" run attach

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
: >"$GP_ROOT/fail-stop"
check "failed desktop stop refuses VM" not hook win11 prepare begin
check "failed desktop stop does not unbind devices" not called driver/unbind
check "failed desktop stop does not terminate sessions" not called terminate-session
check "desktop stop failure leaves GPU on host" test "$(driver 0000:03:00.0)" = amdgpu
check "stop failure leaves no VM owner" not test -e "$GP_ROOT/run/gpu-passthrough/vm"

new_pc INTEL iommu; run setup --mode shared --yes; run attach
hook win11 prepare begin; hook win11 started begin
check "no recovery while VM is running" not run recover
check "shared status while running" run status
: >"$GP_ROOT/fail-restore"
check "failed driver restore reported" not hook win11 release end
check "failed restore keeps original drivers" file_has run/gpu-passthrough/drivers "0000:03:00.0 amdgpu"
check "failed restore releases sleep inhibitor" called "stop --no-block gpu-passthrough-nosleep"
check "failed restore makes status fail" not run status
check "status explains recovery" says recover
check "failed restore blocks next VM" not hook win11 prepare begin
check "failed restore blocks new setup" not run setup --yes
check "retry still fails while driver is broken" not run recover
rm "$GP_ROOT/fail-restore"
check "retry driver restore" run recover
check "recovered driver" test "$(driver 0000:03:00.0)" = amdgpu
check "successful recovery clears state" not test -e "$GP_ROOT/run/gpu-passthrough/drivers"
check "status after recovery" run status
: >"$GP_ROOT/fail-start"
hook win11 prepare begin
check "desktop restart failure reported" not hook win11 started begin
check "desktop restart still failing at release" not hook win11 release end
check "status reports pending desktop recovery" not run status
rm "$GP_ROOT/fail-start"
check "desktop recovery can be retried" run recover
check "desktop active after recovery" test -e "$GP_ROOT/desktop-active"

new_pc INTEL iommu; run setup --yes --mode shared; run attach
: >"$GP_ROOT/fail-console-0"
check "failed console unbind aborts prepare" not hook win11 prepare begin
check "console failure leaves graphics driver attached" test "$(driver 0000:03:00.0)" = amdgpu
rm "$GP_ROOT/fail-console-0"; : >"$GP_ROOT/fail-console-1"
check "failed console rebind aborts prepare" not hook win11 prepare begin
check "failed console rebind is tracked" file_has run/gpu-passthrough/consoles vtcon1
check "console failure makes status fail" not run status
rm "$GP_ROOT/fail-console-1"
check "console restoration can be retried" run recover
check "text console restored" test "$(<"$GP_ROOT/sys/class/vtconsole/vtcon1/bind")" = 1

# Simulate a VM taking ownership while the user is reading a confirmation.
new_pc INTEL iommu; run setup --mode shared --yes; run attach
mkdir -p "$GP_ROOT/run/gpu-passthrough"
# shellcheck disable=SC2016
late_start() { bash -c 'source "$WORK/load.sh"; confirm() { echo win11 >"$RUN_DIR/vm"; }; main "$@"' test "$@" >"$WORK/out" 2>&1; }
check "uninstall rechecks ownership after confirmation" not late_start uninstall
check "late VM start keeps config" test -e "$GP_ROOT/etc/gpu-passthrough.conf"
rm "$GP_ROOT/run/gpu-passthrough/vm"
check "setup rechecks ownership after confirmation" not late_start setup --mode reserved
check "late VM start preserves mode" file_has etc/gpu-passthrough.conf MODE=shared
rm "$GP_ROOT/run/gpu-passthrough/vm"
exec 7<"$GP_ROOT/run/gpu-passthrough"
flock 7
check "host changes block setup" not run setup --yes
check "host changes block uninstall" not run uninstall --yes
check "prepare does not wait on host changes" not hook win11 prepare begin
check "busy prepare explains failure" says "in progress"
exec 7<&-

# Simultaneous prepare hooks must not both claim the same card.
new_pc INTEL iommu; configure shared; run attach
hook first prepare begin & first=$!
hook second prepare begin & second=$!
wait "$first"; result1=$?
wait "$second"; result2=$?
check "one concurrent owner" test "$((result1 + result2))" = 1
check "only one desktop stop" test "$(grep -c 'stop display-manager.service' "$GP_ROOT/calls")" = 1
hook "$(cat "$GP_ROOT/run/gpu-passthrough/vm")" release end
check "concurrent preparation leaves no state after release" test -z "$(ls "$GP_ROOT/run/gpu-passthrough")"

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
mkdir -p "$GP_ROOT/proc/994/fd"; ln -s /dev/nvidia0 "$GP_ROOT/proc/994/fd/6"
: >"$GP_ROOT/persistenced"; export GP_FREE_TIMEOUT=1
check "NVIDIA: prepare" hook win11 prepare begin
unset GP_FREE_TIMEOUT
check "NVIDIA: daemon stopped before waiting for GPU" not test -e "$GP_ROOT/persistenced"
check "NVIDIA: modules unloaded" called "modprobe -r nvidia_drm"
hook win11 release end
check "NVIDIA: card returned" test "$(driver 0000:03:00.0)" = nvidia
check "NVIDIA: daemon restarted" test -e "$GP_ROOT/persistenced"
check "NVIDIA: display module loaded last" test \
    "$(grep -n 'modprobe nvidia_drm' "$GP_ROOT/calls" | cut -d: -f1)" -gt "$(grep -n 'drivers_probe 0000:03:00.0' "$GP_ROOT/calls" | tail -1 | cut -d: -f1)"
hook win11 prepare begin
: >"$GP_ROOT/fail-modprobe"
check "NVIDIA: failed module reload reported" not hook win11 release end
check "NVIDIA: original driver retained for retry" file_has run/gpu-passthrough/drivers nvidia
rm "$GP_ROOT/fail-modprobe"
check "NVIDIA: module reload can be retried" run recover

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
check "reject negative disk size" not run create-vm win11 "$WORK/windows.iso" --disk -1
check "reject directory as ISO" not run create-vm win11 "$WORK"
check "reject unexpected VM creation arguments" not run create-vm win11 extra "$WORK/windows.iso"
check "invalid VM settings never reach virt-install" not called virt-install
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
