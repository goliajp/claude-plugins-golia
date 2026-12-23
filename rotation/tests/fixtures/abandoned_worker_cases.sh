# shellcheck shell=bash
# the cap cases of a worker recorded as abandoned, sourced by dispatch_holds_self_test.sh

# the log lines of two workers a session restart ended: no SubagentStop ran, so nothing names their dispatches; the
# executor recorded them abandoned by agent id, and only the agent's .meta.json ties that id to its dispatch
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=2\n' > "$CONF"
fresh abandoned
AB_DIR="$HOME/.claude/projects/-x-repo/s1/subagents"
mkdir -p "$AB_DIR"
AB_ID1=a652846ba5e01c7d2; AB_ID2=a81af175994efd372
AB_END=1797892785   # both ends in the log
# how both transcripts end: the shutdown cut the call off
AB_CUT='{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Exit code 137\n\nThis command was cut off: it was killed while Claude Code was shutting down"}]}}'
AB_CALL='{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"bench-lock heavy cargo test"}}]}}'
AB_TEXT='{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"Now the file."}]}}'
AB_STOP='{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}'
AB_DONE='{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Report: done."}]}}'
ab_agent() {  # ab_agent <agent id> <tool use id> <epoch its transcript was last written> [last entry]
  printf '%s\n' "${4:-$AB_CUT}" > "$AB_DIR/agent-$1.jsonl"
  printf '{"toolUseId":"%s"}\n' "$2" > "$AB_DIR/agent-$1.meta.json"
  set_fixture_mtime "$AB_DIR/agent-$1.jsonl" "$3"
}
ab_agent $AB_ID1 toolu_01QZG4UGsefgtSvDM7bMuwMo 1797891908
ab_agent $AB_ID2 toolu_01T43L464z4MzLzj9B9oPnvb 1797891908
AB_LOG="$SCRIPT_DIR/fixtures/abandoned-worker/events.jsonl"
ab_log() { sed -e 's/r-1797870954-4f7a/r-cur/g' -e 's/d108ee76-cd40-401e-b505-a4c8f4d34a6b/s1/g' "$AB_LOG"; }
export CLAUDE_PID=$$  # this test is the session's process, started long after both last wrote
ab_log | grep -v '"agent.end"' >> "$STATE/events.jsonl"
r=$(reason "$(pre ta1 rotation:worker 's1#5 retry')")
expect_has "restart: workers with no end on record keep their slots" "$r" "toolu_01QZG4UGsefgtSvDM7bMuwMo.*toolu_01T43L464z4MzLzj9B9oPnvb"
ab_log | grep '"agent.end"' | head -1 >> "$STATE/events.jsonl"
r=$(reason "$(pre ta0 rotation:worker 's1#5 retry')")
expect_has "abandoned, but no registry of running sessions: it keeps its slot" "$r" "toolu_01QZG4UGsefgtSvDM7bMuwMo"
register_session "$HOME/.claude" $$ s1
expect_eq "restart: the abandoned worker frees its slot" "$(pre ta2 rotation:worker 's1#5 retry')" ""
r=$(reason "$(pre ta3 rotation:worker 's2#1 other')")
expect_has "restart: the worker not given up still counts" "$r" "toolu_01T43L464z4MzLzj9B9oPnvb"
case "$r" in *toolu_01QZG4UGsefgtSvDM7bMuwMo*) bad "restart: the abandoned one is no longer named" "$r" ;; *) ok "restart: the abandoned one is no longer named" ;; esac
# agent_log.sh end by name alone, with no id: the id is the one the name was started with
henv env ROTATION_AGENT_STATUS=abandoned bash "$KBIN/agent_log.sh" end r89-o1-7 >/dev/null
expect_eq "restart: agent_log.sh end <name> frees the slot too" "$(pre ta4 rotation:worker 's2#1 other')" ""
# marked abandoned while it runs on: its transcript is written after the end
ev '{"kind":"agent.end","rotationId":"r-cur","dispatch":{"id":"ta2"}}'
ev '{"kind":"agent.end","rotationId":"r-cur","dispatch":{"id":"ta4"}}'
expect_eq "fixture: one place taken again" "$(pre ta5 rotation:worker 's3#1 one')" ""
set_fixture_mtime "$AB_DIR/agent-$AB_ID1.jsonl" "$((AB_END + 60))"
expect_has "abandoned but still writing its transcript: it keeps its slot" "$(reason "$(pre ta6 rotation:worker 's4#1 two')")" "toolu_01QZG4UGsefgtSvDM7bMuwMo"
set_fixture_mtime "$AB_DIR/agent-$AB_ID1.jsonl" 1797891908
ev '{"kind":"agent.start","rotationId":"r-cur","agent":{"name":"r89-split","id":"'$AB_ID1'","role":"worker"}}'
expect_has "registered again after the end: it keeps its slot" "$(reason "$(pre ta7 rotation:worker 's4#1 two')")" "toolu_01QZG4UGsefgtSvDM7bMuwMo"

# a silent transcript may be one long call or reply: the worker has stopped when its process is gone, its reply is
# finished or it was stopped by hand
AB_FIRST=toolu_01QZG4UGsefgtSvDM7bMuwMo
ab_case() {  # ab_case <name> [session]: the first real worker, of that session (s1), recorded abandoned just now
  AB_AT=$(date +%s); fresh "$1"; AB_DIR="$HOME/.claude/projects/-x-repo/${2:-s1}/subagents"
  rm -rf "${HOME:?}/.claude/projects"; mkdir -p "$AB_DIR"
  ab_log | grep "$AB_FIRST\|r89-split" | sed -e "s/\"ts\":$AB_END/\"ts\":$AB_AT/" -e "s/\"session\":\"s1\"/\"session\":\"${2:-s1}\"/" >> "$STATE/events.jsonl"
}
ab_first() { ab_agent $AB_ID1 $AB_FIRST "$AB_AT" "$1"; }  # its last entry, written at that end however slow the machine
ab_asks=0
ab_keeps() { ab_asks=$((ab_asks + 1)); expect_has "$1: it keeps its slot" "$(reason "$(pre "tk$ab_asks" rotation:worker 's1#5 retry')")" "$AB_FIRST"; }
ab_frees() { ab_asks=$((ab_asks + 1)); expect_eq "$1: its slot is free" "$(pre "tk$ab_asks" rotation:worker 's1#5 retry')" ""
  ev '{"kind":"agent.end","rotationId":"r-cur","dispatch":{"id":"tk'$ab_asks'"}}'; }
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=1\n' > "$CONF"
ab_case running
for c in CALL TEXT CUT; do
  v="AB_$c"; ab_first "${!v}"
  ab_keeps "abandoned, session not restarted, transcript ends inside a turn ($c)"
done
ab_first "$AB_DONE"; ab_frees "session not restarted, but its reply is finished"
ab_first "$AB_STOP"; ab_frees "session not restarted, but it was stopped by hand"

# the worker's process is another one than the caller's, which started after its last write
sleep 300 & host=$!
host_up=$(date +%s)
sleep 1.1
ab_case second; ab_first "$AB_CALL"
sleep 1.1
changed() { echo "\"sessionSince\":$(date +%s)000"; }  # the process changed session just now
session_caller "$TMP/caller.sh" "$HOME/.claude" s1
CALLER="bash $TMP/caller.sh"
register_session "$HOME/.claude" $$ s-test
register_session "$HOME/.claude" $host s1
ab_keeps "the same session is still open in the worker's process"
register_session "$HOME/.claude" $host s2 "$host_up" here "$(changed)"
ab_keeps "the worker's process went to another session (/resume), the worker inside its call"
register_session "$HOME/.claude" $host s2 "$host_up" elsewhere "$(changed)"
ab_keeps "the same, registered from another pid namespace"
mkdir -p "$HOME/.claude/projects/-x-other/s2/subagents"
echo "$AB_CALL" > "$HOME/.claude/projects/-x-other/s2/subagents/agent-$AB_ID1.jsonl"
register_session "$HOME/.claude" $host s2 "$host_up" here "$(changed)"
ab_keeps "that session belongs to another project, the worker writes there"
rm -r "$HOME/.claude/projects/-x-other"
SESSION_VERSION=2.1.339 register_session "$HOME/.claude" $host s2 "$host_up"
ab_keeps "an earlier process whose Claude Code is too old to register a change of session"
register_session "$HOME/.claude" $host s2 "$host_up"
ab_frees "the only earlier process is of another session and never changed it"
register_session "$HOME/.claude" $host s2 "$host_up" here "\"sessionSince\":${host_up}000"
ab_frees "the only earlier process is of another session since before the worker's last write"
register_session "$HOME/.claude" $host s2 "$(date +%s)" elsewhere "$(changed)"
ab_frees "a process of another pid namespace changed session, but started after the worker's last write"
SESSION_VERSION=0.179.0 register_session "$HOME/.claude" $host s2 "$host_up" here '"marspotAgent":"codex"'
ab_frees "the only earlier process is another CLI, which marspot registers"
register_session "$HOME/.claude" $host s2 "$(($(date +%s) - 3600))" here "$(changed)"
ab_frees "a process that changed session is gone, its pid handed on"
register_session "$HOME/.claude" $host s2 "$host_up"
mkdir -p "$HOME/.claude/projects/-x-repo/s2/subagents"
cp "$AB_DIR/agent-$AB_ID1.meta.json" "$HOME/.claude/projects/-x-repo/s2/subagents/"
ab_keeps "the worker's process changed session (/clear) with the worker in it"
register_session "$HOME/.claude" $host s1 $(($(date +%s) - 3600))
ab_frees "that pid was handed to a process younger than its entry"
register_session "$HOME/.claude" $host s1 "$(date +%s)" elsewhere
ab_keeps "the session is registered from another pid namespace"
echo '{"pid":' > "$HOME/.claude/sessions/$host.json"
ab_keeps "an entry of the registry cannot be read"
register_session "$HOME/.claude" $host s1
# after /clear the worker writes under the later session only
echo "$AB_CALL" > "$HOME/.claude/projects/-x-repo/s2/subagents/agent-$AB_ID1.jsonl"
echo "$AB_DONE" > "$AB_DIR/agent-$AB_ID1.jsonl"; set_fixture_mtime "$AB_DIR/agent-$AB_ID1.jsonl" $(($(date +%s) - 60))
ab_keeps "its later transcript, under the session the process changed to, ends inside a call"
rm "$HOME/.claude/projects/-x-repo/s2/subagents/agent-$AB_ID1.jsonl"

ab_case other s0; ab_first "$AB_CALL"
sleep 1.1
register_session "$HOME/.claude" $host s0
ab_keeps "a worker of another session whose process is up"
# checked at a pause, woken by its task since
ev '{"kind":"agent.verified","rotationId":"r-cur","check":{"dispatch":"'$AB_FIRST'","agentId":"'$AB_ID1'"}}'
ab_keeps "a worker that paused once and is inside a call again"
ab_first "$AB_DONE"; ab_frees "a worker checked at its finished reply"
ab_stop() { ev '{"kind":"agent.stop","rotationId":"r-cur","agent":{"name":"r89-split","id":"'$AB_ID1'","role":"worker"'"$1"'},"dispatch":{"id":"'$AB_FIRST'"}}'; }
ab_stop ',"paused":["b1"]'
ab_keeps "a worker paused on its own task, which will wake it"
# TaskStop on a paused worker writes nothing to its transcript and runs no stop hook: the result is in the caller's
ab_taskstop() {  # ab_taskstop <transcript of the caller> <agent id> <epoch>
  python3 -c '
import datetime, json, sys
aid, ts = sys.argv[1], datetime.datetime.fromtimestamp(int(sys.argv[2]), datetime.timezone.utc)
done = {"message": f"Successfully stopped task: {aid} (w)", "task_id": aid, "task_type": "local_agent", "command": "w"}
print(json.dumps({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t9",
      "content": json.dumps(done)}]}, "timestamp": ts.strftime("%Y-%m-%dT%H:%M:%S.000Z"), "toolUseResult": done}))' "$2" "$3" > "$1"
}
AB_CALLER="${AB_DIR%/subagents}.jsonl"
ab_taskstop "$AB_CALLER" a0000000000000000 $(($(date +%s) + 2)); ab_keeps "paused, and TaskStop stopped another agent"
ab_taskstop "$AB_CALLER" $AB_ID1 $(($(date +%s) - 60)); ab_keeps "paused, stopped with TaskStop before it wrote last"
ab_taskstop "$AB_CALLER" $AB_ID1 $(($(date +%s) + 2)); ab_frees "a paused worker its session stopped with TaskStop"
rm "$AB_CALLER"
ab_taskstop "$AB_DIR/agent-a0000000000000001.jsonl" $AB_ID1 $(($(date +%s) + 2)); ab_frees "a paused worker the executor stopped with TaskStop"
rm "$AB_DIR/agent-a0000000000000001.jsonl"
ab_keeps "fixture: paused again without the result of a TaskStop"
ab_first "$AB_DONE"; ab_stop ''; ab_frees "a worker that stopped for good after a pause"
ab_stop ',"paused":["b1"]'; sleep 1.1
kill $host; wait $host 2>/dev/null
ab_frees "a paused worker, its process gone"
ab_case othergone s0; ab_first "$AB_CALL"
sleep 1.1
ab_frees "a worker of another session whose process is gone, its entry left behind"
# recorded abandoned while it ran, it went on and finished: the stop hook ends no abandoned worker, it records the check
sleep 300 & host=$!
host_up=$(date +%s)
sleep 1.1
ab_check() {  # ab_check <transcript> [background tasks]
  ev '{"kind":"agent.verified","ts":'$(($(date +%s) + 20))',"rotationId":"r-cur","check":{"dispatch":"'$AB_FIRST'","agentId":"'$AB_ID1'","transcript":"'"$1"'"},"backgroundTasks":'"${2:-[]}"'}'
}
ab_later() { echo "$1" > "$2"; set_fixture_mtime "$2" $(($(date +%s) + 20)); }  # written well after the end
ab_case later; ab_first "$AB_CALL"
register_session "$HOME/.claude" $host s1 "$host_up"
ab_later "$AB_DONE" "$AB_DIR/agent-$AB_ID1.jsonl"
ab_keeps "it wrote a reply after its end, which no stop hook has seen"
ab_check "$AB_DIR/agent-$AB_ID1.jsonl"
ab_frees "it finished after its end, seen by the stop hook"
ab_case elsewhere; ab_first "$AB_CALL"
AB_OTHER="$HOME/.claude/projects/-x-other/s2/subagents"; mkdir -p "$AB_OTHER"
register_session "$HOME/.claude" $host s2 "$host_up" here "\"sessionSince\":$(($(date +%s) + 5))000"
ab_check "$AB_OTHER/none.jsonl"
ab_keeps "a check whose transcript is not there"
AB_BG="$AB_OTHER/agent-$AB_ID1.jsonl"
ab_later '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"running in background with ID: b1"}]}}
'"$AB_DONE" "$AB_BG"
ab_check "$AB_BG" '[{"id":"b1","type":"shell","status":"running"}]'
ab_keeps "it paused on its own task in a session of another project"
# the hook checks an agent once; the log is rewritten with a check that saw no task
grep -v '"agent.verified"' "$STATE/events.jsonl" > "$TMP/no-check" && cp "$TMP/no-check" "$STATE/events.jsonl"
ab_check "$AB_BG"
ab_frees "it finished in a session of another project (/resume)"
ab_later "$AB_CALL" "$AB_BG"
ab_keeps "it was sent on there and is inside a call"

# the same through the real hooks. After /resume the worker's transcript goes on in the later session from the middle, with
# no .meta.json beside it or one without the call's id: only the files of its earlier session name its dispatch
AB_FIN='{"type":"assistant","effort":"medium","message":{"model":"claude-opus-5-6","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}'
AB_RESULT='{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}'
AB_TASK='{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"running in background with ID: b7"}]}}'
AB_B7='[{"id":"b7","type":"shell","status":"running"}]'
ab_live() {  # ab_live <name> [entry before its open call]: dispatched, registered and recorded abandoned inside a call
  rm -rf "${HOME:?}/.claude/projects"; mkdir -p "$AB_DIR"; fresh "$1"
  pre "$AB_FIRST" rotation:worker 's1#1 live' >/dev/null
  [ -n "${AB_UNREG:-}" ] || henv env ROTATION_AGENT_ID=$AB_ID1 bash "$KBIN/agent_log.sh" start live worker opus >/dev/null
  AB_AT=$(date +%s); ab_first "${2:+$2
}$AB_CALL"
  [ -n "${AB_RUNNING:-}" ] || henv env ROTATION_AGENT_STATUS=abandoned bash "$KBIN/agent_log.sh" end live >/dev/null
  register_session "$HOME/.claude" $host s2 "$host_up" here "\"sessionSince\":$((AB_AT + 1))000"
}
ab_finish() {  # ab_finish <project> [.meta.json there] [background tasks]: its reply ends in session s2, the stop hook runs
  local d="$HOME/.claude/projects/$1/s2/subagents"
  mkdir -p "$d"; printf '%s\n' "$AB_RESULT" "$AB_FIN" > "$d/agent-$AB_ID1.jsonl"
  # a minute after its abandoned end, so that only what the hook records can say that it finished
  python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
for e in rows:
    if e["kind"] == "agent.end" and e["agent"].get("status") == "abandoned":
        e["ts"] -= 60
open(sys.argv[1], "w").writelines(json.dumps(e, separators=(",", ":")) + "\n" for e in rows)' "$STATE/events.jsonl"
  [ -z "${2:-}" ] || echo "$2" > "$d/agent-$AB_ID1.meta.json"
  printf '{"hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"rotation:worker","agent_transcript_path":"%s","background_tasks":%s}\n' \
    $AB_ID1 "$d/agent-$AB_ID1.jsonl" "${3:-[]}" | henv bash "$KBIN/subagent_stop_hook.sh"
}
ab_live resumed; ab_keeps "/resume to another project, the worker inside its call"
ab_finish -x-other; ab_frees "it finished there, no .meta.json beside its transcript"
ab_live resumed-meta; ab_finish -x-other '{"agentType":"rotation:worker","spawnDepth":1}'
ab_frees "it finished there, a .meta.json without the id of its call"
ab_live resumed-same; ab_finish -x-repo; ab_frees "it finished in another session of the same project"
AB_RUNNING=1 ab_live resumed-running; ab_finish -x-other; ab_frees "never recorded abandoned, it finished in another project"
ab_live resumed-task "$AB_TASK"; ab_finish -x-other '' "$AB_B7"
ab_keeps "it ended its reply there, paused on a task it started before /resume"
AB_RUNNING=1 ab_live resumed-running-task "$AB_TASK"; ab_finish -x-other '' "$AB_B7"
ab_keeps "the same, never recorded abandoned"
# never registered: only the check of its first stop is on record
AB_RUNNING=1 AB_UNREG=1 ab_live unregistered; ab_finish -x-other; ab_frees "never registered, it finished"
AB_RUNNING=1 AB_UNREG=1 ab_live unregistered-task "$AB_TASK"; ab_finish -x-other '' "$AB_B7"
ab_keeps "never registered, paused on its own task after /resume"
AB_UNREG_AT="$HOME/.claude/projects/-x-other/s2/subagents/agent-$AB_ID1.jsonl"
ab_later "$AB_CALL" "$AB_UNREG_AT"; ab_keeps "…woken by it and inside a call"
ab_later "$AB_DONE" "$AB_UNREG_AT"; ab_frees "…its reply finished later"
AB_RUNNING=1 AB_UNREG=1 ab_live unregistered-stopped "$AB_TASK"; ab_finish -x-other '' "$AB_B7"
ab_taskstop "$HOME/.claude/projects/-x-other/s2.jsonl" $AB_ID1 $(($(date +%s) + 2)); ab_frees "never registered, stopped with TaskStop while paused"
ab_live resumed-unlike; mkdir -p "$HOME/.claude/projects/-x-third/s3/subagents"
echo '{"toolUseId":"toolu_other"}' > "$HOME/.claude/projects/-x-third/s3/subagents/agent-$AB_ID1.meta.json"
ab_finish -x-other; ab_keeps "it finished there, but its earlier sessions name different calls"
ab_live resumed-foreign; echo '{"toolUseId":"toolu_other"}' > "$AB_DIR/agent-$AB_ID1.meta.json"
ab_finish -x-other; ab_keeps "an agent of another call finished: this dispatch"

# what cannot be told keeps the slot: whoever knows that the worker has stopped ends its dispatch
ab_end() { henv bash "$KBIN/event.sh" agent.end "dispatch.id=$AB_FIRST" agent.name=r89-split agent.status=fail >/dev/null; }
r=$(reason "$(pre trel1 rotation:worker 's1#5 retry')")
expect_has "the refusal names what holds the slot" "$r" "1 committing workers.*\[$AB_FIRST\]"
expect_has "the refusal says how to free it" "$r" 'event\.sh agent\.end dispatch\.id=.* agent\.name=.* agent\.status=fail'
ab_end; ab_frees "a checked worker whose dispatch was ended as fail"
ab_case unchecked; ab_first "$AB_CALL"
register_session "$HOME/.claude" $host s1 "$host_up"
ab_keeps "fixture: an unchecked worker inside a call"
ab_end; ab_frees "an unchecked worker whose dispatch was ended as fail"
kill $host; wait $host 2>/dev/null
CALLER=
unset CLAUDE_PID
# the hour a clock change repeats, and the one before: a ps that prints either in the zone it is asked for
mkdir "$TMP/ps-bin"
cat > "$TMP/ps-bin/ps" <<'EOF'
#!/bin/sh
exec python3 -c 'import os, time; print(time.strftime("%a %b %d %H:%M:%S %Y", time.localtime(int(os.environ["PS_AT"]))))'
EOF
chmod +x "$TMP/ps-bin/ps"
for at in 1792888200 1792891800; do
  expect_eq "process start in the repeated hour ($at)" "$(PS_AT=$at TZ=Europe/Berlin PATH="$TMP/ps-bin:$PATH" python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import proc_lib
print(proc_lib.process_started(1))' "$KBIN")" "$at"
done
