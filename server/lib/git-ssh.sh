#!/usr/bin/env bash
set -eu
exec /usr/bin/ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
    -o IdentitiesOnly=yes -o "UserKnownHostsFile=$PROJZ_GIT_HOSTS" -i "$PROJZ_GIT_KEY" "$@"
