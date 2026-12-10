#!/bin/bash
# ==============================================================================
# 04-host-integration.sh - Entry wrappers, host-env, SELinux stubs, on-demand
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "04: Host Integration & On-Demand Lifecycle"

# Relative host path translation check
tmp_host_file="/tmp/dualbox-path-test-$$"
touch "$tmp_host_file"
trap 'rm -f "$tmp_host_file"' EXIT

out_shared=$(as_host_user "cd /tmp && enter-shared ls -d $(basename "$tmp_host_file")" 2>/dev/null || true)
assert_contains "$out_shared" "$(basename "$tmp_host_file")" "enter-shared translates host CWD into /mnt/host"

out_systemd=$(as_host_user "cd /tmp && enter-systemd ls -d $(basename "$tmp_host_file")" 2>/dev/null || true)
assert_contains "$out_systemd" "$(basename "$tmp_host_file")" "enter-systemd translates host CWD into /mnt/host"

# SELinux stub wrappers present in both containers
for cname in "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER"; do
    for tool in load_policy fixfiles semodule; do
        assert_cmd "$tool stub active in $cname" \
            in_container_root "$cname" "test -x /usr/local/bin/$tool && test -L /usr/bin/$tool"
    done
done

# host-env check
home_env=$(in_container_user "enter-systemd" "host-env --home printenv HOME" 2>/dev/null || true)
assert_contains "$home_env" "/mnt/host/" "host-env --home resolves host HOME path"

if [ "${TEST_ON_DEMAND:-false}" = "true" ]; then
    as_host_user "enter-dual-box --stop >/dev/null"
    st_s=$(pod_cmd inspect "$SHARED_CONTAINER" --format '{{.State.Status}}')
    st_d=$(pod_cmd inspect "$SYSTEMD_CONTAINER" --format '{{.State.Status}}')
    assert_eq "$st_s" "exited" "enter-dual-box --stop stopped $SHARED_CONTAINER"
    assert_eq "$st_d" "exited" "enter-dual-box --stop stopped $SYSTEMD_CONTAINER"

    assert_eq "$(in_container_user "enter-shared" "echo ok")" "ok" "enter-shared auto-started on demand"
    assert_eq "$(in_container_user "enter-systemd" "echo ok")" "ok" "enter-systemd auto-started on demand"
else
    skip_test "On-demand stop/start lifecycle test skipped (pass --test-ondemand)"
fi

suite_summary
