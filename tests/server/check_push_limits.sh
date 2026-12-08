#!/usr/bin/env bash
set -eu
script_directory=$(cd "$(dirname "$0")/../../server" && pwd)
source "$script_directory/lib/history-git.sh"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
git_dir=$scratch
timeout() { printf '%s\n' "$@" >"$scratch/arguments"; }
check_deadline() {
    history_git_network "$1"
    grep -Fxq -- "$2" "$scratch/arguments"
    grep -Fxq -- "http.lowSpeedTime=$3" "$scratch/arguments"
}
check_deadline ls-remote 50s 30
check_deadline push 30m 300

check_error() {
    printf '%s\n' "$3" >"$scratch/git.err"
    [[ $(history_git_error "$2" "$1") == "$4" ]]
}
check_error push 124 '' GIT_PUSH_TIMEOUT
check_error fetch 124 '' GIT_UNAVAILABLE
check_error push 128 'error: RPC failed; HTTP 413 curl 22' GIT_PUSH_SIZE
for status in 502 503 504; do
    check_error push 128 "fatal: The requested URL returned error: $status" GIT_PUSH_GATEWAY
done
check_error push 128 'curl 28 Operation too slow.' GIT_PUSH_STALLED
check_error push 128 'fatal: Authentication failed' GIT_AUTH
check_error push 1 'remote: GitLab: You are not allowed to push code to protected branches on this project.' GIT_PROTECTED_BRANCH
echo 'PASS: push and read limits; timeout, HTTP, slow transfer, authentication and branch diagnostics'
