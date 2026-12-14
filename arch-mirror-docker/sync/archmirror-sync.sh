#!/bin/sh
# Arch mirror sync, modelled on archlinux's syncrepo-template.sh.
#
# Policy (DeveloperWiki:NewMirrors, Tier 2): rsync from a Tier 1 no more than once
# an hour, on a non-fixed minute. To stay fresh without breaking that:
#   * every run does a cheap HTTPS read of upstream's `lastupdate`
#   * a full rsync runs only if upstream changed AND the last full rsync was >= 1h ago
#   * between rsyncs, `lastsync` is refreshed over HTTPS (archweb measures delay from it),
#     so upstream's rsync daemon is never touched more than hourly
#   * rsync is bandwidth-capped so a big update can't saturate the HDD and stall nginx
set -eu

# "rsync source|https base", in order of preference. All are Tier 1 with the same top-level
# layout as ours (checked 2026-12-14; mirrors carrying debug/archive/other repos are excluded,
# see the kernel.org incident). Tested from the VPS:
#   london.mirror.pkgbuild.com  - Arch DevOps geo mirror, ~2 min behind tier 0, fastest here
#   ftp.halifax.rwth-aachen.de  - ~2 min behind tier 0, independent operator (diversity)
#   mirror.selfnet.de           - ~20-25 min behind tier 0, last resort
# puzzle.ch was removed: it is Tier 2, and Tier 2 mirrors must sync from Tier 1.
# Removed rsync://mirrors.kernel.org/archlinux/ because it has too many extra testing packages.
SOURCES="
rsync://london.mirror.pkgbuild.com/packages/|https://london.mirror.pkgbuild.com
rsync://ftp.halifax.rwth-aachen.de/archlinux/|https://ftp.halifax.rwth-aachen.de/archlinux
rsync://mirror.selfnet.de/archlinux/|https://mirror.selfnet.de/archlinux
"
DEST="/srv/archmirror"
RUN_LOG="/tmp/rsync-last-run.log"
LOCK="/tmp/archmirror-sync.lock"
STAMP="/var/tmp/archmirror-last-full-sync"   # epoch of last successful full rsync
MIN_GAP=${MIN_RSYNC_GAP:-3600}               # seconds between full rsyncs (policy: >= 1h)
BWLIMIT=${RSYNC_BWLIMIT:-12000}              # KiB/s; the VPS HDD saturates around 35 MB/s writes

# Never let two syncs overlap (a big update can outlast the check interval).
exec 9>"$LOCK"
flock -n 9 || { echo "[sync] Previous sync still running, skipping"; exit 0; }

rsync_cmd() {
    rsync -rlptH --safe-links --delete-delay --delay-updates \
        --partial --timeout=600 --contimeout=60 --no-motd \
        --bwlimit="$BWLIMIT" --exclude=stats.json "$@"
}

is_epoch() { case "$1" in ''|*[!0-9]*) return 1;; *) return 0;; esac; }

# Prometheus metrics for node-exporter's textfile collector (shared volume, see compose).
METRICS_DIR="${METRICS_DIR:-/metrics}"
REMOTE_UPDATE=""
FULL_SYNC_SECONDS=""
write_metrics() {
    rc=$?
    [ -d "$METRICS_DIR" ] || return 0
    ls_ts=$(cat "$DEST/lastsync" 2>/dev/null || true);   is_epoch "$ls_ts" || ls_ts=0
    lu_ts=$(cat "$DEST/lastupdate" 2>/dev/null || true); is_epoch "$lu_ts" || lu_ts=0
    lf_ts=$(cat "$STAMP" 2>/dev/null || true);           is_epoch "$lf_ts" || lf_ts=0
    ru_ts=$REMOTE_UPDATE;                                is_epoch "$ru_ts" || ru_ts=0
    {
        echo "# HELP archmirror_sync_last_run_timestamp_seconds When the sync check last ran."
        echo "# TYPE archmirror_sync_last_run_timestamp_seconds gauge"
        echo "archmirror_sync_last_run_timestamp_seconds $(date +%s)"
        echo "# HELP archmirror_sync_last_run_success 1 if the last sync check succeeded."
        echo "# TYPE archmirror_sync_last_run_success gauge"
        echo "archmirror_sync_last_run_success $([ "$rc" -eq 0 ] && echo 1 || echo 0)"
        echo "# HELP archmirror_lastsync_timestamp_seconds Contents of the mirror's lastsync (what archweb measures delay from)."
        echo "# TYPE archmirror_lastsync_timestamp_seconds gauge"
        echo "archmirror_lastsync_timestamp_seconds $ls_ts"
        echo "# HELP archmirror_lastupdate_timestamp_seconds Local copy of upstream lastupdate."
        echo "# TYPE archmirror_lastupdate_timestamp_seconds gauge"
        echo "archmirror_lastupdate_timestamp_seconds $lu_ts"
        echo "# HELP archmirror_upstream_lastupdate_timestamp_seconds Upstream lastupdate seen on the last check (0 if unreachable)."
        echo "# TYPE archmirror_upstream_lastupdate_timestamp_seconds gauge"
        echo "archmirror_upstream_lastupdate_timestamp_seconds $ru_ts"
        echo "# HELP archmirror_last_full_sync_timestamp_seconds When the last full rsync finished."
        echo "# TYPE archmirror_last_full_sync_timestamp_seconds gauge"
        echo "archmirror_last_full_sync_timestamp_seconds $lf_ts"
        [ -n "$FULL_SYNC_SECONDS" ] && echo "$FULL_SYNC_SECONDS" > "$STAMP.duration"
        fd=$(cat "$STAMP.duration" 2>/dev/null || true);     is_epoch "$fd" || fd=0
        echo "# HELP archmirror_full_sync_duration_seconds Duration of the most recent full rsync."
        echo "# TYPE archmirror_full_sync_duration_seconds gauge"
        echo "archmirror_full_sync_duration_seconds $fd"
    } > "$METRICS_DIR/.archmirror.prom.tmp" && mv "$METRICS_DIR/.archmirror.prom.tmp" "$METRICS_DIR/archmirror.prom"
}
trap write_metrics EXIT

now=$(date +%s)
last_full=$(cat "$STAMP" 2>/dev/null || echo 0)
is_epoch "$last_full" || last_full=0

for ENTRY in $SOURCES; do
    SOURCE="${ENTRY%%|*}"
    HTTP="${ENTRY#*|}"

    REMOTE_UPDATE="$(curl -fsL --max-time 20 "$HTTP/lastupdate" 2>/dev/null || true)"
    if ! is_epoch "$REMOTE_UPDATE"; then
        echo "[sync] Could not read lastupdate from $HTTP, trying next..."
        continue
    fi
    LOCAL_UPDATE="$(cat "$DEST/lastupdate" 2>/dev/null || true)"
    # Never sync from a source that is behind us: --delete would roll the mirror back.
    if is_epoch "$LOCAL_UPDATE" && [ "$REMOTE_UPDATE" -lt "$LOCAL_UPDATE" ]; then
        echo "[sync] $HTTP is behind us ($REMOTE_UPDATE < $LOCAL_UPDATE), trying next..."
        continue
    fi

    if [ "$REMOTE_UPDATE" = "$LOCAL_UPDATE" ] || [ $((now - last_full)) -lt "$MIN_GAP" ]; then
        # In sync (or inside the hourly window): only refresh lastsync, over HTTPS.
        # Skip it while behind, so lastsync never claims freshness we don't have.
        if [ "$REMOTE_UPDATE" = "$LOCAL_UPDATE" ]; then
            REMOTE_SYNC="$(curl -fsL --max-time 20 "$HTTP/lastsync" 2>/dev/null || true)"
            if is_epoch "$REMOTE_SYNC"; then
                printf '%s\n' "$REMOTE_SYNC" > "$DEST/.lastsync.tmp" && mv "$DEST/.lastsync.tmp" "$DEST/lastsync"
            fi
        else
            echo "[sync] Upstream changed but last rsync was $(( (now - last_full) / 60 ))m ago; waiting for the 1h window"
        fi
        exit 0
    fi

    echo "[sync] Upstream changed ($LOCAL_UPDATE -> $REMOTE_UPDATE), full sync from $SOURCE"
    t0=$(date +%s)
    if rsync_cmd --stats "$SOURCE" "$DEST" >"$RUN_LOG" 2>&1; then
        FULL_SYNC_SECONDS=$(( $(date +%s) - t0 ))
        echo "$(date +%s)" > "$STAMP"
        echo "[sync] Success from $SOURCE"
        grep -E "Number of (regular files transferred|deleted files)|Total transferred file size|^sent " "$RUN_LOG" || true
        # lastupdate/lastsync now come from upstream untouched, as Arch expects.
        exit 0
    fi
    cat "$RUN_LOG"
    echo "[sync] Failed, trying next..."
done

echo "[sync] All sources failed"
exit 1
