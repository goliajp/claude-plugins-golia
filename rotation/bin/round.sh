#!/usr/bin/env bash
# Manage the current lane's bundle binding and historical attribution.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() {
  echo 'usage: hardev round next | bind BUNDLE [--n N] | bind --none merge|repair|close-only [--for BUNDLE] TEXT | attribute RID BUNDLE --basis TEXT' >&2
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
  next)
    [ "$#" -eq 0 ] || usage
    exec python3 - "$SCRIPT_DIR" "$EVENTS_LOG" "$(autorun_current_rotation_id)" <<'PY'
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from round_state import RoundState
from step_lib import read_events

print(RoundState(read_events(sys.argv[2])).next_action(sys.argv[3]))
PY
    ;;
  bind)
    [ "$#" -gt 0 ] || usage
    [ "$1" = --none ] || exec bash "$SCRIPT_DIR/bundle.sh" bind "$@"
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
    autorun_record_event round.unbundled "round=raw:$body"
    ;;
  attribute)
    [ "$#" -ge 4 ] && [ "$3" = --basis ] || usage
    rid=$1; bundle=$2; shift 3
    [ -n "$rid" ] && [ -n "$bundle" ] && [ -n "$*" ] || usage
    body=$(payload rid "$rid" bundle "$bundle" basis "$*")
    autorun_record_event round.attributed "round=raw:$body"
    ;;
  *) usage ;;
esac
