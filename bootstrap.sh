#!/usr/bin/env bash
# eudaimonia bootstrap: move a tuned Chimera system between machines.
#
#   ./bootstrap.sh export [--force]   capture this machine into the repo
#   ./bootstrap.sh apply  [options]   install the repo onto a new machine
#   ./bootstrap.sh doctor             compare the live system with the repo
#   ./bootstrap.sh boot   [--write]   render/apply the ZFSBootMenu cmdline
#   ./bootstrap.sh kernel [--set-default] [--force]
#
# The script is deliberately split into two layers:
#   * stow (dotfiles submodule) owns file *content*
#   * system/ owns file-less *state*: packages, services, users, ZFS, boot
#
# Run `./bootstrap.sh help` for all options.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SYSTEM="$ROOT/system"
DOTFILES_DIR="$ROOT/dotfiles"
DOTFILES_TREE="$DOTFILES_DIR/chimera"
MANIFEST="$SYSTEM/manifest.conf"

# ---------------------------------------------------------------------------
# output helpers
# ---------------------------------------------------------------------------

if [ -t 1 ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_RED=$'\033[0;31m'; C_GREEN=$'\033[0;32m'
    C_YELLOW=$'\033[0;33m'; C_CYAN=$'\033[0;36m'
else
    C_RESET=''; C_BOLD=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''
fi

log()  { printf '%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%serror%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
section() { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }

DRY_RUN=0
ASSUME_YES=0
FORCE=0
FORCE_KERNEL=0

run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '  [dry-run]'; printf ' %q' "$@"; printf '\n'
    else
        "$@"
    fi
}

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    [ -t 0 ] || return 1
    printf '%s [y/N] ' "$*"
    read -r answer
    case "$answer" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "run as root (doas $0 $*)"
}

# ---------------------------------------------------------------------------
# manifest and hardware detection
# ---------------------------------------------------------------------------

load_manifest() {
    [ -f "$MANIFEST" ] || die "missing $MANIFEST (run ./bootstrap.sh export first)"
    # shellcheck disable=SC1090
    . "$MANIFEST"

    : "${TARGET_USER:=akai}"
    : "${TARGET_UID:=1000}"
    : "${TARGET_HOME:=/home/$TARGET_USER}"
    : "${TARGET_SHELL:=/usr/bin/fish}"
    : "${TARGET_HOSTNAME:=eudaimonia}"
    : "${TARGET_GROUPS:=wheel audio input kvm render video uinput _gamemode}"
    : "${TIMEZONE:=UTC}"
    : "${HARDWARE_MODEL:=}"
    : "${HARDWARE_VERSION:=}"
    : "${ZFS_POOL:=rpool}"
    : "${ZFS_DATASET:=rpool/ROOT/chimera}"
    : "${BOOT_DATASET:=$ZFS_DATASET}"
    : "${ENABLE_MITIGATIONS_OFF:=1}"
    : "${ISOLATED_CPUS:=}"
    : "${HOUSEKEEPING_CPUS:=}"
    : "${KERNEL_REPO:=git@github.com:akai-hana/akai-linux-kernel.git}"
    : "${KERNEL_DIR:=$TARGET_HOME/git/akai-linux-kernel}"
    : "${KERNEL_VERSION:=7.2.15}"
    : "${KERNEL_EXPECTED_LOCALVERSION:=}"

    export TARGET_USER TARGET_UID TARGET_HOME TARGET_SHELL TARGET_HOSTNAME
    export TARGET_GROUPS TIMEZONE HARDWARE_MODEL HARDWARE_VERSION
    export ZFS_POOL ZFS_DATASET BOOT_DATASET ENABLE_MITIGATIONS_OFF
    export ISOLATED_CPUS HOUSEKEEPING_CPUS KERNEL_REPO KERNEL_DIR
    export KERNEL_VERSION KERNEL_EXPECTED_LOCALVERSION
}

detect_hardware() {
    HW_MODEL=$(dmidecode -s system-product-name 2>/dev/null || true)
    HW_VERSION=$(dmidecode -s system-version 2>/dev/null || true)
    CPU_VENDOR=$(awk -F: '/^vendor_id/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo)
    NPROC=$(nproc)
    HAS_ZFS=0
    if have zfs && zfs list -H -o name "$ZFS_DATASET" >/dev/null 2>&1; then
        HAS_ZFS=1
    fi
    HAS_NVME=0
    ls /sys/block/nvme* >/dev/null 2>&1 && HAS_NVME=1
    HAS_AMD_GPU=0
    if have lspci && lspci 2>/dev/null | grep -qiE 'VGA|3D|Display' && \
       lspci 2>/dev/null | grep -qi 'Advanced Micro Devices'; then
        HAS_AMD_GPU=1
    fi
    HW_MATCH=0
    if [ -n "$HARDWARE_MODEL" ] && [ "$HW_MODEL" = "$HARDWARE_MODEL" ]; then
        HW_MATCH=1
    fi

    # Default CPU isolation: keep the last half of the logical CPUs for games.
    if [ -z "$ISOLATED_CPUS" ]; then
        if [ "$NPROC" -ge 8 ]; then
            ISOLATED_CPUS="$((NPROC / 2))-$((NPROC - 1))"
        else
            ISOLATED_CPUS=""
        fi
    fi
    if [ -z "$HOUSEKEEPING_CPUS" ]; then
        if [ -n "$ISOLATED_CPUS" ]; then
            HOUSEKEEPING_CPUS="0-$(( ${ISOLATED_CPUS%%-*} - 1 ))"
        else
            HOUSEKEEPING_CPUS="0-$((NPROC - 1))"
        fi
    fi
}

# ---------------------------------------------------------------------------
# the files that stow should own but currently does not
# ---------------------------------------------------------------------------

export_files() {
    cat <<EOF
/etc/rc.local
/etc/security/limits.conf
/etc/security/limits.d/10-gamemode.conf
/etc/security/limits.d/99-nofile.conf
/etc/modules-load.d/legion-laptop.conf
/etc/modules-load.d/ntsync.conf
/etc/udev/rules.d/60-fan-control.rules
/etc/udev/rules.d/70-wacom-browser.rules
/etc/udev/rules.d/99-hidraw-permissions.rules
/etc/udev/rules.d/99-uinput.rules
/etc/initramfs-tools/initramfs.conf
/etc/initramfs-tools/modules
/etc/initramfs-tools/conf.d/zfs
/etc/legion_linux/performance-ac.yaml
/etc/legion_linux/settings.yaml
/etc/legion_linux/fan-curve.conf
/etc/monthly-maintenance.conf
/etc/UPower/UPower.conf
/etc/resolvconf.conf
/etc/dinit.d/zfs-snapshotd
/etc/dinit.d/bluetoothd
/etc/dinit.d/boot-tuning
/etc/dinit.d/boot-tuning-late
/etc/dinit.d/legion-fan-curve
/etc/dinit.d/nix-daemon
/etc/profile.d/java-jre.sh
/etc/profile.d/nix.sh
/usr/local/bin/monthly-maintenance
/usr/local/bin/powerprofilesctl
/usr/local/bin/pci-latency
/usr/local/libexec/boot-tuning
/usr/local/libexec/power-tuning
/usr/local/libexec/legion-fan-curve
/usr/local/libexec/monthly-maintenance
/usr/local/libexec/monthly-maintenance-dialog
/usr/lib/udev/rules.d/99-cachyos-settings.conf
$TARGET_HOME/.config/dinit.d/monthly-maintenance
$TARGET_HOME/.config/dinit.d/monthly-maintenance-ui
$TARGET_HOME/.config/dinit.d/boot.d/monthly-maintenance
$TARGET_HOME/.config/dinit.d/boot.d/podman
$TARGET_HOME/.config/dinit.d/boot.d/gamemoded
EOF
}

repo_path_for() {
    local live=$1
    case "$live" in
        "$TARGET_HOME"/*) printf '%s/%s\n' "$DOTFILES_TREE" "${live#"$TARGET_HOME"/}" ;;
        /etc/*|/usr/*|/dev/*) printf '%s%s\n' "$DOTFILES_TREE" "$live" ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# export
# ---------------------------------------------------------------------------

write_manifest() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '  [dry-run] would write %s\n' "$MANIFEST"
        return
    fi
    mkdir -p "$SYSTEM"
    local tz groups
    tz=$(readlink -f /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##' || true)
    [ -n "$tz" ] || tz=UTC
    groups=$(id -nG "$TARGET_USER" 2>/dev/null | tr ' ' '\n' | grep -vx "$TARGET_USER" | paste -sd' ' - || true)
    [ -n "$groups" ] || groups="wheel audio input kvm render video uinput _gamemode"

    cat >"$MANIFEST" <<EOF
# eudaimonia system manifest.
# Machine-specific values live here; everything else is in system/.
# Re-run \`./bootstrap.sh export --force\` to refresh detected values.

TARGET_USER="$TARGET_USER"
TARGET_UID="$TARGET_UID"
TARGET_HOME="$TARGET_HOME"
TARGET_SHELL="$TARGET_SHELL"
TARGET_HOSTNAME="$TARGET_HOSTNAME"
TARGET_GROUPS="$groups"
TIMEZONE="$tz"

# DMI identity. The full kernel/fan/thermal profile is only applied when this
# matches; otherwise the portable subset is installed.
HARDWARE_MODEL="$HW_MODEL"
HARDWARE_VERSION="$HW_VERSION"

ZFS_POOL="$ZFS_POOL"
ZFS_DATASET="$ZFS_DATASET"
BOOT_DATASET="$BOOT_DATASET"

# Security trade-off: keep the source machine's mitigations=off only if you
# accept it on the target too.
ENABLE_MITIGATIONS_OFF="$ENABLE_MITIGATIONS_OFF"

# Empty = derive from nproc at apply time (last half of the logical CPUs).
ISOLATED_CPUS="$ISOLATED_CPUS"
HOUSEKEEPING_CPUS="$HOUSEKEEPING_CPUS"

KERNEL_REPO="$KERNEL_REPO"
KERNEL_DIR="$KERNEL_DIR"
KERNEL_VERSION="$KERNEL_VERSION"
KERNEL_EXPECTED_LOCALVERSION="$KERNEL_EXPECTED_LOCALVERSION"
EOF
    ok "wrote $MANIFEST"
}

cmd_export() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) FORCE=1 ;;
            --dry-run) DRY_RUN=1 ;;
            *) die "export: unknown option $1" ;;
        esac
        shift
    done
    require_root
    if [ -f "$MANIFEST" ]; then
        load_manifest
    else
        # first export: derive the basics without a manifest
        TARGET_USER=${SUDO_USER:-${USER:-akai}}
        [ "$TARGET_USER" = root ] && TARGET_USER=akai
        TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
        TARGET_UID=$(id -u "$TARGET_USER")
        TARGET_SHELL=$(getent passwd "$TARGET_USER" | cut -d: -f7)
        TARGET_HOSTNAME=$(cat /etc/hostname 2>/dev/null || hostname)
        HARDWARE_MODEL=$(dmidecode -s system-product-name 2>/dev/null || true)
        HARDWARE_VERSION=$(dmidecode -s system-version 2>/dev/null || true)
        ZFS_POOL=rpool
        ZFS_DATASET=$(findmnt -n -o SOURCE / 2>/dev/null | sed 's/^zfs://' || true)
        case "$ZFS_DATASET" in
            */*) : ;;
            *) ZFS_DATASET=$(zfs list -H -o name,mountpoint 2>/dev/null | awk '$2=="/" && $1 ~ /\// {print $1; exit}') ;;
        esac
        [ -n "$ZFS_DATASET" ] || ZFS_DATASET=rpool/ROOT/chimera
        ZFS_POOL=${ZFS_DATASET%%/*}
        BOOT_DATASET=$ZFS_DATASET
        KERNEL_REPO=git@github.com:akai-hana/akai-linux-kernel.git
        KERNEL_DIR=$TARGET_HOME/git/akai-linux-kernel
        KERNEL_VERSION=$(uname -r | cut -d- -f1)
        KERNEL_EXPECTED_LOCALVERSION="-$(uname -r | cut -d- -f2-)"
        ENABLE_MITIGATIONS_OFF=1
        ISOLATED_CPUS=
        HOUSEKEEPING_CPUS=
    fi

    # export always records the *current* machine, not the manifest's idea of it
    : "${TARGET_GROUPS:=wheel audio input kvm render video uinput _gamemode}"
    : "${TIMEZONE:=UTC}"
    HARDWARE_MODEL=$(dmidecode -s system-product-name 2>/dev/null || true)
    HARDWARE_VERSION=$(dmidecode -s system-version 2>/dev/null || true)
    ZFS_DATASET=$(findmnt -n -o SOURCE / 2>/dev/null | sed 's/^zfs://' || true)
    case "$ZFS_DATASET" in
        */*) : ;;
        *) ZFS_DATASET=$(zfs list -H -o name,mountpoint 2>/dev/null | awk '$2=="/" && $1 ~ /\// {print $1; exit}') ;;
    esac
    [ -n "$ZFS_DATASET" ] || ZFS_DATASET=rpool/ROOT/chimera
    ZFS_POOL=${ZFS_DATASET%%/*}
    BOOT_DATASET=$ZFS_DATASET
    KERNEL_VERSION=$(uname -r | cut -d- -f1)
    KERNEL_EXPECTED_LOCALVERSION="-$(uname -r | cut -d- -f2-)"
    ISOLATED_CPUS=$(sed -n 's/.*nohz_full=\([^ ]*\).*/\1/p' /proc/cmdline | head -n1)
    HOUSEKEEPING_CPUS=$(sed -n 's/.*irqaffinity=\([^ ]*\).*/\1/p' /proc/cmdline | head -n1)
    if grep -qw 'mitigations=off' /proc/cmdline; then
        ENABLE_MITIGATIONS_OFF=1
    else
        ENABLE_MITIGATIONS_OFF=0
    fi
    detect_hardware
    write_manifest

    section "export: file content into the stow tree"
    local copied=0 skipped=0 missing=0
    while IFS= read -r live; do
        [ -n "$live" ] || continue
        local repo
        repo=$(repo_path_for "$live") || continue
        if [ ! -e "$live" ] && [ ! -L "$live" ]; then
            warn "missing on this machine: $live"
            missing=$((missing + 1))
            continue
        fi
        if [ -e "$repo" ] && [ "$FORCE" -ne 1 ]; then
            skipped=$((skipped + 1))
            continue
        fi
        run mkdir -p "$(dirname "$repo")"
        # -a preserves symlinks and modes; then keep repo ownership with the user.
        run cp -a "$live" "$repo"
        if [ "$DRY_RUN" -eq 0 ]; then
            chown -h "$TARGET_USER:$TARGET_USER" "$repo" 2>/dev/null || true
        fi
        copied=$((copied + 1))
    done < <(export_files)
    ok "copied $copied, kept $skipped, missing $missing"

    section "export: package set"
    run mkdir -p "$SYSTEM/packages/keys"
    run cp -a /etc/apk/world "$SYSTEM/packages/world"
    run cp -a /etc/apk/repositories "$SYSTEM/packages/repositories"
    if [ -d /etc/apk/keys ]; then
        run cp -a /etc/apk/keys/. "$SYSTEM/packages/keys/"
    fi
    ok "wrote package world and repositories"

    section "export: dinit services"
    run mkdir -p "$SYSTEM/services"
    local svc_tmp
    svc_tmp=$(mktemp)
    for link in /etc/dinit.d/boot.d/*; do
        [ -e "$link" ] || [ -L "$link" ] || continue
        local name target when
        name=$(basename "$link")
        target=$(readlink "$link" 2>/dev/null || true)
        [ -n "$target" ] || continue
        case "$name" in
            legion-fan-curve) when=legion ;;
            zfs-snapshotd) when=zfs ;;
            nix-daemon) when=nix ;;
            *) when=always ;;
        esac
        printf '%s|%s|%s\n' "$name" "$target" "$when" >>"$svc_tmp"
    done
    run cp "$svc_tmp" "$SYSTEM/services/boot.d"
    rm -f "$svc_tmp"
    ok "wrote $SYSTEM/services/boot.d"

    section "export: ZFS state"
    run mkdir -p "$SYSTEM/state"
    if [ "$HAS_ZFS" = 1 ] || zfs list -H -o name "$ZFS_DATASET" >/dev/null 2>&1; then
        local ds_tmp pool_tmp value
        ds_tmp=$(mktemp); pool_tmp=$(mktemp)
        for key in mountpoint canmount compression atime xattr acltype aclmode aclinherit \
                   recordsize logbias primarycache secondarycache snapdir relatime \
                   dnodesize special_small_blocks copies; do
            value=$(zfs get -H -o value "$key" "$ZFS_DATASET" 2>/dev/null || true)
            [ -n "$value" ] && printf '%s=%s\n' "$key" "$value" >>"$ds_tmp"
        done
        for key in autotrim failmode autoexpand; do
            value=$(zpool get -H -o value "$key" "$ZFS_POOL" 2>/dev/null || true)
            [ -n "$value" ] && printf '%s=%s\n' "$key" "$value" >>"$pool_tmp"
        done
        run cp "$ds_tmp" "$SYSTEM/state/zfs-dataset-props"
        run cp "$pool_tmp" "$SYSTEM/state/zfs-pool-props"
        rm -f "$ds_tmp" "$pool_tmp"
        ok "wrote ZFS dataset and pool properties"
    else
        warn "no ZFS dataset $ZFS_DATASET; skipped ZFS state"
    fi

    section "export: boot command line"
    # Keep the raw command line, but never carry the source machine's ZFS host
    # ID: render_cmdline would strip it anyway, and it is not portable.
    local cmdline
    cmdline=$(tr ' ' '\n' </proc/cmdline | grep -v '^spl\.spl_hostid=' | paste -sd' ' -)
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '  [dry-run] would write %s\n' "$SYSTEM/state/boot-cmdline"
    else
        printf '%s\n' "$cmdline" >"$SYSTEM/state/boot-cmdline"
    fi
    ok "wrote $SYSTEM/state/boot-cmdline"

    section "export: rootless container IDs"
    local uid_tmp gid_tmp
    uid_tmp=$(mktemp); gid_tmp=$(mktemp)
    {
        grep -E "^$TARGET_USER:" /etc/subuid 2>/dev/null || printf '%s:100000:65536\n' "$TARGET_USER"
    } >"$uid_tmp"
    {
        grep -E "^$TARGET_USER:" /etc/subgid 2>/dev/null || printf '%s:100000:65536\n' "$TARGET_USER"
    } >"$gid_tmp"
    run cp "$uid_tmp" "$SYSTEM/state/subuid"
    run cp "$gid_tmp" "$SYSTEM/state/subgid"
    rm -f "$uid_tmp" "$gid_tmp"
    ok "wrote subuid/subgid"

    section "done"
    printf 'Review and commit both repositories:\n'
    printf '  git -C %s status\n' "$DOTFILES_DIR"
    printf '  git -C %s status\n' "$ROOT"
}

# ---------------------------------------------------------------------------
# apply
# ---------------------------------------------------------------------------

apply_packages() {
    section "packages"
    [ -f "$SYSTEM/packages/repositories" ] || { warn "no repositories file; skipping"; return; }
    run install -D -m644 "$SYSTEM/packages/repositories" /etc/apk/repositories
    if [ -d "$SYSTEM/packages/keys" ]; then
        run mkdir -p /etc/apk/keys
        local key
        for key in "$SYSTEM/packages/keys"/*; do
            [ -e "$key" ] || continue
            run install -D -m644 "$key" "/etc/apk/keys/$(basename "$key")"
        done
    fi
    run apk update
    if [ ! -f "$SYSTEM/packages/world" ]; then
        warn "no world file; skipping package install"
        return
    fi
    local pkgs=()
    while IFS= read -r pkg; do
        case "$pkg" in ''|'#'*) continue;; esac
        pkgs+=("$pkg")
    done <"$SYSTEM/packages/world"
    if [ "${#pkgs[@]}" -eq 0 ]; then
        warn "empty package list"
        return
    fi
    log "installing ${#pkgs[@]} packages"
    run apk add --no-progress "${pkgs[@]}"
}

apply_users() {
    section "users and groups"
    local g
    for g in $TARGET_GROUPS; do
        if ! getent group "$g" >/dev/null 2>&1; then
            run groupadd -r "$g" || warn "could not create group $g"
        fi
    done
    if ! getent group "$TARGET_USER" >/dev/null 2>&1; then
        run groupadd "$TARGET_USER"
    fi
    if ! getent passwd "$TARGET_USER" >/dev/null 2>&1; then
        run useradd -m -u "$TARGET_UID" -g "$TARGET_USER" -s "$TARGET_SHELL" \
            -G "$(echo "$TARGET_GROUPS" | tr ' ' ',')" "$TARGET_USER"
    else
        local g
        for g in $TARGET_GROUPS; do
            getent group "$g" >/dev/null 2>&1 || continue
            run usermod -aG "$g" "$TARGET_USER"
        done
    fi
    # rootless podman/distrobox
    local idline="$TARGET_USER:100000:65536"
    for f in /etc/subuid /etc/subgid; do
        run touch "$f"
        if ! grep -qE "^$TARGET_USER:" "$f" 2>/dev/null; then
            run sh -c "printf '%s\n' '$idline' >> '$f'"
        fi
    done
    ok "user $TARGET_USER and groups ready"
}

backup_file() {
    local f=$1
    local dest="$BACKUP_DIR$f"
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        warn "backup target disappeared: $f"
        return 1
    fi
    log "backing up $f -> $dest"
    mkdir -p "$(dirname "$dest")"
    mv "$f" "$dest"
}

# xstow reports conflicts using the *source* path, e.g.
#   xstow: file /repo/chimera/etc/foo already exist
# when the real obstacle is /etc/foo. Translate it back to the target path
# before touching anything, otherwise the backup would move repo files away.
stow_conflict_target() {
    local target=$1 pkg=$2 src=$3
    local pkg_root="$DOTFILES_DIR/$pkg"
    case "$src" in
        "$pkg_root"/*) printf '%s/%s\n' "$target" "${src#"$pkg_root"/}" ;;
        *) return 1 ;;
    esac
}

stow_target() {
    local target=$1 pkg=$2 out src dest
    if [ "$DRY_RUN" -eq 1 ]; then
        out=$(cd "$DOTFILES_DIR" && LC_ALL=C xstow -C -n -v 3 -t "$target" "$pkg" 2>&1 || true)
        while IFS= read -r src; do
            [ -n "$src" ] || continue
            if dest=$(stow_conflict_target "$target" "$pkg" "$src"); then
                printf '  conflict: %s\n' "$dest"
            else
                printf '  conflict (unmapped): %s\n' "$src"
            fi
        done < <(printf '%s\n' "$out" | sed -n 's/^xstow: file \(.*\) already exist$/\1/p')
        return 0
    fi
    while :; do
        out=$(cd "$DOTFILES_DIR" && LC_ALL=C xstow -C -n -v 3 -t "$target" "$pkg" 2>&1 || true)
        src=$(printf '%s\n' "$out" | sed -n 's/^xstow: file \(.*\) already exist$/\1/p' | head -n1)
        [ -n "$src" ] || break
        if ! dest=$(stow_conflict_target "$target" "$pkg" "$src"); then
            warn "cannot map stow conflict to a target path: $src"
            return 1
        fi
        backup_file "$dest"
    done
    ( cd "$DOTFILES_DIR" && LC_ALL=C xstow -C -t "$target" "$pkg" --verbose=3 )
}

apply_stow() {
    section "stow"
    [ -d "$DOTFILES_DIR" ] || die "missing $DOTFILES_DIR"
    have xstow || die "xstow is not installed"
    # fstab is machine-specific: keep the target's own file.
    local fstab_backup=""
    if [ -e /etc/fstab ] && [ ! -L /etc/fstab ]; then
        fstab_backup=$(mktemp)
        cp -a /etc/fstab "$fstab_backup"
    fi
    BACKUP_DIR="/var/backups/eudaimonia/$(date +%Y%m%d-%H%M%S)"
    export BACKUP_DIR
    log "backup directory: $BACKUP_DIR"
    log "stowing home"
    stow_target "$TARGET_HOME" chimera
    log "stowing /etc"
    stow_target /etc chimera/etc
    log "stowing /usr"
    stow_target /usr chimera/usr
    log "stowing /dev"
    stow_target /dev chimera/dev
    if [ -n "$fstab_backup" ]; then
        run rm -f /etc/fstab
        run cp -a "$fstab_backup" /etc/fstab
        run rm -f "$fstab_backup"
        ok "kept the target's /etc/fstab"
    fi
}

service_enabled() {
    local when=$1
    case "$when" in
        always) return 0 ;;
        legion) [ "$HW_MATCH" -eq 1 ] ;;
        zfs)    [ "$HAS_ZFS" -eq 1 ] ;;
        nix)    [ -d /nix ] ;;
        amd)    [ "$CPU_VENDOR" = AuthenticAMD ] ;;
        *)      return 0 ;;
    esac
}

apply_services() {
    section "dinit services"
    [ -f "$SYSTEM/services/boot.d" ] || { warn "no service list; skipping"; return; }
    local name target when
    while IFS='|' read -r name target when; do
        [ -n "$name" ] || continue
        case "$name" in '#'*) continue;; esac
        if ! service_enabled "${when:-always}"; then
            warn "skipping $name (condition: $when)"
            continue
        fi
        if [ ! -e "$target" ]; then
            warn "skipping $name (missing $target)"
            continue
        fi
        run ln -sfn "$target" "/etc/dinit.d/boot.d/$name"
        run dinitctl start "$name" >/dev/null 2>&1 || true
    done <"$SYSTEM/services/boot.d"
    ok "services enabled"
}

apply_zfs() {
    section "ZFS tuning"
    if [ "$HAS_ZFS" -ne 1 ]; then
        warn "dataset $ZFS_DATASET not found; skipping"
        return
    fi
    local line
    if [ -f "$SYSTEM/state/zfs-dataset-props" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            case "$line" in '#'*) continue;; esac
            run zfs set "$line" "$ZFS_DATASET" || warn "zfs set $line failed"
        done <"$SYSTEM/state/zfs-dataset-props"
    fi
    if [ -f "$SYSTEM/state/zfs-pool-props" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            case "$line" in '#'*) continue;; esac
            run zpool set "$line" "$ZFS_POOL" || warn "zpool set $line failed"
        done <"$SYSTEM/state/zfs-pool-props"
    fi
    ok "ZFS properties applied"
}

render_cmdline() {
    [ -f "$SYSTEM/state/boot-cmdline" ] || return 1
    local raw arg out=()
    raw=$(cat "$SYSTEM/state/boot-cmdline")
    for arg in $raw; do
        case "$arg" in
            root=zfs:*)      out+=("root=zfs:$ZFS_DATASET") ;;
            nohz_full=*)     [ -n "$ISOLATED_CPUS" ] && out+=("nohz_full=$ISOLATED_CPUS") ;;
            rcu_nocbs=*)     [ -n "$ISOLATED_CPUS" ] && out+=("rcu_nocbs=$ISOLATED_CPUS") ;;
            isolcpus=*)      [ -n "$ISOLATED_CPUS" ] && out+=("isolcpus=managed_irq,$ISOLATED_CPUS") ;;
            irqaffinity=*)   out+=("irqaffinity=$HOUSEKEEPING_CPUS") ;;
            spl.spl_hostid=*) : ;; # never copy a host ID
            mitigations=*)   [ "$ENABLE_MITIGATIONS_OFF" -eq 1 ] && out+=("$arg") ;;
            amd_pstate*|amd_iommu=*|iommu=pt|amdgpu.*|processor.ignore_ppc=*)
                [ "$CPU_VENDOR" = AuthenticAMD ] && out+=("$arg") ;;
            nvme_core.*)     [ "$HAS_NVME" -eq 1 ] && out+=("$arg") ;;
            *)               out+=("$arg") ;;
        esac
    done
    printf '%s\n' "${out[*]}"
}

cmd_boot() {
    local write=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --write) write=1 ;;
            --dry-run) DRY_RUN=1 ;;
            *) die "boot: unknown option $1" ;;
        esac
        shift
    done
    require_root
    load_manifest
    detect_hardware
    local cmdline
    cmdline=$(render_cmdline) || die "no $SYSTEM/state/boot-cmdline (run export)"
    section "rendered ZFSBootMenu command line"
    printf '%s\n\n' "$cmdline"
    if [ "$write" -eq 1 ]; then
        confirm "write this to $BOOT_DATASET?" || die "not written"
        run zfs set "org.zfsbootmenu:commandline=$cmdline" "$BOOT_DATASET"
        ok "wrote org.zfsbootmenu:commandline"
    else
        warn "not written (pass --write)"
    fi
}

cmd_kernel() {
    local set_default=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --set-default) set_default=1 ;;
            --force) FORCE_KERNEL=1 ;;
            --dry-run) DRY_RUN=1 ;;
            *) die "kernel: unknown option $1" ;;
        esac
        shift
    done
    require_root
    load_manifest
    detect_hardware
    if [ "$HW_MATCH" -ne 1 ] && [ "$FORCE_KERNEL" -ne 1 ]; then
        warn "this kernel profile is tuned for $HARDWARE_MODEL ($HARDWARE_VERSION)"
        warn "target is $HW_MODEL ($HW_VERSION); refusing to build. Use --force."
        return 1
    fi
    if [ "$CPU_VENDOR" != AuthenticAMD ] && [ "$FORCE_KERNEL" -ne 1 ]; then
        warn "kernel profile disables Intel CPU support; refusing. Use --force."
        return 1
    fi
    if [ ! -d "$KERNEL_DIR/.git" ]; then
        log "cloning $KERNEL_REPO"
        run mkdir -p "$(dirname "$KERNEL_DIR")"
        run git clone "$KERNEL_REPO" "$KERNEL_DIR"
        if [ "$DRY_RUN" -eq 0 ]; then
            chown -R "$TARGET_USER:$TARGET_USER" "$KERNEL_DIR" 2>/dev/null || true
        fi
    fi
    local args=()
    [ "$set_default" -eq 1 ] && args+=(--set-default)
    log "building kernel in $KERNEL_DIR"
    run "$KERNEL_DIR/build.sh" "${args[@]}"
}

apply_identity() {
    section "identity"
    if [ -n "$TARGET_HOSTNAME" ]; then
        run sh -c 'printf "%s\n" "$1" > /etc/hostname' sh "$TARGET_HOSTNAME"
        run hostname "$TARGET_HOSTNAME" || true
        ok "hostname set to $TARGET_HOSTNAME"
    fi
    if [ -n "$TIMEZONE" ] && [ -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
        run ln -sfn "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
        ok "timezone set to $TIMEZONE"
    fi
}

apply_runtime() {
    section "runtime reload"
    if [ -f /etc/gamemode.ini ] && [ -n "$ISOLATED_CPUS" ] && [ ! -L /etc/gamemode.ini ]; then
        run sed -i "s/^pin_cores=.*/pin_cores=$ISOLATED_CPUS/" /etc/gamemode.ini || true
    fi
    run sysctl --system >/dev/null || true
    if have udevadm; then
        run udevadm control --reload || true
        run udevadm trigger || true
    fi
    ok "sysctl and udev reloaded"
}

cmd_apply() {
    local do_packages=1 do_users=1 do_stow=1 do_services=1 do_zfs=1
    local do_initramfs=1 do_boot=0 do_kernel=0 do_identity=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) DRY_RUN=1 ;;
            --yes|-y) ASSUME_YES=1 ;;
            --full) do_boot=1; do_kernel=1; do_identity=1 ;;
            --no-packages) do_packages=0 ;;
            --no-users) do_users=0 ;;
            --no-stow) do_stow=0 ;;
            --no-services) do_services=0 ;;
            --no-zfs) do_zfs=0 ;;
            --no-initramfs) do_initramfs=0 ;;
            --boot) do_boot=1 ;;
            --kernel) do_kernel=1 ;;
            --identity) do_identity=1 ;;
            --force) FORCE=1 ;;
            --force-kernel) FORCE_KERNEL=1 ;;
            *) die "apply: unknown option $1" ;;
        esac
        shift
    done
    require_root
    load_manifest
    detect_hardware

    if ! have apk; then
        warn "apk not found; skipping the package step"
        do_packages=0
    fi
    if ! have dinitctl || [ ! -d /etc/dinit.d ]; then
        warn "dinit not found; skipping the service step"
        do_services=0
    fi
    if ! have zfs; then
        do_zfs=0
        do_boot=0
    fi
    if ! have update-initramfs; then
        do_initramfs=0
    fi

    section "target"
    printf '  user:       %s (%s)\n' "$TARGET_USER" "$TARGET_HOME"
    printf '  host:       %s\n' "$TARGET_HOSTNAME"
    printf '  hardware:   %s / %s\n' "$HW_MODEL" "$HW_VERSION"
    printf '  cpu:        %s, %s logical CPUs\n' "$CPU_VENDOR" "$NPROC"
    printf '  isolated:   %s (housekeeping %s)\n' "${ISOLATED_CPUS:-none}" "$HOUSEKEEPING_CPUS"
    printf '  zfs:        %s (%s)\n' "$ZFS_DATASET" "$([ "$HAS_ZFS" -eq 1 ] && echo found || echo absent)"
    if [ "$HW_MATCH" -ne 1 ]; then
        warn "hardware does not match $HARDWARE_MODEL; Legion/kernel steps will be skipped"
        warn "review /etc/X11/xorg.conf.d/10-monitor.conf and /etc/gamemode.ini (pin_cores) after apply"
    fi
    if [ "$DRY_RUN" -ne 1 ]; then
        confirm "apply this configuration?" || die "aborted"
    fi

    [ "$do_packages" -eq 1 ] && apply_packages
    [ "$do_users" -eq 1 ] && apply_users
    [ "$do_identity" -eq 1 ] && apply_identity
    [ "$do_stow" -eq 1 ] && apply_stow
    [ "$do_services" -eq 1 ] && apply_services
    [ "$do_zfs" -eq 1 ] && apply_zfs
    if [ "$do_kernel" -eq 1 ]; then
        local args=()
        [ "$HW_MATCH" -eq 1 ] && args+=(--set-default)
        cmd_kernel "${args[@]}" || warn "kernel step skipped (see above)"
    fi
    if [ "$do_boot" -eq 1 ]; then
        local cmdline
        cmdline=$(render_cmdline) || warn "no boot command line"
        if [ -n "${cmdline:-}" ]; then
            log "writing ZFSBootMenu command line"
            run zfs set "org.zfsbootmenu:commandline=$cmdline" "$BOOT_DATASET" \
                || warn "could not write the ZFSBootMenu command line"
        fi
    fi
    [ "$do_initramfs" -eq 1 ] && run update-initramfs -u -k all
    apply_runtime
    section "done"
    printf 'Next: run ./bootstrap.sh doctor, then reboot.\n'
}

# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------

cmd_doctor() {
    load_manifest
    detect_hardware
    local issues=0

    section "system"
    printf '  distro:     %s\n' "$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"
    printf '  kernel:     %s\n' "$(uname -r)"
    printf '  hardware:   %s / %s\n' "$HW_MODEL" "$HW_VERSION"
    printf '  cpu:        %s, %s logical CPUs\n' "$CPU_VENDOR" "$NPROC"
    printf '  zfs:        %s\n' "$([ "$HAS_ZFS" -eq 1 ] && echo found || echo absent)"
    [ "$HW_MATCH" -eq 1 ] || { warn "hardware differs from manifest ($HARDWARE_MODEL)"; issues=$((issues + 1)); }

    section "file content vs live system"
    local checked=0 drift=0 missing=0 live repo
    while IFS= read -r live; do
        [ -n "$live" ] || continue
        repo=$(repo_path_for "$live") || continue
        checked=$((checked + 1))
        if [ ! -e "$live" ] && [ ! -L "$live" ]; then
            warn "live missing: $live"; missing=$((missing + 1)); issues=$((issues + 1)); continue
        fi
        if [ ! -e "$repo" ] && [ ! -L "$repo" ]; then
            warn "repo missing: $repo"; missing=$((missing + 1)); issues=$((issues + 1)); continue
        fi
        if ! diff -q "$live" "$repo" >/dev/null 2>&1; then
            warn "drift: $live"; drift=$((drift + 1)); issues=$((issues + 1))
        fi
    done < <(export_files)
    ok "checked $checked files; $drift drift, $missing missing"

    section "stow links"
    local t links=0 broken=0
    # Check representative files, not directories: on a machine where the
    # target directory already existed, xstow links the files inside it
    # instead of replacing the directory with a symlink.
    for t in "$TARGET_HOME/.bashrc" "$TARGET_HOME/.config/fish/config.fish" "$TARGET_HOME/.vimrc" \
             /etc/doas.conf /etc/sysctl.d/99-scheduler.conf /etc/modprobe.d/zfs.conf \
             /etc/gamemode.ini /etc/security/limits.d/99-nofile.conf \
             /etc/udev/rules.d/99-uinput.rules /etc/dinit.d/zfs-snapshotd \
             /usr/lib/udev/rules.d/60-ioschedulers.rules /usr/local/libexec/boot-tuning; do
        links=$((links + 1))
        # A file inside a stowed directory is not itself a symlink; follow the
        # path and require it to resolve into the repo tree.
        if [[ "$(readlink -f "$t")" == "$DOTFILES_TREE"* ]]; then
            :
        else
            warn "not stowed from the repo: $t"; broken=$((broken + 1)); issues=$((issues + 1))
        fi
    done
    ok "checked $links links; $broken not stowed"

    section "packages"
    if [ -f "$SYSTEM/packages/world" ]; then
        local pkg missing_pkgs=()
        while IFS= read -r pkg; do
            case "$pkg" in ''|'#'*) continue;; esac
            apk info -e "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
        done <"$SYSTEM/packages/world"
        if [ "${#missing_pkgs[@]}" -gt 0 ]; then
            warn "${#missing_pkgs[@]} packages missing"
            printf '  %s\n' "${missing_pkgs[@]:0:20}"
            issues=$((issues + 1))
        else
            ok "all packages installed"
        fi
    fi

    section "dinit services"
    if [ -f "$SYSTEM/services/boot.d" ]; then
        local name target when svc_bad=0
        while IFS='|' read -r name target when; do
            [ -n "$name" ] || continue
            service_enabled "${when:-always}" || continue
            if [ ! -L "/etc/dinit.d/boot.d/$name" ]; then
                warn "service not enabled: $name"; svc_bad=$((svc_bad + 1)); issues=$((issues + 1))
            fi
        done <"$SYSTEM/services/boot.d"
        [ "$svc_bad" -eq 0 ] && ok "all applicable services enabled"
    fi

    section "ZFS"
    if [ "$HAS_ZFS" -eq 1 ] && [ -f "$SYSTEM/state/zfs-dataset-props" ]; then
        local line key want got zfs_bad=0
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            key=${line%%=*}; want=${line#*=}
            got=$(zfs get -H -o value "$key" "$ZFS_DATASET" 2>/dev/null || true)
            if [ "$got" != "$want" ]; then
                warn "zfs $key: live=$got repo=$want"; zfs_bad=$((zfs_bad + 1)); issues=$((issues + 1))
            fi
        done <"$SYSTEM/state/zfs-dataset-props"
        [ "$zfs_bad" -eq 0 ] && ok "dataset properties match"
    fi

    section "boot command line"
    if [ -f "$SYSTEM/state/boot-cmdline" ]; then
        local want got
        want=$(render_cmdline)
        got=$(zfs get -H -o value org.zfsbootmenu:commandline "$BOOT_DATASET" 2>/dev/null || true)
        if [ "$want" = "$got" ]; then
            ok "ZFSBootMenu command line matches"
        else
            warn "ZFSBootMenu command line differs"
            printf '  live: %s\n  repo: %s\n' "$got" "$want"
            issues=$((issues + 1))
        fi
    fi

    section "secrets"
    local hits
    hits=$(grep -rIlE 'BEGIN (OPENSSH|RSA|EC|PGP) PRIVATE KEY|ghp_[A-Za-z0-9]{36}|github_pat_' \
        "$ROOT" --exclude-dir=.git --exclude-dir=node_modules \
        --exclude=bootstrap.sh 2>/dev/null || true)
    if [ -n "$hits" ]; then
        warn "possible secret material in the repo:"
        printf '%s\n' "$hits"
        issues=$((issues + 1))
    else
        ok "no obvious private keys or tokens"
    fi

    section "summary"
    if [ "$issues" -eq 0 ]; then
        ok "no issues found"
    else
        warn "$issues issue(s) found"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
eudaimonia bootstrap

usage: $0 <command> [options]

commands:
  export [--force] [--dry-run]
      Capture this machine into the repo. Copies missing system files into
      dotfiles/chimera, refreshes manifest.conf, and writes package/service/
      ZFS/boot state into system/. --force overwrites existing repo files.

  apply [--full] [--dry-run] [-y] [--force]
      Install the repo on a new machine. Default: packages, users/groups,
      stow, dinit services, ZFS properties, initramfs, sysctl/udev reload.
      --full also builds the kernel and writes the ZFSBootMenu command line.
      --no-packages --no-users --no-stow --no-services --no-zfs
      --no-initramfs --boot --kernel --identity

  doctor
      Compare the live system with the repo and print drift.

  boot [--write]
      Render the ZFSBootMenu command line for this machine. --write applies it.

  kernel [--set-default] [--force]
      Clone/build the akai-linux-kernel repo. Refuses on different hardware
      unless --force is given.

  help
EOF
}

main() {
    local cmd=${1:-help}
    [ $# -gt 0 ] && shift
    case "$cmd" in
        export)  cmd_export "$@" ;;
        apply)   cmd_apply "$@" ;;
        doctor)  cmd_doctor "$@" ;;
        boot)    cmd_boot "$@" ;;
        kernel)  cmd_kernel "$@" ;;
        help|-h|--help) usage ;;
        *) usage; die "unknown command: $cmd" ;;
    esac
}

main "$@"
