#!/usr/bin/env bash
# Credentials belong to one profile and the exact endpoint they were saved for.
secret_private_file() {
    [[ -f "$1" && ! -L "$1" && $(stat -c '%u:%a' -- "$1") == "$EUID:600" ]]
}

secret_transform() {
    /usr/bin/python3 -IB "$script_directory/lib/credential-vault.py" "$1" "$id" "$2" "$3"
}

# All callers hold the profile lock except access-status, which uses only pipes.
# /dev/shm is shared by the SSH controller and PrivateTmp systemd workers.
secret_runtime_open() {
    [[ $(stat -f -c %T /dev/shm) == tmpfs ]] || fail CREDENTIAL_STORE_ERROR
    [[ "$id" =~ ^[0-9a-f-]{36}$ ]] || fail STORAGE_ERROR
    local directory="/dev/shm/projz-sync-$EUID-$id"
    if ! mkdir -m 0700 -- "$directory" 2>/dev/null; then
        [[ -d "$directory" && ! -L "$directory" && $(stat -c '%u:%a' -- "$directory") == "$EUID:700" ]] || fail STORAGE_ERROR
        find "$directory" -xdev -mindepth 1 -depth -delete || fail STORAGE_ERROR
    fi
    secret_ram=$directory
    native_log_root=$secret_ram
}

secret_runtime_close() {
    if [[ -n ${secret_ram:-} && "$secret_ram" == "/dev/shm/projz-sync-$EUID-${id:-}" && ! -L "$secret_ram" && -d "$secret_ram" ]]; then
        find "$secret_ram" -xdev -depth -delete
    fi
}

secret_source_record() {
    local ref
    ref=$(jq -r '.source.credentialRef' <<<"$profile")
    secret_transform decrypt "$ref" source <"$profile_dir/secrets/$ref.1c.json.cred"
}

secret_source_matches() {
    jq -e --arg endpoint "$(jq -r '.source.endpoint' <<<"$profile")" '.endpoint==$endpoint and
        (.username|type=="string" and length>0) and (.password|type=="string")' >/dev/null
}

secret_source() {
    local ref
    ref=$(jq -r '.source.credentialRef' <<<"$profile")
    secret_private_file "$profile_dir/secrets/$ref.1c.json.cred" || return 1
    source_secret="$secret_ram/source.json"
    secret_source_record >"$source_secret" || fail CREDENTIAL_STORE_ERROR
    secret_source_matches <"$source_secret"
}

session_database_file() {
    database_ref=$(jq -r '.source.credentialRef' <<<"$profile")
    database_cipher="$profile_dir/secrets/$database_ref.database.json.cred"
    database_secret="$secret_ram/database.json"
}

session_database_saved() {
    session_database_file
    secret_private_file "$database_cipher" || return 1
    secret_transform decrypt "$database_ref" database <"$database_cipher" >"$database_secret" || fail CREDENTIAL_STORE_ERROR
    jq -e --arg endpoint "$(jq -r '.source.endpoint' <<<"$profile")" '.endpoint==$endpoint' "$database_secret" >/dev/null
}

secret_git() {
    local ref current directory
    ref=$(jq -r '.target.credentialRef' <<<"$profile")
    git_credential_ref=$ref
    git_bucket="$profile_dir/secrets/git-$ref"
    git_credentials_dir=''
    [[ -d "$git_bucket" && ! -L "$git_bucket" ]] || return 1
    secret_private_file "$git_bucket/current" || return 1
    current=$(<"$git_bucket/current")
    [[ "$current" =~ ^[0-9a-f]{32}$ ]] || return 1
    directory="$git_bucket/$current"
    [[ -d "$directory" && ! -L "$directory" && $(stat -c '%u:%a' -- "$directory") == "$EUID:700" ]] || return 1
    secret_private_file "$directory/remote" && [[ $(<"$directory/remote") == "$remote" ]] || return 1
    git_credentials_dir=$directory
}
