#!/bin/bash
# ==============================================================================
# 01-host-and-setup.sh - Host state, systemd ordering, images, and wrappers
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "01: Host Setup, Images, and Wrappers"

assert_cmd "State manifest exists ($STATE_FILE)" test -f "$STATE_FILE"
assert_cmd "Host config exists ($CONF_FILE)" test -f "$CONF_FILE"
assert_cmd "podman.socket is active" systemctl is-active --quiet podman.socket
assert_cmd "podman.socket drop-in installed" test -f /etc/systemd/system/podman.socket.d/10-dual-box-socket.conf
assert_cmd "fedora-dual-box-shutdown.service enabled" systemctl is-enabled --quiet fedora-dual-box-shutdown.service
assert_cmd "libpod-conmon-.scope drop-in installed" test -f /etc/systemd/system/libpod-conmon-.scope.d/20-dual-box-stop-order.conf
assert_cmd "libpod-.scope drop-in installed" test -f /etc/systemd/system/libpod-.scope.d/20-dual-box-stop-order.conf

assert_cmd "Shared image exists ($SHARED_IMAGE)" pod_cmd image exists "$SHARED_IMAGE"
assert_cmd "Systemd image exists ($SYSTEMD_IMAGE)" pod_cmd image exists "$SYSTEMD_IMAGE"
assert_cmd "Shared container exists ($SHARED_CONTAINER)" pod_cmd container exists "$SHARED_CONTAINER"
assert_cmd "Systemd container exists ($SYSTEMD_CONTAINER)" pod_cmd container exists "$SYSTEMD_CONTAINER"

assert_cmd "enter-dual-box installed" test -x /usr/local/bin/enter-dual-box
assert_cmd "enter-shared symlink installed" test -L /usr/local/bin/enter-shared
assert_cmd "enter-systemd symlink installed" test -L /usr/local/bin/enter-systemd
assert_cmd "No redundant enter-container symlink created" \
    bash -c '[ "$(readlink /usr/local/bin/enter-container 2>/dev/null || true)" != "/usr/local/bin/enter-dual-box" ]'
assert_cmd "dual-box-host-env installed" test -x /usr/local/bin/dual-box-host-env

if [ "$HOST_USER" != "root" ]; then
    assert_cmd "Host user '$HOST_USER' can inspect containers over root socket" \
        as_host_user "enter-dual-box --status >/dev/null"
else
    skip_test "Skipping non-root socket check (HOST_USER=root)"
fi

suite_summary
