#!/usr/bin/env bash
# `hardev next` against throwaway projects (fixtures/next_cases.py has the cases). exit: 0 every case passed · 1 otherwise
set -u
exec python3 -B "$(cd "$(dirname "$0")" && pwd)/fixtures/next_cases.py" "$@"
