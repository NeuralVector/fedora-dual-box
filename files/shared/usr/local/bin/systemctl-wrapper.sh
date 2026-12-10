#!/bin/bash
export SYSTEMD_IGNORE_CHROOT=1
if [ -L /usr/bin/systemctl ] || head -c 2 /usr/bin/systemctl 2>/dev/null | grep -q '^#!'; then
    exec -a "$0" /usr/bin/systemctl.orig "$@"
fi
exec -a "$0" /usr/bin/systemctl "$@"
