#!/usr/bin/env bash
set -euo pipefail

TMP_KNOWN_HOSTS="$(mktemp)"
cleanup() {
    rm -f "$TMP_KNOWN_HOSTS"
}
trap cleanup EXIT INT TERM

exec ssh \
    -p 2222 \
    -o UserKnownHostsFile="$TMP_KNOWN_HOSTS" \
    -o StrictHostKeyChecking=accept-new \
    -o LogLevel=ERROR \
    boxd@127.0.0.1 "$@"
