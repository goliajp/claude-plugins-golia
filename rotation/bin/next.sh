#!/usr/bin/env bash
#
# Whose move it is on this lane and which one (next_lib.py has the order). Read-only; works on the events of a project
# pinned to an older kernel.
#
# usage: next.sh [--owner PANE] [--manager PANE] [--json]
#   --owner    judge as if the lane were on the watch list with this owner (hardev watch add)
#   --manager  the pane or label of its manager, for a helper whose name does not say so
#
# exit: 0 · 1 marspot does not answer · 2 usage

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"

export ROTATION_PROJECT_DIR="$PROJECT_DIR" ROTATION_LANE
export ROTATION_REPO="${ROTATION_REPO:-$PROJECT_DIR}"
export ROTATION_EVENTS_LOG="$EVENTS_LOG"
export ROTATION_ROTATIONS_LOG="$ROTATIONS_LOG"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
export ROTATION_MANAGER_ACTIVE="${ROTATION_MANAGER_ACTIVE:-$MANAGER_ACTIVE_FILE}"
export ROTATION_AGENT_ORIGIN_PATTERN="$AGENT_ORIGIN_PATTERN"
export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"
export ROTATION_RECOVER_MARKER="$(autorun_current_rotation_id)"
export ROTATION_LANES_KNOWN="$(autorun_lanes | cut -d'|' -f1 | tr '\n' ' ')"
# the answer must not depend on who asks, only whether it is told that the move is its own
export ROTATION_NEXT_ASKER="${CODEX_THREAD_ID:-${CLAUDE_CODE_SESSION_ID:-}}"
unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID ROTATION_AGENT_FAMILY
exec python3 -B "$SCRIPT_DIR/next_lib.py" "$@"
