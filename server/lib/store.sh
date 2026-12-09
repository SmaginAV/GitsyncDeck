#!/usr/bin/env bash
# Internal library, loaded only from the installed, trusted script directory.
# One manifest rename commits profile/state/journal AND the idempotent response.

store_open() {
    store_root=$1
    [[ "$store_root" == /* && "$store_root" != / && ! -L "$store_root" ]] || fail STORAGE_ERROR
    mkdir -p -- "$store_root"
    chmod 0700 -- "$store_root"
    exec {store_lock}>"$store_root/store.lock"
    flock -w 10 "$store_lock" || fail BUSY true
    [[ ! -L "$store_root/profiles" && ! -L "$store_root/manifest.json" ]] || fail STORAGE_ERROR
    mkdir -p -- "$store_root/profiles"
    if [[ ! -e "$store_root/manifest.json" ]]; then
        local first
        first=$(mktemp "$store_root/.manifest.XXXXXXXX")
        printf '%s\n' '{"schemaVersion":1,"profiles":{},"requests":{}}' >"$first"
        sync -f "$first"
        mv -T -- "$first" "$store_root/manifest.json"
        sync -f "$store_root"
    fi
    [[ ! -L "$store_root/manifest.json" ]] || fail STORAGE_ERROR
    manifest=$(cat -- "$store_root/manifest.json")
    jq -e '.schemaVersion == 1 and (.profiles|type=="object") and (.requests|type=="object")
        and (.profiles|to_entries|all((.key|test("^[0-9a-f-]{36}$")) and (.value|type=="string" and test("^[0-9a-f-]{36}$"))))' \
        <<<"$manifest" >/dev/null || fail STORAGE_ERROR
    store_finish_deletions
}

# Tombstones and the invisible profile directory survive a power loss between
# removing the manifest entry and finishing the filesystem cleanup.
store_finish_deletions() {
    [[ "$manifest" == *'"deletions"'* ]] || return 0
    local removed path
    while IFS= read -r removed; do
        [[ "$removed" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || fail STORAGE_ERROR
        jq -e --arg id "$removed" '.profiles|has($id)|not' <<<"$manifest" >/dev/null || fail STORAGE_ERROR
        for path in "$store_root/profiles/$removed" "/dev/shm/projz-sync-$EUID-$removed"; do
            if [[ -e "$path" || -L "$path" ]]; then find "$path" -xdev -depth -delete || fail STORAGE_ERROR; fi
        done
    done < <(jq -r '.deletions|keys[]' <<<"$manifest")
    manifest=$(jq -c 'del(.deletions)' <<<"$manifest")
    store_flush
}

store_load_profile() {
    local id=$1 revision directory
    revision=$(jq -r --arg id "$id" '.profiles[$id] // empty' <<<"$manifest")
    [[ "$revision" =~ ^[0-9a-f-]{36}$ ]] || fail PROFILE_NOT_FOUND
    directory="$store_root/profiles/$id/revisions/$revision"
    profile=$(cat -- "$directory/profile.json")
    store_expire_journal "$store_root/profiles/$id"
    state=$(cat -- "$directory/state.json")
    journal=$(cat -- "$directory/journal.json")
    operations='{}'
    if [[ -f "$directory/operations.json" ]]; then operations=$(cat -- "$directory/operations.json"); fi
    jq -e --arg id "$id" '.profileId==$id and (.name|type=="string")' <<<"$profile" >/dev/null || fail STORAGE_ERROR
    store_validate_state
    jq -e 'type=="array"' <<<"$journal" >/dev/null || fail STORAGE_ERROR
    jq -e 'type=="object"' <<<"$operations" >/dev/null || fail STORAGE_ERROR
}

store_validate_state() {
    jq -e "$store_state_predicate" <<<"$state" >/dev/null || fail STORAGE_ERROR
}

store_state_predicate='(.transferStarted|type=="boolean") and (.lastExportedVersion|type=="number")
    and (.lastPublishedVersion|type=="number") and .lastPublishedVersion>=0
    and .lastExportedVersion>=.lastPublishedVersion and (.lastExportedVersion|floor)==.lastExportedVersion
    and (.lastPublishedVersion|floor)==.lastPublishedVersion'

store_list_profiles() {
    local ids id revision directory
    local -a files=()
    ids=$(jq -c '.profiles|keys' <<<"$manifest")
    while IFS=$'\t' read -r id revision; do
        [[ "$id" =~ ^[0-9a-f-]{36}$ && "$revision" =~ ^[0-9a-f-]{36}$ ]] || fail STORAGE_ERROR
        directory="$store_root/profiles/$id/revisions/$revision"
        files+=("$directory/profile.json" "$directory/state.json")
    done < <(jq -r '.profiles|to_entries|sort_by(.key)[]|[.key,.value]|@tsv' <<<"$manifest")
    # Read pairs in one jq invocation. Operation records and journals are not
    # needed for the list and are read separately when a profile is selected.
    jq -ces --argjson ids "$ids" "
        def valid_state: $store_state_predicate;
        if length != (\$ids|length)*2 then error(\"profile list\") else . end |
        {profiles: [range(0; \$ids|length) as \$at |
            .[2*\$at] as \$p | .[2*\$at+1] as \$s |
            if \$p.profileId==\$ids[\$at] and (\$p.name|type)==\"string\" and (\$s|valid_state)
            then {profile:\$p,state:(\$s|del(.history,.historyAuthors))} else error(\"profile list\") end]}" \
        "${files[@]}" </dev/null
}

store_expire_journal() {
    local root=$1 zone today key prior='' floor=0 file last cutoff until bounds temp
    zone=$(jq -r '.timeZone // "UTC"' <<<"$profile")
    today=$(TZ="$zone" date +%F)
    key="$zone/$today"
    if [[ -f "$root/journal.retention" ]]; then
        read -r prior floor <"$root/journal.retention"
        [[ "$floor" =~ ^[0-9]+$ ]] || fail STORAGE_ERROR
        [[ "$prior" != "$key" ]] || return 0
    fi
    bounds=$(/usr/bin/python3 -I -c '
from datetime import date, datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo
import sys
day = date.fromisoformat(sys.argv[1])
zone = ZoneInfo(sys.argv[2])
for offset in (-1, 1):
    midnight = datetime.combine(day + timedelta(days=offset), time.min, zone)
    print(midnight.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), end=" ")
' "$today" "$zone") || fail STORAGE_ERROR
    read -r cutoff until <<<"$bounds"
    for file in "$root"/revisions/*/journal.json; do
        [[ -f "$file" ]] || continue
        last=$(jq '.[-1].sequence // 0' "$file") || fail STORAGE_ERROR
        if ((last > floor)); then floor=$last; fi
    done
    # Persist the high-water mark before an empty journal can become visible.
    # The store lock serializes rollover with every append and revision write.
    temp="$root/.journal-retention.tmp"
    printf 'pending %s\n' "$floor" >"$temp"
    mv -T -- "$temp" "$root/journal.retention"
    sync -f "$root"
    for file in "$root"/revisions/*/journal.json; do
        [[ -f "$file" ]] || continue
        jq -c --arg cutoff "$cutoff" --arg until "$until" 'map(select(.time >= $cutoff and .time < $until))' "$file" >"$temp" || fail STORAGE_ERROR
        mv -T -- "$temp" "$file"
    done
    sync -f "$root"
    printf '%s %s\n' "$key" "$floor" >"$temp"
    mv -T -- "$temp" "$root/journal.retention"
}

store_append_log() {
    local code=$1 message=$2 operation_id=${3:-} sequence timestamp floor=0 marker key
    marker="$store_root/profiles/$(jq -r .profileId <<<"$profile")/journal.retention"
    if [[ -f "$marker" ]]; then read -r key floor <"$marker"; fi
    sequence=$(jq --argjson floor "$floor" '([(.[-1].sequence // 0), $floor] | max) + 1' <<<"$journal")
    timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    journal=$(jq -c --argjson seq "$sequence" --arg time "$timestamp" --arg code "$code" --arg message "$message" --arg op "$operation_id" \
        '. + [{sequence:$seq,time:$time,code:$code,message:$message,operationId:(if $op=="" then null else $op end)}]' <<<"$journal")
}

# Staged revisions are invisible until store_commit. An interrupted write leaves
# an orphan; neither readers nor a retry use a directory absent from the manifest.
store_write_revision() {
    local id=$1 revision directory
    store_validate_state
    changed_profile_id=$id
    previous_revision=$(jq -r --arg id "$id" '.profiles[$id] // empty' <<<"$manifest")
    revision=$(cat /proc/sys/kernel/random/uuid)
    directory="$store_root/profiles/$id/revisions/$revision"
    mkdir -p -- "$directory" "$store_root/profiles/$id/git" "$store_root/profiles/$id/secrets"
    if [[ ! -d "$store_root/profiles/$id/git/.git" ]]; then
        git init --quiet --initial-branch=export -- "$store_root/profiles/$id/git"
    fi
    printf '%s\n' "$profile" >"$directory/profile.json"
    printf '%s\n' "$state" >"$directory/state.json"
    printf '%s\n' "$journal" >"$directory/journal.json"
    if [[ -z ${operations:-} ]]; then operations='{}'; fi
    printf '%s\n' "$operations" >"$directory/operations.json"
    sync -f "$directory"
    manifest=$(jq -c --arg id "$id" --arg revision "$revision" '.profiles[$id]=$revision' <<<"$manifest")
}

store_commit() {
    local response=$1 temporary
    manifest=$(jq -c --arg id "$candidate_id" --arg digest "$request_digest" --argjson response "$response" \
        '.requests[$id]={digest:$digest,response:$response}' <<<"$manifest")
    store_flush
}

store_flush() {
    local temporary
    temporary=$(mktemp "$store_root/.manifest.XXXXXXXX")
    printf '%s\n' "$manifest" >"$temporary"
    sync -f "$temporary"
    mv -T -- "$temporary" "$store_root/manifest.json"
    sync -f "$store_root"
    # Cleanup never changes an accepted response or the committed manifest.
    # Keep the current and previous revision; remove only our three JSON files,
    # never recurse into a working Git directory or a secret directory.
    if [[ -n ${changed_profile_id:-} ]]; then store_prune_revisions 2>/dev/null || true; fi
}

store_prune_revisions() {
    local directory revision current
    current=$(jq -r --arg id "$changed_profile_id" '.profiles[$id]' <<<"$manifest")
    for directory in "$store_root/profiles/$changed_profile_id/revisions/"*; do
        [[ -d "$directory" && ! -L "$directory" ]] || continue
        revision=${directory##*/}
        [[ "$revision" =~ ^[0-9a-f-]{36}$ && "$revision" != "$current" && "$revision" != "$previous_revision" ]] || continue
        rm -f -- "$directory/profile.json" "$directory/state.json" "$directory/journal.json" "$directory/operations.json"
        rmdir -- "$directory"
    done
}

store_close() { flock -u "$store_lock"; exec {store_lock}>&-; }
