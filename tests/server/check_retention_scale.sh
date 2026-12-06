#!/usr/bin/env bash
# Exercise the real export loop, Git publication and cache rotation at 800 versions.
# Synthetic trees are built with fast-import to keep the scale test independent of 1C.
set -Eeuo pipefail
script_directory=$(realpath "${1:?server directory}")
source "$script_directory/lib/history.sh"
fail() { echo "$1" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
git_dir="$scratch/local"
remote="$scratch/remote"
local_ref=refs/heads/projz-history
remote_ref=refs/heads/main
empty_sha=0000000000000000000000000000000000000000
git init -q --bare --initial-branch=main "$remote"
git init -q --initial-branch=export "$git_dir"
local_sha=''
local_version=0
first_version=1
upper=800
directory=source
state='{"lastPublishedVersion":0}'
pushes=0
history_source_snapshot() { mkdir "$2"; printf '%s' "$1" >"$2/item"; }
history_git_snapshot_tree() { :; }
history_commit() {
    local data parent=''
    data=$(<"$scratch/snapshot-$version/item")
    if [[ ! -s "$scratch/import" && -n "$local_sha" ]]; then parent="from $local_sha"$'\n'; fi
    printf 'commit %s\ncommitter Fixture <fixture@example.invalid> 1700000000 +0000\ndata %s\n%s\n%sM 100644 inline source/item\ndata %s\n%s\n\n' \
        "$local_ref" "${#data}" "$data" "$parent" "${#data}" "$data" >>"$scratch/import"
    local_version=$version
}
history_git_network() {
    git -C "$git_dir" -c core.hooksPath="$script_directory/hooks" "$@" >"$scratch/git.out" 2>"$scratch/git.err" ||
        { cat "$scratch/git.err" >&2; git_error=GIT_FAILED; return 1; }
}
history_save_progress() {
    [[ "$1" == published && "$2" == "$(( (pushes + 1) * 10 ))" ]] || fail unexpected-boundary
    state=$(jq -cn --argjson n "$2" --arg sha "$3" '{lastPublishedVersion:$n,lastPublishedSha:$sha}')
    pushes=$((pushes + 1))
}
eval "$(declare -f history_git_publish | sed '1s/history_git_publish/publish_original/')"
history_git_publish() {
    git -C "$git_dir" fast-import --quiet <"$scratch/import"
    : >"$scratch/import"
    local_sha=$(history_git rev-parse "$local_ref")
    publish_original
    [[ $(history_git rev-list --count "$local_ref") == 1 ]] || fail cache-depth
    [[ $(history_git cat-file --batch-all-objects --batch-check='%(objecttype)' | grep -c '^blob$' || true) == 0 ]] || fail cached-source
}
seq 1 "$upper" | awk '{print $1 "\t" $1}' >"$scratch/rows"
history_export_batches <"$scratch/rows"
[[ "$pushes" == 80 && $(git -C "$remote" rev-list --count main) == 800 ]]
git -C "$remote" log --reverse --format=%s main >"$scratch/actual"
seq 1 "$upper" >"$scratch/expected"
cmp "$scratch/actual" "$scratch/expected"
git -C "$remote" fsck --strict
printf 'PASS 800 ordered Git commits, 80 confirmed batches, zero retained configuration blobs after every batch\n'

# A pre-upgrade worker could leave more than ten local commits. Simulate an
# interruption after the first ten reached Git but before their checkpoint.
git_dir="$scratch/legacy"
git init -q --initial-branch=export "$git_dir"
local_sha=$(git -C "$remote" rev-parse 'main~775')
git -C "$git_dir" fetch -q --no-tags "$remote" "$local_sha:$local_ref"
local_version=25
remote_ref=refs/heads/legacy
git -C "$remote" update-ref "$remote_ref" "$(history_git rev-parse "$local_sha~15")"
state='{"lastPublishedVersion":0}'
pushes=0
history_save_progress() {
    local expected=$(( (pushes + 1) * 10 ))
    ((expected <= local_version)) || expected=$local_version
    [[ "$1" == published && "$2" == "$expected" ]] || fail legacy-boundary
    state=$(jq -cn --argjson n "$2" --arg sha "$3" '{lastPublishedVersion:$n,lastPublishedSha:$sha}')
    pushes=$((pushes + 1))
}
publish_original prepare-pending
[[ "$pushes" == 3 && $(git -C "$remote" rev-parse "$remote_ref") == "$local_sha" ]]
[[ $(history_git rev-list --count "$local_ref") == 1 ]]
printf 'PASS pre-upgrade backlog of 25 original commits resumed after intermediate push, exact remote SHA preserved\n'
