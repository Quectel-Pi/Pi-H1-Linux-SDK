#!/bin/sh
# Lightweight synchronous system-sleep checkpoint; enabled only by a running
# collector. No D-Bus/journal queries, service changes, cache drops or wakeups.
set -u
export LC_ALL=C
umask 077
case "${1:-}" in pre|post) PHASE=$1 ;; *) exit 2 ;; esac
SESSION=/run/quectel-memwatch-session
[ -f "$SESSION" ] && [ ! -L "$SESSION" ] || exit 0
[ "$(stat -c %u -- "$SESSION" 2>/dev/null)" = 0 ] || exit 0
IFS= read -r OUT < "$SESSION" || exit 0
case "$OUT" in /*) ;; *) exit 0 ;; esac
[ -d "$OUT" ] && [ ! -L "$OUT" ] || exit 0
[ "$(stat -c %u -- "$OUT" 2>/dev/null)" = 0 ] || exit 0
[ ! -e "$OUT/STOP" ] && [ ! -e "$OUT/finished.txt" ] || exit 0
PID=$(cat "$OUT/collector.pid" 2>/dev/null) || exit 0
UNTIL=$(cat "$OUT/event-deadline" 2>/dev/null) || exit 0
case "$PID" in ''|*[!0-9]*) exit 0 ;; esac
case "$UNTIL" in ''|*[!0-9]*) exit 0 ;; esac
[ "${#PID}" -le 10 ] && [ "${#UNTIL}" -le 12 ] || exit 0
[ "$PID" -gt 1 ] || exit 0
kill -0 "$PID" 2>/dev/null || exit 0
NOW=$(date +%s)
[ "$NOW" -le "$UNTIL" ] || exit 0
EVENTS=$OUT/events
[ -d "$EVENTS" ] && [ ! -L "$EVENTS" ] || exit 0
[ "$(stat -c %u -- "$EVENTS" 2>/dev/null)" = 0 ] || exit 0
FREE_KB=$(df -Pk -- "$OUT" 2>/dev/null | awk 'END { print $4 }')
case "$FREE_KB" in ''|*[!0-9]*) exit 0 ;; esac
[ "$FREE_KB" -ge 102400 ] || exit 0
LOCK=$EVENTS/.snapshot-lock
mkdir -- "$LOCK" 2>/dev/null || exit 0
trap 'rmdir -- "$LOCK" 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM HUP
CYCLE=$(cat "$EVENTS/cycle" 2>/dev/null) || CYCLE=0
case "$CYCLE" in ''|*[!0-9]*) exit 1 ;; esac
[ "${#CYCLE}" -le 5 ] && [ "$CYCLE" -le 10000 ] || exit 0
if [ "$PHASE" = pre ]; then
    [ "$CYCLE" -lt 10000 ] || exit 0
    CYCLE=$((CYCLE + 1))
    printf '%s\n' "$CYCLE" > "$EVENTS/cycle" || exit 1
fi
SAMPLE=$EVENTS/$(printf '%06d' "$CYCLE")-$PHASE
mkdir -m 700 -- "$SAMPLE" 2>/dev/null || exit 0
{
    printf 'phase=%s cycle=%s epoch=%s\n' "$PHASE" "$CYCLE" "$NOW"
    date -u '+%Y-%m-%dT%H:%M:%SZ'
    cat /proc/sys/kernel/random/boot_id /proc/uptime
    echo '=== meminfo ==='
    cat /proc/meminfo
    echo '=== cgroups ==='
    for group in /sys/fs/cgroup /sys/fs/cgroup/user.slice /sys/fs/cgroup/user.slice/user-*.slice; do
        [ -d "$group" ] || continue
        echo "--- $group ---"
        cat "$group/cgroup.stat" "$group/memory.current" "$group/memory.stat" 2>/dev/null
    done
    echo '=== auth file counts (no contents) ==='
    for account in Debian-gdm gnome-initial-setup; do
        uid=$(id -u "$account" 2>/dev/null) || continue
        case "$uid" in ''|0|*[!0-9]*) continue ;; esac
        runtime=/run/user/$uid
        if [ ! -d "$runtime" ] || [ -L "$runtime" ]; then
            echo "$account uid=$uid runtime=missing_or_symlink"
            continue
        fi
        count=0
        for file in "$runtime"/.mutter-Xwaylandauth.??????; do
            [ -f "$file" ] && [ ! -L "$file" ] || continue
            count=$((count + 1))
        done
        echo "$account uid=$uid auth_count=$count"
    done
    echo '=== process memory ==='
    for name in bluetoothd gnome-shell Xwayland pipewire pipewire-pulse wireplumber; do
        pids=$(pgrep -x "$name" 2>/dev/null) || pids=
        for pid in $pids; do
            case "$pid" in ''|*[!0-9]*) continue ;; esac
            echo "--- $name pid=$pid ---"
            cat "/proc/$pid/stat" "/proc/$pid/smaps_rollup" 2>/dev/null || \
                echo 'PROCESS_EXITED_OR_MEMORY_UNREADABLE'
        done
    done
    echo 'SNAPSHOT_COMPLETE'
} > "$SAMPLE/snapshot.txt" 2> "$SAMPLE/errors.txt" || exit 1
# Presence distinguishes a completed snapshot from a timeout/interruption.
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$SAMPLE/complete.txt" || exit 1
exit 0