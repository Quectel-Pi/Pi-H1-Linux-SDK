#!/bin/sh
# Metadata only. Caller MUST bound execution with timeout; never read targets.
set -u
export LC_ALL=C
echo 'REFERENCE_SCAN_BEGIN'
date -u '+%Y-%m-%dT%H:%M:%SZ'
cat /proc/sys/kernel/random/boot_id
echo '=== SysV shared memory metadata ==='
cat /proc/sysvipc/shm 2>/dev/null || echo 'SYSVIPC_UNAVAILABLE'
processes=0
for proc in /proc/[0-9]*; do
    [ -d "$proc" ] || continue
    processes=$((processes + 1))
    [ "$processes" -le 4096 ] || { echo 'PROCESS_LIMIT_REACHED'; exit 1; }
    echo "=== pid=${proc##*/} identity before ==="
    # stat includes starttime: distinguish exited/reused PIDs between samples.
    cat "$proc/stat" "$proc/cgroup" 2>/dev/null || echo 'IDENTITY_UNREADABLE_OR_EXITED'
    echo '--- selected maps: address perms offset device inode path ---'
    if [ -r "$proc/maps" ]; then
        # Include shared file mappings even after their FD has been closed.
        awk '/\(deleted\)|memfd:|\/dev\/shm\/|\/SYSV/ || ($2 ~ /s$/ && $5 != "0") {
            if (++n <= 128) print; else truncated=1
        } END { if (truncated) print "MAP_ROW_LIMIT_REACHED" }' "$proc/maps" || \
            echo 'MAPS_READ_FAILED_OR_EXITED'
    else
        echo 'MAPS_UNREADABLE_OR_EXITED'
    fi
    echo '--- selected FD metadata: fd device_decimal inode size blocks uid target ---'
    fds=0
    for fd in "$proc"/fd/*; do
        [ -L "$fd" ] || continue
        fds=$((fds + 1))
        [ "$fds" -le 4096 ] || { echo 'FD_LIMIT_REACHED'; break; }
        target=$(readlink -- "$fd" 2>/dev/null) || continue
        case "$target" in
            *memfd:*|*' (deleted)'|/dev/shm/*|/SYSV*)
                printf 'fd=%s ' "${fd##*/}"
                # stat follows the existing proc descriptor, never reopens its path.
                stat -L -c 'device=%d inode=%i size=%s blocks=%b uid=%u' -- "$fd" 2>/dev/null || \
                    echo 'FD_STAT_UNREADABLE_OR_EXITED'
                printf 'target=%s\n' "$target"
                ;;
        esac
    done
    echo '--- identity after (detect PID reuse/races) ---'
    cat "$proc/stat" 2>/dev/null || echo 'PROCESS_EXITED'
done
printf 'REFERENCE_SCAN_COMPLETE processes=%s\n' "$processes"