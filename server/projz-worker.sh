#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ulimit -c 0
export TMPDIR=/dev/shm
export LC_ALL=C.UTF-8
export HOME=/var/lib/projz-sync
export PROJZ_SYNC_ROOT=/var/lib/projz-sync
script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fail() { exit 1; }
source "$script_directory/lib/store.sh"
source "$script_directory/lib/jobs.sh"
source "$script_directory/lib/history.sh"
[[ $# == 1 && "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || exit 2
id=$1
[[ $(id -un) == projz-sync ]] || exit 3
store_open "$PROJZ_SYNC_ROOT"
store_load_profile "$id"
jobs_reserve timer
op_id=$(jq -r '.operationId' <<<"$operation_doc")
operation_doc=$(jq -c --arg boot "$(cat /proc/sys/kernel/random/boot_id)" '.status="queued" | .stage="waitingForSource" | .bootId=$boot' <<<"$operation_doc")
state=$(jq -c '.status="queued"' <<<"$state")
jobs_save_operation
store_write_revision "$id"; store_flush
source_key=$(jq -r '.source.identity' <<<"$profile" | sha256sum | cut -d' ' -f1)
store_close
mkdir -p "$PROJZ_SYNC_ROOT/locks"
# Every worker acquires source, then profile, and never waits with store.lock held.
exec {source_lock}>"$PROJZ_SYNC_ROOT/locks/source-$source_key.lock"
flock "$source_lock"
exec {profile_lock}>"$PROJZ_SYNC_ROOT/locks/profile-$id.lock"
flock "$profile_lock"
profile_cleanup_staging "$PROJZ_SYNC_ROOT/profiles/$id"
store_open "$PROJZ_SYNC_ROOT"; store_load_profile "$id"; jobs_current_operation
[[ $(jq -r '.operationId' <<<"$operation_doc") == "$op_id" ]] || exit 4
operation_doc=$(jq -c --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg boot "$(cat /proc/sys/kernel/random/boot_id)" --arg invocation "${INVOCATION_ID:-}" \
    '.status="running" | .stage="checking" | .startedAt=$time | .finishedAt=null | .bootId=$boot | .invocationId=$invocation | .errorCode=null | .message=null' <<<"$operation_doc")
state=$(jq -c '.status="running"' <<<"$state")
jobs_save_operation
store_append_log RUN_STARTED 'Исполнитель начал работу без прав root.' "$op_id"
store_write_revision "$id"; store_flush
store_close
exit_code=0
outcome=''
history_detail=''
history_result=$(mktemp "$PROJZ_SYNC_ROOT/profiles/$id/.history-result.XXXXXXXX")
(
    fail() {
        local detail=${3:-}
        if [[ $1 == SOURCE_DUMP_FAILED && ${version:-} =~ ^[1-9][0-9]{0,9}$ ]]; then detail=$version; fi
        printf '%s\t%s\n' "$1" "$detail" >"$history_result"
        exit 1
    }
    trap 'fail HISTORY_INTERNAL' ERR
    trap history_cleanup EXIT
    history_provider_ready || fail EXECUTOR_NOT_READY
    history_run >"$history_result"
) </dev/null >/dev/null 2>&1 &
history_pid=$!
wait "$history_pid" || exit_code=$?
IFS=$'\t' read -r outcome history_detail <"$history_result" || true
rm -f -- "$history_result"
store_open "$PROJZ_SYNC_ROOT"; store_load_profile "$id"; jobs_current_operation
[[ $(jq -r '.operationId' <<<"$operation_doc") == "$op_id" ]] || exit 5
if [[ "$exit_code" == 0 && "$outcome" =~ ^(published|noChanges)$ ]]; then
    message='Новых версий нет.'
    [[ "$outcome" != published ]] || message='Удалённая ветка Git подтверждена.'
    state=$(jq -c --arg result "$outcome" '.status=$result' <<<"$state")
    operation_doc=$(jq -c --arg stage "$outcome" --arg message "$message" '.status="completed" | .stage=$stage | .errorCode=null | .message=$message' <<<"$operation_doc")
    store_append_log HISTORY_COMPLETED "$message" "$op_id"
else
    exit_code=1
    code=$outcome
    case "$code" in
            CREDENTIAL_STORE_ERROR) message='Не удалось открыть защищённое хранилище реквизитов. Выполните «Подготовить сервер».';;
            GIT_AUTH) message='Git отклонил учётные данные.';;
            GIT_ACCESS_REQUIRED) message='Сохраните доступ к выбранному репозиторию Git.';;
            GIT_TRUST) message='Не удалось подтвердить сертификат или ключ Git-сервера.';;
            GIT_UNAVAILABLE|GIT_NOT_CONFIRMED) message='Git не подтвердил отправку. Сервер повторит отправку сохранённых коммитов.';;
            GIT_PUSH_TIMEOUT) message='Истекли 30 минут на одну отправку в Git. Коммиты сохранены. Проверьте скорость передачи с Ubuntu и время обработки запроса на GitLab.';;
            GIT_PUSH_STALLED) message='Git остановил отправку по низкой скорости HTTP. Коммиты сохранены. Проверьте соединение и прокси между Ubuntu и GitLab.';;
            GIT_PUSH_SIZE) message='Сервер отклонил размер запроса (HTTP 413). Проверьте лимит размера push в GitLab и лимит тела запроса на прокси. Коммиты сохранены.';;
            GIT_PUSH_GATEWAY) message='При отправке получен HTTP 502, 503 или 504. Проверьте журналы GitLab и прокси за время отправки. Коммиты сохранены.';;
            GIT_BRANCH_CHANGED) message='Удалённая ветка изменилась. Проверьте её перед повтором.';;
            GIT_BRANCH_EXISTS) message='Выберите продолжение существующей выгрузки либо новую ветку.';;
            GIT_INITIAL_BRANCH) message='GitLab отклонил создание первой ветки. Проверьте, что сохранённый в этом профиле доступ разрешает первую отправку в основную ветку проекта.';;
            GIT_PROTECTED_BRANCH) message='GitLab отклонил запись в защищённую ветку. Проверьте Allowed to push and merge для этой ветки и учётной записи выгрузки.';;
            GIT_PROJECT_WRITE) message='GitLab запретил запись в проект. Проверьте роль учётной записи выгрузки в этом проекте и право записи в репозиторий.';;
            GIT_COMMITTER_EMAIL) message='GitLab отклонил email создателя коммита. Сверьте «Email бота» на вкладке GitLab с адресом учётной записи выгрузки.';;
            GIT_AUTHOR_EMAIL) message='GitLab отклонил email автора коммита. Для публикации от бота укажите его адрес на вкладке GitLab и сохраните профиль.';;
            GIT_SIGNATURE_REQUIRED) message='GitLab требует подпись коммитов. Подготовленные коммиты выгрузки не подписаны. Проверьте правило подписи в Push rules проекта.';;
            GIT_COMMIT_MESSAGE) message='GitLab отклонил текст сообщения коммита. Сверьте шаблон в Push rules проекта с форматом «Версия N. Комментарий».';;
            GIT_FILE_SIZE) message='GitLab сообщил о превышении ограничения на размер файла. Проверьте лимит для репозитория и правила проекта.';;
            GIT_HOOK_DECLINED) message='Сервер Git отклонил отправку при проверке pre-receive. Правило распознать не удалось. Проверьте журнал GitLab по проекту, ветке и времени операции.';;
            GIT_WRITE_DENIED) message='Сервер Git отклонил запись в ветку. Проверьте причину в журнале GitLab по времени операции.';;
            SOURCE_AUTH) message='Хранилище 1С отклонило доступ.';;
            SOURCE_ARGUMENT_FORMAT) message='Реквизиты 1С содержат символ, который нельзя передать в командном файле.';;
            SOURCE_DUMP_FAILED)
                message='Конфигуратор не выгрузил версию из хранилища.'
                if [[ "$history_detail" =~ ^[1-9][0-9]{0,9}$ ]]; then
                    message="Конфигуратор не выгрузил версию $history_detail из хранилища. Эту версию можно проверить кнопкой «Пробная выгрузка без отправки»."
                fi;;
            SOURCE_REPORT_FAILED|SOURCE_DATABASE_AUTH|SOURCE_DATABASE_MISSING|SOURCE_DATABASE_UNAVAILABLE|SOURCE_REPOSITORY_UNAVAILABLE|SOURCE_PLATFORM_MISMATCH|SOURCE_DISPLAY_REQUIRED|SOURCE_EXTENSION_MISSING|SOURCE_EXTENSION_REQUIRED|SOURCE_PLATFORM_START|SOURCE_PLATFORM_PARAMETERS|SOURCE_PLATFORM_DISK|SOURCE_PLATFORM_PERMISSIONS|SOURCE_LICENSE|SOURCE_LIBRARY_REQUIRED|SOURCE_PLATFORM_TIMEOUT)
                message='Ошибка пакетного запуска 1С. Подробности доступны на вкладке «Хранилище 1С» по кнопке «Проверить доступ к 1С».';;
            SOURCE_CONVERSION|SOURCE_CONVERTER_MISSING) message='Не удалось развернуть версию в исходники. Проверьте её кнопкой «Пробная выгрузка без отправки».';;
            SOURCE_ACCESS_REQUIRED) message='Сохраните доступ к выбранному хранилищу 1С.';;
            SOURCE_GAP|SOURCE_VERSION_MISSING)
                message='Не все версии диапазона доступны в исходном хранилище.'
                if [[ "$history_detail" =~ ^[0-9]{1,10}-[0-9]{1,10}$ ]]; then message="Недоступны исходные версии $history_detail. Проверьте историю хранилища."; fi
                ;;
            SOURCE_ID_CHANGED) message='История уже привязанного хранилища изменилась.';;
            SOURCE_PLATFORM) message='Для выбранной версии 1С не подтверждена совместимость экспорта на Ubuntu.';;
            SOURCE_HISTORY) message='Не удалось прочитать номера, авторов и даты из отчёта об истории 1С.';;
            SOURCE_EXPORT|SOURCE_AUTHOR|SOURCE_TIME) message='Не удалось получить или разобрать данные исходной версии.';;
            EXECUTOR_NOT_READY) message='Платформа и доступ к реальному хранилищу ещё не проверены.';;
            GIT_HISTORY|GIT_FAILED) message='Не удалось подтвердить согласованное состояние Git.';;
            *) code=HISTORY_INTERNAL; message='Не удалось завершить обработку истории. Проверьте состояние профиля.';;
    esac
    stage=failed; state_status=error
    if jq -e '.lastExportedVersion>.lastPublishedVersion' <<<"$state" >/dev/null; then stage=awaitingPublication; state_status=awaitingPublication; fi
    operation_doc=$(jq -c --arg code "$code" --arg message "$message" --arg stage "$stage" '.status="failed" | .stage=$stage | .errorCode=$code | .message=$message' <<<"$operation_doc")
    state=$(jq -c --arg s "$state_status" '.status=$s' <<<"$state")
    store_append_log "$code" "$message" "$op_id"
fi
operation_doc=$(jq -c --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.finishedAt=$time' <<<"$operation_doc")
jobs_save_operation
store_write_revision "$id"; store_flush
exit "$exit_code"
