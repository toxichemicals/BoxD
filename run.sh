#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR=./scripts/
exec "$SCRIPT_DIR/setup.sh" --qemu "$@"
