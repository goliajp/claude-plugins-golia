#!/usr/bin/env bash
#
# rotation kernel — record a rotation.
#
# Usage:
#   trigger.sh              # default: manual
#   trigger.sh manual       # operator-initiated; needs an interactive terminal
#   trigger.sh self         # agent-self-initiated, gated by trig_gate.sh
#
# Effect:
#   1. `self` runs trig_gate.sh (TRIG-1..7); a FAIL blocks the trigger.
#   2. Reaps every stray child shell of this session (kill_stray_shells.sh).
#   3. Generates a unique rotation_id, writes it to .claude/autorun-intent.
#   4. Appends a schema-stable JSON line to rotations.jsonl, carrying the
#      effective rotation.conf values and the file's sha256; archives the
#      handoff the next session starts from under the new id.
#
# `manual` is the operator's override and only the operator has a
# terminal: without one on stdin it refuses (exit 3), so a model's shell
# cannot take this path.
#
# exit: 0 triggered · 1 blocked by the gate or the reaper · 2 usage /
#       configuration · 3 manual without a terminal

set -u
. "$(dirname "$0")/help.sh" || exit 1
at_most 1 "$@"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

TRIGGER="${1:-manual}"
case "$TRIGGER" in
  self|manual|hook|daemon) ;;
  *)
    echo "trigger.sh: unknown trigger source '$TRIGGER'" >&2
    echo "  expected: self | manual | hook | daemon" >&2
    exit 2
    ;;
esac

# .claude/ must exist (handoff lives there too); fail loud if not.
if [ ! -d "$CLAUDE_DIR" ]; then
  echo "trigger.sh: $CLAUDE_DIR not found — is this a project with a .claude directory?" >&2
  exit 2
fi
if [ -n "$ROTATION_CONF_ERROR" ]; then
  echo "trigger.sh: $ROTATION_CONF_ERROR" >&2
  exit 2
fi

if [ "$TRIGGER" = "manual" ] && [ ! -t 0 ]; then
  echo "trigger.sh: manual needs an interactive terminal on stdin (the operator's override is not a path for a model's shell)" >&2
  exit 3
fi

# TRIG-1..7 pre-gate. Only self-triggered rotations are gated — manual is
# the operator's override path. See README → "TRIG-1..7 spec".
if [ "$TRIGGER" = "self" ]; then
  gate_out=$("$SCRIPT_DIR/trig_gate.sh" 2>&1)
  gate_rc=$?
  printf '%s\n' "$gate_out"
  gate_failed=$(printf '%s\n' "$gate_out" | grep -oE '^TRIG-[0-9]+ FAIL' | cut -d' ' -f1 | paste -sd, - )
  # gates in observe mode that would have failed: recorded, not enforced
  gate_observed=$(printf '%s\n' "$gate_out" | grep -oE '^TRIG-[0-9]+ OBSERVE' | cut -d' ' -f1 | paste -sd, - )
  autorun_record_event trigger.result \
    "trig=raw:$(python3 -c 'import json,sys; print(json.dumps({"result": sys.argv[1], "failed": [x for x in sys.argv[2].split(",") if x], "observed": [x for x in sys.argv[3].split(",") if x], "conf": json.loads(sys.argv[4])}))' \
      "$([ "$gate_rc" -eq 0 ] && echo PASS || echo FAIL)" "$gate_failed" "$gate_observed" "$(autorun_conf_json)")"
  if [ "$gate_rc" -ne 0 ]; then
    # the executor recorded its agent.end before this trigger, and a block means it keeps shipping: register it as
    # running again, or every commit it makes from here is reported as foreign
    reopen_json=$(python3 - "$EVENTS_LOG" "$(autorun_current_rotation_id)" <<'PY'
import json, sys
path, rid = sys.argv[1:3]
last, starts = None, {}
try:
    with open(path) as f:
        for l in f:
            try:
                e = json.loads(l)
            except ValueError:
                continue
            a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
            if e.get('kind') not in ('agent.start', 'agent.end') or a.get('role') != 'rotation' or e.get('rotationId') != rid:
                continue
            last = e
            if e['kind'] == 'agent.start':
                starts[a.get('name')] = e
except FileNotFoundError:
    pass
if last and last['kind'] == 'agent.end':
    start = starts.get(last['agent'].get('name'))
    if start and start['agent'].get('id'):
        doc = {k: v for k, v in start['agent'].items() if k != 'reopened'}
        doc['reopened'] = 'trigger.result FAIL'
        # line 1 the agent, line 2 the session that registered it (absent on a start older than that field)
        print(json.dumps(doc, ensure_ascii=False))
        if 'managerSession' in start:
            print(json.dumps(start['managerSession']))
PY
)
    if [ -n "$reopen_json" ]; then
      reopen_session=$(printf '%s\n' "$reopen_json" | sed -n 2p)
      autorun_record_event agent.start "agent=raw:$(printf '%s\n' "$reopen_json" | sed -n 1p)" \
        ${reopen_session:+"managerSession=raw:$reopen_session"}
      echo "trigger.sh: executor registered as running again (agent.start reopened) — the round stays open, keep shipping" >&2
    fi
    echo "trigger.sh: self trigger BLOCKED by TRIG gate (see lines above)" >&2
    echo "  · ship more first, or wait wall time, or fix the handoff's trigger section." >&2
    echo "  · operator override (terminal only): $SCRIPT_DIR/trigger.sh manual" >&2
    exit 1
  fi
fi

# HARD invariant (2026-08-02): a rotation may not close while ANY child
# process this round started survives — every watcher/poller/sleeper the
# round registered (event.sh process.start) is reaped mechanically here,
# not by agent discipline. Runs on every accepted trigger (self AND
# manual). rotation-276 incident: a watcher polling a pattern that never
# appears ran 6h into the next rotation because the ps-based audit
# truncated its command line; the reaper reads the registrations instead.
REAP_OPERATOR=0; [ "$TRIGGER" != manual ] || REAP_OPERATOR=1
ROTATION_STATE_DIR="$STATE_DIR" ROTATION_EVENTS_LOG="$EVENTS_LOG" ROTATION_REAP_ROTATION_ID="$(autorun_current_rotation_id)" \
  ROTATION_REAP_OPERATOR="$REAP_OPERATOR" "$SCRIPT_DIR/kill_stray_shells.sh" || {
  echo "trigger.sh: kill_stray_shells.sh FAILED — rotation close aborted" >&2
  exit 1
}

# the closing round's dispatches that were allowed, never checked, and whose caller has ended: missing evidence,
# put on record as agent.unverified reason "no stop matched" (dispatch_audit.py)
closing_id=$(autorun_current_rotation_id)
while IFS= read -r row; do
  [ -n "$row" ] || continue
  IFS=$'\t' read -r -a f <<<"$row"
  autorun_record_event ${f[@]+"${f[@]}"}
done <<UNVERIFIED
$(python3 "$SCRIPT_DIR/dispatch_audit.py" unverified "$EVENTS_LOG" "$closing_id")
UNVERIFIED

if [ -d "$STATE_DIR/gate-run" ] && [ -f "$EVENTS_LOG" ]; then
  python3 "$SCRIPT_DIR/gate_live.py" prune "$STATE_DIR/gate-run" "$EVENTS_LOG" "$(hostname)"
fi

rotation_id=$(autorun_new_id)

if [ "$TRIGGER" = self ] && [ "${ROTATION_PLAN_MODE:-}/${ROTATION_BUNDLE_MODE:-}" = bundles/enforce ]; then
  export AUTORUN_EVENT_HEAD_MODE=full
fi
# 0. the session that ends here, under the id it ran as, before the new id is written
rotation_id=$(ROTATION_CAPTURE_CLOSE_NEXT=1 autorun_record_event rotation.end "trigger=$TRIGGER" "next=$rotation_id") || exit 2

# 1. intent file (read by the Stop hook; also a discoverable trace).
printf '%s\n' "$rotation_id" > "$INTENT_FILE"

# 2. JSON log line, and the handoff the new session starts from, kept under its id.
autorun_record_rotation "$rotation_id" "$TRIGGER"
if [ -f "$HANDOFF_FILE" ]; then
  carried=$(python3 "$SCRIPT_DIR/rework_append.py" "$EVENTS_LOG" "$rotation_id") || exit 2
  if [ -n "$carried" ]; then
    printf '\n%s\n' "$carried" >> "$HANDOFF_FILE"
  fi
  mkdir -p "$HANDOFF_HISTORY"
  cp "$HANDOFF_FILE" "$HANDOFF_HISTORY/$rotation_id.md"
fi
autorun_after_write

# 3. Operator instructions. Compact, machine-greppable header line first.
project=$(autorun_project_name)
head=$(autorun_git_head)
echo "rotation $rotation_id triggered ($TRIGGER) · $project @ $head · kernel $ROTATION_KERNEL_VERSION conf ${ROTATION_CONF_SHA256:0:12}"
echo
echo "  intent: $INTENT_FILE"
echo "  log:    $ROTATIONS_LOG"
echo
echo "the new session inherits state from $HANDOFF_FILE (archived as $HANDOFF_HISTORY/$rotation_id.md)."
