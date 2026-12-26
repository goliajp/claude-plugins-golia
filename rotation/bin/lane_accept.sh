#!/usr/bin/env bash
# Record acceptance of a replacement lane tag after merge and manager verification.
#
# usage: lane_accept.sh <tag> --replaces <returned tag> --rid <merging round>
# exit: 0 recorded · 2 usage, or refused
set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
[ "$#" -eq 5 ] && [ "$2" = --replaces ] && [ "$4" = --rid ] || {
  echo 'usage: hardev lane accept TAG --replaces RETURNED_TAG --rid MERGING_ROUND' >&2
  exit 2
}
refuse_options "$1" "$3" "$5"
export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
export ROTATION_BUNDLE_VCS="$ROTATION_VCS_BIN"
# the source lane's own mode decides whether its ready head must carry a reading
source_lane=$(printf '%s' "$3" | cut -d/ -f2)
case "$source_lane" in ''|*[!a-z0-9-]*) source_lane="" ;; esac
[ -n "$source_lane" ] && [ -f "$CLAUDE_DIR/rotation-lanes/$source_lane/rotation.conf" ] || source_lane=""
# a lane whose configuration cannot be read is refused: read as "no mode", its enforce check would be skipped
ROTATION_SOURCE_BUNDLE_MODE=$(env -u ROTATION_STATE_DIR -u ROTATION_CONF -u ROTATION_PROJECT_SH -u ROTATION_EVENTS_LOG \
  -u ROTATION_ROTATIONS_LOG -u HARDEV_EVENTS_LOG -u HARDEV_ROTATIONS_LOG -u ROTATION_MANAGER_ACTIVE -u ROTATION_REPO \
  -u ROTATION_BUNDLE_MODE -u ROTATION_CONF_ERROR ROTATION_LANE="$source_lane" ROTATION_PROJECT_DIR="$PROJECT_DIR" \
  bash -c '. "$1/lib.sh" >/dev/null || exit 1
    [ -z "${ROTATION_CONF_ERROR:-}" ] || { printf "%s\n" "$ROTATION_CONF_ERROR" >&2; exit 1; }
    printf "%s" "${ROTATION_BUNDLE_MODE:-}"' _ "$SCRIPT_DIR" </dev/null) || {
  echo "lane accept: cannot read the bundle mode of lane ${source_lane:-?} (its rotation.conf or project.sh); fix it and run again" >&2
  exit 2
}
export ROTATION_SOURCE_BUNDLE_MODE
data=$(PYTHONPATH="$SCRIPT_DIR" python3 -B - "$3" "$5" <<'PY'
import json
import sys

from manager_auth import caller_session

print(json.dumps(dict(replaces=sys.argv[1], rid=sys.argv[2], managerSession=caller_session())))
PY
)
AUTORUN_EVENT_HEAD_MODE=full autorun_record_event lane.accepted "tag=$1" "acceptance=raw:$data"
