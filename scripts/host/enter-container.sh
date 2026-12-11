#!/bin/bash
# ==============================================================================
# enter-container.sh - Enter or execute commands inside fedora-shared-box or
#                      fedora-systemd-box rootlessly via /run/podman/podman.sock
#                      (Installed as enter-dual-box, enter-shared, enter-systemd)
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-dual-box.conf"
SHARED_CONTAINER="fedora-shared-box"
SYSTEMD_CONTAINER="fedora-systemd-box"
DEFAULT_CONTAINER="$SHARED_CONTAINER"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

SOCKET="unix:///run/podman/podman.sock"
INVOKED_AS="$(basename "$0")"
TARGET_EXPLICIT=0
LOCKED_BY_INVOCATION=0
CONTAINER="${CONTAINER_NAME:-$DEFAULT_CONTAINER}"

case "$INVOKED_AS" in
    enter-shared)
        CONTAINER="$SHARED_CONTAINER"
        TARGET_EXPLICIT=1
        LOCKED_BY_INVOCATION=1
        ;;
    enter-systemd)
        CONTAINER="$SYSTEMD_CONTAINER"
        TARGET_EXPLICIT=1
        LOCKED_BY_INVOCATION=1
        ;;
esac

usage() {
    if [ "$LOCKED_BY_INVOCATION" -eq 1 ]; then
        cat << EOF
Usage: $INVOKED_AS [OPTIONS] [COMMAND [ARGS...]]

Enter or execute commands inside '$CONTAINER' as a user matching your host
UID and GID via the Podman system socket (auto-starts on demand).
EOF
    else
        cat << EOF
Usage: $INVOKED_AS [TARGET] [OPTIONS] [COMMAND [ARGS...]]

Enter or execute commands inside Fedora Dual Box containers as a user matching
your host UID and GID via the Podman system socket (auto-starts on demand).

Targets:
  shared | --shared            Target shared-PID container ($SHARED_CONTAINER)
  systemd | --systemd          Target private-PID systemd container ($SYSTEMD_CONTAINER)
  -c, --container <NAME>       Target an explicit container name
EOF
    fi
    cat << EOF

Options:
  --status                     Show container status (both if no target given)
  --stop                       Stop container cleanly (both if no target given)
  -h, --help                   Display this help message

Environment variables:
  CONTAINER_USER               Override target user, UID, or UID:GID
  CONTAINER_NAME               Override default container name
EOF
    exit 0
}

ACTION=""
while [ $# -gt 0 ]; do
    case "$1" in
        shared|--shared)
            [ "$LOCKED_BY_INVOCATION" -eq 0 ] || break
            CONTAINER="$SHARED_CONTAINER"
            TARGET_EXPLICIT=1
            shift
            ;;
        systemd|--systemd)
            [ "$LOCKED_BY_INVOCATION" -eq 0 ] || break
            CONTAINER="$SYSTEMD_CONTAINER"
            TARGET_EXPLICIT=1
            shift
            ;;
        -c|--container)
            [ "$LOCKED_BY_INVOCATION" -eq 0 ] || break
            [ $# -ge 2 ] || { echo "Error: --container requires a name." >&2; exit 1; }
            CONTAINER="$2"
            TARGET_EXPLICIT=1
            shift 2
            ;;
        --status)
            ACTION="status"
            shift
            ;;
        --stop)
            ACTION="stop"
            shift
            ;;
        -h|--help)
            usage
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

pod_status() {
    podman --remote --url "$SOCKET" inspect "$1" --format '{{.State.Status}}' 2>/dev/null || echo "missing"
}

if [ "$ACTION" = "status" ]; then
    if [ "$TARGET_EXPLICIT" -eq 1 ]; then
        echo "Container '$CONTAINER': $(pod_status "$CONTAINER")"
    else
        echo "Shared-PID  ('$SHARED_CONTAINER'): $(pod_status "$SHARED_CONTAINER")"
        echo "Systemd-PID ('$SYSTEMD_CONTAINER'): $(pod_status "$SYSTEMD_CONTAINER")"
    fi
    exit 0
fi

if [ "$ACTION" = "stop" ]; then
    targets=("$CONTAINER")
    [ "$TARGET_EXPLICIT" -eq 0 ] && targets=("$SHARED_CONTAINER" "$SYSTEMD_CONTAINER")
    for cname in "${targets[@]}"; do
        st=$(pod_status "$cname")
        if [ "$st" = "running" ]; then
            podman --remote --url "$SOCKET" stop -t 5 "$cname" >/dev/null
            echo "Stopped '$cname'."
        else
            echo "Container '$cname' is not running ($st)."
        fi
    done
    exit 0
fi

# Auto-start target container on demand
status=$(podman --remote --url "$SOCKET" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)
if [ -z "$status" ]; then
    echo "Error: Container '$CONTAINER' does not exist or socket '$SOCKET' is inaccessible." >&2
    exit 1
fi

if [ "$status" != "running" ]; then
    podman --remote --url "$SOCKET" start "$CONTAINER" >/dev/null
    podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
        role=$(cat /etc/dual-box-role 2>/dev/null || echo "shared")
        for _ in $(seq 1 50); do
            if [ "$role" = "systemd" ]; then
                if systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && [ -f /run/.dualbox-ready ]; then
                    break
                fi
            elif [ -f /run/.dualbox-ready ]; then
                break
            fi
            sleep 0.2
        done
    ' 2>/dev/null || true
fi

resolve_requested_identity() {
    local spec="${CONTAINER_USER:-}"
    if [ -z "$spec" ]; then
        REQ_UID=$(id -u)
        local host_pw
        host_pw=$(getent passwd "$REQ_UID" 2>/dev/null || true)
        if [ -n "$host_pw" ]; then
            IFS=: read -r REQ_NAME _ _ REQ_GID _ _ _ <<< "$host_pw"
        else
            REQ_GID=$(id -g)
            REQ_NAME=$(id -un 2>/dev/null || printf 'host-%s' "$REQ_UID")
        fi
        return 0
    fi

    local entry=""
    if [[ "$spec" =~ ^([0-9]+):([0-9]+)$ ]]; then
        REQ_UID="${BASH_REMATCH[1]}"
        REQ_GID="${BASH_REMATCH[2]}"
        entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$REQ_UID" 2>/dev/null || getent passwd "$REQ_UID" 2>/dev/null || true)
        REQ_NAME="${entry%%:*}"
        REQ_NAME="${REQ_NAME:-host-$REQ_UID}"
        return 0
    fi

    if [[ "$spec" =~ ^[0-9]+$ ]]; then
        REQ_UID="$spec"
        entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$REQ_UID" 2>/dev/null || getent passwd "$REQ_UID" 2>/dev/null || true)
        if [ -z "$entry" ]; then
            echo "Error: UID '$REQ_UID' does not exist in container '$CONTAINER' or on the host (use UID:GID to create)." >&2
            exit 1
        fi
        IFS=: read -r REQ_NAME _ _ REQ_GID _ _ _ <<< "$entry"
        return 0
    fi

    entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$spec" 2>/dev/null || getent passwd "$spec" 2>/dev/null || true)
    if [ -z "$entry" ]; then
        echo "Error: User '$spec' does not exist in container '$CONTAINER' or on the host." >&2
        exit 1
    fi
    IFS=: read -r REQ_NAME _ REQ_UID REQ_GID _ _ _ <<< "$entry"
}

probe_user_in_container() {
    local req_uid="$1"
    local req_gid="$2"
    podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
        role=$(cat /etc/dual-box-role 2>/dev/null || echo "shared")
        if [ "$1" -ge 1000 ] && [ -d "/mnt/host/run/user/$1" ]; then
            if [ "$role" = "systemd" ]; then
                dst="/run/host-user/$1"
            else
                dst="/run/user/$1"
            fi
            c_dev=$(stat -c "%d" "$dst" 2>/dev/null || true)
            h_dev=$(stat -c "%d" "/mnt/host/run/user/$1" 2>/dev/null || true)
            if [ "$c_dev" != "$h_dev" ]; then
                mountpoint -q "$dst" 2>/dev/null && umount -l "$dst" 2>/dev/null || true
                mkdir -p "$dst"
                mount --rbind "/mnt/host/run/user/$1" "$dst" 2>/dev/null && \
                    mount --make-rslave "$dst" 2>/dev/null || true
            fi
            if [ "$role" = "systemd" ] && [ -d "/run/user/$1" ]; then
                for sock in "$dst"/wayland-* "$dst"/pipewire-* "$dst"/pulse; do
                    [ -e "$sock" ] || continue
                    base=$(basename "$sock")
                    [ -e "/run/user/$1/$base" ] || ln -sf "$sock" "/run/user/$1/$base" 2>/dev/null || true
                done
            fi
        fi
        pw=$(getent passwd "$1" 2>/dev/null || true)
        gr=$(getent group "$2" 2>/dev/null || true)
        epath=""
        if [ -f /etc/dual-box-path ]; then
            epath=$(grep -v "^[[:space:]]*#" /etc/dual-box-path | awk "NF" | paste -sd: - || true)
        fi
        if [ -n "$pw" ]; then
            IFS=: read -r u _ uid gid _ home _ <<< "$pw"
            printf "FOUND|%s|%s|%s|%s|%s|%s|%s\n" "$u" "$uid" "$gid" "$home" "${gr:+1}" "$role" "$epath"
        else
            printf "MISSING|||||%s|%s|%s\n" "${gr:+1}" "$role" "$epath"
        fi
    ' _ "$req_uid" "$req_gid"
}

prompt_create_user() {
    local kind="$1"
    local req_name="$2"
    local req_uid="$3"
    local req_gid="$4"
    local reply=""

    if [ "$kind" = "user" ]; then
        printf "User '%s' (UID: %s, GID: %s) does not exist in container '%s'.\n" \
            "$req_name" "$req_uid" "$req_gid" "$CONTAINER" >&2
    else
        printf "Group (GID: %s) for user '%s' (UID: %s) does not exist in container '%s'.\n" \
            "$req_gid" "$req_name" "$req_uid" "$CONTAINER" >&2
    fi

    if [ -t 0 ]; then
        read -r -p "Create it in container '$CONTAINER'? [Y/n]: " reply || return 1
        reply="${reply:-y}"
    else
        printf "Create it in container '%s'? [y/N]: " "$CONTAINER" >&2
        if ! read -r reply; then
            printf "\n" >&2
            return 1
        fi
        printf "\n" >&2
    fi

    case "$reply" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

resolve_requested_identity

IFS='|' read -r ctr_state ctr_user _ ctr_gid ctr_home ctr_has_grp ctr_role ctr_extra_path <<< "$(probe_user_in_container "$REQ_UID" "$REQ_GID")"
if [ "$ctr_state" != "FOUND" ] || [ -z "$ctr_has_grp" ]; then
    prompt_kind="user"
    [ "$ctr_state" = "FOUND" ] && prompt_kind="group"
    if ! prompt_create_user "$prompt_kind" "$REQ_NAME" "$REQ_UID" "$REQ_GID"; then
        echo "Aborted: matching container user/group was not created." >&2
        exit 1
    fi
    printf '\n' | podman --remote --url "$SOCKET" exec -i "$CONTAINER" \
        /usr/local/bin/setup-user.sh "$REQ_NAME" "$REQ_UID" "$REQ_GID"
    IFS='|' read -r ctr_state ctr_user _ ctr_gid ctr_home ctr_has_grp ctr_role ctr_extra_path <<< "$(probe_user_in_container "$REQ_UID" "$REQ_GID")"
fi

EXEC_USER="$REQ_UID:$REQ_GID"
if [ -n "${ctr_user:-}" ] && [ "${ctr_gid:-}" = "$REQ_GID" ]; then
    EXEC_USER="$ctr_user"
fi

TTY_FLAG=""
[ -t 0 ] && [ -t 1 ] && TTY_FLAG="-t"

WORKDIR="${ctr_home:-}"
if [ -z "$WORKDIR" ]; then
    [ "$REQ_UID" -eq 0 ] && WORKDIR="/root" || WORKDIR="/home/$REQ_NAME"
fi

resolve_host_cmd_path() {
    local orig="$1"
    [[ "$orig" == */* ]] || return 0
    [[ "$orig" == /mnt/host/* ]] && return 0
    [ -e "$orig" ] || return 0

    local host_abs host_pwd
    host_abs=$(readlink -f -- "$orig" 2>/dev/null || printf '%s' "$orig")
    host_pwd=$(pwd -P 2>/dev/null || printf '%s' "$PWD")

    if [[ "$orig" == /* ]]; then
        local resolved
        resolved=$(podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
            orig="$1"
            habs="$2"
            if [ -e "$orig" ]; then
                printf "%s\n" "$orig"
            elif [ -e "/mnt/host$orig" ]; then
                printf "/mnt/host%s\n" "$orig"
            elif [ -e "/mnt/host$habs" ]; then
                printf "/mnt/host%s\n" "$habs"
            else
                printf "%s\n" "$orig"
            fi
        ' _ "$orig" "$host_abs" 2>/dev/null || printf '%s' "$orig")
        CMD_ARG0="$resolved"
    else
        local check_res
        check_res=$(podman --remote --url "$SOCKET" exec --workdir "$WORKDIR" "$CONTAINER" bash -c '
            orig="$1"
            hpwd="$2"
            habs="$3"
            if [ -e "$orig" ]; then
                printf "KEEP|\n"
            elif [ -d "/mnt/host$hpwd" ] && [ -e "/mnt/host$hpwd/$orig" ]; then
                printf "CWD|/mnt/host%s\n" "$hpwd"
            elif [ -e "/mnt/host$habs" ]; then
                printf "ABS|/mnt/host%s\n" "$habs"
            else
                printf "KEEP|\n"
            fi
        ' _ "$orig" "$host_pwd" "$host_abs" 2>/dev/null || printf 'KEEP|')
        local mode="${check_res%%|*}"
        local val="${check_res#*|}"
        case "$mode" in
            CWD) WORKDIR="$val" ;;
            ABS) CMD_ARG0="$val" ;;
        esac
    fi
}

if [ $# -gt 0 ]; then
    CMD_ARG0="$1"
    resolve_host_cmd_path "$1"
    set -- "$CMD_ARG0" "${@:2}"
fi

ENV_ARGS=(
    -e "LANG=C.UTF-8"
    -e "LC_ALL=C.UTF-8"
)
if [ "$REQ_UID" -ne 0 ] || [ -d "/run/user/$REQ_UID" ]; then
    ENV_ARGS+=(-e "XDG_RUNTIME_DIR=/run/user/$REQ_UID")
fi
[ -n "${TERM:-}" ] && ENV_ARGS+=(-e "TERM=$TERM")
[ -n "${COLORTERM:-}" ] && ENV_ARGS+=(-e "COLORTERM=$COLORTERM")
[ -n "${WAYLAND_DISPLAY:-}" ] && ENV_ARGS+=(-e "WAYLAND_DISPLAY=$WAYLAND_DISPLAY")

if [ "${ctr_role:-shared}" = "systemd" ]; then
    # Inside systemd container, /run/user/<uid> belongs to container systemd-logind;
    # host runtime sockets live at /run/host-user/<uid>.
    if [ -d "/run/user/$REQ_UID" ]; then
        ENV_ARGS+=(-e "HOST_XDG_RUNTIME_DIR=/run/host-user/$REQ_UID")
        [ -S "/run/user/$REQ_UID/bus" ] && ENV_ARGS+=(-e "HOST_DBUS_SESSION_BUS_ADDRESS=unix:path=/run/host-user/$REQ_UID/bus")
    fi
else
    if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS")
    elif [ -S "/run/user/$REQ_UID/bus" ]; then
        ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$REQ_UID/bus")
    fi
fi

if [ $# -eq 0 ]; then
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$EXEC_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        "$CONTAINER" bash -l
else
    if [ -n "${ctr_extra_path:-}" ]; then
        ENV_ARGS+=(-e "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$ctr_extra_path")
    fi
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$EXEC_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        "$CONTAINER" "$@"
fi
