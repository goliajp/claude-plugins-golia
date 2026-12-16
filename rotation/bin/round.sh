#!/usr/bin/env bash
# Show the next bundle action for the current lane.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
[ "$#/${1:-}" = 1/next ] || { echo 'usage: hardev round next' >&2; exit 2; }
exec python3 - "$SCRIPT_DIR" "$EVENTS_LOG" "$(autorun_current_rotation_id)" <<'PY'
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from round_state import RoundState
from step_lib import read_events

print(RoundState(read_events(sys.argv[2])).next_action(sys.argv[3]))
PY
