#!/usr/bin/env bash

set -o pipefail

# ============================================================
# jellyfin-manager.sh
#
# A single-file, all-in-one tool for running Jellyfin on Docker,
# organized into six sections:
#   server    start/stop/restart, status/logs, backup/restore
#   media     media storage (UUID-based mounting via /etc/fstab)
#   hardware  hardware acceleration (QSV / VA-API / NVENC) + diagnostics
#   sleep     AutoSleep: idle-pause monitor + instant-wake proxy
#   backup    AutoBackup: scheduled backups + rclone remote copy
#   setup     install, update and uninstall Jellyfin
#
# Usage:
#   ./jellyfin-manager.sh                      interactive top-level menu
#   ./jellyfin-manager.sh server   [args...]   -> the server section's own commands
#   ./jellyfin-manager.sh media    [args...]   -> the media section's own commands
#   ./jellyfin-manager.sh hardware [args...]   -> the hardware section's own commands
#   ./jellyfin-manager.sh sleep    [args...]   -> the sleep section's own commands
#   ./jellyfin-manager.sh backup   [args...]   -> the backup section's own commands
#   ./jellyfin-manager.sh setup    [args...]   -> the setup section's own commands
#
# Each section takes its own subcommands -- e.g.:
#   ./jellyfin-manager.sh server start
#   ./jellyfin-manager.sh sleep enable
#   ./jellyfin-manager.sh hardware diagnose
# ============================================================

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The script's real path and the arguments it was started with -- used by
# the self-update to swap the file and re-open it.
SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
SCRIPT_ARGS=("$@")
JELLYFIN_DIR="$SCRIPT_DIR/jellyfin"
BACKUP_DIR="$SCRIPT_DIR/backups"

COMPOSE_FILE="$JELLYFIN_DIR/docker-compose.yml"
ENV_FILE="$JELLYFIN_DIR/.env"

# ============================================================
# Colours
# ============================================================

if [[ -t 1 ]]; then
    RESET="\033[0m"
    BOLD="\033[1m"
    DIM="\033[2m"
    GREEN="\033[32m"
    RED="\033[31m"
    YELLOW="\033[33m"
    CYAN="\033[36m"
else
    RESET=""
    BOLD=""
    DIM=""
    GREEN=""
    RED=""
    YELLOW=""
    CYAN=""
fi

# ============================================================
# UI
# ============================================================

clear_screen() {
    clear 2>/dev/null || true
}

header() {
    clear_screen

    echo
    echo -e "${BOLD}${1:-Jellyfin Manager}${RESET}"
    echo "────────────────────────────────────────"
    echo
}

success() {
    echo -e "${GREEN}✓${RESET} $1"
}

error() {
    echo -e "${RED}✗${RESET} $1"
}

warning() {
    echo -e "${YELLOW}!${RESET} $1"
}

info() {
    echo -e "${CYAN}›${RESET} $1"
}

pause() {
    echo
    read -r -p "Press Enter to continue..."
}

confirm() {
    local answer

    read -r -p "$1 [y/N]: " answer

    [[ "$answer" =~ ^[Yy]$ ]]
}

# ============================================================
# Docker
# ============================================================

check_docker() {

    if ! command -v docker >/dev/null 2>&1; then
        error "Docker is not installed."
        return 1
    fi

    if ! docker info >/dev/null 2>&1; then

        if docker info 2>&1 | grep -qi "permission denied"; then

            error "Docker is installed, but this user cannot access it."
            echo
            info "Run:"
            echo
            echo "  sudo usermod -aG docker \$USER"
            echo "  newgrp docker"
            echo
            warning "You can also log out and log back in."
            echo

        else

            error "Docker daemon is not running or is not reachable."
            info "Try: sudo systemctl start docker"

        fi

        return 1
    fi

    if ! docker compose version >/dev/null 2>&1; then
        error "Docker Compose is not installed."
        return 1
    fi

    return 0
}

compose() {

    (
        cd "$JELLYFIN_DIR" || exit 1
        docker compose "$@"
    )
}

container_exists() {
    docker inspect jellyfin >/dev/null 2>&1
}

container_state() {
    # running | paused | exited | created | missing
    docker inspect -f '{{.State.Status}}' jellyfin 2>/dev/null || echo "missing"
}

wake_if_paused() {
    # Stop/restart/update/recreate on a paused (asleep) container: wake it first.
    if [[ "$(container_state)" == "paused" ]]; then
        docker unpause jellyfin >/dev/null 2>&1
    fi
    # Awake now: drop the AutoSleep marker so the wake proxy goes back to
    # its fast path.
    rm -f "$JELLYFIN_DIR/wake/asleep" 2>/dev/null
    return 0
}

clear_manual_stop() {
    rm -f "$JELLYFIN_DIR/wake/manual-stop"
}

# While the script stops Jellyfin briefly (backup, migration), the AutoSleep
# wake proxy must not start it again on an incoming connection: the same
# marker as Server > Stop, removed afterwards only if it wasn't already set.
HOLD_SET=0

hold_jellyfin() {
    HOLD_SET=0
    [[ -d "$JELLYFIN_DIR/wake" ]] || return 0
    [[ -f "$JELLYFIN_DIR/wake/manual-stop" ]] && return 0
    touch "$JELLYFIN_DIR/wake/manual-stop" 2>/dev/null && HOLD_SET=1
    return 0
}

release_jellyfin() {
    [[ "$HOLD_SET" -eq 1 ]] && rm -f "$JELLYFIN_DIR/wake/manual-stop"
    HOLD_SET=0
    return 0
}

LOCK_HELD=0

acquire_lock() {

    # One heavy operation at a time (backup, restore, update, uninstall):
    # e.g. the 08:30 AutoBackup can't run in the middle of a restore. The
    # lock is held until this script exits.
    [[ "$LOCK_HELD" -eq 1 ]] && return 0
    command -v flock >/dev/null 2>&1 || return 0
    exec 9<"$SCRIPT_DIR" || return 0

    if flock -n 9; then
        LOCK_HELD=1
        return 0
    fi

    return 1
}

lock_or_fail() {
    if ! acquire_lock; then
        error "Another Jellyfin Manager operation (e.g. a backup) is running. Try again in a minute."
        return 1
    fi
    return 0
}

recreate_container() {

    # `compose restart` reuses the old container definition, so changes to
    # devices, group_add, volumes or ports only apply after a recreate.
    info "Applying changes (recreating the Jellyfin container)..."

    wake_if_paused
    clear_manual_stop

    if compose_up -d --force-recreate jellyfin; then
        success "Jellyfin recreated with the new configuration."
        return 0
    fi

    error "Failed to recreate Jellyfin."
    return 1
}

migrate_compose_file() {

    # Older installs bind-mounted media with default (private) propagation:
    # if the USB disk reset and was remounted on the host, the container kept
    # a dead mount until it was recreated. Switch to rslave.
    [[ -f "$COMPOSE_FILE" ]] || return 0

    if grep -q '^      - \${MEDIA_PATH}:/media:ro$' "$COMPOSE_FILE"; then
        sed -i 's|^      - \${MEDIA_PATH}:/media:ro$|      - type: bind\n        source: ${MEDIA_PATH}\n        target: /media\n        read_only: true\n        bind:\n          propagation: rslave|' "$COMPOSE_FILE"
    fi

    # The long syntax doesn't create a missing media folder (the old short
    # one did), so Jellyfin wouldn't start at all: ask for it explicitly.
    if grep -q '^          propagation: rslave$' "$COMPOSE_FILE" &&
       ! grep -q 'create_host_path' "$COMPOSE_FILE"; then
        sed -i 's|^          propagation: rslave$|          propagation: rslave\n          create_host_path: true|' "$COMPOSE_FILE"
    fi
}

# ============================================================
# Jellyfin validation
# ============================================================

check_jellyfin() {

    if [[ ! -d "$JELLYFIN_DIR" ]]; then
        error "Jellyfin is not installed."
        return 1
    fi

    if [[ ! -f "$COMPOSE_FILE" ]]; then
        error "docker-compose.yml not found."
        return 1
    fi

    return 0
}

# ============================================================
# Dependencies
# ============================================================

# ============================================================
# Distribution support: Debian/Ubuntu (apt), Fedora (dnf), Arch (pacman)
# ============================================================

OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"

os_release_value() {
    # $1 = field of /etc/os-release (ID, ID_LIKE, VERSION_CODENAME...)
    (
        # shellcheck disable=SC1090
        . "$OS_RELEASE_FILE" 2>/dev/null
        eval "echo \"\${$1:-}\""
    )
}

distro_family() {

    # debian | fedora | arch | unknown -- from /etc/os-release, so
    # derivatives (Mint, Pop!_OS, Raspberry Pi OS, Nobara, Manjaro,
    # EndeavourOS...) follow their parent distribution.
    local id like
    id="$(os_release_value ID)"
    like="$(os_release_value ID_LIKE)"

    case " $id $like " in
        *" debian "*|*" ubuntu "*|*" raspbian "*) echo "debian" ;;
        *" fedora "*)                              echo "fedora" ;;
        *" arch "*)                                echo "arch" ;;
        *)                                         echo "unknown" ;;
    esac
}

PKG_INDEX_UPDATED=0

pkg_install() {

    # Installs packages with this distribution's package manager. The
    # tools this script needs (git, curl, socat, jq, rclone...) have the
    # same package names on all three.
    case "$(distro_family)" in

        debian)
            if [[ "$PKG_INDEX_UPDATED" -eq 0 ]]; then
                sudo apt-get update -qq || return 1
                PKG_INDEX_UPDATED=1
            fi
            sudo apt-get install -y "$@"
            ;;

        fedora)
            sudo dnf install -y "$@"
            ;;

        arch)
            # No -Sy: a sync without a full upgrade is a partial upgrade,
            # which Arch doesn't support.
            if ! sudo pacman -S --needed --noconfirm "$@"; then
                warning "If pacman couldn't find a package, update the system first: sudo pacman -Syu"
                return 1
            fi
            ;;

        *)
            error "Unsupported distribution: install manually: $*"
            return 1
            ;;

    esac
}

selinux_active() {
    command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled
}

selinux_allow_exec() {

    # On SELinux systems (Fedora), systemd may not run scripts that live
    # in a home folder. Label them as executables -- persistently with
    # semanage when it's there, else with chcon.
    selinux_active || return 0

    local path
    for path in "$@"; do

        [[ -e "$path" ]] || continue

        if command -v semanage >/dev/null 2>&1; then
            sudo semanage fcontext -a -t bin_t "$path" 2>/dev/null ||
                sudo semanage fcontext -m -t bin_t "$path" 2>/dev/null
            sudo restorecon "$path" 2>/dev/null
        else
            sudo chcon -t bin_t "$path" 2>/dev/null
        fi

    done

    return 0
}

install_docker_engine() {

    # Docker's own package repository (the method Docker recommends for
    # servers): added to apt or dnf, so later Docker updates simply come
    # with the system's updates.
    remove_docker_conflicts

    case "$(distro_family)" in

        debian) install_docker_apt_repo || return 1 ;;
        fedora) install_docker_dnf_repo || return 1 ;;

        arch)
            # Docker doesn't support Arch officially; Arch packages it itself.
            pkg_install docker docker-compose || return 1
            ;;

        *)
            error "Unsupported distribution. Supported: Debian, Ubuntu, Fedora, Arch and"
            error "their derivatives. Install Docker manually, then run Install again."
            return 1
            ;;

    esac

    sudo systemctl enable --now docker
    return 0
}

remove_docker_conflicts() {

    # Docker's install docs: unofficial Docker packages from the distribution
    # conflict with Docker's own, so they're removed first (only those
    # actually installed).
    local family pkg
    local -a candidates=() installed=()
    family="$(distro_family)"

    case "$family" in
        debian) candidates=(docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc) ;;
        fedora) candidates=(docker docker-client docker-client-latest docker-common docker-latest
                            docker-latest-logrotate docker-logrotate docker-selinux docker-engine-selinux
                            docker-engine) ;;
        *)      return 0 ;;
    esac

    for pkg in "${candidates[@]}"; do
        if [[ "$family" == "debian" ]]; then
            dpkg -s "$pkg" >/dev/null 2>&1 && installed+=("$pkg")
        else
            rpm -q "$pkg" >/dev/null 2>&1 && installed+=("$pkg")
        fi
    done

    [[ ${#installed[@]} -eq 0 ]] && return 0

    warning "Removing packages that conflict with Docker's own: ${installed[*]}"

    if [[ "$family" == "debian" ]]; then
        sudo apt-get remove -y "${installed[@]}"
    else
        sudo dnf remove -y "${installed[@]}"
    fi
}

install_docker_dnf_repo() {

    # Docker's own dnf repository (Fedora).
    local url="https://download.docker.com/linux/fedora/docker-ce.repo"

    if [[ ! -f /etc/yum.repos.d/docker-ce.repo ]]; then

        # Provides "dnf config-manager".
        pkg_install dnf-plugins-core || true

        # Fedora 41+ (dnf5) and older releases (dnf4) use different syntax.
        if ! sudo dnf config-manager addrepo --from-repofile "$url" 2>/dev/null &&
           ! sudo dnf config-manager --add-repo "$url"; then
            error "Could not add Docker's repository."
            return 1
        fi

    fi

    pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

install_docker_apt_repo() {

    # Docker's own apt repository (Debian, Ubuntu and their derivatives).
    pkg_install ca-certificates curl || return 1

    sudo install -m 0755 -d /etc/apt/keyrings

    local os_id os_like repo codename

    os_id="$(os_release_value ID)"
    os_like="$(os_release_value ID_LIKE)"

    if [[ "$os_id" == "ubuntu" || "$os_like" == *ubuntu* ]]; then
        repo="ubuntu"
        codename="$(os_release_value UBUNTU_CODENAME)"
        [[ -z "$codename" ]] && codename="$(os_release_value VERSION_CODENAME)"
    else
        repo="debian"
        # Derivatives like LMDE have their own codename, plus the Debian one.
        codename="$(os_release_value DEBIAN_CODENAME)"
        [[ -z "$codename" ]] && codename="$(os_release_value VERSION_CODENAME)"
    fi

    if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
        sudo curl -fsSL "https://download.docker.com/linux/$repo/gpg" -o /etc/apt/keyrings/docker.asc || return 1
        sudo chmod a+r /etc/apt/keyrings/docker.asc
    fi

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$repo $codename stable" |
        sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

    PKG_INDEX_UPDATED=0
    pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

install_compose_plugin() {

    case "$(distro_family)" in
        debian|fedora) pkg_install docker-compose-plugin ;;
        arch)          pkg_install docker-compose ;;
        *)             return 1 ;;
    esac
}

install_dependencies() {

    local missing=0

    if ! command -v git >/dev/null 2>&1; then
        missing=1
    fi

    if ! command -v docker >/dev/null 2>&1; then
        missing=1
    fi

    if command -v docker >/dev/null 2>&1 &&
       ! docker compose version >/dev/null 2>&1; then
        missing=1
    fi

    if [[ "$missing" -eq 0 ]]; then
        success "Dependencies ready."
        return 0
    fi

    local family
    family="$(distro_family)"

    if [[ "$family" == "unknown" ]]; then
        error "Unsupported distribution. Supported: Debian, Ubuntu, Fedora, Arch and"
        error "their derivatives. Install Docker, Docker Compose and git manually,"
        error "then run Install again."
        return 1
    fi

    local what=()
    command -v docker >/dev/null 2>&1 || what+=("Docker")
    command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1 && what+=("Docker Compose")
    command -v git >/dev/null 2>&1 || what+=("git")

    ensure_sudo_cached "Installing $(IFS=,; echo "${what[*]}" | sed 's/,/, /g')" || return 1

    info "Installing dependencies ($family)..."
    echo

    if ! command -v git >/dev/null 2>&1; then
        pkg_install git || { error "Could not install git."; return 1; }
    fi

    if ! command -v docker >/dev/null 2>&1; then

        info "Installing Docker..."

        install_docker_engine || return 1

        sudo usermod -aG docker "$USER"

        warning "Your user was added to the docker group."
        warning "Log out and back in, or run: newgrp docker"

        if ! docker info >/dev/null 2>&1; then
            echo
            warning "Docker is installed, but the current shell cannot access it yet."
            warning "Run this script again after reloading your session."
            return 1
        fi

    fi

    if ! docker compose version >/dev/null 2>&1; then

        info "Installing Docker Compose..."

        install_compose_plugin

    fi

    if ! docker compose version >/dev/null 2>&1; then
        error "Docker Compose installation failed."
        return 1
    fi

    success "Dependencies ready."

    return 0
}

# ============================================================
# Directory setup
# ============================================================

# ------------------------------------------------------------
# Jellyfin runs as the user who owns the script folder, not as root,
# so everything it writes (config, cache) belongs to that user: backups,
# restore and uninstall don't fight root-owned files, and the AutoBackup
# service runs as that user too.
# ------------------------------------------------------------

jellyfin_puid() { stat -c '%u' "$SCRIPT_DIR" 2>/dev/null || id -u; }
jellyfin_pgid() { stat -c '%g' "$SCRIPT_DIR" 2>/dev/null || id -g; }

ensure_puid_env() {
    # Always this machine's owner: a restored .env may carry another one.
    save_env_value "PUID" "$(jellyfin_puid)"
    save_env_value "PGID" "$(jellyfin_pgid)"
}

jellyfin_runs_as_user() {
    grep -q '^    user: "${PUID}:${PGID}"$' "$COMPOSE_FILE" 2>/dev/null
}

foreign_files_in() {
    # True when something under $@ isn't owned by the Jellyfin user (or
    # can't even be read, which means the same).
    local path out
    for path in "$@"; do
        [[ -e "$path" ]] || continue
        out="$(find "$path" ! -user "$(jellyfin_puid)" -print -quit 2>&1)"
        [[ -n "$out" ]] && return 0
    done
    return 1
}

give_files_to_owner() {
    # $@ = paths under the Jellyfin folder; chowned recursively to the
    # owner. sudo is asked for only when something belongs to someone else.
    foreign_files_in "$@" || return 0
    ensure_sudo_cached "Giving Jellyfin's files (owned by root) to your user" || return 1

    local path
    for path in "$@"; do
        [[ -e "$path" ]] || continue
        sudo chown -R "$(jellyfin_puid):$(jellyfin_pgid)" -- "$path"
    done
}

migrate_to_user_mode() {

    # One-time switch of an existing install from root to the user.
    [[ -f "$COMPOSE_FILE" ]] || return 0
    jellyfin_runs_as_user && return 0

    echo
    info "Update: Jellyfin will now run as your user instead of root."
    info "Its files (config, cache) are given to you once; nothing else changes."
    echo

    if foreign_files_in "$JELLYFIN_DIR/config" "$JELLYFIN_DIR/cache" "$JELLYFIN_DIR/transcodes" ||
       [[ -f "$SYSTEMD_DIR/$BACKUP_SERVICE_UNIT" ]]; then
        if ! ensure_sudo_cached "Giving the Jellyfin files to your user (one time)"; then
            warning "Skipped for now; it will be offered again next time."
            return 0
        fi
    fi

    local state
    state="$(container_state)"

    if [[ "$state" == "running" || "$state" == "paused" ]]; then
        info "Stopping Jellyfin..."
        hold_jellyfin
        [[ "$state" == "paused" ]] && docker unpause jellyfin >/dev/null 2>&1
        compose stop jellyfin >/dev/null 2>&1
    fi

    give_files_to_owner "$JELLYFIN_DIR/config" "$JELLYFIN_DIR/cache" "$JELLYFIN_DIR/transcodes"

    ensure_puid_env
    sed -i 's|^    restart: unless-stopped$|    restart: unless-stopped\n    user: "${PUID}:${PGID}"|' "$COMPOSE_FILE"

    # GPU groups for a non-root container.
    local hw
    hw="$(get_hwaccel)"
    if [[ -n "$hw" && "$hw" != "none" ]]; then
        create_hardware_compose_override "$hw" >/dev/null 2>&1 || true
    fi

    # AutoBackup's service runs as the user from now on.
    if [[ -f "$SYSTEMD_DIR/$BACKUP_SERVICE_UNIT" ]]; then
        write_backup_units && sudo systemctl daemon-reload
    fi

    if [[ "$state" == "running" || "$state" == "paused" ]]; then
        info "Starting Jellyfin..."
        compose_up -d >/dev/null 2>&1 || warning "Jellyfin didn't start: try Server > Start."
        release_jellyfin
    fi

    success "Done: Jellyfin runs as $(id -nu "$(jellyfin_puid)" 2>/dev/null || jellyfin_puid)."
    if [[ -n "$hw" && "$hw" != "none" ]]; then
        info "Check that transcoding still uses the GPU: Hardware > Diagnostics."
    fi

    [[ -t 0 ]] && pause
    return 0
}

prepare_directories() {

    mkdir -p \
        "$JELLYFIN_DIR/config" \
        "$JELLYFIN_DIR/cache" \
        "$JELLYFIN_DIR/transcodes" \
        "$BACKUP_DIR"

    success "Jellyfin directories ready."
}

# ============================================================
# Docker Compose
# ============================================================

create_compose_file() {

    mkdir -p "$JELLYFIN_DIR"
    ensure_puid_env

    cat > "$COMPOSE_FILE" << 'EOF'
services:

  jellyfin:
    image: jellyfin/jellyfin:latest
    container_name: jellyfin
    restart: unless-stopped
    user: "${PUID}:${PGID}"

    ports:
      - "8096:8096"
      - "8920:8920"

    environment:
      - TZ=${TZ}

    volumes:
      - ./config:/config
      - ./cache:/cache
      - ./transcodes:/transcodes
      - type: bind
        source: ${MEDIA_PATH}
        target: /media
        read_only: true
        bind:
          propagation: rslave
          create_host_path: true

EOF

    success "Docker Compose configuration created."
}

# ============================================================
# Timezone
# ============================================================

get_timezone() {

    local timezone=""

    if command -v timedatectl >/dev/null 2>&1; then

        timezone="$(
            timedatectl show \
                --value \
                --property=Timezone \
                2>/dev/null
        )"

    fi

    if [[ -z "$timezone" ]] && [[ -f /etc/timezone ]]; then
        timezone="$(cat /etc/timezone)"
    fi

    [[ -z "$timezone" ]] && timezone="UTC"

    echo "$timezone"
}

configure_timezone() {

    local timezone

    timezone="$(get_timezone)"

    save_env_value "TZ" "$timezone"

    success "Timezone: $timezone"
}

# ============================================================
# SECTION: media
# ============================================================

get_env_value() {

    local key="$1"

    if [[ -f "$ENV_FILE" ]]; then

        grep "^${key}=" "$ENV_FILE" |
        head -n 1 |
        cut -d '=' -f2-

    fi
}

save_env_value() {

    local key="$1"
    local value="$2"

    touch "$ENV_FILE"

    # Rewritten line by line (not with sed): values like "Movies & Series",
    # "a|b" or backslashes would otherwise be mangled.
    local line found=0 tmp
    tmp="$(mktemp)"

    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "${key}="* ]]; then
            [[ "$found" -eq 0 ]] && printf '%s=%s\n' "$key" "$value"
            found=1
        else
            printf '%s\n' "$line"
        fi
    done < "$ENV_FILE" > "$tmp"

    [[ "$found" -eq 0 ]] && printf '%s=%s\n' "$key" "$value" >> "$tmp"

    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"

    secure_env_file
}

secure_env_file() {
    # The .env holds the Jellyfin API key: readable by its owner only.
    [[ -f "$ENV_FILE" ]] && chmod 600 "$ENV_FILE" 2>/dev/null
    return 0
}

get_media_path() {

    if [[ -f "$ENV_FILE" ]]; then

        local path

        path="$(
            grep '^MEDIA_PATH=' "$ENV_FILE" |
            head -n 1 |
            cut -d '=' -f2-
        )"

        if [[ -n "$path" ]]; then
            echo "$path"
            return 0
        fi

    fi

    echo ""
}

save_media_path() {
    save_env_value "MEDIA_PATH" "$1"
}

list_storage_devices() {

    echo
    echo "Available storage devices:"
    echo

    lsblk \
        -o NAME,TYPE,FSTYPE,LABEL,UUID,SIZE,MOUNTPOINTS \
        -e 7,11

    echo
}

get_partition_uuid() {

    local device="$1"
    local uuid

    uuid="$(lsblk -dno UUID "$device" 2>/dev/null)"

    if [[ -z "$uuid" ]]; then
        # lsblk reads udev's cache and normally works without root; if it
        # comes back empty, fall back to blkid, which needs to open the raw
        # device and therefore needs root.
        uuid="$(sudo blkid -s UUID -o value "$device" 2>/dev/null)"
    fi

    echo "$uuid"
}

get_partition_label() {

    local device="$1"
    local label

    label="$(lsblk -dno LABEL "$device" 2>/dev/null)"

    if [[ -z "$label" ]]; then
        label="$(sudo blkid -s LABEL -o value "$device" 2>/dev/null)"
    fi

    echo "$label"
}

get_partition_fstype() {

    local device="$1"
    local fstype

    fstype="$(lsblk -dno FSTYPE "$device" 2>/dev/null)"

    if [[ -z "$fstype" ]]; then
        fstype="$(sudo blkid -s TYPE -o value "$device" 2>/dev/null)"
    fi

    echo "$fstype"
}

ensure_sudo_cached() {

    # Asks for the sudo password up front (once; sudo then remembers it
    # for a few minutes), so it never pops up in the middle of a step.
    # $1 = optional description of the step that needs it.

    [[ $EUID -eq 0 ]] && return 0

    if ! command -v sudo >/dev/null 2>&1; then

        error "sudo is not installed, and this step needs administrator rights."
        echo

        local admin_group="sudo"
        case "$(distro_family)" in
            fedora|arch) admin_group="wheel" ;;
        esac

        info "As root (su -), install sudo and add your user to '$admin_group':"
        case "$(distro_family)" in
            fedora) echo "    dnf install sudo && usermod -aG wheel $USER" ;;
            arch)   echo "    pacman -S sudo && usermod -aG wheel $USER" ;;
            *)      echo "    apt install sudo && usermod -aG sudo $USER" ;;
        esac
        info "Then log out and back in."

        return 1
    fi

    # Already allowed (recent password, or no password needed).
    sudo -n true 2>/dev/null && return 0

    echo
    info "${1:-This step} needs administrator rights (sudo)."

    if ! sudo -v; then
        error "No administrator rights: wrong password, or your user can't use sudo."
        return 1
    fi

    echo
    return 0
}

select_storage_device() {

    local devices=()
    local device
    local choice
    local index

    ensure_sudo_cached "Reading the disks and setting up the mount" || return 1

    declare -A p_uuid p_label p_fstype p_size p_mount

    local line key val
    local pair_re='^([A-Z]+)="([^"]*)" ?(.*)$'

    while IFS= read -r line; do

        local NAME="" UUID="" LABEL="" FSTYPE="" SIZE="" MOUNTPOINT="" TYPE=""

        # Parse KEY="value" pairs without eval. lsblk escapes quotes and
        # unsafe bytes as \xNN; printf %b decodes them, it never runs code.
        while [[ "$line" =~ $pair_re ]]; do

            key="${BASH_REMATCH[1]}"
            val="$(printf '%b' "${BASH_REMATCH[2]}")"
            line="${BASH_REMATCH[3]}"

            case "$key" in
                NAME) NAME="$val" ;;
                TYPE) TYPE="$val" ;;
                UUID) UUID="$val" ;;
                LABEL) LABEL="$val" ;;
                FSTYPE) FSTYPE="$val" ;;
                SIZE) SIZE="$val" ;;
                MOUNTPOINT) MOUNTPOINT="$val" ;;
            esac

        done

        [[ "$TYPE" == "part" ]] || continue
        [[ -n "$NAME" ]] || continue

        devices+=("$NAME")
        p_uuid["$NAME"]="$UUID"
        p_label["$NAME"]="$LABEL"
        p_fstype["$NAME"]="$FSTYPE"
        p_size["$NAME"]="$SIZE"
        p_mount["$NAME"]="$MOUNTPOINT"

    done < <(
        lsblk \
            --paths \
            --pairs \
            -o NAME,TYPE,UUID,LABEL,FSTYPE,SIZE,MOUNTPOINT
    )

    if [[ ${#devices[@]} -eq 0 ]]; then

        error "No partitions were found."
        return 1

    fi

    # lsblk (udev cache) usually covers everything without root. Only the
    # rare partition it can't resolve falls back to blkid — one shared sudo
    # prompt above, instead of one per field per device.
    for device in "${devices[@]}"; do

        if [[ -z "${p_uuid[$device]}" ]]; then
            p_uuid["$device"]="$(sudo blkid -s UUID -o value "$device" 2>/dev/null)"
        fi

        if [[ -z "${p_label[$device]}" ]]; then
            p_label["$device"]="$(sudo blkid -s LABEL -o value "$device" 2>/dev/null)"
        fi

        if [[ -z "${p_fstype[$device]}" ]]; then
            p_fstype["$device"]="$(sudo blkid -s TYPE -o value "$device" 2>/dev/null)"
        fi

    done

    echo
    echo "Select the media partition:"
    echo

    local i=1

    for device in "${devices[@]}"; do

        printf "  %2d  %-18s %-8s %-20s %-38s %-12s" \
            "$i" \
            "$device" \
            "${p_fstype[$device]:-unknown}" \
            "${p_label[$device]:-no-label}" \
            "${p_uuid[$device]:-no-uuid}" \
            "${p_size[$device]:-unknown}"

        if [[ -n "${p_mount[$device]}" ]]; then
            printf " %s" "${p_mount[$device]}"
        fi

        echo

        i=$((i + 1))

    done

    echo
    echo "  0  Back"
    echo

    read -r -p "Select partition: " choice

    [[ "$choice" == "0" ]] && return 1

    if ! [[ "$choice" =~ ^[0-9]+$ ]]; then

        error "Invalid selection."
        return 1

    fi

    index=$((choice - 1))

    if (( index < 0 || index >= ${#devices[@]} )); then

        error "Invalid selection."
        return 1

    fi

    SELECTED_DEVICE="${devices[$index]}"

    return 0
}

create_mount_directory() {

    local mountpoint="$1"

    if [[ ! -d "$mountpoint" ]]; then

        info "Creating mount point:"
        echo "  $mountpoint"
        echo

        if ! sudo mkdir -p "$mountpoint"; then
            error "Could not create mount point."
            return 1
        fi

    fi

    return 0
}

FSTAB_MARKER="# Added by jellyfin-manager"

configure_fstab_mount() {

    local device="$1"
    local uuid
    local filesystem
    local label
    local mountpoint

    uuid="$(get_partition_uuid "$device")"
    filesystem="$(get_partition_fstype "$device")"
    label="$(get_partition_label "$device")"

    if [[ -z "$uuid" ]]; then

        error "Could not determine partition UUID."
        echo
        info "Device: $device"
        echo

        sudo blkid "$device" 2>/dev/null || true

        return 1
    fi

    if [[ "$filesystem" != "exfat" &&
          "$filesystem" != "ext4" &&
          "$filesystem" != "ntfs" &&
          "$filesystem" != "vfat" &&
          "$filesystem" != "xfs" &&
          "$filesystem" != "btrfs" ]]; then

        warning "Filesystem detected: ${filesystem:-unknown}"
        warning "This filesystem may require additional mount options."

    fi

    mountpoint="/mnt/jellyfin-media"

    if [[ -n "$label" ]]; then

        local safe_label

        safe_label="$(
            echo "$label" |
            tr '[:space:]' '_' |
            tr -cd '[:alnum:]_.-'
        )"

        if [[ -n "$safe_label" ]]; then
            mountpoint="/mnt/$safe_label"
        fi

    fi

    create_mount_directory "$mountpoint" || return 1

    echo
    info "Partition:"
    echo "  Device:      $device"
    echo "  Filesystem:  ${filesystem:-unknown}"
    echo "  Label:       ${label:-none}"
    echo "  UUID:        $uuid"
    echo "  Mount point: $mountpoint"
    echo

    if ! confirm "Configure this partition to mount automatically?"; then
        return 1
    fi

    local fstab_line

    case "$filesystem" in

        exfat)
            fstab_line="UUID=$uuid $mountpoint exfat defaults,nofail,x-systemd.automount 0 0"
            ;;

        ntfs|ntfs3)
            fstab_line="UUID=$uuid $mountpoint ntfs3 defaults,nofail,x-systemd.automount 0 0"
            ;;

        vfat)
            fstab_line="UUID=$uuid $mountpoint vfat defaults,nofail,x-systemd.automount 0 0"
            ;;

        *)
            fstab_line="UUID=$uuid $mountpoint $filesystem defaults,nofail,x-systemd.automount 0 0"
            ;;

    esac

    echo
    info "Adding mount to /etc/fstab..."

    if grep -qE "^[[:space:]]*UUID=${uuid}[[:space:]]" /etc/fstab 2>/dev/null; then

        warning "An /etc/fstab entry for this UUID already exists."

    else

        # The marker line lets Uninstall find and remove exactly this entry.
        if ! printf '%s\n%s\n' "$FSTAB_MARKER" "$fstab_line" | sudo tee -a /etc/fstab >/dev/null; then

            error "Could not update /etc/fstab."
            return 1

        fi

        sudo systemctl daemon-reload 2>/dev/null || true

        success "Automatic mount configured."

    fi

    if ! sudo mountpoint -q "$mountpoint"; then

        info "Mounting media storage..."

        if ! sudo mount "$mountpoint"; then

            warning "Mount failed."
            warning "The fstab entry was created, but the disk could not be mounted now."
            return 1

        fi

    fi

    if ! mountpoint -q "$mountpoint"; then

        warning "Mount point is not active."
        return 1

    fi

    success "Media storage mounted."
    echo
    echo "  $mountpoint"

    save_media_path "$mountpoint"

    success "Jellyfin media path saved."

    install_media_remount && info "If the disk drops off and comes back, it is mounted again automatically."

    return 0
}

# ------------------------------------------------------------
# Media disk auto-remount
#
# A USB disk that drops off for a second (power, cable) comes back as a
# new device (sda -> sdb), but its mount point still points at the dead
# one: every read fails with "Input/output error" until it is remounted.
# A udev rule notices the disk's UUID coming back and starts a service
# that remounts it and restarts Jellyfin (so the container sees the new
# mount). Only for the fstab entry this script added.
# ------------------------------------------------------------

MEDIA_REMOUNT_UNIT="jellyfin-media-remount.service"
MEDIA_UDEV_RULE="/etc/udev/rules.d/99-jellyfin-media-remount.rules"

media_fstab_entry() {
    # Prints "UUID MOUNTPOINT" of the fstab entry this script added for the
    # media path, nothing if there is none.
    local mp
    mp="$(fstab_entries_to_remove "$(get_media_path)" | head -n 1)"
    [[ -n "$mp" ]] || return 0

    awk -v mp="$mp" '!/^[[:space:]]*#/ && $2 == mp && $1 ~ /^UUID=/ {
        sub(/^UUID=/, "", $1); print $1, $2; exit }' "$FSTAB_FILE"
}

media_remount_installed() {
    [[ -f "$MEDIA_UDEV_RULE" && -f "$SYSTEMD_DIR/$MEDIA_REMOUNT_UNIT" ]]
}

install_media_remount() {

    local entry uuid self
    entry="$(media_fstab_entry)"
    [[ -n "$entry" ]] || return 1
    uuid="${entry%% *}"
    self="$(readlink -f "${BASH_SOURCE[0]}")"

    ensure_sudo_cached "Setting up the automatic remount of the media disk" || return 1

    sudo tee "$SYSTEMD_DIR/$MEDIA_REMOUNT_UNIT" >/dev/null << EOF
[Unit]
Description=Jellyfin - remount the media disk after it reconnects

[Service]
Type=oneshot
ExecStart="$self" media remount --quiet
EOF

    sudo tee "$MEDIA_UDEV_RULE" >/dev/null << EOF
# jellyfin-manager: remount the Jellyfin media disk when it reconnects.
ACTION=="add", SUBSYSTEM=="block", ENV{ID_FS_UUID}=="$uuid", TAG+="systemd", ENV{SYSTEMD_WANTS}+="$MEDIA_REMOUNT_UNIT"
EOF

    selinux_allow_exec "$self" 2>/dev/null || true
    sudo systemctl daemon-reload
    sudo udevadm control --reload-rules 2>/dev/null || true
    return 0
}

remove_media_remount() {
    [[ -f "$MEDIA_UDEV_RULE" || -f "$SYSTEMD_DIR/$MEDIA_REMOUNT_UNIT" ]] || return 0
    sudo rm -f -- "${MEDIA_UDEV_RULE:?}" "${SYSTEMD_DIR:?}/${MEDIA_REMOUNT_UNIT:?}"
    sudo udevadm control --reload-rules 2>/dev/null || true
    sudo systemctl daemon-reload 2>/dev/null || true
}

media_mount_healthy() {
    # $1 = mount point. Readable, and backed by a device that still exists
    # (a dead mount still lists /dev/sda2 after the disk came back as sdb).
    local src
    timeout 10 ls -- "$1" >/dev/null 2>&1 || return 1
    src="$(findmnt -n -o SOURCE --target "$1" 2>/dev/null | tail -n 1)"
    [[ -z "$src" || "$src" != /dev/* || -b "$src" ]]
}

media_remount_run() {

    # Runs as root from the systemd service (started by udev), also at
    # boot when the disk first appears: it does nothing while the mount
    # is healthy.
    local entry mp unit i
    entry="$(media_fstab_entry)"
    [[ -n "$entry" ]] || return 0
    mp="${entry#* }"

    sleep 3                                   # let the new device settle

    if media_mount_healthy "$mp"; then
        return 0
    fi

    echo "Media disk reconnected: remounting $mp"

    unit="$(systemd-escape -p --suffix=mount "$mp")"

    # Drop the dead mount, then mount the reconnected disk again (through
    # its automount unit, the way it was set up).
    systemctl stop "${unit%.mount}.automount" "$unit" 2>/dev/null
    umount -l "$mp" 2>/dev/null
    umount -l "$mp" 2>/dev/null
    systemctl reset-failed "$unit" 2>/dev/null
    systemctl start "${unit%.mount}.automount" 2>/dev/null || mount "$mp" 2>/dev/null

    for i in 1 2 3 4 5; do
        media_mount_healthy "$mp" && break
        sleep 2
    done

    if ! media_mount_healthy "$mp"; then
        echo "The media disk could not be mounted again."
        return 1
    fi

    echo "Media disk mounted again."

    # The container still holds the old (dead) mount: restart it, unless
    # it was stopped on purpose.
    [[ -f "$JELLYFIN_DIR/wake/manual-stop" ]] && return 0

    case "$(container_state)" in
        paused)
            docker unpause jellyfin >/dev/null 2>&1
            rm -f "$JELLYFIN_DIR/wake/asleep"
            docker restart jellyfin >/dev/null 2>&1 && echo "Jellyfin restarted."
            ;;
        running)
            docker restart jellyfin >/dev/null 2>&1 && echo "Jellyfin restarted."
            ;;
    esac

    return 0
}

offer_media_remount() {

    # Existing installs (media disk set up before this feature): set it up
    # once, asking for sudo with the reason. Skipped if declined.
    [[ -f "$COMPOSE_FILE" ]] || return 0
    media_remount_installed && return 0
    [[ -n "$(media_fstab_entry)" ]] || return 0
    [[ -t 0 ]] || return 0

    echo
    info "Update: the media disk will be mounted again automatically if it"
    info "drops off and comes back (otherwise Jellyfin can't read it)."
    echo

    if install_media_remount; then
        success "Automatic remount of the media disk enabled."
    else
        warning "Skipped for now; it will be offered again next time."
    fi

    pause
}

media_storage_status() {

    header "Jellyfin Media"

    echo "Media Storage"
    echo "────────────────────────────────────────"
    echo

    local media_path

    media_path="$(get_media_path)"

    if [[ -z "$media_path" ]]; then

        warning "No media storage configured."

    else

        echo "Configured path:"
        echo
        echo "  $media_path"
        echo

        if mountpoint -q "$media_path"; then

            success "Media storage is mounted."

            echo

            df -h "$media_path" 2>/dev/null || true

        else

            error "Media storage is NOT mounted."
            warning "Jellyfin will not be able to access the media."

        fi

    fi

    echo
    echo "Mounted filesystems:"
    echo

    findmnt \
        -t ext4,exfat,ntfs,ntfs3,xfs,btrfs,vfat \
        2>/dev/null |
    head -n 30

    pause
}

media_select_partition() {

    header "Jellyfin Media"

    echo "Select Partition"
    echo "────────────────────────────────────────"

    list_storage_devices

    if select_storage_device; then

        echo

        if configure_fstab_mount "$SELECTED_DEVICE" && container_exists; then
            echo
            if confirm "Recreate Jellyfin now to use the new media path?"; then
                recreate_container
            fi
        fi

    fi

    pause
}

media_set_path() {

    header "Jellyfin Media"

    echo "Use an Existing Path"
    echo "────────────────────────────────────────"
    echo

    local path

    read -r -p "Media mount path: " path

    if [[ -z "$path" ]]; then

        error "Path cannot be empty."

    elif [[ ! -d "$path" ]]; then

        error "Directory does not exist."
        info "Create or mount the disk first."

    else

        save_media_path "$path"

        success "Media path saved:"
        echo "  $path"

        if container_exists; then
            echo
            if confirm "Recreate Jellyfin now to use the new media path?"; then
                recreate_container
            fi
        fi

    fi

    pause
}

print_media_status() {

    local current
    current="$(get_media_path)"

    if [[ -z "$current" ]]; then
        echo -e "Media       ${YELLOW}● NOT CONFIGURED${RESET}"
    elif mountpoint -q "$current"; then
        echo -e "Media       ${GREEN}● MOUNTED${RESET} ${DIM}$current${RESET}"
    else
        echo -e "Media       ${RED}● NOT MOUNTED${RESET} ${DIM}$current${RESET}"
    fi
}

# ============================================================
# Libraries: re-point each library's folders without touching the
# rest of its configuration (name, content type, metadata sources,
# languages, options). Handy after a restore on another machine, or
# after reorganizing the disk. Goes through Jellyfin's own API, so
# Jellyfin must be running and an API key is needed.
# ============================================================

ensure_jq() {

    command -v jq >/dev/null 2>&1 && return 0

    ensure_sudo_cached "Installing jq (needed to talk to Jellyfin's API)" || return 1

    info "Installing jq..."

    if pkg_install jq >/dev/null; then
        return 0
    fi

    error "Could not install jq."
    return 1
}

urlencode() {
    jq -rn --arg v "$1" '$v | @uri'
}

libraries_ready() {
    jellyfin_api_ready
}

jellyfin_api_ready() {

    check_jellyfin || return 1
    check_docker || return 1
    ensure_jq || return 1

    # Asked every time, the same way as AutoSleep > Enable: Enter keeps
    # the saved key.
    local api_key saved_key
    saved_key="$(get_env_value JELLYFIN_API_KEY)"

    if [[ -n "$saved_key" ]]; then
        read -r -p "Jellyfin API key [Enter keeps the saved one, ${saved_key:0:4}…]: " api_key
        api_key="${api_key:-$saved_key}"
    else
        warning "This goes through Jellyfin's API and needs an API key"
        warning "(Dashboard → API Keys → create one, any name)."
        echo
        read -r -p "Jellyfin API key: " api_key
    fi

    if [[ -z "$api_key" ]]; then
        error "No API key provided."
        return 1
    fi

    [[ "$api_key" != "$saved_key" ]] && save_env_value "JELLYFIN_API_KEY" "$api_key"
    echo

    case "$(container_state)" in

        running) ;;

        paused)
            info "Waking up Jellyfin..."
            docker unpause jellyfin >/dev/null 2>&1
            mkdir -p "$WAKE_DIR"
            date +%s > "$WAKE_DIR/last-wake.ts"
            rm -f "$WAKE_DIR/idle-since.ts"
            ;;

        *)
            error "Jellyfin is not running. Start it from Server > Start."
            return 1
            ;;

    esac

    # Just started or woken up: give it time to answer.
    if ! curl -fsS --max-time 2 "http://127.0.0.1:$(jellyfin_api_port)/health" >/dev/null 2>&1; then
        info "Waiting for Jellyfin to answer..."
        if ! wait_for_jellyfin; then
            error "Jellyfin isn't answering on port $(jellyfin_api_port)."
            info "Look at Server > Logs; it may still be starting or have failed."
            return 1
        fi
    fi

    local code
    code="$(jf_api_status GET /System/Info)"

    case "$code" in
        200) return 0 ;;
        401|403)
            error "Jellyfin rejected the API key saved in the script."
            info "Create a new one in Dashboard → API Keys (any name) and paste it here."
            ;;
        *)
            error "Jellyfin answered with an error (HTTP ${code:-none}) to the API key check."
            info "If its first-run setup wizard isn't finished yet, finish it in the browser first."
            return 1
            ;;
    esac

    echo
    local api_key
    read -r -p "New Jellyfin API key (Enter to cancel): " api_key
    [[ -n "$api_key" ]] || return 1

    save_env_value "JELLYFIN_API_KEY" "$api_key"

    if [[ "$(jf_api_status GET /System/Info)" == "200" ]]; then
        success "API key accepted and saved."
        echo
        return 0
    fi

    error "That key was rejected too."
    return 1
}

jf_api_status() {
    # $1 = method, $2 = path. Prints only the HTTP status code.
    local key="${JELLYFIN_API_KEY_OVERRIDE:-}"
    [[ -n "$key" ]] || key="$(get_env_value JELLYFIN_API_KEY)"
    curl -sS -o /dev/null -w '%{http_code}' --max-time 30 -X "$1" \
        -H "Authorization: MediaBrowser Token=\"$key\"" \
        "http://127.0.0.1:$(jellyfin_api_port)$2" 2>/dev/null
}

container_to_host_path() {

    # /media/... inside the container -> the real folder on this machine.
    local path="$1" media
    media="$(get_media_path)"

    if [[ -n "$media" ]] && [[ "$path" == "/media" || "$path" == /media/* ]]; then
        echo "${media}${path#/media}"
    fi
}

print_library_folder() {

    # $1 = number or "-", $2 = folder as Jellyfin sees it.
    local n="$1" path="$2" host
    host="$(container_to_host_path "$path")"

    if [[ -z "$host" ]]; then
        echo -e "    $n  ${YELLOW}?${RESET} $path ${DIM}(outside the media disk)${RESET}"
    elif [[ -d "$host" ]]; then
        echo -e "    $n  ${GREEN}●${RESET} $path"
    else
        echo -e "    $n  ${RED}✗${RESET} $path ${RED}(missing)${RESET}"
    fi
}

library_list_raw() {
    # One line per library: name <TAB> type <TAB> folders joined by "|".
    jf_api GET /Library/VirtualFolders 2>/dev/null |
        jq -r '.[] | [.Name, (.CollectionType // "mixed"), ((.Locations // []) | join("|"))] | @tsv'
}

library_locations() {
    # $1 = library name. Prints its folders, one per line.
    jf_api GET /Library/VirtualFolders 2>/dev/null |
        jq -r --arg n "$1" '.[] | select(.Name == $n) | (.Locations // [])[]'
}

pick_media_folder() {

    # Lets the user pick a folder on the media disk. Leaves its path as
    # Jellyfin sees it (/media/...) in PICKED_FOLDER.

    PICKED_FOLDER=""

    local media
    media="$(get_media_path)"

    if [[ -z "$media" ]] || [[ ! -d "$media" ]]; then
        error "The media disk is not set up or not mounted. Use Media first."
        return 1
    fi

    local -a dirs
    mapfile -t dirs < <(
        find "$media" -mindepth 1 -maxdepth 2 -type d -not -name '.*' -not -path '*/.*' \
            -printf '%P\n' 2>/dev/null | sort
    )

    echo
    echo "Folders on the media disk ($media):"
    echo

    local i=1 d
    for d in "${dirs[@]}"; do
        echo "  $i  $d"
        i=$((i + 1))
    done

    [[ ${#dirs[@]} -eq 0 ]] && info "(no folders found)"

    echo
    echo "  t  The whole media disk"
    echo "  m  Type a path (relative to $media)"
    echo
    echo "  0  Back"
    echo

    local choice rel
    read -r -p "Select: " choice || exit 0

    case "$choice" in
        0) return 1 ;;
        t|T) rel="" ;;
        m|M)
            read -r -p "Path inside $media: " rel
            rel="${rel#/}"
            rel="${rel%/}"
            ;;
        *)
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#dirs[@]} )); then
                rel="${dirs[$((choice - 1))]}"
            else
                error "Invalid selection."
                return 1
            fi
            ;;
    esac

    if [[ "$rel" == *".."* ]] || [[ ! -d "$media/$rel" ]]; then
        error "Folder not found: $media/$rel"
        return 1
    fi

    PICKED_FOLDER="/media${rel:+/$rel}"
    return 0
}

library_add_folder() {

    # $1 = library, $2 = folder (/media/...)
    jf_api POST "/Library/VirtualFolders/Paths?refreshLibrary=false" \
        "$(jq -cn --arg n "$1" --arg p "$2" '{Name: $n, PathInfo: {Path: $p}}')" >/dev/null 2>&1
}

library_remove_folder() {

    # $1 = library, $2 = folder (/media/...)
    jf_api DELETE "/Library/VirtualFolders/Paths?name=$(urlencode "$1")&path=$(urlencode "$2")&refreshLibrary=false" >/dev/null 2>&1
}

library_edit() {

    # $1 = library name, $2 = content type
    local name="$1" type="$2" changed=0 choice

    while true; do

        header "Jellyfin Media"

        echo "Library: $name ($type)"
        echo "────────────────────────────────────────"
        echo

        local -a folders
        mapfile -t folders < <(library_locations "$name")

        if [[ ${#folders[@]} -eq 0 ]]; then
            warning "This library has no folders."
        else
            echo "  Folders"
            local i=1 f
            for f in "${folders[@]}"; do
                print_library_folder "$i" "$f"
                i=$((i + 1))
            done
        fi

        echo
        echo "  a  Add a folder"
        echo "  c  Change a folder (replace it with another one)"
        echo "  r  Remove a folder"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            a|A)
                if pick_media_folder; then

                    if printf '%s\n' "${folders[@]}" | grep -qxF "$PICKED_FOLDER"; then
                        warning "That folder is already in this library."
                    elif library_add_folder "$name" "$PICKED_FOLDER"; then
                        success "Added: $PICKED_FOLDER"
                        changed=1
                    else
                        error "Jellyfin refused to add $PICKED_FOLDER."
                    fi

                fi
                pause
                ;;

            c|C|r|R)
                if [[ ${#folders[@]} -eq 0 ]]; then
                    warning "There are no folders to change or remove."
                    pause
                    continue
                fi

                local n old
                read -r -p "Folder number: " n

                if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#folders[@]} )); then
                    error "Invalid selection."
                    pause
                    continue
                fi

                old="${folders[$((n - 1))]}"

                if [[ "$choice" == [cC] ]]; then

                    if pick_media_folder; then

                        # Add the new folder first, so the library is never left empty.
                        if [[ "$PICKED_FOLDER" == "$old" ]]; then
                            warning "That's the same folder."
                        elif ! library_add_folder "$name" "$PICKED_FOLDER"; then
                            error "Jellyfin refused to add $PICKED_FOLDER."
                        elif ! library_remove_folder "$name" "$old"; then
                            error "Added $PICKED_FOLDER, but could not remove $old."
                            changed=1
                        else
                            success "Changed: $old → $PICKED_FOLDER"
                            changed=1
                        fi

                    fi

                else

                    if [[ ${#folders[@]} -eq 1 ]]; then
                        warning "It's the only folder: the library will be left empty."
                    fi

                    if confirm "Remove $old from $name? (the files themselves are not touched)"; then
                        if library_remove_folder "$name" "$old"; then
                            success "Removed: $old"
                            changed=1
                        else
                            error "Jellyfin refused to remove $old."
                        fi
                    fi

                fi
                pause
                ;;

            0)
                if [[ "$changed" -eq 1 ]]; then
                    echo
                    info "Jellyfin finds what's in the new folders on the next library scan."
                    if confirm "Scan all libraries now?"; then
                        if jf_api POST /Library/Refresh >/dev/null 2>&1; then
                            success "Scan started (Dashboard shows its progress)."
                        else
                            error "Could not start the scan."
                        fi
                        pause
                    fi
                fi
                return
                ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

refresh_artwork_run() {

    # Asks Jellyfin to download the artwork of every library again
    # (posters, fanart, logos). Needs the API ready. Jellyfin does it in
    # the background. Actor photos are a separate step (refresh_actors_run).
    local -a libs
    local line name id count=0

    mapfile -t libs < <(jf_api GET /Library/VirtualFolders 2>/dev/null |
        jq -r '.[] | select(.ItemId != null) | [.Name, .ItemId] | @tsv')

    if [[ ${#libs[@]} -eq 0 ]]; then
        warning "No libraries found."
        return 1
    fi

    for line in "${libs[@]}"; do
        name="${line%%$'\t'*}"
        id="${line#*$'\t'}"
        if jf_api POST "/Items/$id/Refresh?Recursive=true&MetadataRefreshMode=FullRefresh&ImageRefreshMode=FullRefresh&ReplaceAllMetadata=false&ReplaceAllImages=true&RegenerateTrickplay=false" >/dev/null 2>&1; then
            success "Artwork refresh started: $name"
            count=$((count + 1))
        else
            error "Could not start the refresh of: $name"
        fi
    done

    [[ "$count" -gt 0 ]] || return 1

    echo
    info "Jellyfin downloads it in the background; covers show up as it goes"
    info "(Dashboard → Scheduled tasks shows the progress)."
    return 0
}

refresh_actors_run() {
    # The people task, plus one refresh per actor whose photo file is gone
    # (Jellyfin doesn't download those again on its own). Needs the API.
    local task
    task="$(jf_api GET /ScheduledTasks 2>/dev/null |
        jq -r '.[] | select(.Key == "RefreshPeople" or .Name == "Refresh People") | .Id' | head -n1)"
    if [[ -n "$task" ]] && jf_api POST "/ScheduledTasks/Running/$task" >/dev/null 2>&1; then
        success "\"Refresh People\" task started."
    fi

    refresh_missing_people_images
}

refresh_missing_people_images() {

    # The database still lists photos that are no longer on disk (e.g.
    # after restoring a backup without artwork), and Jellyfin never fetches
    # those again. Ask for each actor's photo; where Jellyfin can't serve
    # it, queue a refresh that replaces it. Only the broken ones, so it can
    # be run again safely.
    local -a people
    local line id total checked=0 queued=0 port key

    mapfile -t people < <(jf_api GET "/Persons?enableImages=true&enableImageTypes=Primary" 2>/dev/null |
        jq -r '.Items[]? | select(.ImageTags.Primary != null) | [.Id, .Name] | @tsv')

    total=${#people[@]}
    [[ "$total" -gt 0 ]] || return 0

    port="$(jellyfin_api_port)"
    key="$(get_env_value JELLYFIN_API_KEY)"

    info "Checking the photos of $total actors..."

    for line in "${people[@]}"; do
        id="${line%%$'\t'*}"
        checked=$((checked + 1))

        if ! curl -fsS -o /dev/null --max-time 15 \
                -H "Authorization: MediaBrowser Token=\"$key\"" \
                "http://127.0.0.1:$port/Items/$id/Images/Primary?maxWidth=1" 2>/dev/null; then
            jf_api POST "/Items/$id/Refresh?MetadataRefreshMode=FullRefresh&ImageRefreshMode=FullRefresh&ReplaceAllImages=true&ReplaceAllMetadata=false" \
                >/dev/null 2>&1 && queued=$((queued + 1))
        fi

        if [[ -t 1 ]] && (( checked % 25 == 0 || checked == total )); then
            printf '\r    %d/%d checked, %d missing' "$checked" "$total" "$queued"
        fi
    done
    [[ -t 1 ]] && echo

    if [[ "$queued" -gt 0 ]]; then
        success "Missing actor photos queued: $queued."
        info "Jellyfin downloads them one by one; with many actors it can take hours."
        info "If Jellyfin restarts before it ends, run this again: it only redoes the missing ones."
    else
        success "All actor photos are in place."
    fi
}

media_refresh_artwork() {

    header "Jellyfin Media"

    echo "Refresh images › Posters and fanart"
    echo "────────────────────────────────────────"
    echo

    info "Downloads posters, fanart and logos again for every library"
    info "(e.g. after restoring a backup without artwork)."
    echo

    if jellyfin_api_ready; then
        refresh_artwork_run
    fi

    pause
}

media_refresh_menu() {

    local choice

    while true; do

        header "Jellyfin Media"

        echo "Refresh images"
        echo "────────────────────────────────────────"
        echo
        echo "  1  Posters and fanart"
        echo "  2  Actor photos (slow)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) media_refresh_artwork ;;
            2) media_refresh_actors ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

media_refresh_actors() {

    header "Jellyfin Media"

    echo "Refresh images › Actor photos"
    echo "────────────────────────────────────────"
    echo

    info "Checks every actor's photo and downloads the missing ones again."
    info "Checking takes a few minutes; Jellyfin then downloads them in the"
    info "background, which can take hours with many actors."
    echo

    if jellyfin_api_ready; then
        refresh_actors_run
    fi

    pause
}

offer_artwork_refresh() {

    # After a restore from a backup without artwork, once Jellyfin runs.
    [[ "${RESTORE_NO_ARTWORK:-0}" -eq 1 ]] || return 0
    RESTORE_NO_ARTWORK=0

    echo
    local art actors
    read -r -p "This backup has no artwork. Download posters and fanart again now? [Y/n]: " art || return 0
    read -r -p "And the missing actor photos (can take hours)? [Y/n]: " actors || return 0

    if [[ "$art" =~ ^[Nn]$ && "$actors" =~ ^[Nn]$ ]]; then
        info "Later: Media > Refresh images."
        return 0
    fi

    echo
    info "Waiting for Jellyfin to start..."
    wait_for_jellyfin || { error "Jellyfin isn't answering yet. Later: Media > Refresh images."; return 0; }

    jellyfin_api_ready || return 0
    [[ "$art" =~ ^[Nn]$ ]] || refresh_artwork_run
    echo
    [[ "$actors" =~ ^[Nn]$ ]] || refresh_actors_run
    return 0
}

media_libraries() {

    header "Jellyfin Media"

    echo "Libraries"
    echo "────────────────────────────────────────"
    echo

    libraries_ready || { pause; return; }

    local choice

    while true; do

        header "Jellyfin Media"

        echo "Libraries"
        echo "────────────────────────────────────────"
        echo

        local -a libs
        mapfile -t libs < <(library_list_raw)

        if [[ ${#libs[@]} -eq 0 ]]; then
            warning "Jellyfin has no libraries yet (create them in Dashboard → Libraries)."
            pause
            return
        fi

        local i=1 line name type locs missing=0 f host
        for line in "${libs[@]}"; do

            IFS=$'\t' read -r name type locs <<< "$line"

            echo "  $i  $name ($type)"

            if [[ -z "$locs" ]]; then
                echo -e "       ${YELLOW}no folders${RESET}"
            else
                while IFS= read -r f; do
                    print_library_folder "  " "$f"
                    host="$(container_to_host_path "$f")"
                    [[ -n "$host" && ! -d "$host" ]] && missing=$((missing + 1))
                done < <(tr '|' '\n' <<< "$locs")
            fi

            i=$((i + 1))

        done

        echo

        if (( missing > 0 )); then
            warning "$missing folder(s) don't exist on this disk -- pick the library to change them."
            echo
        fi

        echo "  s  Scan all libraries"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select a library: " choice || exit 0

        if [[ "$choice" == "0" ]]; then
            return
        elif [[ "$choice" == [sS] ]]; then
            if jf_api POST /Library/Refresh >/dev/null 2>&1; then
                success "Scan started (Dashboard shows its progress)."
            else
                error "Could not start the scan."
            fi
            pause
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#libs[@]} )); then
            IFS=$'\t' read -r name type locs <<< "${libs[$((choice - 1))]}"
            library_edit "$name" "$type"
        else
            error "Invalid selection."
            sleep 1
        fi

    done
}

# ============================================================
# Interactive menu
# ============================================================

media_menu() {

    while true; do

        header "Jellyfin Media"

        print_media_status

        echo
        echo "  1  Select partition (auto-mount via /etc/fstab)"
        echo "  2  Use an existing path"
        echo
        echo "  3  Libraries (folders of each library)"
        echo "  4  Refresh images"
        echo
        echo "  5  Status"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) media_select_partition ;;
            2) media_set_path ;;
            3) media_libraries ;;
            4) media_refresh_menu ;;
            5) media_storage_status ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

media_usage() {
    echo "Usage: $(basename "$0") media [select|path|libraries|artwork|actors|status]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  select         pick a partition and mount it automatically (/etc/fstab, by UUID)"
    echo "  path           use a directory that is already mounted"
    echo "  libraries      change the folders of each library (keeps the rest of its settings)"
    echo "  artwork        download posters and fanart again"
    echo "  actors         download the missing actor photos again"
    echo "  status         show the media storage and mounted filesystems"
}

media_dispatch() {

    case "${1:-menu}" in
        menu)   media_menu ;;
        select) media_select_partition ;;
        path)   media_set_path ;;
        libraries) media_libraries ;;
        artwork) media_refresh_artwork ;;
        actors) media_refresh_actors ;;
        status) media_storage_status ;;
        remount) media_remount_run ;;      # internal: run by the udev-started service
        -h|--help) media_usage ;;
        *)
            error "Unknown command: $1"
            echo
            media_usage
            exit 1
            ;;
    esac
}

# ============================================================
# Hardware Acceleration
# ============================================================

get_hwaccel() {

    if [[ -f "$ENV_FILE" ]]; then

        grep '^HW_ACCEL=' "$ENV_FILE" |
            head -n 1 |
            cut -d '=' -f2-

    fi
}

save_hwaccel() {
    save_env_value "HW_ACCEL" "$1"
}

get_render_node() {

    local node

    for node in /dev/dri/renderD1* /dev/dri/card*; do
        [[ -e "$node" ]] && echo "$node" && return 0
    done

    return 1
}

get_gpu_vendor_id() {

    # Reads the PCI vendor ID behind a /dev/dri node (e.g. 0x8086 = Intel,
    # 0x1002/0x1022 = AMD, 0x10de = NVIDIA). This is what actually tells GPUs
    # apart; the mere presence of /dev/dri does not.
    local node="$1"
    local name
    local vendor_file

    [[ -z "$node" ]] && return 1

    name="$(basename "$node")"
    vendor_file="/sys/class/drm/$name/device/vendor"

    if [[ -r "$vendor_file" ]]; then
        cat "$vendor_file" 2>/dev/null
        return 0
    fi

    return 1
}

list_render_gpus() {

    # One line per GPU render node: /dev/dri/renderDxxx|vendor-id
    local node
    for node in /dev/dri/renderD*; do
        [[ -e "$node" ]] || continue
        echo "$node|$(get_gpu_vendor_id "$node")"
    done
}

hwaccel_vendor_match() {
    # $1 = hwaccel mode, $2 = vendor id
    case "$1" in
        qsv)   [[ "$2" == "0x8086" ]] ;;
        vaapi) [[ "$2" == "0x1002" || "$2" == "0x1022" ]] ;;
        *)     return 1 ;;
    esac
}

gpu_model_name() {

    # Best-effort human name for a render node, via its PCI slot.
    local slot
    slot="$(basename "$(readlink -f "/sys/class/drm/$(basename "$1")/device")" 2>/dev/null)"

    if command -v lspci >/dev/null 2>&1 && [[ -n "$slot" ]]; then
        lspci -s "$slot" 2>/dev/null | cut -d: -f3- | sed 's/^ *//'
    fi
}

check_intel_gpu() {
    list_render_gpus | grep -q '|0x8086$'
}

check_amd_gpu() {
    list_render_gpus | grep -qE '\|0x(1002|1022)$'
}

hw_device() {

    # The render node used for QSV/VA-API: the one picked in Configure,
    # else the first GPU of the configured vendor, else the first one.
    local saved mode line node vendor
    saved="$(get_env_value HW_DEVICE)"

    if [[ -n "$saved" ]] && [[ -e "$saved" ]]; then
        echo "$saved"
        return 0
    fi

    mode="$(get_hwaccel)"

    while IFS= read -r line; do
        node="${line%%|*}"
        vendor="${line##*|}"
        if hwaccel_vendor_match "$mode" "$vendor"; then
            echo "$node"
            return 0
        fi
    done < <(list_render_gpus)

    get_render_node
}

select_hw_device() {

    # $1 = qsv|vaapi. With more than one matching GPU, asks which one.
    local mode="$1" line node vendor
    local -a nodes=()

    while IFS= read -r line; do
        node="${line%%|*}"
        vendor="${line##*|}"
        hwaccel_vendor_match "$mode" "$vendor" && nodes+=("$node")
    done < <(list_render_gpus)

    if [[ ${#nodes[@]} -le 1 ]]; then
        save_env_value "HW_DEVICE" "${nodes[0]:-}"
        return 0
    fi

    echo
    info "More than one $(hwaccel_label "$mode") GPU found:"
    echo

    local i=1 name
    for node in "${nodes[@]}"; do
        name="$(gpu_model_name "$node")"
        echo "  $i  $node${name:+  ($name)}"
        i=$((i + 1))
    done

    echo

    local choice
    read -r -p "Which one should Jellyfin use? [1]: " choice
    choice="${choice:-1}"

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#nodes[@]} )); then
        error "Invalid selection."
        return 1
    fi

    save_env_value "HW_DEVICE" "${nodes[$((choice - 1))]}"
    success "Using ${nodes[$((choice - 1))]}"
    return 0
}

check_nvidia_gpu() {

    command -v nvidia-smi >/dev/null 2>&1 &&
    nvidia-smi >/dev/null 2>&1
}

get_render_group_gid() {

    # The container needs to belong to whichever host group owns the render
    # node, or it gets "Permission denied" against /dev/dri and Jellyfin
    # silently falls back to software (libx264) transcoding.
    local node="$1"
    local gid

    if [[ -n "$node" ]] && [[ -e "$node" ]]; then

        gid="$(stat -c '%g' "$node" 2>/dev/null)"

        if [[ -n "$gid" ]] && [[ "$gid" != "0" ]]; then
            echo "$gid"
            return 0
        fi

    fi

    gid="$(getent group render 2>/dev/null | cut -d: -f3)"
    [[ -n "$gid" ]] && echo "$gid" && return 0

    gid="$(getent group video 2>/dev/null | cut -d: -f3)"
    [[ -n "$gid" ]] && echo "$gid" && return 0

    return 1
}

detect_hwaccel() {

    # Best-effort automatic pick, in priority order.
    if check_nvidia_gpu; then
        echo "nvidia"
    elif check_intel_gpu; then
        echo "qsv"
    elif check_amd_gpu; then
        echo "vaapi"
    else
        echo "none"
    fi
}

hardware_acceleration_status() {

    echo
    echo "Hardware detection:"
    echo

    local node
    node="$(get_render_node)"

    if [[ -n "$node" ]]; then

        if check_intel_gpu; then
            success "Intel GPU detected ($node) → Quick Sync (QSV)."
        elif check_amd_gpu; then
            success "AMD GPU detected ($node) → VA-API."
        else
            warning "GPU device found ($node) but vendor could not be identified."
        fi

    else

        warning "No /dev/dri GPU device detected."

    fi

    if check_nvidia_gpu; then

        success "NVIDIA GPU detected."

        nvidia-smi \
            --query-gpu=name,driver_version \
            --format=csv,noheader \
            2>/dev/null || true

    else

        info "NVIDIA GPU not detected."

    fi

    echo

    if [[ -n "$node" ]]; then

        info "Available DRM devices:"
        ls -l /dev/dri 2>/dev/null

        local gid
        gid="$(get_render_group_gid "$node")"

        if [[ -n "$gid" ]]; then
            info "Render group GID on host: $gid (needed inside the container too)."
        else
            warning "Could not determine the render/video group GID."
        fi

    fi

    echo
}

create_hardware_compose_override() {

    local hwaccel="$1"
    local override="$JELLYFIN_DIR/docker-compose.override.yml"

    rm -f "$override"

    create_hardware_compose_override_body "$hwaccel" || return 1

    # SELinux (Fedora): without this the container can't read its bind
    # mounts (config/, the media disk) or use the GPU. Only affects this
    # container's labels, not the rest of the system.
    if selinux_active; then
        if [[ ! -f "$override" ]]; then
            printf 'services:\n\n  jellyfin:\n' > "$override"
        fi
        printf '    security_opt:\n      - label=disable\n' >> "$override"
    fi

    return 0
}

create_hardware_compose_override_body() {

    local hwaccel="$1"
    local override="$JELLYFIN_DIR/docker-compose.override.yml"

    case "$hwaccel" in

        none)

            success "Hardware acceleration disabled."
            ;;

        qsv|vaapi)

            if [[ ! -d /dev/dri ]]; then

                error "No /dev/dri device found."
                warning "Hardware transcoding requires a supported GPU and /dev/dri."
                return 1

            fi

            local node gid
            node="$(hw_device)"
            gid="$(get_render_group_gid "$node")"

            {
                echo "services:"
                echo
                echo "  jellyfin:"
                echo "    devices:"
                echo "      - /dev/dri:/dev/dri"

                # Jellyfin runs as a normal user: it needs the group that
                # owns the render node (and "video", which owns card0).
                local video_gid
                video_gid="$(getent group video 2>/dev/null | cut -d: -f3)"

                if [[ -n "$gid" || -n "$video_gid" ]]; then
                    echo "    group_add:"
                    [[ -n "$gid" ]] && echo "      - \"$gid\""
                    [[ -n "$video_gid" && "$video_gid" != "$gid" ]] && echo "      - \"$video_gid\""
                fi
            } > "$override"

            if [[ -z "$gid" ]]; then
                warning "Could not detect the render group GID automatically."
                warning "If transcoding fails with a permission error, add it manually"
                warning "to $override (group_add, GID from: getent group render)."
            fi

            if [[ "$hwaccel" == "qsv" ]]; then
                success "Intel Quick Sync (QSV) device + group configured."
            else
                success "AMD VA-API device + group configured."
            fi

            info "Then Hardware > Apply to Jellyfin sets up transcoding inside Jellyfin"
            info "for this GPU (method, codecs, encoders, tone mapping)."
            ;;

        nvidia)

            if ! check_nvidia_gpu; then

                error "nvidia-smi was not found."
                warning "Install the NVIDIA driver and NVIDIA Container Toolkit first."
                return 1

            fi

            cat > "$override" << 'EOF'
services:

  jellyfin:
    gpus: all
EOF

            success "NVIDIA GPU configured."
            ;;

        *)

            error "Unknown hardware acceleration mode."
            return 1
            ;;

    esac

    return 0
}

configure_hardware_acceleration() {

    header "Jellyfin Hardware"

    echo "Hardware Acceleration"
    echo "────────────────────────────────────────"
    echo

    local current

    current="$(get_hwaccel)"

    if [[ -z "$current" ]]; then
        current="none"
    fi

    echo "Current:"
    echo

    case "$current" in

        qsv)
            echo -e "  ${GREEN}Intel Quick Sync${RESET}"
            ;;

        vaapi)
            echo -e "  ${GREEN}AMD VA-API${RESET}"
            ;;

        nvidia)
            echo -e "  ${GREEN}NVIDIA NVENC/NVDEC${RESET}"
            ;;

        *)
            echo -e "  ${DIM}Disabled${RESET}"
            ;;

    esac

    echo

    hardware_acceleration_status

    echo
    local suggested
    suggested="$(detect_hwaccel)"

    echo "Select hardware acceleration:"
    echo
    echo "  1  Disabled"
    echo "  2  Intel Quick Sync"
    echo "  3  AMD VA-API"
    echo "  4  NVIDIA NVENC/NVDEC"
    echo -e "  5  Auto-detect ${DIM}(suggested: $suggested)${RESET}"
    echo "  0  Back"
    echo

    local choice

    read -r -p "Select: " choice || exit 0

    case "$choice" in

        1)

            save_hwaccel "none"
            create_hardware_compose_override "none"

            ;;

        2)

            if select_hw_device "qsv" && create_hardware_compose_override "qsv"; then
                save_hwaccel "qsv"
            fi

            ;;

        3)

            if select_hw_device "vaapi" && create_hardware_compose_override "vaapi"; then
                save_hwaccel "vaapi"
            fi

            ;;

        4)

            if create_hardware_compose_override "nvidia"; then
                save_hwaccel "nvidia"
            fi

            ;;

        5)

            info "Auto-detected: $suggested"

            if [[ "$suggested" == "qsv" || "$suggested" == "vaapi" ]]; then
                select_hw_device "$suggested" || { pause; return; }
            fi

            if create_hardware_compose_override "$suggested"; then
                save_hwaccel "$suggested"
            fi

            ;;

        0)
            return
            ;;

        *)

            error "Invalid selection."

            ;;

    esac

    echo

    if [[ "$choice" =~ ^[1-5]$ ]] && container_exists; then

        info "Jellyfin must be recreated for the change to take effect."

        if confirm "Recreate Jellyfin now?" && recreate_container; then

            echo

            if [[ "$(get_hwaccel)" != "none" ]] &&
               confirm "Also set up transcoding inside Jellyfin for this GPU now?"; then
                info "Waiting for Jellyfin to start..."
                wait_for_jellyfin
                hw_apply_to_jellyfin
                return
            fi

        fi

    fi

    pause
}

# ============================================================
# Apply to Jellyfin: transcoding settings for this GPU
#
# Asks the GPU itself what it can do -- vainfo (Intel/AMD) or the
# CUDA compute capability (NVIDIA) -- and writes the matching
# settings into Jellyfin's encoding configuration through its API:
# method, device, decode codecs, hardware/low-power encoding and
# tone mapping. Everything else in that configuration is kept.
# ============================================================

intel_huc_state() {
    # ok | fail | unknown -- the HuC firmware Low-Power encoding needs.
    local fw
    # Never prompts: a cached sudo, or a readable kernel log, or "unknown"
    # (which leaves Low-Power on; only a clear failure turns it off).
    fw="$({ sudo -n dmesg 2>/dev/null || dmesg 2>/dev/null; } | grep -i 'huc' | tail -n 3)"

    if grep -qiE 'fail|error' <<< "$fw"; then
        echo "fail"
    elif grep -qiE 'authenticated|loaded|running' <<< "$fw"; then
        echo "ok"
    else
        echo "unknown"
    fi
}

vainfo_has() {
    # $1 = profile regex, $2 = entrypoint regex. Reads VAINFO_OUT.
    grep -qE "VAProfile($1)[[:space:]]*:[[:space:]]*VAEntrypoint($2)([[:space:]]|$)" <<< "$VAINFO_OUT"
}

hw_probe() {

    # $1 = mode (qsv|vaapi|nvidia), $2 = render node.
    # Sets HWP_DECODE (array), HWP_HEVC10, HWP_VP910, HWP_ENC, HWP_LP_H264,
    # HWP_LP_HEVC, HWP_TONEMAP, HWP_VPP and HWP_NOTES.

    local mode="$1" node="$2"

    HWP_DECODE=()
    HWP_HEVC10=false HWP_VP910=false HWP_ENC=false
    HWP_LP_H264=false HWP_LP_HEVC=false HWP_TONEMAP=false HWP_VPP=false
    HWP_NOTES=()

    if [[ "$mode" == "nvidia" ]]; then

        local cc
        cc="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')"

        if ! [[ "$cc" =~ ^[0-9]+\.[0-9]+$ ]]; then
            error "Could not read the NVIDIA GPU generation (nvidia-smi)."
            return 1
        fi

        local cc10=$(( ${cc%%.*} * 10 + ${cc#*.} ))

        HWP_DECODE=(h264 hevc mpeg2video vc1)
        (( cc10 >= 60 )) && { HWP_DECODE+=(vp9); HWP_HEVC10=true; HWP_VP910=true; }
        (( cc10 >= 86 )) && HWP_DECODE+=(av1)
        HWP_ENC=true
        HWP_TONEMAP=true
        HWP_NOTES+=("NVIDIA codecs chosen from the GPU generation (compute capability $cc).")
        return 0

    fi

    VAINFO_OUT="$(docker exec jellyfin /usr/lib/jellyfin-ffmpeg/vainfo --display drm --device "$node" 2>/dev/null)"

    if ! grep -q 'VAProfile' <<< "$VAINFO_OUT"; then
        error "The GPU didn't answer inside the container (vainfo on $node)."
        info "Run Hardware > Diagnostics to see why."
        return 1
    fi

    vainfo_has 'H264(Main|High|ConstrainedBaseline)' 'VLD' && HWP_DECODE+=(h264)
    vainfo_has 'HEVCMain' 'VLD' && HWP_DECODE+=(hevc)
    vainfo_has 'HEVCMain10' 'VLD' && HWP_HEVC10=true
    vainfo_has 'VP9Profile0' 'VLD' && HWP_DECODE+=(vp9)
    vainfo_has 'VP9Profile2' 'VLD' && HWP_VP910=true
    vainfo_has 'AV1Profile0' 'VLD' && HWP_DECODE+=(av1)
    vainfo_has 'MPEG2(Main|Simple)' 'VLD' && HWP_DECODE+=(mpeg2video)
    vainfo_has 'VC1(Advanced|Main|Simple)' 'VLD' && HWP_DECODE+=(vc1)
    vainfo_has 'VP8Version0_3' 'VLD' && HWP_DECODE+=(vp8)

    local full_h264=false lp_h264=false lp_hevc=false
    vainfo_has 'H264(Main|High)' 'EncSlice' && full_h264=true
    vainfo_has 'H264(Main|High)' 'EncSliceLP' && lp_h264=true
    vainfo_has 'HEVCMain' 'EncSliceLP' && lp_hevc=true

    if [[ "$mode" == "qsv" ]] && { $lp_h264 || $lp_hevc; }; then

        if [[ "$(intel_huc_state)" == "fail" ]]; then
            lp_h264=false
            lp_hevc=false
            HWP_NOTES+=("HuC firmware failed to load: Low-Power encoding left off.")
        else
            HWP_LP_H264=$lp_h264
            HWP_LP_HEVC=$lp_hevc
        fi

    fi

    if $full_h264 || $HWP_LP_H264; then
        HWP_ENC=true
    else
        HWP_NOTES+=("No usable hardware H.264 encoder: encoding stays on the CPU.")
    fi

    # Tone mapping (HDR -> SDR) through OpenCL, only if it really works here.
    if docker exec jellyfin /usr/lib/jellyfin-ffmpeg/ffmpeg -v error \
         -init_hw_device "vaapi=va:$node" -init_hw_device opencl=ocl@va \
         -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1; then
        HWP_TONEMAP=true
    else
        HWP_NOTES+=("OpenCL isn't available for this GPU: HDR tone mapping left off.")
    fi

    # Intel's fixed-function VPP tone mapping (lower power) exists on
    # Gen 12+ (Tiger Lake and newer), the same GPUs that decode AV1.
    if [[ "$mode" == "qsv" ]] && vainfo_has 'AV1Profile0' 'VLD'; then
        HWP_VPP=true
    fi

    return 0
}

codec_label() {
    case "$1" in
        h264) echo "H.264" ;; hevc) echo "HEVC" ;; vp9) echo "VP9" ;; av1) echo "AV1" ;;
        mpeg2video) echo "MPEG-2" ;; vc1) echo "VC-1" ;; vp8) echo "VP8" ;; *) echo "$1" ;;
    esac
}

hw_apply_to_jellyfin() {

    header "Jellyfin Hardware"

    echo "Apply to Jellyfin"
    echo "────────────────────────────────────────"
    echo

    jellyfin_api_ready || { pause; return 1; }

    local mode node jf_type
    mode="$(get_hwaccel)"
    mode="${mode:-none}"

    # A render node only means something for QSV / VA-API.
    node=""
    if [[ "$mode" == "qsv" || "$mode" == "vaapi" ]]; then
        node="$(hw_device)"
    fi

    case "$mode" in
        qsv)    jf_type="qsv" ;;
        vaapi)  jf_type="vaapi" ;;
        nvidia) jf_type="nvenc" ;;
        *)      jf_type="none" ;;
    esac

    local settings

    if [[ "$jf_type" == "none" ]]; then

        info "Hardware acceleration is disabled in Hardware > Configure:"
        info "Jellyfin will be set to transcode with the CPU."
        settings='{"HardwareAccelerationType":"none"}'

    else

        # The Intel firmware check reads the kernel log.
        if [[ "$mode" == "qsv" ]]; then
            ensure_sudo_cached "Reading the kernel log (GPU firmware)" || { pause; return 1; }
        fi

        info "Asking the GPU what it supports..."
        hw_probe "$mode" "$node" || { pause; return 1; }

        local decode_list="" c
        for c in "${HWP_DECODE[@]}"; do
            decode_list+="$(codec_label "$c")"
            [[ "$c" == "hevc" ]] && $HWP_HEVC10 && decode_list+=" (+10-bit)"
            [[ "$c" == "vp9" ]] && $HWP_VP910 && decode_list+=" (+10-bit)"
            decode_list+=", "
        done
        decode_list="${decode_list%, }"

        local enc_label="CPU (no hardware encoder)"
        if $HWP_ENC; then
            enc_label="hardware"
            if $HWP_LP_H264 || $HWP_LP_HEVC; then
                enc_label+=" (Intel Low-Power)"
            fi
        fi

        local tm_label="off"
        if $HWP_TONEMAP && $HWP_VPP; then
            tm_label="VPP + OpenCL"
        elif $HWP_TONEMAP; then
            tm_label="on"
        fi

        echo
        info "Method       : $(hwaccel_label "$mode")${node:+ on $node}"
        info "Decoding     : ${decode_list:-none}"
        info "Encoding     : $enc_label"
        info "Tone mapping : $tm_label"

        local note
        for note in "${HWP_NOTES[@]}"; do
            warning "$note"
        done

        settings="$(jq -cn \
            --arg type "$jf_type" \
            --arg dev "${node:-}" \
            --argjson codecs "$(printf '%s\n' "${HWP_DECODE[@]}" | jq -R . | jq -cs 'map(select(length > 0))')" \
            --argjson hevc10 "$HWP_HEVC10" --argjson vp910 "$HWP_VP910" \
            --argjson enc "$HWP_ENC" \
            --argjson lp264 "$HWP_LP_H264" --argjson lphevc "$HWP_LP_HEVC" \
            --argjson tm "$HWP_TONEMAP" --argjson vpp "$HWP_VPP" \
            '{
                HardwareAccelerationType: $type,
                HardwareDecodingCodecs: $codecs,
                EnableDecodingColorDepth10Hevc: $hevc10,
                EnableDecodingColorDepth10Vp9: $vp910,
                EnableHardwareEncoding: $enc,
                EnableIntelLowPowerH264HwEncoder: $lp264,
                EnableIntelLowPowerHevcHwEncoder: $lphevc,
                EnableTonemapping: $tm,
                EnableVppTonemapping: $vpp,
                PreferSystemNativeHwDecoder: true
             } + (if $dev != "" then {VaapiDevice: $dev} else {} end)')"

    fi

    echo
    info "Only these transcoding settings change; everything else in Jellyfin stays."
    echo

    if ! confirm "Apply these settings to Jellyfin?"; then
        return 0
    fi

    local current updated
    if ! current="$(jf_api GET /System/Configuration/encoding 2>/dev/null)" || [[ -z "$current" ]]; then
        error "Could not read Jellyfin's transcoding settings."
        pause
        return 1
    fi

    updated="$(jq -c --argjson s "$settings" '. + $s' <<< "$current")"

    if ! jf_api POST /System/Configuration/encoding "$updated" >/dev/null 2>&1; then
        error "Jellyfin refused the new settings."
        pause
        return 1
    fi

    # Read it back: the setting must really be there.
    if [[ "$(jf_api GET /System/Configuration/encoding 2>/dev/null | jq -r '.HardwareAccelerationType')" == "$jf_type" ]]; then
        if [[ "$jf_type" == "none" ]]; then
            success "Jellyfin set to transcode with the CPU."
        else
            success "Transcoding set up in Jellyfin for this GPU."
            info "Check it while something transcodes: sudo intel_gpu_top (Intel) / nvidia-smi."
        fi
        info "Applies to the next playback -- no restart needed."
    else
        error "Jellyfin accepted the request but the setting didn't change."
    fi

    pause
}

# ============================================================
# Hardware Acceleration Diagnostics
# ============================================================

diagnose_hardware_acceleration() {

    header "Jellyfin Hardware"

    echo "Hardware Acceleration Diagnostics"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    local node gid
    node="$(get_render_node)"

    if [[ -z "$node" ]]; then
        error "No /dev/dri device on the host. Hardware transcoding is impossible."
        pause
        return
    fi

    success "Host render device: $node"
    ls -l /dev/dri 2>/dev/null
    echo

    gid="$(get_render_group_gid "$node")"
    [[ -n "$gid" ]] && info "Expected render/video group GID: $gid"

    if check_intel_gpu && ensure_sudo_cached "Reading the kernel log (GPU firmware)"; then

        # Low-power (VDEnc) encoding needs the HuC firmware, and on Meteor
        # Lake / Arc it's the only encoding mode there is.
        echo
        info "Intel GPU firmware (HuC, needed for Low-Power encoding):"

        local fw
        fw="$(sudo dmesg 2>/dev/null | grep -i 'huc' | tail -n 3)"

        if grep -qiE 'fail|error' <<< "$fw"; then
            echo "$fw" | sed 's/^/    /'
            error "HuC firmware failed to load: Low-Power encoding won't work."
            info "Update the Intel GPU firmware package and the kernel, then reboot."
        elif grep -qiE 'authenticated|loaded|running' <<< "$fw"; then
            success "HuC firmware loaded: enable both Intel Low-Power encoders in Jellyfin."
        else
            warning "No HuC messages found in the kernel log -- Low-Power encoding may not work."
            info "Install your distro's Intel GPU firmware (linux-firmware on Ubuntu,"
            info "Fedora and Arch; firmware-misc-nonfree or firmware-intel-graphics on"
            info "Debian), then reboot."
        fi

    fi

    case "$(container_state)" in

        running) ;;

        paused)
            warning "Jellyfin is asleep (AutoSleep). Open Jellyfin to wake it, then run this again."
            pause
            return
            ;;

        *)
            warning "Jellyfin container is not running, cannot check inside it."
            pause
            return
            ;;

    esac

    echo
    echo "Inside the container:"
    echo

    local diag
    diag="$(
        compose exec -T jellyfin sh -c '
            echo "---ACCESS---"
            if [ -r "$1" ] && [ -w "$1" ]; then echo ok; else echo denied; fi
            echo "---DRI---"
            ls -l /dev/dri 2>&1
            echo "---ID---"
            id 2>&1
        ' _ "$node" 2>&1
    )"

    local dri_block id_block ffmpeg_block

    dri_block="$(sed -n '/^---DRI---$/,/^---ID---$/p' <<< "$diag" | sed '1d;$d')"
    id_block="$(sed -n '/^---ID---$/,$p' <<< "$diag" | sed '1d')"
    ffmpeg_block="$(docker top jellyfin -eo pid,etime,args 2>/dev/null | grep -i '[f]fmpeg' || true)"

    local access
    access="$(sed -n '/^---ACCESS---$/{n;p;q}' <<< "$diag")"

    if grep -qi "permission denied\|no such file" <<< "$dri_block"; then

        error "The container CANNOT access /dev/dri (permission denied or not passed through)."
        echo "$dri_block"

    elif [[ "$access" != "ok" ]]; then

        echo "$dri_block"
        error "Jellyfin's user can't open $node inside the container."
        info "Hardware > Configure sets up the device and its group again."

    else

        echo "$dri_block"
        success "Jellyfin can use $node."

    fi

    echo
    info "Groups inside the container:"
    echo "$id_block"

    echo
    info "ffmpeg processes currently running inside the container (should normally be idle/empty):"
    echo

    if [[ -n "$ffmpeg_block" ]]; then

        echo "$ffmpeg_block"
        warning "There is an active ffmpeg process. If this persists for a long time"
        warning "with no one watching anything, it may be a stuck/looping transcode"
        warning "(common when QSV/VAAPI fails and it keeps retrying) - this alone can"
        warning "keep the CPU package power high even though the UI looks idle."

    else

        info "No ffmpeg process running right now."

    fi

    echo
    info "Recent log lines mentioning hardware acceleration errors:"
    echo

    compose logs --tail=300 jellyfin 2>/dev/null |
        grep -iE "vaapi|qsv|quick ?sync|hwaccel|va display|permission denied.*dri" |
        tail -n 20 || true

    echo
    info "Reminder: passing the device is not enough. In Jellyfin's Dashboard →"
    info "Playback → Transcoding, set the method (QSV for Intel, VA-API for AMD),"
    info "tick the codecs the GPU decodes and enable hardware encoding."

    pause
}

# ============================================================
# SECTION: sleep
#
# AutoSleep (scale to zero, wake on connection)
# ============================================================
#
# How it works:
#   - jellyfin's own published port (8096) is taken over by a tiny socat
#     listener. Jellyfin itself is remapped to 127.0.0.1:8097 (not reachable
#     from outside directly).
#   - On a new connection to 8096, socat execs wake-relay.sh: if the
#     container is stopped, it starts it and waits until Jellyfin actually
#     answers, THEN relays the connection through to 8097. The client just
#     sees a slightly slower first load - no proxy/holding page needed.
#   - A systemd timer runs idle-watch.sh every few minutes. It asks
#     Jellyfin's own API (/Sessions) whether anything is actively playing,
#     and only pauses the container after real idle time - never mid-playback,
#     never just because a browser tab is open.

WAKE_DIR="$JELLYFIN_DIR/wake"
WAKE_PUBLIC_PORT=8096
WAKE_INTERNAL_PORT=8097

SYSTEMD_DIR="/etc/systemd/system"
WAKE_PROXY_UNIT="jellyfin-wake-proxy.service"
IDLE_WATCH_SERVICE_UNIT="jellyfin-idle-watch.service"
IDLE_WATCH_TIMER_UNIT="jellyfin-idle-watch.timer"

is_auto_sleep_enabled() {
    [[ "$(get_env_value WAKE_ENABLED)" == "true" ]]
}

write_wake_scripts() {

    mkdir -p "$WAKE_DIR"

    cat > "$WAKE_DIR/wake-relay.sh" << EOF
#!/usr/bin/env bash
# Invoked per-connection by socat. stdin/stdout = the client socket.
set -euo pipefail

INTERNAL_PORT=$WAKE_INTERNAL_PORT
COMPOSE_FILE="$COMPOSE_FILE"
WAKE_DIR="$WAKE_DIR"

# Fast path, the usual case: Jellyfin is awake. The web client opens many
# connections, so no docker call here -- just the "asleep" marker that
# idle-watch leaves when it pauses Jellyfin, and a quick check that the
# port answers (a stopped container refuses at once).
if [[ ! -e "\$WAKE_DIR/asleep" ]] &&
   timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/\$INTERNAL_PORT" 2>/dev/null; then
    exec socat - "TCP:127.0.0.1:\$INTERNAL_PORT"
fi

# Slow path: asleep, stopped or unknown -- ask Docker.
state="\$(docker inspect -f '{{.State.Status}}' jellyfin 2>/dev/null || echo missing)"

case "\$state" in

    running)
        # A leftover marker (woken by other means) is cleared by
        # idle-watch; never here, so a pause that is just happening
        # can't lose its marker.
        ;;

    paused)
        # Common case: it was only asleep — near-instant.
        docker unpause jellyfin >>"\$WAKE_DIR/wake.log" 2>&1 || true
        date +%s > "\$WAKE_DIR/last-wake.ts"
        rm -f "\$WAKE_DIR/idle-since.ts" "\$WAKE_DIR/asleep"
        ;;

    *)
        # Stopped on purpose (Server > Stop): stay stopped, don't wake it.
        if [[ -f "\$WAKE_DIR/manual-stop" ]]; then
            exit 0
        fi

        # Stopped for another reason (crash, failed start) — cold start + health check.
        docker compose -f "\$COMPOSE_FILE" start jellyfin >>"\$WAKE_DIR/wake.log" 2>&1 || true
        date +%s > "\$WAKE_DIR/last-wake.ts"
        rm -f "\$WAKE_DIR/idle-since.ts" "\$WAKE_DIR/asleep"

        for _ in \$(seq 1 60); do
            if curl -fsS --max-time 2 "http://127.0.0.1:\$INTERNAL_PORT/health" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        ;;

esac

exec socat - "TCP:127.0.0.1:\$INTERNAL_PORT"
EOF

    cat > "$WAKE_DIR/idle-watch.sh" << EOF
#!/usr/bin/env bash
# Run periodically by systemd. Pauses jellyfin only after real idle time,
# checked against Jellyfin's own Sessions/ScheduledTasks API - never on raw
# network traffic alone.
set -euo pipefail

INTERNAL_PORT=$WAKE_INTERNAL_PORT
COMPOSE_FILE="$COMPOSE_FILE"
ENV_FILE="$ENV_FILE"
WAKE_DIR="$WAKE_DIR"

# Already asleep, or not running at all — nothing to check. Querying a
# paused container's API would just hang.
state="\$(docker inspect -f '{{.State.Status}}' jellyfin 2>/dev/null || echo missing)"

if [[ "\$state" != "running" ]]; then
    exit 0
fi

# Running: any "asleep" marker is stale (woken by the script or by hand).
rm -f "\$WAKE_DIR/asleep"

api_key="\$(grep '^JELLYFIN_API_KEY=' "\$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
idle_min="\$(grep '^WAKE_IDLE_MIN=' "\$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
idle_min="\${idle_min:-30}"

if [[ -z "\$api_key" ]]; then
    exit 0
fi

# Grace period right after waking up, so a slow-starting client isn't
# mistaken for "nobody's here yet".
if [[ -f "\$WAKE_DIR/last-wake.ts" ]]; then
    last_wake="\$(cat "\$WAKE_DIR/last-wake.ts")"
    now="\$(date +%s)"
    if (( now - last_wake < 300 )); then
        exit 0
    fi
fi

# Header auth: the old ?api_key= parameter is disabled since Jellyfin 12.
auth_header="Authorization: MediaBrowser Token=\"\$api_key\""

sessions_json="\$(curl -fsS --max-time 10 -H "\$auth_header" "http://127.0.0.1:\$INTERNAL_PORT/Sessions" 2>/dev/null)" || exit 0

if command -v jq >/dev/null 2>&1; then
    playing_count="\$(echo "\$sessions_json" | jq '[.[] | select(.NowPlayingItem != null)] | length' 2>/dev/null || true)"
else
    playing_count="\$(echo "\$sessions_json" | { grep -o '"NowPlayingItem":{' || true; } | wc -l)"
fi

if [[ "\${playing_count:-0}" -gt 0 ]]; then
    rm -f "\$WAKE_DIR/idle-since.ts"
    exit 0
fi

# Don't stop mid-scan (library scan, metadata refresh, etc.)
tasks_json="\$(curl -fsS --max-time 10 -H "\$auth_header" "http://127.0.0.1:\$INTERNAL_PORT/ScheduledTasks" 2>/dev/null)" || true

if echo "\$tasks_json" | grep -q '"State":"Running"'; then
    exit 0
fi

if [[ ! -f "\$WAKE_DIR/idle-since.ts" ]]; then
    date +%s > "\$WAKE_DIR/idle-since.ts"
    exit 0
fi

idle_since="\$(cat "\$WAKE_DIR/idle-since.ts")"
now="\$(date +%s)"
idle_elapsed_min=\$(( (now - idle_since) / 60 ))

if (( idle_elapsed_min >= idle_min )); then
    # Marker first: from now on the wake proxy takes its slow path.
    touch "\$WAKE_DIR/asleep"
    docker pause jellyfin || rm -f "\$WAKE_DIR/asleep"
    rm -f "\$WAKE_DIR/idle-since.ts"
fi
EOF

    chmod +x "$WAKE_DIR/wake-relay.sh" "$WAKE_DIR/idle-watch.sh"

    # Asleep right now (e.g. paused by an older version, which set no
    # marker): mark it, so the proxy wakes it on the next connection.
    if [[ "$(container_state)" == "paused" ]]; then
        touch "$WAKE_DIR/asleep" 2>/dev/null || true
    fi
}

allow_wake_scripts_exec() {
    selinux_allow_exec "$WAKE_DIR/wake-relay.sh" "$WAKE_DIR/idle-watch.sh"
}

write_systemd_units() {

    sudo tee "$SYSTEMD_DIR/$WAKE_PROXY_UNIT" > /dev/null << EOF
[Unit]
Description=Jellyfin wake-on-connect proxy
After=docker.service
Requires=docker.service

[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:$WAKE_PUBLIC_PORT,reuseaddr,fork EXEC:$WAKE_DIR/wake-relay.sh
Restart=always

[Install]
WantedBy=multi-user.target
EOF

    sudo tee "$SYSTEMD_DIR/$IDLE_WATCH_SERVICE_UNIT" > /dev/null << EOF
[Unit]
Description=Jellyfin idle watcher (pauses the container after real idle time)

[Service]
Type=oneshot
ExecStart="$WAKE_DIR/idle-watch.sh"
EOF

    sudo tee "$SYSTEMD_DIR/$IDLE_WATCH_TIMER_UNIT" > /dev/null << EOF
[Unit]
Description=Run the Jellyfin idle watcher periodically

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF

    sudo systemctl daemon-reload
}


remove_systemd_units() {

    sudo systemctl disable --now \
        "$WAKE_PROXY_UNIT" \
        "$IDLE_WATCH_TIMER_UNIT" \
        "$IDLE_WATCH_SERVICE_UNIT" \
        2>/dev/null || true

    sudo rm -f \
        "$SYSTEMD_DIR/$WAKE_PROXY_UNIT" \
        "$SYSTEMD_DIR/$IDLE_WATCH_SERVICE_UNIT" \
        "$SYSTEMD_DIR/$IDLE_WATCH_TIMER_UNIT"

    sudo systemctl daemon-reload
}

set_compose_port_mapping() {

    # $1: "wake" -> internal-only mapping used while AutoSleep is active
    #     "direct" -> the original, directly-published mapping
    local mode="$1"

    if [[ "$mode" == "wake" ]]; then

        sed -i \
            "s|- \"$WAKE_PUBLIC_PORT:8096\"|- \"127.0.0.1:$WAKE_INTERNAL_PORT:8096\"|" \
            "$COMPOSE_FILE"

    else

        sed -i \
            "s|- \"127.0.0.1:$WAKE_INTERNAL_PORT:8096\"|- \"$WAKE_PUBLIC_PORT:8096\"|" \
            "$COMPOSE_FILE"

    fi
}

port_listeners() {
    # $1 = TCP port. Prints the listening sockets (with their process when
    # sudo allows it), nothing when the port is free.
    local port="$1"

    if ! command -v ss >/dev/null 2>&1; then
        # No iproute2: just try to connect.
        if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
            echo "(a program is listening on port $port)"
        fi
        return 0
    fi

    [[ -n "$(ss -ltnH "sport = :$port" 2>/dev/null)" ]] || return 0

    # -n: no password prompt here; without sudo the process isn't shown.
    sudo -n ss -ltnpH "sport = :$port" 2>/dev/null ||
        ss -ltnH "sport = :$port" 2>/dev/null
}

ensure_public_port_free() {

    # Run before every `compose up`. When the container publishes 8096
    # itself, nothing else may be listening there. The usual culprit is an
    # AutoSleep wake proxy left running by an earlier install (or after
    # the folder was deleted by hand): that one is fixed here. Anything
    # else is reported with the process that holds the port.

    grep -q "\"$WAKE_PUBLIC_PORT:8096\"" "$COMPOSE_FILE" 2>/dev/null || return 0

    # Our own running container holding the port is fine: compose
    # recreates it.
    case "$(container_state)" in
        running|paused) return 0 ;;
    esac

    local listeners
    listeners="$(port_listeners "$WAKE_PUBLIC_PORT")"
    [[ -n "$listeners" ]] || return 0

    if systemctl is-active --quiet "$WAKE_PROXY_UNIT" 2>/dev/null ||
       [[ -f "$SYSTEMD_DIR/$WAKE_PROXY_UNIT" ]]; then

        if is_auto_sleep_enabled; then
            info "AutoSleep is enabled: Jellyfin goes behind the wake proxy."
            set_compose_port_mapping "wake"
        else
            info "AutoSleep services left by an earlier install hold port $WAKE_PUBLIC_PORT."
            ensure_sudo_cached "Removing those leftover AutoSleep services" || return 1
            remove_systemd_units
        fi

        sleep 1
        listeners="$(port_listeners "$WAKE_PUBLIC_PORT")"

        if [[ -z "$listeners" ]] ||
           ! grep -q "\"$WAKE_PUBLIC_PORT:8096\"" "$COMPOSE_FILE"; then
            return 0
        fi

    fi

    error "Port $WAKE_PUBLIC_PORT is already in use by another program:"
    printf '%s\n' "$listeners" | sed 's/^/    /'
    echo
    info "Stop that program (e.g. a Jellyfin installed from packages:"
    info "'sudo systemctl disable --now jellyfin') or another container"
    info "('docker ps'), then start Jellyfin again."

    return 1
}

compose_up() {
    ensure_public_port_free || return 1
    compose up "$@"
}

configure_auto_sleep() {

    header "Jellyfin AutoSleep"
    echo "Enable AutoSleep"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || { pause; return; }
    check_docker || { pause; return; }

    # socat takes the helper's path unquoted: spaces or : , ! ' " in it
    # would break the wake proxy.
    if [[ "$WAKE_DIR" =~ [[:space:]:,\!\'\"] ]]; then
        error "AutoSleep can't run from this folder: its path has spaces or special"
        error "characters ($SCRIPT_DIR)."
        info "Move jellyfin-manager to a folder without them, e.g. ~/jellyfin-manager."
        pause
        return
    fi

    if is_auto_sleep_enabled; then
        warning "AutoSleep is already enabled."
        info "Use Configure to change the idle timeout or the API key."
        pause
        return
    fi

    ensure_sudo_cached "Enabling AutoSleep (systemd services, socat)" || { pause; return; }

    if ! command -v socat >/dev/null 2>&1; then

        info "Installing socat..."
        pkg_install socat

    fi

    warning "This moves Jellyfin's port ($WAKE_PUBLIC_PORT) behind a wake proxy."
    warning "Access stays on the same port — only the first request after an"
    warning "idle period will take a few extra seconds while it wakes up."
    echo
    local api_key idle_min saved_key
    saved_key="$(get_env_value JELLYFIN_API_KEY)"

    if [[ -n "$saved_key" ]]; then
        # Already saved (Hardware, Libraries or a restore): reuse it.
        read -r -p "Jellyfin API key [Enter keeps the saved one, ${saved_key:0:4}…]: " api_key
        api_key="${api_key:-$saved_key}"
    else
        warning "You need a Jellyfin API key for real idle detection (Dashboard →"
        warning "API Keys → create one, any name). Without it, the container"
        warning "will never be auto-paused, to be safe."
        echo
        read -r -p "Jellyfin API key: " api_key
    fi

    if [[ -z "$api_key" ]]; then
        error "No API key provided — aborting."
        pause
        return
    fi

    # Check it now if Jellyfin is up, instead of failing silently later.
    if [[ "$(container_state)" == "running" ]]; then
        local code
        code="$(JELLYFIN_API_KEY_OVERRIDE="$api_key" jf_api_status GET /System/Info)"
        if [[ "$code" == "401" || "$code" == "403" ]]; then
            error "Jellyfin rejected that API key. Create a new one in Dashboard → API Keys."
            pause
            return
        fi
    fi

    read -r -p "Idle timeout in minutes before sleeping [30]: " idle_min
    idle_min="${idle_min:-30}"

    save_env_value "JELLYFIN_API_KEY" "$api_key"
    save_env_value "WAKE_IDLE_MIN" "$idle_min"

    write_wake_scripts
    allow_wake_scripts_exec
    set_compose_port_mapping "wake"
    write_systemd_units

    if ! compose_up -d; then
        error "Failed to recreate the jellyfin container with the new port mapping."
        pause
        return
    fi

    sudo systemctl enable --now "$WAKE_PROXY_UNIT"
    sudo systemctl enable --now "$IDLE_WATCH_TIMER_UNIT"

    save_env_value "WAKE_ENABLED" "true"

    success "AutoSleep is active."
    info "Jellyfin will sleep after $idle_min min with no active playback,"
    info "and wake automatically on the next connection to port $WAKE_PUBLIC_PORT."

    echo
    if wait_for_jellyfin && [[ "$(jf_api_status GET /System/Info)" == "200" ]]; then
        align_jellyfin_daily_tasks || warning "Couldn't move Jellyfin's daily tasks (Dashboard → Scheduled tasks)."
    else
        warning "Jellyfin didn't answer: its daily tasks weren't moved after the backup."
    fi

    pause
}

align_jellyfin_daily_tasks() {

    # Jellyfin's daily tasks (02:00 chapter images, 03:00 trickplay...)
    # never run while the server is suspended or Jellyfin is asleep: a
    # paused container is frozen. Move every daily trigger to 15 min after
    # the AutoBackup time (Jellyfin has just restarted then, so AutoSleep
    # waits at least its idle timeout, and it doesn't pause while a task
    # runs), 5 min apart. Interval and startup triggers are left alone.
    # Needs the API ready.
    local start h m mins json row id name body ticks
    start="$(backup_setting BACKUP_START_TIME 08:30)"
    h="${start%%:*}"; m="${start##*:}"
    mins=$(( 10#$h * 60 + 10#$m + 15 ))

    json="$(jf_api GET /ScheduledTasks 2>/dev/null)" || return 1

    local -a rows
    mapfile -t rows < <(jq -r '.[] | select(any(.Triggers[]?; .Type == "DailyTrigger")) | [.Id, .Name] | @tsv' <<< "$json")

    [[ ${#rows[@]} -gt 0 ]] || return 0

    info "Moving Jellyfin's daily tasks after the backup, while it is awake:"

    for row in "${rows[@]}"; do
        id="${row%%$'\t'*}"
        name="${row#*$'\t'}"
        ticks=$(( (mins % 1440) * 60 * 10000000 ))
        body="$(jq -c --arg id "$id" --argjson t "$ticks" \
            '.[] | select(.Id == $id) | [.Triggers[] | if .Type == "DailyTrigger" then .TimeOfDayTicks = $t else . end]' <<< "$json")"

        if jf_api POST "/ScheduledTasks/$id/Triggers" "$body" >/dev/null 2>&1; then
            printf '    %02d:%02d  %s\n' $(( (mins % 1440) / 60 )) $(( mins % 60 )) "$name"
        else
            warning "Could not change: $name"
        fi
        mins=$(( mins + 5 ))
    done

    return 0
}

realign_daily_tasks() {
    # With AutoSleep on, keep Jellyfin's daily tasks right after the
    # backup. Quietly skipped when Jellyfin can't be reached.
    is_auto_sleep_enabled || return 0
    [[ "$(container_state)" == "running" || "$(container_state)" == "paused" ]] || return 0
    wake_if_paused
    wait_for_jellyfin || return 0
    [[ "$(jf_api_status GET /System/Info)" == "200" ]] || return 0
    echo
    align_jellyfin_daily_tasks || true
}

disable_auto_sleep() {

    header "Jellyfin AutoSleep"
    echo "Disable AutoSleep"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || { pause; return; }

    if ! is_auto_sleep_enabled && [[ ! -f "$SYSTEMD_DIR/$WAKE_PROXY_UNIT" ]]; then
        info "AutoSleep is not enabled."
        pause
        return
    fi

    warning "Jellyfin will stay awake all the time."
    echo

    if ! confirm "Disable AutoSleep?"; then
        return
    fi

    ensure_sudo_cached "Disabling AutoSleep (removing its services)" || { pause; return; }

    if docker inspect -f '{{.State.Paused}}' jellyfin 2>/dev/null | grep -q true; then
        info "Jellyfin is currently asleep — waking it up before disabling."
        docker unpause jellyfin 2>/dev/null || true
    fi

    remove_systemd_units
    set_compose_port_mapping "direct"
    save_env_value "WAKE_ENABLED" "false"

    if ! compose_up -d; then
        error "Port reverted, but failed to recreate the jellyfin container."
        warning "Run 'docker compose up -d' manually inside $JELLYFIN_DIR."
    else
        success "AutoSleep disabled. Jellyfin is directly reachable on port $WAKE_PUBLIC_PORT again."
    fi

    pause
}

print_sleep_services() {

    if [[ -f "$SYSTEMD_DIR/$IDLE_WATCH_TIMER_UNIT" ]]; then

        if systemctl is-active --quiet "$IDLE_WATCH_TIMER_UNIT"; then
            echo -e "Monitor     ${GREEN}● RUNNING${RESET}"
        else
            echo -e "Monitor     ${RED}● STOPPED${RESET}"
        fi

    else
        echo -e "Monitor     ${DIM}○ NOT INSTALLED${RESET}"
    fi

    if [[ -f "$SYSTEMD_DIR/$WAKE_PROXY_UNIT" ]]; then

        if systemctl is-active --quiet "$WAKE_PROXY_UNIT"; then
            echo -e "Proxy       ${GREEN}● RUNNING${RESET}"
        else
            echo -e "Proxy       ${RED}● STOPPED${RESET}"
        fi

    else
        echo -e "Proxy       ${DIM}○ NOT INSTALLED${RESET}"
    fi
}

print_sleep_server_status() {

    if [[ "$(container_state)" == "paused" ]]; then
        echo -e "Jellyfin    ${YELLOW}● SLEEPING${RESET}"
    else
        echo -e "Jellyfin    ${DIM}○ awake (or offline)${RESET}"
    fi
}

auto_sleep_status() {

    header "Jellyfin AutoSleep"

    echo "AutoSleep Status"
    echo "────────────────────────────────────────"
    echo

    print_sleep_services
    echo

    case "$(container_state)" in

        paused)
            echo -e "Jellyfin    ${YELLOW}● SLEEPING${RESET}"
            ;;

        running)
            echo -e "Jellyfin    ${GREEN}● ONLINE${RESET}"

            if [[ -f "$WAKE_DIR/idle-since.ts" ]]; then
                local idle_since
                idle_since="$(cat "$WAKE_DIR/idle-since.ts" 2>/dev/null)"
                if [[ "$idle_since" =~ ^[0-9]+$ ]]; then
                    info "Idle for $(( ($(date +%s) - idle_since) / 60 ))min with no playback"
                fi
            fi
            ;;

        *)
            echo -e "Jellyfin    ${RED}● OFFLINE${RESET}"
            ;;

    esac

    local api_key
    api_key="$(get_env_value JELLYFIN_API_KEY)"

    echo
    info "Idle timeout       : $(get_env_value WAKE_IDLE_MIN || true)min"
    info "Check every        : 5min"
    info "Player detection   : Jellyfin API (active playback sessions)"
    info "Clients connect on : ${WAKE_PUBLIC_PORT}"
    info "Jellyfin on        : 127.0.0.1:${WAKE_INTERNAL_PORT} (internal)"

    if [[ -n "$api_key" ]]; then
        info "API key            : set (…${api_key: -4})"
    else
        warning "API key            : not set (Jellyfin will never be paused)"
    fi

    if [[ -f "$WAKE_DIR/last-wake.ts" ]]; then
        local last_wake
        last_wake="$(cat "$WAKE_DIR/last-wake.ts" 2>/dev/null)"
        [[ "$last_wake" =~ ^[0-9]+$ ]] &&
            info "Last wake          : $(date -d "@$last_wake" '+%Y-%m-%d %H:%M:%S')"
    fi

    pause
}

sleep_wake_now() {

    header "Jellyfin AutoSleep"

    echo "Wake Now"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || { pause; return; }
    check_docker || { pause; return; }

    case "$(container_state)" in

        paused)
            info "Waking up Jellyfin..."

            if docker unpause jellyfin >/dev/null; then
                mkdir -p "$WAKE_DIR"
                date +%s > "$WAKE_DIR/last-wake.ts"
                rm -f "$WAKE_DIR/idle-since.ts"
                success "Jellyfin woken up."
            else
                error "Failed to wake Jellyfin."
            fi
            ;;

        running)
            info "Jellyfin is already awake."
            ;;

        *)
            warning "Jellyfin is not running. Start it from Server > Start."
            ;;

    esac

    pause
}

sleep_configure() {

    header "Jellyfin AutoSleep"

    echo "Configure AutoSleep"
    echo "────────────────────────────────────────"
    echo

    local idle_min api_key new_idle new_key
    idle_min="$(get_env_value WAKE_IDLE_MIN)"
    idle_min="${idle_min:-30}"
    api_key="$(get_env_value JELLYFIN_API_KEY)"

    info "Current idle timeout : ${idle_min}min"

    if [[ -n "$api_key" ]]; then
        info "Current API key      : set (…${api_key: -4})"
    else
        info "Current API key      : not set"
    fi

    echo

    read -r -p "New idle timeout in minutes [$idle_min]: " new_idle
    read -r -p "New Jellyfin API key (empty = keep current): " new_key

    if [[ -n "$new_idle" ]]; then

        if [[ "$new_idle" =~ ^[0-9]+$ ]] && (( new_idle > 0 )); then
            save_env_value "WAKE_IDLE_MIN" "$new_idle"
        else
            error "Idle timeout must be a whole number of minutes."
            pause
            return
        fi

    fi

    [[ -n "$new_key" ]] && save_env_value "JELLYFIN_API_KEY" "$new_key"

    echo
    success "AutoSleep reconfigured."
    info "Applies on the next check (every 5 minutes) — no restart needed."

    realign_daily_tasks

    pause
}

# ============================================================
# Interactive menu
# ============================================================

sleep_menu() {

    while true; do

        header "Jellyfin AutoSleep"

        if check_jellyfin >/dev/null 2>&1; then
            print_sleep_server_status
        fi

        print_sleep_services

        echo
        echo "  1  Enable (idle-pause monitor + instant-wake proxy)"
        echo "  2  Disable (stop + remove both)"
        echo
        echo "  3  Status"
        echo "  4  Wake now"
        echo
        echo "  5  Configure (idle timeout / API key)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) configure_auto_sleep ;;
            2) disable_auto_sleep ;;
            3) auto_sleep_status ;;
            4) sleep_wake_now ;;
            5) sleep_configure ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

sleep_usage() {
    echo "Usage: $(basename "$0") sleep [enable|disable|status|wake|configure]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  enable         set up + start the idle-pause monitor and the instant-wake proxy"
    echo "  disable        stop + remove both"
    echo "  status         show monitor/proxy/Jellyfin status"
    echo "  wake           unpause Jellyfin now"
    echo "  configure      change the idle timeout / API key"
}

sleep_dispatch() {

    case "${1:-menu}" in
        menu)      sleep_menu ;;
        enable)    configure_auto_sleep ;;
        disable)   disable_auto_sleep ;;
        status)    auto_sleep_status ;;
        wake)      sleep_wake_now ;;
        configure) sleep_configure ;;
        -h|--help) sleep_usage ;;
        *)
            error "Unknown command: $1"
            echo
            sleep_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: backup
#
# AutoBackup: scheduled backups via a systemd timer, with local
# retention and an optional remote copy via rclone. Archives land in
# the same folder and use the same name pattern as Server > Backup,
# so Restore sees them all.
# ============================================================

BACKUP_SERVICE_UNIT="jellyfin-backup.service"
RCLONE_DEFAULT_FOLDER="Jellyfin-Backups"
BACKUP_TIMER_UNIT="jellyfin-backup.timer"

backup_check_docker_boot_enabled() {

    command -v systemctl >/dev/null 2>&1 || return 0

    if systemctl is-enabled --quiet docker 2>/dev/null; then
        return 0
    fi

    warning "docker.service is not enabled to start on boot."
    warning "Scheduled backups will silently stop happening after a reboot."
    info "Fix it with: sudo systemctl enable docker"

    return 1
}

backup_start_time() {
    # Time of the first backup of the day as HH:MM (default 08:30).
    local t
    t="$(backup_setting BACKUP_START_TIME 08:30)"
    if [[ "$t" =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
        printf '%02d:%02d' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
    else
        echo "08:30"
    fi
}

backup_schedule_label() {
    local interval
    interval="$(backup_setting BACKUP_INTERVAL_HOURS 24)"
    if [[ "$interval" == "24" ]]; then
        echo "daily at $(backup_start_time)"
    else
        echo "every ${interval}h from $(backup_start_time)"
    fi
}

write_backup_units() {

    local interval start minute self rclone_conf
    interval="$(backup_setting BACKUP_INTERVAL_HOURS 24)"
    start="$(backup_start_time)"
    minute="${start#*:}"
    start="$((10#${start%%:*}))"
    self="$(readlink -f "${BASH_SOURCE[0]}")"

    # The service runs as the folder's owner, like Jellyfin itself; point
    # rclone at that user's configuration explicitly anyway.
    rclone_conf="$HOME/.config/rclone/rclone.conf"
    if type -P rclone >/dev/null 2>&1; then
        rclone_conf="$(rclone config file 2>/dev/null | tail -n1)"
    fi

    selinux_allow_exec "$self"

    sudo tee "$SYSTEMD_DIR/$BACKUP_SERVICE_UNIT" > /dev/null << EOF
[Unit]
Description=Jellyfin AutoBackup
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=$(id -nu "$(jellyfin_puid)" 2>/dev/null || jellyfin_puid)
Environment="RCLONE_CONFIG=$rclone_conf"
ExecStart="$self" backup run --quiet
EOF

    # The hours are written out (e.g. "04,10,16,22"): systemd's own
    # "start/step" syntax rejects many start/interval combinations.
    local on_calendar hours="" k
    for (( k = 0; k * interval < 24; k++ )); do
        hours+="$(printf '%02d' $(( (start + k * interval) % 24 )))"$'\n'
    done
    hours="$(sort -n <<< "$hours" | grep -v '^$' | paste -sd,)"
    on_calendar="*-*-* ${hours}:${minute}:00"

    sudo tee "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" > /dev/null << EOF
[Unit]
Description=Jellyfin AutoBackup ($(backup_schedule_label))

[Timer]
OnCalendar=$on_calendar
Persistent=true
Unit=$BACKUP_SERVICE_UNIT

[Install]
WantedBy=timers.target
EOF
}

remove_backup_units() {

    sudo systemctl disable --now "$BACKUP_TIMER_UNIT" 2>/dev/null || true
    sudo systemctl stop "$BACKUP_SERVICE_UNIT" 2>/dev/null || true
    sudo rm -f "$SYSTEMD_DIR/$BACKUP_SERVICE_UNIT" "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT"
    sudo systemctl daemon-reload
}


backup_timer_active() {
    systemctl is-active --quiet "$BACKUP_TIMER_UNIT" 2>/dev/null
}

# ============================================================
# Remote backup (rclone)
#
# Optional: after each scheduled backup, also copy it to a remote
# configured in rclone (Google Drive, S3, Dropbox, SFTP...), with its
# own retention so the remote doesn't fill up either. rclone's own
# wizard (`rclone config`) handles the provider/OAuth details.
# ============================================================

# The AutoBackup service runs as root. rclone must still run as the user
# who owns the script folder: when it refreshes an OAuth token it rewrites
# rclone.conf, and as root that left the file owned by root (mode 600),
# so the user could no longer read their own rclone configuration.
# Every rclone call in this script goes through this function.
# JFM_CALL_TIMEOUT=<seconds> limits a single call. (Not RCLONE_*: rclone
# reads every RCLONE_<FLAG> variable as one of its own flags.)
rclone() {

    local -a cmd=()
    [[ -n "${JFM_CALL_TIMEOUT:-}" ]] && cmd=(timeout "$JFM_CALL_TIMEOUT")

    local owner_uid owner_name owner_home
    owner_uid="$(stat -c %u "$SCRIPT_DIR" 2>/dev/null)"

    if [[ "$EUID" -eq 0 && -n "$owner_uid" && "$owner_uid" != "0" ]] &&
       owner_name="$(id -nu "$owner_uid" 2>/dev/null)"; then

        owner_home="$(getent passwd "$owner_name" | cut -d: -f6)"

        "${cmd[@]}" runuser -u "$owner_name" -- env \
            HOME="$owner_home" \
            RCLONE_CONFIG="${RCLONE_CONFIG:-$owner_home/.config/rclone/rclone.conf}" \
            rclone "$@"
        return
    fi

    if [[ ${#cmd[@]} -gt 0 ]]; then
        "${cmd[@]}" rclone "$@"     # timeout runs the binary, not this function
    else
        command rclone "$@"
    fi
}

repair_rclone_conf_owner() {

    # Gives back to the user an rclone.conf that a root run (older versions
    # of this script, or `sudo rclone config`) left owned by root.
    [[ "$EUID" -ne 0 ]] || return 0

    local conf="${RCLONE_CONFIG:-$HOME/.config/rclone/rclone.conf}" dir
    dir="$(dirname "$conf")"

    if { [[ -e "$conf" ]] && [[ ! -r "$conf" || ! -w "$conf" ]]; } ||
       { [[ -d "$dir" ]] && [[ ! -w "$dir" ]]; }; then

        warning "Your rclone configuration is owned by root, so rclone can't read it:"
        echo "    $conf"
        ensure_sudo_cached "Giving your rclone configuration back to you" || return 1
        sudo chown "$(id -u):$(id -g)" -- "$dir"
        [[ -e "$conf" ]] && sudo chown "$(id -u):$(id -g)" -- "$conf"
        chmod 600 -- "$conf" 2>/dev/null || true
        success "Fixed: $conf is yours again."
        echo
    fi
}

check_rclone() {

    if ! type -P rclone >/dev/null 2>&1; then
        error "rclone is not installed."
        info "Install it from this menu (Remote backup > Install rclone)."
        return 1
    fi

    return 0
}

install_rclone() {

    header "Jellyfin AutoBackup"
    echo "Install rclone"
    echo "────────────────────────────────────────"
    echo

    if type -P rclone >/dev/null 2>&1; then
        success "rclone is already installed ($(rclone version 2>/dev/null | head -n1))."
        pause
        return 0
    fi

    info "Installing via rclone's official install script (recommended by"
    info "rclone itself -- distro repos are often several versions behind)."
    warning "This downloads and runs a script as root (curl | sudo bash) --"
    warning "standard practice for rclone, but worth knowing before you continue."
    echo

    if confirm "Continue with the official install script?"; then

        ensure_sudo_cached "Installing rclone" || { pause; return 1; }

        if curl -fsSL https://rclone.org/install.sh | sudo bash; then

            success "rclone installed."

        else

            error "Official install script failed."

            if [[ "$(distro_family)" != "unknown" ]] && confirm "Try your distribution's package instead?"; then

                if pkg_install rclone; then
                    success "rclone installed from the distribution's repositories."
                else
                    error "That failed too."
                fi

            fi

        fi

    fi

    pause
}

configure_remote() {

    header "Jellyfin AutoBackup"
    echo "Configure rclone Remote"
    echo "────────────────────────────────────────"
    echo

    check_rclone || { pause; return 1; }

    info "Launching rclone's own setup wizard (add/edit/remove remotes,"
    info "including any provider login). Exit it normally when done."
    echo
    pause

    rclone config

    local remotes
    remotes="$(rclone listremotes 2>/dev/null)"

    if [[ -z "$remotes" ]]; then
        warning "No remotes configured yet."
        pause
        return 0
    fi

    echo
    info "Configured remotes:"
    echo "$remotes" | sed 's/^/    /'
    echo

    if confirm "Set which remote + folder backups should upload to now?"; then
        set_remote_target
    else
        pause
    fi
}

pick_rclone_remote() {

    # Numbered list of rclone's remotes; the choice goes into
    # PICKED_REMOTE (name without the ':'). $1 = name to offer as the
    # default (the saved one), if any.
    PICKED_REMOTE=""

    local -a names
    mapfile -t names < <(rclone listremotes 2>/dev/null | sed 's/:$//' | grep -v '^$')

    if [[ ${#names[@]} -eq 0 ]]; then
        error "No rclone remotes configured yet -- run 'Configure remote' first."
        return 1
    fi

    local i def=""
    [[ ${#names[@]} -eq 1 ]] && def=1

    echo
    echo "rclone remotes:"
    echo
    for i in "${!names[@]}"; do
        echo "  $((i + 1))  ${names[$i]}"
        [[ "${names[$i]}" == "${1:-}" ]] && def="$((i + 1))"
    done
    echo
    echo "  0  Back"
    echo

    local choice
    while true; do
        read -r -p "Select${def:+ [$def]}: " choice || return 1
        choice="${choice:-$def}"
        [[ "$choice" == "0" ]] && return 1
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
            PICKED_REMOTE="${names[$((choice - 1))]}"
            return 0
        fi
        error "Invalid selection."
    done
}

pick_rclone_folder() {
    # $1 = default folder. Prints the chosen folder.
    local folder
    read -r -p "Folder [${1:-$RCLONE_DEFAULT_FOLDER}]: " folder
    folder="${folder%/}"
    echo "${folder:-${1:-$RCLONE_DEFAULT_FOLDER}}"
}

set_remote_target() {

    check_rclone || { pause; return 1; }

    local remotes
    remotes="$(rclone listremotes 2>/dev/null)"

    if [[ -z "$remotes" ]]; then
        error "No rclone remotes configured yet -- run 'Configure remote' first."
        pause
        return 1
    fi

    local saved remote_name folder
    saved="$(backup_setting RCLONE_REMOTE)"

    pick_rclone_remote "${saved%%:*}" || { pause; return 1; }
    remote_name="$PICKED_REMOTE"

    if [[ "${saved%%:*}" == "$remote_name" && "$saved" == *:?* ]]; then
        folder="$(pick_rclone_folder "${saved#*:}")"
    else
        folder="$(pick_rclone_folder "$RCLONE_DEFAULT_FOLDER")"
    fi

    save_env_value "RCLONE_REMOTE" "${remote_name}:${folder}"
    save_env_value "RCLONE_ENABLED" "1"

    # The timer's service needs to know where this user's rclone.conf is.
    if [[ -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]] &&
       ensure_sudo_cached "Updating the AutoBackup timer"; then
        write_backup_units
        sudo systemctl daemon-reload
    fi

    success "Remote backups will go to: ${remote_name}:${folder}"

    pause
}

do_remote_upload() {

    # $1 = archive, $2 = 0 to skip the remote retention (the uninstall's
    # final backup is an extra copy and must not push an older one out).

    local backup_file="$1" prune="${2:-1}" remote
    remote="$(backup_setting RCLONE_REMOTE)"

    if ! type -P rclone >/dev/null 2>&1; then
        backup_log_message "Remote upload skipped: rclone not installed."
        return 1
    fi

    # A missing remote name is the most common cause: say so plainly.
    local remote_name="${remote%%:*}:" out
    if [[ "$remote" == *:* ]] &&
       ! rclone listremotes 2>/dev/null | grep -qxF "$remote_name"; then
        backup_log_message "Remote upload FAILED: remote '$remote_name' not found in $(rclone config file 2>/dev/null | tail -n1)."
        bk_say error "Remote upload failed: rclone has no remote called '$remote_name'."
        bk_say info "Check 'rclone listremotes', then AutoBackup > Remote backup > Set remote."
        return 1
    fi

    bk_say info "Uploading to $remote..."

    if out="$(rclone copy "$backup_file" "$remote" 2>&1)"; then

        backup_log_message "Uploaded to remote: $(basename "$backup_file")"
        bk_say success "Uploaded to $remote."

        [[ "$prune" == "1" ]] && do_remote_prune

    else

        # Keep rclone's own reason: the last error lines, without the
        # timestamp prefix.
        local reason
        reason="$(printf '%s\n' "$out" | grep -E 'ERROR|Failed|error' |
                  sed -E 's/^[0-9\/]+ [0-9:]+ //' | tail -n 3)"
        [[ -n "$reason" ]] || reason="$(printf '%s\n' "$out" | tail -n 3)"

        backup_log_message "Remote upload FAILED for $(basename "$backup_file"): ${reason//$'\n'/ | }"
        bk_say error "Remote upload failed. rclone says:"
        printf '%s\n' "$reason" | while IFS= read -r line; do
            [[ -n "$line" ]] && bk_say info "  $line"
        done
        return 1

    fi

    return 0
}

do_remote_prune() {

    local remote keep listing
    remote="$(backup_setting RCLONE_REMOTE)"
    keep="$(backup_setting RCLONE_KEEP_LAST 10)"

    listing="$(rclone lsf "$remote" --files-only 2>/dev/null)" || return 0

    local -a remote_files
    mapfile -t remote_files < <(grep -E '^jellyfin-[0-9].*\.tar\.gz$' <<< "$listing" | sort -r)

    [[ ${#remote_files[@]} -le "$keep" ]] && return 0

    local f
    for f in "${remote_files[@]:$keep}"; do
        rclone deletefile "${remote}/${f}" >/dev/null 2>&1
        backup_log_message "Pruned old remote backup: $f"
    done

    bk_say info "Pruned $(( ${#remote_files[@]} - keep )) old remote backup(s), keeping the newest $keep."

    return 0
}

cmd_remote_toggle() {

    header "Jellyfin AutoBackup"
    echo "Remote Backup (rclone)"
    echo "────────────────────────────────────────"
    echo

    local remote
    remote="$(backup_setting RCLONE_REMOTE)"

    if [[ -z "$remote" ]]; then
        warning "No remote configured yet -- set one first."
        pause
        return 1
    fi

    if [[ "$(backup_setting RCLONE_ENABLED 0)" == "1" ]]; then
        save_env_value "RCLONE_ENABLED" "0"
        success "Remote uploads disabled. Local backups are unaffected."
    else
        save_env_value "RCLONE_ENABLED" "1"
        success "Remote uploads enabled -> $remote"
    fi

    pause
}

cmd_remote_retention() {

    header "Jellyfin AutoBackup"
    echo "Remote Retention"
    echo "────────────────────────────────────────"
    echo

    local keep new_keep
    keep="$(backup_setting RCLONE_KEEP_LAST 10)"

    info "Current: keep last $keep backup(s) on the remote."
    echo

    read -r -p "New remote retention count [$keep]: " new_keep

    if [[ -n "$new_keep" ]]; then

        if ! [[ "$new_keep" =~ ^[0-9]+$ ]] || (( new_keep < 1 )); then
            error "Must be a whole number, at least 1."
            pause
            return 1
        fi

        save_env_value "RCLONE_KEEP_LAST" "$new_keep"
        success "Remote retention set to $new_keep."

    fi

    pause
}

remote_menu() {

    while true; do

        header "Jellyfin AutoBackup"
        echo "Remote Backup (rclone)"
        echo "────────────────────────────────────────"
        echo

        local remote
        remote="$(backup_setting RCLONE_REMOTE)"

        if type -P rclone >/dev/null 2>&1; then
            success "rclone installed"
        else
            warning "rclone not installed"
        fi

        if [[ -n "$remote" ]]; then
            info "Target     : $remote"
            if [[ "$(backup_setting RCLONE_ENABLED 0)" == "1" ]]; then
                echo -e "Uploads    ${GREEN}● ENABLED${RESET}"
            else
                echo -e "Uploads    ${DIM}○ disabled${RESET}"
            fi
            info "Retention  : last $(backup_setting RCLONE_KEEP_LAST 10) on remote"
        else
            info "Target     : not set"
        fi

        echo
        echo "  1  Install rclone"
        echo "  2  Configure remote (rclone config)"
        echo
        echo "  3  Set remote + folder for backups"
        echo "  4  Enable / Disable remote uploads"
        echo
        echo "  5  Remote retention (max copies)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) install_rclone ;;
            2) configure_remote ;;
            3) set_remote_target ;;
            4) cmd_remote_toggle ;;
            5) cmd_remote_retention ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

# ============================================================
# Commands
# ============================================================

backup_cmd_run() {

    local quiet=0
    [[ "${1:-}" == "--quiet" ]] && quiet=1

    if [[ "$quiet" -eq 0 ]]; then
        header "Jellyfin AutoBackup"
        check_jellyfin || { pause; return 1; }
        check_docker || { pause; return 1; }
        jellyfin_runs_as_user || ensure_sudo_cached "The backup (it reads Jellyfin's files, owned by root)" || { pause; return 1; }
        echo "Run Backup Now"
        echo "────────────────────────────────────────"
        echo
    fi

    do_backup "$quiet" 1
    local result=$?

    # Skipped because someone kept watching: not a failure for systemd.
    [[ "$result" -eq 2 ]] && result=0

    [[ "$quiet" -eq 1 ]] || pause

    return "$result"
}

backup_cmd_enable() {

    header "Jellyfin AutoBackup"

    check_jellyfin || { pause; return 1; }
    check_docker || { pause; return 1; }
    backup_check_docker_boot_enabled
    echo

    echo "Enable Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    info "Schedule : $(backup_schedule_label)"
    info "Keep     : last $(backup_setting BACKUP_KEEP_LAST 30) backups"
    info "Content  : $(backup_content_label)"
    info "Folder   : $BACKUP_DIR"
    echo
    info "Jellyfin is stopped for a moment during each backup (and put"
    info "back to sleep afterwards if AutoSleep had paused it)."
    echo

    if [[ -z "$(get_env_value JELLYFIN_API_KEY)" ]]; then

        warning "No Jellyfin API key set: the backup can't tell whether someone"
        warning "is watching, and could interrupt playback. With a key it waits"
        warning "until playback ends (Dashboard → API Keys → create one)."
        echo

        local api_key
        read -r -p "Jellyfin API key (empty = continue without): " api_key
        [[ -n "$api_key" ]] && save_env_value "JELLYFIN_API_KEY" "$api_key"
        echo

    fi

    ensure_sudo_cached "Enabling AutoBackup (systemd timer)" || { pause; return 1; }

    info "Installing systemd service + timer (needs sudo)..."
    echo

    if ! write_backup_units; then
        error "Failed to write systemd units."
        pause
        return 1
    fi

    sudo systemctl daemon-reload

    if sudo systemctl enable --now "$BACKUP_TIMER_UNIT"; then
        echo
        success "Automatic backups enabled ($(backup_schedule_label))."
        info "If the machine is off when a backup is due, it runs as soon as it's back up."
    else
        error "Failed to start the backup timer."
    fi

    pause
}

backup_cmd_disable() {

    header "Jellyfin AutoBackup"

    echo "Disable Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]]; then
        warning "Automatic backups are not installed."
        pause
        return
    fi

    if ! confirm "Stop and remove the backup timer? (existing backup files are kept)"; then
        return
    fi

    ensure_sudo_cached "Removing the backup timer" || { pause; return; }

    remove_backup_units

    success "Automatic backups disabled. Existing backups were not deleted."

    pause
}

backup_cmd_status() {

    header "Jellyfin AutoBackup"

    echo "Automatic Backups Status"
    echo "────────────────────────────────────────"
    echo

    backup_check_docker_boot_enabled && info "docker.service enabled at boot: yes"
    echo

    if [[ -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]]; then

        if backup_timer_active; then
            echo -e "Timer       ${GREEN}● ACTIVE${RESET}"
        else
            echo -e "Timer       ${RED}● INACTIVE${RESET}"
        fi

        local next
        next="$(systemctl list-timers "$BACKUP_TIMER_UNIT" --no-legend 2>/dev/null | awk '{print $1, $2, $3}')"
        [[ -n "$next" ]] && info "Next run: $next"

    else
        echo -e "Timer       ${DIM}○ NOT INSTALLED${RESET}"
    fi

    echo
    info "Schedule : $(backup_schedule_label)"
    info "Keep     : last $(backup_setting BACKUP_KEEP_LAST 30) backups"
    info "Content  : $(backup_content_label)"
    info "Folder   : $BACKUP_DIR"

    if [[ -n "$(get_env_value JELLYFIN_API_KEY)" ]]; then
        info "Playback : waits for it to end (API key set)"
    else
        warning "Playback : can't be detected (no API key) -- may interrupt it"
    fi

    echo

    if [[ -d "$BACKUP_DIR" ]]; then

        local count last total
        count="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' | wc -l)"
        last="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' -printf '%f\n' 2>/dev/null | sort -r | head -n1)"
        total="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {print s+0}')"

        info "Backups on disk: $count ($(numfmt --to=iec "$total" 2>/dev/null || echo "$total B"))"
        [[ -n "$last" ]] && info "Most recent: $last"

    else
        info "Backups on disk: 0 (folder doesn't exist yet)"
    fi

    echo

    local remote
    remote="$(backup_setting RCLONE_REMOTE)"

    if [[ "$(backup_setting RCLONE_ENABLED 0)" == "1" ]] && [[ -n "$remote" ]]; then
        echo -e "Remote      ${GREEN}● ENABLED${RESET} -> $remote (keep last $(backup_setting RCLONE_KEEP_LAST 10))"
    elif [[ -n "$remote" ]]; then
        echo -e "Remote      ${DIM}○ configured but disabled${RESET} ($remote)"
    else
        echo -e "Remote      ${DIM}○ not configured${RESET}"
    fi

    if [[ -f "$BACKUP_LOG_FILE" ]]; then
        echo
        info "Last log lines:"
        tail -n 5 "$BACKUP_LOG_FILE" | sed 's/^/    /'
    fi

    pause
}

backup_cmd_list() {

    header "Jellyfin AutoBackup"

    echo "Existing Backups"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -d "$BACKUP_DIR" ]]; then
        warning "No backup directory found."
        pause
        return
    fi

    local -a backups
    mapfile -t backups < <(
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' \
            -printf '%f\t%s\n' | sort -r
    )

    if [[ ${#backups[@]} -eq 0 ]]; then
        warning "No backups found."
        pause
        return
    fi

    local entry name size
    for entry in "${backups[@]}"; do
        name="${entry%%$'\t'*}"
        size="${entry##*$'\t'}"
        printf "  %-36s %8s\n" "$name" "$(numfmt --to=iec "$size" 2>/dev/null || echo "${size}B")"
    done

    echo
    info "Total: ${#backups[@]} backup(s) in $BACKUP_DIR"

    pause
}

backup_cmd_prune() {

    header "Jellyfin AutoBackup"

    echo "Prune Old Backups"
    echo "────────────────────────────────────────"
    echo

    info "Keeping the newest $(backup_setting BACKUP_KEEP_LAST 30) backup(s), deleting the rest."
    echo

    if ! confirm "Continue?"; then
        return
    fi

    BACKUP_QUIET=0
    do_prune

    pause
}

backup_cmd_configure() {

    header "Jellyfin AutoBackup"

    echo "Configure Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    local interval start keep new_interval new_start new_keep
    interval="$(backup_setting BACKUP_INTERVAL_HOURS 24)"
    start="$(backup_start_time)"
    keep="$(backup_setting BACKUP_KEEP_LAST 30)"

    info "Current schedule : $(backup_schedule_label)"
    info "Current retention: last $keep backups"
    info "Current content  : $(backup_content_label)"
    echo

    read -r -p "Hours between backups, 1-24 [$interval]: " new_interval
    read -r -p "Time of the first backup of the day, HH:MM [$start]: " new_start
    read -r -p "How many backups to keep [$keep]: " new_keep

    local images_default="n" new_images
    backup_includes_images && images_default="y"
    read -r -p "Include downloaded artwork (posters, fanart, actor photos)? y/n [$images_default]: " new_images
    new_images="${new_images:-$images_default}"

    new_interval="${new_interval:-$interval}"
    new_start="${new_start:-$start}"
    new_keep="${new_keep:-$keep}"

    if ! [[ "$new_interval" =~ ^[0-9]+$ ]] || (( new_interval < 1 || new_interval > 24 )) ||
       ! [[ "$new_start" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] ||
       ! [[ "$new_keep" =~ ^[0-9]+$ ]] || (( new_keep < 1 )); then
        error "Invalid value (hours 1-24, time as HH:MM, keep at least 1)."
        pause
        return 1
    fi

    save_env_value "BACKUP_INTERVAL_HOURS" "$((10#$new_interval))"
    save_env_value "BACKUP_START_TIME" "$new_start"
    save_env_value "BACKUP_KEEP_LAST" "$((10#$new_keep))"

    # Jellyfin's daily tasks follow the backup time (AutoSleep only).
    realign_daily_tasks

    if [[ "$new_images" =~ ^[YySs]$ ]]; then
        save_env_value "BACKUP_IMAGES" "1"
    else
        save_env_value "BACKUP_IMAGES" "0"
    fi

    if [[ -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]]; then

        echo
        info "Rewriting the timer with the new schedule and restarting it..."

        ensure_sudo_cached "Rescheduling the AutoBackup timer" || { pause; return 1; }

        if ! write_backup_units; then
            error "Failed to write systemd units."
            pause
            return 1
        fi

        sudo systemctl daemon-reload
        sudo systemctl restart "$BACKUP_TIMER_UNIT"
        success "Automatic backups reconfigured ($(backup_schedule_label))."

    else
        success "Configuration updated (timer not installed yet)."
    fi

    pause
}

# ============================================================
# Interactive menu
# ============================================================

backup_menu() {

    while true; do

        header "Jellyfin AutoBackup"

        if [[ -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]] && backup_timer_active; then
            echo -e "Timer       ${GREEN}● ACTIVE${RESET}  ($(backup_schedule_label), keeping last $(backup_setting BACKUP_KEEP_LAST 30))"
        elif [[ -f "$SYSTEMD_DIR/$BACKUP_TIMER_UNIT" ]]; then
            echo -e "Timer       ${RED}● INACTIVE${RESET}"
        else
            echo -e "Timer       ${DIM}○ NOT INSTALLED${RESET}"
        fi

        echo
        echo "  1  Enable (install + start automatic backups)"
        echo "  2  Disable (stop + remove the timer)"
        echo
        echo "  3  Status"
        echo "  4  Run backup now"
        echo
        echo "  5  List backups"
        echo "  6  Prune old backups"
        echo
        echo "  7  Configure (schedule / retention / content)"
        echo
        echo "  8  Remote backup (rclone)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) backup_cmd_enable ;;
            2) backup_cmd_disable ;;
            3) backup_cmd_status ;;
            4) backup_cmd_run ;;
            5) backup_cmd_list ;;
            6) backup_cmd_prune ;;
            7) backup_cmd_configure ;;
            8) remote_menu ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

backup_usage() {
    echo "Usage: $(basename "$0") backup [enable|disable|status|run|list|prune|configure|remote]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  enable         install + start the systemd timer"
    echo "  disable        stop + remove the timer (keeps existing backups)"
    echo "  status         show timer status, backup count, recent log"
    echo "  run            take a backup right now, prune + upload (--quiet for systemd/cron)"
    echo "  list           list existing backups with sizes"
    echo "  prune          delete backups beyond the retention count"
    echo "  configure      change schedule (hours / start time) / retention (count) / content"
    echo "  remote         configure/manage remote backup via rclone"
}

backup_dispatch() {

    case "${1:-menu}" in
        menu)      backup_menu ;;
        enable)    backup_cmd_enable ;;
        disable)   backup_cmd_disable ;;
        status)    backup_cmd_status ;;
        run)       backup_cmd_run "${2:-}" ;;
        list)      backup_cmd_list ;;
        prune)     backup_cmd_prune ;;
        configure) backup_cmd_configure ;;
        remote)    remote_menu ;;
        -h|--help) backup_usage ;;
        *)
            error "Unknown command: $1"
            echo
            backup_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: hardware
# ============================================================

hwaccel_label() {

    case "${1:-none}" in
        qsv)    echo "Intel Quick Sync" ;;
        vaapi)  echo "AMD VA-API" ;;
        nvidia) echo "NVIDIA NVENC/NVDEC" ;;
        *)      echo "Disabled" ;;
    esac
}

hardware_menu() {

    while true; do

        header "Jellyfin Hardware"

        local current detected
        current="$(get_hwaccel)"
        detected="$(detect_hwaccel)"

        if [[ -z "$current" || "$current" == "none" ]]; then
            echo -e "Current     ${DIM}○ Disabled${RESET}"
        else
            echo -e "Current     ${GREEN}● $(hwaccel_label "$current")${RESET}"
        fi

        if [[ "$detected" == "none" ]]; then
            echo -e "Detected    ${DIM}○ no supported GPU${RESET}"
        else
            echo -e "Detected    $(hwaccel_label "$detected")"
        fi

        echo
        echo "  1  Configure (Quick Sync / VA-API / NVIDIA / Auto-detect)"
        echo "  2  Apply to Jellyfin (codecs, encoders, tone mapping)"
        echo
        echo "  3  Diagnostics"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) configure_hardware_acceleration ;;
            2) hw_apply_to_jellyfin ;;
            3) diagnose_hardware_acceleration ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

hardware_usage() {
    echo "Usage: $(basename "$0") hardware [configure|apply|diagnose]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  configure      pick or auto-detect hardware acceleration"
    echo "  apply          set up transcoding inside Jellyfin for this GPU"
    echo "  diagnose       check /dev/dri access, ffmpeg processes and log errors"
}

hardware_dispatch() {

    case "${1:-menu}" in
        menu)      hardware_menu ;;
        configure) configure_hardware_acceleration ;;
        apply)     hw_apply_to_jellyfin ;;
        diagnose)  diagnose_hardware_acceleration ;;
        -h|--help) hardware_usage ;;
        *)
            error "Unknown command: $1"
            echo
            hardware_usage
            exit 1
            ;;
    esac
}

# ============================================================
# Status
# ============================================================

status_server() {

    header "Jellyfin Server"

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    echo "Jellyfin Status"
    echo "────────────────────────────────────────"
    echo

    local status

    status="$(
        compose ps \
            --format '{{.State}}|{{.Status}}' \
            jellyfin 2>/dev/null |
        head -n 1
    )"

    if [[ -z "$status" ]]; then

        echo -e "Status      ${RED}● OFFLINE${RESET}"

    elif echo "$status" | grep -q '^running|'; then

        echo -e "Status      ${GREEN}● ONLINE${RESET}"

    elif echo "$status" | grep -q '^paused|'; then

        echo -e "Status      ${YELLOW}◐ SLEEPING${RESET}"

    else

        echo -e "Status      ${RED}● OFFLINE${RESET}"

    fi

    echo

    local media_path

    media_path="$(get_media_path)"

    if [[ -n "$media_path" ]]; then

        if mountpoint -q "$media_path"; then

            echo -e "Media       ${GREEN}● MOUNTED${RESET}"
            echo "Path        $media_path"

        else

            echo -e "Media       ${RED}● NOT MOUNTED${RESET}"
            echo "Path        $media_path"

        fi

    else

        echo -e "Media       ${YELLOW}● NOT CONFIGURED${RESET}"

    fi

    echo

    local hw

    hw="$(get_hwaccel)"

    case "$hw" in

        qsv)
            echo "Hardware    Intel Quick Sync"
            ;;

        vaapi)
            echo "Hardware    AMD VA-API"
            ;;

        nvidia)
            echo "Hardware    NVIDIA NVENC/NVDEC"
            ;;

        *)
            echo "Hardware    Disabled"
            ;;

    esac

    echo

    compose ps 2>/dev/null

    pause
}

# ============================================================
# Start
# ============================================================

start_server() {

    header "Jellyfin Server"

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    echo "Start"
    echo "────────────────────────────────────────"
    echo

    local media_path

    media_path="$(get_media_path)"

    if [[ -z "$media_path" ]]; then

        warning "No media storage is configured."
        echo

        if ! confirm "Start Jellyfin without a media directory?"; then
            return
        fi

    else

        if ! mountpoint -q "$media_path"; then

            error "Media storage is not mounted."
            echo
            echo "  $media_path"
            echo

            warning "Jellyfin may start, but the media libraries will be unavailable."
            echo

            if ! confirm "Start anyway?"; then
                return
            fi

        else

            success "Media storage mounted."

        fi

    fi

    echo

    info "Starting Jellyfin..."

    clear_manual_stop

    if compose_up -d; then

        success "Jellyfin started."

    else

        error "Failed to start Jellyfin."

    fi

    pause
}

# ============================================================
# Stop
# ============================================================

stop_server() {

    header "Jellyfin Server"

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    info "Stopping Jellyfin..."

    wake_if_paused

    if compose stop; then

        # With AutoSleep on, a connection would otherwise start it again.
        mkdir -p "$JELLYFIN_DIR/wake"
        touch "$JELLYFIN_DIR/wake/manual-stop"

        success "Jellyfin stopped."

    else

        error "Failed to stop Jellyfin."

    fi

    pause
}

# ============================================================
# Restart
# ============================================================

restart_server() {

    header "Jellyfin Server"

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    info "Restarting Jellyfin..."

    wake_if_paused
    clear_manual_stop

    if compose restart; then

        success "Jellyfin restarted."

    else

        error "Failed to restart Jellyfin."

    fi

    pause
}

# ============================================================
# Logs
# ============================================================

logs_server() {

    check_jellyfin || return 1
    check_docker || return 1

    info "Press Ctrl+C to go back to the menu."
    echo

    # The handler (not an ignore) keeps the menu alive; docker compose still
    # gets the default SIGINT and stops following.
    trap ':' INT
    compose logs -f --tail=100 jellyfin
    trap - INT
}

# ============================================================
# Backup
# ============================================================

# One archive per backup: backups/jellyfin-<timestamp>.tar.gz with
# config/ (database: users, libraries, watch history; settings,
# plugins, downloaded artwork), .env and the compose files.
# Jellyfin is stopped while its files are copied -- its database is
# SQLite, and a copy taken mid-write can come out corrupt -- then
# started again (and put back to sleep if AutoSleep had it paused).
# The archive holds the AutoSleep API key: mode 600.

BACKUP_LOG_FILE="$SCRIPT_DIR/.jellyfin-backup.log"
BACKUP_PLAYBACK_WAIT_MIN=180

as_root() {
    # Reading Jellyfin's files. They belong to the user once Jellyfin runs
    # as that user; older installs (root-owned files) go through sudo.
    if [[ $EUID -eq 0 ]] || jellyfin_runs_as_user; then
        "$@"
    else
        sudo "$@"
    fi
}

backup_owner() {
    # Backups belong to whoever owns the script folder, even when the
    # root-run timer creates them.
    stat -c '%u:%g' "$SCRIPT_DIR" 2>/dev/null
}

backup_setting() {
    # $1 = .env key, $2 = default.
    local v
    v="$(get_env_value "$1")"
    echo "${v:-$2}"
}

# AutoSleep / AutoBackup settings in the .env: never part of a backup,
# they belong to each machine (timeouts, schedule, retention, rclone).
SCHED_ENV_KEYS='^(WAKE_[A-Z_]+|BACKUP_[A-Z_]+|RCLONE_[A-Z_]+)='

backup_includes_images() {
    # 0 (default) = user data only: database, settings, plugins.
    # 1 = also the downloaded artwork and trickplay previews, which can
    #     be many GB and are downloaded/generated again by Jellyfin.
    [[ "$(backup_setting BACKUP_IMAGES 0)" == "1" ]]
}

backup_content_label() {
    if backup_includes_images; then
        echo "full (user data + downloaded artwork)"
    else
        echo "user data only (no downloaded artwork)"
    fi
}

backup_log_message() {
    logger -t jellyfin-backup "$1" 2>/dev/null || true
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $1" >> "$BACKUP_LOG_FILE"
    if [[ $EUID -eq 0 ]]; then
        chown "$(backup_owner)" "$BACKUP_LOG_FILE" 2>/dev/null || true
    fi
    return 0
}

bk_say() {
    # Runs its arguments unless the backup is in quiet (systemd) mode.
    [[ "$BACKUP_QUIET" == "1" ]] || "$@"
}

jellyfin_api_port() {
    # Read from the compose file -- what Docker actually publishes -- not
    # from the AutoSleep setting, which can disagree with it (e.g. right
    # after a restore).
    if grep -q "\"127.0.0.1:$WAKE_INTERNAL_PORT:8096\"" "$COMPOSE_FILE" 2>/dev/null; then
        echo "$WAKE_INTERNAL_PORT"
    else
        echo "8096"
    fi
}

jf_api() {

    # $1 = method, $2 = path (+ query), $3 = optional JSON body.
    # Authenticates with the API key in the Authorization header (the
    # old ?api_key= parameter is disabled since Jellyfin 12).

    local key
    key="$(get_env_value JELLYFIN_API_KEY)"
    [[ -n "$key" ]] || return 1

    local args=(-fsS --max-time 30 -X "$1"
        -H "Authorization: MediaBrowser Token=\"$key\""
        -H "Content-Type: application/json")

    [[ -n "${3:-}" ]] && args+=(--data "$3")

    curl "${args[@]}" "http://127.0.0.1:$(jellyfin_api_port)$2"
}

jellyfin_playing_count() {
    # Prints how many sessions are playing something right now, or
    # fails if that can't be known (no API key, Jellyfin not answering).
    local key json
    key="$(get_env_value JELLYFIN_API_KEY)"
    [[ -n "$key" ]] || return 1

    json="$(jf_api GET /Sessions 2>/dev/null)" || return 1

    if command -v jq >/dev/null 2>&1; then
        jq '[.[] | select(.NowPlayingItem != null)] | length' <<< "$json" 2>/dev/null || echo 0
    else
        { grep -o '"NowPlayingItem":{' <<< "$json" || true; } | wc -l
    fi
}

jellyfin_running_tasks() {
    # Prints how many of Jellyfin's scheduled tasks are running right now
    # (library scan, trickplay, artwork...), or fails if unknown.
    local json
    json="$(jf_api GET /ScheduledTasks 2>/dev/null)" || return 1
    if command -v jq >/dev/null 2>&1; then
        jq '[.[] | select(.State == "Running")] | length' <<< "$json" 2>/dev/null || echo 0
    else
        { grep -o '"State":"Running"' <<< "$json" || true; } | wc -l
    fi
}

jellyfin_busy_count() {
    # Playback sessions + running tasks: what a backup must not cut short.
    local playing tasks
    playing="$(jellyfin_playing_count)" || return 1
    tasks="$(jellyfin_running_tasks)" || tasks=0
    echo $(( playing + tasks ))
}

wait_for_jellyfin() {
    local i
    for i in $(seq 1 90); do
        if curl -fsS --max-time 2 "http://127.0.0.1:$(jellyfin_api_port)/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

do_backup() {

    # $1 = 1 for quiet (systemd) mode.
    # $2 = 1 for a full AutoBackup cycle (prune + remote upload).
    # Returns 0 on success, 1 on failure, 2 when skipped because
    # someone kept watching. Leaves the archive path in BACKUP_FILE.

    local quiet="${1:-0}" cycle="${2:-0}"

    BACKUP_QUIET="$quiet"
    BACKUP_FILE=""

    if ! acquire_lock; then
        backup_log_message "Skipped: another Jellyfin Manager operation was running."
        bk_say error "Another Jellyfin Manager operation is running. Try again in a minute."
        return 2
    fi

    if [[ ! -f "$COMPOSE_FILE" ]] || [[ ! -d "$JELLYFIN_DIR/config" ]]; then
        backup_log_message "Skipped: Jellyfin is not installed."
        bk_say error "Jellyfin is not installed."
        return 1
    fi

    local state count waited=0
    state="$(container_state)"

    # Never stop Jellyfin under someone who is watching something, or in
    # the middle of one of its scheduled tasks.
    if [[ "$state" == "running" ]] && count="$(jellyfin_busy_count)"; then

        if [[ "$quiet" == "1" ]]; then

            while (( count > 0 )); do

                if (( waited >= BACKUP_PLAYBACK_WAIT_MIN )); then
                    backup_log_message "Skipped: playback or tasks still in progress after ${BACKUP_PLAYBACK_WAIT_MIN}min."
                    return 2
                fi

                if (( waited == 0 )); then
                    backup_log_message "Waiting: $count playback session(s) / running task(s)."
                fi

                sleep 600
                waited=$((waited + 10))
                count="$(jellyfin_busy_count)" || count=0

            done

            state="$(container_state)"

        elif (( count > 0 )); then

            warning "Jellyfin is busy right now: $count playback session(s) / running task(s)."
            warning "The backup stops Jellyfin for a moment and will interrupt them."
            echo

            if ! confirm "Back up anyway?"; then
                return 1
            fi

            echo

        fi

    elif [[ "$state" == "running" ]] && [[ "$quiet" == "1" ]]; then

        backup_log_message "Note: could not check for active playback (no API key set)."

    fi

    mkdir -p "$BACKUP_DIR"
    if [[ $EUID -eq 0 ]]; then
        chown "$(backup_owner)" "$BACKUP_DIR" 2>/dev/null || true
    fi

    BACKUP_FILE="$BACKUP_DIR/jellyfin-$(date +%F_%H-%M-%S).tar.gz"

    local items=() item
    for item in config docker-compose.yml docker-compose.override.yml; do
        [[ -e "$JELLYFIN_DIR/$item" ]] && items+=("$item")
    done

    # The .env goes in without the AutoSleep / AutoBackup settings.
    local env_stage
    env_stage="$(mktemp -d)"
    if [[ -f "$ENV_FILE" ]]; then
        grep -vE "$SCHED_ENV_KEYS" "$ENV_FILE" > "$env_stage/.env" || true
    fi

    if [[ "$state" == "running" ]] || [[ "$state" == "paused" ]]; then
        bk_say info "Stopping Jellyfin for a consistent copy..."
        hold_jellyfin
        [[ "$state" == "paused" ]] && docker unpause jellyfin >/dev/null 2>&1
        compose stop jellyfin >/dev/null 2>&1
    fi

    bk_say info "Creating backup..."

    local ok=0

    # config/metadata holds artwork, actor photos, chapter images and
    # trickplay (config/data/metadata in some image layouts).
    local excludes=(--exclude='config/log')
    if ! backup_includes_images; then
        excludes+=(--exclude='config/metadata' --exclude='config/data/metadata')
    fi

    bk_say info "Content: $(backup_content_label)"

    local env_part=()
    [[ -f "$env_stage/.env" ]] && env_part=(-C "$env_stage" .env)

    if as_root tar -czf "$BACKUP_FILE" "${excludes[@]}" -C "$JELLYFIN_DIR" "${items[@]}" "${env_part[@]}" 2>/dev/null &&
       as_root test -s "$BACKUP_FILE"; then
        as_root chmod 600 "$BACKUP_FILE"
        as_root chown "$(backup_owner)" "$BACKUP_FILE"
        ok=1
    else
        as_root rm -f "$BACKUP_FILE"
    fi

    rm -rf -- "$env_stage"

    if [[ "$state" == "running" ]] || [[ "$state" == "paused" ]]; then

        bk_say info "Starting Jellyfin again..."
        compose start jellyfin >/dev/null 2>&1
        release_jellyfin

        # It was asleep: let it finish starting, then back to sleep.
        # The marker tells the AutoSleep wake proxy to wake it on the next
        # connection (see wake-relay.sh).
        if [[ "$state" == "paused" ]] && wait_for_jellyfin; then
            [[ -d "$JELLYFIN_DIR/wake" ]] && touch "$JELLYFIN_DIR/wake/asleep" 2>/dev/null
            docker pause jellyfin >/dev/null 2>&1
        fi

    fi

    if [[ "$ok" -ne 1 ]]; then
        BACKUP_FILE=""
        backup_log_message "Backup FAILED."
        bk_say error "Backup failed."
        return 1
    fi

    backup_log_message "Backup created: $(basename "$BACKUP_FILE") ($(du -h "$BACKUP_FILE" | cut -f1))"
    bk_say success "Backup completed."
    bk_say echo
    bk_say echo "  $BACKUP_FILE"

    if [[ "$cycle" == "1" ]]; then

        do_prune

        if [[ "$(backup_setting RCLONE_ENABLED 0)" == "1" ]] &&
           [[ -n "$(backup_setting RCLONE_REMOTE)" ]]; then
            do_remote_upload "$BACKUP_FILE"
        fi

    fi

    return 0
}

do_prune() {

    [[ -d "$BACKUP_DIR" ]] || return 0

    local keep
    keep="$(backup_setting BACKUP_KEEP_LAST 30)"

    local -a backups
    mapfile -t backups < <(
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' \
            -printf '%f\n' | sort -r
    )

    [[ ${#backups[@]} -le "$keep" ]] && return 0

    local f
    for f in "${backups[@]:$keep}"; do
        rm -f "$BACKUP_DIR/$f"
        backup_log_message "Pruned old backup: $f"
    done

    bk_say info "Pruned $(( ${#backups[@]} - keep )) old backup(s), keeping the newest $keep."

    return 0
}

server_backup() {

    header "Jellyfin Server"

    echo "Backup"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || { pause; return; }
    check_docker || { pause; return; }
    jellyfin_runs_as_user || ensure_sudo_cached "The backup (it reads Jellyfin's files, owned by root)" || { pause; return; }

    info "Jellyfin is stopped for a moment while its files are copied."
    echo

    do_backup 0 0

    pause
}

# ============================================================
# Restore (Server > Restore and Setup > Install > Restore)
# ============================================================

restore_cleanup() {
    if [[ -n "$RESTORE_DIR" ]]; then
        chmod -R u+rwX -- "$RESTORE_DIR" 2>/dev/null
        rm -rf -- "$RESTORE_DIR" 2>/dev/null || sudo rm -rf -- "$RESTORE_DIR"
    fi
    RESTORE_DIR=""
}

restore_pick_local() {

    local archives name size choice

    while true; do

        echo
        mapfile -t archives < <(
            find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' \
                -printf '%f\n' 2>/dev/null | sort -r
        )

        if [[ ${#archives[@]} -eq 0 ]]; then

            warning "No backups found in:"
            echo "  $BACKUP_DIR"
            echo
            info "Copy a file named jellyfin-<date>.tar.gz into that folder,"
            info "then refresh."
            echo
            echo "  1  Refresh"
            echo
            echo "  0  Back"
            echo

            read -r -p "Select: " choice || exit 0
            case "$choice" in
                1) continue ;;
                0) return 1 ;;
                *) error "Invalid selection." ;;
            esac
            continue

        fi

        local i=1
        for name in "${archives[@]}"; do
            size="$(du -h "$BACKUP_DIR/$name" | cut -f1)"
            echo "  $i  $name  ($size)"
            i=$((i + 1))
        done

        echo
        echo "  r  Refresh"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" == "r" ]] || [[ "$choice" == "R" ]]; then
            continue
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#archives[@]} )); then
            RESTORE_ARCHIVE="$BACKUP_DIR/${archives[$((choice - 1))]}"
            return 0
        else
            error "Invalid selection."
        fi

    done
}

restore_pick_cloud() {

    if ! type -P rclone >/dev/null 2>&1; then

        warning "rclone is not installed."

        if confirm "Install it now?"; then
            install_rclone
        fi

        type -P rclone >/dev/null 2>&1 || { error "rclone is still not available."; return 1; }

    fi

    if [[ -z "$(rclone listremotes 2>/dev/null)" ]]; then

        warning "rclone has no remotes configured yet."

        if confirm "Run rclone's setup wizard now?"; then
            rclone config
        fi

        [[ -n "$(rclone listremotes 2>/dev/null)" ]] || { error "No rclone remote available."; return 1; }

    fi

    local saved remote
    saved="$(backup_setting RCLONE_REMOTE)"

    pick_rclone_remote "${saved%%:*}" || return 1

    if [[ "${saved%%:*}" == "$PICKED_REMOTE" && "$saved" == *:?* ]]; then
        remote="$PICKED_REMOTE:$(pick_rclone_folder "${saved#*:}")"
    else
        remote="$PICKED_REMOTE:$(pick_rclone_folder "$RCLONE_DEFAULT_FOLDER")"
    fi

    info "Looking for backups in $remote ..."

    local raw
    if ! raw="$(JFM_CALL_TIMEOUT=60 rclone lsf "$remote" --files-only --format "tsp" --separator "|" 2>&1)"; then
        error "Could not list $remote. rclone says:"
        printf '%s\n' "$raw" | grep -E 'ERROR|CRITICAL|error' |
            sed -E 's/^[0-9\/]+ [0-9:]+ //' | tail -n 3 | sed 's/^/    /'
        return 1
    fi

    local -a items
    mapfile -t items < <(
        awk -F'|' '$3 ~ /^jellyfin-.*\.tar\.gz$/' <<< "$raw" | sort -t'|' -k3 -r
    )

    if [[ ${#items[@]} -eq 0 ]]; then
        warning "No jellyfin-*.tar.gz files in $remote."
        return 1
    fi

    local i=1 item t sz n
    echo
    for item in "${items[@]}"; do
        IFS="|" read -r t sz n <<< "$item"
        echo "  $i  $n  ($(numfmt --to=iec "$sz" 2>/dev/null || echo "$sz B"), $t)"
        i=$((i + 1))
    done

    echo
    echo "  0  Back"
    echo

    local choice
    read -r -p "Select: " choice || exit 0

    [[ "$choice" == "0" ]] && return 1

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#items[@]} )); then
        error "Invalid selection."
        return 1
    fi

    IFS="|" read -r t sz n <<< "${items[$((choice - 1))]}"

    mkdir -p "$BACKUP_DIR"

    info "Downloading $n ..."

    if ! rclone copyto "${remote%/}/$n" "$BACKUP_DIR/$n" 2>/dev/null || [[ ! -s "$BACKUP_DIR/$n" ]]; then
        error "Download failed."
        rm -f "$BACKUP_DIR/$n"
        return 1
    fi

    chmod 600 "$BACKUP_DIR/$n" 2>/dev/null
    success "Saved to $BACKUP_DIR/$n"

    RESTORE_ARCHIVE="$BACKUP_DIR/$n"
    return 0
}

restore_load() {

    # $1 = archive. Checks it, extracts it to a staging folder, shows
    # what it holds and asks for confirmation. Leaves RESTORE_DIR set
    # on success, empty otherwise.

    local archive="$1" list stage name created

    RESTORE_DIR=""

    if ! list="$(tar -tzf "$archive" 2>/dev/null)"; then
        error "Could not read $(basename "$archive") (damaged, or not a .tar.gz)."
        return 1
    fi

    if grep -qE '(^/|(^|/)\.\.(/|$))' <<< "$list"; then
        error "That archive contains unsafe paths -- not using it."
        return 1
    fi

    if ! grep -qE '^(\./)?config/' <<< "$list"; then
        error "Not a Jellyfin Manager backup (no config/ folder inside)."
        return 1
    fi

    # Extracted as the user: every file comes out owned by them, even from
    # backups taken while Jellyfin ran as root. Staged next to the Jellyfin
    # folder so putting it in place is a plain rename.
    stage="$(mktemp -d "$SCRIPT_DIR/.restore.XXXXXX")" || { error "Could not create a staging folder."; return 1; }

    if ! tar -xzf "$archive" -C "$stage" --no-same-owner 2>/dev/null; then
        error "Could not extract the backup."
        chmod -R u+rwX -- "$stage" 2>/dev/null
        rm -rf -- "$stage"
        return 1
    fi

    chmod -R u+rwX -- "$stage" 2>/dev/null

    RESTORE_DIR="$stage"

    local env_media
    env_media="$(grep -E '^MEDIA_PATH=' "$stage/.env" 2>/dev/null | tail -n1 | cut -d= -f2-)"

    name="$(basename "$archive")"
    created="unknown"

    if [[ "$name" =~ ^jellyfin-([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2})\.tar\.gz$ ]]; then
        created="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}:${BASH_REMATCH[4]}"
    fi

    echo
    echo "Backup"
    echo "────────────────────────────────────────"
    info "File       : $name ($(du -h "$archive" | cut -f1))"
    info "Created    : $created"
    info "Media path : ${env_media:-not set}"
    info "Hardware   : not restored (detected again on this machine)"
    echo

    if ! confirm "Restore this backup?"; then
        restore_cleanup
        return 1
    fi

    return 0
}

restore_choose() {

    # Picks and loads a backup. Returns 1 only if the user goes Back.

    RESTORE_DIR=""

    local choice

    while true; do

        echo
        echo "Where is the backup?"
        echo
        echo "  1  A file in the backups folder"
        echo "  2  The cloud (rclone)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) restore_pick_local || continue ;;
            2) restore_pick_cloud || continue ;;
            0) return 1 ;;
            *) error "Invalid selection."; continue ;;
        esac

        restore_load "$RESTORE_ARCHIVE" && return 0

    done
}

restore_apply() {

    # Puts the loaded backup (RESTORE_DIR) in place. Jellyfin is left
    # stopped; the caller starts it.

    local stage="$RESTORE_DIR" current_wake ts

    if [[ -z "$stage" ]] || [[ ! -d "$stage/config" ]]; then
        error "Nothing to restore."
        return 1
    fi

    lock_or_fail || { restore_cleanup; return 1; }

    current_wake="$(get_env_value WAKE_ENABLED)"
    ts="$(date +%F_%H-%M-%S)"

    mkdir -p "$JELLYFIN_DIR"

    if container_exists; then
        info "Stopping Jellyfin..."
        [[ "$(container_state)" == "paused" ]] && docker unpause jellyfin >/dev/null 2>&1
        compose down >/dev/null 2>&1
    fi

    if [[ -d "$JELLYFIN_DIR/config" ]]; then

        # Only a configuration from the root days needs sudo here.
        local -a priv=()
        if foreign_files_in "$JELLYFIN_DIR/config"; then
            ensure_sudo_cached "Setting aside the current configuration (owned by root)" || { restore_cleanup; return 1; }
            priv=(sudo)
        fi

        if [[ -n "$("${priv[@]}" ls -A "$JELLYFIN_DIR/config" 2>/dev/null)" ]]; then
            "${priv[@]}" mv -- "$JELLYFIN_DIR/config" "$JELLYFIN_DIR/config.pre-restore-$ts"
            info "Previous configuration kept in: $JELLYFIN_DIR/config.pre-restore-$ts"
        else
            "${priv[@]}" rm -rf -- "$JELLYFIN_DIR/config"
        fi

    fi

    if ! mv -- "$stage/config" "$JELLYFIN_DIR/config"; then
        error "Could not put the restored configuration in place."
        restore_cleanup
        return 1
    fi

    # AutoSleep / AutoBackup settings are never taken from a backup (older
    # backups may still carry them): this machine keeps its own.
    local local_sched=""
    [[ -f "$ENV_FILE" ]] && local_sched="$(grep -E "$SCHED_ENV_KEYS" "$ENV_FILE" || true)"

    if [[ -f "$stage/.env" ]]; then
        grep -vE "$SCHED_ENV_KEYS" "$stage/.env" > "$ENV_FILE" || true
    fi

    if [[ -n "$local_sched" ]]; then
        printf '%s\n' "$local_sched" >> "$ENV_FILE"
    fi

    secure_env_file

    # This machine's own state wins over the backup's for these.
    save_env_value "WAKE_ENABLED" "${current_wake:-false}"
    configure_timezone >/dev/null

    # The compose files are rebuilt for this machine rather than copied:
    # current template, this machine's ports and GPU group.
    create_compose_file >/dev/null
    [[ "$current_wake" == "true" ]] && set_compose_port_mapping "wake"

    # Hardware acceleration is never carried over: it depends on this
    # machine's GPU. Detect it here, as a new install does...
    local hw
    save_env_value "HW_DEVICE" ""
    hw="$(detect_hwaccel)"

    if create_hardware_compose_override "$hw" >/dev/null 2>&1; then
        save_hwaccel "$hw"
    else
        hw="none"
        save_hwaccel "none"
        create_hardware_compose_override "none" >/dev/null
    fi

    # ...and switch off Jellyfin's own setting, whose codec list was made
    # for the old GPU and can break playback on a different one.
    local encoding
    encoding="$(find "$JELLYFIN_DIR/config" -maxdepth 2 -name encoding.xml 2>/dev/null | head -n1)"

    if [[ -n "$encoding" ]]; then
        sed -i 's|<HardwareAccelerationType>[^<]*</HardwareAccelerationType>|<HardwareAccelerationType>none</HardwareAccelerationType>|' "$encoding"
    fi

    local hw_note
    if [[ "$hw" == "none" ]]; then
        hw_note="no supported GPU found on this machine"
    else
        hw_note="$(hwaccel_label "$hw") detected on this machine"
    fi

    local had_images=0
    if [[ -d "$JELLYFIN_DIR/config/metadata" || -d "$JELLYFIN_DIR/config/data/metadata" ]]; then
        had_images=1
    fi

    restore_cleanup

    # Backups taken while Jellyfin ran as root hold root-owned files.
    ensure_puid_env
    give_files_to_owner "$JELLYFIN_DIR/config" "$JELLYFIN_DIR/cache" "$JELLYFIN_DIR/transcodes"

    success "Configuration restored (users, libraries, watch history, settings)."

    info "Hardware acceleration: not restored ($hw_note)."

    if [[ "$hw" != "none" ]]; then
        info "Once Jellyfin is running, Hardware > Apply to Jellyfin sets it up for this GPU."
    fi

    RESTORE_NO_ARTWORK=0
    if [[ "$had_images" -eq 0 ]]; then
        RESTORE_NO_ARTWORK=1
        info "This backup has no downloaded artwork (posters, actor photos);"
        info "it can be downloaded again once Jellyfin runs."
    fi

    local media
    media="$(get_media_path)"

    if [[ -n "$media" ]] && ! mountpoint -q "$media"; then
        warning "The backup's media path isn't mounted here: $media"
        info "Mount the disk, or set the path in Media, so the libraries show up."
    fi

    info "If the folders on the disk are organized differently now, use"
    info "Media > Libraries to point each library at its new folders."

    return 0
}

server_restore() {

    header "Jellyfin Server"

    echo "Restore"
    echo "────────────────────────────────────────"
    echo

    check_jellyfin || { pause; return; }
    check_docker || { pause; return; }

    warning "Restoring replaces the current configuration (users, libraries,"
    warning "watch history, settings). The current one is kept aside first."

    restore_choose || return

    echo

    if ! restore_apply; then
        pause
        return
    fi

    echo
    info "Starting Jellyfin..."

    clear_manual_stop

    if compose_up -d; then
        success "Jellyfin started with the restored configuration."
    else
        error "Failed to start Jellyfin."
        pause
        return
    fi

    offer_artwork_refresh

    if [[ "$(get_hwaccel)" != "none" ]]; then
        echo
        if confirm "Set up hardware transcoding in Jellyfin for this GPU now?"; then
            info "Waiting for Jellyfin to start..."
            wait_for_jellyfin
            hw_apply_to_jellyfin
            return
        fi
    fi

    pause
}

# ============================================================
# Update
# ============================================================

update_server() {

    header "Jellyfin Setup"

    echo "Update"
    echo "────────────────────────────────────────"
    echo

    # The main menu's background check uses git too: let it finish.
    update_check_wait

    # First the script itself: if it updates, it re-opens and comes back
    # here (JFM_SELF_UPDATED set) to carry on.
    if [[ -n "${JFM_SELF_UPDATED:-}" ]]; then
        unset JFM_SELF_UPDATED
        success "Script updated."
    else
        self_update_run
    fi
    echo

    # Not installed: only the script could be updated.
    if [[ ! -f "$COMPOSE_FILE" ]]; then
        pause
        return
    fi

    check_jellyfin || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    # Then Jellyfin's image: asked, when there's a new one (or when it
    # can't be told without downloading).
    local remote locals
    remote="$(jellyfin_remote_digest)"
    locals="$(jellyfin_local_digests)"

    if [[ -n "$remote" && -n "$locals" ]] && grep -qxF "$remote" <<< "$locals"; then
        success "Jellyfin is up to date."
        pause
        return
    fi

    jellyfin_show_update "$remote"
    echo

    local rc=0
    update_ask "Jellyfin now" jellyfin_release_notes "$JELLYFIN_OLD_VERSION" "$JELLYFIN_NEW_VERSION" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        [[ "$rc" -eq 1 ]] && info "Jellyfin update skipped."
        pause
        return
    fi
    echo

    lock_or_fail || { pause; return; }

    # Image in use before the pull: removed afterwards if a new one came,
    # so every update doesn't leave ~1 GB of old image behind.
    local old_id new_id
    old_id="$(docker image inspect -f '{{.Id}}' "$JELLYFIN_IMAGE" 2>/dev/null)"

    info "Pulling latest Jellyfin image..."

    if ! compose pull jellyfin; then

        error "Failed to download the latest Jellyfin image."
        pause
        return

    fi

    echo

    new_id="$(docker image inspect -f '{{.Id}}' "$JELLYFIN_IMAGE" 2>/dev/null)"

    if [[ -n "$old_id" && "$old_id" == "$new_id" ]] &&
       [[ "$(container_state)" == "running" || "$(container_state)" == "paused" ]]; then
        success "Jellyfin is already up to date."
        pause
        return
    fi

    info "Recreating Jellyfin..."

    wake_if_paused
    clear_manual_stop

    if compose_up -d jellyfin; then

        success "Jellyfin updated successfully."

        if [[ -n "$old_id" && "$old_id" != "$new_id" ]] &&
           docker image rm "$old_id" >/dev/null 2>&1; then
            info "Old image removed."
        fi

    else

        error "Failed to recreate Jellyfin."

    fi

    pause
}

# ============================================================
# Install
# ============================================================

install_server() {

    header "Jellyfin Setup"

    echo "Install"
    echo "────────────────────────────────────────"
    echo

    if [[ -f "$COMPOSE_FILE" ]]; then

        warning "Jellyfin already exists."
        echo
        echo "  $JELLYFIN_DIR"

        pause
        return

    fi


    local install_mode=""

    while [[ -z "$install_mode" ]]; do

        echo "  1  New install"
        echo "  2  Restore from a backup"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " install_mode || exit 0

        case "$install_mode" in
            1)
                install_mode="new"
                ;;
            2)
                install_mode="restore"
                echo
                info "Restore brings back users, libraries, watch history and settings"
                info "from a backup (jellyfin-<date>.tar.gz)."
                if ! restore_choose; then
                    install_mode=""
                    echo
                fi
                ;;
            0)
                return
                ;;
            *)
                error "Invalid selection."
                install_mode=""
                echo
                ;;
        esac

    done

    echo

    if ! install_dependencies; then

        restore_cleanup
        pause
        return

    fi

    echo

    mkdir -p "$JELLYFIN_DIR"

    prepare_directories

    configure_timezone

    echo

    info "Creating Docker Compose configuration..."

    create_compose_file

    echo

    if [[ "$install_mode" == "restore" ]]; then

        info "Restoring the backup..."
        echo

        if ! restore_apply; then
            pause
            return
        fi

    else

        if [[ -d "$JELLYFIN_DIR/config" ]] &&
           { foreign_files_in "$JELLYFIN_DIR/config" || [[ -n "$(ls -A "$JELLYFIN_DIR/config" 2>/dev/null)" ]]; }; then
            info "Existing Jellyfin configuration found — it will be reused."
            give_files_to_owner "$JELLYFIN_DIR/config" "$JELLYFIN_DIR/cache" "$JELLYFIN_DIR/transcodes"
        fi

        if [[ -z "$(get_media_path)" ]]; then
            save_media_path "/mnt/jellyfin-media"
        fi

        local detected_hwaccel
        detected_hwaccel="$(detect_hwaccel)"

        info "Auto-detected hardware acceleration: $detected_hwaccel"

        if create_hardware_compose_override "$detected_hwaccel"; then
            save_hwaccel "$detected_hwaccel"
        else
            save_hwaccel "none"
            create_hardware_compose_override "none"
        fi

    fi

    echo

    info "Pulling Jellyfin image..."

    if ! compose pull; then

        error "Failed to pull Jellyfin image."

        pause
        return

    fi

    echo

    success "Jellyfin installation completed."

    echo
    echo "Jellyfin directory:"
    echo
    echo "  $JELLYFIN_DIR"
    echo

    info "Next steps:"
    echo
    echo "  1. Configure your media storage."
    echo "  2. Configure hardware acceleration if desired."
    echo "  3. Start Jellyfin."
    echo "  4. Configure Movies and TV Shows from the Jellyfin interface."
    echo

    if confirm "Start Jellyfin now?"; then

        start_server

        if [[ "${RESTORE_NO_ARTWORK:-0}" -eq 1 ]]; then
            offer_artwork_refresh
            pause
        fi

    else

        [[ "${RESTORE_NO_ARTWORK:-0}" -eq 1 ]] && info "Once it runs, Media > Refresh images downloads the artwork again."
        info "Jellyfin remains OFFLINE."
        pause

    fi
}

# ============================================================
# Uninstall
# ============================================================

human_age() {

    local secs=$(( $(date +%s) - $1 ))

    if (( secs < 3600 )); then
        echo "$(( secs / 60 ))min ago"
    elif (( secs < 86400 )); then
        echo "$(( secs / 3600 ))h ago"
    else
        echo "$(( secs / 86400 ))d ago"
    fi
}

show_last_backups_before_delete() {

    # Shown before anything is deleted: the newest backup actually on
    # disk, and the newest one actually on the rclone remote (queried
    # live, not taken from the log), so it's clear what survives.

    local newest="" newest_name="" size mtime remote

    echo "Last backups"
    echo "────────────────────────────────────────"

    # --- Local -------------------------------------------------

    if [[ -d "$BACKUP_DIR" ]]; then
        newest="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' -size +0 2>/dev/null | sort -r | head -n1)"
    fi

    if [[ -n "$newest" ]]; then

        newest_name="$(basename "$newest")"
        size="$(du -h "$newest" | cut -f1)"
        mtime="$(stat -c %Y "$newest" 2>/dev/null)"

        info "Local : $newest_name  ($size, $(date -d "@$mtime" '+%Y-%m-%d %H:%M' 2>/dev/null), $(human_age "$mtime"))"
        echo "        in $BACKUP_DIR"
        echo "        (you choose at the end whether to keep it)"

    else

        warning "Local : no backups found in $BACKUP_DIR"

    fi

    # --- Remote ------------------------------------------------

    remote="$(backup_setting RCLONE_REMOTE)"

    if [[ -z "$remote" ]]; then

        warning "Remote: not configured -- there is no copy outside this machine."

    elif ! type -P rclone >/dev/null 2>&1; then

        warning "Remote: $remote is configured but rclone is not installed -- can't check it."

    else

        local raw rc listing remote_time remote_size remote_name

        raw="$(JFM_CALL_TIMEOUT=30 rclone lsf "$remote" --files-only --format "tsp" --separator "|" 2>/dev/null)"
        rc=$?

        listing="$(awk -F'|' '$3 ~ /^jellyfin-.*\.tar\.gz$/' <<< "$raw" | sort -t'|' -k3 -r)"

        if [[ "$rc" -ne 0 ]]; then

            warning "Remote: could not query $remote (offline or not authorized?) -- not verified."

            local logged
            logged="$(grep "Uploaded to remote:" "$BACKUP_LOG_FILE" 2>/dev/null | tail -n1)"
            [[ -n "$logged" ]] && echo "        last upload in the log (not verified): $logged"

        elif [[ -z "$listing" ]]; then

            warning "Remote: $remote is reachable but has no backups."

        else

            IFS="|" read -r remote_time remote_size remote_name <<< "$(head -n1 <<< "$listing")"

            info "Remote: $remote_name  ($(numfmt --to=iec "$remote_size" 2>/dev/null || echo "${remote_size} B"), $remote_time)"
            echo "        at $remote  (verified now)"

            if [[ -n "$newest_name" ]] && [[ "$remote_name" != "$newest_name" ]]; then
                if grep -q "|$newest_name\$" <<< "$listing"; then
                    echo "        the newest local backup is also on the remote."
                else
                    warning "The newest local backup ($newest_name) is NOT on the remote."
                fi
            elif [[ -n "$newest_name" ]]; then
                echo "        it matches the newest local backup."
            fi

        fi

    fi

    echo
}

# ------------------------------------------------------------
# Uninstall: everything this script ever put on the system
# ------------------------------------------------------------

FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
JELLYFIN_IMAGE="jellyfin/jellyfin"

fstab_entries_to_remove() {

    # $1 = media path (may be empty). Prints the mount points of the
    # /etc/fstab entries this script added: those under its marker line,
    # and (installs older than the marker) its exact signature --
    # "UUID=... <mp> <fs> defaults,nofail,x-systemd.automount 0 0" --
    # on the media path or a parent of it. Entries the user wrote by hand
    # are never matched.
    [[ -r "$FSTAB_FILE" ]] || return 0

    awk -v marker="$FSTAB_MARKER" -v media="$1" '
        $0 == marker { take = 1; next }
        /^[[:space:]]*#/ || NF == 0 { take = 0; next }
        {
            ours = take
            if ($1 ~ /^UUID=/ && $4 == "defaults,nofail,x-systemd.automount" &&
                $5 == "0" && $6 == "0" && media != "" &&
                (media == $2 || index(media, $2 "/") == 1)) ours = 1
            if (ours) print $2
            take = 0
        }
    ' "$FSTAB_FILE"
}

remove_fstab_entries() {

    # $@ = mount points. Unmounts each one and removes its line (and the
    # marker above it) from /etc/fstab, then removes the empty mount
    # point folder. The files on the disk itself are never touched.
    local mp unit tmp before after

    [[ $# -gt 0 ]] || return 0

    for mp in "$@"; do

        info "Unmounting $mp..."
        unit="$(systemd-escape -p --suffix=mount "$mp" 2>/dev/null)"

        if [[ -n "$unit" ]]; then
            sudo systemctl stop "${unit%.mount}.automount" 2>/dev/null || true
            sudo systemctl stop "$unit" 2>/dev/null || true
        fi

        if mountpoint -q "$mp" 2>/dev/null && ! sudo umount "$mp" 2>/dev/null; then
            warning "$mp is busy and stays mounted until the next reboot."
        fi

    done

    tmp="$(mktemp)" || return 1

    awk -v marker="$FSTAB_MARKER" -v list="$(printf '%s\n' "$@")" '
        BEGIN { n = split(list, a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") drop[a[i]] = 1 }
        $0 == marker { pending = $0; next }
        {
            if (!/^[[:space:]]*#/ && NF >= 2 && ($2 in drop)) { pending = ""; next }
            if (pending != "") { print pending; pending = "" }
            print
        }
        END { if (pending != "") print pending }
    ' "$FSTAB_FILE" > "$tmp"

    before="$(grep -cvE '^[[:space:]]*(#|$)' "$FSTAB_FILE")"
    after="$(grep -cvE '^[[:space:]]*(#|$)' "$tmp")"

    # Never write a file that lost more than the entries asked for.
    if [[ "$after" -ne $((before - $#)) ]] || [[ "$after" -lt 1 && "$before" -gt $# ]]; then
        error "Could not safely edit $FSTAB_FILE; it was left unchanged."
        rm -f "$tmp"
        return 1
    fi

    # cat keeps the file's owner, mode and SELinux label.
    if sudo sh -c 'cat "$1" > "$2"' _ "$tmp" "$FSTAB_FILE"; then
        info "Removed the media disk entry from $FSTAB_FILE."
    else
        error "Could not update $FSTAB_FILE."
    fi

    rm -f "$tmp"
    sudo systemctl daemon-reload 2>/dev/null || true

    for mp in "$@"; do
        if [[ -d "$mp" ]] && ! mountpoint -q "$mp" 2>/dev/null; then
            sudo rmdir -- "$mp" 2>/dev/null || true
        fi
    done
}

remove_all_units() {

    # Every unit this script creates, whether or not it looks enabled.
    local units=(
        "$WAKE_PROXY_UNIT" "$IDLE_WATCH_TIMER_UNIT" "$IDLE_WATCH_SERVICE_UNIT"
        "$BACKUP_TIMER_UNIT" "$BACKUP_SERVICE_UNIT"
    )
    local u found=0

    for u in "${units[@]}"; do
        [[ -f "$SYSTEMD_DIR/$u" ]] && found=1
    done

    [[ "$found" -eq 1 ]] || return 0

    info "Removing the AutoSleep and AutoBackup services..."

    sudo systemctl disable --now "${units[@]}" 2>/dev/null || true

    for u in "${units[@]}"; do
        sudo rm -f -- "$SYSTEMD_DIR/$u"
    done

    sudo systemctl daemon-reload 2>/dev/null || true
    sudo systemctl reset-failed "${units[@]}" 2>/dev/null || true
}

remove_selinux_labels() {

    # Undo the persistent labels set by selinux_allow_exec.
    selinux_active || return 0
    command -v semanage >/dev/null 2>&1 || return 0

    local path
    for path in "$WAKE_DIR/wake-relay.sh" "$WAKE_DIR/idle-watch.sh" \
                "$(readlink -f "${BASH_SOURCE[0]}")"; do
        sudo semanage fcontext -d "$path" 2>/dev/null || true
    done

    sudo restorecon "$(readlink -f "${BASH_SOURCE[0]}")" 2>/dev/null || true
}

remove_docker_leftovers() {

    # Container, network and image -- also when the compose files are
    # already gone.
    if [[ -f "$COMPOSE_FILE" ]]; then
        wake_if_paused 2>/dev/null || true
        compose down --rmi all --volumes --remove-orphans >/dev/null 2>&1 || true
    fi

    command -v docker >/dev/null 2>&1 || return 0

    if container_exists; then
        docker unpause jellyfin >/dev/null 2>&1 || true
        docker rm -f jellyfin >/dev/null 2>&1 || true
    fi

    docker network rm jellyfin_default >/dev/null 2>&1 || true

    if [[ -n "$(docker image ls -q "$JELLYFIN_IMAGE" 2>/dev/null)" ]]; then
        info "Removing the Jellyfin Docker image..."
        docker image ls -q "$JELLYFIN_IMAGE" | sort -u |
            xargs -r docker image rm >/dev/null 2>&1 || true
    fi
}

uninstall_leftovers_exist() {

    # Anything left from an install whose folder is already gone.
    local u
    for u in "$WAKE_PROXY_UNIT" "$IDLE_WATCH_TIMER_UNIT" "$IDLE_WATCH_SERVICE_UNIT" \
             "$BACKUP_TIMER_UNIT" "$BACKUP_SERVICE_UNIT"; do
        [[ -f "$SYSTEMD_DIR/$u" ]] && return 0
    done

    grep -qxF "$FSTAB_MARKER" "$FSTAB_FILE" 2>/dev/null && return 0
    [[ -f "$MEDIA_UDEV_RULE" || -f "$SYSTEMD_DIR/$MEDIA_REMOUNT_UNIT" ]] && return 0

    if command -v docker >/dev/null 2>&1; then
        container_exists && return 0
        [[ -n "$(docker image ls -q "$JELLYFIN_IMAGE" 2>/dev/null)" ]] && return 0
    fi

    [[ -f "$BACKUP_LOG_FILE" || -d "$JELLYFIN_DIR" ]] && return 0

    return 1
}

safe_to_delete_dir() {

    # $1 = folder about to be removed with rm -rf. Refuses when the media
    # folder is inside it, or when any disk is mounted inside it, so
    # videos can never be deleted by accident.
    local dir media
    dir="$(readlink -f -- "$1" 2>/dev/null)" || return 0
    [[ -n "$dir" ]] || return 0

    media="$(get_media_path)"
    if [[ -n "$media" ]]; then
        media="$(readlink -f -- "$media" 2>/dev/null || echo "$media")"
        if [[ "$media" == "$dir" || "$media" == "$dir/"* ]]; then
            error "The media folder ($media) is inside $dir: it was NOT deleted."
            error "Move your videos out of it, then remove the folder by hand."
            return 1
        fi
    fi

    if awk -v d="$dir/" '{ gsub(/\\040/, " ", $5); if (index($5 "/", d) == 1) found = 1 } END { exit !found }' \
           /proc/self/mountinfo 2>/dev/null; then
        error "A disk is mounted inside $dir: it was NOT deleted."
        error "Unmount it first ('findmnt -R $dir' shows it)."
        return 1
    fi

    return 0
}

uninstall_needs_sudo() {

    # $1 = media path. True when removing everything touches something
    # only root can: systemd units, /etc/fstab, SELinux labels, mount
    # points under /mnt, or files owned by root in the Jellyfin folder.
    local u
    for u in "$WAKE_PROXY_UNIT" "$IDLE_WATCH_TIMER_UNIT" "$IDLE_WATCH_SERVICE_UNIT" \
             "$BACKUP_TIMER_UNIT" "$BACKUP_SERVICE_UNIT"; do
        [[ -f "$SYSTEMD_DIR/$u" ]] && return 0
    done

    [[ -n "$(fstab_entries_to_remove "$1")" ]] && return 0
    [[ -f "$MEDIA_UDEV_RULE" || -f "$SYSTEMD_DIR/$MEDIA_REMOUNT_UNIT" ]] && return 0
    selinux_active && command -v semanage >/dev/null 2>&1 && return 0
    [[ -d /mnt/jellyfin-media && ! -O /mnt/jellyfin-media ]] && return 0
    foreign_files_in "$JELLYFIN_DIR" && return 0

    return 1
}

remove_everything() {

    # $1 = media path, read before the folder goes.
    local media="$1" mps=()

    remove_all_units
    remove_media_remount
    remove_selinux_labels
    remove_docker_leftovers

    mapfile -t mps < <(fstab_entries_to_remove "$media" | awk '!seen[$0]++')
    remove_fstab_entries "${mps[@]}"

    # The default media folder, created empty by Docker on first start.
    if [[ -d /mnt/jellyfin-media ]] && ! mountpoint -q /mnt/jellyfin-media 2>/dev/null; then
        rmdir /mnt/jellyfin-media 2>/dev/null || sudo -n rmdir /mnt/jellyfin-media 2>/dev/null || true
    fi

    if [[ -d "$JELLYFIN_DIR" ]]; then
        safe_to_delete_dir "$JELLYFIN_DIR" || return 1
        # config/ is written by the container as root.
        if ! rm -rf -- "$JELLYFIN_DIR" 2>/dev/null && ! sudo rm -rf -- "$JELLYFIN_DIR"; then
            error "Could not remove $JELLYFIN_DIR."
            return 1
        fi
    fi

    rm -f -- "$BACKUP_LOG_FILE"
    # A restore interrupted half-way leaves its staging folder.
    find "$SCRIPT_DIR" -maxdepth 1 -name '.restore.*' -type d -exec rm -rf -- {} + 2>/dev/null
    # The self-update's hidden copy of the repository (after the main
    # menu's background check, which may still be writing to it).
    update_check_wait
    rm -rf -- "${SELF_UPDATE_CACHE:?}"

    return 0
}

offer_backup_folder_removal() {

    [[ -d "$BACKUP_DIR" ]] || return 0

    local count
    count="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'jellyfin-*.tar.gz' 2>/dev/null | wc -l)"

    echo
    info "The backups/ folder holds $count backup(s), including the final one."
    info "Copies on the rclone remote are never deleted."

    if confirm "Delete the local backups/ folder too?"; then
        safe_to_delete_dir "$BACKUP_DIR" &&
            { rm -rf -- "$BACKUP_DIR" 2>/dev/null || sudo rm -rf -- "$BACKUP_DIR"; } &&
            success "Local backups deleted."
    else
        info "Kept: $BACKUP_DIR (Setup > Install can restore from it)."
    fi
}

uninstall_server() {

    # Always a full removal, leaving nothing behind: container, image,
    # network, configuration, cache, systemd services, SELinux labels,
    # the media disk's /etc/fstab entry and mount point, logs. First an optional
    # final backup (asked, default yes; uploaded via rclone when enabled),
    # then DELETE.
    # The files on the media disk are never touched; the backups/ folder
    # is offered for deletion at the very end. Docker, rclone and socat
    # stay installed (other tools may use them).

    header "Jellyfin Setup"

    echo "Uninstall"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -f "$COMPOSE_FILE" ]]; then

        if ! uninstall_leftovers_exist; then
            error "Jellyfin is not installed."
            pause
            return
        fi

        warning "Jellyfin is not installed, but an earlier install left things behind"
        warning "(services, container, image or the media disk's /etc/fstab entry)."
        echo

        if ! confirm "Remove them?"; then
            pause
            return
        fi

        if uninstall_needs_sudo "$(get_media_path)"; then
            ensure_sudo_cached "Removing the leftovers (system services and settings)" || { pause; return; }
        fi
        lock_or_fail || { pause; return; }

        echo
        remove_everything "$(get_media_path)" && success "Leftovers removed."
        offer_backup_folder_removal
        pause
        return

    fi

    if uninstall_needs_sudo "$(get_media_path)"; then
        ensure_sudo_cached "Uninstalling (removing system services and settings)" || { pause; return; }
    fi
    lock_or_fail || { pause; return; }

    # --- Final backup (asked, recommended) ------------------

    local answer backup_ok=0 backup_wanted=1
    read -r -p "Make a final backup before uninstalling? [Y/n]: " answer || exit 0
    [[ "$answer" =~ ^[Nn]$ ]] && backup_wanted=0
    echo

    if [[ "$backup_wanted" -eq 1 ]]; then

        if do_backup 0 0; then

            backup_ok=1

            if [[ "$(backup_setting RCLONE_ENABLED 0)" == "1" ]] &&
               [[ -n "$(backup_setting RCLONE_REMOTE)" ]]; then
                echo
                do_remote_upload "$BACKUP_FILE" 0
            fi

        fi

        echo

        if [[ "$backup_ok" -ne 1 ]]; then

            error "The final backup failed."
            echo

            if ! confirm "Continue with the uninstall WITHOUT a final backup?"; then
                info "Nothing was deleted."
                pause
                return
            fi

            echo

        fi

    else
        warning "No final backup: only the existing backups (if any) will remain."
        echo
    fi

    show_last_backups_before_delete

    local media
    media="$(get_media_path)"

    echo
    warning "This will permanently delete:"
    echo "    - The Jellyfin container, its Docker image and network"
    echo "    - The ENTIRE CONFIGURATION (users, libraries, watch history, settings, plugins)"
    echo "    - The cache, logs and the AutoSleep / AutoBackup services"
    echo "    - The media disk's automatic mount (/etc/fstab), if this script added it"
    echo
    info "The files on your media disk are NOT touched."
    info "You can choose whether to keep the backups/ folder at the end."
    echo

    local confirm_word

    read -r -p "Type DELETE to confirm: " confirm_word || exit 0

    if [[ "$confirm_word" != "DELETE" ]]; then
        warning "Not confirmed. Nothing was deleted."
        [[ "$backup_ok" -eq 1 ]] && info "The backup just made stays in $BACKUP_DIR."
        pause
        return
    fi

    # --- Removal --------------------------------------------

    echo

    if ! remove_everything "$media"; then
        pause
        return
    fi

    echo
    success "Jellyfin completely removed."

    offer_backup_folder_removal

    pause
}

# ============================================================
# SECTION: setup
# ============================================================

setup_menu() {

    local choice rc just_updated=0 had_updates

    # Re-opened after the script updated itself from Setup > Update: carry
    # on with the update.
    if [[ -n "${JFM_SELF_UPDATED:-}" ]]; then
        update_server
        update_check_refresh
        [[ -z "$UPDATE_SUMMARY" ]] && just_updated=1
    fi

    # Opened straight from the command line: start the check here.
    [[ -z "$UPDATE_CHECK_STATE" ]] && update_check_start

    while true; do

        update_check_poll

        header "Jellyfin Setup"

        if [[ -f "$COMPOSE_FILE" ]]; then
            echo -e "Status   ${GREEN}● installed${RESET}"
        else
            echo -e "Status   ${DIM}○ not installed${RESET}"
        fi

        update_status_line "Updates  " "$just_updated"

        echo
        echo "  1  Update"
        echo
        echo "  2  Install"
        echo "  3  Uninstall"
        echo
        echo "  0  Back"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        just_updated=0
        had_updates="$UPDATE_SUMMARY"

        case "$choice" in
            1)
                update_server
                update_check_refresh
                [[ -n "$had_updates" && -z "$UPDATE_SUMMARY" ]] && just_updated=1
                ;;
            2)
                install_server
                update_check_refresh
                ;;
            3)
                uninstall_server
                update_check_refresh
                ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

setup_usage() {
    echo "Usage: $(basename "$0") setup [install|update|uninstall]"
    echo
    echo "  (no argument)   interactive menu"
    echo "  install         install Docker (if needed) and Jellyfin"
    echo "  update          update the script itself, then the Jellyfin image"
    echo "  uninstall       final backup, then remove Jellyfin completely"
}

setup_dispatch() {

    case "${1:-menu}" in
        menu)      setup_menu ;;
        install)   install_server ;;
        update)    update_server ;;
        uninstall) uninstall_server ;;
        -h|--help|help) setup_usage ;;
        *)
            error "Unknown setup command: $1"
            echo
            setup_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: server
# ============================================================

print_server_status() {

    if [[ -f "$COMPOSE_FILE" ]]; then

        case "$(container_state)" in
            running) echo -e "Jellyfin    ${GREEN}● ONLINE${RESET}" ;;
            paused)  echo -e "Jellyfin    ${YELLOW}● SLEEPING${RESET}" ;;
            *)       echo -e "Jellyfin    ${RED}● OFFLINE${RESET}" ;;
        esac

        print_media_status

    else

        echo -e "Jellyfin    ${DIM}○ NOT INSTALLED${RESET}"

    fi
}

server_menu() {

    while true; do

        header "Jellyfin Server"

        print_server_status

        echo
        echo "  1  Start"
        echo "  2  Stop"
        echo "  3  Restart"
        echo "  4  Status"
        echo "  5  Logs"
        echo
        echo "  6  Backup"
        echo "  7  Restore"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) start_server ;;
            2) stop_server ;;
            3) restart_server ;;
            4) status_server ;;
            5) logs_server ;;
            6) server_backup ;;
            7) server_restore ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

server_usage() {
    echo "Usage: $(basename "$0") server [start|stop|restart|status|logs|backup|restore]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  start          start Jellyfin"
    echo "  stop           stop Jellyfin"
    echo "  restart        restart Jellyfin"
    echo "  status         show container, media and hardware status"
    echo "  logs           follow the live logs"
    echo "  backup         back up configuration (users, libraries, watch history, settings)"
    echo "  restore        restore a backup (local or from the cloud)"
}

server_dispatch() {

    case "${1:-menu}" in
        menu)    server_menu ;;
        start)   start_server ;;
        stop)    stop_server ;;
        restart) restart_server ;;
        status)  status_server ;;
        logs)    logs_server ;;
        backup)  server_backup ;;
        restore) server_restore ;;
        -h|--help) server_usage ;;
        *)
            error "Unknown command: $1"
            echo
            server_usage
            exit 1
            ;;
    esac
}

# ============================================================
# Script self-update
#
# The script updates itself from its GitHub repository (branch main),
# only when asked: first step of Setup > Update. Unattended runs (systemd services, "backup run --quiet",
# "media remount") never check or update.
#
# - If the script's folder is a git clone of the repository, it's
#   updated with git (fast-forward only; refused on local changes).
# - Otherwise the repository is kept in a small hidden cache
#   ($SELF_UPDATE_CACHE). The new version is written to a temp file
#   next to the script, checked (complete, bash -n), the old one is
#   kept as .bak, and the new one swapped in with a single mv -- a
#   running copy keeps reading the old file.
# - Then the script re-opens itself. AutoSleep's helper scripts are
#   written again by the new version when it starts; AutoBackup and the
#   media remount run the script file, so they use it straight away.
# - No connection to GitHub: it says so and carries on.
# ============================================================

SELF_UPDATE_REPO="https://github.com/miqcasrag/jellyfin-manager.git"
SELF_UPDATE_BRANCH="main"
SELF_UPDATE_FILE="jellyfin-manager.sh"      # its name in the repository
SELF_UPDATE_CACHE="$SCRIPT_DIR/.jfm-update.git"
SELF_UPDATE_TIMEOUT=60

SELF_UPDATE_COMMITS=()
SELF_UPDATE_KNOWN=1

update_git() {
    # $1 = timeout in seconds, then git's arguments, for anything that
    # goes to GitHub. Never prompts (a missing/private repository fails
    # instead of asking for a password) and never waits longer than the
    # timeout.
    local secs="$1"
    shift
    GIT_TERMINAL_PROMPT=0 timeout "$secs" git "$@" < /dev/null
}

strip_control() {
    # Text from outside (commit messages) without control characters, so
    # it can't send escape codes to the terminal. Keeps tabs and new lines.
    tr -d '\000-\010\013-\037\177'
}

join_by() {
    # $1 = separator, then the items.
    local sep="$1" out="" item
    shift
    for item in "$@"; do
        out+="${out:+$sep}$item"
    done
    printf '%s\n' "$out"
}

update_pager() {
    # Shows stdin with less (q goes back), or just prints it.
    if [[ -t 1 ]] && command -v less > /dev/null 2>&1; then
        { cat; echo "(q to go back)"; } | less -R
    else
        cat
    fi
}

update_ask() {
    # $1 = what ("Update $1?"), then optionally a command that prints
    # every change: then "l" shows them (and asks again).
    # Returns 0 = yes (Enter too), 1 = no, 2 = no answer (input ended).
    local subject="$1" answer prompt
    shift

    if [[ "$#" -gt 0 ]]; then
        prompt="Update $subject? [Y/n, l = list all changes] "
    else
        prompt="Update $subject? [Y/n] "
    fi

    while true; do
        read -r -p "$prompt" answer || return 2
        if [[ "$#" -gt 0 && "$answer" =~ ^[Ll]$ ]]; then
            "$@" | update_pager
            continue
        fi
        [[ -z "$answer" || "$answer" =~ ^[Yy] ]] && return 0
        return 1
    done
}

self_update_is_clone() {
    # The script's own folder is a git clone of the repository.
    local dir url
    dir="$(dirname -- "$SCRIPT_PATH")"
    [[ -d "$dir/.git" ]] || return 1
    url="$(git -C "$dir" remote get-url origin 2>/dev/null)" || return 1
    [[ "$url" == *miqcasrag/jellyfin-manager* ]] || return 1
    git -C "$dir" ls-files --error-unmatch -- "$(basename -- "$SCRIPT_PATH")" > /dev/null 2>&1
}

self_update_gitdir() {
    # Prints the git option that points at the repository to read: the
    # script's own clone, or the hidden cache.
    if self_update_is_clone; then
        printf '%s\n' "--git-dir=$(dirname -- "$SCRIPT_PATH")/.git"
    else
        printf '%s\n' "--git-dir=$SELF_UPDATE_CACHE"
    fi
}

self_update_fetch() {
    # $1 = timeout in seconds. Brings the latest version from GitHub into
    # origin/main. Returns 1 when it can't be reached.
    local secs="$1" gitdir

    command -v git > /dev/null 2>&1 || return 1

    if ! self_update_is_clone && [[ ! -d "$SELF_UPDATE_CACHE" ]]; then
        git init --quiet --bare "$SELF_UPDATE_CACHE" > /dev/null 2>&1 || return 1
    fi

    gitdir="$(self_update_gitdir)"

    update_git "$secs" "$gitdir" fetch --quiet "$SELF_UPDATE_REPO" \
        "+refs/heads/$SELF_UPDATE_BRANCH:refs/remotes/origin/$SELF_UPDATE_BRANCH" || return 1

    # Run as root: keep the cache owned like the script, so a later run as
    # the normal user can still update it.
    if [[ "$EUID" -eq 0 ]] && [[ -d "$SELF_UPDATE_CACHE" ]]; then
        chown -R --reference="$SCRIPT_PATH" "$SELF_UPDATE_CACHE" 2> /dev/null || true
    fi

    return 0
}

self_update_status() {
    # Compares this copy with origin/main (no network). Fills
    # SELF_UPDATE_COMMITS with the new changes ("abc1234  2026-12-16
    # message") and SELF_UPDATE_KNOWN (0 = this copy doesn't match any
    # published version, e.g. edited by hand).
    # Returns 0 = update available, 1 = up to date, 2 = can't tell.
    local gitdir ref="origin/$SELF_UPDATE_BRANCH" local_blob remote_blob
    local line commit="" base=""

    SELF_UPDATE_COMMITS=()
    SELF_UPDATE_KNOWN=1

    command -v git > /dev/null 2>&1 || return 2

    gitdir="$(self_update_gitdir)"

    git "$gitdir" rev-parse --verify --quiet "$ref" > /dev/null 2>&1 || return 2

    if self_update_is_clone; then

        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "HEAD..$ref" 2>/dev/null | strip_control
        )

        [[ "${#SELF_UPDATE_COMMITS[@]}" -gt 0 ]] && return 0
        return 1
    fi

    remote_blob="$(git "$gitdir" rev-parse --verify --quiet "$ref:$SELF_UPDATE_FILE" 2>/dev/null)" || return 2
    local_blob="$(git hash-object --no-filters -- "$SCRIPT_PATH" 2>/dev/null)" || return 2

    [[ "$local_blob" == "$remote_blob" ]] && return 1

    # Which published version is this copy? Walk the file's history
    # (newest first) for the commit whose version matches it.
    while IFS= read -r line; do
        if [[ "$line" == C\ * ]]; then
            commit="${line#C }"
        elif [[ "$line" == :* ]]; then
            line="${line%%$'\t'*}"
            read -r _ _ _ line _ <<< "$line"
            if [[ "$line" == "$local_blob" ]]; then
                base="$commit"
                break
            fi
        fi
    done < <(git "$gitdir" log --format='C %H' --raw --no-abbrev "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null)

    if [[ -n "$base" ]]; then
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "$base..$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    else
        SELF_UPDATE_KNOWN=0
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log -n 5 --format='%h  %ad  %s' --date=short "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    fi

    return 0
}

self_update_check_file() {
    # $1 = downloaded script: not empty, starts with the shebang, ends
    # with the final "esac" (so it isn't cut short), no syntax errors.
    local f="$1"
    [[ -s "$f" ]] || return 1
    [[ "$(head -n 1 "$f")" == "#!/usr/bin/env bash" ]] || return 1
    [[ "$(grep -v '^[[:space:]]*$' "$f" | tail -n 1)" == "esac" ]] || return 1
    bash -n "$f" 2> /dev/null
}

self_update_apply() {
    # Puts origin/main in place. Returns 1 (nothing changed) on any
    # problem.
    local dir name gitdir tmp new
    dir="$(dirname -- "$SCRIPT_PATH")"
    name="$(basename -- "$SCRIPT_PATH")"
    gitdir="$(self_update_gitdir)"

    if self_update_is_clone; then

        # core.fileMode=false: "chmod +x" after cloning isn't a local
        # change; the executable bit is put back after the update.
        if [[ -n "$(git -C "$dir" -c core.fileMode=false status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
            warning "The script's folder has local changes:"
            echo
            git -C "$dir" -c core.fileMode=false status --short --untracked-files=no
            echo
            error "Script update cancelled to avoid overwriting them."
            return 1
        fi

        if [[ "$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)" != "$SELF_UPDATE_BRANCH" ]]; then
            error "The script's folder isn't on the $SELF_UPDATE_BRANCH branch -- script update cancelled."
            return 1
        fi

        tmp="$(mktemp)" || return 1
        if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$name" > "$tmp" 2>/dev/null ||
           ! self_update_check_file "$tmp"; then
            rm -f "$tmp"
            error "The new version didn't pass the checks -- script not changed."
            return 1
        fi
        rm -f "$tmp"

        local was_exec=0
        [[ -x "$SCRIPT_PATH" ]] && was_exec=1

        if ! git -C "$dir" -c core.fileMode=false merge --ff-only --quiet "origin/$SELF_UPDATE_BRANCH"; then
            error "git couldn't update the script (your copy has its own commits?) -- script not changed."
            return 1
        fi

        [[ "$was_exec" -eq 1 ]] && chmod +x "$SCRIPT_PATH" 2> /dev/null

        return 0
    fi

    new="$dir/.$name.new"

    if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$SELF_UPDATE_FILE" > "$new" 2>/dev/null ||
       ! self_update_check_file "$new"; then
        rm -f "$new"
        error "The new version didn't pass the checks -- script not changed."
        return 1
    fi

    chmod --reference="$SCRIPT_PATH" "$new" 2> /dev/null || chmod 755 "$new"
    if [[ "$EUID" -eq 0 ]]; then
        chown --reference="$SCRIPT_PATH" "$new" 2> /dev/null || true
    fi

    if ! cp -p -- "$SCRIPT_PATH" "$SCRIPT_PATH.bak"; then
        rm -f "$new"
        error "Couldn't save the current version as $name.bak -- script not changed."
        return 1
    fi

    if ! mv -f -- "$new" "$SCRIPT_PATH"; then
        rm -f "$new"
        error "Couldn't replace the script -- script not changed."
        return 1
    fi

    info "Previous version kept as $name.bak"
    return 0
}

self_update_list_all() {
    # "l" at the script's question: every new change.
    local line n="${#SELF_UPDATE_COMMITS[@]}"

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        echo -e "${BOLD}Script -- latest changes${RESET}"
    elif [[ "$n" -eq 1 ]]; then
        echo -e "${BOLD}Script -- 1 new change${RESET}"
    else
        echo -e "${BOLD}Script -- all $n new changes${RESET}"
    fi
    echo "────────────────────────────────────────"

    for line in "${SELF_UPDATE_COMMITS[@]}"; do
        echo "$line"
    done
    echo
}

self_update_run() {
    # Interactive, first step of update_server (Setup > Update, or the
    # CLI). Returns when there's nothing to do or it was skipped; on
    # success it re-opens the script, which carries on with the update in
    # the new version (see top_menu, setup_menu, update_server).
    local i shown=15 rc=0

    # Only with someone at the keyboard to answer.
    [[ -t 0 ]] || return 1

    # Run with sudo on a normal user's install: git would leave
    # root-owned files in their folder and later updates would fail.
    if [[ "$EUID" -eq 0 ]] && [[ "$(stat -c %u "$SCRIPT_PATH" 2>/dev/null)" != "0" ]]; then
        warning "Script update skipped: run the script without sudo to update it."
        return 1
    fi

    if ! command -v git > /dev/null 2>&1; then
        warning "git is not installed -- can't check for script updates."
        return 1
    fi

    info "Checking for script updates..."

    if ! self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1; then
        warning "Couldn't check for script updates (no connection to GitHub)."
        return 1
    fi

    self_update_status || rc=$?

    case "$rc" in
        1)
            success "The script is up to date."
            return 0
            ;;
        2)
            warning "Couldn't read the script's latest version."
            return 1
            ;;
    esac

    echo
    info "A new version of the script is available:"
    echo
    for ((i = 0; i < ${#SELF_UPDATE_COMMITS[@]} && i < shown; i++)); do
        echo "    ${SELF_UPDATE_COMMITS[i]}"
    done
    if [[ "${#SELF_UPDATE_COMMITS[@]}" -gt "$shown" ]]; then
        echo "    ... and $(( ${#SELF_UPDATE_COMMITS[@]} - shown )) more"
    fi
    echo

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        warning "Your copy doesn't match any published version (edited by hand?) -- the latest changes are listed."
        info "It will be kept as $(basename -- "$SCRIPT_PATH").bak."
        echo
    fi

    if ! update_ask "the script now" self_update_list_all; then
        info "Script update skipped."
        return 1
    fi

    echo
    self_update_apply || return 1

    success "Script updated -- re-opening it..."
    sleep 2

    update_check_cleanup     # exec doesn't run the EXIT trap

    # Through bash, so it works even without the executable bit.
    exec env JFM_SELF_UPDATED=1 "${BASH:-bash}" "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}

# ============================================================
# Update check (main and Setup menus)
#
# Every time the main menu opens, a background job looks for what's new
# for the script (git fetch only) and for the Jellyfin image on Docker
# Hub (its digest only): nothing is installed, Jellyfin isn't woken up.
# The main and Setup menus show "Updates ● checking..." and redraw
# themselves once when it's done; without a connection the line just
# goes away. Setup > Update then asks for each one.
# ============================================================

UPDATE_CHECK_STATE=""     # "" (not started) / checking / done
UPDATE_CHECK_PID=""
UPDATE_CHECK_DIR=""
UPDATE_SUMMARY=""         # e.g. "script, Jellyfin"
UPDATE_JELLYFIN_REMOTE="" # latest Jellyfin image digest seen on Docker Hub

jellyfin_remote_digest() {
    # Prints the digest of jellyfin/jellyfin:latest on Docker Hub: an
    # anonymous token, then a HEAD request for the manifest (it doesn't
    # count as a download).
    local repo="${JELLYFIN_IMAGE%%:*}" token

    command -v curl > /dev/null 2>&1 || return 1

    token="$(curl -fsS --max-time 15 \
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" 2>/dev/null |
        sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    [[ -n "$token" ]] || return 1

    curl -fsSI --max-time 15 \
        -H "Authorization: Bearer $token" \
        -H "Accept: application/vnd.oci.image.index.v1+json" \
        -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json" \
        -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
        -H "Accept: application/vnd.oci.image.manifest.v1+json" \
        "https://registry-1.docker.io/v2/$repo/manifests/latest" 2>/dev/null |
        tr -d '\r' |
        sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *//p' |
        grep -m 1 -E '^sha256:[0-9a-f]{64}$'
}

jellyfin_local_digests() {
    # Digests of the jellyfin/jellyfin:latest image on this machine.
    docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
        "${JELLYFIN_IMAGE%%:*}:latest" 2>/dev/null | sed -n 's/^[^@]*@//p'
}

version_gt() {
    # True when version $1 is newer than $2 (10.11.10 > 10.11.9).
    [[ "$1" != "$2" ]] &&
        [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

jellyfin_hub_versions() {
    # "digest version" for the recent version tags (10.11.5...) on Docker
    # Hub. Best effort: only used to show version numbers.
    local chunk name digest

    command -v curl > /dev/null 2>&1 || return 1

    curl -fsS --max-time 15 \
        "https://hub.docker.com/v2/repositories/${JELLYFIN_IMAGE%%:*}/tags?page_size=100&ordering=last_updated" 2>/dev/null |
        sed 's/{"creator"/\n&/g' |
        while IFS= read -r chunk || [[ -n "$chunk" ]]; do
            name="$(grep -o '"name":"[^"]*"' <<< "$chunk" | head -n 1 | cut -d'"' -f4)"
            digest="$(grep -o '"digest":"sha256:[0-9a-f]*"' <<< "$chunk" | tail -n 1 | cut -d'"' -f4)"
            [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -n "$digest" ]] && echo "$digest $name"
        done
}

jellyfin_running_version() {
    # The version Jellyfin reports while it runs (not while it sleeps: a
    # paused container wouldn't answer).
    [[ "$(container_state)" == "running" ]] || return 1
    curl -fsS --max-time 5 "http://127.0.0.1:$(jellyfin_api_port)/System/Info/Public" 2>/dev/null |
        grep -o '"Version":"[^"]*"' | head -n 1 | cut -d'"' -f4 |
        grep -E '^[0-9]+(\.[0-9]+)+$'
}

JELLYFIN_OLD_VERSION=""
JELLYFIN_NEW_VERSION=""

jellyfin_show_update() {
    # $1 = the new digest. "Jellyfin -- a new version is available
    # (10.11.4 → 10.11.5)", or without the numbers when they can't be
    # told. Keeps them in JELLYFIN_OLD_VERSION / JELLYFIN_NEW_VERSION
    # (for the release notes).
    local remote="$1" versions old="" new="" d

    versions="$(jellyfin_hub_versions)"
    [[ -n "$remote" ]] && new="$(awk -v d="$remote" '$1 == d {print $2; exit}' <<< "$versions")"

    old="$(jellyfin_running_version)"
    if [[ -z "$old" ]]; then
        while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            old="$(awk -v d="$d" '$1 == d {print $2; exit}' <<< "$versions")"
            [[ -n "$old" ]] && break
        done < <(jellyfin_local_digests)
    fi

    JELLYFIN_OLD_VERSION="$old"
    JELLYFIN_NEW_VERSION="$new"

    if [[ -n "$old" && -n "$new" ]]; then
        echo "Jellyfin -- a new version is available ($old → $new)"
    elif [[ -n "$new" ]]; then
        echo "Jellyfin -- a new version is available ($new)"
    else
        echo "Jellyfin -- a new image is available"
    fi
}

jellyfin_clean_notes() {
    # Jellyfin's release notes (Markdown, stdin) made readable in a
    # terminal: no contributors list, changelog links, "[PR #123], by
    # @user", images, heading marks, bold or link syntax.
    sed -e 's/\r$//' \
        -e '/^#* *New Contributors/,$d' \
        -e '/Full Changelog/d' \
        -E \
        -e 's/<[^>]*>//g' \
        -e 's/\\u[dD][89a-fA-F][0-9a-fA-F]{2} ?//g' \
        -e 's/ *\[PR #[0-9]+\](\([^)]*\))?//g' \
        -e 's/,? by @[A-Za-z0-9_-]+( in https?:[^ ]*)?$//' \
        -e 's/ in https:\/\/github\.com\/[^ ]*$//' \
        -e 's/!?\[([^]]*)\]\([^)]*\)/\1/g' \
        -e 's/\*\*//g' \
        -e 's/^#+ *//' \
        -e 's/^( *)\* /\1- /' |
        cat -s |
        sed -e '/./,$!d'
}

jellyfin_release_notes() {
    # "l" at Jellyfin's question. $1 = version installed (may be empty),
    # $2 = new version (may be empty: then the latest). Shows GitHub's
    # release notes of every version after $1 up to $2, newest first,
    # test versions (rc) left out. Returns 1 when GitHub can't be reached.
    local old="$1" new="$2" json line tag="" pre="" body version notes shown=0
    local re_body='^"body": *"(([^"\\]|\\.)*)"'

    command -v curl > /dev/null 2>&1 || {
        warning "Couldn't get Jellyfin's release notes (curl is not installed)."
        return 1
    }

    json="$(curl -fsS --max-time 20 -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/jellyfin/jellyfin/releases?per_page=50" 2>/dev/null)"

    if [[ -z "$json" ]]; then
        warning "Couldn't get Jellyfin's release notes."
        return 1
    fi

    # One key per line, also if the JSON comes on a single line.
    json="${json//\"tag_name\":/$'\n'\"tag_name\":}"
    json="${json//\"prerelease\":/$'\n'\"prerelease\":}"
    json="${json//\"body\":/$'\n'\"body\":}"

    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            '"tag_name":'*)
                tag="${line#*:}"
                tag="${tag#*\"}"
                tag="${tag%%\"*}"
                tag="${tag#v}"
                pre=""
                ;;
            '"prerelease":'*)
                pre="${line#*:}"
                pre="${pre//[[:space:],]/}"
                pre="${pre:0:4}"
                ;;
            '"body":'*)
                [[ -n "$tag" && "$pre" != "true" && "$tag" =~ ^[0-9]+(\.[0-9]+)+$ ]] || continue
                version="$tag"
                tag=""
                # Releases come newest first.
                if [[ -z "$new" ]]; then
                    new="$version"
                fi
                version_gt "$version" "$new" && continue
                [[ -n "$old" ]] && ! version_gt "$version" "$old" && break
                if [[ "$line" =~ $re_body ]]; then
                    body="${BASH_REMATCH[1]}"
                    body="${body//\\\"/\"}"
                    body="${body//\\\//\/}"
                    notes="$(printf '%b' "$body" | strip_control | jellyfin_clean_notes)"
                else
                    notes=""
                fi
                echo -e "${BOLD}Jellyfin $version${RESET}"
                echo "────────────────────────────────────────"
                if [[ -n "${notes//[[:space:]]/}" ]]; then
                    printf '%s\n' "$notes"
                else
                    echo "(no notes for this version)"
                fi
                echo
                shown=$((shown + 1))
                # Version installed unknown: only the new one.
                [[ -z "$old" ]] && break
                ;;
        esac
    done <<< "$json"

    if [[ "$shown" -eq 0 ]]; then
        echo "(no release notes found for this version)"
    fi

    return 0
}

update_check_collect() {
    # $1 = fetch (go to GitHub / Docker Hub first) or local (what's
    # already known). Prints name|news ("?" when unknown): script|N,
    # jellyfin|0 or 1|remote digest.
    local mode="$1" rc=0 spid="" script_ok=1

    if [[ "$mode" == "fetch" ]]; then
        self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1 &
        spid="$!"
    fi

    # Jellyfin's image, only when it is installed.
    if [[ -f "$COMPOSE_FILE" ]] && command -v docker > /dev/null 2>&1; then
        local remote locals
        if [[ "$mode" == "fetch" ]]; then
            remote="$(jellyfin_remote_digest)"
        else
            remote="$UPDATE_JELLYFIN_REMOTE"
        fi
        locals="$(jellyfin_local_digests)"
        if [[ -z "$remote" || -z "$locals" ]]; then
            echo "jellyfin|?"
        elif grep -qxF "$remote" <<< "$locals"; then
            echo "jellyfin|0|$remote"
        else
            echo "jellyfin|1|$remote"
        fi
    fi

    if [[ -n "$spid" ]]; then
        wait "$spid" || script_ok=0
    fi

    if [[ "$script_ok" -eq 0 ]]; then
        echo "script|?"
    else
        self_update_status > /dev/null 2>&1 || rc=$?
        case "$rc" in
            0) echo "script|${#SELF_UPDATE_COMMITS[@]}" ;;
            1) echo "script|0" ;;
            *) echo "script|?" ;;
        esac
    fi
}

update_summary() {
    # $1 = update_check_collect's lines -> "script, Jellyfin" (only what
    # has news), or nothing.
    local name n parts=()

    while IFS="|" read -r name n _; do
        [[ "$n" =~ ^[0-9]+$ ]] && [[ "$n" -gt 0 ]] || continue
        case "$name" in
            script)   parts+=("script") ;;
            jellyfin) parts+=("Jellyfin") ;;
        esac
    done <<< "$1"

    [[ "${#parts[@]}" -gt 0 ]] && join_by ", " "${parts[@]}"
    return 0
}

update_check_start() {
    # Main menu, interactive only: start the background check.
    [[ -t 0 && -t 1 ]] || return 0

    # Run with sudo on a normal user's install: don't check, git would
    # leave root-owned files in their folder.
    if [[ "$EUID" -eq 0 ]] && [[ "$(stat -c %u "$SCRIPT_PATH" 2>/dev/null)" != "0" ]]; then
        return 0
    fi

    UPDATE_CHECK_DIR="$(mktemp -d 2> /dev/null)" || return 0
    trap 'update_check_cleanup' EXIT

    (
        update_check_collect fetch > "$UPDATE_CHECK_DIR/result.tmp" 2> /dev/null
        mv -f "$UPDATE_CHECK_DIR/result.tmp" "$UPDATE_CHECK_DIR/result" 2> /dev/null
    ) < /dev/null > /dev/null 2>&1 &

    UPDATE_CHECK_PID="$!"
    UPDATE_CHECK_STATE="checking"
}

update_check_cleanup() {
    # Leaving (or re-opening the script): drop the check's temp folder.
    [[ -n "$UPDATE_CHECK_DIR" ]] && rm -rf "$UPDATE_CHECK_DIR"
    UPDATE_CHECK_DIR=""
}

update_check_poll() {
    # True (once) when the background check has just finished: its
    # result is now in UPDATE_SUMMARY.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 1

    if [[ -f "$UPDATE_CHECK_DIR/result" ]]; then
        UPDATE_SUMMARY="$(update_summary "$(cat "$UPDATE_CHECK_DIR/result" 2> /dev/null)")"
        UPDATE_JELLYFIN_REMOTE="$(sed -n 's/^jellyfin|[0-9]*|//p' "$UPDATE_CHECK_DIR/result" 2> /dev/null)"
    elif kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; then
        return 1
    else
        UPDATE_SUMMARY=""      # ended without a result
    fi

    update_check_cleanup
    UPDATE_CHECK_STATE="done"
    return 0
}

update_check_wait() {
    # Before the update (it uses git on the same repository): let the
    # background check end.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 0
    kill -0 "$UPDATE_CHECK_PID" 2> /dev/null || return 0

    info "Waiting for the update check to finish..."
    while kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; do
        sleep 0.2
    done
}

menu_read() {
    # Reads the menu choice into MENU_CHOICE. While the update check
    # runs, waits in 1-second steps and returns 2 when it has just
    # finished (redraw; anything typed is kept). 1 = input ended.
    local rc

    MENU_CHOICE=""

    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        printf 'Select: '
        while true; do
            read -r -t 1 MENU_CHOICE
            rc=$?
            [[ "$rc" -eq 0 ]] && return 0
            [[ "$rc" -gt 128 ]] || return 1
            update_check_poll && return 2
        done
    fi

    read -r -p "Select: " MENU_CHOICE || return 1
}

update_status_line() {
    # The "Updates" line of the main and Setup menus. $1 = label padded
    # to the menu's width, $2 = 1 to say "all up to date".
    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        echo -e "$1${DIM}● checking...${RESET}"
    elif [[ -n "$UPDATE_SUMMARY" ]]; then
        echo -e "$1${YELLOW}● $UPDATE_SUMMARY${RESET}"
    elif [[ "${2:-0}" -eq 1 ]]; then
        echo -e "$1${GREEN}● all up to date${RESET}"
    fi
    return 0
}

update_check_refresh() {
    # Back in the main menu after something that may have updated: work
    # the line out again from what's already known (no network). A check
    # still running brings its own result.
    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        kill -0 "$UPDATE_CHECK_PID" 2> /dev/null && return 0
        update_check_cleanup
    fi

    UPDATE_CHECK_STATE="done"
    UPDATE_SUMMARY="$(update_summary "$(update_check_collect local)")"
}

# ============================================================
# Unified top-level menu and CLI entry point
# ============================================================

top_menu() {

    local choice rc

    # Re-opened after the script updated itself during Setup > Update:
    # carry on there. Otherwise start the background update check.
    if [[ -n "${JFM_SELF_UPDATED:-}" ]]; then
        setup_menu
        update_check_refresh
    else
        update_check_start
    fi

    while true; do

        update_check_poll

        header "Jellyfin Manager"

        print_server_status

        update_status_line "Updates     "

        echo
        echo "  1  Server"
        echo "  2  Media"
        echo "  3  Hardware"
        echo
        echo "  4  AutoSleep"
        echo "  5  AutoBackup"
        echo
        echo "  6  Setup"
        echo
        echo "  0  Exit"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        case "$choice" in
            1) server_menu ;;
            2) media_menu ;;
            3) hardware_menu ;;
            4) sleep_menu ;;
            5) backup_menu ;;
            6)
                setup_menu
                update_check_refresh
                ;;
            0)
                clear_screen
                exit 0
                ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

top_usage() {
    echo "Usage: $(basename "$0") [server|media|hardware|sleep|backup|setup] [args...]"
    echo
    echo "  (no argument)  interactive top-level menu (pick a section)"
    echo
    echo "  server   [args...]   start/stop/restart, status/logs, backup/restore"
    echo "  media    [args...]   media storage (UUID-based mounting)"
    echo "  hardware [args...]   hardware acceleration + diagnostics"
    echo "  sleep    [args...]   AutoSleep: idle-pause monitor + instant-wake proxy"
    echo "  backup   [args...]   AutoBackup: scheduled backups + rclone remote copy"
    echo "  setup    [args...]   install/update/uninstall Jellyfin"
    echo
    echo "Each section takes its own subcommands -- e.g.:"
    echo "  $(basename "$0") server start"
    echo "  $(basename "$0") sleep enable"
    echo "  $(basename "$0") hardware diagnose"
    echo
    echo "Run '$(basename "$0") <section> --help' for that section's own commands."
}

# ============================================================
# Startup
# ============================================================

# Skipped when a systemd service runs this script (AutoBackup, media
# remount), so it never leaves root-owned files in the user's folders.
if [[ "${1:-} ${2:-}" != "backup run" && "${1:-} ${2:-}" != "media remount" ]]; then

    migrate_compose_file
    secure_env_file
    repair_rclone_conf_owner || true
    migrate_to_user_mode
    offer_media_remount

    # Regenerate the AutoSleep helper scripts on every launch, so fixes in
    # this file reach existing installs without disabling/re-enabling it.
    if is_auto_sleep_enabled && [[ -d "$WAKE_DIR" ]]; then
        write_wake_scripts 2>/dev/null || true
    fi

fi

case "${1:-}" in

    server)
        shift
        server_dispatch "$@"
        ;;

    media)
        shift
        media_dispatch "$@"
        ;;

    hardware)
        shift
        hardware_dispatch "$@"
        ;;

    sleep)
        shift
        sleep_dispatch "$@"
        ;;

    backup)
        shift
        backup_dispatch "$@"
        ;;

    setup)
        shift
        setup_dispatch "$@"
        ;;

    -h|--help)
        top_usage
        ;;

    "")
        top_menu
        ;;

    *)
        error "Unknown section: $1"
        echo
        top_usage
        exit 1
        ;;

esac
