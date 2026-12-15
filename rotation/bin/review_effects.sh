# shellcheck shell=bash

autorun_record_with_review_receipt() {
  review_receipt=
  case "$1" in
    review.result|agent.verified|agent.deviation|agent.unverified)
      review_receipt=$(ROTATION_CAPTURE_REVIEW_RECEIPT=1 autorun_record_event "$@") ;;
    *) autorun_record_event "$@" ;;
  esac
}

autorun_arbitrate_review() {
  [ -n "$review_receipt" ] || return 0
  python3 - "$SCRIPT_DIR/arbiter.sh" "$review_receipt" >&2 <<'PY' || true
import json, os, sys
round_id, step, attempt, result = json.loads(sys.argv[2])
os.environ.update(ROTATION_ARBITER_EXPECTED_ROUND=round_id, ROTATION_ARBITER_EXPECTED_TRY=str(attempt),
                  ROTATION_ARBITER_EXPECTED_RESULT=result)
os.execvp("bash", ["bash", sys.argv[1], "--step", step])
PY
}

autorun_arbitrate_debug_result() {
  local a sid
  for a in "$@"; do
    case "$a" in debug=raw:*)
      sid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("step") or "")' "${a#*=raw:}")
      ROTATION_ARBITER_EXPECTED_ROUND=${ROTATION_REVIEW_ROUND:-} bash "$SCRIPT_DIR/arbiter.sh" --step "$sid" >&2 || true ;;
    esac
  done
}
