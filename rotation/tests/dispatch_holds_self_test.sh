#!/usr/bin/env bash
#
# rotation kernel — the holds the dispatch hook puts on a new dispatch beyond its type, model and effort, against a
# throwaway project with hand-written payloads and a synthetic events log:
#
#   cap       committing workers (worker / worker-mech) of the round still running, counted from the log: the
#             fourth is refused in enforce mode under the default ROTATION_MAX_COMMITTERS=3, naming the three; a
#             reviewer is not counted; one whose end is recorded frees a place, a paused one does not; a running
#             worker of an earlier round is not counted; the conf raises the cap and 0 turns it off; observe mode
#             records the hold and allows the call; a worker recorded as abandoned by its agent id alone frees its
#             place once its process is gone, its reply finished (also later, or in another project, once the stop
#             hook has seen it), it was stopped by hand or with TaskStop, or its dispatch was ended as fail, which the
#             refusal names; it keeps it while it may still run: inside one long call or reply of a process still up
#             (this session's, an earlier one of the same session, another session's, or one that has changed session
#             since, by /resume without a trace of the worker there), still writing its transcript, paused on its own
#             task, registered again, or where the registry of running sessions cannot tell
#   redesign  a step whose review fails twice in the round goes back to design: event.sh records step.redesign once;
#             worker dispatches for the step are refused until a design.review pass of it (a fail does not clear it),
#             other steps and a reviewer-plan dispatch for it are not; fails of an earlier round do not count
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
FROZEN_LOG=""
cleanup() {
  [ -z "$FROZEN_LOG" ] || chflags nouchg "$FROZEN_LOG" || return
  rm -rf "${TMP:?}"
}
trap cleanup EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
. "$SCRIPT_DIR/fixtures/timestamps.sh"
. "$SCRIPT_DIR/fixtures/sessions.sh"
unset CLAUDE_CONFIG_DIR CLAUDE_PID  # the registry of the session that happens to run this test
TMP=$(cd "$TMP" && pwd -P)
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
count() { python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["kind"] == sys.argv[2]))' "$1" "$2"; }
last_dispatch() { python3 -c '
import json, sys
last = None
for l in open(sys.argv[1]):
    if l.strip():
        e = json.loads(l)
        if e["kind"] == "agent.dispatch":
            last = e["dispatch"]
print(eval(sys.argv[2], {"d": last}))' "$1" "$2"; }

REPO="$TMP/repo"
mkdir -p "$REPO/.claude/rotation"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
CONF="$TMP/rotation.conf"
STATE=""
henv() { ( cd "${HENV_CWD:-$REPO}" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
# fresh <name>: a new state directory for round r-cur with the manager session s1 open
fresh() {
  STATE="$TMP/$1"; mkdir -p "$STATE"
  echo r-cur > "$STATE/rotation.current"
  henv bash "$KBIN/manager_log.sh" start >/dev/null
}
# ev <json>: one synthetic event line
ev() { printf '%s\n' "$1" >> "$STATE/events.jsonl"; }
# pre <tool_use_id> <subagent_type> <description>: the PreToolUse payload of the manager session's Agent call; the
# prompt names the kernel's role file, so the hook adds no note about it
pre() {
  python3 -c '
import json, sys
tid, st, desc, cwd, session, kdir = sys.argv[1:7]
role = st.removeprefix("rotation:").replace("worker-sonnet", "worker")
prompt = f"Read {kdir}/roles/{role}.md first. p {tid}"
print(json.dumps({"session_id": session, "hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_use_id": tid,
                  "tool_input": {"subagent_type": st, "description": desc, "prompt": prompt}, "cwd": cwd}))' \
    "$1" "$2" "$3" "${HENV_CWD:-$REPO}" "${4:-s1}" "$(cd "$KBIN/.." && pwd)" | henv ${CALLER:-} bash "$KBIN/dispatch_hook.sh"
}
reason() { printf '%s' "$1" | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t)["hookSpecificOutput"]["permissionDecisionReason"] if t.strip() else "")'; }

# ── cap ─────────────────────────────────────────────────────────────────
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
fresh cap
# a worker of the previous round that never ended: not this round's
ev '{"kind":"agent.dispatch","ts":1,"rotationId":"r-old","dispatch":{"id":"old1","decision":"allow","type":"worker","description":"s0#1 old"}}'
expect_eq "1st worker allowed" "$(pre tu1 rotation:worker 's1#1 parser')" ""
expect_eq "2nd (worker-mech) allowed" "$(pre tu2 rotation:worker-mech 's2#1 rename')" ""
expect_eq "a reviewer is not a committing worker" "$(pre tr1 rotation:reviewer 's1#1 review')" ""
expect_eq "3rd allowed: the earlier round's open worker is not counted" "$(pre tu3 rotation:worker 's3#1 lexer')" ""
out=$(pre tu4 rotation:worker 's4#1 emitter'); r=$(reason "$out")
expect_has "4th refused over the default cap of 3" "$r" 'ROTATION_MAX_COMMITTERS=3'
expect_has "the refusal names the running workers" "$r" "s1#1 parser.*s2#1 rename.*s3#1 lexer"
expect_eq "the refused dispatch is recorded deny with its hold" "$(last_dispatch "$STATE/events.jsonl" 'd["decision"], [h["hold"] for h in d["held"]], len(d["held"][0]["running"])')" "('deny', ['committers'], 3)"
# tu1 ends (the SubagentStop hook's agent.end names its dispatch); tu2 is paused on its own task: still running
ev '{"kind":"agent.end","ts":2,"rotationId":"r-cur","agent":{"name":"w1","id":"a1","status":"ok"},"dispatch":{"id":"tu1","toolUseId":"tu1"}}'
ev '{"kind":"agent.start","ts":2,"rotationId":"r-cur","agent":{"name":"w2","id":"a2","role":"worker"}}'
ev '{"kind":"agent.stop","ts":3,"rotationId":"r-cur","agent":{"name":"w2","id":"a2","paused":["b1"]},"dispatch":{"id":"tu2","toolUseId":"tu2"}}'
ev '{"kind":"agent.verified","ts":3,"rotationId":"r-cur","check":{"dispatch":"tu2","agentId":"a2"}}'
expect_eq "an ended worker frees a place" "$(pre tu5 rotation:worker 's4#1 emitter')" ""
r=$(reason "$(pre tu6 rotation:worker 's5#1 linker')")
expect_has "a paused worker still counts" "$r" "s2#1 rename"
expect_has "the refusal names the new running one" "$r" "s4#1 emitter"
case "$r" in *"s1#1 parser"*) bad "the ended worker is no longer named" "$r" ;; *) ok "the ended worker is no longer named" ;; esac
# a check with no registered agent is the end of an unregistered worker
ev '{"kind":"agent.verified","ts":4,"rotationId":"r-cur","check":{"dispatch":"tu3","agentId":"a3"}}'
expect_eq "a checked, unregistered worker has ended" "$(pre tu7 rotation:worker 's5#1 linker')" ""
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=5\n' > "$CONF"
expect_eq "the conf raises the cap" "$(pre tu8 rotation:worker 's6#1 docs')" ""
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=0\n' > "$CONF"
for i in 1 2 3; do pre "tz$i" rotation:worker "s9#$i more" >/dev/null; done
expect_eq "0 turns the cap off" "$(last_dispatch "$STATE/events.jsonl" 'd["decision"], d["held"]')" "('allow', [])"
printf 'ROTATION_DISPATCH_MODE=observe\n' > "$CONF"
expect_eq "observe: over the cap is allowed" "$(pre tu9 rotation:worker 's7#1 more')" ""
expect_eq "observe: the hold is recorded" "$(last_dispatch "$STATE/events.jsonl" 'd["decision"], [h["hold"] for h in d["held"]]')" "('allow', ['committers'])"

# ── cap: a worker given up after a session restart ───────────────────────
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
  fresh "$1"; AB_DIR="$HOME/.claude/projects/-x-repo/${2:-s1}/subagents"
  rm -rf "${HOME:?}/.claude/projects"; mkdir -p "$AB_DIR"
  ab_log | grep "$AB_FIRST\|r89-split" | sed -e "s/\"ts\":$AB_END/\"ts\":$(date +%s)/" -e "s/\"session\":\"s1\"/\"session\":\"${2:-s1}\"/" >> "$STATE/events.jsonl"
}
ab_first() { ab_agent $AB_ID1 $AB_FIRST "$(date +%s)" "$1"; }  # its last entry, written now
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

# ── redesign ────────────────────────────────────────────────────────────
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=0\n' > "$CONF"
fresh redesign
ev '{"kind":"agent.start","ts":1,"rotationId":"r-cur","agent":{"name":"rv1","id":"r1","role":"reviewer"}}'
ev '{"kind":"agent.start","ts":1,"rotationId":"r-cur","agent":{"name":"rp1","id":"plan1","role":"reviewer"}}'
# two fails of the same step in an earlier round
for t in 1 2; do
  ev "{\"kind\":\"review.result\",\"ts\":1,\"rotationId\":\"r-old\",\"review\":{\"step\":\"s9\",\"try\":$t,\"verdict\":\"fail\",\"points\":1,\"reviewer\":\"rv1\"}}"
done
registered_review() {
  local step=$1 try=$2 verdict=$3 type=$4 kind=$5 prefix=$6
  local id="$type-$step-$try-$verdict"
  henv bash "$KBIN/event.sh" agent.start "agent.id=$id" "agent.name=$id" agent.role=reviewer     agent.review.family=codex "agent.review.type=$type" "agent.review.dispatch=$id" "agent.review.step=$step"     "agent.review.attempt=int:$try" >/dev/null || return
  local evidence=()
  if [ "$kind" = review.result ]; then evidence=(review.sha=HEAD); fi
  henv bash "$KBIN/event.sh" "$kind" ${evidence[@]+"${evidence[@]}"} "$prefix.step=$step" "$prefix.try=int:$try" "$prefix.verdict=$verdict"     "$prefix.points=int:1" "$prefix.reviewer=$id" "$prefix.dispatch=$id" >/dev/null
}
review() { registered_review "$@" reviewer review.result review; }
design() { registered_review "$@" reviewer-plan design.review design; }
review s7 1 fail
expect_eq "one failed review: no step.redesign" "$(count "$STATE/events.jsonl" step.redesign)" 0
expect_eq "one failed review: the step's worker is allowed" "$(pre tw1 rotation:worker 's7#2 retry')" ""
review s7 2 pass
review s7 3 fail
expect_eq "the second failed review records step.redesign" "$(count "$STATE/events.jsonl" step.redesign)" 1
expect_eq "step.redesign names the step and its two failed reviews" \
  "$(python3 -c 'import json,sys; e=[json.loads(l) for l in open(sys.argv[1]) if "step.redesign" in l][0]; print(e["step"]["id"], e["step"]["fails"], len(e["step"]["reviews"]))' "$STATE/events.jsonl")" "s7 2 2"
review s7 4 fail
expect_eq "fixture: event.sh recorded the four reviews (and the two of the earlier round)" "$(count "$STATE/events.jsonl" review.result)" 6
expect_eq "a third failed review records no second step.redesign" "$(count "$STATE/events.jsonl" step.redesign)" 1
r=$(reason "$(pre tw2 rotation:worker 's7#5 again')")
expect_has "a worker for the step is refused" "$r" "step s7 failed review 2 times in this round.*design\.review"
r=$(reason "$(pre tw3 rotation:worker-mech 's7#5 again')")
expect_has "worker-mech for the step is refused" "$r" "step s7"
expect_eq "another step's worker is allowed" "$(pre tw4 rotation:worker 's8#1 other')" ""
expect_eq "a reviewer-plan for the step is allowed" "$(pre tw5 rotation:reviewer-plan 's7#5 review the design')" ""
expect_eq "fails of an earlier round do not hold the step" "$(pre tw6 rotation:worker 's9#3 new round')" ""
design s7 5 fail >/dev/null 2>&1
expect_has "a failing design review keeps the hold" "$(reason "$(pre tw7 rotation:worker 's7#5 again')")" "step s7"
out=$(henv bash "$KBIN/event.sh" design.review design.step=s7 design.verdict=maybe design.reviewer=rp1 2>&1); rc=$?
expect_eq "design.review refuses a verdict other than pass or fail" "$rc" 2
design s7 5 pass >/dev/null 2>&1
expect_eq "a passing design review releases the step" "$(pre tw8 rotation:worker 's7#5 after redesign')" ""


# the Sonnet implementation type uses the accepted step class and shares the existing holds
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=1\n' > "$CONF"
fresh sonnet
PLAN_DIR="bundles/main/bundle-a"
mkdir -p "$REPO/$PLAN_DIR" "$REPO/subdir"
PLAN="$PLAN_DIR/r1.plan.md"
printf '# Plan one\n' > "$REPO/$PLAN"
printf '# Plan two\n' > "$REPO/$PLAN_DIR/r2.plan.md"
henv bash "$KBIN/step.sh" add s1 --class general --plan "$PLAN" implement >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s2 --class mech --plan "$PLAN" rename >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s3 --class hard redesign >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s4 classify >/dev/null 2>&1 || exit 1
expect_has "Sonnet refuses a hard step" "$(reason "$(pre ts3 rotation:worker-sonnet 's3#1 design')")" "general or mech"
expect_has "Sonnet refuses an unclassified step" "$(reason "$(pre ts4 rotation:worker-sonnet 's4#1 classify')")" "general or mech"
expect_has "Sonnet requires a step in the active plan" "$(reason "$(pre ts5 rotation:worker-sonnet 's5#1 unknown')")" "general or mech"
henv bash "$KBIN/step.sh" add s6 --class general implement >/dev/null || exit 1
expect_has "Sonnet refuses a general step without a plan" "$(reason "$(pre ts-no-plan rotation:worker-sonnet 's6#1 implement')")" "worker-sonnet requires a step with a known plan"
expect_eq "Opus can implement a general step without a plan" "$(pre tw-no-plan rotation:worker 's6#1 implement')" ""
ev '{"kind":"agent.end","rotationId":"r-cur","dispatch":{"id":"tw-no-plan"}}'
expect_has "a clean general step cannot start with Sonnet at attempt two" "$(reason "$(pre ts-attempt rotation:worker-sonnet 's1#2 implement')")" "first implementation attempt"
expect_has "Sonnet cannot start from outside the registered round" "$(reason "$(pre ts-outside rotation:worker-sonnet 's1#1 implement' other-session)")" "registered round"
printf 'ROTATION_AGENT_TYPE_WORKER_SONNET=project-sonnet\n' >> "$CONF"
expect_has "a project alias cannot stand in for the shipped Sonnet definition" "$(reason "$(pre ts-custom project-sonnet 's1#1 implement')")" "shipped rotation:worker-sonnet definition"
expect_eq "Claude Sonnet may implement general" "$(pre ts1 rotation:worker-sonnet 's1#1 implement')" ""
expect_eq "Sonnet has the medium Claude tier"   "$(last_dispatch "$STATE/events.jsonl" 'd["expected"]["model"], d["expected"]["effort"], d["expected"]["tier"]')"   "('claude-sonnet-5-6', 'medium', 'sonnet-medium')"
expect_has "a Sonnet worker occupies the shared cap" "$(reason "$(pre tw1 rotation:worker 's2#1 rename')")" "ROTATION_MAX_COMMITTERS=1"
expect_has "a Sonnet launch observes that same cap" "$(reason "$(pre ts2 rotation:worker-sonnet 's2#1 rename')")" "ROTATION_MAX_COMMITTERS=1"
ev '{"kind":"agent.unverified","ts":1,"rotationId":"r-cur","check":{"dispatch":"ts1","agentId":"missing-result"}}'
expect_eq "missing evidence does not turn the same attempt into a failed review" "$(pre ts-resume rotation:worker-sonnet 's1#1 resume')" ""
ev '{"kind":"agent.end","ts":2,"rotationId":"r-cur","dispatch":{"id":"ts-resume"}}'
expect_eq "Claude Sonnet may implement mech" "$(pre ts2b rotation:worker-sonnet 's2#1 rename')" ""
ev '{"kind":"agent.end","ts":2,"rotationId":"r-cur","dispatch":{"id":"ts2b"}}'
ev '{"kind":"agent.start","ts":1,"rotationId":"r-cur","agent":{"name":"rv1","id":"r1","role":"reviewer"}}'
review s1 1 fail || exit 1
expect_has "a real failed review refuses Sonnet for the same step" "$(reason "$(pre ts-retry rotation:worker-sonnet 's1#2 retry')")" "retry it through the Opus worker route"
expect_has "resubmitting attempt 1 after the failed review cannot reuse Sonnet" "$(reason "$(pre ts-reuse rotation:worker-sonnet 's1#1 retry')")" "retry it through the Opus worker route"
expect_eq "the same retry can use the normal worker" "$(pre tw-opus rotation:worker 's1#2 retry')" ""
expect_eq "the normal retry still expects Opus medium"   "$(last_dispatch "$STATE/events.jsonl" 'd["expected"]["model"], d["expected"]["effort"]')" "('claude-opus-5-6', 'medium')"
ev '{"kind":"agent.end","ts":2,"rotationId":"r-cur","dispatch":{"id":"tw-opus"}}'
review s1 2 fail || exit 1
expect_has "Sonnet is also held by redesign" "$(reason "$(pre ts-hold rotation:worker-sonnet 's1#3 after two fails')")" 'back to design'
design s1 3 pass >/dev/null || exit 1
expect_has "redesign does not restart the Sonnet assignment" "$(reason "$(pre ts-replan rotation:worker-sonnet 's1#1 after redesign')")" 'retry it through the Opus worker route'
expect_eq "redesign releases the original retry route" "$(pre tw-replan rotation:worker 's1#3 after redesign')" ""
ev '{"kind":"agent.end","ts":2,"rotationId":"r-cur","dispatch":{"id":"tw-replan"}}'

out=$(henv bash "$KBIN/event.sh" agent.dispatch dispatch.id=external-s2 dispatch.type=worker-sonnet 2>&1); rc=$?
expect_eq "the manual entry cannot write Sonnet dispatch evidence" "$rc" 2
expect_has "the manual entry points to kernel-owned evidence" "$out" 'recorded only by the kernel'
printf 'ROTATION_DISPATCH_MODE=observe\n' > "$CONF"
expect_has "the explicit Sonnet type requires enforce" "$(reason "$(pre ts-observe rotation:worker-sonnet 's2#1 observe')")" 'ROTATION_DISPATCH_MODE=enforce'

printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_MAX_COMMITTERS=0\n' > "$CONF"
fresh product_retry
henv bash "$KBIN/step.sh" add s1 --class general --plan "$PLAN" implement >/dev/null || exit 1
ev '{"kind":"step.start","rotationId":"r-cur","step":{"id":"s1","base":"bbb222","tier":"main"}}'
ev '{"kind":"arbiter.suggest","rotationId":"r-cur","arbiter":{"step":"s1","action":"rerun-same","cause":"env"}}'
expect_eq "an environment rerun preserves eligibility" "$(pre ts-env rotation:worker-sonnet 's1#1 resume')" ""
ev '{"kind":"arbiter.suggest","rotationId":"r-cur","arbiter":{"step":"s1","action":"retry-same"}}'
expect_has "a product retry suggestion blocks another Sonnet attempt" "$(reason "$(pre ts-again rotation:worker-sonnet 's1#1 fix')")" 'product rework'
expect_eq "the product retry can use Opus" "$(pre tw-again rotation:worker 's1#2 fix')" ""
henv bash "$KBIN/step.sh" add s2 --class general --plan "$PLAN" repair >/dev/null || exit 1
ev '{"kind":"step.start","rotationId":"r-cur","step":{"id":"s2","base":"bbb222","tier":"main"}}'
ev '{"kind":"step.fail","rotationId":"r-cur","step":{"id":"s2","try":1,"evidence":"product failure"}}'
expect_has "a product failure is enough before the arbiter runs" "$(reason "$(pre ts-product rotation:worker-sonnet 's2#1 fix')")" 'product rework'

fresh earlier_review
printf 'r-prev\n' > "$STATE/rotation.current"
case_plan="$PLAN_DIR/R1.plan.md"
if [ -f "$REPO/$case_plan" ]; then
  echo "plan alias: native case-insensitive lookup"
else
  ln -s r1.plan.md "$REPO/$case_plan"
  echo "plan alias: symlink on a case-sensitive volume"
fi
HENV_CWD="$REPO/subdir" henv bash "$KBIN/step.sh" add s1 --class general --plan "$case_plan#s1" implement >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s2 --class general implement >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s3 --class general --plan "$PLAN" implement >/dev/null || exit 1
review s1 1 fail || exit 1
review s2 1 fail || exit 1
review s3 1 fail || exit 1
henv bash "$KBIN/step.sh" replan s3 --plan "$PLAN_DIR/r2.plan.md" >/dev/null || exit 1
printf '# Revised plan one\n' > "$REPO/$PLAN"
printf 'r-cur\n' > "$STATE/rotation.current"
henv bash "$KBIN/step.sh" add s1 --class general --plan "$REPO/$PLAN#s1" implement >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s2 --class general --plan "$PLAN" implement >/dev/null || exit 1
henv bash "$KBIN/step.sh" add s3 --class general --plan "$PLAN" implement >/dev/null || exit 1
expect_eq "mixed-case relative and canonical absolute inputs record the same plan path" "$(grep -Fc "\"plan\":\"$PLAN#s1\"" "$STATE/events.jsonl")" 2
expect_has "a prior review on the mixed-case alias blocks Sonnet under the canonical plan" "$(reason "$(HENV_CWD="$REPO/subdir" pre ts-earlier rotation:worker-sonnet 's1#1 retry')")" 'retry it through the Opus worker route'
expect_eq "a historical review without a plan does not block a known plan" "$(pre ts-old-no-plan rotation:worker-sonnet 's2#1 implement')" ""
expect_has "a historical failure follows the original plan after that round replans" "$(reason "$(pre ts-return-plan rotation:worker-sonnet 's3#1 retry')")" 'retry it through the Opus worker route'
review s2 2 fail || exit 1
henv bash "$KBIN/step.sh" replan s2 --plan "$PLAN_DIR/r2.plan.md" >/dev/null || exit 1
expect_has "a current-round failure still applies after a replan" "$(reason "$(pre ts-current-replan rotation:worker-sonnet 's2#1 retry')")" 'retry it through the Opus worker route'
HENV_CWD="$REPO/subdir" henv bash "$KBIN/step.sh" replan s1 --plan "$PLAN_DIR/r2.plan.md#s1" >/dev/null || exit 1
expect_has "replan stores a project-relative plan path" "$(grep -F '"kind":"step.replan"' "$STATE/events.jsonl")" '"plan":"bundles/main/bundle-a/r2\.plan\.md#s1"'
expect_eq "another plan number in the same bundle can reuse an id after a review failure" "$(pre ts-other-review rotation:worker-sonnet 's1#1 implement')" ""


fresh confirmed_review
ev '{"kind":"review.result","rotationId":"r-cur","review":null}'
henv bash "$KBIN/step.sh" add s1 --class general --plan "$PLAN" implement >/dev/null || exit 1
pre ts-review rotation:reviewer 's1#1 review' >/dev/null || exit 1
henv bash "$KBIN/event.sh" agent.start agent.id=sonnet-review agent.name=sonnet-review \
  agent.role=reviewer agent.review.family=claude agent.review.type=reviewer \
  agent.review.dispatch=ts-review agent.review.step=s1 agent.review.attempt=int:1 >/dev/null || exit 1
henv bash "$KBIN/event.sh" review.result review.sha=HEAD review.step=s1 review.try=int:1 \
  review.verdict=fail review.points=int:1 review.reviewer=sonnet-review review.dispatch=ts-review >/dev/null || exit 1
expect_eq "an unconfirmed review failure does not block Sonnet" "$(pre ts-pending rotation:worker-sonnet 's1#1 implement')" ""
transcript="$TMP/agent-sonnet-review.jsonl"
printf '%s\n' '{"type":"assistant","effort":"medium","message":{"role":"assistant","model":"claude-opus-5-6","content":[{"type":"text","text":"fixture"}]}}' > "$transcript"
printf '%s\n' '{"toolUseId":"ts-review"}' > "${transcript%.jsonl}.meta.json"
printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"sonnet-review","agent_type":"rotation:reviewer","agent_transcript_path":"%s","background_tasks":[]}\n' \
  "$transcript" | henv bash "$KBIN/subagent_stop_hook.sh" || exit 1
expect_has "the confirmed failure blocks Sonnet in the current round" \
  "$(reason "$(pre ts-confirmed rotation:worker-sonnet 's1#1 implement')")" 'retry it through the Opus worker route'
printf 'r-next\n' > "$STATE/rotation.current"
henv bash "$KBIN/step.sh" add s1 --class general --plan "$PLAN" implement >/dev/null || exit 1
expect_has "the confirmed failure follows the same plan across rounds" \
  "$(reason "$(pre ts-confirmed-history rotation:worker-sonnet 's1#1 implement')")" 'retry it through the Opus worker route'
henv bash "$KBIN/step.sh" replan s1 --plan "$PLAN_DIR/r2.plan.md" >/dev/null || exit 1
expect_eq "the confirmed historical failure does not carry to a different plan" \
  "$(pre ts-confirmed-other-plan rotation:worker-sonnet 's1#1 implement')" ""

fresh earlier_product
ev '{"kind":"step.add","rotationId":"r-prev","step":{"id":"s1","class":"general","plan":"main/bundle-a/r1.plan.aaaaaaaa.md"}}'
ev '{"kind":"arbiter.suggest","rotationId":"r-prev","arbiter":{"step":"s1","action":"retry-same"}}'
ev '{"kind":"step.add","rotationId":"r-prev","step":{"id":"s2","class":"general","plan":"main/bundle-a/r1.plan.md"}}'
ev '{"kind":"step.start","rotationId":"r-prev","step":{"id":"s2","base":"bbb222","tier":"main"}}'
ev '{"kind":"step.fail","rotationId":"r-prev","step":{"id":"s2","try":1,"evidence":"product failure"}}'
ev '{"kind":"step.add","rotationId":"r-old","step":{"id":"s3","class":"general","plan":"main/bundle-a/r1.plan.md"}}'
ev '{"kind":"arbiter.suggest","rotationId":"r-old","arbiter":{"step":"s3","action":"retry-same"}}'
ev '{"kind":"step.add","rotationId":"r-cur","step":{"id":"s1","class":"general","plan":"main/bundle-a/r1.plan.bbbbbbbb.md"}}'
ev '{"kind":"step.add","rotationId":"r-cur","step":{"id":"s2","class":"general","plan":"main/bundle-a/r1.plan.md"}}'
ev '{"kind":"step.add","rotationId":"r-cur","step":{"id":"s3","class":"general","plan":"main/bundle-b/r1.plan.md"}}'
expect_has "an earlier round product suggestion for the same plan blocks Sonnet" "$(reason "$(pre ts-earlier-advice rotation:worker-sonnet 's1#1 retry')")" 'product rework'
expect_has "an earlier round product failure for the same plan blocks Sonnet" "$(reason "$(pre ts-earlier-fail rotation:worker-sonnet 's2#1 retry')")" 'product rework'
expect_eq "another plan can reuse an id with a prior product failure" "$(pre ts-other-plan rotation:worker-sonnet 's3#1 implement')" ""

fresh off_mode
henv bash "$KBIN/step.sh" add s1 --class general implement >/dev/null || exit 1
printf 'ROTATION_DISPATCH_MODE=off\n' > "$CONF"
expect_has "off still refuses Sonnet" "$(reason "$(pre ts-off rotation:worker-sonnet 's1#1 implement')")" 'requires ROTATION_DISPATCH_MODE=enforce'
expect_eq "off records the Sonnet rejection" "$(last_dispatch "$STATE/events.jsonl" 'd["decision"]')" deny

printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
fresh append_error
henv bash "$KBIN/step.sh" add s1 --class general --plan "$PLAN" implement >/dev/null || exit 1
before=$(count "$STATE/events.jsonl" agent.dispatch)
cp "$STATE/events.jsonl" "$TMP/full-dispatch-log.jsonl"
if [ "$(uname -s)" = Darwin ]; then
  # Bash 3.2 needs to write temporary here-documents before the hook appends its event.
  FROZEN_LOG="$STATE/events.jsonl"
  chflags uchg "$FROZEN_LOG" || exit 1
  out=$(pre ts-unwritable rotation:worker-sonnet 's1#1 implement' 2>/dev/null)
  chflags nouchg "$FROZEN_LOG" || exit 1
  FROZEN_LOG=""
else
  out=$(ulimit -f 0; pre ts-unwritable rotation:worker-sonnet 's1#1 implement' 2>/dev/null)
fi
expect_eq "a Sonnet dispatch fails closed when its event cannot be appended" "$(reason "$out")" 'worker-sonnet dispatch could not be recorded'
expect_eq "the unwritable log gained no dispatch" "$(count "$STATE/events.jsonl" agent.dispatch)" "$before"
cmp -s "$STATE/events.jsonl" "$TMP/full-dispatch-log.jsonl" && ok "the rejected append left every byte intact" || bad "the rejected append changed the log"
expect_eq "the same dispatch succeeds with a writable log" "$(pre ts-unwritable rotation:worker-sonnet 's1#1 implement')" ""
expect_eq "the control records one new dispatch" "$(count "$STATE/events.jsonl" agent.dispatch)" "$((before + 1))"

fresh policy_error
before=$(count "$STATE/events.jsonl" agent.dispatch)
ORIGINAL_KBIN=$KBIN
BROKEN="$TMP/broken"
mkdir "$BROKEN"
cp -R "$KBIN" "$BROKEN/bin"
cp "$KBIN/../roles.tsv" "$KBIN/../tasks.tsv" "$BROKEN/"
printf 'tier\tfamily\tstatus\nsonnet-medium\tclaude\tactive\n' > "$BROKEN/tiers.tsv"
KBIN="$BROKEN/bin"
# the broken copy's tables are read only while ~/.config/rotation is absent; the fixture made one for worker-backend
worker_backend_none
out=$(pre ts-broken rotation:worker-sonnet 's1#1 implement')
expect_has "a policy error denies Sonnet" "$(reason "$out")" 'requires a successful dispatch check'
expect_eq "the failing policy did not admit a dispatch" "$(count "$STATE/events.jsonl" agent.dispatch)" "$before"
printf '%s\n' 'printf "%s" "$UNSET_DISPATCH_FIXTURE"' > "$BROKEN/bin/lib.sh"
out=$(pre ts-aborted rotation:worker-sonnet 's1#1 implement' 2>/dev/null); rc=$?
expect_eq "a shell error returns a usable hook result" "$rc" 0
expect_has "a shell error before policy evaluation denies Sonnet" "$(reason "$out")" 'requires a successful dispatch check'
cp "$ORIGINAL_KBIN/lib.sh" "$BROKEN/bin/lib.sh"
KBIN=$ORIGINAL_KBIN
touch "$BROKEN/.rotation-release"
printf 'type\nkernel_role\nworker\n' > "$BROKEN/roles.tsv"
printf '%s\n' "$BROKEN" > "$REPO/.claude/rotation/kernel.path"
out=$(pre ts-old rotation:worker-sonnet 's1#1 implement')
expect_has "an older pinned release cannot admit Sonnet" "$(reason "$out")" 'supported kernel'
worker_backend subagent

echo
echo "dispatch_holds_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
