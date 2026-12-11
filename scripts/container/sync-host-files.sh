#!/bin/bash
# ==============================================================================
# sync-host-files.sh - Shared runtime synchronization for both containers
#
# Usage: sync-host-files.sh <shared|systemd>
# ==============================================================================
set -u

MODE="${1:-shared}"

resolve_host_path() {
    local rel_path="$1"
    local cur="/mnt/host${rel_path}"
    local depth=0

    while [ -L "$cur" ] && [ "$depth" -lt 16 ]; do
        local link
        link=$(readlink "$cur" 2>/dev/null || return 1)
        case "$link" in
            /*)
                cur="/mnt/host${link}"
                ;;
            *)
                local dir
                dir=$(dirname "$cur")
                cur="$dir/$link"
                ;;
        esac
        depth=$((depth + 1))
    done

    [ -e "$cur" ] && readlink -f "$cur" 2>/dev/null || return 1
}

bind_host_file() {
    local rel_path="$1"
    local src
    src=$(resolve_host_path "$rel_path") || return 0
    [ -f "$src" ] || return 0

    local dst="$rel_path"
    mkdir -p "$(dirname "$dst")" 2>/dev/null || true

    if mountpoint -q "$dst" 2>/dev/null; then
        return 0
    fi
    if [ -L "$dst" ]; then
        rm -f "$dst" 2>/dev/null || true
    fi
    if [ ! -e "$dst" ]; then
        : > "$dst" 2>/dev/null || true
    fi
    mount --bind "$src" "$dst" 2>/dev/null || cp -f "$src" "$dst" 2>/dev/null || true
}

ensure_selinux_stubs() {
    for cmd in load_policy fixfiles semodule; do
        if [ -x "/usr/local/bin/$cmd" ]; then
            if [ -f "/usr/bin/$cmd" ] && [ ! -L "/usr/bin/$cmd" ]; then
                mv -f "/usr/bin/$cmd" "/usr/bin/$cmd.orig" 2>/dev/null || true
                ln -sf "/usr/local/bin/$cmd" "/usr/bin/$cmd" 2>/dev/null || true
            elif [ ! -e "/usr/bin/$cmd" ]; then
                ln -sf "/usr/local/bin/$cmd" "/usr/bin/$cmd" 2>/dev/null || true
            fi
        fi
    done
}

sync_runtime_dir_for_uid() {
    local uid="$1"
    local gid="$2"
    local host_rt="/mnt/host/run/user/$uid"

    if [ "$MODE" = "shared" ]; then
        if mountpoint -q "$host_rt" 2>/dev/null || [ -d "$host_rt" ]; then
            local c_dev h_dev
            c_dev=$(stat -c '%d' "/run/user/$uid" 2>/dev/null || true)
            h_dev=$(stat -c '%d' "$host_rt" 2>/dev/null || true)
            if [ "$c_dev" != "$h_dev" ]; then
                mountpoint -q "/run/user/$uid" 2>/dev/null && umount -l "/run/user/$uid" 2>/dev/null || true
                mkdir -p "/run/user/$uid"
                mount --rbind "$host_rt" "/run/user/$uid" 2>/dev/null && \
                    mount --make-rslave "/run/user/$uid" 2>/dev/null || true
            fi
        elif [ ! -d "/run/user/$uid" ]; then
            install -d -m 0700 -o "$uid" -g "$gid" "/run/user/$uid" 2>/dev/null || true
        fi
    else
        local host_rt_dst="/run/host-user/$uid"
        if [ -d "$host_rt" ]; then
            local c_dev h_dev
            c_dev=$(stat -c '%d' "$host_rt_dst" 2>/dev/null || true)
            h_dev=$(stat -c '%d' "$host_rt" 2>/dev/null || true)
            if [ "$c_dev" != "$h_dev" ]; then
                mountpoint -q "$host_rt_dst" 2>/dev/null && umount -l "$host_rt_dst" 2>/dev/null || true
                mkdir -p "$host_rt_dst"
                mount --rbind "$host_rt" "$host_rt_dst" 2>/dev/null && \
                    mount --make-rslave "$host_rt_dst" 2>/dev/null || true
            fi
        fi

        # Bridge host Wayland/audio sockets into container's /run/user/<uid> if present,
        # without touching container's own D-Bus ('bus') or 'systemd/' directory.
        if [ -d "/run/user/$uid" ] && [ -d "$host_rt_dst" ]; then
            for sock in "$host_rt_dst"/wayland-* "$host_rt_dst"/pipewire-* "$host_rt_dst"/pulse; do
                [ -e "$sock" ] || continue
                local base
                base=$(basename "$sock")
                [ -e "/run/user/$uid/$base" ] || ln -sf "$sock" "/run/user/$uid/$base" 2>/dev/null || true
            done
        fi
    fi
}

chmod 1777 /tmp 2>/dev/null || true

# Expose host kernel modules read-only
if [ -d /mnt/host/lib/modules ] && [ -d /lib/modules ] && ! mountpoint -q /lib/modules 2>/dev/null; then
    mount --bind /mnt/host/lib/modules /lib/modules 2>/dev/null && \
        mount -o remount,ro,bind /lib/modules 2>/dev/null || true
fi

# Sync DNS, host mappings, host.conf, and timezone from host
bind_host_file /etc/hosts
bind_host_file /etc/resolv.conf
bind_host_file /etc/host.conf
if [ ! -e /etc/localtime ]; then
    bind_host_file /etc/localtime
fi

if [ "$MODE" = "shared" ]; then
    bind_host_file /etc/machine-id
fi

ensure_selinux_stubs

# Apply optional user-defined container bind mounts (/etc/dual-box-mounts: src:dst per line)
if [ -f /etc/dual-box-mounts ]; then
    while IFS=: read -r m_src m_dst || [ -n "${m_src:-}" ]; do
        [ -n "${m_src:-}" ] && [ -n "${m_dst:-}" ] || continue
        case "$m_src" in \#*) continue ;; esac
        if [ -d "$m_src" ] && ! mountpoint -q "$m_dst" 2>/dev/null; then
            mkdir -p "$m_dst" 2>/dev/null || true
            mount --bind "$m_src" "$m_dst" 2>/dev/null || true
        fi
    done < /etc/dual-box-mounts
fi

if [ "$MODE" = "systemd" ]; then
    # Mask selinuxfs inside container's private mount namespace (--security-opt label=disable)
    # so tools scanning /proc/self/mountinfo (e.g. snapd) don't pass unknown host SELinux contexts.
    for se_mnt in /sys/fs/selinux /mnt/host/sys/fs/selinux; do
        if mount | grep -q " on $se_mnt type selinuxfs "; then
            mount -t tmpfs -o ro,size=64k tmpfs "$se_mnt" 2>/dev/null || true
        fi
    done

    # Align snap file_contexts.local with container's SELinux context so snap run
    # does not repeatedly log "restoring default SELinux context of /home/<user>/snap".
    ctx=$(ls -Zd /root 2>/dev/null | awk '{print $1}')
    if [ -n "$ctx" ] && [ "$ctx" != "?" ]; then
        mkdir -p /etc/selinux/targeted/contexts/files
        cat << EOF > /etc/selinux/targeted/contexts/files/file_contexts.local
/root/snap(/.*)?       $ctx
/home/[^/]+/snap(/.*)? $ctx
EOF
    fi
fi

for home_dir in /home/*; do
    [ -d "$home_dir" ] || continue
    uid=$(stat -c '%u' "$home_dir" 2>/dev/null || true)
    gid=$(stat -c '%g' "$home_dir" 2>/dev/null || true)
    if [ -n "$uid" ] && [ "$uid" -ge 1000 ]; then
        sync_runtime_dir_for_uid "$uid" "$gid"
    fi
done
