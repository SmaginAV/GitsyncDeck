#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fail() { exit 1; }
source "$script_directory/lib/store.sh"
source "$script_directory/lib/jobs.sh"
source "$script_directory/lib/history.sh"

store_open /var/lib/projz-sync
ids=$(jq -r '.profiles|keys[]' <<<"$manifest")
store_close
while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    # Isolate one damaged profile so the other profiles can recover.
    (
        store_open /var/lib/projz-sync; store_load_profile "$id"
        jobs_reconcile; jobs_current_operation
        pending=false
        if [[ "$operation_doc" != null ]] && jq -e '.status=="queued" or .status=="interrupted"' <<<"$operation_doc" >/dev/null; then pending=true; fi
        ready=false; jobs_profile_ready && ready=true
        if [[ "$pending" == true && "$ready" == true ]] && ! jobs_unit_active "$id"; then
            # Keep the reservation locked until systemd accepts this exact start.
            jobs_dispatch start "$id" || printf 'Could not dispatch pending profile %s\n' "$id" >&2
        fi
        jobs_apply_schedule
        store_close
        history_maintain_cache
    ) || true
done <<<"$ids"
