#!/bin/bash
# ==============================================================================
# setup-user.sh - Provision container non-root user matching host UID/GID
#                 Reads optional password on stdin to avoid argv exposure.
# ==============================================================================
set -euo pipefail

target_user="$1"
target_uid="$2"
target_gid="$3"
IFS= read -r target_password || true

if ! getent group "$target_gid" >/dev/null 2>&1; then
    grp_name="$target_user"
    getent group "$grp_name" >/dev/null 2>&1 && grp_name="host-$target_gid"
    groupadd -g "$target_gid" "$grp_name"
fi

if ! getent passwd "$target_uid" >/dev/null 2>&1; then
    user_name="$target_user"
    if id "$user_name" >/dev/null 2>&1; then
        user_name="host-$target_uid"
    fi
    useradd -m -u "$target_uid" -g "$target_gid" -G wheel -s /bin/bash "$user_name"
fi

passwd_entry=$(getent passwd "$target_uid")
actual_user="${passwd_entry%%:*}"

if [ -n "$target_password" ]; then
    printf '%s:%s\n' "$actual_user" "$target_password" | chpasswd
fi

role="shared"
[ -f /etc/dual-box-role ] && role=$(cat /etc/dual-box-role 2>/dev/null || echo "shared")

if [ "$role" = "systemd" ]; then
    mkdir -p /var/lib/systemd/linger
    touch "/var/lib/systemd/linger/$actual_user"
    if [ -d /run/systemd/system ]; then
        loginctl enable-linger "$actual_user" 2>/dev/null || true
        systemctl start "user@${target_uid}.service" 2>/dev/null || true
    fi
    if [ -d "/mnt/host/run/user/$target_uid" ] && [ ! -d "/run/host-user/$target_uid" ]; then
        mkdir -p "/run/host-user/$target_uid"
        mount --rbind "/mnt/host/run/user/$target_uid" "/run/host-user/$target_uid" 2>/dev/null && \
            mount --make-rslave "/run/host-user/$target_uid" 2>/dev/null || true
    fi
    ctx=$(ls -Zd /root 2>/dev/null | awk '{print $1}')
    if [ -n "$ctx" ] && [ "$ctx" != "?" ]; then
        mkdir -p /etc/selinux/targeted/contexts/files
        cat << EOF > /etc/selinux/targeted/contexts/files/file_contexts.local
/root/snap(/.*)?       $ctx
/home/[^/]+/snap(/.*)? $ctx
EOF
        actual_home=$(printf '%s' "$passwd_entry" | cut -d: -f6)
        if [ -n "$actual_home" ] && [ -d "$actual_home/snap" ]; then
            chcon -R "$ctx" "$actual_home/snap" 2>/dev/null || true
        fi
    fi
else
    if [ ! -d "/run/user/$target_uid" ]; then
        install -d -m 0700 -o "$target_uid" -g "$target_gid" "/run/user/$target_uid"
    fi
fi
