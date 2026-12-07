#!/usr/bin/env bash
history_replay_if_cached() {
    local replay
    replay=$(jq -c --arg id "$candidate_id" '.requests[$id] // null' <<<"$manifest")
    if [[ "$replay" != null ]]; then
        [[ $(jq -r '.digest' <<<"$replay") == "$request_digest" ]] || fail REQUEST_ID_CONFLICT
        emit "$(jq -c '.response' <<<"$replay")"
        exit 0
    fi
    [[ $(jq '.requests|length' <<<"$manifest") -lt 10000 ]] || fail LIMIT_EXCEEDED
}

history_plan_reply() {
    jq -cn --arg id "$id" --arg proof "${plan_proof:-}" --argjson plan "$1" \
        '{profileId:$id,proof:(if $proof=="" then null else $proof end),plan:
           ($plan | if .==null then null else del(.sourceAnchor) end)}'
}

history_control() {
    local binding before source_key mode requested expected_sha expected_proof lock_path
    if [[ "$operation" == history-read ]]; then
        result=$(history_plan_reply "$(jq -c '.history // null' <<<"$state")")
        return
    fi
    # Match the worker's source/profile lock order. The slow read-only source
    # and Git probes must not hold the server's general JSON store lock.
    before=$(jq -Sc '{source,target,timeZone}' <<<"$profile")
    source_key=$(jq -r '.source.identity' <<<"$profile" | sha256sum | cut -d' ' -f1)
    lock_path="$store_root/locks"
    store_close
    mkdir -p "$lock_path"
    exec {history_source_lock}>"$lock_path/source-$source_key.lock"
    flock -w 2 "$history_source_lock" || fail BUSY true
    exec {history_profile_lock}>"$lock_path/profile-$id.lock"
    flock -w 2 "$history_profile_lock" || fail BUSY true
    profile_cleanup_staging "$store_root/profiles/$id"
    store_open "$store_root"; store_load_profile "$id"
    if [[ "$operation" != history-inspect && "$operation" != source-trial ]]; then history_replay_if_cached; fi
    binding=$(jq -Sc '{source,target,timeZone}' <<<"$profile")
    [[ "$before" == "$binding" ]] || fail BINDING_IMMUTABLE
    if [[ "$operation" == source-trial ]]; then
        source_trial
        return
    fi
    if [[ "$operation" == history-authors ]]; then
        state=$(jq -c --argjson authors "$(jq -c '.authors' <<<"$parameters")" '.historyAuthors=$authors' <<<"$state")
        store_append_log AUTHORS_SAVED 'Таблица авторов сохранена.'
        store_write_revision "$id"
        result=$(snapshot)
        return
    fi
    history_provider_ready || fail EXECUTOR_NOT_READY
    jobs_current_operation
    if jq -e '.status=="queued" or .status=="running" or .status=="interrupted"' <<<"$operation_doc" >/dev/null; then fail BUSY true; fi
    [[ $(jq -r '.schedule.enabled' <<<"$profile") == false ]] || fail HISTORY_DISABLE_SCHEDULE
    jq -e '.lastExportedVersion==0 and .lastPublishedSha==null' <<<"$state" >/dev/null || fail HISTORY_IMMUTABLE
    mode=$(jq -r '.mode' <<<"$parameters")
    requested=$(jq -r '.version' <<<"$parameters")
    expected_sha=$(jq -r '.expectedSha // empty' <<<"$parameters")
    expected_proof=$(jq -r '.proof // empty' <<<"$parameters")
    directory=$(jq -r '.directory' <<<"$parameters")
    store_close
    trap 'trap - ERR; history_cleanup' EXIT
    history_workspace
    if history_git rev-parse --verify "$local_ref" >/dev/null 2>&1; then fail HISTORY_IMMUTABLE; fi
    git_dir="$scratch/inspection"
    git init --quiet --initial-branch=export "$git_dir"
    history_source_prepare
    history_plan "$mode" "$requested" "$expected_sha"
    plan_proof=$(printf '%s\n%s\n' "$binding" "$plan" | sha256sum | cut -d' ' -f1)
    result=$(history_plan_reply "$plan")
    if [[ "$operation" == history-inspect ]]; then return; fi
    [[ "$expected_proof" == "$plan_proof" ]] || fail BASELINE_RECHECK
    store_open "$store_root"; store_load_profile "$id"
    history_replay_if_cached
    [[ $(jq -Sc '{source,target,timeZone}' <<<"$profile") == "$binding" ]] || fail BINDING_IMMUTABLE
    jobs_current_operation
    if jq -e '.status=="queued" or .status=="running" or .status=="interrupted"' <<<"$operation_doc" >/dev/null; then fail BUSY true; fi
    [[ $(jq -r '.schedule.enabled' <<<"$profile") == false ]] || fail HISTORY_DISABLE_SCHEDULE
    jq -e '.lastExportedVersion==0 and .lastPublishedSha==null' <<<"$state" >/dev/null || fail HISTORY_IMMUTABLE
    state=$(jq -c --argjson plan "$plan" '.history=$plan
        | if $plan.baselineSha==null then . else
            .transferStarted=true | .lastExportedVersion=$plan.baselineVersion | .lastPublishedVersion=$plan.baselineVersion
            | .lastExportedSha=$plan.baselineSha | .lastPublishedSha=$plan.baselineSha | .status="baselineConfirmed"
          end' <<<"$state")
    store_append_log HISTORY_CONFIRMED "Начальная граница сохранена. Следующая исходная версия: $first_version."
    store_write_revision "$id"
}

source_trial() {
    local trial_version files bytes
    trial_version=$(jq -r '.version' <<<"$parameters")
    # Use the same locks and adapter as a run. There is no Git workspace here.
    store_close
    profile_dir="$store_root/profiles/$id"
    cd -- "$profile_dir"
    trap 'trap - ERR; history_cleanup' EXIT
    scratch=$(mktemp -d "$profile_dir/.history.XXXXXXXX")
    secret_runtime_open
    secret_source || fail SOURCE_ACCESS_REQUIRED
    if [[ $(history_execution_mode) != production ]] && ! session_database_saved && history_provider_ready; then
        history_source_prepare
        if ((trial_version == 0)); then trial_version=$(jq '.[-1].version // 0' "$scratch/ordered.json"); fi
        jq -e --argjson n "$trial_version" 'any(.[]; .version==$n)' "$scratch/ordered.json" >/dev/null || fail SOURCE_VERSION_MISSING
        history_source_snapshot "$trial_version" "$scratch/trial"
    else
        native_source_trial "$trial_version" "$scratch/trial"
    fi
    [[ -z $(find "$scratch/trial" -mindepth 1 ! -type f ! -type d -print -quit) ]] || fail SOURCE_EXPORT
    read -r files bytes < <(find "$scratch/trial" -type f -printf '%s\n' | awk '{n++; b+=$1} END {printf "%.0f %.0f\n", n, b}')
    ((files > 0)) || fail SOURCE_EXPORT
    result=$(jq -cn --arg id "$id" --argjson version "$trial_version" --argjson files "$files" --argjson bytes "$bytes" \
        '{profileId:$id,version:$version,files:$files,bytes:$bytes}')
}
