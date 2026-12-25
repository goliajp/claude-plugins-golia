#!/usr/bin/env bash
# `hardev next` and `hardev watch` on lanes with ROTATION_BUNDLE_MODE set (fixtures/next_bundle_cases.py has the cases). exit: 0 every case passed · 1 otherwise
set -u
exec python3 -B "$(cd "$(dirname "$0")" && pwd)/fixtures/next_bundle_cases.py" "$@"
