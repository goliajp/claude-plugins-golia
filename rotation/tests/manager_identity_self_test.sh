#!/usr/bin/env bash
# Exercise receipts and manager decisions through the installed command routes.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 -B "$HERE/fixtures/manager_identity_cases.py" "$HERE/../bin"
