#!/usr/bin/env bash
# refuse ordinary subagent calls to the manager's ruling command
. "$(dirname "$0")/help.sh" || exit 1
(at_most 0 "$@") || exit 1
exec python3 "$(dirname "$0")/ruling_command.py"
