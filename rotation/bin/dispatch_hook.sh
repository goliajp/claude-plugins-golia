#!/usr/bin/env bash
# PreToolUse hook on the Agent tool. Claude Code runs it before every Agent call, the manager's and every
# subagent's alike, with the caller's agent_id / agent_type / effort and the call's tool_input on stdin.
#
# While a round is running in the lane (the caller is one of its registered agents, manager.active exists, or a
# manager.start has no manager.stop after it) the call is recorded as agent.dispatch: who dispatched, the
# subagent_type, the model and effort passed explicitly, the expected model and effort (roles.tsv → tier →
# tiers.tsv, or a one-time permit.issue), and the versions of both tables. The SubagentStop hook later compares
# the agent's transcript with the expectation (agent.verified / agent.deviation / agent.unverified).
#
# rotation.conf ROTATION_DISPATCH_MODE:
#   observe (default)  record only
#   enforce            also refuse general-purpose, and a model or effort that differs from the expectation; the
#                      refusal lists the types to dispatch instead
#   off                nothing
#
# The lane: the one whose events register the caller's agent_id, else the lane of the payload's cwd, else the
# first lane. Always exits 0; a refusal is the permissionDecision on stdout.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
input=$(cat)
[ -d "$PROJECT_ROTATION_DIR" ] || exit 0

if [ -z "$ROTATION_LANE" ] && [ -z "${ROTATION_STATE_DIR:-}" ] && [ -d "$CLAUDE_DIR/rotation-lanes" ]; then
  . "$SCRIPT_DIR/lane_lib.sh"
  lane=$(python3 - "$input" "$CLAUDE_DIR" <<'PY'
import glob, json, os, sys
hook = json.loads(sys.argv[1] or "{}")
caller = hook.get("agent_id")
if caller:
    for path in sorted(glob.glob(os.path.join(sys.argv[2], "rotation-state", "lanes", "*", "events.jsonl"))):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                if caller not in line or '"agent.start"' not in line:
                    continue
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                if e.get("kind") == "agent.start" and (e.get("agent") or {}).get("id") == caller:
                    print(os.path.basename(os.path.dirname(path)))
                    raise SystemExit
PY
)
  if [ -z "$lane" ]; then
    cwd=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1] or "{}").get("cwd") or "")' "$input" 2>/dev/null)
    [ -n "$cwd" ] && [ -d "$cwd" ] && lane=$(cd "$cwd" && autorun_lane_of_cwd)
  fi
  if [ -n "$lane" ] && [ -d "$CLAUDE_DIR/rotation-lanes/$lane" ]; then
    printf '%s' "$input" | ROTATION_LANE=$lane bash "$0"
    exit 0
  fi
fi

[ -f "$EVENTS_LOG" ] || [ -f "$MANAGER_ACTIVE_FILE" ] || exit 0
out=$(ROTATION_MANAGER_ACTIVE="$MANAGER_ACTIVE_FILE" python3 "$SCRIPT_DIR/dispatch_lib.py" pre "$input" "$EVENTS_LOG" "$(cd "$SCRIPT_DIR/.." && pwd)") || exit 0
deny=""
while IFS= read -r row; do
  case "$row" in
    '') ;;
    DENY\ *) deny=${row#DENY } ;;
    *) IFS=$'\t' read -r -a f <<<"$row"; autorun_record_event "${f[@]}" ;;
  esac
done <<EOF
$out
EOF
if [ -n "$deny" ]; then
  python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": sys.argv[1]}}))' "$deny"
fi
exit 0
