#!/usr/bin/env bash
access_open() {
    local original
    original=$(jq -Sc '{source,target}' <<<"$profile")
    profile_dir="$store_root/profiles/$id"
    store_close
    if [[ "$operation" == access-status ]]; then
        remote=$(jq -r '.target.remote' <<<"$profile")
        return
    fi
    mkdir -p -- "$store_root/locks"
    exec {access_lock}>"$store_root/locks/profile-$id.lock"
    flock -w 3 "$access_lock" || fail BUSY true
    store_open "$store_root"; store_load_profile "$id"
    [[ $(jq -Sc '{source,target}' <<<"$profile") == "$original" ]] || fail ACCESS_PROFILE_CHANGED
    store_close
    cd -- "$profile_dir"
    [[ -d "$profile_dir/secrets" && ! -L "$profile_dir/secrets" && $(stat -c '%u:%a' "$profile_dir/secrets") == "$EUID:700" ]] || fail STORAGE_ERROR
    profile_cleanup_staging "$profile_dir"
    remote=$(jq -r '.target.remote' <<<"$profile")
}

access_status() {
    local source_saved=false git_saved=false custom_ca=false public_key='' fingerprint='' mode=https
    local source_ref
    source_ref=$(jq -r '.source.credentialRef' <<<"$profile")
    if secret_private_file "$profile_dir/secrets/$source_ref.1c.json.cred" && secret_source_record | secret_source_matches; then source_saved=true; fi
    if [[ "$remote" == ssh://* ]]; then mode=ssh; fi
    if secret_git; then
        if [[ "$mode" == https ]]; then
            if secret_private_file "$git_credentials_dir/auth.json.cred"; then git_saved=true; fi
            if secret_private_file "$git_credentials_dir/ca.pem"; then custom_ca=true; fi
        else
            if secret_private_file "$git_credentials_dir/key.pub"; then public_key=$(<"$git_credentials_dir/key.pub"); fi
            if secret_private_file "$git_credentials_dir/key.cred" && secret_private_file "$git_credentials_dir/known_hosts" &&
                secret_private_file "$git_credentials_dir/fingerprint"; then
                git_saved=true
                fingerprint=$(<"$git_credentials_dir/fingerprint")
            fi
        fi
    fi
    jq -cn --arg id "$id" --arg mode "$mode" --argjson source "$source_saved" --argjson git "$git_saved" \
        --argjson ca "$custom_ca" --arg key "$public_key" --arg fingerprint "$fingerprint" \
        '{profileId:$id,sourceSaved:$source,gitSaved:$git,gitMode:$mode,customCa:$ca,
          publicKey:(if $key=="" then null else $key end),fingerprint:(if $fingerprint=="" then null else $fingerprint end)}'
}

access_save_source() {
    local endpoint ref temporary
    endpoint=$(jq -r '.source.endpoint' <<<"$profile")
    [[ $(jq -r '.endpoint' <<<"$parameters") == "$endpoint" ]] || fail ACCESS_PROFILE_CHANGED
    ref=$(jq -r '.source.credentialRef' <<<"$profile")
    temporary=$(mktemp "$scratch/source.XXXXXXXX")
    jq -c '{endpoint,username,password}' <<<"$parameters" | secret_transform encrypt "$ref" source >"$temporary" || fail CREDENTIAL_STORE_ERROR
    sync -f "$temporary"
    mv -Tf -- "$temporary" "$profile_dir/secrets/$ref.1c.json.cred"
    sync -f "$profile_dir/secrets"
}

access_begin_git_revision() {
    local old='' file
    if secret_git; then old=$git_credentials_dir; fi
    [[ ! -L "$git_bucket" ]] || fail STORAGE_ERROR
    mkdir -p -- "$git_bucket"
    revision=$(tr -d '-' </proc/sys/kernel/random/uuid)
    git_stage="$git_bucket/$revision"
    mkdir -m 0700 -- "$git_stage"
    printf '%s\n' "$remote" >"$git_stage/remote"
    if [[ -n "$old" ]]; then
        for file in auth.json.cred ca.pem key.cred key.pub known_hosts fingerprint; do
            if secret_private_file "$old/$file"; then cp -- "$old/$file" "$git_stage/$file"; fi
        done
    fi
}

access_database_status() {
    if session_database_saved; then
        jq -c --arg id "$id" '{profileId:$id,address,username}' "$database_secret"
    else
        jq -cn --arg id "$id" '{profileId:$id,address:"",username:""}'
    fi
}

access_save_database() {
    local temporary endpoint
    endpoint=$(jq -r '.source.endpoint' <<<"$profile")
    [[ $(jq -r '.endpoint' <<<"$parameters") == "$endpoint" ]] || fail ACCESS_PROFILE_CHANGED
    session_database_file
    if jq -e '.address==""' <<<"$parameters" >/dev/null; then
        rm -f -- "$database_cipher"
    else
        temporary=$(mktemp "$scratch/database.XXXXXXXX")
        if session_database_saved; then
            jq -c --slurpfile old "$database_secret" '
                if .address==$old[0].address and .username==$old[0].username and .password=="" then .password=$old[0].password else . end
                | {endpoint,address,username,password}' <<<"$parameters" | secret_transform encrypt "$database_ref" database >"$temporary" || fail CREDENTIAL_STORE_ERROR
        else
            jq -c '{endpoint,address,username,password}' <<<"$parameters" | secret_transform encrypt "$database_ref" database >"$temporary" || fail CREDENTIAL_STORE_ERROR
        fi
        sync -f "$temporary"
        mv -Tf -- "$temporary" "$database_cipher"
    fi
    sync -f "$profile_dir/secrets"
}

access_commit_git_revision() {
    local pointer entry
    sync -f "$git_stage"
    pointer=$(mktemp "$git_bucket/.current.XXXXXXXX")
    printf '%s\n' "$revision" >"$pointer"
    mv -Tf -- "$pointer" "$git_bucket/current"
    git_stage=''
    sync -f "$git_bucket"
    for entry in "$git_bucket"/*; do
        [[ -d "$entry" && ! -L "$entry" && "${entry##*/}" =~ ^[0-9a-f]{32}$ && "${entry##*/}" != "$revision" ]] || continue
        find "$entry" -depth -delete || true
    done
}

access_cleanup() {
    secret_runtime_close
    if [[ -n "${git_stage:-}" && "$git_stage" == "$git_bucket/"* && -d "$git_stage" ]]; then
        find "$git_stage" -depth -delete || true
    fi
    if [[ -n "${scratch:-}" && "$scratch" == "$profile_dir"/.access.* && -d "$scratch" ]]; then
        find "$scratch" -depth -delete || true
    fi
    return 0
}

access_generate_key() {
    [[ "$remote" == ssh://* ]] || fail GIT_ACCESS_MODE
    if secret_git && secret_private_file "$git_credentials_dir/key.cred" && secret_private_file "$git_credentials_dir/key.pub"; then return 0; fi
    access_begin_git_revision
    ssh-keygen -q -t ed25519 -N '' -C "projz-$id" -f "$secret_ram/key" || fail GIT_KEY_GENERATE
    secret_transform encrypt "$git_credential_ref" ssh <"$secret_ram/key" >"$git_stage/key.cred" || fail CREDENTIAL_STORE_ERROR
    install -m 0600 "$secret_ram/key.pub" "$git_stage/key.pub"
    access_commit_git_revision
}

access_pin_host() {
    local expected=$1 authority host port label line observed
    authority=${remote#ssh://}; authority=${authority%%/*}; authority=${authority##*@}
    if [[ "$authority" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]{1,5}))?$ ]]; then
        host=${BASH_REMATCH[1]}; port=${BASH_REMATCH[3]:-22}
    elif [[ "$authority" =~ ^([a-zA-Z0-9][a-zA-Z0-9.-]*)(:([0-9]{1,5}))?$ ]]; then
        host=${BASH_REMATCH[1]}; port=${BASH_REMATCH[3]:-22}
    else fail INVALID_REQUEST; fi
    port=$((10#$port))
    label=$host
    if ((port!=22)); then label="[$host]:$port"; fi
    ssh-keyscan -T 5 -p "$port" -t ed25519,ecdsa,rsa "$host" >"$scratch/keys" 2>/dev/null || fail GIT_UNAVAILABLE
    while IFS= read -r line; do
        [[ "$line" == "$label "* && "$line" != *[[:cntrl:]]* ]] || continue
        printf '%s\n' "$line" >"$scratch/host"
        observed=$(ssh-keygen -lf "$scratch/host" | awk '{print $2}')
        if [[ "$observed" == "$expected" ]]; then
            cp -- "$scratch/host" "$git_stage/known_hosts"
            printf '%s\n' "$expected" >"$git_stage/fingerprint"
            return 0
        fi
    done <"$scratch/keys"
    fail GIT_HOST_KEY_MISMATCH
}

access_save_git() {
    local fingerprint
    if [[ "$remote" == https://* ]]; then
        jq -e '.fingerprint==null' <<<"$parameters" >/dev/null || fail GIT_ACCESS_MODE
        access_begin_git_revision
        if jq -e '.username!=null' <<<"$parameters" >/dev/null; then
            jq -c '{username,token}' <<<"$parameters" | secret_transform encrypt "$git_credential_ref" https >"$git_stage/auth.json.cred" || fail CREDENTIAL_STORE_ERROR
        fi
        secret_private_file "$git_stage/auth.json.cred" || fail GIT_ACCESS_REQUIRED
        if jq -e '.caPem!=null' <<<"$parameters" >/dev/null; then
            jq -r '.caPem' <<<"$parameters" >"$scratch/ca.pem"
            openssl crl2pkcs7 -nocrl -certfile "$scratch/ca.pem" -out "$scratch/bundle" 2>/dev/null &&
                grep -q '^-----BEGIN CERTIFICATE-----' "$scratch/ca.pem" || fail GIT_CA_INVALID
            cp -- "$scratch/ca.pem" "$git_stage/ca.pem"
        elif jq -e '.clearCa==true' <<<"$parameters" >/dev/null; then
            rm -f -- "$git_stage/ca.pem"
        fi
    else
        jq -e '.username==null and .caPem==null and .clearCa==false and .fingerprint!=null' <<<"$parameters" >/dev/null || fail GIT_ACCESS_MODE
        access_begin_git_revision
        secret_private_file "$git_stage/key.cred" || fail GIT_KEY_REQUIRED
        fingerprint=$(jq -r '.fingerprint' <<<"$parameters")
        access_pin_host "$fingerprint"
    fi
    access_commit_git_revision
}

access_source_probe() {
    secret_source || fail SOURCE_ACCESS_REQUIRED
    if ! history_provider_ready || { [[ $(history_execution_mode) != production ]] && session_database_saved; }; then
        native_source_read_history
        return
    fi
    # Validate the same report that supplies numbered revisions to the worker.
    history_source_prepare
    probe_latest_version=$(jq '.[-1].version // null' "$scratch/ordered.json")
}

access_https_receive_probe() {
    # Only GET of the service advertisement. This can detect a clear rejection
    # of receive-pack. An accepting server still may reject an actual branch update.
    [[ "$remote" == https://* ]] || return 0
    local -a tls=()
    if [[ -n "${GIT_SSL_CAINFO:-}" ]]; then tls=(--cacert "$GIT_SSL_CAINFO"); fi
    local status
    status=$(jq -r '"header = \"Authorization: Basic " + ((.username + ":" + .token)|@base64) + "\""' \
        "$PROJZ_GIT_CREDENTIAL" | curl -q --config - "${tls[@]}" --silent --max-time 12 --proto '=https' \
        --max-filesize 4194304 --output /dev/null --write-out '%{http_code}' \
        --url "${remote%/}/info/refs?service=git-receive-pack") || return 0
    [[ "$status" != 403 ]] || write_access=denied
}

access_probe() (
    local kind=$1 probe_latest_version=null branch=null write_access=notVerified
    probe_reply() {
        local probe
        probe=$(jq -cn --arg id "$id" --arg kind "$kind" --arg code "$1" --argjson version "${2:-null}" \
            --argjson branch "${3:-null}" --arg write "${4:-notVerified}" \
            '{profileId:$id,kind:$kind,code:$code,latestVersion:$version,branchExists:$branch,writeAccess:$write}')
        response_for "$probe"
    }
    fail() {
        trap - ERR
        case "$1" in
            SOURCE_REPORT_FAILED|SOURCE_PLATFORM_START|SOURCE_PLATFORM_PARAMETERS|SOURCE_PLATFORM_DISK|SOURCE_PLATFORM_PERMISSIONS|SOURCE_LICENSE|SOURCE_DISPLAY_REQUIRED|SOURCE_LIBRARY_REQUIRED|SOURCE_PLATFORM_TIMEOUT)
                control_fail "$@";;
        esac
        probe_reply "$1"
        exit 0
    }
    trap 'fail STORAGE_ERROR' ERR
    if [[ "$kind" == source ]]; then
        access_source_probe
    else
        git_dir="$profile_dir/git"
        history_git_setup
        history_remote_head || fail "$git_error"
        if [[ -n "$remote_sha" ]]; then branch=true; else branch=false; fi
        access_https_receive_probe
    fi
    probe_reply OK "$probe_latest_version" "$branch" "$write_access"
)

access_control() {
    access_open
    if [[ "$operation" == access-status ]]; then result=$(access_status); return; fi
    trap 'trap - ERR; access_cleanup' EXIT
    secret_runtime_open
    if [[ "$operation" == access-database-read ]]; then result=$(access_database_status); return; fi
    scratch=$(mktemp -d "$profile_dir/.access.XXXXXXXX")
    case "$operation" in
        access-database-save) access_save_database; result=$(access_database_status); return;;
        access-source-save) access_save_source;;
        access-git-save|access-git-key)
            [[ $(jq -r '.remote' <<<"$parameters") == "$remote" ]] || fail ACCESS_PROFILE_CHANGED
            if [[ "$operation" == access-git-key ]]; then access_generate_key; else access_save_git; fi
            ;;
        access-check) emit "$(access_probe "$(jq -r '.kind' <<<"$parameters")")"; exit 0;;
    esac
    result=$(access_status)
}
