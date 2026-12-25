#!/usr/bin/env bash
# SubagentStop hook. Claude Code runs it in the session that spawned the
# subagent, with the agent's id on stdin. When that id is one the session
# registered through agent_log.sh, the end is put on record mechanically,
# so neither the executor nor the manager has to notice it:
#   the executor (role rotation)   agent.stop  — the round's executor finished a reply
#                                                (its final report, or an answer to a SendMessage)
#   any other registered agent     agent.end   — a worker the executor was waiting for is done; the
#                                                watchdog's WAKE reads it (recorded once: a later
#                                                agent_log.sh end for the same agent is the usual second row)
# Both carry what the agent actually ran on, read from agent_transcript_path (actual={model,effort}, with
# `missing` when the transcript does not show one), and the payload's background_tasks.
# When the agent answers an agent.dispatch the PreToolUse hook (dispatch_hook.sh) recorded in this lane (matched
# by the tool call's id in the transcript's .meta.json, or after /resume in the one of the agent's earlier session,
# else by the prompt), one check event follows, once per
# dispatch: agent.verified (actual = expected), agent.deviation (a model or effort that differs, or a
# general-purpose dispatch), agent.unverified (the transcript holds no actual value: missing evidence, never
# counted as no deviation; or a dispatch of the project's own type, whose definition the kernel does not know:
# reason="project type"). With ROTATION_DISPATCH_MODE=off no check is made.
# An id neither the agent.start events nor a dispatch know is somebody else's agent: nothing is written.
# A paused agent is not an ended one: a registered worker that ends its reply while a shell or monitor it started
# itself is still running (the payload's background_tasks, matched against its transcript) gets agent.stop with
# paused=[task ids], not agent.end, and stays registered as running until a stop with none of its own tasks left.
# Always exits 0: a hook failure must never break the session; it adds one line to rotation-state/hook-errors.log
# (doctor.sh reports it).
set -u
. "$(dirname "$0")/help.sh" || exit 1
(refuse_options "$@") || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# a project on a release runs the release's copy of this hook (exec, nothing below runs here)
. "$SCRIPT_DIR/hook_release.sh"
_ROTATION_MAIN_TREE=1
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/review_effects.sh"
input=$(cat)
# an agent registered by a lane's executor is in that lane's events: the main
# lane's hook hands the same payload to one child per lane (ROTATION_LANE set)
if [ -z "$ROTATION_LANE" ] && [ -d "$CLAUDE_DIR/rotation-lanes" ]; then
  for lane_dir in "$CLAUDE_DIR"/rotation-lanes/*/; do
    [ -d "$lane_dir" ] || continue
    printf '%s' "$input" | ROTATION_LANE=$(basename "$lane_dir") bash "$0" || true
  done
fi
[ -f "$EVENTS_LOG" ] || exit 0
command -v python3 >/dev/null 2>&1 || { autorun_hook_error subagent_stop_hook "python3 not found"; exit 0; }
err=$(mktemp "${TMPDIR:-/tmp}/rotation-hook.XXXXXX") || exit 0
out=$(printf '%s' "$input" | ROTATION_CURRENT_ID=$(autorun_current_rotation_id) python3 "$SCRIPT_DIR/dispatch_lib.py" stop - "$EVENTS_LOG" "$(cd "$SCRIPT_DIR/.." && pwd)" 2>"$err")
rc=$?
[ "$rc" -eq 0 ] || autorun_hook_error subagent_stop_hook "exit $rc: $(grep . "$err" | tail -1)"
rm -f "${err:?}"
[ "$rc" -eq 0 ] || exit 0
while IFS= read -r row; do
  [ -n "$row" ] || continue
  IFS=$'\t' read -r -a f <<<"$row"
  autorun_record_with_review_receipt ${f[@]+"${f[@]}"} && autorun_arbitrate_review
done <<EOF
$out
EOF
exit 0
