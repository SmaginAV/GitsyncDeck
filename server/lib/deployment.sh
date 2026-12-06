#!/usr/bin/env bash
deployment_root=/opt/projz-sync
deployment_paused=/etc/projz-sync/paused
deployment_units=(projz-sync@.service projz-sync@.timer projz-sync-recover.service projz-sync-recover.timer)

deployment_release() {
    local release path
    release=$(readlink -f -- "$deployment_root/$1") || return 1
    [[ "$release" =~ ^/opt/projz-sync/releases/[0-9]+\.[0-9]+\.[0-9]+(-lab)?-[0-9a-f]{12}$ &&
       -d "$release" && $(stat -c '%u:%a' "$release") == 0:755 ]] || return 1
    for path in projz-control.sh projz-worker.sh projz-recover.sh; do
        [[ -f "$release/$path" && ! -L "$release/$path" && $(stat -c '%u:%a' "$release/$path") == 0:755 ]] || return 1
    done
    printf '%s' "$release"
}

deployment_pointer() {
    local target=$1 pointer=$2 link
    link="$deployment_root/.$pointer-$(cat /proc/sys/kernel/random/uuid)"
    ln -s -- "$target" "$link"
    mv -Tf -- "$link" "$deployment_root/$pointer"
}

deployment_apply_units() {
    local directory=$1 unit
    local units=("${deployment_units[@]}") worker=projz-sync-worker@.service
    if [[ -e "$directory/$worker" || -L "$directory/$worker" ]]; then units+=("$worker"); fi
    for unit in "${units[@]}"; do
        [[ -f "$directory/$unit" && ! -L "$directory/$unit" && $(stat -c '%u:%a' "$directory/$unit") == 0:644 ]] || return 1
    done
    for unit in "${units[@]}"; do
        install -o root -g root -m 0644 "$directory/$unit" "/etc/systemd/system/$unit" || return 1
    done
    if [[ ! -e "$directory/$worker" ]]; then rm -f -- "/etc/systemd/system/$worker" || return 1; fi
    systemctl daemon-reload >/dev/null 2>&1
}

deployment_active() {
    systemctl list-units --no-legend --state=active,activating,deactivating 'projz-sync@*.service' 'projz-sync-worker@*.service' |
        awk '/projz-sync(-worker)?@/ {found=1} END {exit !found}'
}

deployment_status() {
    local previous paused=false
    previous=$(deployment_release previous || true)
    if [[ -f /etc/projz-sync/vault/credential.secret && ! -f "$previous/lib/credential-vault.py" ]]; then previous=''; fi
    [[ ! -f "$deployment_paused" ]] || paused=true
    jq -cn --arg previous "${previous##*/}" --argjson paused "$paused" \
        '{previous:(if $previous=="" then null else $previous end),paused:$paused}'
}

deployment_rollback() {
    local previous current timer unit
    previous=$(deployment_release previous) || return 4
    [[ ! -f /etc/projz-sync/vault/credential.secret || -f "$previous/lib/credential-vault.py" ]] || return 4
    current=$(deployment_release current) || return 5
    [[ "$previous" != "$current" ]] || return 4
    for unit in "${deployment_units[@]}"; do
        [[ -f "$previous/units/$unit" && ! -L "$previous/units/$unit" &&
            $(stat -c '%u:%a' "$previous/units/$unit") == 0:644 ]] || return 5
    done
    deployment_active && return 6
    install -o root -g root -m 0644 /dev/null "$deployment_paused"
    systemctl stop projz-sync-recover.timer >/dev/null 2>&1 || return 5
    # Stop and disable only the exact profile timer names owned by ProjZ.
    while IFS= read -r timer; do
        [[ "$timer" =~ ^projz-sync@[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.timer$ ]] || continue
        systemctl disable --now "$timer" >/dev/null 2>&1 || return 5
    done < <({ systemctl list-unit-files --no-legend 'projz-sync@*.timer'; systemctl list-units --all --no-legend 'projz-sync@*.timer'; } | awk '{print $1}' | sort -u)
    systemctl disable projz-sync-recover.timer >/dev/null 2>&1 || return 5
    if deployment_active; then
        # A timer may have fired immediately before it was stopped. Let that
        # worker finish with the current scripts, while the timers stay paused.
        return 6
    fi
    if ! deployment_apply_units "$previous/units"; then
        deployment_apply_units "$current/units" || true
        return 5
    fi
    deployment_pointer "$previous" current || { deployment_apply_units "$current/units" || true; return 5; }
    # Consume the rollback target. A normal preparation can move forward again.
    rm -f -- "$deployment_root/previous"
    jq -cn --arg release "${previous##*/}" '{release:$release,paused:true}'
}
