#!/usr/bin/env bash
# Record acceptance of a replacement lane tag after merge and manager verification.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
[ "$#" -eq 5 ] && [ "$2" = --replaces ] && [ "$4" = --rid ] || {
  echo 'usage: hardev lane accept TAG --replaces RETURNED_TAG --rid MERGING_ROUND' >&2
  exit 2
}
export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
export ROTATION_BUNDLE_VCS="$ROTATION_VCS_BIN"
data=$(python3 - "$3" "$5" <<'PY'
import json
import os
import sys

session = os.environ.get("CLAUDE_CODE_SESSION_ID")
if not session and os.environ.get("CODEX_THREAD_ID"):
    session = "codex:" + os.environ["CODEX_THREAD_ID"]
print(json.dumps(dict(replaces=sys.argv[1], rid=sys.argv[2], managerSession=session)))
PY
)
AUTORUN_EVENT_HEAD_MODE=full autorun_record_event lane.accepted "tag=$1" "acceptance=raw:$data"
