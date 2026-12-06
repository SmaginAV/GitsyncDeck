#!/usr/bin/env bash
set -Eeuo pipefail
directory=$(cd -- "$(dirname -- "$0")/../../server" && pwd)
source "$directory/lib/source-native-trial.sh"
scratch=$(mktemp -d)
secret_ram=$(mktemp -d /dev/shm/projz-test.XXXXXXXX)
trap 'rm -rf -- "$scratch" "$secret_ram"' EXIT
export scratch
fail() { echo "unexpected failure $1" >&2; exit 1; }
request='{"operation":"profile-save","parameters":{"profileId":null,"name":"trial","connectionId":"main","source":{"endpoint":"tcp://repo/test","identity":"source","platformVersion":"8.3","credentialRef":"source"},"target":{"remote":"https://git.invalid/test.git","branch":"test","credentialRef":"git"},"timeZone":"Europe/Moscow"}}'
jq -ef "$directory/lib/validate.jq" <<<"$request" >/dev/null
for extension in 'Доработка_42' 'ДругойПрофиль'; do
    valid=$(jq --arg name "$extension" '.parameters.source.extensionName=$name | .parameters.target.branch=$name' <<<"$request")
    jq -ef "$directory/lib/validate.jq" <<<"$valid" >/dev/null
    wire=$(jq --arg id "$(cat /proc/sys/kernel/random/uuid)" '.schemaVersion=2 | .requestId=$id' <<<"$valid")
    saved=$(PROJZ_SYNC_ROOT="$scratch/store" bash "$directory/projz-control.sh" <<<"$wire")
    jq -e --arg name "$extension" '.ok and .result.profile.source.extensionName==$name' <<<"$saved" >/dev/null
done
wire=$(jq -nc --arg id "$(cat /proc/sys/kernel/random/uuid)" '{schemaVersion:2,requestId:$id,operation:"profile-list",parameters:{}}')
listed=$(PROJZ_SYNC_ROOT="$scratch/store" bash "$directory/projz-control.sh" <<<"$wire")
jq -e '[.result.profiles[].profile.source.extensionName] | sort == (["Доработка_42","ДругойПрофиль"] | sort)' <<<"$listed" >/dev/null
invalid=$(jq '.parameters.source.extensionName="Bad\" /S other"' <<<"$request")
if jq -ef "$directory/lib/validate.jq" <<<"$invalid" >/dev/null; then exit 1; fi

# A failed trial and the next access check must reclaim interrupted work, but
# only after obtaining this profile's lock. Preserve other profiles and links.
profile_id=$(jq -r '.result.profile.profileId' <<<"$saved")
other_id=$(jq -r --arg id "$profile_id" '.result.profiles[].profile.profileId | select(.!=$id)' <<<"$listed")
profile_dir="$scratch/store/profiles/$profile_id"
other_dir="$scratch/store/profiles/$other_id"
trial_request=$(jq -nc --arg id "$profile_id" --arg req "$(cat /proc/sys/kernel/random/uuid)" \
    '{schemaVersion:2,requestId:$req,operation:"source-trial",parameters:{profileId:$id,version:1}}')
access_request=$(jq '.operation="access-check" | .parameters={profileId:.parameters.profileId,kind:"source"}' <<<"$trial_request")
mkdir "$other_dir/.access.abcdefgh" "$profile_dir/.history.keep" "$profile_dir/.history.abc12345"
touch "$profile_dir/.history.abc12345/trial.cfe" "$profile_dir/secrets/keep.json"
ln -s "$profile_dir/secrets" "$profile_dir/.history.abc12345/link"
ln -s "$other_dir/.access.abcdefgh" "$profile_dir/.access.87654321"
mkdir -p "$scratch/store/locks"
exec {held}>"$scratch/store/locks/profile-$profile_id.lock"
flock "$held"
PROJZ_SYNC_ROOT="$scratch/store" bash "$directory/projz-control.sh" <<<"$trial_request" | jq -e '.error.code=="BUSY"' >/dev/null
[[ -f "$profile_dir/.history.abc12345/trial.cfe" ]]
flock -u "$held"
exec {held}>&-
for check in "$trial_request" "$access_request"; do
    mkdir -p "$profile_dir/.access.abcdefgh/ib"
    touch "$profile_dir/.access.abcdefgh/ib/1Cv8.1CD" "$profile_dir/.history-result.ABCD0123" "$profile_dir/secrets/.source.1234abcd"
    PROJZ_SYNC_ROOT="$scratch/store" bash "$directory/projz-control.sh" <<<"$check" |
        jq -e '(.error.code // .result.code)=="SOURCE_ACCESS_REQUIRED"' >/dev/null
    [[ ! -e "$profile_dir/.access.abcdefgh" && ! -e "$profile_dir/.history.abc12345" && ! -e "$profile_dir/.history-result.ABCD0123" ]]
    [[ ! -e "$profile_dir/secrets/.source.1234abcd" && -f "$profile_dir/secrets/keep.json" && -d "$profile_dir/git/.git" ]]
    [[ -d "$profile_dir/.history.keep" && -L "$profile_dir/.access.87654321" && -d "$other_dir/.access.abcdefgh" ]]
done

export extension
source_secret="$scratch/source.json"
session_fixture="$scratch/db.json"
native_session_file=$session_fixture
ibcmd_fixture="$scratch/ibcmd"
printf '{"username":"tester","password":"unused"}' >"$source_secret"
printf '{"address":"server\\\\db","username":"","password":""}' >"$native_session_file"
native_source_prepare() {
    native_extension=$extension
    native_session_file=$session_fixture
    native_ib=''
    native_endpoint=tcp://repo/test
    native_platform_minor=27
    native_ibcmd=$ibcmd_fixture
}
# At the Designer boundary check every action addressed to the server infobase.
native_source_execute() {
    status=0
    : >"$scratch/native.log"
    : >"$scratch/native-output"
    if [[ $1 == DESIGNER ]]; then
        [[ $2 == /F && $3 == "$scratch/console-ib" && " $* " == *" -Extension $extension "* ]]
        if [[ " $* " == *" /LoadCfg $scratch/trial.cfe "* ]]; then
            touch "$native_ib/loaded"
        else
            [[ " $* " == *" /DumpConfigToFiles $destination "* && -e "$native_ib/loaded" ]]
            printf '<ConfigurationExtensionPurpose>Customization</ConfigurationExtensionPurpose>' >"$destination/Configuration.xml"
        fi
        return 0
    fi
    [[ $1 == /@ ]]
    local line
    line=$(cat -- "$2")
    [[ "$line" == *"-Extension \"$extension\""* ]]
    [[ "$line" != *'/Load'* && "$line" != *'UpdateDBCfg'* && "$line" != *'BindCfg'* ]]
    [[ "$line" == *'/ConfigurationRepositoryReport '* || "$line" == *"/ConfigurationRepositoryDumpCfg \"$scratch/trial.cfe\" -v 7"* ]]
    if [[ "$native_session_file" != /dev/null ]]; then
        [[ "$line" == *'/S "server\db"'* ]]
        if [[ -n "${rejection:-}" ]]; then
            printf '%s' "$rejection" | iconv -f UTF-8 -t UTF-16 >"$scratch/native.log"
            : >"$scratch/native-output"
            printf '1\n' >"$scratch/repository-result"
            printf 'partial\n' >"$destination"
            status=$reject_status
            return 0
        fi
    else
        [[ "$line" == *"/F \"$scratch/console-ib\""* && "$line" != *'/S '* && -e "$native_ib/extension" && ! -e "$destination" ]]
    fi
    printf 'fixture\n' >"$destination"
    printf '0\n' >"$scratch/repository-result"
}
cat >"$scratch/ibcmd" <<'CHECK'
#!/usr/bin/env bash
set -eu
[[ $PWD == "$scratch" ]]
if [[ " $* " == *" --db-path=$scratch/console-ib "* ]]; then
    [[ " $* " == *" --data=$scratch/console-data "* ]]
    case "$1 $2 $3" in
        "infobase create "*) mkdir "$scratch/console-ib"; echo 1 >"$scratch/console-ib/1Cv8.1CD";;
        "infobase config extension") [[ $4 == create && " $* " == *" --name=$extension "* ]]; touch "$scratch/console-ib/extension";;
        *) exit 1;;
    esac
    exit 0
fi
[[ " $* " == *" --db-path=$scratch/convert-ib "* && " $* " == *" --data=$scratch/convert-data "* ]]
case "$1 $2 $3" in
    "infobase create "*) mkdir "$scratch/convert-ib";;
    "infobase config extension")
        [[ $4 == create && " $* " == *" --name=$extension "* ]]; touch "$scratch/convert-ib/extension";;
    "infobase config load")
        [[ -e "$scratch/convert-ib/extension" && " $* " == *" --extension=$extension "* && "${!#}" == "$scratch/trial.cfe" ]]
        touch "$scratch/convert-ib/loaded";;
    "infobase config export")
        [[ -e "$scratch/convert-ib/loaded" && " $* " == *" --extension=$extension "* && "${!#}" == "$scratch/xml" ]]
        printf '<ConfigurationExtensionPurpose>Customization</ConfigurationExtensionPurpose>' >"$scratch/xml/Configuration.xml";;
    *) exit 1;;
esac
CHECK
chmod 0700 "$scratch/ibcmd"
native_source_read_history
native_source_trial 7 "$scratch/xml"
[[ -s "$scratch/xml/Configuration.xml" ]]
echo 'OK: main and extension profiles, private server read, CFE version, isolated extension conversion'

for operation in report dump auth; do (
    scratch=$(mktemp -d "$scratch/retry.XXXXXXXX")
    rejection='Операция не может быть выполнена, так как расширение конфигурации с указанным именем не найдено'
    reject_status=1
    case "$operation" in
        report) native_source_read_history; [[ -s "$scratch/repository-history.txt" ]];;
        dump) reject_status=0; native_source_trial 7 "$scratch/xml"; [[ -s "$scratch/xml/Configuration.xml" ]];;
        auth)
            rejection='Invalid password'
            fail() { echo "$1"; exit 0; }
            [[ $(native_source_read_history) == SOURCE_AUTH && ! -e "$scratch/console-ib" ]];;
    esac
); done
echo 'OK: extension absent from server database, independent file retry for report and CFE, no retry for authentication failures'
