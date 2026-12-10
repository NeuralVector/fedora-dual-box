#!/bin/bash
# ==============================================================================
# setup.sh - Reproducible, 100% revertable deployment of Fedora Dual Box:
#   1. Shared-PID container (Toolbox-style, isolated $HOME, /mnt/host)
#   2. Private-PID systemd container (PID 1 systemd, --net=host, --ipc=host,
#      isolated $HOME, /mnt/host, /run/host-user/<uid>)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_FILES_DIR="$SCRIPT_DIR/files/host"
STATE_FILE="/var/lib/fedora-dual-box.state"
CONF_FILE="/etc/fedora-dual-box.conf"

SHARED_CONTAINER="fedora-shared-box"
SHARED_IMAGE="localhost/fedora-shared-box:45"
SYSTEMD_CONTAINER="fedora-systemd-box"
SYSTEMD_IMAGE="localhost/fedora-systemd-box:45"

TARGET_USER=""
TARGET_PASSWORD=""
PASSWORD_SPECIFIED=false
REBUILD_IMAGE=true
INSTALL_HOST_WRAPPERS=true
START_ON_SETUP=false

SHARED_PACKAGES=(
    systemd sudo procps-ng which coreutils-full glibc-all-langpacks
    bash-completion findutils iproute iputils openssh-clients
    flatpak-xdg-utils wl-clipboard ncurses less
)

SYSTEMD_PACKAGES=(
    systemd dbus-broker sudo procps-ng which coreutils-full glibc-all-langpacks
    bash-completion findutils iproute iputils openssh-clients
    flatpak-xdg-utils wl-clipboard ncurses less fuse3
)

usage() {
    cat << EOF
Usage: sudo $0 [OPTIONS]

Options:
  -u, --user <USERNAME>         Container non-root username (default: calling host user)
  -p, --password <PASSWORD>     Password for container user (default: prompt or none)
  --shared-name <NAME>          Shared-PID container name (default: $SHARED_CONTAINER)
  --systemd-name <NAME>         Private-PID systemd container name (default: $SYSTEMD_CONTAINER)
  --shared-image <NAME>         Shared-PID image name (default: $SHARED_IMAGE)
  --systemd-image <NAME>        Private-PID systemd image name (default: $SYSTEMD_IMAGE)
  --no-rebuild                  Skip rebuilding images if they already exist
  --no-host-wrappers            Skip installing host entry/env wrappers
  --start                       Leave both containers running after setup (default: on-demand)
  -h, --help                    Display this help message
EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -u|--user)           TARGET_USER="$2"; shift 2 ;;
            -p|--password)       TARGET_PASSWORD="$2"; PASSWORD_SPECIFIED=true; shift 2 ;;
            --shared-name)       SHARED_CONTAINER="$2"; shift 2 ;;
            --systemd-name)      SYSTEMD_CONTAINER="$2"; shift 2 ;;
            --shared-image)      SHARED_IMAGE="$2"; shift 2 ;;
            --systemd-image)     SYSTEMD_IMAGE="$2"; shift 2 ;;
            --no-rebuild)        REBUILD_IMAGE=false; shift ;;
            --no-host-wrappers)  INSTALL_HOST_WRAPPERS=false; shift ;;
            --start)             START_ON_SETUP=true; shift ;;
            -h|--help)           usage ;;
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

resolve_host_identity() {
    HOST_USER="${SUDO_USER:-$USER}"
    if [ "$HOST_USER" = "root" ]; then
        HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "root")
    fi
    HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo "1000")
    HOST_GID=$(id -g "$HOST_USER" 2>/dev/null || echo "1000")
}

prompt_target_user() {
    if [ -z "$TARGET_USER" ]; then
        if [ -t 0 ]; then
            read -r -p "Enter username for container user [default: $HOST_USER]: " input_user
            TARGET_USER="${input_user:-$HOST_USER}"
        else
            TARGET_USER="$HOST_USER"
        fi
    fi

    if [ "$PASSWORD_SPECIFIED" = "false" ] && [ -t 0 ]; then
        while true; do
            read -r -s -p "Enter password for '$TARGET_USER' (leave blank for none): " input_pwd
            echo ""
            if [ -z "$input_pwd" ]; then
                TARGET_PASSWORD=""
                break
            fi
            read -r -s -p "Confirm password for '$TARGET_USER': " confirm_pwd
            echo ""
            if [ "$input_pwd" = "$confirm_pwd" ]; then
                TARGET_PASSWORD="$input_pwd"
                break
            fi
            echo "Passwords do not match. Please try again." >&2
        done
    fi
}

record_host_state() {
    # Only record pre-setup baseline on first run so re-runs keep original host state
    [ -f "$STATE_FILE" ] && return 0

    local had_podman_group=0 had_user_in_podman=0
    local had_socket_enabled=0 had_socket_active=0 had_socket_dropin=0
    local had_root_socket_conn=0 had_shutdown_unit=0
    local had_conmon_dropin=0 had_libpod_dropin=0
    local had_enter_container=0 had_host_env=0

    grep -q "^podman:" /etc/group && had_podman_group=1 || true
    id -nG "$HOST_USER" 2>/dev/null | grep -qw "podman" && had_user_in_podman=1 || true
    systemctl is-enabled podman.socket >/dev/null 2>&1 && had_socket_enabled=1 || true
    systemctl is-active podman.socket >/dev/null 2>&1 && had_socket_active=1 || true
    [ -f /etc/systemd/system/podman.socket.d/10-dual-box-socket.conf ] && had_socket_dropin=1 || true
    if [ "$HOST_USER" != "root" ]; then
        su - "$HOST_USER" -c 'podman system connection list --format "{{.Name}}" 2>/dev/null' \
            | grep -qx "root-socket" && had_root_socket_conn=1 || true
    fi
    [ -f /etc/systemd/system/fedora-dual-box-shutdown.service ] && had_shutdown_unit=1 || true
    [ -f /etc/systemd/system/libpod-conmon-.scope.d/20-dual-box-stop-order.conf ] && had_conmon_dropin=1 || true
    [ -f /etc/systemd/system/libpod-.scope.d/20-dual-box-stop-order.conf ] && had_libpod_dropin=1 || true
    [ -e /usr/local/bin/enter-container ] && had_enter_container=1 || true
    [ -e /usr/local/bin/host-env ] && had_host_env=1 || true

    cat << EOF > "$STATE_FILE"
HAD_PODMAN_GROUP=$had_podman_group
HAD_USER_IN_PODMAN=$had_user_in_podman
HAD_PODMAN_SOCKET_ENABLED=$had_socket_enabled
HAD_PODMAN_SOCKET_ACTIVE=$had_socket_active
HAD_PODMAN_SOCKET_DROPIN=$had_socket_dropin
HAD_ROOT_SOCKET_CONN=$had_root_socket_conn
HAD_SHUTDOWN_UNIT=$had_shutdown_unit
HAD_LIBPOD_CONMON_DROPIN=$had_conmon_dropin
HAD_LIBPOD_DROPIN=$had_libpod_dropin
HAD_ENTER_CONTAINER=$had_enter_container
HAD_HOST_ENV=$had_host_env
SHARED_CONTAINER="$SHARED_CONTAINER"
SHARED_IMAGE="$SHARED_IMAGE"
SYSTEMD_CONTAINER="$SYSTEMD_CONTAINER"
SYSTEMD_IMAGE="$SYSTEMD_IMAGE"
HOST_USER="$HOST_USER"
TARGET_USER="$TARGET_USER"
EOF
    chmod 0600 "$STATE_FILE"
    echo "[*] Recorded initial host state manifest at $STATE_FILE"
}

build_one_image() {
    local image_name="$1"
    local containerfile="$2"
    local packages="$3"

    if [ "$REBUILD_IMAGE" = "true" ] || ! podman image exists "$image_name" 2>/dev/null; then
        echo "[*] Building image '$image_name' from $containerfile..."
        podman build \
            --build-arg "PREINSTALLED_PACKAGES=$packages" \
            -t "$image_name" -f "$containerfile" "$SCRIPT_DIR"
    else
        echo "[*] Using existing image '$image_name'."
    fi
}

build_images() {
    build_one_image "$SHARED_IMAGE" "$SCRIPT_DIR/containers/shared/Containerfile" "${SHARED_PACKAGES[*]}"
    build_one_image "$SYSTEMD_IMAGE" "$SCRIPT_DIR/containers/systemd/Containerfile" "${SYSTEMD_PACKAGES[*]}"
}

write_host_config() {
    cat << EOF > "$CONF_FILE"
SHARED_CONTAINER="$SHARED_CONTAINER"
SYSTEMD_CONTAINER="$SYSTEMD_CONTAINER"
DEFAULT_CONTAINER="$SHARED_CONTAINER"
DEFAULT_USER="$TARGET_USER"
HOST_USER="$HOST_USER"
HOST_UID="$HOST_UID"
HOST_GID="$HOST_GID"
EOF
    chmod 0644 "$CONF_FILE"
}

install_host_unit() {
    local rel_path="$1"
    install -Dm 0644 "$HOST_FILES_DIR/$rel_path" "/$rel_path"
}

configure_host() {
    echo "[*] Configuring host Podman socket access and graceful shutdown ordering..."
    groupadd -f podman
    if id "$HOST_USER" >/dev/null 2>&1; then
        usermod -aG podman "$HOST_USER"
    fi

    write_host_config

    install_host_unit "etc/systemd/system/podman.socket.d/10-dual-box-socket.conf"
    install_host_unit "etc/systemd/system/fedora-dual-box-shutdown.service"
    install_host_unit "etc/systemd/system/libpod-conmon-.scope.d/20-dual-box-stop-order.conf"
    install_host_unit "etc/systemd/system/libpod-.scope.d/20-dual-box-stop-order.conf"

    systemctl daemon-reload
    systemctl enable podman.socket
    systemctl stop podman.socket 2>/dev/null || true
    chmod 0755 /run/podman 2>/dev/null || true
    systemctl start podman.socket
    systemctl enable --now fedora-dual-box-shutdown.service
    echo "    + Configured Podman socket and dual-container shutdown ordering."
}

ensure_host_runtime_dir() {
    local host_runtime_dir="/run/user/$HOST_UID"
    if [ ! -d "$host_runtime_dir" ]; then
        install -d -m 0700 -o "$HOST_UID" -g "$HOST_GID" "$host_runtime_dir"
    fi
}

wait_for_ready() {
    local container_name="$1"
    local mode="$2"
    local i=0
    while [ $i -lt 50 ]; do
        if [ "$mode" = "systemd" ]; then
            if podman exec "$container_name" systemctl is-system-running 2>/dev/null | grep -qE 'running|degraded'; then
                if podman exec "$container_name" test -f /run/.dualbox-ready 2>/dev/null; then
                    return 0
                fi
            fi
        else
            if podman exec "$container_name" test -f /run/.dualbox-ready 2>/dev/null; then
                return 0
            fi
        fi
        sleep 0.2
        i=$((i + 1))
    done
    echo "Warning: Timed out waiting for '$container_name' readiness marker; proceeding anyway." >&2
}

deploy_shared_container() {
    ensure_host_runtime_dir
    if podman container exists "$SHARED_CONTAINER" 2>/dev/null; then
        echo "[*] Replacing existing shared-PID container '$SHARED_CONTAINER'..."
        podman rm -f "$SHARED_CONTAINER" >/dev/null
    fi

    local extra_args=()
    [ -e /etc/localtime ] && extra_args+=(--tz=local)
    [ -d /lib/modules ] && extra_args+=(-v /lib/modules:/lib/modules:ro)
    [ -d /var/log/journal ] && extra_args+=(-v /var/log/journal:/var/log/journal:ro)
    [ -d /run/log/journal ] && extra_args+=(-v /run/log/journal:/run/log/journal:ro)
    [ -d /run/media ] && extra_args+=(-v /run/media:/run/media:rslave)
    [ -d /run/libvirt ] && extra_args+=(-v /run/libvirt:/run/libvirt:rw)

    echo "[*] Starting shared-PID container '$SHARED_CONTAINER' (Toolbox-style, /mnt/host)..."
    podman run -d --name "$SHARED_CONTAINER" \
        --hostname "$SHARED_CONTAINER" \
        --privileged \
        --security-opt label=disable \
        --security-opt unmask=all \
        --pid=host \
        --cgroupns=host \
        --net=host \
        --ipc=host \
        --ulimit host \
        --dns=none \
        --no-hosts \
        --restart=no \
        --label com.github.containers.toolbox=true \
        --mount type=devpts,destination=/dev/pts \
        -v /:/mnt/host:rslave \
        -v /dev:/dev:rslave \
        -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        -v /run/udev:/run/udev:rw \
        -v /run/systemd:/run/systemd:rw \
        -v /run/dbus/system_bus_socket:/run/dbus/system_bus_socket:rw \
        -v "/run/user/$HOST_UID:/run/user/$HOST_UID:rw,rslave" \
        "${extra_args[@]}" \
        "$SHARED_IMAGE"

    wait_for_ready "$SHARED_CONTAINER" "shared"
}

deploy_systemd_container() {
    ensure_host_runtime_dir
    if podman container exists "$SYSTEMD_CONTAINER" 2>/dev/null; then
        echo "[*] Replacing existing private-PID systemd container '$SYSTEMD_CONTAINER'..."
        podman rm -f "$SYSTEMD_CONTAINER" >/dev/null
    fi
    for suffix in var-lib var-cache var-log; do
        podman volume rm -f "${SYSTEMD_CONTAINER}-${suffix}" >/dev/null 2>&1 || true
    done

    local extra_args=()
    [ -e /etc/localtime ] && extra_args+=(--tz=local)
    [ -d /lib/modules ] && extra_args+=(-v /lib/modules:/lib/modules:ro)

    echo "[*] Starting private-PID systemd container '$SYSTEMD_CONTAINER' (--systemd=always, --net=host, --ipc=host)..."
    podman run -d --name "$SYSTEMD_CONTAINER" \
        --hostname "$SYSTEMD_CONTAINER" \
        --systemd=always \
        --privileged \
        --security-opt label=disable \
        --security-opt unmask=all \
        --pid=private \
        --cgroupns=private \
        --net=host \
        --ipc=host \
        --ulimit host \
        --dns=none \
        --no-hosts \
        --restart=no \
        -v "${SYSTEMD_CONTAINER}-var-lib:/var/lib" \
        -v "${SYSTEMD_CONTAINER}-var-cache:/var/cache" \
        -v "${SYSTEMD_CONTAINER}-var-log:/var/log" \
        -v /:/mnt/host:rslave \
        -v "/run/user/$HOST_UID:/run/host-user/$HOST_UID:rw,rslave" \
        "${extra_args[@]}" \
        "$SYSTEMD_IMAGE"

    wait_for_ready "$SYSTEMD_CONTAINER" "systemd"
}

configure_container_user() {
    local container_name="$1"
    echo "[*] Configuring user '$TARGET_USER' (UID: $HOST_UID, GID: $HOST_GID) in '$container_name'..."
    printf '%s\n' "$TARGET_PASSWORD" | \
        podman exec -i "$container_name" /usr/local/bin/setup-user.sh "$TARGET_USER" "$HOST_UID" "$HOST_GID"
}

install_wrappers() {
    for cname in "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER"; do
        podman cp "$CONF_FILE" "$cname:$CONF_FILE"
        podman cp "$SCRIPT_DIR/scripts/host/host-env.sh" "$cname:/usr/local/bin/host-env"
        podman exec "$cname" chmod 0755 /usr/local/bin/host-env
    done

    if [ "$INSTALL_HOST_WRAPPERS" = "true" ]; then
        install -m 0755 "$SCRIPT_DIR/scripts/host/enter-container.sh" /usr/local/bin/enter-dual-box
        ln -sf /usr/local/bin/enter-dual-box /usr/local/bin/enter-shared
        ln -sf /usr/local/bin/enter-dual-box /usr/local/bin/enter-systemd
        install -m 0755 "$SCRIPT_DIR/scripts/host/host-env.sh" /usr/local/bin/dual-box-host-env

        if [ ! -e /usr/local/bin/enter-container ] || grep -q "fedora-dual-box" /usr/local/bin/enter-container 2>/dev/null; then
            ln -sf /usr/local/bin/enter-dual-box /usr/local/bin/enter-container
        fi
        if [ ! -e /usr/local/bin/host-env ] || grep -q "fedora-dual-box" /usr/local/bin/host-env 2>/dev/null; then
            ln -sf /usr/local/bin/dual-box-host-env /usr/local/bin/host-env
        fi
        echo "    + Installed host wrappers: enter-dual-box, enter-shared, enter-systemd, dual-box-host-env"
    fi

    if [ "$HOST_USER" != "root" ] && id "$HOST_USER" >/dev/null 2>&1; then
        su - "$HOST_USER" -c '
            mkdir -p ~/.config/containers
            podman system connection add root-socket unix:///run/podman/podman.sock --default 2>/dev/null || true
        ' 2>/dev/null || true
    fi
}

main() {
    parse_args "$@"
    require_root
    resolve_host_identity
    prompt_target_user

    echo "=========================================================="
    echo " Fedora Dual Box Deployment"
    echo " Shared-PID Container  : $SHARED_CONTAINER ($SHARED_IMAGE)"
    echo " Systemd Container     : $SYSTEMD_CONTAINER ($SYSTEMD_IMAGE)"
    echo " Host User             : $HOST_USER (UID: $HOST_UID, GID: $HOST_GID)"
    echo " Target User           : $TARGET_USER"
    echo "=========================================================="

    record_host_state
    build_images
    configure_host
    deploy_shared_container
    deploy_systemd_container
    configure_container_user "$SHARED_CONTAINER"
    configure_container_user "$SYSTEMD_CONTAINER"
    install_wrappers

    local mode_desc
    if [ "$START_ON_SETUP" = "false" ]; then
        echo "[*] Stopping containers so they run strictly on demand..."
        podman stop -t 5 "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER" >/dev/null
        mode_desc="on-demand (stopped until enter-shared / enter-systemd is invoked)"
    else
        mode_desc="running (--start specified; --restart=no on reboot)"
    fi

    echo "=========================================================="
    echo " Setup Complete!"
    echo " Mode           : $mode_desc"
    echo " Enter shared   : enter-shared"
    echo " Enter systemd  : enter-systemd"
    echo " Status / Stop  : enter-dual-box --status | --stop"
    echo " Full revert    : sudo $SCRIPT_DIR/revert.sh"
    echo "=========================================================="
}

main "$@"
