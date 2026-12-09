#!/usr/bin/env bash
history_batch_size=10

history_git() {
    git -C "$git_dir" -c core.hooksPath=/dev/null -c gc.auto=0 -c protocol.allow=never \
        -c protocol.https.allow=always -c protocol.ssh.allow=always -c http.followRedirects=false \
        -c credential.helper= "$@"
}

history_git_setup() {
    remote=$(jq -r '.target.remote' <<<"$profile")
    remote_ref="refs/heads/$(jq -r '.target.branch' <<<"$profile")"
    local_ref=refs/heads/projz-history
    empty_sha=0000000000000000000000000000000000000000
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
    export GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ASKPASS=/bin/false
    unset GIT_SSL_NO_VERIFY GIT_SSL_CAINFO GIT_SSH GIT_SSH_COMMAND GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS PROJZ_GIT_CREDENTIAL
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    "${1:-history_git_credentials}"
    [[ $(history_git rev-parse --show-object-format) == sha1 ]] || fail GIT_HISTORY
}

history_git_credentials() {
    history_git_stored_credentials
}

history_git_stored_credentials() {
    secret_git || fail GIT_ACCESS_REQUIRED
    if [[ "$remote" == https://* ]]; then
        secret_private_file "$git_credentials_dir/auth.json.cred" || fail GIT_ACCESS_REQUIRED
        export PROJZ_GIT_CREDENTIAL="$secret_ram/git-auth.json"
        secret_transform decrypt "$git_credential_ref" https <"$git_credentials_dir/auth.json.cred" >"$PROJZ_GIT_CREDENTIAL" || fail CREDENTIAL_STORE_ERROR
        if secret_private_file "$git_credentials_dir/ca.pem"; then export GIT_SSL_CAINFO="$git_credentials_dir/ca.pem"; fi
    else
        secret_private_file "$git_credentials_dir/key.cred" && secret_private_file "$git_credentials_dir/known_hosts" || fail GIT_ACCESS_REQUIRED
        export PROJZ_GIT_KEY="$secret_ram/git-key" PROJZ_GIT_HOSTS="$git_credentials_dir/known_hosts"
        secret_transform decrypt "$git_credential_ref" ssh <"$git_credentials_dir/key.cred" >"$PROJZ_GIT_KEY" || fail CREDENTIAL_STORE_ERROR
        export GIT_SSH="$script_directory/lib/git-ssh.sh" GIT_SSH_VARIANT=ssh
    fi
}

history_git_push_policy() {
    # Feed only fixed reason codes to the journal. Hook output can contain
    # repository URLs, addresses, source excerpts or credential values.
    awk '/^remote:/ {
        line=tolower($0)
        sub(/^remote:[[:space:]]*(gitlab:[[:space:]]*)?/, "", line)
        if (line ~ /^(a default branch .*does not yet exist|you cannot push the initial commit because the default branch)/) {print "GIT_INITIAL_BRANCH"; exit}
        if (line ~ /^you (are not allowed to (push .*to|create) protected branches|can only create protected branches)/) {print "GIT_PROTECTED_BRANCH"; exit}
        if (line ~ /you can only push commits if the committer email|^you can only push commits that were committed with one of your own verified emails|^committer.s email .*does not match|^committer email .*not verified/) {print "GIT_COMMITTER_EMAIL"; exit}
        if (line ~ /^(error: author email in commit does not match with gitlab account email|author.s email .*does not match|author .*is not a member of team|author email .*not verified)/) {print "GIT_AUTHOR_EMAIL"; exit}
        if (line ~ /^(commit(s)? must be signed|commit .*does not have a .*signature|unsigned commits are not allowed)/) {print "GIT_SIGNATURE_REQUIRED"; exit}
        if (line ~ /^commit message .*does not (match|follow)/) {print "GIT_COMMIT_MESSAGE"; exit}
        if (line ~ /^(file .*is larger than|you are attempting to check in .*exceed|maximum file size .*exceeded)/) {print "GIT_FILE_SIZE"; exit}
        if (line ~ /^you are not allowed to (push code|upload code) to this project/) {print "GIT_PROJECT_WRITE"; exit}
    }' "$scratch/git.err"
}

history_git_error() {
    local code=$1 action=${2:-} reason
    if [[ "$action" == push ]]; then
        reason=$(history_git_push_policy)
        if [[ -n "$reason" ]]; then printf '%s' "$reason"; return; fi
        if [[ "$code" == 124 ]]; then
            printf GIT_PUSH_TIMEOUT; return
        elif grep -Eiq '(HTTP(/[0-9.]+)?[[:space:]]+|returned error: )413([^0-9]|$)' "$scratch/git.err"; then
            printf GIT_PUSH_SIZE; return
        elif grep -Eiq '(HTTP(/[0-9.]+)?[[:space:]]+|returned error: )50[234]([^0-9]|$)' "$scratch/git.err"; then
            printf GIT_PUSH_GATEWAY; return
        elif grep -Eiq 'operation too slow' "$scratch/git.err"; then
            printf GIT_PUSH_STALLED; return
        fi
    fi
    if grep -Eiq 'Authentication failed|Permission denied \(publickey|HTTP.*(401|403)|error: (401|403)|requested URL returned error: (401|403)|could not read (Username|Password)' "$scratch/git.err"; then
        printf GIT_AUTH
    elif grep -Eiq 'certificate|host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' "$scratch/git.err"; then
        printf GIT_TRUST
    elif grep -Eiq 'stale|non-fast-forward|fetch first|PROJZ_REMOTE_CHANGED' "$scratch/git.err" ||
         grep -Eiq '\[rejected\].*\((stale info|non-fast-forward|fetch first)\)' "$scratch/git.out"; then
        printf GIT_BRANCH_CHANGED
    elif grep -Eiq '\[remote rejected\].*\(pre-receive hook declined\)' "$scratch/git.out"; then
        printf GIT_HOOK_DECLINED
    elif grep -Eiq 'protected branch|pre-receive hook declined|remote rejected|receive-pack not permitted' "$scratch/git.err" "$scratch/git.out"; then
        printf GIT_WRITE_DENIED
    elif [[ "$code" == 124 ]] || grep -Eiq 'Failed to connect|timed out|Could not resolve|unexpected disconnect|Empty reply|RPC failed|connection (closed|reset|refused)|HTTP.*50[234]|error: 50[234]' "$scratch/git.err"; then
        printf GIT_UNAVAILABLE
    else
        printf GIT_FAILED
    fi
}

history_git_network() {
    local attempt code deadline=50s low_speed_seconds=30
    # Sending a batch includes local pack compression and remote hook processing.
    if [[ "$1" == push ]]; then
        deadline=30m
        low_speed_seconds=300
    fi
    for attempt in 1 2 3; do
        if timeout --kill-after=5s "$deadline" git -C "$git_dir" -c core.hooksPath="$script_directory/hooks" -c gc.auto=0 \
            -c protocol.allow=never -c protocol.https.allow=always -c protocol.ssh.allow=always -c http.followRedirects=false \
            -c credential.helper= -c "credential.helper=$script_directory/lib/git-credential.sh" \
            -c http.lowSpeedLimit=1 -c http.lowSpeedTime="$low_speed_seconds" \
            "$@" >"$scratch/git.out" 2>"$scratch/git.err"; then
            git_error=
            return 0
        else
            code=$?
        fi
        git_error=$(history_git_error "$code" "$1")
        [[ "$git_error" == GIT_UNAVAILABLE && "$attempt" != 3 && "$1" != push ]] || return 1
        sleep "$attempt"
    done
}

history_remote_head() {
    local sha ref extra
    history_git_network ls-remote --refs -- "$remote" "$remote_ref" || return 1
    remote_sha=
    if [[ -s "$scratch/git.out" ]]; then
        IFS=$'\t' read -r sha ref extra <"$scratch/git.out"
        [[ "$sha" =~ ^[0-9a-f]{40}$ && "$ref" == "$remote_ref" && -z "$extra" && $(wc -l <"$scratch/git.out") == 1 ]] || fail GIT_HISTORY
        remote_sha=$sha
    fi
}

history_remote_fetch() {
    history_git_network fetch --depth=2 --no-tags --no-write-fetch-head -- "$remote" "$remote_ref" || fail "$git_error"
    history_remote_head || fail "$git_error"
    [[ "$remote_sha" == "$1" ]] || fail GIT_BRANCH_CHANGED
    [[ $(history_git cat-file -t "$remote_sha") == commit ]] || fail GIT_HISTORY
}

history_readme_advance() {
    local previous=$1 tip=$2 commit parent extra path
    [[ -n "$previous" && -n "$tip" && "$previous" != "$tip" && "$directory" != . ]] || return 1
    history_git merge-base --is-ancestor "$previous" "$tip" || return 1
    history_git rev-list --reverse --parents "$previous..$tip" >"$scratch/readme-commits" || return 1
    while read -r commit parent extra; do
        [[ "$parent" == "$previous" && -z "$extra" ]] || return 1
        history_git diff-tree --no-commit-id --no-renames --ignore-submodules=none -r -t --name-only -z "$parent" "$commit" >"$scratch/readme-paths" || return 1
        [[ -s "$scratch/readme-paths" ]] || return 1
        while IFS= read -r -d '' path; do
            case "${path,,}" in readme|readme.md) ;; *) return 1;; esac
            [[ "$directory" != "$path" && "$directory" != "$path/"* ]] || return 1
        done <"$scratch/readme-paths"
        previous=$commit
    done <"$scratch/readme-commits"
    [[ "$previous" == "$tip" ]]
}

history_git_snapshot_tree() {
    local from=$1 path hash
    # Hash literal bytes in one git call. Path lists may contain spaces or
    # Cyrillic, but never controls, .git components, or special files.
    if [[ -n $(find "$from" -mindepth 1 ! -type f ! -type d -print -quit) ]]; then fail SOURCE_EXPORT; fi
    : >"$scratch/paths"
    : >"$scratch/relative"
    while IFS= read -r -d '' path; do
        path=${path#"$from/"}
        [[ "$path" != *[[:cntrl:]]* && "/${path,,}/" != */.git/* &&
            "${path%%/*}" != .projz && "${path%%/*}" != VERSION && "${path%%/*}" != AUTHORS ]] || fail SOURCE_EXPORT
        printf '%s\n' "$path" >>"$scratch/relative"
        printf '%s/%s\n' "$from" "$path" >>"$scratch/paths"
    done < <(find "$from" -type f -print0 | sort -z)
    history_git hash-object -w --no-filters --stdin-paths <"$scratch/paths" >"$scratch/hashes"
    export GIT_INDEX_FILE="$scratch/snapshot.index"
    history_git read-tree --empty
    : >"$scratch/index-info"
    while IFS= read -r path && IFS= read -r hash <&3; do
        printf '100644 %s\t%s\0' "$hash" "$path" >>"$scratch/index-info"
    done <"$scratch/relative" 3<"$scratch/hashes"
    history_git update-index -z --index-info <"$scratch/index-info"
    snapshot_tree=$(history_git write-tree)
    unset GIT_INDEX_FILE
}

history_git_writable_tree() {
    export GIT_INDEX_FILE="$scratch/commit.index"
    if [[ -n "$local_sha" ]]; then history_git read-tree --reset "$local_sha"; else history_git read-tree --empty; fi
}

history_git_filter_snapshot() {
    # Called with the index containing only the selected configuration tree.
    history_git update-index --force-remove -- VERSION AUTHORS
    if [[ "$directory" == . ]]; then
        history_git update-index --force-remove -- .projz/origin.json
    fi
}

history_git_overlay() {
    local old_version=$1 blob
    history_git_writable_tree
    if [[ "$directory" == . ]]; then
        history_git ls-files -z -- . ':!VERSION' ':!AUTHORS' ':!.projz/origin.json' | history_git update-index --force-remove -z --stdin
        history_git ls-tree -rz "$snapshot_tree" | history_git update-index -z --index-info
    else
        history_git ls-files -z -- "$directory/" ":!$directory/VERSION" ":!$directory/AUTHORS" | history_git update-index --force-remove -z --stdin
        history_git ls-tree -rz --full-tree "$snapshot_tree" | sed -z "s|\t|\t$directory/|" | history_git update-index -z --index-info
    fi
    if [[ -n "$old_version" ]]; then
        blob=$(printf '<?xml version="1.0" encoding="UTF-8"?>\n<VERSION>%s</VERSION>\n' "$version" | history_git hash-object -w --stdin)
        history_git update-index --add --cacheinfo "100644,$blob,$old_version"
    fi
}

history_prepare_bot_queue() {
    local published=$1 prepared
    prepared=$(jq -c --arg src "$source_id" '{source:$src,anchor:.history.sourceAnchor,directory:.history.directory,
            firstVersion:.history.firstVersion,exportedVersion:.lastExportedVersion,publishedVersion:.lastPublishedVersion,
            authors:(.historyAuthors // {})}' <<<"$state" |
        /usr/bin/python3 -I -B "$script_directory/lib/history-bot.py" pending "$git_dir" "$bot_email" "$published" "$local_sha") || fail GIT_HISTORY
    [[ "$prepared" =~ ^[a-f0-9]{40}$ ]] || fail GIT_HISTORY
    [[ "$prepared" != "$local_sha" ]] || return 0
    sync -f "$git_dir"
    # Commit both refs together so recovery can finish a missing JSON checkpoint.
    printf 'create %s %s\nupdate %s %s %s\n' "$bot_recovery_ref" "$local_sha" "$local_ref" "$prepared" "$local_sha" |
        history_git -c core.fsync=all update-ref --stdin || fail GIT_HISTORY
    sync -f "$git_dir"
    history_save_progress bot "$local_version" "$prepared"
    history_git -c core.fsync=all update-ref -d "$bot_recovery_ref" "$local_sha"
    local_sha=$prepared
}

history_import_readme() (
    local cursor=$1 expected=$2 work parents cache=$git_dir pack depth=--depth=1
    [[ -n "$expected" && "$directory" != . ]] || return 1
    git_dir="$scratch/readme-proof"
    git init -q --initial-branch=export "$git_dir" || return 1
    printf '%s\n' "$cache/.git/objects" >"$git_dir/.git/objects/info/alternates" || return 1
    printf '%s\n' "$expected" >"$git_dir/.git/shallow" || return 1
    work=$(mktemp -d "$scratch/readme.XXXXXXXX") || return 1
    git init -q --initial-branch=export "$work" || return 1
    while [[ "$cursor" != "$expected" ]]; do
        ( git_dir=$work; history_git_network fetch "$depth" --no-tags --no-write-fetch-head -- "$remote" "$remote_ref:refs/heads/readme-check" ) || return 1
        [[ $(git -C "$work" rev-parse refs/heads/readme-check) == "$1" ]] || return 1
        parents=$(git -C "$work" cat-file commit "$cursor" | sed -n '1,/^$/{s/^parent //p;}') || return 1
        [[ "$parents" =~ ^[0-9a-f]{40}$ ]] || return 1
        /usr/bin/python3 -I -B "$script_directory/lib/history-cache.py" copy-base "$work" "$git_dir" "$cursor" "$directory" || return 1
        # Reject changes to managed files immediately, even on an unrelated branch.
        history_git diff --quiet --no-renames "$expected^{tree}" "$cursor^{tree}" -- . ':(top,icase,exclude,literal)readme' ':(top,icase,exclude,literal)readme.md' || return 1
        cursor=$parents
        depth=--deepen=1
    done
    find "$work" -depth -delete || return 1
    history_readme_advance "$expected" "$1" || return 1
    # Only import objects after validating the complete chain. A rejected
    # manual edit must not grow the persistent profile cache on each retry.
    for pack in "$git_dir"/.git/objects/pack/*.pack; do
        git -C "$cache" index-pack --stdin --promisor <"$pack" >/dev/null || return 1
    done
)

history_git_publish() {
    local published confirmed target number candidate
    published=$(jq -r '.lastPublishedSha // empty' <<<"$state")
    confirmed=$(jq -r '.lastPublishedVersion' <<<"$state")
    history_remote_head || fail "$git_error"
    if [[ "$remote_sha" != "$published" && "$remote_sha" != "$local_sha" ]]; then
        [[ -n "$local_sha" && -n "$remote_sha" ]] || fail GIT_BRANCH_CHANGED
        number=$(( (confirmed >= first_version ? confirmed + 1 : first_version) + history_batch_size - 1 ))
        candidate=
        if (( number < local_version )); then candidate=$(history_git rev-parse "$local_sha~$((local_version-number))") || fail GIT_HISTORY; fi
        if [[ "$candidate" == "$remote_sha" ]]; then
            # A legacy backlog's push succeeded just before the worker stopped.
            history_save_progress published "$number" "$remote_sha"
            confirmed=$number
        else
            history_import_readme "$remote_sha" "$local_sha" || fail GIT_BRANCH_CHANGED
            # Checkpoint before moving the ref so recovery can finish the fast-forward.
            sync -f "$git_dir"
            history_save_progress readme "$local_version" "$remote_sha"
            history_git -c core.fsync=all update-ref "$local_ref" "$remote_sha" "$local_sha" || fail GIT_HISTORY
            local_sha=$remote_sha
            confirmed=$local_version
        fi
        published=$remote_sha
    fi
    if [[ "${1:-}" == prepare-pending && -n "${bot_email:-}" && -n "$local_sha" && "$local_sha" != "$published" && "$remote_sha" != "$local_sha" ]]; then
        [[ "$remote_sha" == "$published" ]] || fail GIT_BRANCH_CHANGED
        history_prepare_bot_queue "$published"
    fi
    if [[ -n "$local_sha" && "$remote_sha" == "$local_sha" && "$published" != "$local_sha" ]]; then
        history_save_progress published "$local_version" "$local_sha"
        confirmed=$local_version
    fi
    while ((confirmed < local_version)); do
        number=$(( (confirmed >= first_version ? confirmed + 1 : first_version) + history_batch_size - 1 ))
        ((number <= local_version)) || number=$local_version
        target=$(history_git rev-parse "$local_sha~$((local_version-number))") || fail GIT_HISTORY
        history_push_tip "$published" "$target"
        history_save_progress published "$number" "$target"
        published=$target
        confirmed=$number
    done
    if [[ -n "$local_sha" ]]; then history_compact_confirmed; fi
}

history_compact_confirmed() {
    [[ $(history_git config --get projz.cacheBoundary || true) != "$local_sha" ]] || return 0
    /usr/bin/python3 -I -B "$script_directory/lib/history-cache.py" compact "$git_dir" "$scratch" "$local_sha" "$directory" "$remote" || fail STORAGE_ERROR
}

history_push_tip() {
    local published=$1 local_sha=$2 attempt stable_remote push_error
    for attempt in 1 2 3; do
        if [[ "$remote_sha" == "$local_sha" ]]; then break; fi
        [[ "$remote_sha" == "$published" ]] || fail GIT_BRANCH_CHANGED
        [[ -n "$local_sha" ]] || break
        if [[ -n "$published" ]]; then history_git merge-base --is-ancestor "$published" "$local_sha" || fail GIT_HISTORY; fi
        stable_remote=$remote_sha
        export PROJZ_EXPECTED_REMOTE="${published:-$empty_sha}" PROJZ_EXPECTED_LOCAL="$local_sha" PROJZ_EXPECTED_REF="$remote_ref"
        push_error=
        history_git_network push --no-thin --porcelain -- "$remote" "$local_sha:$remote_ref" || push_error=$git_error
        unset PROJZ_EXPECTED_REMOTE PROJZ_EXPECTED_LOCAL PROJZ_EXPECTED_REF
        case "$push_error" in
            ''|GIT_UNAVAILABLE|GIT_FAILED|GIT_PUSH_TIMEOUT|GIT_PUSH_STALLED|GIT_PUSH_GATEWAY|GIT_PUSH_SIZE) ;;
            *) fail "$push_error";;
        esac
        history_remote_head || fail "$git_error"
        [[ "$remote_sha" == "$local_sha" ]] && break
        [[ "$remote_sha" == "$stable_remote" ]] || fail GIT_BRANCH_CHANGED
        [[ "$attempt" != 3 && ( "$push_error" == GIT_UNAVAILABLE || "$push_error" == GIT_PUSH_GATEWAY ) ]] || fail "${push_error:-GIT_NOT_CONFIRMED}"
        sleep "$attempt"
    done
    [[ "$local_sha" == "$remote_sha" ]] || fail GIT_NOT_CONFIRMED
}
