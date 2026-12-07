#!/usr/bin/env bash
source "$script_directory/lib/secrets.sh"
source "$script_directory/lib/history-git.sh"
source "$script_directory/lib/history-source.sh"

history_cleanup() {
    local root
    secret_runtime_close
    for root in "${history_version_root:-}" "${history_root:-${scratch:-}}"; do
        if [[ -n "$root" && "$root" == "${profile_dir:-}"/.history.* && -d "$root" && ! -L "$root" ]]; then
            find "$root" -xdev -depth -delete || true
        fi
    done
    return 0
}

# Called only while holding the same profile lock as probes, trials and workers,
# before creating their own files. Each name matches a service mktemp template.
profile_cleanup_staging() {
    local directory=$1 previous
    (
        cd -- "$directory" || exit 1
        for previous in .history.* .access.*; do
            [[ -d "$previous" && ! -L "$previous" && "$previous" =~ ^\.(history|access)\.[A-Za-z0-9]{8}$ ]] || continue
            find "$previous" -xdev -depth -delete || exit 1
        done
        for previous in .history-result.* secrets/.source.*; do
            [[ "$previous" != secrets/* || ! -L secrets ]] || continue
            [[ -f "$previous" && ! -L "$previous" && "$previous" =~ ^(\.history-result|secrets/\.source)\.[A-Za-z0-9]{8}$ ]] || continue
            rm -f -- "$previous" || exit 1
        done
    ) || fail STORAGE_ERROR
}

# Rotate a complete pre-upgrade cache even if this profile has no schedule.
# Busy profiles perform the same rotation in their worker after publication.
history_maintain_cache() (
    local_sha=$(jq -r 'select(.lastPublishedSha==.lastExportedSha) | .lastPublishedSha // empty' <<<"$state")
    profile_dir="$store_root/profiles/$id"
    git_dir="$profile_dir/git"
    if [[ -z "$local_sha" || $(history_git config --get projz.cacheBoundary || true) == "$local_sha" ]]; then
        # A kill immediately after the swap may leave the retired cache in staging.
        compgen -G "$profile_dir/.history.*" >/dev/null || return 0
    fi
    mkdir -p "$store_root/locks" || return 1
    exec {cache_lock}>"$store_root/locks/profile-$id.lock"
    flock -n "$cache_lock" || return 0
    profile_cleanup_staging "$profile_dir"
    [[ -n "$local_sha" && $(history_git rev-parse --verify refs/heads/projz-history 2>/dev/null) == "$local_sha" ]] || return 0
    scratch=$(mktemp -d "$profile_dir/.history.XXXXXXXX") || return 1
    trap history_cleanup EXIT
    directory=$(jq -er .history.directory <<<"$state") || return 1
    remote=$(jq -er .target.remote <<<"$profile") || return 1
    history_compact_confirmed
)

history_workspace() {
    secret_runtime_open
    profile_dir="$store_root/profiles/$id"
    git_dir="$profile_dir/git"
    # SSH's sudo helper can inherit the operator's private home as cwd.
    cd -- "$profile_dir"
    scratch=$(mktemp -d "$profile_dir/.history.XXXXXXXX")
    history_root=$scratch
    history_git_setup
}

history_plan() {
    local mode=$1 requested=$2 expected=$3 raw='' method='' match='' version_path marker_sha origin_sha earliest
    history_remote_head || fail "$git_error"
    if [[ "$mode" != resume && "$mode" != append ]]; then
        [[ -z "$remote_sha" ]] || fail GIT_BRANCH_EXISTS
        if [[ "$mode" == partial ]]; then
            jq -e --argjson n "$requested" 'any(.[]; .version==$n)' "$scratch/ordered.json" >/dev/null || fail SOURCE_VERSION_MISSING
            first_version=$requested
        else
            earliest=$(jq '.[0].version // 1' "$scratch/ordered.json")
            if ((earliest > 1)); then fail SOURCE_GAP false "1-$((earliest - 1))"; fi
            first_version=1
        fi
        baseline_version=0
        baseline_sha=
        method=$mode
    else
        [[ -n "$remote_sha" ]] || fail GIT_BRANCH_MISSING
        baseline_sha=$remote_sha
        [[ -z "$expected" || "$baseline_sha" == "$expected" ]] || fail GIT_BRANCH_CHANGED
        history_remote_fetch "$baseline_sha"
        baseline_version=$requested
        version_path=$(history_legacy_marker "$baseline_sha") || fail BASELINE_MISMATCH
        origin_sha=$(history_git rev-parse --verify "$baseline_sha:.projz/origin.json" 2>/dev/null || true)
        if [[ -n "$origin_sha" ]]; then
            raw=$(history_read_small_blob "$origin_sha") || fail BASELINE_MISMATCH
            jq -e --arg source "$source_id" --arg dir "$directory" --arg anchor "$source_anchor" \
                '.format=="projz-origin-v1" and .sourceId==$source and .directory==$dir and .sourceAnchor==$anchor' <<<"$raw" >/dev/null || fail BASELINE_MISMATCH
            match=$(jq -er '.version | select(type=="number" and floor==. and .>=1 and .<=2147483647)' <<<"$raw") || fail BASELINE_MISMATCH
            method=projz
        elif [[ -n "$version_path" ]]; then
            marker_sha=$(history_git rev-parse --verify "$baseline_sha:$version_path")
            match=$(history_read_small_blob "$marker_sha" | tr -d '\r\n' | sed -nE 's|^([^<]*<\?xml[^>]*>[[:space:]]*)?<VERSION>[[:space:]]*([1-9][0-9]{0,9})[[:space:]]*</VERSION>[[:space:]]*$|\2|p') || fail BASELINE_MISMATCH
            [[ -n "$match" && "$match" -le 2147483647 ]] || fail BASELINE_MISMATCH
            method=gitsyncVersion
        else
            [[ "$requested" != 0 ]] || fail BASELINE_VERSION_REQUIRED
            method=verifiedSnapshot
        fi
        if [[ "$mode" == append ]]; then
            # The tip is a Git parent; the operator makes no claim that its
            # files match the source snapshot immediately before first_version.
            [[ -z "$match" || "$requested" -gt "$match" ]] || fail SOURCE_ALREADY_PUBLISHED
            [[ "$directory" == . || $(history_git cat-file -t "$baseline_sha:$directory" 2>/dev/null) == tree ]] || fail GIT_DIRECTORY_MISSING
            jq -e --argjson n "$requested" 'any(.[]; .version==$n)' "$scratch/ordered.json" >/dev/null || fail SOURCE_VERSION_MISSING
            method=selectedVersion
            first_version=$requested
            baseline_version=0
        else
            [[ -z "$match" || "$requested" == 0 || "$requested" == "$match" ]] || fail BASELINE_MISMATCH
            baseline_version=${match:-$requested}
            history_verify_existing_snapshot
            first_version=$((baseline_version + 1))
        fi
        history_remote_head || fail "$git_error"
        [[ "$remote_sha" == "$baseline_sha" ]] || fail GIT_BRANCH_CHANGED
    fi
    plan=$(jq -cn --arg mode "$mode" --arg dir "$directory" --argjson first "$first_version" \
        --argjson baseline "$baseline_version" --arg sha "$baseline_sha" --arg method "$method" --arg anchor "$source_anchor" \
        '{mode:$mode,directory:$dir,firstVersion:$first,baselineVersion:$baseline,
          baselineSha:(if $sha=="" then null else $sha end),method:$method,sourceAnchor:$anchor}')
}

history_verify_existing_snapshot() {
    local count changed parent_origin
    jq -e --argjson n "$baseline_version" 'any(.[]; .version==$n)' "$scratch/ordered.json" >/dev/null || fail SOURCE_VERSION_MISSING
    # A merge or a change outside the selected
    # configuration tree is not evidence of the last export.
    count=$(history_git rev-list --parents -n 1 "$baseline_sha" | awk '{print NF}')
    [[ "$count" -le 2 ]] || fail BASELINE_MISMATCH
    if [[ "$count" == 2 && "$method" == projz ]]; then
        parent_origin=$(history_git rev-parse --verify "$baseline_sha^:.projz/origin.json" 2>/dev/null || true)
        [[ "$origin_sha" != "$parent_origin" ]] || fail BASELINE_MISMATCH
    fi
    if [[ "$count" == 2 && "$directory" != . ]]; then
        history_git diff-tree --no-commit-id -r --name-only -z "$baseline_sha^" "$baseline_sha" >"$scratch/tip-paths"
        # A metadata-free exporter can have made an empty commit.
        while IFS= read -r -d '' changed; do
            [[ "$changed" == "$directory/"* || "$changed" == "$version_path" ||
                ( "$method" == projz && "$changed" == .projz/origin.json ) ]] || fail BASELINE_MISMATCH
        done <"$scratch/tip-paths"
    fi
    history_source_snapshot "$baseline_version" "$scratch/probe"
    history_git_snapshot_tree "$scratch/probe"
    history_baseline_matches "$baseline_sha" || fail BASELINE_MISMATCH
    if [[ "$method" == projz ]]; then
        [[ $(jq -r '.snapshotTree' <<<"$raw") == "$snapshot_tree" ]] || fail BASELINE_MISMATCH
    elif [[ "$method" == verifiedSnapshot ]]; then
        history_disambiguate_baseline
    fi
}

history_disambiguate_baseline() {
    local expected_tree=$snapshot_tree n same=false row source_comment git_comment formatted_comment epoch
    for n in "$((baseline_version - 1))" "$((baseline_version + 1))"; do
        if ! jq -e --argjson n "$n" 'any(.[]; .version==$n)' "$scratch/ordered.json" >/dev/null; then continue; fi
        history_source_snapshot "$n" "$scratch/probe-$n"
        history_git_snapshot_tree "$scratch/probe-$n"
        if [[ "$snapshot_tree" == "$expected_tree" ]]; then same=true; break; fi
    done
    snapshot_tree=$expected_tree
    [[ "$same" == true ]] || return 0
    row=$(jq -c --argjson n "$baseline_version" '.[] | select(.version==$n)' "$scratch/ordered.json")
    source_comment=$(jq -r '.comment' <<<"$row")
    formatted_comment=$(history_commit_message "$row")
    git_comment=$(history_git show -s --format=%B "$baseline_sha")
    time_zone=$(jq -r '.timeZone' <<<"$profile")
    history_timestamp "$(jq -r '.timestamp' <<<"$row")"
    epoch=${author_date%% *}
    [[ "$epoch" == "$(history_git show -s --format=%at "$baseline_sha")" ]] || fail BASELINE_AMBIGUOUS
    [[ "$git_comment" == "$source_comment" || "$git_comment" == "$formatted_comment" ||
       "$git_comment" == "Версия $baseline_version. $source_comment" ]] || fail BASELINE_AMBIGUOUS
    # Do not use identical metadata to distinguish identical neighbouring versions.
    jq -e --argjson n "$n" --argjson row "$row" 'any(.[]; .version==$n and (.comment!=$row.comment or .timestamp!=$row.timestamp))' \
        "$scratch/ordered.json" >/dev/null || fail BASELINE_AMBIGUOUS
}

history_read_small_blob() {
    local size
    [[ $(history_git cat-file -t "$1") == blob ]] || return 1
    size=$(history_git cat-file -s "$1")
    [[ "$size" -le 16384 ]] || return 1
    history_git cat-file blob "$1"
}

history_legacy_marker() {
    local sha=$1 first candidate found=
    [[ "$directory" == . ]] && first=VERSION || first="$directory/VERSION"
    for candidate in "$first" VERSION; do
        if [[ "$candidate" != "$found" ]] && history_git cat-file -e "$sha:$candidate" 2>/dev/null; then
            [[ -z "$found" ]] || return 1
            found=$candidate
        fi
    done
    printf '%s' "$found"
}

history_baseline_matches() {
    local baseline=$1 actual
    export GIT_INDEX_FILE="$scratch/legacy.index"
    if [[ "$directory" != . ]]; then
        [[ $(history_git cat-file -t "$baseline:$directory" 2>/dev/null) == tree ]] || return 1
        history_git read-tree --reset "$baseline:$directory"
    else
        history_git read-tree --reset "$baseline"
    fi
    history_git_filter_snapshot
    actual=$(history_git write-tree)
    unset GIT_INDEX_FILE
    [[ "$actual" == "$snapshot_tree" ]]
}

history_author() {
    local row=$1 login entry
    login=$(jq -r '.author' <<<"$row")
    entry=$(jq -c --arg who "$login" '.historyAuthors[$who] // null' <<<"$state")
    if [[ "$entry" == null ]]; then entry=$(jq -c --arg who "$login" '.[$who] // null' "$scratch/source-authors.json"); fi
    author_name=$(jq -r '.name // ""' <<<"$entry")
    author_email=$(jq -r '.email // ""' <<<"$entry")
    [[ -n "$author_name" ]] || author_name=$login
    [[ "$author_name" != *['<>'[:cntrl:]]* && "$author_name" == *[![:space:]]* ]] || fail SOURCE_AUTHOR
    if [[ -z "$author_email" ]]; then
        author_email="1c-$(printf %s "$source_id/$login" | sha256sum | cut -c1-24)@authors.invalid"
        technical_author=true
    else
        [[ "$author_email" =~ ^[A-Za-z0-9.!#$%+_~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || fail SOURCE_AUTHOR
        technical_author=false
    fi
    history_timestamp "$(jq -r '.timestamp' <<<"$row")"
}

history_timestamp() {
    local raw=$1 epoch offset round_trip
    if [[ "$raw" =~ (Z|[+-][0-9]{2}:[0-9]{2})$ ]]; then
        epoch=$(date -d "$raw" +%s) || fail SOURCE_TIME
        offset=${BASH_REMATCH[1]}
        [[ "$offset" != Z ]] || offset=+0000
        offset=${offset/:/}
    else
        epoch=$(TZ="$time_zone" date -d "$raw" +%s) || fail SOURCE_TIME
        round_trip=$(TZ="$time_zone" date -d "@$epoch" +%Y-%m-%dT%H:%M:%S) || fail SOURCE_TIME
        [[ "$raw" == "$round_trip" ]] || fail SOURCE_TIME
        offset=$(TZ="$time_zone" date -d "@$epoch" +%z) || fail SOURCE_TIME
    fi
    [[ "$epoch" =~ ^[0-9]+$ && "$offset" =~ ^[+-][0-9]{4}$ ]] || fail SOURCE_TIME
    author_date="$epoch $offset"
}

history_commit_message() {
    jq -j '
        .comment as $comment | "Версия \(.version)." +
        (if $comment == "" then "" else
            (if $comment | test("^[\\r\\n]") then "" else " " end) +
            ($comment | sub("^(?<first>[^\\r\\n]*)(?<eol>\\r?\\n)(?=[^\\r\\n])"; "\(.first)\(.eol)\(.eol)"))
        end)
    ' <<<"$1"
}

history_commit() {
    local row=$1 provenance tree commit credit old_version=''
    history_author "$row"
    if [[ -n "$baseline_sha" ]]; then old_version=$(history_legacy_marker "$local_sha") || fail GIT_HISTORY; fi
    history_git_overlay "$old_version"
    provenance=$(jq -c --arg source "$source_id" --arg anchor "$source_anchor" --arg dir "$directory" \
        --arg tree "$snapshot_tree" --arg timezone "$time_zone" --arg gitDate "$author_date" --argjson technical "$technical_author" \
        '{format:"projz-origin-v1",sourceId:$source,sourceAnchor:$anchor,directory:$dir,snapshotTree:$tree,
          version,author,timestamp,timeZone:$timezone,gitDate:$gitDate,technicalAuthor:$technical}' <<<"$row" | history_git hash-object -w --stdin)
    history_git update-index --add --cacheinfo "100644,$provenance,.projz/origin.json"
    tree=$(history_git write-tree)
    unset GIT_INDEX_FILE
    if [[ -n "$bot_email" ]]; then
        credit=$author_email
        if [[ "$technical_author" == true ]]; then credit=$author_name; fi
        commit=$(history_commit_message "$row" |
            /usr/bin/python3 -I -B "$script_directory/lib/history-bot.py" new "$bot_email" "$tree" "$local_sha" "$author_date" "$version" "$credit" |
            history_git hash-object -w -t commit --stdin) || fail GIT_HISTORY
    else
        commit=$({
            printf 'tree %s\n' "$tree"
            if [[ -n "$local_sha" ]]; then printf 'parent %s\n' "$local_sha"; fi
            printf 'author %s <%s> %s\ncommitter ProjZ Sync <sync@projz.invalid> %s\n\n' "$author_name" "$author_email" "$author_date" "$author_date"
            history_commit_message "$row"
        } | history_git hash-object -w -t commit --stdin)
    fi
    sync -f "$git_dir"
    history_git -c core.fsync=all update-ref "$local_ref" "$commit" "${local_sha:-$empty_sha}" || fail GIT_HISTORY
    sync -f "$git_dir"
    local_sha=$commit
    local_version=$version
    history_save_progress exported "$version" "$commit"
    if [[ "$technical_author" == true && -z "$bot_email" ]]; then
        history_save_progress author "$version" "$commit"
    fi
}

history_save_progress() {
    local phase=$1 n=$2 sha=$3
    store_open "$store_root"; store_load_profile "$id"
    case "$phase" in
        plan)
            state=$(jq -c --argjson plan "$plan" '.history=$plan' <<<"$state")
            ;;
        exported)
            state=$(jq -c --argjson n "$n" --arg sha "$sha" '.lastExportedVersion=$n|.lastExportedSha=$sha|.status="awaitingPublication"' <<<"$state")
            store_append_log VERSION_EXPORTED "Версия $n добавлена в локальный Git." "${op_id:-}"
            ;;
        published)
            state=$(jq -c --argjson n "$n" --arg sha "$sha" '.lastPublishedVersion=$n|.lastPublishedSha=$sha|.status="published"' <<<"$state")
            store_append_log GIT_CONFIRMED "Отправка в Git подтверждена до версии $n включительно." "${op_id:-}"
            ;;
        readme)
            state=$(jq -c --argjson n "$n" --arg sha "$sha" '.lastPublishedVersion=$n | .lastExportedSha=$sha | .lastPublishedSha=$sha | .status="published"' <<<"$state")
            store_append_log GIT_README "Учтены ручные изменения README в Git. Последняя опубликованная версия 1С — $n." "${op_id:-}"
            ;;
        bot)
            state=$(jq -c --arg sha "$sha" '.lastExportedSha=$sha' <<<"$state")
            store_append_log BOT_ATTRIBUTION "Для ожидающих отправки версий по $n включительно подготовлены коммиты от бота." "${op_id:-}"
            ;;
        author)
            store_append_log AUTHOR_FALLBACK "Для автора версии $n использован технический email." "${op_id:-}"
            ;;
    esac
    store_write_revision "$id"; store_flush; store_close
}

history_recover_tip() {
    local saved_tip parent origin blob next snapshot_tree previous_tip
    saved_tip=$(jq -r '.lastExportedSha // empty' <<<"$state")
    local_version=$(jq -r '.lastExportedVersion' <<<"$state")
    local_sha=$(history_git rev-parse --verify "$local_ref" 2>/dev/null || true)
    previous_tip=$(history_git rev-parse --verify "$bot_recovery_ref" 2>/dev/null || true)
    if [[ -n "$previous_tip" ]]; then
        [[ -n "$local_sha" && ( "$saved_tip" == "$previous_tip" || "$saved_tip" == "$local_sha" ) ]] || fail GIT_HISTORY
        if [[ "$saved_tip" != "$local_sha" ]]; then history_save_progress bot "$local_version" "$local_sha"; fi
        history_git -c core.fsync=all update-ref -d "$bot_recovery_ref" "$previous_tip"
        return
    fi
    if [[ -z "$local_sha" && -n "$baseline_sha" && "$saved_tip" == "$baseline_sha" ]]; then
        if ! history_git cat-file -e "$baseline_sha^{commit}" 2>/dev/null; then history_remote_fetch "$baseline_sha"; fi
        history_git -c core.fsync=all update-ref "$local_ref" "$baseline_sha" "$empty_sha"
        local_sha=$baseline_sha
    fi
    [[ "$local_sha" != "$saved_tip" ]] || return 0
    [[ -n "$local_sha" ]] || fail GIT_HISTORY
    if [[ -n "$saved_tip" && "$saved_tip" == "$(jq -r '.lastPublishedSha // empty' <<<"$state")" ]] &&
        history_readme_advance "$local_sha" "$saved_tip"; then
        history_git -c core.fsync=all update-ref "$local_ref" "$saved_tip" "$local_sha" || fail GIT_HISTORY
        local_sha=$saved_tip
        return
    fi
    parent=$(history_git rev-list --parents -n 1 "$local_sha")
    [[ "$parent" == "$local_sha${saved_tip:+ $saved_tip}" ]] || fail GIT_HISTORY
    next=$((local_version + 1))
    if ((local_version == 0)); then next=$first_version; fi
    blob=$(history_git rev-parse --verify "$local_sha:.projz/origin.json" 2>/dev/null) || fail GIT_HISTORY
    origin=$(history_read_small_blob "$blob") || fail GIT_HISTORY
    jq -e --arg src "$source_id" --arg anchor "$source_anchor" --arg directory "$directory" --argjson n "$next" \
        '.format=="projz-origin-v1" and .sourceId==$src and .sourceAnchor==$anchor and .directory==$directory and .version==$n' <<<"$origin" >/dev/null || fail GIT_HISTORY
    snapshot_tree=$(jq -er '.snapshotTree | select(test("^[0-9a-f]{40}$"))' <<<"$origin")
    history_baseline_matches "$local_sha" || fail GIT_HISTORY
    local_version=$next
    history_save_progress exported "$local_version" "$local_sha"
}

history_run() {
    local start upper total versions_file gap outcome=noChanges bot_email bot_recovery_ref=refs/projz/before-bot-publication
    bot_email=$(jq -r '.target.botEmail // empty' <<<"$profile")
    history_workspace
    directory=$(jq -r '.history.directory // "source"' <<<"$state")
    if [[ $(jq -r '.history.mode // empty' <<<"$state") == '' ]]; then
        history_source_prepare
        history_plan full 0 ''
        # An empty source has no identity anchor to pin yet.
        if [[ $(jq length "$scratch/ordered.json") == 0 ]]; then printf 'noChanges\n'; return; fi
        history_save_progress plan 0 ''
    fi
    source_id=$(jq -r '.source.identity' <<<"$profile")
    source_anchor=$(jq -r '.history.sourceAnchor' <<<"$state")
    first_version=$(jq -r '.history.firstVersion' <<<"$state")
    baseline_sha=$(jq -r '.history.baselineSha // empty' <<<"$state")
    time_zone=$(jq -r '.timeZone' <<<"$profile")
    history_recover_tip
    # Complete any saved batch before preparing another commit.
    if [[ -n "$local_sha" && "$local_sha" != "$(jq -r '.lastPublishedSha // empty' <<<"$state")" ]]; then outcome=published; fi
    history_git_publish prepare-pending
    if [[ ! -f "$scratch/ordered.json" ]]; then history_source_prepare; fi
    if [[ -n "$source_anchor" && -z $(jq -r '.history.sourceAnchor // empty' <<<"$state") ]]; then
        plan=$(jq -c --arg anchor "$source_anchor" '.history | .sourceAnchor=$anchor' <<<"$state")
        history_save_progress plan 0 ''
    fi
    upper=$(jq '.[-1].version // 0' "$scratch/ordered.json")
    if ((local_version > upper)); then fail SOURCE_ID_CHANGED; fi
    start=$((local_version + 1))
    if ((start < first_version)); then start=$first_version; fi
    if ((upper >= start)); then
        versions_file="$scratch/range.json"
        jq -c --argjson start "$start" '[.[]|select(.version>=$start)]' "$scratch/ordered.json" >"$versions_file"
        total=$(jq length "$versions_file")
        if ((total != upper - start + 1)); then
            gap=$(jq -r --argjson start "$start" '
                reduce .[].version as $version ({next:$start,gap:null};
                    if .gap!=null then .
                    elif .next<$version then .gap="\(.next)-\($version-1)"
                    else .next=($version+1) end) | .gap' "$versions_file")
            fail SOURCE_GAP false "$gap"
        fi
        jq -r '.[] | "\(.version)\t\(tojson)"' "$versions_file" >"$scratch/versions.tsv"
        history_export_batches <"$scratch/versions.tsv"
        outcome=published
    fi
    printf '%s\n' "$outcome"
}

history_export_batches() {
    local row in_batch=0
    while IFS=$'\t' read -r version row; do
        history_source_snapshot "$version" "$scratch/snapshot-$version"
        history_git_snapshot_tree "$scratch/snapshot-$version"
        history_commit "$row"
        find "$scratch/snapshot-$version" -depth -delete
        in_batch=$((in_batch + 1))
        if ((in_batch == history_batch_size || version == upper)); then
            history_git_publish
            in_batch=0
        fi
    done
}
