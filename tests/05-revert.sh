#!/bin/bash
# ==============================================================================
# 05-revert.sh - Opt-in destructive revert -> setup roundtrip verification
# ==============================================================================
set -euo pipefail
# shellcheck source=lib/assert.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert.sh"

suite_header "05: Revert & Re-Setup Roundtrip"

if [ "${WITH_REVERT:-false}" != "true" ]; then
    skip_test "Destructive revert roundtrip skipped (pass --with-revert to enable)"
    suite_summary
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    fail_test "--with-revert requires root"
    suite_summary
    exit 1
fi

assert_cmd "revert.sh --keep-image succeeds" "$REPO_DIR/revert.sh" --keep-image
assert_cmd "State file removed after revert" test ! -e "$STATE_FILE"
assert_cmd "Config file removed after revert" test ! -e "$CONF_FILE"
assert_cmd "Shared container removed after revert" bash -c "! podman container exists '$SHARED_CONTAINER'"
assert_cmd "Systemd container removed after revert" bash -c "! podman container exists '$SYSTEMD_CONTAINER'"

assert_cmd "Re-deploy via setup.sh --no-rebuild succeeds" \
    "$REPO_DIR/setup.sh" -u "$TARGET_USER" -p "" --no-rebuild
assert_cmd "State file restored after re-setup" test -f "$STATE_FILE"
assert_cmd "Shared container recreated" podman container exists "$SHARED_CONTAINER"
assert_cmd "Systemd container recreated" podman container exists "$SYSTEMD_CONTAINER"

suite_summary
