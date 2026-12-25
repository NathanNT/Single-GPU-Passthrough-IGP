# shellcheck shell=bash
# What happens when a VM starts and stops. Called by the libvirt hook.
# Never call virsh from here: libvirt waits for the hook, so it would deadlock.

FREE_TIMEOUT="${GP_FREE_TIMEOUT:-30}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE"; }
# libvirt shows stderr to the user when the VM refuses to start.
fail() { log "ERROR: $*"; printf 'gpu-passthrough: %s\n' "$*" >&2; return 1; }

sys_write() { printf '%s\n' "$2" >"$1"; }

wait_driver() {
    local _
    for _ in {1..50}; do
        [[ $(pci_driver "$1") == "$2" ]] && return 0
        sleep 0.1
    done
    return 1
}

bind_vfio() {
    [[ $(pci_driver "$1") == vfio-pci ]] && return 0
    sys_write "$PCI/$1/driver_override" vfio-pci || return 1
    if [[ -e $PCI/$1/driver ]]; then
        sys_write "$PCI/$1/driver/unbind" "$1" || return 1
    fi
    sys_write "$SYS/bus/pci/drivers_probe" "$1" || return 1
    wait_driver "$1" vfio-pci
}

# Give a device back to the driver it had before the VM started ("none" if it had none).
bind_original() {
    if [[ $(pci_driver "$1") == "$2" ]]; then
        # A failed unbind can leave the original driver with a VFIO override.
        if [[ $(pci_attr "$1" driver_override) == vfio-pci ]]; then
            sys_write "$PCI/$1/driver_override" "" || return 1
        fi
        return 0
    fi
    sys_write "$PCI/$1/driver_override" "" || return 1
    if [[ -e $PCI/$1/driver ]]; then
        sys_write "$PCI/$1/driver/unbind" "$1" || return 1
    fi
    [[ $2 == none ]] && return 0
    sys_write "$SYS/bus/pci/drivers_probe" "$1" || return 1
    wait_driver "$1" "$2"
}

# PIDs that still have the card open. Removing a driver in use can hang the kernel.
gpu_users() {
    local fn node
    local -a match=()
    for fn in $(slot_functions "$GPU"); do
        for node in "$PCI/$fn"/drm/card* "$PCI/$fn"/drm/renderD*; do
            [[ -e $node ]] && match+=(-o -lname "/dev/dri/${node##*/}")
        done
        for node in "$PCI/$fn"/sound/card*; do
            [[ -e $node ]] || continue
            match+=(-o -lname "/dev/snd/controlC${node##*card}" -o -lname "/dev/snd/pcmC${node##*card}D*")
        done
        [[ $(pci_driver "$fn") == nvidia ]] && match+=(-o -lname "/dev/nvidia*")
    done
    (( ${#match[@]} )) || return 0
    find "$PROC"/[0-9]*/fd \( "${match[@]:1}" \) -printf '%h\n' 2>/dev/null |
        sed 's|/fd$||; s|.*/||' | sort -un
}

wait_gpu_free() {
    local second pid names=""
    for (( second = 0; second < FREE_TIMEOUT; second++ )); do
        [[ -z $(gpu_users) ]] && return 0
        sleep 1
    done
    for pid in $(gpu_users); do
        names+=" $(cat "$PROC/$pid/comm" 2>/dev/null || echo '?')($pid)"
    done
    [[ -z $names ]] && return 0
    fail "the GPU is still used by:$names"
}

stop_desktop() {
    local id
    systemctl is-active --quiet display-manager.service || return 0
    : >"$RUN_DIR/desktop" || return 1
    log "stopping the desktop"
    systemctl stop display-manager.service || return 1
    # Some desktops outlive their login screen and keep the GPU open.
    for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
        case $(loginctl show-session "$id" -p Type --value 2>/dev/null) in
            x11|wayland|mir) loginctl terminate-session "$id" || return 1 ;;
        esac
    done
}

start_desktop() {
    [[ -e $RUN_DIR/desktop ]] || return 0
    log "starting the desktop"
    systemctl start --no-block display-manager.service || { fail "could not restart the desktop"; return 1; }
    rm -f "$RUN_DIR/desktop"
}

# Text consoles hold a framebuffer open on the GPU.
unbind_consoles() {
    local con fb
    for con in "$SYS"/class/vtconsole/vtcon*; do
        grep -qs 'frame buffer' "$con/name" || continue
        [[ $(cat "$con/bind") == 1 ]] || continue
        printf '%s\n' "${con##*/}" >>"$RUN_DIR/consoles" || return 1
        sys_write "$con/bind" 0 || return 1
    done
    # The firmware framebuffer only matters on the card the PC booted with.
    [[ $(pci_attr "$GPU" boot_vga) == 1 ]] || return 0
    for fb in efi-framebuffer simple-framebuffer vesa-framebuffer; do
        [[ -e $SYS/bus/platform/drivers/$fb/$fb.0 ]] || continue
        sys_write "$SYS/bus/platform/drivers/$fb/unbind" "$fb.0" || return 1
    done
}

rebind_consoles() {
    local con failed=0
    [[ -e $RUN_DIR/consoles ]] || return 0
    while read -r con; do
        if [[ $(cat "$SYS/class/vtconsole/$con/bind") != 1 ]]; then
            sys_write "$SYS/class/vtconsole/$con/bind" 1 || failed=1
        fi
    done <"$RUN_DIR/consoles"
    (( failed == 0 )) || { fail "could not restore the text consoles"; return 1; }
    rm -f "$RUN_DIR/consoles"
}

stop_persistence() {
    [[ $(pci_driver "$GPU") == nvidia ]] || return 0
    if systemctl is-active --quiet nvidia-persistenced.service; then
        : >"$RUN_DIR/persistenced" || return 1
        systemctl stop nvidia-persistenced.service || return 1
    fi
}

unload_nvidia() {
    local module
    [[ $(pci_driver "$GPU") == nvidia ]] || return 0
    for module in nvidia_uvm nvidia_drm nvidia_modeset; do
        [[ -d $SYS/module/$module ]] || continue
        modprobe -r "$module" || return 1
    done
}

# nvidia_drm looks for cards when it loads, so this runs once the card is back on its driver.
load_nvidia() {
    local module failed=0
    for module in nvidia_modeset nvidia_drm nvidia_uvm; do
        if ! modprobe "$module"; then fail "could not load $module" || failed=1; fi
    done
    if [[ -e $RUN_DIR/persistenced ]]; then
        systemctl start --no-block nvidia-persistenced.service || return 1
        rm -f "$RUN_DIR/persistenced"
    fi
    (( failed == 0 ))
}

take_gpu() {
    local fn driver
    modprobe vfio-pci || { fail "the vfio-pci module is not available"; return 1; }
    for fn in $(slot_functions "$GPU"); do
        driver=$(pci_driver "$fn")
        printf '%s %s\n' "$fn" "${driver:-none}" || return 1
    done >"$RUN_DIR/drivers.new" || return 1
    mv "$RUN_DIR/drivers.new" "$RUN_DIR/drivers" || return 1
    stop_desktop || { fail "could not stop the desktop"; return 1; }
    # The persistence daemon can itself hold /dev/nvidia* open.
    stop_persistence || { fail "could not stop NVIDIA persistence"; return 1; }
    wait_gpu_free || return 1
    unbind_consoles || { fail "could not release the text consoles"; return 1; }
    unload_nvidia || { fail "the NVIDIA driver is still in use"; return 1; }
    for fn in $(slot_functions "$GPU"); do
        log "$fn -> vfio-pci"
        bind_vfio "$fn" || { fail "could not hand $fn over to vfio-pci"; return 1; }
    done
    if [[ -n $(host_gpus "$GPU") ]]; then rebind_consoles; fi
}

recovery_pending() { [[ -e $RUN_DIR/drivers || -e $RUN_DIR/desktop || -e $RUN_DIR/consoles ]]; }

give_gpu_back() {
    local fn driver nvidia=no failed=0 problem
    if [[ -e $RUN_DIR/drivers ]]; then
        if problem=$(check_card); then
            while read -r fn driver; do
                log "$fn -> $driver"
                if bind_original "$fn" "$driver"; then
                    [[ $driver == nvidia ]] && nvidia=yes
                else
                    fail "could not give $fn back to $driver" || failed=1
                fi
            done <"$RUN_DIR/drivers"
            if [[ $nvidia == yes ]]; then load_nvidia || failed=1; fi
        else
            fail "$problem" || failed=1
        fi
        if (( ! failed )); then rm -f "$RUN_DIR/drivers" || failed=1; fi
    fi
    rebind_consoles || failed=1
    start_desktop || failed=1
    (( failed == 0 ))
}

allow_sleep() { systemctl stop --no-block "gpu-passthrough-nosleep.service" || true; }

# The saved drivers also exist briefly during prepare, before the VM owner is
# written. Never let a manual recovery or a second hook race that transition.
with_gpu_lock() (
    mkdir -p "$RUN_DIR" || return 1
    exec 9<"$RUN_DIR" || return 1
    # Setup may be waiting for libvirt. Never make a prepare hook wait for
    # setup in turn. Release and recovery must finish an existing handover.
    if [[ $1 == vm_prepare ]]; then
        flock -n 9 || { fail "another GPU operation is in progress"; return 1; }
    else
        flock 9 || return 1
    fi
    "$@"
)

vm_prepare() {
    local fn owner problem
    local selected=$GPU signature=$GPU_SIGNATURE expected_mode=$MODE
    if ! load_config || [[ $GPU != "$selected" || $GPU_SIGNATURE != "$signature" || $MODE != "$expected_mode" ]]; then
        fail "GPU configuration changed. Check the VM before starting it again."
        return 1
    fi
    log "VM $1 is starting (mode: $MODE)"
    owner=$(cat "$RUN_DIR/vm" 2>/dev/null)
    if [[ -n $owner ]]; then
        fail "the GPU is already used by the VM $owner"
        return 1
    fi
    # Hardware and groups may have changed since setup.
    problem=$(check_card) || { fail "$problem"; return 1; }
    problem=$(check_iommu_groups "$GPU") || { fail "$problem"; return 1; }
    if recovery_pending; then
        fail "restoration incomplete. Run 'sudo gpu-passthrough recover' first."
        return 1
    fi
    if [[ $MODE == reserved ]]; then
        for fn in $(slot_functions "$GPU"); do
            [[ $(pci_driver "$fn") == vfio-pci ]] ||
                { fail "$fn is not reserved for VMs yet: reboot, then run 'gpu-passthrough status'"; return 1; }
        done
    elif ! shared_drivers_ready; then
        fail "the GPU is not on its host driver. Reboot after switching from reserved, then check status."
        return 1
    elif ! take_gpu; then
        give_gpu_back
        return 1
    fi
    if ! printf '%s\n' "$1" >"$RUN_DIR/vm"; then
        if [[ $MODE == shared ]]; then give_gpu_back; fi
        return 1
    fi
    systemctl start --no-block gpu-passthrough-nosleep.service || true
}

vm_started() {
    [[ $(cat "$RUN_DIR/vm" 2>/dev/null) == "$1" ]] || return 0
    # Without a second GPU the desktop has nowhere to go: it waits for the VM to stop.
    if [[ -n $(host_gpus "$GPU") ]]; then start_desktop; fi
}

vm_release() {
    local failed=0
    [[ $(cat "$RUN_DIR/vm" 2>/dev/null) == "$1" ]] || return 0
    log "VM $1 has stopped"
    if [[ $MODE == shared ]]; then give_gpu_back || failed=1; fi
    rm -f "$RUN_DIR/vm"
    allow_sleep
    (( failed == 0 ))
}

# libvirt calls: <vm> <operation> <sub-operation> <extra>, with the VM's XML on stdin.
hook_main() {
    local vm=$1 operation=$2/$3 xml fn
    xml=$(cat)
    load_config || return 0
    case $operation in
        prepare/begin)
            # Only VMs that were given the GPU are concerned.
            [[ $xml == *"$(libvirt_address "$GPU")"* ]] || return 0
            for fn in $(slot_functions "$GPU"); do
                if [[ $xml != *"$(libvirt_address "$fn")"* ]]; then
                    fail "incomplete card in VM $vm. Run gpu-passthrough attach for this VM."
                    return 1
                fi
            done
            with_gpu_lock vm_prepare "$vm" ;;
        started/begin|release/end)
            [[ $(cat "$RUN_DIR/vm" 2>/dev/null) == "$vm" ]] || return 0
            if [[ $operation == started/begin ]]; then
                with_gpu_lock vm_started "$vm"
            else
                with_gpu_lock vm_release "$vm"
            fi ;;
    esac
}
