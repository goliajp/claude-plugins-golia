#!/usr/bin/env bash
# `hardev watch` against throwaway projects and a stand-in marspot (fixtures/nudge_cases.py has the cases). exit: 0 every case passed · 1 otherwise
set -u
exec python3 -B "$(cd "$(dirname "$0")" && pwd)/fixtures/nudge_cases.py" "$@"
