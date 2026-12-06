#!/usr/bin/env bash
# Only trusted unit names are ever passed to systemctl or the root helper.
jobs_profile_ready() { history_provider_ready; }
jobs_unit_active() {
    local active
    active=$(systemctl show --property=ActiveState --value "projz-sync-worker@$1.service" 2>/dev/null || true)
    [[ "$active" == active || "$active" == activating || "$active" == deactivating ]]
}
jobs_current_operation() {
    operation_doc=$(jq -c --arg id "$(jq -r '.lastOperationId // ""' <<<"$state")" '.[$id] // null' <<<"$operations")
}
jobs_save_operation() {
    operations=$(jq -c --argjson op "$operation_doc" '.[$op.operationId]=$op | to_entries | sort_by(.value.acceptedAt,.key) | .[-100:] | from_entries' <<<"$operations")
}
jobs_reconcile() {
    jobs_current_operation
    if [[ "$operation_doc" != null ]] && jq -e '.status=="running" or .status=="queued"' <<<"$operation_doc" >/dev/null; then
        local boot_id status
        boot_id=$(cat /proc/sys/kernel/random/boot_id)
        status=$(jq -r '.status' <<<"$operation_doc")
        if [[ $(jq -r '.bootId' <<<"$operation_doc") != "$boot_id" ]] || { [[ "$status" == running ]] && ! jobs_unit_active "$id"; }; then
            operation_doc=$(jq -c '.status="interrupted" | .stage="interrupted" | .errorCode="INTERRUPTED" | .message="Запуск прерван. Будет продолжен с сохранённой границы."' <<<"$operation_doc")
            state=$(jq -c '.status="interrupted"' <<<"$state")
            jobs_save_operation
            store_append_log INTERRUPTED 'Запуск прерван. Границы версий сохранены.' "$(jq -r '.operationId' <<<"$operation_doc")"
            store_write_revision "$id"
            store_flush
        fi
    fi
}
jobs_reserve() {
    local reason=$1 now boot_id op_id
    jobs_current_operation
    if [[ "$operation_doc" != null ]] && jq -e '.status=="queued" or .status=="running" or .status=="interrupted"' <<<"$operation_doc" >/dev/null; then
        op_id=$(jq -r '.operationId' <<<"$operation_doc")
    else
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        boot_id=$(cat /proc/sys/kernel/random/boot_id)
        op_id=$(cat /proc/sys/kernel/random/uuid)
        operation_doc=$(jq -cn --arg id "$op_id" --arg time "$now" --arg boot "$boot_id" --arg reason "$reason" \
            '{operationId:$id,status:"queued",reason:$reason,stage:"queued",acceptedAt:$time,startedAt:null,finishedAt:null,
              bootId:$boot,invocationId:null,errorCode:null,message:null}')
        state=$(jq -c --arg op "$op_id" '.transferStarted=true | .lastOperationId=$op | .status="queued"' <<<"$state")
        jobs_save_operation
        store_append_log RUN_QUEUED 'Сервер принял запрос запуска.' "$op_id"
    fi
    result=$(jq -cn --arg id "$id" --arg op "$op_id" '{profileId:$id,operationId:$op,status:"queued"}')
}
jobs_dispatch() {
    local reply
    if [[ -v PROJZ_DISPATCH_FD ]]; then
        printf '%s\n' "$*" >&"$PROJZ_DISPATCH_FD" &&
            IFS= read -r -u "$PROJZ_DISPATCH_FD" reply && [[ "$reply" == ok ]]
    else
        sudo -n /usr/local/libexec/projz-sync-admin "$@" >/dev/null
    fi
}
jobs_ensure_started() {
    local expected_id=$1 status
    status=$(jq -r --arg id "$expected_id" '.[$id].status // "missing"' <<<"$operations")
    if [[ "$status" == queued || "$status" == running || "$status" == interrupted ]]; then
        if ! jobs_unit_active "$id"; then
            jobs_dispatch start "$id" || fail START_PENDING true
        fi
    fi
}
jobs_apply_schedule() {
    [[ "$store_root" == /var/lib/projz-sync ]] || return 0
    jobs_schedule_in_sync && return 0
    local enabled interval unit seconds
    enabled=$(jq -r '.schedule.enabled' <<<"$profile")
    interval=$(jq -r '.schedule.interval' <<<"$profile")
    unit=$(jq -r '.schedule.unit' <<<"$profile")
    seconds=$((interval * 60)); [[ "$unit" != hours ]] || seconds=$((interval * 3600))
    jobs_dispatch schedule "$id" "$enabled" "$seconds" || fail SCHEDULE_PENDING true
}
jobs_schedule_in_sync() {
    local unit_name="projz-sync@$id.timer" enabled interval unit seconds expected actual
    enabled=$(jq -r '.schedule.enabled' <<<"$profile")
    if [[ "$enabled" == false ]]; then
        [[ ! -L "/etc/systemd/system/timers.target.wants/$unit_name" && ! -L "/run/systemd/system/timers.target.wants/$unit_name" ]] || return 1
        ! systemctl is-active --quiet "$unit_name"
        return
    fi
    [[ -L "/etc/systemd/system/timers.target.wants/$unit_name" || -L "/run/systemd/system/timers.target.wants/$unit_name" ]] || return 1
    systemctl is-active --quiet "$unit_name" || return 1
    interval=$(jq -r '.schedule.interval' <<<"$profile"); unit=$(jq -r '.schedule.unit' <<<"$profile")
    seconds=$((interval * 60)); [[ "$unit" != hours ]] || seconds=$((interval * 3600))
    expected=$(printf '[Timer]\nOnUnitInactiveSec=\nOnBootSec=10s\nOnUnitInactiveSec=%ss\nAccuracySec=1s\n' "$seconds")
    actual=$(cat "/etc/systemd/system/$unit_name.d/interval.conf" 2>/dev/null || true)
    [[ "$actual" == "$expected" ]]
}
jobs_next_run() {
    next_run=null
    [[ $(jq -r '.schedule.enabled' <<<"$profile") == true ]] || return 0
    local micro epoch escaped object_path
    escaped=${id//-/_2d}
    object_path="/org/freedesktop/systemd1/unit/projz_2dsync_40${escaped}_2etimer"
    # systemctl formats this property as a human-readable duration; D-Bus keeps
    # the integer microseconds needed for an exact monotonic-to-UTC conversion.
    micro=$(busctl get-property org.freedesktop.systemd1 "$object_path" org.freedesktop.systemd1.Timer NextElapseUSecMonotonic 2>/dev/null | cut -d' ' -f2 || true)
    [[ "$micro" =~ ^[0-9]+$ && "$micro" != 0 && ${#micro} -lt 18 ]] || return 0
    epoch=$(python3 -Ic 'import sys,time; print((time.time_ns() - time.monotonic_ns() + int(sys.argv[1])*1000)//1000000000)' "$micro")
    next_run=$(jq -cn --arg time "$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)" '$time')
}
jobs_wire_operation() {
    jq -c 'if .==null then null else {operationId,status,reason,stage,startedAt,finishedAt,errorCode,message} end' <<<"$operation_doc"
}
