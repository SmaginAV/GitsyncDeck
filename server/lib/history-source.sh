#!/usr/bin/env bash
source "$script_directory/lib/platform-version.sh"
source "$script_directory/lib/source-native-trial.sh"

# The source adapter returns a frozen metadata list, then one full snapshot at a time.
history_source_endpoint_allowed() {
    local endpoint=$1 authority port path
    [[ "$endpoint" =~ ^(tcp|http|https)://([^/]+)/(.+)$ ]] || return 1
    authority=${BASH_REMATCH[2]}; path=${BASH_REMATCH[3]}
    [[ "$authority" =~ ^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(:([0-9]{1,5}))?$ ]] || return 1
    port=${BASH_REMATCH[3]:-}
    [[ -z "$port" ]] || ((10#$port >= 1 && 10#$port <= 65535)) || return 1
    [[ "$path" =~ ^[[:alnum:][:blank:]_./-]+$ && "$path" != /* && "$path" != *//* &&
       "/$path/" != */../* && "/$path/" != */./* ]]
}

history_source_prepare() {
    local expected_anchor
    history_source_metadata
    jq -e 'type=="array" and all(.[]; (.version|type=="number" and floor==. and .>=1 and .<=2147483647)
        and (.author|type=="string" and length>0 and utf8bytelength<=256 and (test("[\u0000-\u001f\u007f]")|not))
        and (.timestamp|type=="string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})?$"))
        and (.comment|type=="string" and (index("\u0000")==null)))' "$scratch/versions.json" >/dev/null || fail SOURCE_HISTORY
    jq -ec 'sort_by(.version) | select((map(.version)|unique|length)==length)' "$scratch/versions.json" >"$scratch/ordered.json" || fail SOURCE_HISTORY
    # Pin the earliest observed record. Include its raw metadata so a rebuild
    # under the same address with different history cannot silently continue.
    source_anchor=''
    if [[ $(jq length "$scratch/ordered.json") != 0 ]]; then
        source_anchor=$(jq -Sc '.[0]' "$scratch/ordered.json" | sha256sum | cut -d' ' -f1)
    fi
    expected_anchor=$(jq -r '.history.sourceAnchor // empty' <<<"$state")
    [[ -z "$expected_anchor" || "$expected_anchor" == "$source_anchor" ]] || fail SOURCE_ID_CHANGED
}

history_source_metadata() {
    local native_display_mode=headless
    history_provider_ready || fail EXECUTOR_NOT_READY
    native_source_prepare
    source_id=$(jq -r '.source.identity' <<<"$profile")
    native_source_repository_command versions "$scratch/versions.mxl"
    /usr/bin/python3 -I -B "$script_directory/lib/history-report.py" "$scratch/versions.mxl" >"$scratch/versions.json" || fail SOURCE_HISTORY
    printf '{}\n' >"$scratch/source-authors.json"
}

history_source_snapshot() {
    local version=$1 destination=$2
    # Match the successful standalone trial's directory layout. Nesting another
    # directory in TMPDIR can put Linux socket names over sockaddr_un.sun_path.
    history_version_root=$(mktemp -d "$profile_dir/.history.XXXXXXXX")
    native_source_trial "$version" "$history_version_root/trial" "$history_version_root" </dev/null
    mv -T -- "$history_version_root/trial" "$destination"
    find "$history_version_root" -xdev -depth -delete
    history_version_root=''
}

history_production_ready() {
    [[ "${store_root:-}" == /var/lib/projz-sync && $(history_execution_mode) == production ]] &&
        platform_history_ready "${1:-8.3}"
}

history_provider_ready() {
    local version=8.3
    if [[ -n "${profile:-}" ]]; then version=$(jq -r '.source.platformVersion' <<<"$profile"); fi
    history_production_ready "$version"
}
history_execution_mode() { printf production; }
