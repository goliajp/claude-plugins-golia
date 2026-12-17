#!/usr/bin/env bash
#
# rotation kernel — correct a lane's return. The checks run in the event writer, under the log's lock
# (return_append.py); each command takes the tag's latest unsettled return.
#
#   lane_return.sh withdraw TAG --basis TEXT       the merging lane that recorded the return takes it back:
#                                                   event lane.return.withdrawn, and an inbox row
#   lane_return.sh move TAG --to BUNDLE --basis TEXT
#                                                   the tag's own lane charges the return to BUNDLE (a v2 bundle):
#                                                   event lane.return.moved; needs ROTATION_BUNDLE_MODE observe|enforce
#
# exit: 0 written, or nothing to do · 2 usage, manager, or the mode is unset · 3 refused

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERB=${1:-}
[ "$#" -eq 0 ] || shift
usage() {
  case "$VERB" in
    move) echo 'usage: hardev [--lane LANE] lane move-return TAG --to BUNDLE --basis TEXT' >&2 ;;
    *) echo 'usage: hardev [--lane LANE] lane withdraw TAG --basis TEXT' >&2 ;;
  esac
  exit 2
}
case "$VERB" in
  withdraw) [ "$#" -eq 3 ] && [ "$2" = --basis ] && [ -n "$3" ] || usage; BASIS=$3 ;;
  move) [ "$#" -eq 5 ] && [ "$2" = --to ] && [ -n "$3" ] && [ "$4" = --basis ] && [ -n "$5" ] || usage; TO=$3; BASIS=$5 ;;
  *) usage ;;
esac
TAG=$1
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"
export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
export ROTATION_BUNDLE_VCS="$ROTATION_VCS_BIN"
js() { python3 -c 'import json,sys; it=iter(sys.argv[1:]); print(json.dumps(dict(zip(it, it)), ensure_ascii=False))' "$@"; }

if [ "$VERB" = withdraw ]; then
  id=$(ROTATION_CAPTURE_RETURN=1 autorun_record_event lane.return.withdrawn "tag=$TAG" \
    "withdrawal=raw:$(js basis "$BASIS")") || exit
  [ -n "$id" ] || exit 0
  tag_lane=$(printf '%s' "$TAG" | cut -d/ -f2)
  row="| $(date +%F) | $TAG return withdrawn · $BASIS | .claude/rotation-lanes/$tag_lane/handoff.md |"
  at=$(autorun_inbox_insert "$row") || { echo "lane withdraw: event $id written; writing $INBOX_FILE failed" >&2; exit 1; }
  echo "lane withdraw: event lane.return.withdrawn $id → $EVENTS_LOG"
  echo "lane withdraw: inbox $INBOX_FILE:$at $row"
  echo "LANE RETURN WITHDRAWN $TAG"
  exit 0
fi

case "${ROTATION_BUNDLE_MODE:-}" in
  observe|enforce) ;;
  *) echo "lane move-return: lane $ROTATION_LANE_LABEL has ROTATION_BUNDLE_MODE unset; returns are attributed to bundles only in observe or enforce. Set it in $PROJECT_ROTATION_DIR/rotation.conf first" >&2
     exit 2 ;;
esac
id=$(ROTATION_CAPTURE_RETURN=1 autorun_record_event lane.return.moved "tag=$TAG" \
  "move=raw:$(js to "$TO" basis "$BASIS")") || exit
[ -n "$id" ] || { echo "lane move-return: the return of $TAG is already held by $TO"; exit 0; }
echo "lane move-return: event lane.return.moved $id → $EVENTS_LOG"
echo "LANE RETURN MOVED $TAG → $TO"
