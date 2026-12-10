#!/bin/bash
# ==============================================================================
# 04-host-integration.sh - Entry wrappers, host-env, SELinux stubs, on-demand
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "04: Host Integration & On-Demand Lifecycle"

# Host executable path translation check (absolute & relative ./script)
tmp_host_cmd="/tmp/dualbox-path-test-$$.sh"
cat << 'EOF' > "$tmp_host_cmd"
#!/bin/bash
printf "OK|%s|%s\n" "$0" "$(pwd)"
EOF
chmod 0755 "$tmp_host_cmd"
trap 'rm -f "$tmp_host_cmd"' EXIT

out_shared=$(as_host_user "cd /tmp && enter-shared ./$(basename "$tmp_host_cmd")" 2>/dev/null || true)
assert_contains "$out_shared" "|/mnt/host/tmp" "enter-shared translates relative host script CWD into /mnt/host/tmp"
assert_contains "$out_shared" "$(basename "$tmp_host_cmd")" "enter-shared executes relative host script"

out_systemd=$(as_host_user "cd /tmp && enter-systemd ./$(basename "$tmp_host_cmd")" 2>/dev/null || true)
assert_contains "$out_systemd" "|/mnt/host/tmp" "enter-systemd translates relative host script CWD into /mnt/host/tmp"
assert_contains "$out_systemd" "$(basename "$tmp_host_cmd")" "enter-systemd executes relative host script"

out_abs=$(as_host_user "enter-systemd '$tmp_host_cmd'" 2>/dev/null || true)
assert_contains "$out_abs" "OK|/mnt/host$tmp_host_cmd|" "enter-systemd translates absolute host path into /mnt/host"

# SELinux stub wrappers present in both containers
for cname in "$SHARED_CONTAINER" "$SYSTEMD_CONTAINER"; do
    for tool in load_policy fixfiles semodule; do
        assert_cmd "$tool stub active in $cname" \
            in_container_root "$cname" "test -x /usr/local/bin/$tool && test -L /usr/bin/$tool"
    done
done

# Locked invocation target check (enter-shared / enter-systemd do not switch targets)
locked_shared_rc=0
as_host_user "enter-shared systemd >/dev/null 2>&1" || locked_shared_rc=$?
if [ "$locked_shared_rc" -ne 0 ]; then
    pass_test "enter-shared systemd does not switch to fedora-systemd-box"
else
    fail_test "enter-shared systemd unexpectedly succeeded / switched targets"
fi
locked_help=$(as_host_user "enter-shared --help" 2>&1 || true)
assert_not_contains "$locked_help" "Targets:" "enter-shared --help omits target-switching section"

# host-env check
home_env=$(in_container_user "enter-systemd" "host-env --home printenv HOME" 2>/dev/null || true)
assert_contains "$home_env" "/mnt/host/" "host-env --home resolves host HOME path"

# flatpak-spawn --host check (when host user D-Bus session bus is active)
if [ -S "/run/user/$HOST_UID/bus" ]; then
    fs_shared=$(in_container_user "enter-shared" "cd /mnt/host/tmp && flatpak-spawn --host pwd" 2>/dev/null || true)
    assert_eq "$fs_shared" "/tmp" "flatpak-spawn --host runs on host from shared container with translated CWD"

    fs_systemd=$(in_container_user "enter-systemd" "cd /mnt/host/tmp && flatpak-spawn --host pwd" 2>/dev/null || true)
    assert_eq "$fs_systemd" "/tmp" "flatpak-spawn --host runs on host from systemd container with translated CWD"
else
    skip_test "flatpak-spawn --host test skipped (no active /run/user/$HOST_UID/bus on host)"
fi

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
