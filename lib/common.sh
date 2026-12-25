# shellcheck shell=bash disable=SC2034 # most variables are used by the files that load this one
# Shared helpers: logging, configuration and PCI detection. Nothing here changes the system.

# GP_ROOT points every path at a fake system. It exists for the test suite only.
ROOT="${GP_ROOT:-}"
SYS="$ROOT/sys"
PROC="$ROOT/proc"
CONF="$ROOT/etc/gpu-passthrough.conf"
STATE_DIR="$ROOT/var/lib/gpu-passthrough"
RUN_DIR="$ROOT/run/gpu-passthrough"
LOG_FILE="$ROOT/var/log/gpu-passthrough.log"
PCI="$SYS/bus/pci/devices"

info() { printf '  %s\n' "$*"; }
ok()   { printf '  [ok] %s\n' "$*"; }
warn() { printf '  [!]  %s\n' "$*" >&2; }
die()  { printf '\nError: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Values read from (and written to) $CONF.
GPU=""   # PCI address of the GPU given to the VM, e.g. 0000:03:00.0
GPU_SIGNATURE=""
MODE=""  # reserved | shared

load_config() {
    [[ -r $CONF ]] || return 1
    # shellcheck source=/dev/null
    source "$CONF"
}

pci_attr() { cat "$PCI/$1/$2" 2>/dev/null || true; }

pci_id() {
    local vendor device
    vendor=$(pci_attr "$1" vendor)
    device=$(pci_attr "$1" device)
    printf '%s:%s\n' "${vendor#0x}" "${device#0x}"
}

pci_driver() {
    local link
    link=$(readlink "$PCI/$1/driver" 2>/dev/null) || return 0
    printf '%s\n' "${link##*/}"
}

pci_label() {
    local text=""
    have lspci && text=$(lspci -s "$1" 2>/dev/null | cut -d' ' -f2- || true)
    printf '%s\n' "${text:-PCI device $(pci_id "$1")}"
}

is_gpu() { [[ $(pci_attr "$1" class) == 0x03* ]]; }

list_gpus() {
    local path
    for path in "$PCI"/*; do
        [[ -e $path ]] || continue
        if is_gpu "${path##*/}"; then printf '%s\n' "${path##*/}"; fi
    done
}

# Every function of a card: video, HDMI audio, USB-C controller...
slot_functions() {
    local path
    for path in "$PCI/${1%.*}".*; do
        [[ -e $path ]] && printf '%s\n' "${path##*/}"
    done
    return 0
}

# Graphics built into the CPU. Intel puts them on bus 00. AMD puts them next to the CPU's own
# functions (vendor 1022), which never happens on a graphics card.
is_integrated() {
    local fn
    case $(pci_attr "$1" vendor) in
        0x8086) [[ $1 == 0000:00:* ]] && return 0 ;;
        0x1002)
            [[ $1 == 0000:00:* ]] && return 0
            for fn in $(slot_functions "$1"); do
                [[ $(pci_attr "$fn" vendor) == 0x1022 ]] && return 0
            done ;;
    esac
    return 1
}

# GPUs left to Linux once the given one belongs to the VM.
host_gpus() {
    local gpu
    for gpu in $(list_gpus); do
        if [[ ${gpu%.*} != "${1%.*}" ]]; then printf '%s\n' "$gpu"; fi
    done
}

has_monitor() { grep -qsx connected "$PCI/$1"/drm/card*/card*-*/status; }

host_display_ready() {
    local gpu driver
    for gpu in $(host_gpus "$GPU"); do
        driver=$(pci_driver "$gpu")
        [[ -n $driver && $driver != vfio-pci ]] && has_monitor "$gpu" && return 0
    done
    return 1
}

# PCI addresses can be reused. Remember the type and IDs of every function
# that setup selected, including audio and any on-card USB controllers.
card_signature() {
    local fn id class
    local -a parts=()
    for fn in $(slot_functions "$1"); do
        id=$(pci_id "$fn")
        class=$(pci_attr "$fn" class)
        [[ $id =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{4}$ && -n $class ]] || return 1
        parts+=("${fn##*.}:$id:$class")
    done
    (( ${#parts[@]} )) || return 1
    printf '%s\n' "${parts[*]}"
}

check_card() {
    local current
    if ! is_gpu "$GPU" || is_integrated "$GPU" || ! current=$(card_signature "$GPU") ||
       [[ $current != "$GPU_SIGNATURE" ]]; then
        printf 'Cannot verify the card at %s. Check the hardware, then run setup --gpu ADDRESS.\n' "$GPU"
        return 1
    fi
}

shared_drivers_ready() {
    local fn
    [[ -n $(pci_driver "$GPU") ]] || return 1
    for fn in $(slot_functions "$GPU"); do
        [[ $(pci_driver "$fn") != vfio-pci ]] || return 1
    done
}

# System-wide check for the first setup step, before the IOMMU is enabled.
iommu_active() { compgen -G "$SYS/kernel/iommu_groups/*" >/dev/null; }

# Devices that share an IOMMU group with the GPU without being part of the card.
# PCI bridges are fine, anything else would have to follow the GPU into the VM.
group_conflicts() {
    local fn path other
    for fn in $(slot_functions "$1"); do
        for path in "$PCI/$fn"/iommu_group/devices/*; do
            [[ -e $path ]] || continue
            other=${path##*/}
            [[ ${other%.*} == "${1%.*}" ]] && continue
            [[ $(pci_attr "$other" class) == 0x060[04]* ]] && continue
            printf '%s\n' "$other"
        done
    done | sort -u
}

# A group elsewhere on the host says nothing about this card. Each function
# must appear in its own group's device list, even if the groups differ.
check_iommu_groups() {
    local fn conflicts
    if [[ ! -e $PCI/$1 ]]; then
        printf '%s is missing.\n' "$1"
        return 1
    fi
    for fn in $(slot_functions "$1"); do
        if [[ ! -e $PCI/$fn/iommu_group/devices/$fn ]]; then
            printf '%s has no IOMMU group. Check VT-d or IOMMU in the BIOS.\n' "$fn"
            return 1
        fi
    done
    conflicts=$(group_conflicts "$1")
    if [[ -n $conflicts ]]; then
        printf 'the card shares its IOMMU group with other devices: %s. Try another PCIe slot or a BIOS update.\n' "${conflicts//$'\n'/ }"
        return 1
    fi
}

# Devices outside the card that carry one of its vendor:device IDs.
id_conflicts() {
    local ids path dev
    ids=" $(for dev in $(slot_functions "$1"); do pci_id "$dev"; done | tr '\n' ' ')"
    for path in "$PCI"/*; do
        dev=${path##*/}
        [[ ${dev%.*} == "${1%.*}" ]] && continue
        if [[ $ids == *" $(pci_id "$dev") "* ]]; then printf '%s\n' "$dev"; fi
    done
}

# The <source> address libvirt writes for a PCI host device.
libvirt_address() {
    local domain bus rest
    IFS=: read -r domain bus rest <<<"$1"
    printf "<address domain='0x%s' bus='0x%s' slot='0x%s' function='0x%s'/>\n" \
        "$domain" "$bus" "${rest%.*}" "${rest#*.}"
}
