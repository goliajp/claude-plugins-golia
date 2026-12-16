#!/usr/bin/env bash
# refuse ordinary subagent calls to the manager's ruling command
exec python3 "$(dirname "$0")/ruling_command.py"
