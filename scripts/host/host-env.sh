#!/bin/bash
# ==============================================================================
# host-env.sh - Run container commands with host session environment
#               (XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS, Wayland, optional
#               host $HOME) without replacing container /run/user/<uid>.
#
# Usage:
#   host-env [--shared|--systemd|-c NAME] [--home] [COMMAND [ARGS...]]
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-dual-box.conf"
if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER_NAME="${DEFAULT_CONTAINER:-${SHARED_CONTAINER:-fedora-shared-box}}"
TARGET_SELECTOR="shared"

if [ -d "/mnt/host" ]; then
    IS_INSIDE_CONTAINER=1
else
    IS_INSIDE_CONTAINER=0
fi

if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
    HOST_USER="${HOST_USER:-$(id -un)}"
    HOST_UID="${HOST_UID:-$(id -u)}"
    if [ "$HOST_UID" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then
        HOST_USER="$SUDO_USER"
        HOST_UID=$(id -u "$HOST_USER")
    fi
else
    if [ -z "${HOST_UID:-}" ] || [ "${HOST_UID:-0}" -eq 0 ]; then
        HOST_USER="${SUDO_USER:-$(id -un 1000 2>/dev/null || id -un)}"
        HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo 1000)
    else
        HOST_USER="${HOST_USER:-$(id -un "$HOST_UID" 2>/dev/null || echo core)}"
    fi
fi

USE_HOST_HOME=0
while [ $# -gt 0 ]; do
    case "$1" in
        --shared)
            CONTAINER_NAME="${SHARED_CONTAINER:-fedora-shared-box}"
            TARGET_SELECTOR="shared"
            shift
            ;;
        --systemd)
            CONTAINER_NAME="${SYSTEMD_CONTAINER:-fedora-systemd-box}"
            TARGET_SELECTOR="systemd"
            shift
            ;;
        -c|--container)
            [ $# -ge 2 ] || { echo "Error: --container requires a name." >&2; exit 1; }
            CONTAINER_NAME="$2"
            TARGET_SELECTOR="$2"
            shift 2
            ;;
        --home)
            USE_HOST_HOME=1
            shift
            ;;
        -h|--help)
            grep -E "^# (Usage:|  )" "$0" | sed 's/^# //'
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done

if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
    if [ -d "/run/host-user/$HOST_UID" ]; then
        HOST_RUN="/run/host-user/$HOST_UID"
    else
        HOST_RUN="/mnt/host/run/user/$HOST_UID"
    fi

    ENV_VARS=(
        "XDG_RUNTIME_DIR=$HOST_RUN"
        "DBUS_SESSION_BUS_ADDRESS=unix:path=$HOST_RUN/bus"
        "XDG_DATA_DIRS=/mnt/host/usr/share:/mnt/host/var/lib/flatpak/exports/share:/usr/local/share:/usr/share"
        "XDG_CONFIG_DIRS=/mnt/host/etc/xdg:/etc/xdg"
    )
    [ -n "${WAYLAND_DISPLAY:-}" ] && ENV_VARS+=("WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
    [ -n "${DISPLAY:-}" ] && ENV_VARS+=("DISPLAY=$DISPLAY")
    [ -n "${TERM:-}" ] && ENV_VARS+=("TERM=$TERM")
    [ -n "${COLORTERM:-}" ] && ENV_VARS+=("COLORTERM=$COLORTERM")
    if [ "$USE_HOST_HOME" -eq 1 ]; then
        if [ -d "/mnt/host/var/home/$HOST_USER" ]; then
            ENV_VARS+=("HOME=/mnt/host/var/home/$HOST_USER")
        else
            ENV_VARS+=("HOME=/mnt/host/home/$HOST_USER")
        fi
    fi

    for var in "${ENV_VARS[@]}"; do
        export "$var"
    done
    if [ $# -eq 0 ]; then
        exec bash -l
    else
        exec "$@"
    fi
else
    ENTRY_CMD="/usr/local/bin/enter-dual-box"
    [ -x "$ENTRY_CMD" ] || ENTRY_CMD="enter-dual-box"
    DISPATCH_ARGS=()
    [ "$USE_HOST_HOME" -eq 1 ] && DISPATCH_ARGS+=("--home")
    if [[ "$TARGET_SELECTOR" == "shared" || "$TARGET_SELECTOR" == "systemd" ]]; then
        TARGET_ARGS=("--$TARGET_SELECTOR")
    else
        TARGET_ARGS=("-c" "$CONTAINER_NAME")
    fi
    if [ $# -eq 0 ]; then
        exec "$ENTRY_CMD" "${TARGET_ARGS[@]}" host-env "${DISPATCH_ARGS[@]}" bash -l
    else
        exec "$ENTRY_CMD" "${TARGET_ARGS[@]}" host-env "${DISPATCH_ARGS[@]}" "$@"
    fi
fi
