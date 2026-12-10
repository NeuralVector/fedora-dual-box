#!/bin/bash
# ==============================================================================
# revert.sh - 100% full host and dual-container revert based on setup.sh manifest
# ==============================================================================
set -euo pipefail

STATE_FILE="/var/lib/fedora-dual-box.state"
CONF_FILE="/etc/fedora-dual-box.conf"

HAD_PODMAN_GROUP=0
HAD_USER_IN_PODMAN=0
HAD_PODMAN_SOCKET_ENABLED=0
HAD_PODMAN_SOCKET_ACTIVE=0
HAD_PODMAN_SOCKET_DROPIN=0
HAD_ROOT_SOCKET_CONN=0
HAD_SHUTDOWN_UNIT=0
HAD_LIBPOD_CONMON_DROPIN=0
HAD_LIBPOD_DROPIN=0
HAD_HOST_ENV=0

SHARED_CONTAINER="fedora-shared-box"
SHARED_IMAGE="localhost/fedora-shared-box:45"
SYSTEMD_CONTAINER="fedora-systemd-box"
SYSTEMD_IMAGE="localhost/fedora-systemd-box:45"
HOST_USER="${SUDO_USER:-$USER}"
KEEP_IMAGE=false

usage() {
    cat << EOF
Usage: sudo $0 [OPTIONS]

Removes both Fedora Dual Box containers, host wrappers, shutdown ordering
units, Podman socket overrides, and restores exact pre-setup host state.

Options:
  --keep-image        Preserve built container images
  -h, --help          Display this help message
EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keep-image) KEEP_IMAGE=true; shift ;;
            -h|--help)    usage ;;
            *) echo "Error: Unknown argument: $1" >&2; usage ;;
        esac
    done
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: Run as root (e.g. sudo $0)." >&2
        exit 1
    fi
}

load_state() {
    if [ -f "$STATE_FILE" ]; then
        # shellcheck source=/dev/null
        source "$STATE_FILE"
    fi

    if [ "$HOST_USER" = "root" ]; then
        HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "root")
    fi
}

cleanup_containers_and_images() {
    for cname in "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER"; do
        echo "[*] Removing container '$cname'..."
        podman rm -f -t 5 "$cname" 2>/dev/null || true
    done
    for suffix in var-lib var-cache var-log; do
        podman volume rm -f "${SYSTEMD_CONTAINER}-${suffix}" 2>/dev/null || true
    done

    echo "[*] Removing host wrappers & config..."
    rm -f /usr/local/bin/enter-dual-box \
          /usr/local/bin/enter-shared \
          /usr/local/bin/enter-systemd \
          /usr/local/bin/dual-box-host-env \
          "$CONF_FILE"

    if [ -L /usr/local/bin/enter-container ] && [ "$(readlink /usr/local/bin/enter-container)" = "/usr/local/bin/enter-dual-box" ]; then
        rm -f /usr/local/bin/enter-container
    fi
    if [ "$HAD_HOST_ENV" -eq 0 ] && [ -L /usr/local/bin/host-env ]; then
        rm -f /usr/local/bin/host-env
    fi

    if [ "$KEEP_IMAGE" = "false" ]; then
        for img in "$SHARED_IMAGE" "$SYSTEMD_IMAGE"; do
            echo "[*] Removing image '$img'..."
            if podman image exists "$img" 2>/dev/null; then
                podman rmi -f "$img" 2>/dev/null || true
            fi
        done
        podman image prune -f 2>/dev/null || true
    else
        echo "[*] Keeping container images ($SHARED_IMAGE, $SYSTEMD_IMAGE)."
    fi
}

cleanup_host_systemd() {
    if [ "$HAD_LIBPOD_CONMON_DROPIN" -eq 0 ]; then
        rm -f /etc/systemd/system/libpod-conmon-.scope.d/20-dual-box-stop-order.conf
        rmdir /etc/systemd/system/libpod-conmon-.scope.d 2>/dev/null || true
    fi
    if [ "$HAD_LIBPOD_DROPIN" -eq 0 ]; then
        rm -f /etc/systemd/system/libpod-.scope.d/20-dual-box-stop-order.conf
        rmdir /etc/systemd/system/libpod-.scope.d 2>/dev/null || true
    fi
    if [ "$HAD_SHUTDOWN_UNIT" -eq 0 ] && [ -f /etc/systemd/system/fedora-dual-box-shutdown.service ]; then
        systemctl disable --now fedora-dual-box-shutdown.service 2>/dev/null || true
        rm -f /etc/systemd/system/fedora-dual-box-shutdown.service
    fi

    if [ "$HAD_PODMAN_SOCKET_DROPIN" -eq 0 ]; then
        rm -f /etc/systemd/system/podman.socket.d/10-dual-box-socket.conf
        rmdir /etc/systemd/system/podman.socket.d 2>/dev/null || true
    fi
    if [ "$HAD_PODMAN_SOCKET_ENABLED" -eq 0 ]; then
        systemctl disable podman.socket 2>/dev/null || true
    fi
    if [ "$HAD_PODMAN_SOCKET_ACTIVE" -eq 0 ]; then
        systemctl stop podman.socket 2>/dev/null || true
        chmod 0700 /run/podman 2>/dev/null || true
    else
        chmod 0700 /run/podman 2>/dev/null || true
        systemctl restart podman.socket 2>/dev/null || true
    fi
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null || true
}

cleanup_host_user_access() {
    if [ "$HOST_USER" != "root" ] && id "$HOST_USER" >/dev/null 2>&1; then
        if [ "$HAD_ROOT_SOCKET_CONN" -eq 0 ]; then
            su - "$HOST_USER" -c 'podman system connection rm root-socket 2>/dev/null || true' 2>/dev/null || true
        fi
        if [ "$HAD_USER_IN_PODMAN" -eq 0 ] && id -nG "$HOST_USER" | grep -qw "podman"; then
            echo "[*] Removing '$HOST_USER' from 'podman' group..."
            gpasswd -d "$HOST_USER" podman 2>/dev/null || true
        fi
    fi

    if [ "$HAD_PODMAN_GROUP" -eq 0 ] && grep -q "^podman:" /etc/group; then
        local members
        members=$(awk -F: '$1=="podman" {print $4}' /etc/group)
        if [ -z "$members" ]; then
            groupdel podman 2>/dev/null || true
            echo "[*] Removed 'podman' group."
        fi
    fi
}

main() {
    parse_args "$@"
    require_root
    load_state

    echo "=========================================================="
    echo " Starting 100% Host & Dual-Container Revert"
    echo " Shared Container  : $SHARED_CONTAINER ($SHARED_IMAGE)"
    echo " Systemd Container : $SYSTEMD_CONTAINER ($SYSTEMD_IMAGE)"
    echo " Keep Images       : $KEEP_IMAGE"
    echo "=========================================================="

    cleanup_containers_and_images
    cleanup_host_systemd
    cleanup_host_user_access

    rm -f "$STATE_FILE"

    echo "=========================================================="
    echo " Revert Complete! Host systemd status:"
    systemctl --failed || true
    echo "=========================================================="
}

main "$@"
