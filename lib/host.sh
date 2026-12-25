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
ARGS_FILE="$STATE_DIR/kernel-args"   # line 1: bootloader, line 2: arguments we added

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
    local dir
    for dir in "$ROOT/boot" "$ROOT/efi" "$ROOT/boot/efi"; do
        compgen -G "$dir/loader/entries/*.conf" && return 0
    done
    return 0
}

# edit_words add|remove "current words" word... -> prints the new list
edit_words() {
    local action=$1 word
    local -a words
    read -ra words <<<"$2"
    shift 2
    if [[ $action == add ]]; then
        for word in "$@"; do
            [[ " ${words[*]} " == *" $word "* ]] || words+=("$word")
        done
    else
        local -a kept=()
        for word in "${words[@]}"; do
            [[ " $* " == *" $word "* ]] || kept+=("$word")
        done
        words=("${kept[@]}")
    fi
    printf '%s\n' "${words[*]}"
}

# Rewrite a file from stdin while keeping its owner and permissions, after saving a copy.
# stdin is read to the end before writing, so it may come from the same file.
replace_file() {
    local content backup
    content=$(cat)
    backup="$STATE_DIR/backup/${1#"$ROOT"/}"
    if [[ ! -e $backup ]]; then
        mkdir -p "${backup%/*}"
        cp -p "$1" "$backup"
    fi
    printf '%s\n' "$content" >"$1"
}

# shellcheck disable=SC2094 # see replace_file
edit_grub() {
    local action=$1 var=GRUB_CMDLINE_LINUX_DEFAULT file="$ROOT/etc/default/grub" line value quote rest
    shift
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == "$var="* ]]; then
            value=${line#"$var="}
            quote=${value:0:1}
            rest=""
            if [[ $quote == [\"\'] ]]; then
                value=${value:1}
                rest=${value##*"$quote"}
                value=${value%"$quote"*}
            else
                quote='"'
            fi
            line="$var=$quote$(edit_words "$action" "$value" "$@")$quote$rest"
        fi
        printf '%s\n' "$line"
    done <"$file" | replace_file "$file"
    if [[ $action == add ]] && ! grep -q "^$var=" "$file"; then
        printf '%s="%s"\n' "$var" "$*" >>"$file"
    fi
}

# shellcheck disable=SC2094 # see replace_file
edit_loader_entry() {
    local action=$1 file=$2 line
    shift 2
    grep -q '^linux[[:space:]]' "$file" || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line =~ ^options[[:space:]]+(.*)$ ]]; then
            line="options $(edit_words "$action" "${BASH_REMATCH[1]}" "$@")"
        fi
        printf '%s\n' "$line"
    done <"$file" | replace_file "$file"
}

apply_kernel_args() {
    local bootloader=$1 action=$2 file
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
            edit_words "$action" "$(tr '\n' ' ' <"$file")" "$@" | replace_file "$file"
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
    for arg in "$@"; do
        grep -qwF -- "$arg" "$PROC/cmdline" || new+=("$arg")
    done
    (( ${#new[@]} )) || return 0
    bootloader=$(detect_bootloader)
    [[ $bootloader == unknown ]] &&
        die "unknown bootloader. Add these kernel arguments yourself, then run setup again: ${new[*]}"
    apply_kernel_args "$bootloader" add "${new[@]}"
    mkdir -p "$STATE_DIR"
    [[ -e $ARGS_FILE ]] && read -ra all < <(sed -n 2p "$ARGS_FILE")
    printf '%s\n%s\n' "$bootloader" "$(edit_words add "${all[*]}" "${new[@]}")" >"$ARGS_FILE"
}

remove_kernel_args() {
    local bootloader
    local -a args
    [[ -e $ARGS_FILE ]] || return 0
    { read -r bootloader; read -ra args; } <"$ARGS_FILE"
    if (( ${#args[@]} )); then apply_kernel_args "$bootloader" remove "${args[@]}"; fi
    rm -f "$ARGS_FILE"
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
    case $(detect_initramfs) in
        mkinitcpio) mkinitcpio -P ;;
        initramfs-tools) update-initramfs -u -k all ;;
        dracut) dracut --regenerate-all --force ;;
    esac
}

reserve_gpu() {
    local driver
    mkdir -p "${MODPROBE_CONF%/*}"
    {
        echo "# Written by gpu-passthrough"
        echo "options vfio-pci ids=$(vfio_ids)"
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
    if vfio_builtin; then add_kernel_args "vfio-pci.ids=$(vfio_ids)"; fi
    rebuild_initramfs
}

unreserve_gpu() {
    [[ -e $MODPROBE_CONF ]] || return 0
    rm -f "$MODPROBE_CONF" "$MKINITCPIO_CONF" "$DRACUT_CONF" "$INITRAMFS_HOOK"
    rebuild_initramfs
}

# --- Files ----------------------------------------------------------------------------------

save_config() {
    mkdir -p "${CONF%/*}"
    printf '# Written by "gpu-passthrough setup"\nGPU=%q\nMODE=%q\n' "$GPU" "$MODE" >"$CONF"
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
