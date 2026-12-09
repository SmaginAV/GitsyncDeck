#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
unset BASH_ENV ENV CDPATH PROJZ_SYNC_ROOT
[[ $EUID == 0 && $# -ge 1 ]] || exit 2
operation=$1; shift
uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ && "$1" != 00000000-0000-0000-0000-000000000000 ]]; }
profile_exists() {
    jq -e --arg id "$1" '.profiles[$id] | type=="string"' /var/lib/projz-sync/manifest.json >/dev/null 2>&1
}
maintenance_lock() {
    # flock works on a read-only descriptor on Ubuntu's local filesystem.
    # The recovery unit keeps /etc read-only outside the systemd unit directory.
    exec {maintenance}</etc/projz-sync/maintenance.lock || return 1
    flock -n "$1" "$maintenance"
}
executor_mode_enabled() {
    source /opt/projz-sync/current/lib/platform-version.sh
    declare -F platform_history_ready >/dev/null && platform_history_ready 8.3
}
case "$operation" in
    control|recover)
        [[ $# == 0 && ${SUDO_USER:-root} != projz-sync ]] || exit 2
        maintenance_lock -s || exit 3
        [[ ! -e /etc/projz-sync/credential-migration.pending ]] || exit 3
        exec /usr/bin/python3 -IB /usr/local/libexec/projz-sync-dispatch "$operation"
        ;;
    start)
        [[ $# == 1 ]] && uuid "$1" && profile_exists "$1" || exit 2
        maintenance_lock -s || exit 3
        [[ ! -f /etc/projz-sync/paused ]] || exit 3
        executor_mode_enabled || exit 3
        # A rollback can select a release with a combined timer target and worker.
        worker=projz-sync
        if [[ -f /opt/projz-sync/current/units/projz-sync-worker@.service ]]; then worker=projz-sync-worker; fi
        exec systemctl start --no-block "$worker@$1.service"
        ;;
    remove-timer)
        [[ $# == 1 ]] && uuid "$1" && profile_exists "$1" || exit 2
        maintenance_lock -s || exit 3
        unit="projz-sync@$1.timer"
        directory="/etc/systemd/system/$unit.d"
        [[ ! -L "$directory" ]] || exit 2
        systemctl disable --now "$unit" >/dev/null
        if [[ -f "$directory/interval.conf" ]]; then
            rm -f -- "$directory/interval.conf"
            rmdir --ignore-fail-on-non-empty -- "$directory"
            systemctl daemon-reload
        fi
        ;;
    schedule)
        [[ $# == 3 ]] && uuid "$1" && profile_exists "$1" || exit 2
        maintenance_lock -s || exit 3
        id=$1; enabled=$2; seconds=$3
        [[ "$enabled" == true || "$enabled" == false ]] || exit 2
        if [[ "$enabled" == true ]]; then
            [[ ! -f /etc/projz-sync/paused ]] && executor_mode_enabled || exit 3
        fi
        [[ "$seconds" =~ ^[0-9]{1,8}$ ]] && ((10#$seconds>=60 && 10#$seconds<=31536000)) || exit 2
        unit="projz-sync@$id.timer"
        directory="/etc/systemd/system/$unit.d"
        [[ ! -L "$directory" ]] || exit 2
        install -d -o root -g root -m 0755 "$directory"
        expected=$(printf '[Timer]\nOnUnitInactiveSec=\nOnBootSec=10s\nOnUnitInactiveSec=%ss\nAccuracySec=1s\n' "$seconds")
        actual=$(cat "$directory/interval.conf" 2>/dev/null || true)
        if [[ "$actual" != "$expected" ]]; then
            temporary=$(mktemp "$directory/.interval.XXXXXXXX")
            printf '%s\n' "$expected" >"$temporary"
            chmod 0644 "$temporary"; chown root:root "$temporary"
            mv -T -- "$temporary" "$directory/interval.conf"
            systemctl daemon-reload
        fi
        if [[ "$enabled" == true ]]; then
            systemctl enable "$unit" >/dev/null 2>&1
            systemctl start "$unit"
        else
            systemctl disable --now "$unit" >/dev/null 2>&1
        fi
        ;;
    deployment-status|rollback)
        [[ $# == 0 && ${SUDO_USER:-root} != projz-sync ]] || exit 2
        source /usr/local/libexec/projz-sync-deployment
        if [[ "$operation" == deployment-status ]]; then deployment_status; exit; fi
        maintenance_lock -x || exit 6
        deployment_rollback
        ;;
    *) exit 2;;
esac
