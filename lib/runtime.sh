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
    [[ $(pci_driver "$1") == "$2" ]] && return 0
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
    : >"$RUN_DIR/desktop"
    log "stopping the desktop"
    systemctl stop display-manager.service
    # Some desktops outlive their login screen and keep the GPU open.
    for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
        case $(loginctl show-session "$id" -p Type --value 2>/dev/null) in
            x11|wayland|mir) loginctl terminate-session "$id" || true ;;
        esac
    done
}

start_desktop() {
    [[ -e $RUN_DIR/desktop ]] || return 0
    log "starting the desktop"
    if systemctl start --no-block display-manager.service; then rm -f "$RUN_DIR/desktop"; fi
}

# Text consoles hold a framebuffer open on the GPU.
unbind_consoles() {
    local con fb
    for con in "$SYS"/class/vtconsole/vtcon*; do
        grep -qs 'frame buffer' "$con/name" || continue
        [[ $(cat "$con/bind") == 1 ]] || continue
        sys_write "$con/bind" 0 && printf '%s\n' "${con##*/}" >>"$RUN_DIR/consoles"
    done
    # The firmware framebuffer only matters on the card the PC booted with.
    [[ $(pci_attr "$GPU" boot_vga) == 1 ]] || return 0
    for fb in efi-framebuffer simple-framebuffer vesa-framebuffer; do
        [[ -e $SYS/bus/platform/drivers/$fb/$fb.0 ]] || continue
        sys_write "$SYS/bus/platform/drivers/$fb/unbind" "$fb.0" || true
    done
}

rebind_consoles() {
    local con
    [[ -e $RUN_DIR/consoles ]] || return 0
    while read -r con; do
        sys_write "$SYS/class/vtconsole/$con/bind" 1 || true
    done <"$RUN_DIR/consoles"
    rm -f "$RUN_DIR/consoles"
}

unload_nvidia() {
    local module
    [[ $(pci_driver "$GPU") == nvidia ]] || return 0
    if systemctl is-active --quiet nvidia-persistenced.service; then
        systemctl stop nvidia-persistenced.service
        : >"$RUN_DIR/persistenced"
    fi
    for module in nvidia_uvm nvidia_drm nvidia_modeset; do
        [[ -d $SYS/module/$module ]] || continue
        modprobe -r "$module" || return 1
    done
}

# nvidia_drm looks for cards when it loads, so this runs once the card is back on its driver.
load_nvidia() {
    local module
    for module in nvidia_modeset nvidia_drm nvidia_uvm; do
        modprobe "$module" || log "could not load $module"
    done
    if [[ -e $RUN_DIR/persistenced ]]; then
        systemctl start --no-block nvidia-persistenced.service || true
        rm -f "$RUN_DIR/persistenced"
    fi
}

take_gpu() {
    local fn driver
    if [[ ! -e $RUN_DIR/drivers ]]; then
        for fn in $(slot_functions "$GPU"); do
            driver=$(pci_driver "$fn")
            printf '%s %s\n' "$fn" "${driver:-none}"
        done >"$RUN_DIR/drivers"
    fi
    modprobe vfio-pci || { fail "the vfio-pci module is not available"; return 1; }
    stop_desktop
    wait_gpu_free || return 1
    unbind_consoles
    unload_nvidia || { fail "the NVIDIA driver is still in use"; return 1; }
    for fn in $(slot_functions "$GPU"); do
        log "$fn -> vfio-pci"
        bind_vfio "$fn" || { fail "could not hand $fn over to vfio-pci"; return 1; }
    done
    if [[ -n $(host_gpus "$GPU") ]]; then rebind_consoles; fi
}

give_gpu_back() {
    local fn driver nvidia=no
    if [[ -e $RUN_DIR/drivers ]]; then
        while read -r fn driver; do
            log "$fn -> $driver"
            [[ $driver == nvidia ]] && nvidia=yes
            bind_original "$fn" "$driver" || fail "could not give $fn back to $driver" || true
        done <"$RUN_DIR/drivers"
        if [[ $nvidia == yes ]]; then load_nvidia; fi
        rm -f "$RUN_DIR/drivers"
    fi
    rebind_consoles
    start_desktop
}

allow_sleep() { systemctl stop --no-block "gpu-passthrough-nosleep.service" || true; }

vm_prepare() {
    local fn owner
    mkdir -p "$RUN_DIR"
    log "VM $1 is starting (mode: $MODE)"
    owner=$(cat "$RUN_DIR/vm" 2>/dev/null)
    if [[ -n $owner && $owner != "$1" ]]; then
        fail "the GPU is already used by the VM $owner"
        return 1
    fi
    if [[ $MODE == reserved ]]; then
        for fn in $(slot_functions "$GPU"); do
            [[ $(pci_driver "$fn") == vfio-pci ]] ||
                { fail "$fn is not reserved for VMs yet: reboot, then run 'gpu-passthrough status'"; return 1; }
        done
    elif ! take_gpu; then
        give_gpu_back
        return 1
    fi
    printf '%s\n' "$1" >"$RUN_DIR/vm"
    systemctl start --no-block gpu-passthrough-nosleep.service || true
}

vm_started() {
    [[ $(cat "$RUN_DIR/vm" 2>/dev/null) == "$1" ]] || return 0
    # Without a second GPU the desktop has nowhere to go: it waits for the VM to stop.
    if [[ -n $(host_gpus "$GPU") ]]; then start_desktop; fi
}

vm_release() {
    [[ $(cat "$RUN_DIR/vm" 2>/dev/null) == "$1" ]] || return 0
    log "VM $1 has stopped"
    if [[ $MODE == shared ]]; then give_gpu_back; fi
    rm -f "$RUN_DIR/vm"
    allow_sleep
}

# libvirt calls: <vm> <operation> <sub-operation> <extra>, with the VM's XML on stdin.
hook_main() {
    local vm=$1 operation=$2/$3 xml
    xml=$(cat)
    load_config || return 0
    case $operation in
        prepare/begin)
            # Only VMs that were given the GPU are concerned.
            [[ $xml == *"$(libvirt_address "$GPU")"* ]] || return 0
            vm_prepare "$vm" ;;
        started/begin) vm_started "$vm" ;;
        release/end)   vm_release "$vm" ;;
    esac
}
