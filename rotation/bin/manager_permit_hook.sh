#!/usr/bin/env bash
# A receipt records command provenance while leaving Bash permissions to the caller.
exec python3 -B "$(dirname "$0")/manager_permit.py" hook
