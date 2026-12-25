#!/usr/bin/env bash
#
# rotation kernel — the arbiter: for each step of the round whose last try has a result, what to do next, by the
# ladder (ladder.tsv) and the step's class (classes.tsv). One line per step:
#   ARBITER <action> step=<id> try=<n> attempt=<n> class=<class> tier=<tier> rung=<n> [what=job|agent] key=<key>
#           reason=<signal> [flags=…] [report-only] [wouldPermit=<type>:<model>/<effort>] [permit=<id>] [duplicate]
#   ARBITER wait step=<id> try=<n> reason=<what is missing>          (nothing recorded)
#   ARBITER unattributed steps=<a,b> gate=<sha> reason=…               (one failing gate covers several steps)
# actions: pass · launch-chain · rerun-same · retry-same · escalate · debug · replan · to-manager.
# Each suggestion is recorded once as arbiter.suggest; a repeat prints the recorded one with `duplicate`.
#
# usage: arbiter.sh [--step ID] [--after gate|preflight|close-segment|bench --rc N [--sha SHA]]
#   --after/--rc  what adapter_run.sh just ran and its exit code: 64, 75, 124 and 255 are the environment's
#
# ROTATION_ARBITER_MODE  observe (default: suggest and record, no permit; an escalation names wouldPermit)
#                        | enforce (an escalation issues its permit: permit.issue id p-<sha256(key) 12 hex>) | off
# ROTATION_PLAN_MODE=bundles   escalate and debug budgets 0 (overridable), a debug suggestion is report-only
# ROTATION_LADDER_BUDGETS      <action>=<n>[,…]: that action's budget for every class
#
# exit: 0 · 2 usage. Callers (step.sh, adapter_run.sh, event.sh) never let it change their own exit code.

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

rid=$(autorun_current_rotation_id)
[ -z "${ROTATION_ARBITER_EXPECTED_ROUND:-}" ] || [ "$rid" = "$ROTATION_ARBITER_EXPECTED_ROUND" ] || exit 0
python3 "$SCRIPT_DIR/arbiter_lib.py" "$EVENTS_LOG" "$rid" \
  "${ROTATION_LANE:-${ROTATION_LANE_NAME:-}}" "$PROJECT_DIR" "$SCRIPT_DIR/.." "$STATE_DIR" "$SCRIPT_DIR/event.sh" "$@"
