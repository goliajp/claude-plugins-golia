#!/usr/bin/env bash
# Exercise receipts and manager decisions through the installed command routes.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
exec python3 -B "$HERE/fixtures/manager_identity_cases.py" "$HERE/../bin"
