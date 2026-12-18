#!/bin/sh
# Reclaim GNOME/PipeWire anonymous RSS growth after suspend/resume.
# Restarting the desktop can leave Xwayland auth files in runtime tmpfs.
# Their pages pin old memcgs and per-CPU statistics; remove only retired files.

set -u

CONF=/etc/default/quectel-resume-memory-reclaim
RECLAIM_GDM=1
RECLAIM_AUDIO=1
RECLAIM_BLUETOOTH=1
GDM_RESTARTED=0
AUDIO_BEFORE=

[ -r "$CONF" ] && . "$CONF"

log()
{
    logger -t quectel-resume-memory-reclaim "$*" 2>/dev/null || true
}

service_ctl()
{
    # Bound queries as well as service jobs. Timeout does not cancel a job;
    # never retry a failed restart through an alias or signal fallback.
    timeout -k 2 30 systemctl --no-ask-password --job-mode=fail "$@"
}

audio_ctl()
{
    timeout -k 2 30 runuser -u "$audio_name" -- env XDG_RUNTIME_DIR="/run/user/$audio_uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$audio_uid/bus" \
        systemctl --user --no-ask-password --job-mode=fail "$@"
}

bluetooth_memory_summary()
{
    # Read-only, no heap injection: log the old heap immediately BEFORE exit,
    # otherwise a five-minute sampler will miss per-resume growth entirely.
    if [ -r "/proc/$1/smaps_rollup" ]; then
        awk '/^Pss:/ { pss=$2 } /^Pss_Anon:/ { anon=$2 }
            END { if (pss == "") printf "memory=unavailable";
                  else printf "pss_kb=%s anon_kb=%s", pss, (anon == "" ? "unknown" : anon) }' \
            "/proc/$1/smaps_rollup" 2>/dev/null || printf 'memory=unavailable'
    else
        printf 'memory=unavailable'
    fi
}

restart_bluetooth_session()
{
    [ "$RECLAIM_BLUETOOTH" = 1 ] || return 0
    command -v systemctl >/dev/null 2>&1 || {
        log "ERROR: bluetooth reclaim unavailable: systemctl missing"
        return 1
    }
    command -v timeout >/dev/null 2>&1 || {
        log "ERROR: bluetooth reclaim unavailable: timeout missing"
        return 1
    }
    # Do not enable a disabled/inactive Bluetooth service. No rfkill, HCI,
    # module or firmware manipulation: retain the existing hardware PM path.
    service_ctl is-active --quiet bluetooth.service || {
        bt_active_rc=$?
        [ "$bt_active_rc" -eq 3 ] && return 0
        log "ERROR: bluetooth active-state query failed (status=$bt_active_rc)"
        return 1
    }
    bt_old_pid=$(service_ctl show --property=MainPID --value bluetooth.service) || {
        log "ERROR: cannot query bluetooth MainPID before reclaim"
        return 1
    }
    case "$bt_old_pid" in
        ''|0|*[!0-9]*)
            log "ERROR: active bluetooth service has no valid MainPID"
            return 1
            ;;
    esac
    bt_before_memory=$(bluetooth_memory_summary "$bt_old_pid")
    log "bluetooth heap before reclaim (pid=$bt_old_pid $bt_before_memory)"
    # Bound the sleep hook's wait. A timeout does not cancel the systemd job;
    # report it as failure, never as successful reclamation.
    if service_ctl try-restart bluetooth.service; then
        :
    else
        bt_rc=$?
        log "ERROR: bluetooth service reclaim failed (status=$bt_rc, old_pid=$bt_old_pid)"
        return 1
    fi
    bt_new_pid=$(service_ctl show --property=MainPID --value bluetooth.service) || {
        log "ERROR: cannot query bluetooth MainPID after reclaim"
        return 1
    }
    case "$bt_new_pid" in
        ''|0|*[!0-9]*)
            log "ERROR: bluetooth service has no valid MainPID after restart"
            return 1
            ;;
    esac
    if [ "$bt_new_pid" = "$bt_old_pid" ] || ! service_ctl is-active --quiet bluetooth.service; then
        log "ERROR: bluetooth service reclaim did not produce an active new process (old_pid=$bt_old_pid new_pid=$bt_new_pid)"
        return 1
    fi
    # Workaround, not a BlueZ leak fix: process exit releases its entire heap.
    # Bluetooth links will disconnect; clients must reconnect after resume.
    bt_after_memory=$(bluetooth_memory_summary "$bt_new_pid")
    log "restarted bluetooth service to bound heap growth (old_pid=$bt_old_pid new_pid=$bt_new_pid $bt_after_memory)"
}

snapshot_audio_sessions()
{
    AUDIO_BEFORE=
    [ "$RECLAIM_AUDIO" = 1 ] || return 0
    # User services may outlive a GDM session. Snapshot identities before
    # teardown instead of assuming GDM exit released their heaps.
    audio_desktops=$(pgrep -x gnome-shell 2>/dev/null) || {
        [ "$?" -eq 1 ] && return 0
        return 1
    }
    audio_snapshot_uids=' '
    for audio_desktop in $audio_desktops; do
        audio_snapshot_uid=$(stat -c %u "/proc/$audio_desktop" 2>/dev/null) || {
            [ -d "/proc/$audio_desktop" ] || continue
            return 1
        }
        case "$audio_snapshot_uid" in ''|0|*[!0-9]*) return 1 ;; esac
        case "$audio_snapshot_uids" in *" $audio_snapshot_uid "*) continue ;; esac
        audio_snapshot_uids="$audio_snapshot_uids$audio_snapshot_uid "
        for audio_process in pipewire pipewire-pulse wireplumber; do
            audio_snapshot_pids=$(pgrep -u "$audio_snapshot_uid" -x "$audio_process" 2>/dev/null) || {
                [ "$?" -eq 1 ] && continue
                return 1
            }
            for audio_snapshot_pid in $audio_snapshot_pids; do
                # These exact process names contain no spaces in /proc/stat.
                audio_snapshot_start=$(awk '{print $22}' "/proc/$audio_snapshot_pid/stat" 2>/dev/null) || {
                    [ -d "/proc/$audio_snapshot_pid" ] || continue
                    return 1
                }
                case "$audio_snapshot_start" in
                    ''|*[!0-9]*)
                        [ -d "/proc/$audio_snapshot_pid" ] || continue
                        return 1 ;;
                esac
                AUDIO_BEFORE="$AUDIO_BEFORE $audio_snapshot_uid:$audio_snapshot_pid:$audio_snapshot_start:$audio_process.service"
            done
        done
    done
}

restart_surviving_audio_sessions()
{
    audio_result=0
    for audio_record in $AUDIO_BEFORE; do
        audio_uid=${audio_record%%:*}
        audio_record=${audio_record#*:}
        audio_old_pid=${audio_record%%:*}
        audio_record=${audio_record#*:}
        audio_old_start=${audio_record%%:*}
        audio_service=${audio_record#*:}
        if [ ! -e "/proc/$audio_old_pid/stat" ]; then
            log "audio reclaim skipped: old process exited (uid=$audio_uid service=$audio_service old_pid=$audio_old_pid)"
            continue
        fi
        audio_current_start=$(awk '{print $22}' "/proc/$audio_old_pid/stat" 2>/dev/null) || { audio_result=1; continue; }
        [ "$audio_current_start" = "$audio_old_start" ] || continue
        audio_name=$(getent passwd "$audio_uid" | cut -d: -f1)
        [ -n "$audio_name" ] && [ -S "/run/user/$audio_uid/bus" ] || { audio_result=1; continue; }
        # Only restart the unit if its MainPID is still the snapshotted old
        # process. A new unit/process must not be recycled a second time.
        audio_main_pid=$(audio_ctl show --property=MainPID --value "$audio_service") || { audio_result=1; continue; }
        if [ "$audio_main_pid" != "$audio_old_pid" ]; then
            log "audio unit no longer owns old process (uid=$audio_uid service=$audio_service old_pid=$audio_old_pid main_pid=$audio_main_pid); no signals sent"
            audio_result=1
            continue
        fi
        if ! audio_ctl is-active --quiet "$audio_service"; then
            audio_result=1
            continue
        fi
        audio_new_pid=0
        if audio_ctl try-restart "$audio_service"; then
            audio_new_pid=$(audio_ctl show --property=MainPID --value "$audio_service") || audio_new_pid=0
        fi
        case "$audio_new_pid" in ''|0|*[!0-9]*) audio_new_pid=0 ;; esac
        audio_after_start=$(awk '{print $22}' "/proc/$audio_old_pid/stat" 2>/dev/null) || audio_after_start=
        if [ "$audio_new_pid" != 0 ] && [ "$audio_new_pid" != "$audio_old_pid" ] && \
            [ "$audio_after_start" != "$audio_old_start" ] && audio_ctl is-active --quiet "$audio_service"; then
            log "surviving audio service restarted and active (uid=$audio_uid service=$audio_service old_pid=$audio_old_pid new_pid=$audio_new_pid)"
        else
            log "ERROR: surviving audio service reclaim incomplete (uid=$audio_uid service=$audio_service old_pid=$audio_old_pid new_pid=$audio_new_pid)"
            audio_result=1
        fi
    done
    return "$audio_result"
}

restart_audio_session()
{
    [ "$RECLAIM_AUDIO" = 1 ] || return 0
    if [ "$GDM_RESTARTED" = 1 ]; then
        restart_surviving_audio_sessions
        return "$?"
    fi
    # Only operate on the audio services of a running GNOME desktop's UID.
    # Do not send name-based signals to every user's processes.
    audio_pids=$(pgrep -x gnome-shell 2>/dev/null) || {
        audio_rc=$?
        [ "$audio_rc" -eq 1 ] && return 0
        return 1
    }
    audio_seen=' '
    audio_result=0
    for audio_pid in $audio_pids; do
        audio_uid=$(stat -c %u "/proc/$audio_pid" 2>/dev/null) || {
            [ ! -d "/proc/$audio_pid" ] || audio_result=1
            continue
        }
        case "$audio_uid" in ''|0|*[!0-9]*) audio_result=1; continue ;; esac
        case "$audio_seen" in *" $audio_uid "*) continue ;; esac
        audio_seen="$audio_seen$audio_uid "
        audio_name=$(getent passwd "$audio_uid" | cut -d: -f1)
        [ -n "$audio_name" ] && [ -S "/run/user/$audio_uid/bus" ] || { audio_result=1; continue; }
        for audio_service in pipewire.service pipewire-pulse.service wireplumber.service; do
            audio_ctl is-active --quiet "$audio_service"
            audio_active_rc=$?
            [ "$audio_active_rc" -ne 3 ] || continue
            if [ "$audio_active_rc" -ne 0 ]; then
                audio_result=1
                continue
            fi
            audio_old_pid=$(audio_ctl show --property=MainPID --value "$audio_service") || { audio_result=1; continue; }
            case "$audio_old_pid" in ''|0|*[!0-9]*) audio_result=1; continue ;; esac
            audio_new_pid=0
            if audio_ctl try-restart "$audio_service"; then
                audio_new_pid=$(audio_ctl show --property=MainPID --value "$audio_service") || audio_new_pid=0
            fi
            case "$audio_new_pid" in ''|0|*[!0-9]*) audio_new_pid=0 ;; esac
            if [ "$audio_new_pid" != 0 ] && [ "$audio_new_pid" != "$audio_old_pid" ] && \
                audio_ctl is-active --quiet "$audio_service"; then
                log "audio service restarted and active (uid=$audio_uid service=$audio_service old_pid=$audio_old_pid new_pid=$audio_new_pid)"
            else
                log "ERROR: audio service restart incomplete (uid=$audio_uid service=$audio_service)"
                audio_result=1
            fi
        done
    done
    return "$audio_result"
}

snapshot_gdm_auth_files()
{
    GDM_AUTH_SNAPSHOT=
    GDM_OLD_PIDS=
    command -v pgrep >/dev/null 2>&1 || { log "auth snapshot unavailable: pgrep missing"; return 0; }
    command -v fuser >/dev/null 2>&1 || { log "auth snapshot unavailable: fuser missing"; return 0; }
    GDM_AUTH_SNAPSHOT=$(mktemp /run/quectel-xauth.XXXXXX) || return 0
    seen_uids=" "
    # First-boot GNOME runs as gnome-initial-setup, not Debian-gdm. Snapshot
    # both system accounts BEFORE restarting GDM; never scan arbitrary users.
    for account in Debian-gdm gnome-initial-setup; do
        GDM_UID=$(id -u "$account" 2>/dev/null) || continue
        case "$GDM_UID" in ''|*[!0-9]*) continue ;; esac
        [ "$GDM_UID" -ne 0 ] || continue
        case "$seen_uids" in *" $GDM_UID "*) continue ;; esac
        seen_uids="$seen_uids$GDM_UID "
        if ! snapshot_gdm_account_auth_files; then
            log "auth snapshot failed for $account; skip cleanup"
            discard_gdm_auth_snapshot
            return 0
        fi
    done
}

snapshot_gdm_account_auth_files()
{
    case "$GDM_UID" in ''|*[!0-9]*) return 0 ;; esac
    [ "$GDM_UID" -ne 0 ] || return 0
    GDM_RUNTIME=/run/user/$GDM_UID
    [ -d "$GDM_RUNTIME" ] && [ ! -L "$GDM_RUNTIME" ] || return 0
    [ "$(stat -c %u -- "$GDM_RUNTIME" 2>/dev/null)" = "$GDM_UID" ] || return 0

    # Record both processes: Xwayland may still need its auth file after the
    # compositor starts shutting down. Never delete while either is alive.
    if old_shell=$(pgrep -u "$GDM_UID" -x gnome-shell 2>/dev/null); then
        :
    else
        [ "$?" -eq 1 ] || return 1
    fi
    if old_xwayland=$(pgrep -u "$GDM_UID" -x Xwayland 2>/dev/null); then
        :
    else
        [ "$?" -eq 1 ] || return 1
    fi
    GDM_OLD_PIDS="$GDM_OLD_PIDS $old_shell $old_xwayland"
    # Do not walk runtime children: doc/gvfs FUSE mounts can reject even root
    # and make find fail, discarding otherwise valid auth-file metadata.
    if ! (
        for auth_path in "$GDM_RUNTIME"/.mutter-Xwaylandauth.??????; do
            [ -f "$auth_path" ] && [ ! -L "$auth_path" ] || continue
            auth_owner=$(stat -c %u -- "$auth_path" 2>/dev/null) || exit 1
            [ "$auth_owner" = "$GDM_UID" ] || continue
            auth_inode=$(stat -c %i -- "$auth_path" 2>/dev/null) || exit 1
            printf '%s %s %s\n' "$GDM_UID" "$auth_inode" "${auth_path##*/}" || exit 1
        done
        exit 0
    ) >> "$GDM_AUTH_SNAPSHOT"; then
        return 1
    fi
    return 0
}

discard_gdm_auth_snapshot()
{
    [ -z "${GDM_AUTH_SNAPSHOT:-}" ] || rm -f -- "$GDM_AUTH_SNAPSHOT"
    GDM_AUTH_SNAPSHOT=
}

cleanup_retired_gdm_auth_files()
{
    [ -n "${GDM_AUTH_SNAPSHOT:-}" ] || return 0
    for pid in $GDM_OLD_PIDS; do
        if kill -0 "$pid" 2>/dev/null; then
            log "old GDM desktop still alive; skip Xwayland auth cleanup"
            discard_gdm_auth_snapshot
            return 0
        fi
    done

    removed=0
    while read -r GDM_UID inode name; do
        case "$GDM_UID" in ''|*[!0-9]*) continue ;; esac
        [ "$GDM_UID" -ne 0 ] || continue
        GDM_RUNTIME=/run/user/$GDM_UID
        [ -d "$GDM_RUNTIME" ] && [ ! -L "$GDM_RUNTIME" ] || continue
        [ "$(stat -c %u -- "$GDM_RUNTIME" 2>/dev/null)" = "$GDM_UID" ] || continue
        # Only pre-restart files with the original inode/owner are eligible.
        # New-session files are absent from the snapshot, even if Xwayland
        # has not started yet (checking open files alone is not sufficient).
        suffix=${name#.mutter-Xwaylandauth.}
        case "$suffix" in ''|*[!a-zA-Z0-9]*) continue ;; esac
        [ "${#suffix}" -eq 6 ] || continue
        path=$GDM_RUNTIME/$name
        [ -f "$path" ] && [ ! -L "$path" ] || continue
        [ "$(stat -c '%i:%u' -- "$path" 2>/dev/null)" = "$inode:$GDM_UID" ] || continue
        # PSmisc fuser 23.7 rejects "--". This path is always absolute,
        # so it cannot be interpreted as an option without a separator.
        if users=$(timeout -k 1 3 fuser "$path" 2>&1); then
            continue
        else
            # fuser=1 means no users; unexpected errors must not cause deletion.
            fuser_rc=$?
            [ "$fuser_rc" -eq 1 ] || continue
            [ -z "$users" ] || continue
        fi
        if rm -f -- "$path"; then
            removed=$((removed + 1))
        fi
    done < "$GDM_AUTH_SNAPSHOT"
    discard_gdm_auth_snapshot
    log "removed $removed retired Xwayland auth files after GDM restart"
}

restart_gdm_session()
{
    case "$RECLAIM_GDM" in
        0|auto)
            log "GDM reclaim skipped (policy=$RECLAIM_GDM); desktop session preserved"
            return 0
            ;;
        1) ;;
        *)
            log "ERROR: invalid RECLAIM_GDM policy '$RECLAIM_GDM'; desktop preserved"
            return 0
            ;;
    esac

    gdm_service=gdm3.service
    gdm_load=$(service_ctl show --property=LoadState --value "$gdm_service") || return 1
    if [ "$gdm_load" = not-found ]; then
        gdm_service=display-manager.service
        gdm_load=$(service_ctl show --property=LoadState --value "$gdm_service") || return 1
    fi
    [ "$gdm_load" = loaded ] || { log "ERROR: GDM unit unavailable (state=$gdm_load)"; return 1; }
    service_ctl is-active --quiet "$gdm_service" || {
        gdm_active_rc=$?
        if [ "$gdm_active_rc" -eq 3 ]; then
            log "GDM reclaim skipped: service inactive"
            return 0
        fi
        return 1
    }
    gdm_old_pid=$(service_ctl show --property=MainPID --value "$gdm_service") || return 1
    case "$gdm_old_pid" in ''|0|*[!0-9]*) return 1 ;; esac
    snapshot_gdm_auth_files
    if service_ctl try-restart "$gdm_service"; then
        gdm_new_pid=$(service_ctl show --property=MainPID --value "$gdm_service") || gdm_new_pid=0
        case "$gdm_new_pid" in ''|0|*[!0-9]*) gdm_new_pid=0 ;; esac
        if [ "$gdm_new_pid" != 0 ] && [ "$gdm_new_pid" != "$gdm_old_pid" ] && \
            service_ctl is-active --quiet "$gdm_service"; then
            # Wait a bounded interval for the snapshotted desktops to exit.
            # A new manager PID alone does not prove the old session is gone.
            gdm_wait=0
            while :; do
                gdm_old_alive=0
                for gdm_pid in $GDM_OLD_PIDS; do
                    kill -0 "$gdm_pid" 2>/dev/null && gdm_old_alive=1
                done
                [ "$gdm_old_alive" -ne 0 ] || break
                [ "$gdm_wait" -lt 10 ] || break
                sleep 1
                gdm_wait=$((gdm_wait + 1))
            done
            if [ "$gdm_old_alive" != 0 ]; then
                discard_gdm_auth_snapshot
                log "ERROR: old desktop still alive after GDM restart; auth files retained"
                return 1
            fi
            # The service is active; this is not a claim of rendered desktop
            # readiness. Preserve old files if any old desktop is still alive.
            GDM_RESTARTED=1
            cleanup_retired_gdm_auth_files
            log "GDM service restarted and active (old_pid=$gdm_old_pid new_pid=$gdm_new_pid)"
            return 0
        fi
    fi
    discard_gdm_auth_snapshot
    log "ERROR: GDM reclaim incomplete; no alias retry or global signal fallback"
    return 1
}

case "${1:-post}" in
    post|resume|thaw)
        overall=0
        gdm_result=0
        if ! command -v timeout >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
            log "ERROR: bounded service reclaim unavailable"
            exit 1
        fi
        # Serialize manual/standard/direct invocations without stale lock files.
        if ! command -v flock >/dev/null 2>&1; then
            log "ERROR: reclaim serialization unavailable: flock missing"
            exit 1
        fi
        exec 9>/run/quectel-resume-memory-reclaim.lock || exit 1
        flock -n 9 || { log "ERROR: another reclaim is running"; exit 1; }
        snapshot_audio_sessions || { log "ERROR: cannot snapshot desktop audio identities; reclaim aborted"; exit 1; }
        restart_gdm_session || { log "ERROR: desktop reclaim incomplete"; gdm_result=1; overall=1; }
        # Avoid stimulating an old desktop just before destroying its session.
        restart_bluetooth_session || { log "ERROR: Bluetooth memory reclaim incomplete"; overall=1; }
        # Do not disturb audio after a failed GDM transition.
        if [ "$gdm_result" -eq 0 ]; then
            restart_audio_session || { log "ERROR: audio reclaim incomplete"; overall=1; }
        fi
        exit "$overall"
        ;;
    pre|suspend|hibernate)
        ;;
    *)
        echo "usage: $0 [pre|post]" >&2
        exit 2
        ;;
esac

exit 0
