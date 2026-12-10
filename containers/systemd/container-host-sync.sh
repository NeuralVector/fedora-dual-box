#!/bin/bash
set -u

/usr/local/bin/sync-host-files.sh systemd
touch /run/.dualbox-ready
