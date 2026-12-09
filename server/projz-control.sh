#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ulimit -c 0
# Large here-strings (including incoming JSON) can use a shell temporary file.
export TMPDIR=/dev/shm
[[ $(stat -f -c %T "$TMPDIR") == tmpfs ]] || exit 1
export LC_ALL=C.UTF-8
# The wire returns safe error codes, never raw tool diagnostics or request data.
exec 2>/dev/null
script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
request_id=null

fail() { control_fail "$@"; }

control_fail() {
    local code=$1 retryable=${2:-false} message
    case "$code" in
        CREDENTIAL_STORE_ERROR) message='Не удалось открыть защищённое хранилище реквизитов. Выполните «Подготовить сервер».';;
        INVALID_JSON) message='Запрос должен содержать один JSON-объект.';;
        REQUEST_TOO_LARGE) message='Размер запроса превышает допустимый.';;
        UNSUPPORTED_SCHEMA) message='Версии клиента и управляющего скрипта несовместимы.';;
        UNKNOWN_OPERATION) message='Операция не поддерживается этой версией.';;
        INVALID_REQUEST) message='Проверьте обязательные поля и допустимые значения.';;
        PROFILE_NOT_FOUND) message='Профиль не найден. Обновите список профилей.';;
        PROFILE_ACTIVE) message='Профиль сейчас используется. Дождитесь окончания операции и повторите удаление.';;
        SAME_SOURCE) message='Введите имя другого хранилища 1С.';;
        TARGET_IN_USE) message='Эта ветка репозитория уже принадлежит другому профилю.';;
        BINDING_IMMUTABLE) message='После начала выгрузки создайте новый профиль для другого источника или назначения.';;
        REQUEST_ID_CONFLICT) message='Этот идентификатор запроса уже использован для других данных.';;
        EXECUTOR_NOT_READY) message='Исполнитель выгрузки ещё не установлен и не проверен.';;
        GIT_AUTH) message='Git отклонил учётные данные. Проверьте доступ к репозиторию.';;
        GIT_TRUST) message='Не удалось подтвердить сертификат или SSH-ключ Git-сервера.';;
        GIT_UNAVAILABLE) message='Git-сервер недоступен. Сохранённые коммиты будут использованы при повторе.';;
        GIT_BRANCH_CHANGED|BASELINE_RECHECK) message='Ветка или исходная версия изменилась. Повторите проверку.';;
        GIT_BRANCH_EXISTS) message='Ветка уже существует. Выберите её продолжение или новую пустую ветку.';;
        GIT_BRANCH_MISSING) message='Существующая ветка не найдена.';;
        GIT_WRITE_DENIED) message='Git отклонил запись в ветку.';;
        GIT_HISTORY|GIT_FAILED|GIT_NOT_CONFIRMED) message='Не удалось подтвердить состояние Git.';;
        BASELINE_VERSION_REQUIRED) message='Ветка не содержит метки версии. Укажите номер последней выгруженной версии.';;
        BASELINE_MISMATCH) message='Содержимое ветки или её происхождение не совпадает с указанной версией.';;
        SOURCE_ALREADY_PUBLISHED) message='Метка в ветке указывает на эту или более позднюю версию. Укажите первую версию после уже опубликованной.';;
        GIT_DIRECTORY_MISSING) message='В выбранной ветке не найден каталог исходников. Проверьте путь и регистр букв.';;
        BASELINE_AMBIGUOUS) message='Соседние версии имеют одинаковые исходники. Для этой ветки нужен подтверждённый номер из метки выгрузки или совпадение комментария и времени.';;
        SOURCE_VERSION_MISSING) message='Эта исходная версия недоступна в хранилище.';;
        SOURCE_GAP)
            message='В диапазоне истории есть пропуск исходных версий.'
            if [[ ${3:-} =~ ^[0-9]{1,10}-[0-9]{1,10}$ ]]; then message="Недоступны исходные версии $3. Проверьте историю хранилища."; fi
            ;;
        SOURCE_ID_CHANGED) message='История не совпадает с ранее привязанным хранилищем.';;
        SOURCE_AUTH) message='1С отклонила вход. Проверьте учётную запись хранилища, а при подключении через серверную базу также пользователя этой базы.';;
        SOURCE_DATABASE_AUTH) message='Серверная база 1С отклонила вход. Проверьте пользователя базы в разделе «Лицензию выдаёт сервер 1С».';;
        SOURCE_DATABASE_UNAVAILABLE) message='С Ubuntu не удалось открыть TCP-соединение с указанным кластером 1С. Проверьте имя сервера и порт в разделе «Лицензию выдаёт сервер 1С».';;
        SOURCE_REPORT_FAILED) message='Конфигуратор не сформировал отчёт об истории хранилища. Точную причину распознать не удалось.';;
        SOURCE_DUMP_FAILED) message='Конфигуратор не выгрузил версию из хранилища. Преобразование в исходники не начиналось.';;
        SOURCE_EXTENSION_REQUIRED) message='Это хранилище расширения. На вкладке «Хранилище 1С» укажите имя расширения из Конфигуратора, сохраните профиль и повторите проверку.';;
        SOURCE_EXTENSION_MISSING) message='Конфигуратор не открыл расширение для чтения хранилища. При использовании серверной базы укажите имя имеющегося в ней расширения, свободного от привязки к хранилищу.';;
        SOURCE_DATABASE_MISSING) message='Кластер не нашёл указанную базу. Проверьте сервер и имя базы в разделе «Лицензию выдаёт сервер 1С».';;
        SOURCE_PLATFORM_MISMATCH) message='Версия платформы на Ubuntu отличается от версии сервера 1С. В параметрах источника выберите версию кластера.';;
        SOURCE_REPOSITORY_UNAVAILABLE) message='С Ubuntu не удалось подключиться к серверу хранилища. Проверьте адрес хранилища и маршрут с Ubuntu.';;
        SOURCE_ACCESS_REQUIRED) message='Введите учётную запись хранилища 1С.';;
        ACCESS_PROFILE_CHANGED) message='Источник или адрес Git изменились. Обновите профиль.';;
        GIT_ACCESS_REQUIRED) message='Сохраните доступ для выбранного адреса Git.';;
        GIT_ACCESS_MODE) message='Проверьте способ подключения и адрес Git.';;
        GIT_CA_INVALID) message='Выберите корректный сертификат CA в формате PEM.';;
        GIT_HOST_KEY_MISMATCH) message='Отпечаток Git-сервера не совпал. Сверьте его с администратором.';;
        GIT_KEY_REQUIRED) message='Создайте ключ доступа к Git на Ubuntu.';;
        GIT_KEY_GENERATE) message='Ubuntu не смогла создать ключ доступа к Git.';;
        SOURCE_PLATFORM) message='Исполняемый файл выбранной версии 1С отсутствует на Ubuntu либо недоступен службе.';;
        SOURCE_PLATFORM_START)
            message='Платформа 1С не создала временную базу. Причину определить не удалось. Сохраните диагностику для администратора.'
            if [[ ${native_create_exit:-} == 255 && ${native_create_display:-} == headless && -z ${native_create_result:-} ]]; then
                message='1С завершилась с кодом 255 при создании временной базы без дисплея. Причина не установлена. Нажмите «Сохранить диагностику».'
            elif [[ ${native_create_exit:-} == 255 && ${native_create_display:-} == xvfb && -z ${native_create_result:-} ]]; then
                message='1С завершилась с кодом 255 до записи результата даже при запуске через Xvfb. Сохраните диагностику для администратора Ubuntu и 1С.'
            fi
            ;;
        SOURCE_PLATFORM_PARAMETERS) message='1С отклонила параметры подключения к временной файловой базе на Ubuntu. Сохраните диагностику. Этот сбой произошёл до обращения к хранилищу.';;
        SOURCE_PLATFORM_DISK) message='Ubuntu сообщает, что закончилось место или превышена квота. Освободите место на диске службы ProjZ.';;
        SOURCE_PLATFORM_PERMISSIONS) message='Ubuntu запретила запись при создании базы. Попросите администратора проверить права учётной записи projz-sync на каталог службы.';;
        SOURCE_LICENSE)
            message='Платформа 1С не получила лицензию в сеансе службы Ubuntu.'
            if [[ -n "${native_extension:-}" && "${native_session_file:-}" == /dev/null ]]; then
                message='Для чтения внешнего расширения во временной файловой базе службе Ubuntu нужна клиентская лицензия 1С. Если лицензию выдаёт только сервер, укажите имя любого уже имеющегося в базе сеанса расширения, свободного от привязки к хранилищу.'
            fi;;
        SOURCE_CONVERTER_MISSING) message='Для подготовки временной базы и разбора CF или CFE нужен ibcmd той же версии на Ubuntu. Установите компонент автономного сервера 1С.';;
        SOURCE_CONVERSION) message='Версия прочитана из хранилища. Утилита ibcmd не смогла развернуть её в исходники во временной папке на Ubuntu.';;
        SOURCE_DISPLAY_REQUIRED) message='Для запуска 1С нужен дисплей. На вкладке «Сервер» раскройте «Дистрибутив платформы 1С», включите Xvfb и нажмите «Подготовить сервер».';;
        SOURCE_LIBRARY_REQUIRED) message='На Ubuntu не хватает системной библиотеки для 1С. Передайте результат проверки администратору Ubuntu.';;
        SOURCE_PLATFORM_TIMEOUT) message='Платформа 1С не завершила проверочный этап за отведённое время.';;
        SOURCE_ARGUMENT_FORMAT) message='Реквизиты содержат кавычку, обратную косую черту или управляющий символ. Проба не передаёт такие реквизиты платформе.';;
        SOURCE_HISTORY|SOURCE_EXPORT) message='Не удалось прочитать исходники или историю хранилища 1С.';;
        HISTORY_IMMUTABLE) message='Начальная граница уже зафиксирована. Для другой схемы создайте профиль.';;
        HISTORY_DISABLE_SCHEDULE) message='Перед проверкой начальной версии отключите расписание этого профиля.';;
        START_PENDING) message='Запуск сохранён. Сервер повторит передачу службе; обновите состояние.';;
        SCHEDULE_PENDING) message='Расписание сохранено. Сервер повторит применение; обновите состояние.';;
        OPERATION_NOT_FOUND) message='Операция не найдена в этом профиле.';;
        LIMIT_EXCEEDED) message='Достигнут лимит профилей или сохранённых запросов.';;
        RESPONSE_TOO_LARGE) message='Ответ превышает допустимый размер. Уменьшите размер страницы.';;
        BUSY) message='Состояние занято другим запросом. Повторите попытку.';;
        *) code=STORAGE_ERROR; message='Не удалось прочитать или надёжно сохранить состояние.';;
    esac
    if [[ ( "$code" == SOURCE_REPORT_FAILED || "$code" == SOURCE_DUMP_FAILED ) && -n ${native_error_summary:-} ]]; then
        message+=" $native_error_summary"
    fi
    if [[ ${native_create_exit:-} =~ ^[0-9]{1,3}$ ]]; then
        message+=" [1cv8 exit=$native_create_exit"
        if [[ ${native_create_result:-} =~ ^-?[0-9]{1,10}$ ]]; then message+=" result=$native_create_result"; fi
        if [[ ${native_create_display:-} =~ ^(headless|xvfb)$ ]]; then message+=" display=$native_create_display"; fi
        if [[ ${native_create_output:-} =~ ^(empty|present)$ ]]; then message+=" output=$native_create_output"; fi
        message+=']'
    fi
    jq -cn --argjson id "$request_id" --arg code "$code" --arg message "$message" --argjson retry "$retryable" \
        '{schemaVersion:2,requestId:$id,ok:false,result:null,error:{code:$code,message:$message,retryable:$retry}}'
    exit 0
}
unexpected_error() { trap - ERR; fail STORAGE_ERROR; }
trap unexpected_error ERR
# All helpers below are installation-owned files, never a path from the request.
source "$script_directory/lib/store.sh"
source "$script_directory/lib/jobs.sh"
source "$script_directory/lib/history.sh"

response_for() {
    jq -cn --argjson id "$request_id" --argjson value "$1" \
        '{schemaVersion:2,requestId:$id,ok:true,result:$value,error:null}'
}
emit() {
    [[ $(printf %s "$1" | wc -c) -lt 262144 ]] || fail RESPONSE_TOO_LARGE
    printf '%s\n' "$1"
}
wire_state() { jq -c 'del(.history,.historyAuthors)' <<<"$state"; }
snapshot() { jq -cn --argjson profile "$profile" --argjson state "$(wire_state)" '{profile:$profile,state:$state}'; }

# Equivalent HTTPS/SSH URL spelling is compared without credentials, standard
# port, a trailing slash or .git. DNS aliases are intentionally not resolved.
repository_key() {
    local remote=$1 protocol authority path host port=
    [[ "$remote" =~ ^(https|ssh)://([^/]+)/([^?#]+)$ ]] || return 1
    protocol=${BASH_REMATCH[1]}; authority=${BASH_REMATCH[2]}; path=${BASH_REMATCH[3]}
    if [[ "$protocol" == ssh && "$authority" == *@* ]]; then
        [[ "${authority%@*}" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
        authority=${authority#*@}
    fi
    [[ "$authority" =~ ^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+)(:([0-9]{1,5}))?$ ]] || return 1
    host=${BASH_REMATCH[1],,}; port=${BASH_REMATCH[3]:-}
    if [[ -n "$port" ]]; then
        port=$((10#$port)); ((port>=1 && port<=65535)) || return 1
        if [[ "$protocol:$port" == https:443 || "$protocol:$port" == ssh:22 ]]; then port=; fi
    fi
    [[ "$path" =~ ^[A-Za-z0-9._~/-]+$ && "$path" != /* && "$path" != *//* ]] || return 1
    [[ "/$path/" != */../* && "/$path/" != */./* ]] || return 1
    path=${path%/}; path=${path%.git}
    [[ -n "$path" ]] || return 1
    printf '%s%s/%s' "$host" "${port:+:$port}" "$path"
}

request=''
if IFS= LC_ALL=C read -r -d '' -n 65537 request; then read_completed=true; else read_completed=false; fi
[[ $(printf %s "$request" | wc -c) -le 65536 ]] || fail REQUEST_TOO_LARGE
[[ "$read_completed" == false ]] || fail INVALID_JSON
request=$(jq -ces 'if length==1 and (.[0]|type=="object") then .[0] else error("invalid") end' <<<"$request" 2>/dev/null) || fail INVALID_JSON
candidate_id=$(jq -r '.requestId // empty' <<<"$request")
if [[ "$candidate_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ && "$candidate_id" != 00000000-0000-0000-0000-000000000000 ]]; then
    request_id=$(jq -cn --arg id "$candidate_id" '$id')
else fail INVALID_REQUEST; fi
jq -e 'keys==["operation","parameters","requestId","schemaVersion"] and (.schemaVersion|type=="number")
    and (.operation|type=="string") and (.parameters|type=="object")' <<<"$request" >/dev/null || fail INVALID_REQUEST
[[ $(jq -r '.schemaVersion' <<<"$request") == 2 ]] || fail UNSUPPORTED_SCHEMA
operation=$(jq -r '.operation' <<<"$request")
case "$operation" in
    access-source-save-sealed|access-database-save-sealed|access-git-save-sealed|access-git-key-sealed)
        operation=${operation%-sealed}
        request=$(jq -c --arg operation "$operation" '.operation=$operation' <<<"$request");;
esac
case "$operation" in doctor|profile-list|profile-save|profile-clone|profile-delete|run-start|run-status|run-log|schedule-set|history-read|history-inspect|history-confirm|history-authors|access-status|access-source-save|access-database-read|access-database-save|access-git-save|access-git-key|access-check|source-trial) ;; *) fail UNKNOWN_OPERATION;; esac
jq -e -f "$script_directory/lib/validate.jq" <<<"$request" >/dev/null 2>&1 || fail INVALID_REQUEST
parameters=$(jq -c '.parameters' <<<"$request")

if [[ "$operation" == profile-save ]]; then
    history_source_endpoint_allowed "$(jq -r '.source.endpoint' <<<"$parameters")" || fail INVALID_REQUEST
    remote=$(jq -r '.target.remote' <<<"$parameters")
    repository=$(repository_key "$remote") || fail INVALID_REQUEST
    branch=$(jq -r '.target.branch' <<<"$parameters")
    git check-ref-format --branch "$branch" >/dev/null 2>&1 || fail INVALID_REQUEST
    time_zone=$(jq -r '.timeZone' <<<"$parameters")
    [[ "$time_zone" =~ ^[A-Za-z0-9_+/-]+$ && "/$time_zone/" != */../* && -f "/usr/share/zoneinfo/$time_zone" ]] || fail INVALID_REQUEST
fi

store_open "${PROJZ_SYNC_ROOT:-/var/lib/projz-sync}"
if [[ "$operation" == access-* ]]; then
    # Access changes replace complete records and never enter the request ledger.
    # Keeping credential digests would expose a way to test guesses after rotation.
    id=$(jq -r '.profileId' <<<"$parameters"); store_load_profile "$id"
    source "$script_directory/lib/access.sh"
    access_control
    emit "$(response_for "$result")"
    exit 0
fi
request_digest=$(jq -Sc 'if .operation=="profile-clone" then del(.parameters.password,.parameters.gitToken) else . end' <<<"$request" | sha256sum | cut -d' ' -f1)
cached=$(jq -c --arg id "$candidate_id" '.requests[$id] // null' <<<"$manifest")
if [[ "$cached" != null ]]; then
    [[ $(jq -r '.digest' <<<"$cached") == "$request_digest" ]] || fail REQUEST_ID_CONFLICT
    if [[ "$operation" == run-start || "$operation" == schedule-set ]]; then
        id=$(jq -r '.profileId' <<<"$parameters")
        store_load_profile "$id"
        if [[ "$operation" == run-start ]]; then jobs_ensure_started "$(jq -r '.response.result.operationId' <<<"$cached")"; else jobs_apply_schedule; fi
    fi
    if [[ "$operation" == profile-clone ]] && jq -e '.response.ok' <<<"$cached" >/dev/null; then
        id=$(jq -r '.response.result.profile.profileId' <<<"$cached"); store_load_profile "$id"; jobs_apply_schedule
    fi
    emit "$(jq -c '.response' <<<"$cached")"
    exit 0
fi
if [[ "$operation" == profile-save || "$operation" == profile-clone || "$operation" == schedule-set || "$operation" == run-start || "$operation" == history-confirm || "$operation" == history-authors ]]; then
    [[ $(jq '.requests|length' <<<"$manifest") -lt 10000 ]] || fail LIMIT_EXCEEDED
fi

case "$operation" in
    profile-clone|profile-delete)
        source "$script_directory/lib/profile-actions.sh"
        if [[ "$operation" == profile-clone ]]; then profile_clone; else profile_delete; fi
        ;;
    doctor)
        systemd=false
        [[ $(cat /proc/1/comm) != systemd ]] || systemd=true
        execution_mode=$(history_execution_mode)
        ready=false; production_ready=false
        if history_provider_ready; then ready=true; fi
        if history_production_ready; then production_ready=true; fi
        tools='{"oneScriptVersion":"","gitsyncVersion":""}'
        if [[ "$store_root" == /var/lib/projz-sync && -f /etc/projz-sync/installation.json ]]; then tools=$(cat /etc/projz-sync/installation.json); fi
        result=$(jq -cn --argjson systemd "$systemd" --arg git "$(git --version)" --arg mode "$execution_mode" --argjson ready "$ready" --argjson verified "$production_ready" --argjson tools "$tools" \
            '{scriptVersion:"0.6.1",schemaVersion:2,executorReady:$ready,systemd:$systemd,gitVersion:$git,
            executionMode:$mode,productionReady:$verified,oneScriptVersion:$tools.oneScriptVersion,gitsyncVersion:$tools.gitsyncVersion,
            capabilities:{runStart:$ready,scheduleEnable:$ready,sourceTrial:true}}')
        ;;
    profile-list)
        result=$(store_list_profiles) || fail STORAGE_ERROR
        ;;
    profile-save)
        id=$(jq -r '.profileId // empty' <<<"$parameters")
        if [[ -n "$id" ]]; then
            store_load_profile "$id"
            if [[ $(jq -r '.target.botEmail // empty' <<<"$profile") != "$(jq -r '.target.botEmail // empty' <<<"$parameters")" ]]; then
                mkdir -p "$store_root/locks"
                exec {publication_lock}>"$store_root/locks/profile-$id.lock"
                flock -n "$publication_lock" || fail BUSY true
            fi
            if jq -e '.transferStarted or .lastExportedVersion>0 or .lastOperationId!=null or .history!=null' <<<"$state" >/dev/null; then
                old_binding=$(jq -c '{endpoint:.source.endpoint,identity:.source.identity,extension:.source.extensionName,timeZone}' <<<"$profile")
                new_binding=$(jq -c '{endpoint:.source.endpoint,identity:.source.identity,extension:.source.extensionName,timeZone}' <<<"$parameters")
                old_repository=$(repository_key "$(jq -r '.target.remote' <<<"$profile")") || fail STORAGE_ERROR
                [[ "$old_binding" == "$new_binding" && "$old_repository" == "$repository" && $(jq -r '.target.branch' <<<"$profile") == "$branch" ]] || fail BINDING_IMMUTABLE
            fi
            schedule=$(jq -c '.schedule' <<<"$profile")
        else
            [[ $(jq '.profiles|length' <<<"$manifest") -lt 50 ]] || fail LIMIT_EXCEEDED
            id=$(cat /proc/sys/kernel/random/uuid)
            schedule='{"enabled":false,"interval":60,"unit":"minutes"}'
            state='{"transferStarted":false,"lastExportedVersion":0,"lastPublishedVersion":0,"lastExportedSha":null,"lastPublishedSha":null,"lastOperationId":null,"status":"needsSetup"}'
            journal='[]'
            operations='{}'
        fi
        # Check all profiles while holding the same lock used for committing.
        saved_state=$state; saved_journal=$journal; saved_operations=$operations
        while IFS= read -r other; do
            [[ "$other" != "$id" ]] || continue
            store_load_profile "$other"
            other_repository=$(repository_key "$(jq -r '.target.remote' <<<"$profile")") || fail STORAGE_ERROR
            [[ "$other_repository" != "$repository" || $(jq -r '.target.branch' <<<"$profile") != "$branch" ]] || fail TARGET_IN_USE
        done < <(jq -r '.profiles|keys[]' <<<"$manifest")
        state=$saved_state; journal=$saved_journal; operations=$saved_operations
        profile=$(jq -c --arg id "$id" --argjson schedule "$schedule" '.profileId=$id | .schedule=$schedule' <<<"$parameters")
        store_append_log PROFILE_SAVED 'Настройки профиля сохранены.'
        store_write_revision "$id"
        result=$(snapshot)
        ;;
    run-status|run-log|run-start|schedule-set)
        id=$(jq -r '.profileId' <<<"$parameters")
        store_load_profile "$id"
        case "$operation" in
            run-start)
                jobs_profile_ready || fail EXECUTOR_NOT_READY
                jobs_reconcile
                jobs_reserve manual
                store_write_revision "$id"
                ;;
            run-status)
                jobs_reconcile
                requested_operation=$(jq -r '.operationId // empty' <<<"$parameters")
                if [[ -n "$requested_operation" ]]; then operation_doc=$(jq -c --arg id "$requested_operation" '.[$id] // null' <<<"$operations"); [[ "$operation_doc" != null ]] || fail OPERATION_NOT_FOUND
                else jobs_current_operation; fi
                jobs_next_run
                result=$(jq -cn --arg id "$id" --argjson state "$(wire_state)" --argjson op "$(jobs_wire_operation)" --argjson next "$next_run" '{profileId:$id,state:$state,operation:$op,nextRunAt:$next}')
                ;;
            run-log)
                cursor=$(jq '.cursor' <<<"$parameters"); limit=$(jq '.limit' <<<"$parameters")
                result=$(jq -c --arg id "$id" --argjson cursor "$cursor" --argjson limit "$limit" '
                    [.[]|select(.sequence>$cursor)] as $tail | $tail[:$limit] as $page |
                    {profileId:$id,entries:$page,nextCursor:($page[-1].sequence // $cursor),hasMore:(($tail|length)>$limit),
                     truncated:($cursor>0 and length>0 and $cursor<(.[0].sequence-1))}' <<<"$journal")
                ;;
            schedule-set)
                if [[ $(jq -r '.enabled' <<<"$parameters") == true ]]; then jobs_profile_ready || fail EXECUTOR_NOT_READY; fi
                profile=$(jq -c --argjson schedule "$(jq -c 'del(.profileId)' <<<"$parameters")" '.schedule=$schedule' <<<"$profile")
                store_append_log SCHEDULE_SAVED 'Настройки расписания сохранены.'
                store_write_revision "$id"
                result=$(snapshot)
                ;;
        esac
        ;;
    history-read|history-inspect|history-confirm|history-authors|source-trial)
        id=$(jq -r '.profileId' <<<"$parameters"); store_load_profile "$id"
        source "$script_directory/lib/history-control.sh"
        history_control
        ;;
esac
response=$(response_for "$result")
[[ $(printf %s "$response" | wc -c) -lt 262144 ]] || fail RESPONSE_TOO_LARGE
if [[ "$operation" == profile-save || "$operation" == profile-clone || "$operation" == profile-delete || "$operation" == schedule-set || "$operation" == run-start || "$operation" == history-confirm || "$operation" == history-authors ]]; then
    store_commit "$response"
fi
if [[ "$operation" == run-start ]]; then jobs_ensure_started "$(jq -r '.operationId' <<<"$result")"; fi
if [[ "$operation" == schedule-set || "$operation" == profile-clone ]]; then jobs_apply_schedule; fi
if [[ "$operation" == profile-delete ]]; then store_finish_deletions; fi
emit "$response"
