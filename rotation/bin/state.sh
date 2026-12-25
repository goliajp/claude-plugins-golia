#!/usr/bin/env bash
#
# rotation kernel — the control page of a layer, computed from the frozen plan files and the events (state_lib.py).
#
#   state.sh rotation [--bundle B --n N] [--json] [--write]   the round plan the lane's last rplan.start bound
#   state.sh bundle [B] [--json] [--write]                    its bundle
#   state.sh plan [--json] [--write]                          the project plan and every bundle of every lane
#
# exit: 0 · 1 nothing to show · 2 usage

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
ROTATION_CLAUDE_DIR="$CLAUDE_DIR" ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}" \
  ROTATION_WINDOW_LOGS="$(autorun_window_logs)" ROTATION_REPO="${ROTATION_REPO:-$PROJECT_DIR}" \
  HARDEV_LITERAL_ARGS="$LITERAL_ARGS" exec python3 "$SCRIPT_DIR/state_lib.py" "$@"
