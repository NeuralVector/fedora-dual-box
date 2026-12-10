#!/bin/bash
# ==============================================================================
# 03-systemd-container.sh - Private-PID systemd container verification
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "03: Private-PID Systemd Container ($SYSTEMD_CONTAINER)"

ensure_container_running "$SYSTEMD_CONTAINER"

ns_pid=$(pod_cmd inspect "$SYSTEMD_CONTAINER" --format '{{.HostConfig.PidMode}}')
ns_cg=$(pod_cmd inspect "$SYSTEMD_CONTAINER" --format '{{.HostConfig.CgroupMode}}')
ns_net=$(pod_cmd inspect "$SYSTEMD_CONTAINER" --format '{{.HostConfig.NetworkMode}}')
ns_ipc=$(pod_cmd inspect "$SYSTEMD_CONTAINER" --format '{{.HostConfig.IpcMode}}')
assert_eq "$ns_pid" "private" "Systemd container uses private PID namespace"
assert_eq "$ns_cg" "private" "Systemd container uses private cgroup namespace"
assert_eq "$ns_net" "host" "Systemd container uses --net=host"
assert_eq "$ns_ipc" "host" "Systemd container uses --ipc=host"

pid1_comm=$(in_container_root "$SYSTEMD_CONTAINER" "cat /proc/1/comm")
assert_eq "$pid1_comm" "systemd" "Container PID 1 is systemd"

host_pid1_start=$(stat -c '%Z' /proc/1 2>/dev/null || true)
ctr_pid1_start=$(in_container_root "$SYSTEMD_CONTAINER" "stat -c '%Z' /proc/1 2>/dev/null || true")
if [ -n "$host_pid1_start" ] && [ "$host_pid1_start" != "$ctr_pid1_start" ]; then
    pass_test "Container PID 1 is distinct from host PID 1"
else
    # Compare total process count as secondary check
    host_procs=$(find /proc -maxdepth 1 -regex '/proc/[0-9]+' | wc -l)
    ctr_procs=$(in_container_root "$SYSTEMD_CONTAINER" "find /proc -maxdepth 1 -regex '/proc/[0-9]+' | wc -l")
    if [ "$ctr_procs" -lt "$host_procs" ]; then
        pass_test "Container process tree is isolated ($ctr_procs vs host $host_procs)"
    else
        fail_test "Container PID namespace does not appear isolated"
    fi
fi

sys_state=$(in_container_root "$SYSTEMD_CONTAINER" "systemctl is-system-running || true")
if [[ "$sys_state" == "running" || "$sys_state" == "degraded" ]]; then
    pass_test "Container systemd state is '$sys_state'"
else
    fail_test "Unexpected container systemd state: '$sys_state'"
fi

failed_units=$(in_container_root "$SYSTEMD_CONTAINER" "systemctl --failed --no-legend --plain" || true)
if [ -z "$failed_units" ]; then
    pass_test "Zero failed systemd units inside container"
else
    fail_test "Failed units inside systemd container: $failed_units"
fi

assert_cmd "No snapd preinstalled in systemd container" \
    bash -c "! pod_cmd exec '$SYSTEMD_CONTAINER' rpm -q snapd >/dev/null 2>&1"
assert_cmd "Container mount namespace masks selinuxfs cleanly" \
    bash -c "! pod_cmd exec '$SYSTEMD_CONTAINER' grep -q ' selinuxfs ' /proc/self/mounts"
root_ctx=$(in_container_root "$SYSTEMD_CONTAINER" "ls -Zd /root 2>/dev/null | awk '{print \$1}'" || true)
if [ -n "$root_ctx" ] && [ "$root_ctx" != "?" ]; then
    fc_ctx=$(in_container_root "$SYSTEMD_CONTAINER" "awk '\$1 == \"/home/[^/]+/snap(/.*)?\" {print \$2}' /etc/selinux/targeted/contexts/files/file_contexts.local 2>/dev/null" || true)
    assert_eq "$fc_ctx" "$root_ctx" "file_contexts.local aligns snap dir context with container root ($root_ctx)"
else
    skip_test "file_contexts.local MCS alignment skipped (no SELinux xattr on container root)"
fi

assert_cmd "/mnt/host/etc/os-release readable in systemd container" \
    in_container_root "$SYSTEMD_CONTAINER" "test -r /mnt/host/etc/os-release"
assert_cmd "/etc/resolv.conf synced in systemd container" \
    in_container_root "$SYSTEMD_CONTAINER" "test -s /etc/resolv.conf"
assert_cmd "/etc/hosts synced in systemd container" \
    in_container_root "$SYSTEMD_CONTAINER" "test -s /etc/hosts"

uid_out=$(in_container_user "enter-systemd" "id -u")
gid_out=$(in_container_user "enter-systemd" "id -g")
assert_eq "$uid_out" "$HOST_UID" "Systemd container user UID matches host ($HOST_UID)"
assert_eq "$gid_out" "$HOST_GID" "Systemd container user GID matches host ($HOST_GID)"

# User systemd check
assert_cmd "systemctl --user works inside systemd container" \
    in_container_user "enter-systemd" "systemctl --user list-units --no-pager >/dev/null"

# Isolated home check
marker=".dualbox-systemd-isolation-$$"
in_container_user "enter-systemd" "touch ~/$marker"
if [ -e "/var/home/$HOST_USER/$marker" ] || [ -e "/home/$HOST_USER/$marker" ]; then
    fail_test "Systemd container home leaked to host home"
else
    pass_test "Systemd container home is isolated from host home"
fi
in_container_user "enter-systemd" "rm -f ~/$marker"

# Separate /run/host-user/<uid> vs /run/user/<uid>
if [ -d "/run/user/$HOST_UID" ]; then
    assert_cmd "/run/host-user/$HOST_UID mounted in systemd container" \
        in_container_root "$SYSTEMD_CONTAINER" "test -d /run/host-user/$HOST_UID"
    host_bus_id=$(stat -Lc '%d:%i' "/run/user/$HOST_UID/bus" 2>/dev/null || echo "none")
    ctr_bus_id=$(in_container_root "$SYSTEMD_CONTAINER" "stat -Lc '%d:%i' /run/user/$HOST_UID/bus 2>/dev/null || echo ctr_none")
    if [ "$host_bus_id" = "none" ] || [ "$host_bus_id" != "$ctr_bus_id" ]; then
        pass_test "Container /run/user/$HOST_UID/bus is isolated from host session bus"
    else
        fail_test "Container /run/user/$HOST_UID/bus collided with host bus ($host_bus_id)"
    fi
fi

suite_summary
