#!/usr/bin/env bash
set -eu
[[ "$1" == get ]] || exit 0
protocol=''
while IFS= read -r line && [[ -n "$line" ]]; do
    if [[ "$line" == protocol=* ]]; then protocol=${line#protocol=}; fi
done
[[ "$protocol" == https && -n "${PROJZ_GIT_CREDENTIAL:-}" ]] || exit 0
jq -er 'select(all(.username,.token; type=="string" and length>0 and (test("[\u0000-\u001f\u007f]")|not))) |
    "username=" + .username, "password=" + .token' "$PROJZ_GIT_CREDENTIAL"
