#!/usr/bin/env bash
# Manage the current lane's bundle binding and historical attribution.
#
# usage: round.sh next | prompt
#        round.sh bind <bundle> [--n <n>]
#        round.sh bind --none merge|repair|close-only [--for <bundle>] <text...>
#        round.sh attribute <rid> <bundle> --basis <text...>
set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"

usage() {
  echo 'usage: hardev round next | prompt | bind BUNDLE [--n N] | bind --none merge|repair|close-only [--for BUNDLE] TEXT | attribute RID BUNDLE --basis TEXT' >&2
  exit 2
}
payload() {
  python3 - "$@" <<'PY'
import json
import sys

print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2])), ensure_ascii=False))
PY
}

verb=${1:-}
[ "$#" -gt 0 ] || usage
shift
case "$verb" in
  next|prompt)
    [ "$#" -eq 0 ] || usage
    exec python3 "$SCRIPT_DIR/round_view.py" "$verb" "$EVENTS_LOG" "$(autorun_current_rotation_id)" "$(dirname "$CLAUDE_DIR")"
    ;;
  bind)
    [ "$#" -gt 0 ] || usage
    [ "$1" = --none ] || HARDEV_LITERAL_ARGS="$LITERAL_ARGS" exec bash "$SCRIPT_DIR/bundle.sh" bind "$@"
    [ "$#" -ge 3 ] && [ "$1" = --none ] || usage
    kind=$2; shift 2
    case "$kind" in
      repair) [ "$#" -ge 3 ] && [ "$1" = --for ] && [ -n "$2" ] || usage
        bundle=$2; shift 2
        body=$(payload kind "$kind" for "$bundle" text "$*") ;;
      merge|close-only)
        [ "$1" != --for ] || usage
        body=$(payload kind "$kind" text "$*") ;;
      *) usage ;;
    esac
    [ -n "$*" ] || usage
    refuse_options "$1"
    autorun_record_event round.unbundled "round=raw:$body"
    ;;
  attribute)
    [ "$#" -ge 4 ] && [ "$3" = --basis ] || usage
    rid=$1; bundle=$2; shift 3
    refuse_options "$rid" "$bundle" "${1:-}"
    [ -n "$rid" ] && [ -n "$bundle" ] && [ -n "$*" ] || usage
    body=$(payload rid "$rid" bundle "$bundle" basis "$*")
    autorun_record_event round.attributed "round=raw:$body"
    ;;
  *) usage ;;
esac
