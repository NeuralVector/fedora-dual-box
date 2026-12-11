#!/bin/bash
# ==============================================================================
# extra/setup-homebrew.sh - Optional shared Homebrew (/home/linuxbrew/.linuxbrew)
#                           stored in a Podman volume (not installed on host)
#                           and mounted into both fedora-shared-box and
#                           fedora-systemd-box.
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-dual-box.conf"
SHARED_CONTAINER="${SHARED_CONTAINER:-fedora-shared-box}"
SYSTEMD_CONTAINER="${SYSTEMD_CONTAINER:-fedora-systemd-box}"
HOST_USER="${HOST_USER:-${SUDO_USER:-}}"
HOST_UID="${HOST_UID:-}"
HOST_GID="${HOST_GID:-}"
DEFAULT_USER="${DEFAULT_USER:-}"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

if [ -z "$HOST_USER" ] || [ "$HOST_USER" = "root" ]; then
    HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "core")
fi
HOST_UID="${HOST_UID:-$(id -u "$HOST_USER" 2>/dev/null || echo 1000)}"
HOST_GID="${HOST_GID:-$(id -g "$HOST_USER" 2>/dev/null || echo 1000)}"
TARGET_USER="${DEFAULT_USER:-$HOST_USER}"

VOLUME_NAME="linuxbrew"
BREW_PREFIX="/home/linuxbrew/.linuxbrew"
ACTION=""
KEEP_VOLUME=false

usage() {
    cat << EOF
Usage: sudo $0 [OPTIONS]

Configure a shared Homebrew installation inside a Podman volume (never
installed on the host) and mount it at $BREW_PREFIX in both
'$SHARED_CONTAINER' and '$SYSTEMD_CONTAINER'.

Actions (one required):
  --apply             Create volume, mount in both containers, and install Homebrew
  --revert            Unmount and remove Homebrew config from both containers
  --status            Show volume, mount, and brew status in both containers
  -h, --help          Display this help message

Options:
  --volume <NAME>     Podman volume name (default: $VOLUME_NAME)
  --keep-volume       With --revert, keep the Podman volume and installed brews
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apply)        ACTION="apply"; shift ;;
        --revert)       ACTION="revert"; shift ;;
        --status)       ACTION="status"; shift ;;
        --volume)       [ $# -ge 2 ] || { echo "Error: --volume requires a name." >&2; exit 1; }
                        VOLUME_NAME="$2"; shift 2 ;;
        --keep-volume)  KEEP_VOLUME=true; shift ;;
        -h|--help)      usage ;;
        *)              echo "Error: Unknown argument: $1" >&2; usage ;;
    esac
done

[ -n "$ACTION" ] || usage

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: Run as root (e.g. sudo $0 --$ACTION)." >&2
    exit 1
fi

VOL_HOST_DATA="/var/lib/containers/storage/volumes/${VOLUME_NAME}/_data"
VOL_CTR_SRC="/mnt/host${VOL_HOST_DATA}"

ensure_running() {
    local cname="$1"
    local st
    st=$(podman inspect "$cname" --format '{{.State.Status}}' 2>/dev/null || true)
    if [ -z "$st" ]; then
        echo "Error: Container '$cname' does not exist. Run setup.sh first." >&2
        exit 1
    fi
    if [ "$st" != "running" ]; then
        podman start "$cname" >/dev/null
        podman exec "$cname" bash -c '
            for _ in $(seq 1 50); do
                [ -f /run/.dualbox-ready ] && break
                sleep 0.2
            done
        ' 2>/dev/null || true
    fi
}

configure_container_brew() {
    local cname="$1"
    echo "[*] Configuring shared mount & environment in '$cname'..."
    podman exec "$cname" bash -c "
        set -e
        # Clean up any legacy systemd mount unit if present from an earlier run
        if [ -f /etc/systemd/system/home-linuxbrew-.linuxbrew.mount ]; then
            systemctl disable --now home-linuxbrew-.linuxbrew.mount 2>/dev/null || true
            rm -f /etc/systemd/system/home-linuxbrew-.linuxbrew.mount
            systemctl daemon-reload 2>/dev/null || true
        fi

        mkdir -p '$BREW_PREFIX'
        chown '$HOST_UID:$HOST_GID' /home/linuxbrew '$BREW_PREFIX'

        touch /etc/dual-box-mounts
        sed -i '\\|:${BREW_PREFIX}\$|d' /etc/dual-box-mounts
        printf '%s:%s\n' '$VOL_CTR_SRC' '$BREW_PREFIX' >> /etc/dual-box-mounts
        mountpoint -q '$BREW_PREFIX' || mount --bind '$VOL_CTR_SRC' '$BREW_PREFIX'

        rpm -q curl file git >/dev/null 2>&1 || dnf install -y --setopt=zchunk=False curl file git

        cat > /etc/profile.d/homebrew.sh << 'EOPROF'
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
    eval \"\$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)\"
    export HOMEBREW_CACHE=/home/linuxbrew/.linuxbrew/.cache
fi
EOPROF
        chmod 0644 /etc/profile.d/homebrew.sh

        touch /etc/dual-box-path
        sed -i '\\|^${BREW_PREFIX}/|d' /etc/dual-box-path
        printf '%s/bin\n%s/sbin\n' '$BREW_PREFIX' '$BREW_PREFIX' >> /etc/dual-box-path

        rm -f /usr/local/bin/brew
    "
}

revert_container_brew() {
    local cname="$1"
    podman exec "$cname" bash -c "
        if [ -f /etc/systemd/system/home-linuxbrew-.linuxbrew.mount ]; then
            systemctl disable --now home-linuxbrew-.linuxbrew.mount 2>/dev/null || true
            rm -f /etc/systemd/system/home-linuxbrew-.linuxbrew.mount
            systemctl daemon-reload 2>/dev/null || true
        fi
        if [ -f /etc/dual-box-mounts ]; then
            sed -i '\\|:${BREW_PREFIX}\$|d' /etc/dual-box-mounts
            [ -s /etc/dual-box-mounts ] || rm -f /etc/dual-box-mounts
        fi
        if [ -f /etc/dual-box-path ]; then
            sed -i '\\|^${BREW_PREFIX}/|d' /etc/dual-box-path
            [ -s /etc/dual-box-path ] || rm -f /etc/dual-box-path
        fi
        mountpoint -q '$BREW_PREFIX' && umount '$BREW_PREFIX' || true
        rm -f /etc/profile.d/homebrew.sh /usr/local/bin/brew
        rmdir '$BREW_PREFIX' /home/linuxbrew 2>/dev/null || true
    "
}

do_apply() {
    local was_shared_running=0 was_systemd_running=0
    [ "$(podman inspect "$SHARED_CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)" = "running" ] && was_shared_running=1
    [ "$(podman inspect "$SYSTEMD_CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)" = "running" ] && was_systemd_running=1

    if ! podman volume exists "$VOLUME_NAME" 2>/dev/null; then
        echo "[*] Creating Podman volume '$VOLUME_NAME'..."
        podman volume create "$VOLUME_NAME" >/dev/null
    fi
    if [ ! -d "$VOL_HOST_DATA" ]; then
        echo "Error: Expected volume data directory not found at $VOL_HOST_DATA" >&2
        exit 1
    fi
    if [ "$(stat -c '%u' "$VOL_HOST_DATA")" = "0" ]; then
        chown "$HOST_UID:$HOST_GID" "$VOL_HOST_DATA"
    fi

    ensure_running "$SHARED_CONTAINER"
    ensure_running "$SYSTEMD_CONTAINER"

    configure_container_brew "$SHARED_CONTAINER"
    configure_container_brew "$SYSTEMD_CONTAINER"

    if ! podman exec "$SYSTEMD_CONTAINER" test -x "${BREW_PREFIX}/bin/brew"; then
        echo "[*] Installing Homebrew into shared volume via '$SYSTEMD_CONTAINER' as '$TARGET_USER'..."
        podman exec --user "$TARGET_USER" \
            -e "NONINTERACTIVE=1" \
            -e "HOMEBREW_NO_SUDO=1" \
            -e "HOMEBREW_CACHE=${BREW_PREFIX}/.cache" \
            "$SYSTEMD_CONTAINER" \
            bash -c '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    else
        echo "[*] Homebrew already installed in shared volume ($BREW_PREFIX/bin/brew)."
    fi

    [ "$was_shared_running" -eq 0 ] && podman stop -t 5 "$SHARED_CONTAINER" >/dev/null || true
    [ "$was_systemd_running" -eq 0 ] && podman stop -t 5 "$SYSTEMD_CONTAINER" >/dev/null || true

    echo "[+] Shared Homebrew configured! Use 'brew' from either enter-shared or enter-systemd."
}

do_revert() {
    local was_shared_running=0 was_systemd_running=0
    [ "$(podman inspect "$SHARED_CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)" = "running" ] && was_shared_running=1
    [ "$(podman inspect "$SYSTEMD_CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)" = "running" ] && was_systemd_running=1

    for cname in "$SYSTEMD_CONTAINER" "$SHARED_CONTAINER"; do
        if podman container exists "$cname" 2>/dev/null; then
            ensure_running "$cname"
            revert_container_brew "$cname"
        fi
    done

    [ "$was_systemd_running" -eq 0 ] && podman container exists "$SYSTEMD_CONTAINER" 2>/dev/null && podman stop -t 5 "$SYSTEMD_CONTAINER" >/dev/null || true
    [ "$was_shared_running" -eq 0 ] && podman container exists "$SHARED_CONTAINER" 2>/dev/null && podman stop -t 5 "$SHARED_CONTAINER" >/dev/null || true

    if [ "$KEEP_VOLUME" = "false" ]; then
        echo "[*] Removing Podman volume '$VOLUME_NAME'..."
        podman volume rm -f "$VOLUME_NAME" 2>/dev/null || true
    else
        echo "[*] Keeping Podman volume '$VOLUME_NAME'."
    fi

    echo "[+] Shared Homebrew reverted cleanly."
}

do_status() {
    local vol_state="missing"
    podman volume exists "$VOLUME_NAME" 2>/dev/null && vol_state="present ($VOL_HOST_DATA)"
    echo "Podman volume '$VOLUME_NAME': $vol_state"

    for cname in "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER"; do
        local st
        st=$(podman inspect "$cname" --format '{{.State.Status}}' 2>/dev/null || echo "missing")
        if [ "$st" != "running" ]; then
            echo "Container '$cname': $st (start to inspect live mount)"
            continue
        fi
        local mnt="no" brew="no"
        podman exec "$cname" mountpoint -q "$BREW_PREFIX" 2>/dev/null && mnt="yes"
        podman exec "$cname" test -x "${BREW_PREFIX}/bin/brew" 2>/dev/null && brew="yes"
        echo "Container '$cname': running | mounted=$mnt | brew=$brew"
    done
}

case "$ACTION" in
    apply)  do_apply ;;
    revert) do_revert ;;
    status) do_status ;;
esac
