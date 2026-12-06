#!/usr/bin/env bash

platform_latest_version() {
    local directory version
    for directory in /opt/1cv8/x86_64/8.3.*; do
        [[ -f "$directory/1cv8" && -x "$directory/1cv8" ]] || continue
        version=${directory##*/}
        if [[ "$version" =~ ^8\.3\.[0-9]{1,4}\.[0-9]{1,6}$ ]]; then
            printf '%s\n' "$version"
        fi
    done | LC_ALL=C sort -V | tail -n 1
}

platform_history_ready() {
    local version=$1 binary
    if [[ "$version" == 8.3 ]]; then version=$(platform_latest_version); fi
    [[ "$version" =~ ^8\.3\.([0-9]{1,4})\.[0-9]{1,6}$ ]] || return 1
    # Earlier versions omit // comment lines in repository reports.
    ((10#${BASH_REMATCH[1]} >= 17)) || return 1
    binary="/opt/1cv8/x86_64/$version/1cv8"
    [[ -f "$binary" && -x "$binary" && ! -L "$binary" && $(stat -c %u "$binary") == 0 &&
       -x /usr/bin/python3 && -r /opt/projz-sync/current/lib/history-report.py ]]
}
