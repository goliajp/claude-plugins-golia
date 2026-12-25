#!/usr/bin/env bash
# A receipt records command provenance while leaving Bash permissions to the caller.
. "$(dirname "$0")/help.sh" || exit 1
(at_most 0 "$@") || exit 1
exec python3 -B "$(dirname "$0")/manager_permit.py" hook
