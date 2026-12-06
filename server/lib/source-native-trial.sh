#!/usr/bin/env bash

# This adapter only reads the repository and builds a snapshot in scratch.
native_source_prepare() {
    local platform_version native_create_exit='' native_create_result='' native_create_display='' native_create_output=''
    [[ "$store_root" == /var/lib/projz-sync && $(history_execution_mode) == production ]] || fail SOURCE_RUNTIME_NOT_READY
    platform_version=$(jq -r '.source.platformVersion' <<<"$profile")
    if [[ "$platform_version" == 8.3 ]]; then platform_version=$(platform_latest_version); fi
    [[ "$platform_version" =~ ^8\.3\.[0-9]{1,4}\.[0-9]{1,6}$ ]] || fail SOURCE_PLATFORM
    native_platform="/opt/1cv8/x86_64/$platform_version/1cv8"
    native_platform_minor=${platform_version#8.3.}
    native_platform_minor=${native_platform_minor%%.*}
    [[ -f "$native_platform" && ! -L "$native_platform" && -x "$native_platform" &&
       $(stat -c %u "$native_platform") == 0 ]] || fail SOURCE_PLATFORM
    native_endpoint=$(jq -r '.source.endpoint' <<<"$profile")
    native_extension=$(jq -er '(.source.extensionName // "") | select(.=="" or test("\\A\\p{L}[\\p{L}\\p{Nd}_]{0,127}\\z"))' <<<"$profile") || fail INVALID_REQUEST
    history_source_endpoint_allowed "$native_endpoint" || fail INVALID_REQUEST
    secret_source || fail SOURCE_ACCESS_REQUIRED

    # The platform's command file is one line. Reject values whose quoting
    # cannot be preserved safely in that format.
    jq -e '[.username,.password] | all(index("\"")==null and index("\\")==null and
        (test("[\u0000-\u001f\u007f]")|not))' "$source_secret" >/dev/null || fail SOURCE_ARGUMENT_FORMAT
    # Prefer the console utility shipped with this exact platform build. Its
    # scratch database and standalone-server data are separate from 1cv8's
    # fallback directory, so a failed creation cannot contaminate the retry.
    native_ibcmd="${native_platform%/*}/ibcmd"
    if [[ ! -f "$native_ibcmd" || -L "$native_ibcmd" || ! -x "$native_ibcmd" || $(stat -c %u "$native_ibcmd") != 0 ]]; then native_ibcmd=''; fi
    if session_database_saved; then
        native_session_file=$database_secret
        native_ib=''
        return
    fi
    native_prepare_file_database
}

native_prepare_file_database() {
    native_session_file=/dev/null
    if [[ -n "$native_ibcmd" ]]; then
        native_ib="$scratch/console-ib"
        if (unset DISPLAY XAUTHORITY; umask 077; ulimit -c 0; cd -- "$scratch" &&
            exec timeout --kill-after=10s 3m env TMPDIR="$scratch" "$native_ibcmd" infobase create \
                "--db-path=$native_ib" "--data=$scratch/console-data") >"$scratch/console-output" 2>&1 &&
            native_database_created; then
            if [[ -n "$native_extension" ]]; then
                native_create_scratch_extension "$native_ib" "$scratch/console-data" || native_source_failure SOURCE_CONVERSION "$?"
            fi
            return 0
        fi
    fi
    native_ib="$scratch/native-ib"
    mkdir -m 0700 -- "$native_ib" 2>"${native_log_root:-$scratch}/native-output" || native_source_failure SOURCE_PLATFORM_START 1
    # The service generates this absolute directory. Pass the whole connection
    # string as one argv element, without literal quotes around the path.
    native_source_run SOURCE_PLATFORM_START CREATEINFOBASE "File=$native_ib" \
        /L ru /Out "${native_log_root:-$scratch}/native.log" /DumpResult "$scratch/create-result"
    if [[ -n "$native_extension" ]]; then
        [[ -n "$native_ibcmd" ]] || fail SOURCE_CONVERTER_MISSING
        native_create_scratch_extension "$native_ib" "$scratch/extension-data" || native_source_failure SOURCE_CONVERSION "$?"
    fi
}

# The database and service data paths are always generated inside this operation's scratch directory.
native_create_scratch_extension() {
    (cd -- "$scratch" && unset DISPLAY XAUTHORITY && export TMPDIR="$scratch" &&
        timeout --kill-after=10s 15m "$native_ibcmd" infobase config extension create \
            "--db-path=$1" "--data=$2" "--name=$native_extension" --name-prefix=ProjZ_ --purpose=customization
    ) >"${native_log_root:-$scratch}/native-output" 2>&1
}

native_database_created() (
    shopt -s nullglob
    local -a databases=("$native_ib"/1[cC][vV]8.1[cC][dD])
    (( ${#databases[@]} == 1 )) && [[ -f "${databases[0]}" && -s "${databases[0]}" && ! -L "${databases[0]}" ]]
)

native_source_execute() {
    local -a launcher=("$native_platform")
    if [[ "$native_display_mode" == xvfb ]]; then
        launcher=(xvfb-run -a -s '-screen 0 1024x768x24 -nolisten tcp' "$native_platform")
    fi
    status=0
    : >"${native_log_root:-$scratch}/native.log"
    if [[ $1 == /@ ]]; then rm -f -- "$scratch/repository-result"; fi
    (
        unset DISPLAY XAUTHORITY
        umask 077
        ulimit -c 0
        exec timeout --kill-after=10s 15m env TMPDIR="$scratch" "${launcher[@]}" "$@"
    ) >"${native_log_root:-$scratch}/native-output" 2>&1 || status=$?
}

native_display_error() {
    grep -Eiq "can(not|'t) (open|connect to) (the )?(display|X server)|could not connect to display|unable to initialize GTK|without a display connection|is DISPLAY set|no display|no screens found|xvfb-run: error|не удалось.{0,30}диспле" "$@"
}

# Only used after a failed read. Try the single configured endpoint; never
# request credentials or enumerate other hosts or ports.
native_tcp_reachable() {
    local authority=$1 port=$2 host
    if [[ "$authority" =~ ^\[([a-fA-F0-9:]+)\](:([0-9]+))?$ ]]; then
        host=${BASH_REMATCH[1]}; port=${BASH_REMATCH[3]:-$port}
    else
        host=${authority%%:*}
        if [[ "$authority" == *:* ]]; then port=${authority##*:}; fi
    fi
    timeout --kill-after=1s 5s bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" >/dev/null 2>&1
}

native_execute_with_display_retry() {
    native_source_execute "$@"
    # Only startup and read-only repository commands are safe to repeat. A
    # platform can create a database headlessly yet require X for DESIGNER.
    if [[ "$native_display_mode" == headless ]] &&
        { ((status == 255)) || native_display_error "${native_log_root:-$scratch}/native.log" "${native_log_root:-$scratch}/native-output" ||
          { [[ $1 == /@ && ! -s "$destination" && ! -s "$scratch/repository-result" && ! -s "${native_log_root:-$scratch}/native.log" && ! -s "${native_log_root:-$scratch}/native-output" ]] && ((status == 0)); }; } &&
        { { [[ $1 == CREATEINFOBASE && ! -s "$scratch/create-result" ]] && ! native_database_created; } ||
          [[ $1 == /@ && ! -s "$destination" ]]; } &&
        command -v xvfb-run >/dev/null && command -v Xvfb >/dev/null && command -v xauth >/dev/null; then
        native_display_mode=xvfb
        native_source_execute "$@"
    fi
}

native_source_run() {
    local failure=$1 status=0
    shift
    native_execute_with_display_retry "$@"
    if [[ $1 == CREATEINFOBASE ]]; then
        native_create_exit=$status
        native_create_display=$native_display_mode
        native_create_output=empty
        if [[ -s "${native_log_root:-$scratch}/native.log" || -s "${native_log_root:-$scratch}/native-output" ]]; then native_create_output=present; fi
        local result=''
        if [[ -f "$scratch/create-result" && ! -L "$scratch/create-result" ]]; then
            result=$(head -c 64 "$scratch/create-result" | tr -d '\r\n')
            result=${result#$'\xef\xbb\xbf'}
        fi
        if [[ "$result" =~ ^-?[0-9]{1,10}$ ]]; then native_create_result=$result; fi
        if ((status == 0)) && [[ ${native_create_result:-0} == 0 ]] && native_database_created; then return 0; fi
    else
        ((status != 0)) || return 0
    fi
    native_source_failure "$failure" "$status"
}

# Only a short error excerpt is returned to the connected operator. Do not
# copy the native logs, the command file or credential values to the wire.
native_repository_error_excerpt() {
    local file excerpt
    for file in "$@"; do
        [[ -f "$file" && ! -L "$file" && -s "$file" ]] || continue
        # Read whole lines before redacting. Never cut a credential in half.
        [[ $(stat -c %s -- "$file") -le 131072 ]] || continue
        excerpt=$(jq -Rrs --slurpfile source "$source_secret" --slurpfile db "$native_session_file" '
            def sensitive_line:
                test("(/@|/ConfigurationRepository|/[NPSF]([[:space:]]|\u0022)|://|@|=|authorization|bearer|password|passwd|pwd|парол|токен|token|secret|секрет|private.key|-----|[A-Za-z0-9+/_-]{40,})"; "i");
            def error_line:
                test("ошиб|невозмож|не[[:space:]]|отказ|запрещ|недостат|недоступ|отсутств|исключени|причин|наруш|несовмест|требуется|error|fail|denied|cannot|unable|not |exception|refused|missing|invalid|could not|timed out|permission|fatal"; "i");
            if contains("-----BEGIN ") or (index("\u0000") != null) then "" else
                reduce ([($source + $db)[] | (.password,.username,.endpoint,.address)
                    | strings | select(length > 0)] | sort_by(length) | reverse | .[]) as $value (. ; split($value) | join("…"))
                | gsub("\r"; "") | gsub("\uFEFF"; "")
                | split("\n") | map(select(length > 0 and (sensitive_line | not) and error_line)
                    | gsub("[[:cntrl:]]"; " ") | gsub("^[[:space:]]+|[[:space:]]+$"; ""))
                | map(select(length > 0)) | .[:3] | join(" / ") | .[:480]
            end' -- "$file") || continue
        if [[ -n "$excerpt" ]]; then printf '%s' "$excerpt"; return 0; fi
    done
    return 0
}

native_failure_logs() {
    local -n log_files=$1
    log_files=("${native_log_root:-$scratch}/native-output")
    if [[ -s "${native_log_root:-$scratch}/native.log" ]]; then
        case "$(od -An -N2 -tx1 "${native_log_root:-$scratch}/native.log" | tr -d ' \n')" in
            fffe|feff)
                if iconv -f UTF-16 -t UTF-8 "${native_log_root:-$scratch}/native.log" >"${native_log_root:-$scratch}/native-log-utf8"; then log_files+=("${native_log_root:-$scratch}/native-log-utf8"); fi;;
            *) log_files+=("${native_log_root:-$scratch}/native.log");;
        esac
    fi
}

native_extension_not_found() {
    grep -Eiq 'extension.{0,100}(not found|does not exist|cannot be found)|расширени.{0,90}не найдено' "$@"
}

native_source_failure() {
    local failure=$1 status=$2
    local -a logs
    native_failure_logs logs
    if grep -Eiq 'не.{0,10}(найдена|обнаружена).{0,30}лицензи|лицензия.{0,30}не.{0,10}(найдена|обнаружена)|no li[cs]en[cs]e|li[cs]en[cs]e.{0,35}(not found|not available)' "${logs[@]}"; then
        fail SOURCE_LICENSE
    fi
    if native_display_error "${logs[@]}"; then
        fail SOURCE_DISPLAY_REQUIRED
    fi
    if grep -Eiq 'main configuration to a configuration extension repository|основн.{0,6} конфигураци.{0,30}хранилищ.{0,12} расширени' "${logs[@]}"; then
        fail SOURCE_EXTENSION_REQUIRED
    fi
    if [[ -n "${native_extension:-}" ]] && native_extension_not_found "${logs[@]}"; then
        fail SOURCE_EXTENSION_MISSING
    fi
    if [[ ${native_session_file:-/dev/null} != /dev/null ]]; then
        if grep -Eiq 'пользователь информационной базы не идентифицирован|infobase user (is |was )?not (identified|authenticated)' "${logs[@]}"; then
            fail SOURCE_DATABASE_AUTH
        fi
        if grep -Eiq 'информационная база.{0,80}(не найдена|не обнаружена|не зарегистрирована)|infobase.{0,80}(not found|not registered)' "${logs[@]}"; then
            fail SOURCE_DATABASE_MISSING
        fi
    fi
    if grep -Eiq 'версии клиента и сервера различаются|client and server versions (are different|do not match|differ)|несовпадение версий клиента и сервера' "${logs[@]}"; then
        fail SOURCE_PLATFORM_MISMATCH
    fi
    if grep -Eiq 'нет соединения с сервером хранилища|не удалось (установить соединение с сервером|подключиться к серверу) хранилища|cannot connect to (the )?configuration repository server' "${logs[@]}"; then
        fail SOURCE_REPOSITORY_UNAVAILABLE
    fi
    if grep -Eiq 'error while loading shared libraries|cannot open shared object file' "${logs[@]}"; then
        fail SOURCE_LIBRARY_REQUIRED
    fi
    if [[ "$failure" == SOURCE_PLATFORM_START ]]; then
        if grep -Eiq 'неверные или отсутствующие параметры соединения с информационной базой|invalid or missing infobase connection parameters' "${logs[@]}"; then
            fail SOURCE_PLATFORM_PARAMETERS
        fi
        if grep -Eiq 'no space left on device|disk quota exceeded|недостаточно места|нет места на устройстве' "${logs[@]}"; then
            fail SOURCE_PLATFORM_DISK
        fi
        if grep -Eiq 'permission denied|read-only file system|отказано в доступе|только для чтения' "${logs[@]}"; then
            fail SOURCE_PLATFORM_PERMISSIONS
        fi
    fi
    if grep -Eiq 'неверн.{0,35}парол|invalid password|authentication failed|ошибка аутентификации|invalid.{0,15}user' "${logs[@]}"; then
        fail SOURCE_AUTH
    fi
    if grep -Eiq 'версия.{0,35}не найдена|version.{0,35}not found' "${logs[@]}"; then
        fail SOURCE_VERSION_MISSING
    fi
    ((status != 124 && status != 137)) || fail SOURCE_PLATFORM_TIMEOUT
    if [[ "$failure" == SOURCE_REPORT_FAILED || "$failure" == SOURCE_DUMP_FAILED ]]; then
        local authority
        if [[ "$native_session_file" != /dev/null ]]; then
            authority=$(jq -r '.address | split("\\")[0]' "$native_session_file")
            native_tcp_reachable "$authority" 1541 || fail SOURCE_DATABASE_UNAVAILABLE
        fi
        if [[ "$native_endpoint" == tcp://* ]]; then
            authority=${native_endpoint#tcp://}
            native_tcp_reachable "${authority%%/*}" 1542 || fail SOURCE_REPOSITORY_UNAVAILABLE
        fi
        local native_error_detail native_batch_result=''
        # Prefer /Out (converted above if needed) over GTK/launcher stderr.
        native_error_detail=$(native_repository_error_excerpt "${logs[@]:1}" "${logs[0]}")
        if [[ -f "$scratch/repository-result" && ! -L "$scratch/repository-result" ]]; then
            native_batch_result=$(head -c 64 "$scratch/repository-result" | tr -d '\r\n')
            native_batch_result=${native_batch_result#$'\xef\xbb\xbf'}
        fi
        [[ "$native_batch_result" =~ ^-?[0-9]{1,10}$ ]] || native_batch_result='нет'
        local native_error_summary="1cv8 exit=$status, result=$native_batch_result, display=$native_display_mode."
        if [[ -n "$native_error_detail" ]]; then
            native_error_summary+=" Сообщение платформы: $native_error_detail"
        else
            native_error_summary+=' В журнале нет строки ошибки, которую можно показать без реквизитов.'
        fi
    fi
    fail "$failure"
}

native_source_repository_command() {
    local action=$1 destination=$2 version=${3:-0} options result failure_code attempt=1
    local command_file="$secret_ram/repository.args"
    case "$action" in
        report|versions)
            failure_code=SOURCE_REPORT_FAILED
            options="/ConfigurationRepositoryReport \"$destination\" -NBegin -1 -ReportFormat txt"
            if [[ "$action" == versions ]]; then
                # The native spreadsheet retains cell boundaries inside multiline comments.
                options="/L ru /VL ru_RU /ConfigurationRepositoryReport \"$destination\" -NBegin 1"
            fi
            if ((10#$native_platform_minor >= 17)); then options+=" -IncludeCommentLinesWithDoubleSlash"; fi
            ;;
        dump)
            failure_code=SOURCE_DUMP_FAILED
            [[ "$version" =~ ^[0-9]{1,10}$ ]] || fail INVALID_REQUEST
            options="/ConfigurationRepositoryDumpCfg \"$destination\""
            if ((version > 0)); then options+=" -v $version"; fi
            ;;
        *) fail INVALID_REQUEST;;
    esac
    if [[ -n "${native_extension:-}" ]]; then options+=" -Extension \"$native_extension\""; fi
    local status=0
    local -a logs
    while :; do
        native_write_repository_args "$command_file" "$options"
        native_execute_with_display_retry /@ "$command_file"
        rm -f -- "$command_file"
        result=''
        if [[ -s "$scratch/repository-result" ]]; then
            result=$(head -c 64 "$scratch/repository-result" | tr -d '\r\n')
        fi
        if ((status == 0)) && [[ ${result#$'\xef\xbb\xbf'} == 0 && -s "$destination" && ! -L "$destination" ]]; then return 0; fi
        native_failure_logs logs
        if ((attempt < 3)) && { ((status == 124)) || grep -Eiq 'connection reset|connection timed out|соединение сброшено|истекло время ожидания' "${logs[@]}"; }; then
            rm -f -- "$destination" "$scratch/repository-result"
            sleep "$attempt"
            attempt=$((attempt + 1))
            continue
        fi
        if [[ -n "${native_extension:-}" && "$native_session_file" != /dev/null ]]; then
            if native_extension_not_found "${logs[@]}"; then
                # A fresh /F workspace owns the placeholder. Never create or bind an extension via /S.
                rm -f -- "$destination" "$scratch/repository-result"
                native_prepare_file_database
                continue
            fi
        fi
        native_source_failure "$failure_code" "$status"
        return
    done
}

native_write_repository_args() {
    local command_file=$1 options=$2
    # Secrets are written by jq into the private file. No shell, timeout or
    # platform process receives their values as an argument or environment variable.
    (
        umask 077
        jq -r --slurpfile session "$native_session_file" --arg ib "$native_ib" --arg endpoint "$native_endpoint" --arg log "${native_log_root:-$scratch}/native.log" --arg result "$scratch/repository-result" --arg opts "$options" '
            "\uFEFFDESIGNER " + (if ($session|length)==0 then "/F \"\($ib)\"" else
                ($session[0] | "/S \"\(.address)\" /WA-" +
                (if .username=="" then "" else " /N \"\(.username)\" /P \"\(.password)\"" end)) end) +
            " /DisableStartupDialogs /DisableStartupMessages /DisableUnrecoverableErrorMessage /Out \"\($log)\" /DumpResult \"\($result)\"" +
            " /ConfigurationRepositoryF \"\($endpoint)\" /ConfigurationRepositoryN \"\(.username)\"" +
            (if .password=="" then "" else " /ConfigurationRepositoryP \"\(.password)\"" end) + " " + $opts
            ' "$source_secret" >"$command_file"
    )
}

native_source_read_history() {
    local native_display_mode=headless
    native_source_prepare
    native_source_repository_command report "$scratch/repository-history.txt"
}

# Only the two read operations above receive the configured server database.
# Conversion uses offline ibcmd with a new private file database for each trial.
native_convert_server_snapshot() {
    local destination=$1
    [[ -n "$native_ibcmd" ]] || fail SOURCE_CONVERTER_MISSING
    local -a connection=("--db-path=$scratch/convert-ib" "--data=$scratch/convert-data")
    (
        unset DISPLAY XAUTHORITY
        umask 077
        ulimit -c 0
        cd -- "$scratch" || exit 1
        export TMPDIR="$scratch"
        local -a export_options=()
        if [[ -n "$native_extension" ]]; then
            timeout --kill-after=10s 15m "$native_ibcmd" infobase create "${connection[@]}" || exit $?
            native_create_scratch_extension "$scratch/convert-ib" "$scratch/convert-data" || exit $?
            export_options=("--extension=$native_extension")
            timeout --kill-after=10s 15m "$native_ibcmd" infobase config load "${connection[@]}" "${export_options[@]}" "$scratch/trial.cfe" || exit $?
        else
            timeout --kill-after=10s 15m "$native_ibcmd" infobase create "${connection[@]}" "--load=$scratch/trial.cf" || exit $?
        fi
        mkdir -m 0700 -- "$destination" &&
        timeout --kill-after=10s 15m "$native_ibcmd" infobase config export "${connection[@]}" "${export_options[@]}" "$destination"
    ) >"${native_log_root:-$scratch}/native-output" 2>&1 || native_source_failure SOURCE_CONVERSION "$?"
    [[ -s "$destination/Configuration.xml" && ! -L "$destination/Configuration.xml" ]] || fail SOURCE_CONVERSION
}

native_source_trial() {
    local version=$1 destination=$2 native_display_mode=headless scratch=${3:-$scratch}
    native_source_prepare
    local snapshot="$scratch/trial.cf"
    local -a extension_options=() load_options=(/UpdateDBCfg)
    if [[ -n "$native_extension" ]]; then
        snapshot="$scratch/trial.cfe"
        extension_options=(-Extension "$native_extension")
        load_options=("${extension_options[@]}")
    fi
    native_source_repository_command dump "$snapshot" "$version"
    if [[ "$native_session_file" != /dev/null ]]; then
        native_convert_server_snapshot "$destination"
        if [[ -n "$native_extension" ]]; then grep -q '<ConfigurationExtensionPurpose>' "$destination/Configuration.xml" || fail SOURCE_CONVERSION; fi
        return
    fi
    native_source_run SOURCE_EXPORT DESIGNER /F "$native_ib" /DisableStartupDialogs /DisableStartupMessages \
        /DisableUnrecoverableErrorMessage /Out "${native_log_root:-$scratch}/native.log" /LoadCfg "$snapshot" "${load_options[@]}"
    mkdir -m 0700 -- "$destination"
    native_source_run SOURCE_EXPORT DESIGNER /F "$native_ib" /DisableStartupDialogs /DisableStartupMessages \
        /DisableUnrecoverableErrorMessage /Out "${native_log_root:-$scratch}/native.log" /DumpConfigToFiles "$destination" -Format Hierarchical "${extension_options[@]}"
    [[ -s "$destination/Configuration.xml" && ! -L "$destination/Configuration.xml" ]] || fail SOURCE_EXPORT
    if [[ -n "$native_extension" ]]; then grep -q '<ConfigurationExtensionPurpose>' "$destination/Configuration.xml" || fail SOURCE_CONVERSION; fi
}
