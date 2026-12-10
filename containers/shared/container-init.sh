#!/bin/bash
set -u

/usr/local/bin/sync-host-files.sh shared
touch /run/.dualbox-ready

STOP_REQUESTED=0
cleanup() {
    STOP_REQUESTED=1
    pkill -TERM -P $$ 2>/dev/null || true
    wait 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT

while [ "$STOP_REQUESTED" -eq 0 ]; do
    sleep 3600 &
    wait $! || true
done
