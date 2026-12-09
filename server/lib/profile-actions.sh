#!/usr/bin/env bash
# These operations run under the controller's store lock. Network probes also
# hold the template profile lock, but release the store for unrelated profiles.
profile_lock_now() {
    mkdir -p -- "$store_root/locks"
    exec {action_lock}>"$store_root/locks/profile-$id.lock"
    flock -n "$action_lock" || fail "$1" true
}

profile_clone_cleanup() {
    (id=$template_id; secret_runtime_close)
    if [[ -n ${clone_id:-} && -d "$store_root/profiles/$clone_id" ]] &&
       jq -e --arg id "$clone_id" '.profiles|has($id)|not' "$store_root/manifest.json" >/dev/null; then
        find "$store_root/profiles/$clone_id" -xdev -depth -delete
    fi
}

profile_clone_git_credentials() {
    if [[ "$remote" != https://* ]]; then
        jq -e '(.gitUsername // "")=="" and (.gitToken // "")==""' <<<"$parameters" >/dev/null || fail GIT_ACCESS_MODE
        history_git_stored_credentials
        return
    fi
    local inherited="$secret_ram/inherited-git.json"
    printf '{}\n' >"$inherited"
    if secret_git; then
        if secret_private_file "$git_credentials_dir/ca.pem"; then export GIT_SSL_CAINFO="$git_credentials_dir/ca.pem"; fi
        if jq -e '(.gitUsername // "")=="" or (.gitToken // "")==""' <<<"$parameters" >/dev/null &&
            secret_private_file "$git_credentials_dir/auth.json.cred"; then
            secret_transform decrypt "$git_credential_ref" https <"$git_credentials_dir/auth.json.cred" >"$inherited" || fail CREDENTIAL_STORE_ERROR
        fi
    fi
    export PROJZ_GIT_CREDENTIAL="$secret_ram/git-auth.json"
    jq -ce --slurpfile old "$inherited" '{
        username:(if (.gitUsername // "")=="" then $old[0].username else .gitUsername end),
        token:(if (.gitToken // "")=="" then $old[0].token else .gitToken end)
        } | select(all(.username,.token; type=="string" and length>0))' \
        <<<"$parameters" >"$PROJZ_GIT_CREDENTIAL" || fail GIT_ACCESS_REQUIRED
}

profile_clone() {
    source "$script_directory/lib/access.sh"
    source "$script_directory/lib/history-control.sh"
    local original_endpoint endpoint storage branch identity source_ref other original_git file binding dir
    local have_database=false
    template_id=$(jq -r '.profileId' <<<"$parameters")
    id=$template_id
    store_load_profile "$id"
    profile_lock_now BUSY
    original_endpoint=$(jq -r '.source.endpoint' <<<"$profile")
    [[ "$original_endpoint" == "$(jq -r .endpoint <<<"$parameters")" &&
        "$(jq -r .target.remote <<<"$profile")" == "$(jq -r .remote <<<"$parameters")" ]] || fail ACCESS_PROFILE_CHANGED
    storage=$(jq -r .storageName <<<"$parameters")
    original_endpoint=${original_endpoint%/}
    endpoint="${original_endpoint%/*}/$storage"
    [[ "$endpoint" != "$original_endpoint" ]] || fail SAME_SOURCE
    history_source_endpoint_allowed "$endpoint" && (($(printf %s "$endpoint" | wc -c)<=1024)) || fail INVALID_REQUEST
    branch=$(jq -r .branch <<<"$parameters")
    [[ "$branch" != -* && "$branch" != HEAD ]] && git check-ref-format "refs/heads/$branch" || fail INVALID_REQUEST
    binding=$(jq -Sc '{source,target}' <<<"$profile")
    profile_dir="$store_root/profiles/$id"
    git_dir="$profile_dir/git"
    store_close
    trap 'profile_clone_cleanup' EXIT
    secret_runtime_open
    scratch=$secret_ram
    history_git_setup profile_clone_git_credentials
    remote_ref="refs/heads/$branch"
    history_remote_head || fail "$git_error"
    [[ -z "$remote_sha" ]] || fail GIT_BRANCH_EXISTS
    original_git=$git_credentials_dir
    if session_database_saved; then have_database=true; fi

    store_open "$store_root"
    history_replay_if_cached
    [[ $(jq '.profiles|length' <<<"$manifest") -lt 50 ]] || fail LIMIT_EXCEEDED
    local repository
    repository=$(repository_key "$remote") || fail STORAGE_ERROR
    while IFS= read -r other; do
        store_load_profile "$other"
        [[ "$(jq -r .target.branch <<<"$profile")" != "$branch" ||
            "$(repository_key "$(jq -r .target.remote <<<"$profile")")" != "$repository" ]] || fail TARGET_IN_USE
    done < <(jq -r '.profiles|keys[]' <<<"$manifest")
    store_load_profile "$template_id"
    [[ "$(jq -Sc '{source,target}' <<<"$profile")" == "$binding" ]] || fail ACCESS_PROFILE_CHANGED
    dir=$(jq -r '.history.directory // "source"' <<<"$state")
    clone_id=$(cat /proc/sys/kernel/random/uuid)
    id=$clone_id
    # Reserve cleanup before writing profile-owned data. A killed controller
    # leaves a tombstone for the next store opener. The successful publication
    # clears it in the same manifest rename as the new profile and receipt.
    manifest=$(jq -c --arg id "$id" '.deletions[$id]=true' <<<"$manifest")
    store_flush
    manifest=$(jq -c 'del(.deletions)' <<<"$manifest")
    identity=source-$(printf %s "$endpoint" | sha256sum | cut -c1-24)
    profile=$(jq -c --arg id "$id" --arg name "$(jq -r .name <<<"$parameters")" --arg url "$endpoint" \
        --arg src "$identity" --arg branch "$branch" '.profileId=$id | .name=$name | .source.endpoint=$url |
        .source.identity=$src | .target.branch=$branch' <<<"$profile")
    state=$(jq -c --arg dir "$dir" '{transferStarted:false,lastExportedVersion:0,lastPublishedVersion:0,lastExportedSha:null,
        lastPublishedSha:null,lastOperationId:null,status:"ready",historyAuthors:.authors,
        history:{mode:"full",directory:$dir,firstVersion:1,baselineVersion:0,baselineSha:null,method:"full",sourceAnchor:""}}' <<<"$parameters")
    journal='[]'; operations='{}'
    store_append_log PROFILE_SAVED 'Создан профиль для нового хранилища. Начало выгрузки — версия 1.'
    store_write_revision "$id"
    profile_dir="$store_root/profiles/$id"
    source_ref=$(jq -r .source.credentialRef <<<"$profile")
    jq -c --arg url "$endpoint" '{endpoint:$url,username,password}' <<<"$parameters" |
        secret_transform encrypt "$source_ref" source >"$profile_dir/secrets/$source_ref.1c.json.cred" || fail CREDENTIAL_STORE_ERROR
    if [[ "$have_database" == true ]]; then
        jq -c --arg url "$endpoint" '.endpoint=$url' "$database_secret" |
            secret_transform encrypt "$source_ref" database >"$profile_dir/secrets/$source_ref.database.json.cred" || fail CREDENTIAL_STORE_ERROR
    fi
    access_begin_git_revision
    if [[ "$remote" == https://* ]]; then
        secret_transform encrypt "$git_credential_ref" https <"$PROJZ_GIT_CREDENTIAL" >"$git_stage/auth.json.cred" || fail CREDENTIAL_STORE_ERROR
    else
        secret_transform encrypt "$git_credential_ref" ssh <"$PROJZ_GIT_KEY" >"$git_stage/key.cred" || fail CREDENTIAL_STORE_ERROR
    fi
    for file in ca.pem key.pub known_hosts fingerprint; do
        if [[ -n "$original_git" ]] && secret_private_file "$original_git/$file"; then install -m 0600 "$original_git/$file" "$git_stage/$file"; fi
    done
    access_commit_git_revision
    result=$(snapshot)
}

profile_delete() {
    id=$(jq -r .profileId <<<"$parameters")
    store_load_profile "$id"
    profile_lock_now PROFILE_ACTIVE
    if [[ "$store_root" == /var/lib/projz-sync ]]; then
        if jobs_unit_active "$id"; then fail PROFILE_ACTIVE true; fi
        jobs_dispatch remove-timer "$id" || fail SCHEDULE_PENDING true
    fi
    manifest=$(jq -c --arg id "$id" 'del(.profiles[$id]) | .deletions[$id]=true |
        .requests |= with_entries(if (.value.response.result|(.profile.profileId // .profileId))==$id then
            .value.response |= (.ok=false | .result=null | .error={code:"PROFILE_NOT_FOUND",message:"Профиль удалён.",retryable:false})
            else . end)' <<<"$manifest")
    result=$(jq -cn --arg id "$id" '{profileId:$id}')
}
