# shellcheck shell=bash
# Read the round marker and write an event with the lane's context.

# ── JSON line emit ──────────────────────────────────────────────────────
# Build a JSON object literal via Python (macOS ships python3); this
# guarantees correct escaping for the handoff sha / project name / etc.
# Args are key=value pairs; values are emitted as strings unless they
# match an explicit `int:` / `null:` / `raw:` prefix.
# With AUTORUN_APPEND_TO=<file> the line is appended to that file instead of printed: one write under an exclusive
# flock, so lines written at the same moment (parallel agents ending, parallel dispatches) never interleave.
autorun_emit_jsonl() {
  python3 "$AUTORUN_DIR/event_json.py" "$@"
}

# The rotation now in progress: the intent file when one is pending, else
# the id of the last row in rotations.jsonl (every trigger opens the next
# session under the id it just wrote). Empty on a cold start.
# The round in progress: the intent (a handover just happened), else the
# last row's id, else the cold-start id agent_log.sh minted when the first
# executor of a project (or a lane) was registered before any row existed
# ($STATE_DIR/rotation.current; ignored as soon as a row exists).
autorun_current_rotation_id() {
  local rid=""
  [ -f "$INTENT_FILE" ] && rid=$(head -1 "$INTENT_FILE" | tr -d '[:space:]')
  if [ -z "$rid" ] && [ -f "$ROTATIONS_LOG" ]; then
    rid=$(python3 - "$ROTATIONS_LOG" <<'PY'
import json, sys
last = ""
for line in open(sys.argv[1]):
    line = line.strip()
    if line:
        try:
            last = json.loads(line).get("rotationId") or last
        except json.JSONDecodeError:
            pass
print(last)
PY
)
  fi
  if [ -z "$rid" ] && [ -f "$STATE_DIR/rotation.current" ]; then
    rid=$(head -1 "$STATE_DIR/rotation.current" | tr -d '[:space:]')
  fi
  printf '%s\n' "$rid"
}

# The project's hook after state changed (a dashboard repack, say). Runs
# only when the events log is the production one — a self-test redirecting
# the log must not trigger project side effects. Never fails the caller.
autorun_after_write() {
  [ -n "${ROTATION_AFTER_WRITE_CMD:-}" ] || return 0
  [ "$EVENTS_LOG" = "$EVENTS_LOG_DEFAULT" ] || return 0
  sh -c "$ROTATION_AFTER_WRITE_CMD" >/dev/null 2>&1 || true
}

# Append one event to events.jsonl: kind, the rotation in progress, HEAD at
# this moment, and whatever k=v the caller adds (raw:{...} for nested JSON).
# Schema is append-only: keys are never renamed or removed.
autorun_record_event() {
  local kind=$1 a
  shift
  # run: the token of the gate run this event was written in (adapter_run.sh gate exports ROTATION_GATE_RUN), set
  # here and only here, on gate.* and remote.* kinds; a caller cannot set it
  for a in "$@"; do
    case "$a" in run=*) echo "autorun_record_event: run= is set by the kernel, not by the caller" >&2; return 2 ;; esac
  done
  local -a run_kv=()
  case "$kind" in
    gate.*|remote.*)
      if [[ ${ROTATION_GATE_RUN:-} =~ ^[0-9a-f]{32}$ ]]; then run_kv=("run=$ROTATION_GATE_RUN"); fi ;;
  esac
  # every lane's events say which lane they belong to. Lanes are peers: the one without a directory
  # (the project's first) is named by ROTATION_LANE_NAME in its rotation.conf; unnamed, its rows stay
  # exactly as they were before lanes existed
  local -a lane_kv=()
  local lane_name="${ROTATION_LANE:-${ROTATION_LANE_NAME:-}}"
  [ -z "$lane_name" ] || lane_kv=("lane=$lane_name")
  mkdir -p "$(dirname "$EVENTS_LOG")"
  # id: the event's handle for the pages and rulings that cite it, <ts>-<8 hex>; events before 2.6.0 have none
  local now_ts ref=HEAD head_mode=${AUTORUN_EVENT_HEAD_MODE:-} head
  [ -z "$ROTATION_LANE" ] || ref="${ROTATION_BASE_BRANCH:-HEAD}"
  case "$kind" in
    round.unbundled|round.attributed|agent.start) head_mode=full ;;
  esac
  head=$(autorun_git_head "$head_mode")
  [ "$head_mode/$head" != full/unknown ] || head=""
  now_ts=$(date +%s)
  AUTORUN_APPEND_TO="$EVENTS_LOG" AUTORUN_EVENT_INTENT="$INTENT_FILE" AUTORUN_EVENT_PROJECT="$PROJECT_DIR" \
    AUTORUN_EVENT_VCS="$ROTATION_VCS_BIN" AUTORUN_EVENT_REF="$ref" \
    AUTORUN_EVENT_LANE="${lane_name:-main}" AUTORUN_EVENT_ROTATIONS="$ROTATIONS_LOG" AUTORUN_EVENT_INITIAL="$STATE_DIR/rotation.current" autorun_emit_jsonl \
    "at=$(autorun_now_iso)" \
    "ts=int:$now_ts" \
    "id=$now_ts-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" \
    "kind=$kind" \
    "rotationId=${ROTATION_REVIEW_ROUND-$(autorun_current_rotation_id)}" \
    "head=$head" \
    ${lane_kv[@]+"${lane_kv[@]}"} \
    "$@" \
    ${run_kv[@]+"${run_kv[@]}"} || return
  autorun_after_write
}
