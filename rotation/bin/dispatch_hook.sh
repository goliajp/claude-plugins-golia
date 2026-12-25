#!/usr/bin/env bash
# PreToolUse hook on the Agent and Task tools. Claude Code runs it before every Agent call, the manager's and every
# subagent's alike, with the caller's agent_id / agent_type / effort and the call's tool_input on stdin.
#
# A call of the lane's round is recorded as agent.dispatch: one from the manager session (the session id of the last
# manager.start / manager.spawn, no manager.stop since) or from an agent of its chain (registered by agent.start, or
# started by a dispatch this log recorded). Other sessions of the project are left alone. The record holds who dispatched, the
# subagent_type, the model and effort passed explicitly, the expected model and effort (roles.tsv → tasks.tsv →
# tiers.tsv, or a one-time permit.issue), and the versions of both tables. The SubagentStop hook later compares
# the agent's transcript with the expectation (agent.verified / agent.deviation / agent.unverified).
#
# rotation.conf ROTATION_DISPATCH_MODE:
#   observe (default)  record only
#   enforce            also refuse general-purpose, a model or effort that differs from the expectation (the refusal
#                      lists the types to dispatch instead)
#   (both)             where this machine's worker implementation is helper (~/.config/rotation/worker-backend), refuse
#                      the best-tier roles: they are started with `hardev agent launch`
#   off                skip ordinary dispatches; refuse worker-sonnet and record it only if it belongs to the round
#
# The lane: the one whose events register the caller's agent_id, else the lane of the payload's cwd, else the
# first lane. A refusal is the permissionDecision on stdout. Ordinary calls keep exit 0 after lane handoff. A failure of the hook itself (no
# python3, a table unreadable or short of a column, a payload that is not JSON) allows the call, as it must not
# break the session, and adds one line to rotation-state/hook-errors.log, which doctor.sh reports: under enforce
# that line is the only sign the call went through unchecked. worker-sonnet requires enforce and a successful
# policy check, so it is refused if the check fails or the selected release does not have the type.
set -u
. "$(dirname "$0")/help.sh" || exit 1
(refuse_options "$@") || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# a project on a release runs the release's copy of this hook (exec, nothing below runs here)
# Keep trailing newlines through command substitution and forward without adding one.
input=$(cat && printf '.') || exit 1
input=${input%.}
sonnet=false
sonnet_payload='"subagent_type"[[:space:]]*:[[:space:]]*"rotation:worker-sonnet"'
if [[ "$input" =~ $sonnet_payload ]]; then
  sonnet=true
fi
deny_unchecked_sonnet() {
  if "$sonnet"; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"worker-sonnet requires a successful dispatch check in a supported kernel"}}'
  fi
}
if "$sonnet"; then
  trap 'rc=$?; if [ "$rc" -ne 0 ]; then deny_unchecked_sonnet; exit 0; fi' EXIT
fi
. "$SCRIPT_DIR/hook_release.sh" < <(printf '%s' "$input") || exit 1
_ROTATION_MAIN_TREE=1
. "$SCRIPT_DIR/lib.sh" || exit 1
[ -d "$PROJECT_ROTATION_DIR" ] || { deny_unchecked_sonnet; exit 0; }

if [ -z "$ROTATION_LANE" ] && [ -z "${ROTATION_STATE_DIR:-}" ] && [ -d "$CLAUDE_DIR/rotation-lanes" ]; then
  . "$SCRIPT_DIR/lane_lib.sh"
  lane=$(printf '%s' "$input" | python3 -c '
import glob, json, os, sys
hook = json.loads(sys.stdin.read() or "{}")
caller = hook.get("agent_id")
if caller:
    for path in sorted(glob.glob(os.path.join(sys.argv[1], "rotation-state", "lanes", "*", "events.jsonl"))):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                if caller not in line or "\"agent.start\"" not in line:
                    continue
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                if e.get("kind") == "agent.start" and (e.get("agent") or {}).get("id") == caller:
                    print(os.path.basename(os.path.dirname(path)))
                    raise SystemExit
' "$CLAUDE_DIR")
  if [ -z "$lane" ]; then
    cwd=$(printf '%s' "$input" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read() or "{}").get("cwd") or "")' 2>/dev/null)
    [ -n "$cwd" ] && [ -d "$cwd" ] && lane=$(cd "$cwd" && autorun_lane_of_cwd)
  fi
  if [ -n "$lane" ] && [ -d "$CLAUDE_DIR/rotation-lanes/$lane" ]; then
    printf '%s' "$input" | ROTATION_LANE=$lane bash "$0"
    rc=$?
    "$sonnet" || exit 0
    exit "$rc"
  fi
fi

command -v python3 >/dev/null 2>&1 || { autorun_hook_error dispatch_hook "python3 not found"; deny_unchecked_sonnet; exit 0; }
err=$(mktemp "${TMPDIR:-/tmp}/rotation-hook.XXXXXX") || { deny_unchecked_sonnet; exit 0; }
out=$(printf '%s' "$input" | ROTATION_CURRENT_ID=$(autorun_current_rotation_id) ROTATION_PROJECT_DIR="$PROJECT_DIR" \
  python3 "$SCRIPT_DIR/dispatch_lib.py" pre - "$EVENTS_LOG" "$(cd "$SCRIPT_DIR/.." && pwd)" 2>"$err")
rc=$?
[ "$rc" -eq 0 ] || autorun_hook_error dispatch_hook "exit $rc: $(grep . "$err" | tail -1)"
rm -f "${err:?}"
[ "$rc" -eq 0 ] || { deny_unchecked_sonnet; exit 0; }
deny=""
notice=""
while IFS= read -r row; do
  case "$row" in
    '') ;;
    DENY\ *) deny=${row#DENY } ;;
    NOTE\ *) notice=${row#NOTE } ;;
    *) IFS=$'\t' read -r -a f <<<"$row"
       if ! autorun_record_event ${f[@]+"${f[@]}"} && [[ "$row" == *'"type":"worker-sonnet"'* ]]; then
         deny="worker-sonnet dispatch could not be recorded"
       fi ;;
  esac
done <<EOF
$out
EOF
if [ -n "$deny" ]; then
  python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": sys.argv[1]}}))' "$deny"
elif [ -n "$notice" ]; then
  python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": sys.argv[1]}}))' "$notice"
fi
exit 0
