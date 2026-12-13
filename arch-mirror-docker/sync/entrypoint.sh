#!/bin/sh
# Check upstream every ~SYNC_INTERVAL seconds (from docker-compose), with jitter so
# requests never land on a fixed minute. The sync script itself enforces the
# >= 1h gap between real rsyncs; most runs are one small HTTPS request.

SYNC_INTERVAL=${SYNC_INTERVAL:-300}
JITTER=$((SYNC_INTERVAL / 5))

rand() { awk -v m="$1" 'BEGIN{srand(); print int(rand()*m)}'; }

echo "[sync] Starting Arch mirror sync scheduler: check every ${SYNC_INTERVAL}s (+/-${JITTER}s), rsync at most hourly"
sleep "$(rand "$SYNC_INTERVAL")"   # random start offset

while true; do
    /usr/local/bin/archmirror-sync.sh || echo "[sync] Sync failed"
    sleep $((SYNC_INTERVAL - JITTER + $(rand $((2 * JITTER + 1)))))
done
