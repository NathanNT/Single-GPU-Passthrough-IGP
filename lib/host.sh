# shellcheck shell=bash
# Changes made to the host by "setup", and how "uninstall" undoes them.

PREFIX="$ROOT/usr/local/lib/gpu-passthrough"
COMMAND="$ROOT/usr/local/bin/gpu-passthrough"
HOOK="$ROOT/etc/libvirt/hooks/qemu.d/gpu-passthrough"
UNIT="$ROOT/etc/systemd/system/gpu-passthrough-nosleep.service"
MODPROBE_CONF="$ROOT/etc/modprobe.d/gpu-passthrough.conf"
MKINITCPIO_CONF="$ROOT/etc/mkinitcpio.conf.d/gpu-passthrough.conf"
DRACUT_CONF="$ROOT/etc/dracut.conf.d/90-gpu-passthrough.conf"
INITRAMFS_HOOK="$ROOT/etc/initramfs-tools/hooks/gpu-passthrough"
ARGS_FILE="$STATE_DIR/kernel-args"   # bootloader and requested arguments, narrowed down per file below
ARG_RECORDS="$STATE_DIR/kernel-files"
INITRAMFS_PENDING="$STATE_DIR/initramfs-pending"

# --- Packages and libvirt -------------------------------------------------------------------

install_packages() {
    if have pacman; then
        # -S without -y: refreshing the database without a full upgrade can break Arch.
        pacman -S --needed --noconfirm qemu-desktop libvirt virt-manager virt-install \
            edk2-ovmf swtpm dnsmasq pciutils
    elif have apt-get; then
        apt-get update
        apt-get install -y qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
            virt-manager virtinst ovmf swtpm swtpm-tools pciutils
    elif have dnf; then
        dnf install -y qemu-kvm libvirt virt-manager virt-install edk2-ovmf swtpm swtpm-tools pciutils
    elif have zypper; then
        zypper --non-interactive install qemu-kvm libvirt virt-manager virt-install \
            qemu-ovmf-x86_64 swtpm dnsmasq pciutils
    else
        die "unknown package manager. Install QEMU, libvirt, virt-install and OVMF, then use --no-packages."
    fi
}

# libvirt runs either as one daemon (libvirtd) or as several (virtqemud...).
uses_modular_libvirt() {
    systemctl is-enabled --quiet virtqemud.socket 2>/dev/null && return 0
    ! systemctl cat libvirtd.service >/dev/null 2>&1
}

start_libvirt() {
    local name
    if uses_modular_libvirt; then
        for name in virtqemud virtnetworkd virtnodedevd virtstoraged; do
            systemctl enable --now "$name.socket" || warn "could not start $name"
        done
        systemctl try-restart virtqemud.service
    else
        systemctl enable libvirtd.service
        systemctl restart libvirtd.service
    fi
    virsh -c qemu:///system net-autostart default >/dev/null 2>&1 || true
    virsh -c qemu:///system net-start default >/dev/null 2>&1 || true
}

allow_user() {
    local user=${SUDO_USER:-}
    [[ -n $user && $user != root ]] || return 0
    getent group libvirt >/dev/null || return 0
    usermod -aG libvirt "$user"
}

# --- Kernel arguments -----------------------------------------------------------------------

detect_bootloader() {
    if have kernelstub; then echo kernelstub
    elif have grubby; then echo grubby
    elif [[ -f $ROOT/etc/default/grub ]] && { have update-grub || have grub-mkconfig || have grub2-mkconfig; }; then
        echo grub
    elif [[ -f $ROOT/etc/kernel/cmdline ]]; then echo kernel-cmdline
    elif [[ -n $(loader_entries) ]]; then echo systemd-boot
    else echo unknown
    fi
}

loader_entries() {
    local dir file found=no
    for dir in "$ROOT/boot" "$ROOT/efi" "$ROOT/boot/efi"; do
        for file in "$dir"/loader/entries/*.conf; do
            [[ -f $file ]] || continue
            grep -q '^linux[[:space:]]' "$file" || continue
            printf '%s\n' "$file"
            found=yes
        done
        [[ $found == yes ]] && break
    done
    return 0
}

# Merge two lists of kernel arguments without taking ownership twice.
merge_args() {
    local word
    local -a words
    read -ra words <<<"$1"
    shift
    for word in "$@"; do
        [[ " ${words[*]} " == *" $word "* ]] || words+=("$word")
    done
    printf '%s\n' "${words[*]}"
}

# /proc/cmdline describes the current boot, not necessarily the next one.
# Record ownership per file before writing, so even a failed regeneration
# can be undone without removing options the user had already configured.
tracked_words() {
    local file=$1 action=$2 value=$3 prior=$4 word record owned="" backup
    local -a changes=() existing=()
    shift 4
    record="$ARG_RECORDS/${file#"$ROOT"/}"
    backup="$STATE_DIR/backup/${file#"$ROOT"/}"
    if [[ -f $record ]]; then owned=$(<"$record"); fi
    if [[ $action == add ]]; then
        mkdir -p "${record%/*}" || return 1
        read -ra existing <<<"$prior $value"
        for word in "$@"; do
            [[ " ${existing[*]} " == *" $word "* ]] || changes+=("$word")
        done
        merge_args "$owned" "${changes[@]}" >"$record" || return 1
    else
        for word in "$@"; do
            if [[ " $owned " == *" $word "* ]]; then
                changes+=("$word")
            elif [[ ! -f $record && -f $backup ]] && ! grep -qwF -- "$word" "$backup"; then
                # Upgrade from a version that only saved the original files.
                changes+=("$word")
            fi
        done
    fi
    # Keep spacing (including within quoted values) outside the edited arguments.
    for word in "${changes[@]}"; do
        if [[ $action == add ]]; then
            value+="${value:+ }$word"
        elif [[ $value == "$word" ]]; then
            value=""
        elif [[ $value == "$word "* ]]; then
            value=${value#"$word "}
        else
            value="${value} "
            value=${value/" $word "/ }
            value=${value% }
        fi
    done
    printf '%s\n' "$value"
}

# Keep the file's owner and permissions and save a copy before the first edit.
replace_file() {
    local backup
    backup="$STATE_DIR/backup/${1#"$ROOT"/}"
    if [[ ! -e $backup ]]; then
        mkdir -p "${backup%/*}"
        cp -p "$1" "$backup"
    fi
    printf '%s' "$2" >"$1"
}

edit_grub() {
    local action=$1 var=GRUB_CMDLINE_LINUX_DEFAULT file="$ROOT/etc/default/grub" line value quote rest content=""
    local created="$ARG_RECORDS/grub-created" last=-1 i
    local double='^"(([^"\\]|\\.)*)"([[:space:]]*(#.*)?)$'
    local single="^'([^']*)'([[:space:]]*(#.*)?)$"
    local plain='^([[:alnum:]_.,=:/+-]*)([[:space:]]+(#.*)?)?$'
    local -a lines
    shift
    mapfile -t lines <"$file"
    # Only the last assignment takes effect. Never parse quotes in a comment
    # as part of the command line, or evaluate the file as shell code.
    for i in "${!lines[@]}"; do
        if [[ ${lines[i]} == "$var="* ]]; then last=$i; fi
    done
    for i in "${!lines[@]}"; do
        line=${lines[i]}
        if (( i == last )); then
            value=${line#"$var="}
            quote=${value:0:1}
            if [[ $value =~ $double ]]; then
                rest=${BASH_REMATCH[3]}
            elif [[ $value =~ $single ]]; then
                rest=${BASH_REMATCH[2]}
            elif [[ $value =~ $plain ]]; then
                rest=${BASH_REMATCH[2]}
                quote='"'
            else
                die "cannot safely edit $var in $file. Check the GRUB configuration."
            fi
            value=$(tracked_words "$file" "$action" "${BASH_REMATCH[1]}" "" "$@")
            if [[ $action == remove && -z $value && -f $created ]]; then continue; fi
            line="$var=$quote$value$quote$rest"
        fi
        content+="$line"$'\n'
    done
    if [[ $action == add && $last == -1 ]]; then
        value=$(tracked_words "$file" add "" "" "$@")
        : >"$created"
        content+="$var=\"$value\""$'\n'
    fi
    replace_file "$file" "$content"
}

edit_loader_entry() {
    local action=$1 file=$2 line value="" prior="" content="" last=-1 i
    local created="$ARG_RECORDS/${2#"$ROOT"/}.created"
    local -a lines
    shift 2
    grep -q '^linux[[:space:]]' "$file" || return 0
    mapfile -t lines <"$file"
    # Multiple options lines are cumulative. Append once, on the last line.
    for i in "${!lines[@]}"; do
        if [[ ${lines[i]} =~ ^options([[:space:]]+(.*))?$ ]]; then
            prior+=" $value"
            value=${BASH_REMATCH[2]}
            last=$i
        fi
    done
    for i in "${!lines[@]}"; do
        line=${lines[i]}
        if (( i == last )); then
            value=$(tracked_words "$file" "$action" "$value" "$prior" "$@")
            if [[ $action == remove && -z $value && -f $created ]]; then continue; fi
            line="options $value"
        fi
        content+="$line"$'\n'
    done
    if [[ $action == add && $last == -1 ]]; then
        value=$(tracked_words "$file" add "" "" "$@")
        : >"$created"
        content+="options $value"$'\n'
    fi
    replace_file "$file" "$content"
}

apply_kernel_args() {
    local bootloader=$1 action=$2 file value
    shift 2
    case $bootloader in
        kernelstub)
            if [[ $action == add ]]; then kernelstub -a "$*"; else kernelstub -d "$*"; fi ;;
        grubby)
            if [[ $action == add ]]; then
                grubby --update-kernel=ALL --args="$*"
            else
                grubby --update-kernel=ALL --remove-args="$*"
            fi ;;
        grub)
            edit_grub "$action" "$@"
            if have update-grub; then update-grub
            elif have grub-mkconfig; then grub-mkconfig -o "$ROOT/boot/grub/grub.cfg"
            else grub2-mkconfig -o "$ROOT/boot/grub2/grub.cfg"
            fi ;;
        kernel-cmdline)
            file="$ROOT/etc/kernel/cmdline"
            value=$(<"$file")
            value=$(tracked_words "$file" "$action" "${value//$'\n'/ }" "" "$@")
            replace_file "$file" "$value"$'\n'
            if have reinstall-kernels; then reinstall-kernels
            elif have mkinitcpio; then mkinitcpio -P
            else kernel-install add-all
            fi ;;
        systemd-boot)
            while read -r file; do
                edit_loader_entry "$action" "$file" "$@"
            done < <(loader_entries) ;;
    esac
}

add_kernel_args() {
    local bootloader arg
    local -a new=() all=()
    bootloader=$(detect_bootloader)
    for arg in "$@"; do
        # File-backed loaders can be checked directly. The running kernel
        # may still have the reservation removed earlier in this boot.
        case $bootloader in
            grub|systemd-boot|kernel-cmdline) new+=("$arg") ;;
            *) grep -qwF -- "$arg" "$PROC/cmdline" || new+=("$arg") ;;
        esac
    done
    (( ${#new[@]} )) || return 0
    [[ $bootloader == unknown ]] &&
        die "unknown bootloader. Add these kernel arguments yourself, then run setup again: ${new[*]}"
    mkdir -p "$STATE_DIR"
    [[ -e $ARGS_FILE ]] && read -ra all < <(sed -n 2p "$ARGS_FILE")
    printf '%s\n%s\n' "$bootloader" "$(merge_args "${all[*]}" "${new[@]}")" >"$ARGS_FILE"
    apply_kernel_args "$bootloader" add "${new[@]}"
}

remove_kernel_args() {
    local bootloader arg
    local -a args remove=() keep=()
    [[ -e $ARGS_FILE ]] || return 0
    { read -r bootloader; read -ra args; } <"$ARGS_FILE"
    for arg in "${args[@]}"; do
        if [[ ${1:-all} == vfio && $arg != vfio-pci.ids=* ]]; then
            keep+=("$arg")
        else
            remove+=("$arg")
        fi
    done
    (( ${#remove[@]} )) || return 0
    apply_kernel_args "$bootloader" remove "${remove[@]}"
    if (( ${#keep[@]} )); then
        printf '%s\n%s\n' "$bootloader" "${keep[*]}" >"$ARGS_FILE"
    else
        rm -f "$ARGS_FILE"
        rm -rf "${ARG_RECORDS:?}"
    fi
}

# --- Reserving the card at boot -------------------------------------------------------------

vfio_builtin() { grep -qs '/vfio-pci\.ko' "$ROOT/lib/modules/$(uname -r)/modules.builtin"; }

vfio_ids() {
    local fn
    for fn in $(slot_functions "$GPU"); do pci_id "$fn"; done | sort -u | paste -sd,
}

detect_initramfs() {
    if have mkinitcpio; then echo mkinitcpio
    elif [[ -e $ROOT/usr/share/initramfs-tools/hook-functions ]]; then echo initramfs-tools
    elif have dracut; then echo dracut
    else echo unknown
    fi
}

rebuild_initramfs() {
    mkdir -p "$STATE_DIR"
    : >"$INITRAMFS_PENDING"
    case $(detect_initramfs) in
        mkinitcpio) mkinitcpio -P ;;
        initramfs-tools) update-initramfs -u -k all ;;
        dracut) dracut --regenerate-all --force ;;
        *) die "unknown initramfs tool. Restore the tool and retry." ;;
    esac
    rm -f "$INITRAMFS_PENDING"
}

reserve_gpu() {
    local driver arg ids
    local -a previous
    ids=$(vfio_ids)
    if [[ -e $ARGS_FILE ]]; then
        read -ra previous < <(sed -n 2p "$ARGS_FILE")
        for arg in "${previous[@]}"; do
            if [[ $arg == vfio-pci.ids=* && $arg != "vfio-pci.ids=$ids" ]]; then
                remove_kernel_args vfio
                break
            fi
        done
    fi
    mkdir -p "${MODPROBE_CONF%/*}"
    {
        echo "# Written by gpu-passthrough"
        echo "options vfio-pci ids=$ids"
        # vfio-pci must claim the card before the drivers that would normally use it.
        for driver in amdgpu radeon nouveau nvidia nvidia_drm nvidiafb xe snd_hda_intel xhci_pci i2c_nvidia_gpu; do
            echo "softdep $driver pre: vfio-pci"
        done
    } >"$MODPROBE_CONF"

    case $(detect_initramfs) in
        mkinitcpio)
            mkdir -p "${MKINITCPIO_CONF%/*}"
            # shellcheck disable=SC2016 # expanded by mkinitcpio
            echo 'MODULES=(vfio_pci vfio vfio_iommu_type1 "${MODULES[@]}")' >"$MKINITCPIO_CONF" ;;
        dracut)
            mkdir -p "${DRACUT_CONF%/*}"
            echo 'force_drivers+=" vfio_pci vfio vfio_iommu_type1 "' >"$DRACUT_CONF" ;;
        initramfs-tools)
            mkdir -p "${INITRAMFS_HOOK%/*}"
            cat >"$INITRAMFS_HOOK" <<'HOOK'
#!/bin/sh
# Written by gpu-passthrough
case "$1" in prereqs) echo ""; exit 0 ;; esac
. /usr/share/initramfs-tools/hook-functions
force_load vfio_pci
force_load vfio_iommu_type1
HOOK
            chmod 755 "$INITRAMFS_HOOK" ;;
    esac
    # Module options are ignored when vfio-pci is part of the kernel itself.
    if vfio_builtin; then add_kernel_args "vfio-pci.ids=$ids"; fi
    rebuild_initramfs
}

unreserve_gpu() {
    remove_kernel_args vfio
    [[ -e $MODPROBE_CONF || -e $INITRAMFS_PENDING ]] || return 0
    mkdir -p "$STATE_DIR"
    : >"$INITRAMFS_PENDING"
    rm -f "$MODPROBE_CONF" "$MKINITCPIO_CONF" "$DRACUT_CONF" "$INITRAMFS_HOOK"
    rebuild_initramfs
}

# --- Files ----------------------------------------------------------------------------------

save_config() {
    mkdir -p "${CONF%/*}"
    printf '# Written by "gpu-passthrough setup"\nGPU=%q\nMODE=%q\nGPU_SIGNATURE=%q\n' \
        "$GPU" "$MODE" "$GPU_SIGNATURE" >"$CONF"
}

install_files() {
    if [[ $SOURCE_DIR != "$PREFIX" ]]; then
        install -Dm755 "$SOURCE_DIR/gpu-passthrough" "$PREFIX/gpu-passthrough"
        install -Dm644 -t "$PREFIX/lib" "$SOURCE_DIR"/lib/*.sh
        install -Dm755 -t "$PREFIX/hooks" "$SOURCE_DIR/hooks/gpu-passthrough"
        install -Dm644 -t "$PREFIX/systemd" "$SOURCE_DIR/systemd/gpu-passthrough-nosleep.service"
    fi
    mkdir -p "${COMMAND%/*}"
    ln -sfn /usr/local/lib/gpu-passthrough/gpu-passthrough "$COMMAND"
    install -Dm755 "$PREFIX/hooks/gpu-passthrough" "$HOOK"
    install -Dm644 "$PREFIX/systemd/gpu-passthrough-nosleep.service" "$UNIT"
    systemctl daemon-reload
    if have restorecon; then restorecon -RF "${HOOK%/*}" "$PREFIX" || true; fi
}

# Hooks of older versions would fight with the new one. They are moved, never deleted.
legacy_files() {
    local file
    for file in "$ROOT"/bin/vfio-startup.sh "$ROOT"/bin/vfio-teardown.sh \
        "$ROOT"/etc/libvirt/hooks/qemu.d/*/*/*/{load-vfio,reload-gdm-vt,unload-vfio}.sh{,.bkp}; do
        if [[ -e $file ]]; then printf '%s\n' "$file"; fi
    done
    file="$ROOT/etc/libvirt/hooks/qemu"
    if grep -qs '/bin/vfio-startup\.sh' "$file"; then printf '%s\n' "$file"; fi
}

retire_legacy_files() {
    local file target
    while read -r file; do
        target="$STATE_DIR/old-version/${file#"$ROOT"/}"
        mkdir -p "${target%/*}"
        mv "$file" "$target"
    done < <(legacy_files)
}
