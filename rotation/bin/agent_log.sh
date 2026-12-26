#!/usr/bin/env bash
#
# Record an agent's start or end in events.jsonl, so the dashboard can list
# what is running and what ran, and recover.sh can continue it by id. The
# caller (the session that launches the agent) runs this before and after
# the Agent call; nothing here depends on a hook.
#
# usage:
#   [ROTATION_AGENT_ID=<id> ROTATION_AGENT_TYPE=<type>] agent_log.sh start <name> <role> <model> [task] [report]
#   agent_log.sh end   <name> <role> <model> [task] [report]
#     role   : a type of roles.tsv as the Agent call names it, rotation:<type> (the type, unless ROTATION_AGENT_TYPE
#              names it), or the kernel role: rotation | worker | reviewer | research (a read-only study agent, no
#              commits)
#              | manager (a segment the manager session did itself, or an agent on the manager's side of the
#                round, such as a designer: never counted as the round's agent or as the executor's activity)
#     end    : ROTATION_AGENT_STATUS=ok|fail|abandoned (default ok)
#   `start … rotation` also records a `rotation.start` event (mode=subagent,
#   rotationAgent=<name>, agent={name,id}): the round's active start. Both
#   events carry managerSession = session id of the caller (null
#   when unset): the executor can be continued by SendMessage only from that
#   session, so recover.sh offers RESUME only when the ids are equal.
#   written into the event when set (what a restarted session needs to
#   continue the agent or take over its work):
#     ROTATION_AGENT_ID        the id the Agent call returned (SendMessage target)
#                              REQUIRED for `start` of rotation; expected for worker | reviewer |
#                              research (a start without it is recorded with a warning): an
#                              executor registered without an id cannot be resumed after a restart,
#                              and the watchdog finds an agent's transcript only by its id (without
#                              one it cannot tell a running worker from a stopped one). Dispatch the
#                              agent in the background (its completion notice comes back to the
#                              session that dispatched it) and register it the moment the call returns
#     ROTATION_AGENT_TYPE      the role type from roles.tsv, with or without the plugin's `rotation:`; derives the
#                              kernel role on start, and the model is compared with that type's tier. Without it the
#                              model is compared with every tier the kernel role allows, and one in none of them is
#                              recorded as agent.deviation with inferred true and type null; a hint on stderr asks for
#                              the type. A manager registration without it is neither compared nor hinted at. A model
#                              of no known family is not compared
#     ROTATION_AGENT_STEP      <step>#<try>, the step and try the agent works on (agent.step, agent.attempt);
#                              with ROTATION_DISPATCH_STEP=require a Codex session's start of anything but a reviewer
#                              or a manager segment registered without ROTATION_AGENT_TYPE without it is recorded
#                              with a warning (round#<n> for work outside any step)
#     ROTATION_AGENT_BUNDLE    the bundle this agent works on
#     ROTATION_AGENT_WORKTREE  the worker's worktree path
#     ROTATION_AGENT_SCRATCH   its scratch directory on the runner
#     ROTATION_AGENT_GATE_LOG  the log of the gate it runs
#
# With ROTATION_PLAN_REVIEW=observe|enforce a `start … rotation` looks for the review of the round's plan
# (plan_review.py): observe warns without one, enforce refuses.
#
# A best-tier type (designer, reviewer-plan, debug) is refused while this machine's worker implementation is helper:
# hardev agent launch records those itself, so one registered here was started as a subagent.
#
# exit: 0 recorded · 3 refused: an executor (its round, or the review of its plan), or a best-tier type started as a
# subagent where the worker implementation is helper · 2 usage (including an executor's start without ROTATION_AGENT_ID, or any start whose id is its name)

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
session_id=$(PYTHONPATH="$SCRIPT_DIR" python3 -B -c 'from manager_auth import caller_session; print(caller_session() or "")')

# `end <name>` alone ends the agent that name was started as: role and model come from its last agent.start
# (an executor that dropped the two arguments, and the error with them, left fifteen ended agents registered as
# running, 2026-11-13)
if [ "$#" -eq 2 ] && [ "$1" = end ]; then
  found=$(python3 -c '
import json, sys
role = model = ""
try:
    for line in open(sys.argv[1]):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        a = e.get("agent") if isinstance(e.get("agent"), dict) else {}
        if e.get("kind") == "agent.start" and a.get("name") == sys.argv[2]:
            role, model = a.get("role") or "", a.get("model") or ""
except OSError:
    pass
print(role + "\t" + model)' "$EVENTS_LOG" "$2")
  f_role=${found%%$'\t'*}; f_model=${found#*$'\t'}
  [ -n "$f_role" ] && [ -n "$f_model" ] || { echo "agent_log.sh: no agent.start on record for '$2'; say the role and model: agent_log.sh end <name> <role> <model>" >&2; exit 2; }
  set -- end "$2" "$f_role" "$f_model"
fi
[ "$#" -ge 4 ] || { echo "usage: agent_log.sh start <name> <role> <model> [task] [report] | end <name> [<role> <model> [task] [report]]" >&2; exit 2; }
[ "$#" -le 6 ] || { echo "agent_log.sh: unexpected argument '$7' (a task of several words is one quoted argument)" >&2; exit 2; }
refuse_options "$@"
PHASE=$1; NAME=$2; ROLE=$3; MODEL=$4; TASK="${5:-}"; REPORT="${6:-}"
case "$PHASE" in
  start|end) ;;
  *) echo "agent_log.sh: phase must be start or end, got '$PHASE'" >&2; exit 2 ;;
esac
agent_type=""
named_type=""
case "$ROLE" in rotation:*) named_type=${ROLE#rotation:} ;; esac
if [ "$PHASE" = end ] && [ -n "$named_type" ]; then
  # a start takes its role from the type below
  ROLE=$(python3 -B -c 'import sys
sys.path.insert(0, sys.argv[1])
from tables_lib import ROLE_COLUMNS, read
print(next((r["kernel_role"] for r in read(sys.argv[1] + "/..", "roles.tsv", ROLE_COLUMNS)[0] if r["type"] == sys.argv[2]), "rotation:" + sys.argv[2]))' "$SCRIPT_DIR" "$named_type")
fi
agent_bundle=""
agent_family=""
off_tier=""
inferred_tier=0
type_hint=0
if [ "$PHASE" = start ]; then
  agent_type=${ROTATION_AGENT_TYPE:-$named_type}
  agent_type=${agent_type#rotation:}
  agent_bundle=${ROTATION_AGENT_BUNDLE:-}
  case "$MODEL" in
    claude-*|opus|sonnet|haiku|fable) agent_family=claude ;;
    gpt-*) agent_family=codex ;;
  esac
  if [ -n "$agent_type" ]; then
    role_row=$(python3 -B - "$SCRIPT_DIR" "$agent_type" "$agent_family" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from tables_lib import ROLE_COLUMNS, TableError, Tables, read, worker_backend

kdir, (kind, family) = sys.argv[1] + "/..", sys.argv[2:]
role, model, problem = "", "", ""
try:
    roles = {r["type"]: r["kernel_role"] for r in read(kdir, "roles.tsv", ROLE_COLUMNS)[0]}
    if kind not in roles:
        print(f"agent_log.sh: unknown role type '{kind}'", file=sys.stderr)
        sys.exit(2)
    role = roles[kind]
    tables = Tables(kdir)
    if worker_backend() == "helper" and tables.runs_as_helper(kind):
        # hardev agent launch records its own agent.start; one that comes here was started some other way
        print(f"agent_log.sh: {kind} runs as a helper on this machine (its worker implementation is helper), and this "
              f"{kind} was started as a subagent: it is not registered. Stop it, and start the role with "
              f"`hardev agent launch {kind} --task-file <file>` (add --step <step> --try <n> for a step)",
              file=sys.stderr)
        sys.exit(3)
    row = tables.row(tables.roles[kind]["tier"], family)
    model = row["model"] if row else ""
except TableError as e:
    problem = " ".join(str(e).split())
print(role, model, problem, sep="\t")
PY
) || { rc=$?; [ "$rc" -eq 3 ] && exit 3; exit 2; }
    table_problem=${role_row##*$'\t'}
    role_row=${role_row%$'\t'*}
    ROLE=${role_row%%$'\t'*}
    [ -n "$ROLE" ] || ROLE=$3
    expected=${role_row#*$'\t'}
    if [ -n "$table_problem" ]; then
      # the agent is already running: an unregistered one is worse than one whose tier is not known
      echo "agent_log.sh: warning: $NAME registered without its tier: $table_problem" >&2
      autorun_hook_error agent_log "$NAME: $table_problem"
    fi
    if [ "$MODEL" != "$expected" ]; then
      case "$expected" in "claude-$MODEL-"*) ;; *) off_tier=${expected:-unavailable} ;; esac
    fi
  elif [ "$ROLE" != manager ]; then
    type_hint=1
    # a model of no known family (a placeholder, a path) has no row in any tier to compare with
    case "$ROLE/$agent_family" in
      rotation/?*|worker/?*|reviewer/?*|research/?*)
        # the models in force for the family in the tiers of every type of the kernel role
        allowed=$(python3 -B - "$SCRIPT_DIR" "$ROLE" "$agent_family" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from tables_lib import TableError, Tables

kdir, (role, family) = sys.argv[1] + "/..", sys.argv[2:]
try:
    tables = Tables(kdir)
    tiers = dict.fromkeys(r["tier"] for r in tables.roles.values() if r["kernel_role"] == role)
    rows = (tables.row(tier, family) for tier in tiers)
    print("|".join(dict.fromkeys(r["model"] for r in rows if r)), "", sep="\t")
except TableError as e:
    print("", " ".join(str(e).split()), sep="\t")
except Exception as e:
    print("", f"{type(e).__name__}: {' '.join(str(e).split())}", sep="\t")
PY
) || allowed=$'\t'"the tier lookup failed (exit $?)"
        table_problem=${allowed#*$'\t'}
        allowed=${allowed%%$'\t'*}
        if [ -n "$table_problem" ]; then
          echo "agent_log.sh: warning: $NAME registered without its tier: $table_problem" >&2
          autorun_hook_error agent_log "$NAME: $table_problem"
        else
          in_tier=0
          for expected in ${allowed//|/ }; do
            case "$expected" in "$MODEL"|"claude-$MODEL-"*) in_tier=1 ;; esac
          done
          [ "$in_tier" -eq 1 ] || { off_tier=${allowed:-unavailable}; inferred_tier=1; }
        fi
        ;;
    esac
  fi
fi
case "$ROLE" in
  rotation|worker|reviewer|research|manager) ;;
  *) echo "agent_log.sh: role must be rotation | worker | reviewer | research | manager, got '$ROLE'" >&2; exit 2 ;;
esac
agent_step=""
agent_attempt=""
if [ "$PHASE" = start ]; then
  if [[ ${ROTATION_AGENT_STEP:-} =~ ^([A-Za-z0-9][A-Za-z0-9._-]*)#([0-9]+)$ ]] && [ "${BASH_REMATCH[2]}" -gt 0 ] 2>/dev/null; then
    agent_step=${BASH_REMATCH[1]}
    agent_attempt=$((10#${BASH_REMATCH[2]}))
  elif [ -n "${ROTATION_AGENT_STEP:-}" ]; then
    echo "agent_log.sh: warning: ROTATION_AGENT_STEP '$ROTATION_AGENT_STEP' is not <step>#<try>; $NAME registered without a step" >&2
  elif [ "${ROTATION_DISPATCH_STEP:-}" = require ] && [ "$ROLE" != reviewer ] && { [ "$ROLE" != manager ] || [ -n "$agent_type" ]; }; then
    case "$session_id" in
      codex:*) echo "agent_log.sh: warning: ROTATION_DISPATCH_STEP=require: $NAME registered without ROTATION_AGENT_STEP=<step>#<try> (round#<n> for work outside any step)" >&2 ;;
    esac
  fi
fi
if [ "$ROLE" = rotation ] && [ "$PHASE" = start ] && [ -z "${ROTATION_AGENT_ID:-}" ]; then
  echo "agent_log.sh: a rotation executor must be registered with ROTATION_AGENT_ID=<the id the Agent call returned>" >&2
  exit 2
fi
# a worker registered without its id is invisible to the watchdog: no transcript can be found for it, so a worker
# still running and one that stopped read the same. Recorded all the same, with a warning: an executor started on an
# earlier prompt registers before the call, with no id, and a refusal would leave its whole round unregistered
if [ "$ROLE" != rotation ] && [ "$ROLE" != manager ] && [ "$PHASE" = start ] && [ -z "${ROTATION_AGENT_ID:-}" ]; then
  echo "agent_log.sh: warning: $ROLE $NAME registered without ROTATION_AGENT_ID; register it with the id the Agent call returned: dispatch it in the background (run_in_background) and register it the moment the call returns, with that id" >&2
fi
# its name is no id: the SubagentStop hook (agent.stop) and the watchdog (its transcript) find the agent only by
# the id the Agent call returned
if [ "$ROLE" != manager ] && [ "$PHASE" = start ] && [ "${ROTATION_AGENT_ID:-}" = "$NAME" ]; then
  echo "agent_log.sh: ROTATION_AGENT_ID is the agent's name '$NAME', not the id the Agent call returned" >&2
  exit 2
fi

bundle_activation=0
if [ "$PHASE/$ROLE" = start/rotation ] && [[ ${ROTATION_PLAN_MODE:-}/${ROTATION_BUNDLE_MODE:-} =~ ^bundles/(observe|enforce)$ ]]; then
  bundle_activation=1
fi
if [ "$bundle_activation" -eq 1 ] && [ "$ROTATION_BUNDLE_MODE" = enforce ]; then
  bash "$SCRIPT_DIR/round.sh" prompt > /dev/null || exit "$?"
fi

# a rotation executor starting or ending moves the manager marker the
# resume hook reads: present while a round is being managed
marker_before=$(cat "$MANAGER_ACTIVE_FILE" 2>/dev/null)
cold_rid=""
if [ "$ROLE" = rotation ]; then
  if [ "$PHASE" = start ] && [ "$bundle_activation" -eq 0 ]; then
    mkdir -p "$(dirname "$MANAGER_ACTIVE_FILE")"
    # cold start (no row, no intent — the first round of a project or a lane): the round still needs an
    # id for its verdict (TRIG-9) and its events; mint one, or adopt ROTATION_ROTATION_ID when the caller
    # names the id a verdict was already filled under. The marker is read only while no row exists.
    if [ -z "$(autorun_current_rotation_id 2>/dev/null)" ]; then
      cold_rid="${ROTATION_ROTATION_ID:-$(autorun_new_id)}"
      case "$cold_rid" in r-[0-9]*-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo "agent_log.sh: ROTATION_ROTATION_ID must look like r-<epoch>-<4 hex>, got '$cold_rid'" >&2; exit 2 ;; esac
      printf '%s\n' "$cold_rid" > "$STATE_DIR/rotation.current"
      echo "agent_log: cold start — round id $cold_rid ($STATE_DIR/rotation.current)"
    fi
    printf 'rotation=%s executor=%s id=%s since=%s session=%s\n' "$(autorun_current_rotation_id 2>/dev/null || echo -)" "$NAME" "$ROTATION_AGENT_ID" "$(date -u +%FT%TZ)" "${session_id:-null}" > "$MANAGER_ACTIVE_FILE"
  elif [ "$PHASE" = end ] && [ "${ROTATION_MANAGER_IDLE:-0}" = 1 ]; then
    rm -f "$MANAGER_ACTIVE_FILE"
  fi
fi

agent_json=$(python3 - "$PHASE" "$NAME" "$ROLE" "$MODEL" "$TASK" "$REPORT" "${ROTATION_AGENT_STATUS:-ok}" \
  "${ROTATION_AGENT_ID:-}" "${ROTATION_AGENT_WORKTREE:-}" "${ROTATION_AGENT_SCRATCH:-}" "${ROTATION_AGENT_GATE_LOG:-}" \
  "$agent_type" "$agent_family" "$agent_bundle" "$agent_step" "$agent_attempt" <<'PY'
import json, sys
phase, name, role, model, task, report, status = sys.argv[1:8]
doc = {"name": name, "role": role, "model": model, "task": task or None, "report": report or None}
for key, value in zip(("id", "worktree", "scratch", "gateLog", "type", "family", "bundle", "step"), sys.argv[8:]):
    if value:
        doc[key] = value
if sys.argv[16]:
    doc["attempt"] = int(sys.argv[16])
if phase == "end":
    doc["status"] = status
print(json.dumps(doc, ensure_ascii=False))
PY
)
if [ "$ROLE" = rotation ] && [ "$PHASE" = start ]; then
  # the session registering the executor: the only one whose SendMessage reaches it (null when not in a session)
  session_json=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1] or None))' "$session_id")
  if [ "$bundle_activation" -eq 1 ]; then
    rc=0
    rid=$(AUTORUN_BUNDLE_ACTIVATION=1 autorun_record_event agent.start \
      "agent=raw:$agent_json" "managerSession=raw:$session_json") || rc=$?
    if [ "$rc" -eq 3 ] || [ "$rc" -eq 5 ]; then exit 3; elif [ "$rc" -ne 0 ]; then exit "$rc"; fi
    mkdir -p "$(dirname "$MANAGER_ACTIVE_FILE")"
    printf 'rotation=%s executor=%s id=%s since=%s session=%s\n' "$rid" "$NAME" "$ROTATION_AGENT_ID" \
      "$(date -u +%FT%TZ)" "${session_id:-null}" > "$MANAGER_ACTIVE_FILE"
  else
    rc=0
    autorun_record_event "agent.$PHASE" "agent=raw:$agent_json" "managerSession=raw:$session_json" || rc=$?
    if [ "$rc" -eq 5 ]; then
      # no round opened: what was set up for it goes back to what it was
      [ -z "$cold_rid" ] || rm -f "$STATE_DIR/rotation.current"
      if [ -n "$marker_before" ]; then printf '%s\n' "$marker_before" > "$MANAGER_ACTIVE_FILE"; else rm -f "$MANAGER_ACTIVE_FILE"; fi
      exit 3
    elif [ "$rc" -ne 0 ]; then exit "$rc"; fi
    # a rotation executor starting is the round's active start: the wall the
    # active measure counts from (lib.sh autorun_round_measures) begins here,
    # not at the handover that opened the round
    autorun_record_event rotation.start "mode=subagent" "rotationAgent=$NAME" \
      "agent=raw:$(python3 -c 'import json,sys; print(json.dumps({"name": sys.argv[1], "id": sys.argv[2]}))' "$NAME" "$ROTATION_AGENT_ID")" \
      "managerSession=raw:$session_json" || exit "$?"
  fi
else
  autorun_record_event "agent.$PHASE" "agent=raw:$agent_json" || exit "$?"
fi
if [ "$type_hint" -eq 1 ]; then
  echo "agent_log.sh: hint: register $NAME with ROTATION_AGENT_TYPE=<its type in roles.tsv>; without it the model is only checked against every tier the kernel role $ROLE allows" >&2
fi
if [ -n "$off_tier" ]; then
  deviation=$(python3 - "${ROTATION_AGENT_ID:-}" "$agent_type" "$MODEL" "$off_tier" "$inferred_tier" <<'PYTHON'
import json
import sys
import uuid

agent_id, agent_type, actual, expected, inferred = sys.argv[1:]
check = dict(dispatch="registration:" + uuid.uuid4().hex, source="registration",
             agentId=agent_id or None, type=agent_type, subagentType=agent_type,
             diff=["model"], expected={"model": expected}, actual={"model": actual})
if inferred == "1":
    # no type: expected.model is every model the kernel role allows, joined by |
    check.update(type=None, subagentType=None, inferred=True)
print(json.dumps(check))
PYTHON
  )
  autorun_record_event agent.deviation "check=raw:$deviation" || exit "$?"
fi
echo "agent_log: $PHASE $NAME ($ROLE, $MODEL) → $EVENTS_LOG"
