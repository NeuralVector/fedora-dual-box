[ -z "${XDG_RUNTIME_DIR:-}" ] && export XDG_RUNTIME_DIR="/run/user/$(id -u)"

if [ -d "/run/host-user/$(id -u)" ]; then
    export HOST_XDG_RUNTIME_DIR="/run/host-user/$(id -u)"
    if [ -S "/run/host-user/$(id -u)/bus" ]; then
        export HOST_DBUS_SESSION_BUS_ADDRESS="unix:path=/run/host-user/$(id -u)/bus"
    fi
elif [ -d "/mnt/host/run/user/$(id -u)" ]; then
    export HOST_XDG_RUNTIME_DIR="/mnt/host/run/user/$(id -u)"
    if [ -S "/mnt/host/run/user/$(id -u)/bus" ]; then
        export HOST_DBUS_SESSION_BUS_ADDRESS="unix:path=/mnt/host/run/user/$(id -u)/bus"
    fi
fi

if [ -d /var/lib/snapd/snap/bin ]; then
    case ":$PATH:" in
        *:/var/lib/snapd/snap/bin:*) ;;
        *) export PATH="$PATH:/var/lib/snapd/snap/bin" ;;
    esac
fi

if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$(id -u)/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
fi
