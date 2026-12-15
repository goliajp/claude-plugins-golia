# shellcheck shell=bash
henv() { ( cd "$REPO" && env CLAUDE_PLUGIN_ROOT="$ROOT" CLAUDE_PROJECT_DIR="$REPO" CLAUDE_CODE_SESSION_ID=sess-L "$@" ); }
stop_payload() { printf '{"session_id":"s1","hook_event_name":"Stop","stop_hook_active":false}'; }
payload() { printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"general-purpose","agent_transcript_path":"/t/%s.jsonl"}' "$1" "$1"; }

dispatch_payload() {
  printf '{"session_id":"s1","agent_id":"lane-caller","hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"lane-fail","tool_input":{"subagent_type":"rotation:%s","description":"s1#1 work"}}' "$1"
}

printf '%s\n' '{"kind":"agent.start","agent":{"id":"lane-caller"}}' >> "$LEV"
cp "$LANE/project.sh" "$TMP/dispatch-project.sh"
# fail only after routing to the lane, before the child can report a decision
printf '\ntrap - EXIT\nexit 7\n' >> "$LANE/project.sh"
out=$(dispatch_payload research | henv env ROTATION_LANE=b bash "$KBIN/dispatch_hook.sh" 2>&1); rc=$?
expect_eq "dispatch hook: the lane child fails without a decision" "$rc:$out" '7:'
out=$(dispatch_payload research | henv bash "$KBIN/dispatch_hook.sh" 2>&1); rc=$?
expect_eq "dispatch hook: a failed lane child leaves research unblocked and quiet" "$rc:$out" '0:'
out=$(dispatch_payload worker-sonnet | henv bash "$KBIN/dispatch_hook.sh" 2>&1); rc=$?
expect_eq "dispatch hook: Sonnet reports lane failure as a hook decision" "$rc" 0
expect_has "dispatch hook: a failed lane child denies Sonnet" "$out" '"permissionDecision":"deny"'
mv "$TMP/dispatch-project.sh" "$LANE/project.sh"
