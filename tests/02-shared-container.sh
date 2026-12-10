#!/bin/bash
# ==============================================================================
# 02-shared-container.sh - Shared-PID Toolbox-style container verification
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "02: Shared-PID Container ($SHARED_CONTAINER)"

ensure_container_running "$SHARED_CONTAINER"

ns_pid=$(pod_cmd inspect "$SHARED_CONTAINER" --format '{{.HostConfig.PidMode}}')
ns_cg=$(pod_cmd inspect "$SHARED_CONTAINER" --format '{{.HostConfig.CgroupMode}}')
ns_net=$(pod_cmd inspect "$SHARED_CONTAINER" --format '{{.HostConfig.NetworkMode}}')
ns_ipc=$(pod_cmd inspect "$SHARED_CONTAINER" --format '{{.HostConfig.IpcMode}}')
assert_eq "$ns_pid" "host" "Shared container uses --pid=host"
assert_eq "$ns_cg" "host" "Shared container uses --cgroupns=host"
assert_eq "$ns_net" "host" "Shared container uses --net=host"
assert_eq "$ns_ipc" "host" "Shared container uses --ipc=host"

pid1_comm=$(in_container_root "$SHARED_CONTAINER" "cat /proc/1/comm")
assert_eq "$pid1_comm" "systemd" "Host PID 1 is visible as systemd inside shared container"

assert_cmd "/mnt/host/etc/os-release readable in shared container" \
    in_container_root "$SHARED_CONTAINER" "test -r /mnt/host/etc/os-release"

assert_cmd "No snapd installed in shared container" \
    bash -c "! pod_cmd exec '$SHARED_CONTAINER' rpm -q snapd >/dev/null 2>&1"

uid_out=$(in_container_user "enter-shared" "id -u")
gid_out=$(in_container_user "enter-shared" "id -g")
assert_eq "$uid_out" "$HOST_UID" "Shared container user UID matches host ($HOST_UID)"
assert_eq "$gid_out" "$HOST_GID" "Shared container user GID matches host ($HOST_GID)"

# Isolated home directory check
marker=".dualbox-shared-isolation-$$"
in_container_user "enter-shared" "touch ~/$marker"
if [ -e "/var/home/$HOST_USER/$marker" ] || [ -e "/home/$HOST_USER/$marker" ]; then
    fail_test "Shared container home leaked to host home"
else
    pass_test "Shared container home is isolated from host home"
fi
in_container_user "enter-shared" "rm -f ~/$marker"

# DNS/hosts sync & systemctl host bridge
assert_cmd "/etc/resolv.conf present and non-empty in shared container" \
    in_container_root "$SHARED_CONTAINER" "test -s /etc/resolv.conf"
assert_cmd "/etc/hosts present and non-empty in shared container" \
    in_container_root "$SHARED_CONTAINER" "test -s /etc/hosts"
assert_cmd "systemctl talks to host systemd in shared container" \
    in_container_user "enter-shared" "systemctl list-units --type=socket --no-pager >/dev/null"
assert_cmd "journalctl reads host journal in shared container" \
    in_container_user "enter-shared" "journalctl -n 1 --no-pager | grep -qv 'No journal files were found'"
assert_cmd "Host /etc/systemd/system is not bind-mounted into shared container" \
    bash -c "! pod_cmd exec '$SHARED_CONTAINER' mountpoint -q /etc/systemd/system"

suite_summary
