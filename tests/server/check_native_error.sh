#!/usr/bin/env bash
# Run on Ubuntu with Bash, jq and iconv. The inputs are private test fixtures.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/server/lib/source-native-trial.sh"
source "$root/server/lib/access.sh"
source <(sed -n '/^control_fail() {/,/^}/p' "$root/server/projz-control.sh")
request_id='"11111111-1111-1111-1111-111111111111"'
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
umask 077
source_secret="$scratch/source.json"
native_session_file="$scratch/database.json"
printf '%s\n' '{"username":"user-a","password":"abcXYZ","endpoint":"tcp://source/private"}' >"$source_secret"
printf '%s\n' '{"username":"user-b","password":"abcXYZlong","address":"cluster\\demo"}' >"$native_session_file"
printf '%s\n' 'Ошибка: служебный каталог недоступен для user-a abcXYZlong.' \
    'Error /ConfigurationRepositoryP "another-secret"' \
    'Fatal: Authorization: Bearer another-secret' |
    iconv -f UTF-8 -t UTF-16 >"$scratch/native.log"
printf 'error: token=another-secret\n' >"$scratch/native-output"
printf '\xef\xbb\xbf7\r\n' >"$scratch/repository-result"
native_display_mode=xvfb
native_endpoint='tcp://source/private'
# The TCP probes have their own tests. Both are reachable for this case.
native_tcp_reachable() { return 0; }
access_source_probe() { native_source_failure SOURCE_REPORT_FAILED 1; }
fail() { control_fail "$@"; }
report=$(access_probe source)
dump=$(native_source_failure SOURCE_DUMP_FAILED 1)
for wire in "$report" "$dump"; do
    jq -e '.ok == false and (.error.message |
        contains("Сообщение платформы: Ошибка: служебный каталог недоступен") and
        contains("exit=1, result=7, display=xvfb") and
        (test("user-[ab]|abcXYZ|long|another-secret|RepositoryP") | not))' <<<"$wire" >/dev/null
done
jq -e '.error.code=="SOURCE_REPORT_FAILED"' <<<"$report" >/dev/null
jq -e '.error.code=="SOURCE_DUMP_FAILED"' <<<"$dump" >/dev/null
: >"$scratch/native.log"
native_session_file=/dev/null
rm -- "$scratch/repository-result"
printf 'Fatal: connection unexpectedly closed\n' >"$scratch/native-output"
wire=$(native_source_failure SOURCE_DUMP_FAILED 3)
jq -e '.error.message | contains("Fatal: connection unexpectedly closed") and contains("result=нет")' <<<"$wire" >/dev/null
: >"$scratch/native-output"
wire=$(native_source_failure SOURCE_DUMP_FAILED 0)
jq -e '.error.message | contains("нет строки ошибки")' <<<"$wire" >/dev/null
echo 'OK: source check, trial, UTF-16 /Out, stderr, empty output and credential filtering'
