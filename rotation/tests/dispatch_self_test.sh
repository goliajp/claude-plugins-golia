#!/usr/bin/env bash
#
# rotation kernel — the dispatch records: dispatch_hook.sh (PreToolUse on Agent), the check the SubagentStop hook
# adds, and the watchdog's DEVIATION, against a throwaway project with hand-written payloads and transcripts.
#
#   observe   a normal dispatch, one whose model and effort differ from the type's tier, and a general-purpose one
#             are all recorded as agent.dispatch and none is refused; when they stop: agent.verified,
#             agent.deviation (model,effort), agent.deviation (type); the watchdog does not say DEVIATION
#   evidence  a transcript with the model and effort removed, and a transcript that does not exist, give
#             agent.unverified, never agent.verified
#   enforce   the normal one and one passing the tier's own values are allowed; the mismatch and general-purpose are
#             refused with the type list; a one-time permit allows one escalated dispatch, not a second; a
#             deviation makes the watchdog say DEVIATION (17)
#   scope     the manager session and its agents' chain only: before manager.start, another session, an agent of
#             another session, after manager.stop, mode off, an agent nobody dispatched: nothing recorded
#   project   a project's own type has no expectation and is checked as agent.unverified "project type"
#   payload   a 2 MB prompt still reaches the hook (stdin, not argv); 8 hooks writing at once leave 8 whole lines
#   lanes     a dispatch from an agent registered in a lane is recorded in that lane's log
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
KDIR="$(cd "$KBIN/.." && pwd)"
# a prompt that names the kernel's role file, so the hook adds no note about it: role <type> <text>
role() { printf 'Read %s/roles/%s.md first. %s' "$KDIR" "$1" "$2"; }
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
kinds() { [ -f "$1" ] && python3 -c 'import json,sys; print(" ".join(json.loads(l)["kind"] for l in open(sys.argv[1]) if l.strip()))' "$1" || echo "(none)"; }
# field <events> <kind> <python expression over e> : the expression for the last event of that kind
field() { python3 -c '
import json, sys
last = None
for l in open(sys.argv[1]):
    if l.strip():
        e = json.loads(l)
        if e["kind"] == sys.argv[2]:
            last = e
print(eval(sys.argv[3], {"e": last}) if last else "(none)")' "$1" "$2" "$3"; }

REPO="$TMP/repo"; STATE="$TMP/state"; TX="$TMP/tx"
mkdir -p "$REPO/.claude/rotation" "$STATE" "$TX"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
EV="$STATE/events.jsonl"
CONF="$TMP/rotation.conf"
: > "$CONF"
henv() { ( cd "$REPO" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
# the committer cap is off here: dispatch_holds_self_test covers it
mode() { printf 'ROTATION_DISPATCH_MODE=%s\nROTATION_MAX_COMMITTERS=0\n' "$1" > "$CONF"; }

# pre <tool_use_id> <prompt> <subagent_type or -> [model] [effort] [caller agent id]
# env: DESC the description, SID the session id (default s1), TP the payload's transcript_path
pre() {
  python3 -c '
import json, os, sys
tid, prompt, st, model, effort, caller = (sys.argv[1:] + [""] * 6)[:6]
ti = {"description": os.environ.get("DESC", "d"), "prompt": prompt}
if st != "-": ti["subagent_type"] = st
if model: ti["model"] = model
if effort: ti["effort"] = effort
p = {"session_id": os.environ.get("SID", "s1"), "hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_input": ti, "cwd": sys.argv[7]}
if tid != "-": p["tool_use_id"] = tid
if os.environ.get("TP"): p["transcript_path"] = os.environ["TP"]
if caller: p.update(agent_id=caller, agent_type="rotation:executor", effort="medium")
print(json.dumps(p))' "$1" "$2" "$3" "${4:-}" "${5:-}" "${6:-}" "$REPO" | henv bash "$KBIN/dispatch_hook.sh"
}
# transcript <agent id> <tool_use_id or -> <prompt> <model or -> <effort or -> : a subagent transcript and its .meta.json
transcript() {
  python3 - "$TX/agent-$1.jsonl" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
path, tid, prompt, model, effort = sys.argv[1:]
def entry(req, ctx):
    a = {"type": "assistant", "requestId": req, "message": {"role": "assistant", "content": [{"type": "text", "text": "done"}],
         "usage": {"input_tokens": 10, "cache_read_input_tokens": ctx, "cache_creation_input_tokens": 5, "output_tokens": 7}}}
    if model != "-": a["message"]["model"] = model
    if effort != "-": a["effort"] = effort
    return json.dumps(a) + "\n"
with open(path, "w") as f:
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    # two API calls, the first in two entries (one per content block)
    f.write(entry("req-1", 1000))
    f.write(entry("req-1", 1000))
    f.write(entry("req-2", 3000))
if tid != "-":
    json.dump({"agentType": "x", "toolUseId": tid}, open(path[:-6] + ".meta.json", "w"))
PY
}
stop() { printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"x","agent_transcript_path":"%s","background_tasks":[{"id":"b1","command":"sleep 1","status":"running"}]}' "$1" "${2:-$TX/agent-$1.jsonl}" | henv bash "$KBIN/subagent_stop_hook.sh"; }

# ── scope: no round running ─────────────────────────────────────────────
out=$(pre tu0 "p0" rotation:worker); rc=$?
expect_eq "no round running: exit 0, silent" "$rc [$out]" "0 []"
expect_eq "no round running: nothing recorded" "$(kinds "$EV")" "(none)"
henv bash "$KBIN/manager_log.sh" start >/dev/null
expect_eq "fixture: manager.start opens the scope" "$(kinds "$EV")" "manager.start"
out=$(SID=s9 pre tu0 "p0" rotation:worker)
expect_eq "another session of the project: nothing recorded" "$out $(kinds "$EV")" " manager.start"
out=$(SID=s9 pre tu0 "p0" general-purpose "" "" a-other)
expect_eq "an agent nobody registered or dispatched: nothing recorded" "$out $(kinds "$EV")" " manager.start"

# ── observe: three dispatches, all recorded, none refused ───────────────
out=$(DESC="s3#2 fix the parser" pre tu1 "$(role worker "prompt one")" rotation:worker)
expect_eq "observe normal: allowed (no output)" "$out" ""
expect_eq "observe normal: agent.dispatch" "$(kinds "$EV")" "manager.start agent.dispatch"
expect_eq "normal dispatch: type, expected tier values, no mismatch" \
  "$(field "$EV" agent.dispatch 'e["dispatch"]["subagentType"], e["dispatch"]["type"], e["dispatch"]["role"], e["dispatch"]["expected"]["model"], e["dispatch"]["expected"]["effort"], e["dispatch"]["expected"]["tier"], e["dispatch"]["mismatch"], e["dispatch"]["decision"], e["dispatch"]["mode"]')" \
  "('rotation:worker', 'worker', 'worker', 'claude-opus-5-5', 'medium', 'main', [], 'allow', 'observe')"
expect_eq "step and attempt from the description" "$(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"]')" "('s3', 2)"
expect_has "dispatch carries both table versions" "$(field "$EV" agent.dispatch 'e["dispatch"]["tables"]')" "'roles': '[0-9a-f]{12}', 'tiers': '[0-9a-f]{12}'"
out=$(pre tu2 "$(role worker "prompt two")" rotation:worker sonnet low)
expect_eq "observe mismatch: allowed" "$out" ""
expect_eq "no step prefix: step and attempt null" "$(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"]')" "(None, None)"
expect_eq "mismatch dispatch: the two fields named" "$(field "$EV" agent.dispatch 'e["dispatch"]["model"], e["dispatch"]["effort"], e["dispatch"]["mismatch"]')" "('sonnet', 'low', ['model', 'effort'])"
out=$(pre tu3 "prompt three" -)
expect_eq "observe general-purpose: allowed" "$out" ""
expect_eq "general-purpose dispatch: no type, no expectation" "$(field "$EV" agent.dispatch 'e["dispatch"]["subagentType"], e["dispatch"]["type"], e["dispatch"]["expected"]')" "('general-purpose', None, None)"
expect_eq "observe: three agent.dispatch" "$(kinds "$EV")" "manager.start agent.dispatch agent.dispatch agent.dispatch"

transcript a1 tu1 "prompt one" claude-opus-5-5 medium
transcript a2 tu2 "prompt two" claude-sonnet-5-5 low
transcript a3 tu3 "prompt three" claude-opus-5-5 medium
stop a1
expect_eq "normal stop: agent.verified" "$(kinds "$EV" | awk '{print $NF}')" "agent.verified"
expect_eq "verified: dispatch matched by the tool call id, actual = expected" \
  "$(field "$EV" agent.verified 'e["check"]["agentId"], e["check"]["actual"]["model"], e["check"]["actual"]["effort"], e["check"]["diff"], e["backgroundTasks"][0]["id"]')" \
  "('a1', 'claude-opus-5-5', 'medium', [], 'b1')"
expect_eq "verified carries the dispatch's tool call id, step, attempt; calls and max context" \
  "$(field "$EV" agent.verified 'e["check"]["toolUseId"], e["check"]["step"], e["check"]["attempt"], e["check"]["actual"]["calls"], e["check"]["actual"]["maxContext"]')" \
  "('tu1', 's3', 2, 2, 3015)"
stop a2
expect_eq "mismatch stop: agent.deviation" "$(kinds "$EV" | awk '{print $NF}')" "agent.deviation"
expect_eq "deviation names model and effort" "$(field "$EV" agent.deviation 'e["check"]["diff"], e["check"]["actual"]["model"], e["check"]["expected"]["model"]')" \
  "(['model', 'effort'], 'claude-sonnet-5-5', 'claude-opus-5-5')"
out=$(henv bash "$KBIN/watchdog.sh" --once); rc=$?
[ "$rc" -ne 17 ] && ok "observe: a deviation is not a watchdog DEVIATION (exit $rc)" || bad "observe: DEVIATION reported" "$out"
expect_eq "observe: the watchdog line does not mention it" "$(printf '%s' "$out" | grep -c DEVIATION)" "0"
stop a3
expect_eq "general-purpose stop: agent.deviation (type)" "$(field "$EV" agent.deviation 'e["check"]["agentId"], e["check"]["diff"]')" "('a3', ['type'])"
n=$(grep -c . "$EV")
stop a1
expect_eq "a second stop of the same agent: no second check" "$(grep -c . "$EV")" "$n"
stop a-nobody "$TX/none.jsonl"
expect_eq "an agent nobody dispatched or registered: nothing" "$(grep -c . "$EV")" "$n"

# ── evidence: no actual value is missing evidence, not zero deviation ──
pre tu4 "prompt four" rotation:reviewer >/dev/null
transcript a4 tu4 "prompt four" - -
stop a4
expect_eq "transcript without model and effort: agent.unverified" "$(kinds "$EV" | awk '{print $NF}')" "agent.unverified"
expect_eq "unverified says what is missing" "$(field "$EV" agent.unverified 'e["check"]["reason"], e["check"]["diff"]')" "('model and effort not in the transcript', [])"
# nothing ties a stopped agent to its dispatch (no .meta.json, no transcript to read the prompt from): no check,
# the dispatch stays open (in flight) rather than being counted as anything
pre tu5 "prompt five" rotation:research >/dev/null
n=$(grep -c . "$EV")
stop a5 "$TX/agent-a5.jsonl"
expect_eq "no transcript and no .meta.json: no check, the dispatch stays open" "$(grep -c . "$EV")" "$n"
# the .meta.json is there, the transcript is not: matched by the tool call id, unverified
pre tu6 "prompt six" rotation:research >/dev/null
transcript a6 tu6 "prompt six" claude-opus-5-5 medium
rm "$TX/agent-a6.jsonl"
stop a6
expect_eq "meta left, transcript gone: unverified, transcript not found" "$(field "$EV" agent.unverified 'e["check"]["agentId"], e["check"]["reason"]')" "('a6', 'transcript not found')"
# matched by the prompt when there is no .meta.json
pre tu7 "prompt seven" rotation:research >/dev/null
transcript a7 - "prompt seven" claude-sonnet-5-5 low
stop a7
expect_eq "no .meta.json: matched by the prompt" "$(field "$EV" agent.verified 'e["check"]["agentId"]')" "a7"
expect_eq "checks so far: 2 verified, 2 deviation, 2 unverified" \
  "$(kinds "$EV" | tr ' ' '\n' | grep -E 'agent\.(verified|deviation|unverified)' | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')" \
  "agent.deviation=2 agent.unverified=2 agent.verified=2 "

# ── a registered agent: its agent.end carries the actual values ───────
ROTATION_AGENT_ID=a8 henv bash "$KBIN/agent_log.sh" start w8 worker claude-opus-5-5 "task" >/dev/null
transcript a8 - "unrelated" claude-opus-5-5 medium
stop a8
expect_eq "registered worker: agent.end with actual and background tasks" \
  "$(field "$EV" agent.end 'e["agent"]["name"], e["actual"]["model"], e["actual"]["effort"], e["backgroundTasks"][0]["status"]')" \
  "('w8', 'claude-opus-5-5', 'medium', 'running')"
stop a8 "$TMP/missing.jsonl" >/dev/null
expect_eq "…recorded once" "$(kinds "$EV" | tr ' ' '\n' | grep -c '^agent.end$')" "1"

# a dispatched and registered executor: every agent.stop names its dispatch, the first one also checks it
pre tx9 "exec prompt" rotation:executor >/dev/null
ROTATION_AGENT_ID=a9 henv bash "$KBIN/agent_log.sh" start rot-9 rotation claude-opus-5-5 "round" >/dev/null
transcript a9 tx9 "exec prompt" claude-opus-5-5 medium
stop a9
expect_eq "executor stop 1: agent.stop then agent.verified" "$(kinds "$EV" | awk '{print $(NF-1), $NF}')" "agent.stop agent.verified"
expect_eq "agent.stop: dispatch id and tool call id, calls, max context" \
  "$(field "$EV" agent.stop 'e["dispatch"]["id"], e["dispatch"]["toolUseId"], e["actual"]["calls"], e["actual"]["maxContext"]')" \
  "('tx9', 'tx9', 2, 3015)"
stop a9
expect_eq "executor stop 2 (a later reply): agent.stop only, still naming the dispatch" \
  "$(kinds "$EV" | awk '{print $(NF-1), $NF}') $(field "$EV" agent.stop 'e["dispatch"]["toolUseId"]')" "agent.verified agent.stop tx9"
transcript a10 - "x" - -
ROTATION_AGENT_ID=a10 henv bash "$KBIN/agent_log.sh" start w10 worker m "t" >/dev/null
rm "$TX/agent-a10.jsonl"
stop a10
expect_eq "no transcript: calls and max context null, dispatch null" "$(field "$EV" agent.end 'e["actual"]["calls"], e["actual"]["maxContext"], e["dispatch"]')" "(None, None, None)"

# ── the round's chain: a subagent whose own dispatch was recorded ─────
# Claude Code keeps a subagent's transcript at <session>/subagents/agent-<id>.jsonl beside the session's <session>.jsonl
mkdir -p "$TX/s1/subagents"
printf '{"agentType":"rotation:worker","toolUseId":"tu1"}' > "$TX/s1/subagents/agent-a1.meta.json"
out=$(TP="$TX/s1.jsonl" DESC="s3#2 sub" pre tc1 "sub prompt" rotation:research "" "" a1)
expect_eq "a subagent started by a recorded dispatch: its own dispatch recorded" "$(field "$EV" agent.dispatch 'e["dispatch"]["toolUseId"], e["dispatch"]["caller"]["agentId"]')" "('tc1', 'a1')"
printf '{"agentType":"rotation:worker","toolUseId":"tu-unknown"}' > "$TX/s1/subagents/agent-a-x.meta.json"
n=$(grep -c . "$EV")
pre tc2 "x" rotation:research "" "" a-x >/dev/null
expect_eq "a subagent whose dispatch is not on record: nothing" "$(grep -c . "$EV")" "$n"
pre - "no tool call id" rotation:research >/dev/null
expect_has "no tool call id: a 64-bit random dispatch id" "$(field "$EV" agent.dispatch 'e["dispatch"]["id"]')" '^d-[0-9a-f]{16}$'

# ── a project's own type: no expectation, checked as unverified ──────────
printf 'ROTATION_AGENT_TYPE_WORKER=mywork\n' > "$CONF"
pre tp1 "own type" mywork >/dev/null
expect_eq "project type: mapped to the kernel type, no expectation" \
  "$(field "$EV" agent.dispatch 'e["dispatch"]["subagentType"], e["dispatch"]["type"], e["dispatch"]["expected"], e["dispatch"]["projectType"]')" \
  "('mywork', 'worker', None, True)"
transcript ap1 tp1 "own type" claude-sonnet-5-5 low
stop ap1
expect_eq "project type: agent.unverified, reason project type" "$(field "$EV" agent.unverified 'e["check"]["agentId"], e["check"]["reason"], e["check"]["diff"]')" "('ap1', 'project type', [])"
: > "$CONF"

# ── off: no check at the stop of an earlier dispatch ────────────────────
pre tf1 "off later" rotation:research >/dev/null
transcript af1 tf1 "off later" claude-sonnet-5-5 low
mode off
n=$(grep -c . "$EV")
stop af1
expect_eq "off: the stop of a recorded dispatch is not checked" "$(grep -c . "$EV")" "$n"
: > "$CONF"

# ── payload size and concurrent writes ──────────────────────────────────
python3 -c '
import json, sys
print(json.dumps({"session_id": "s1", "tool_name": "Agent", "tool_use_id": "tbig", "cwd": sys.argv[1],
                  "tool_input": {"subagent_type": "rotation:worker", "description": "big", "prompt": "x" * 2000000}}))' "$REPO" > "$TMP/big.json"
henv bash "$KBIN/dispatch_hook.sh" < "$TMP/big.json" >/dev/null
expect_eq "a 2 MB prompt: recorded" "$(field "$EV" agent.dispatch 'e["dispatch"]["toolUseId"]')" "tbig"
n=$(grep -c '"agent.dispatch"' "$EV")
long=$(python3 -c 'print("d" * 6000)')
for i in 1 2 3 4 5 6 7 8; do DESC="s$i#1 $long" pre "tpar$i" "parallel $i" rotation:worker >/dev/null & done
wait
expect_eq "8 hooks at once: 8 more dispatches" "$(grep -c '"agent.dispatch"' "$EV")" "$((n + 8))"
expect_eq "8 hooks at once: every line parses, each tool call once" \
  "$(python3 -c 'import json,sys; ids=[json.loads(l)["dispatch"]["toolUseId"] for l in open(sys.argv[1]) if l.strip() and json.loads(l)["kind"] == "agent.dispatch"]; print(sorted(i for i in ids if i and i.startswith("tpar")))' "$EV")" \
  "['tpar1', 'tpar2', 'tpar3', 'tpar4', 'tpar5', 'tpar6', 'tpar7', 'tpar8']"

# ── enforce ─────────────────────────────────────────────────────────────
mode enforce
n=$(grep -c . "$EV")
out=$(pre te1 "$(role worker "e one")" rotation:worker)
expect_eq "enforce normal: allowed" "$out" ""
out=$(pre te2 "$(role worker "e two")" rotation:worker opus medium)
expect_eq "enforce, the tier's own values passed: allowed" "$out" ""
out=$(pre te3 "e three" rotation:worker sonnet low)
expect_eq "enforce mismatch: refused" "$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["permissionDecision"])')" "deny"
expect_has "the refusal names the field and lists the types" "$out" "model 'sonnet' is not the 'claude-opus-5-5'.*rotation:collector \(lean: claude-sonnet-5-5 low\)"
out=$(pre te4 "e four" general-purpose)
expect_has "enforce general-purpose: refused, types listed" "$out" '"permissionDecision": "deny".*general-purpose is not a rotation agent type.*rotation:executor \(main'
expect_eq "enforce: all four recorded, decisions" \
  "$(python3 -c 'import json,sys; print(" ".join(json.loads(l)["dispatch"]["decision"] for l in open(sys.argv[1]) if "agent.dispatch" in l))' "$EV" | awk '{print $(NF-3), $(NF-2), $(NF-1), $NF}')" \
  "allow allow deny deny"
transcript ae3 te3 "e three" claude-sonnet-5-5 low
stop ae3
expect_eq "a refused dispatch is never checked" "$(kinds "$EV" | awk '{print $NF}')" "agent.dispatch"
# a one-time permit: one escalated dispatch allowed, the second refused
printf 'r-1796000000-abcd\n' > "$STATE/rotation.current"
henv bash "$KBIN/event.sh" permit.issue permit.id=p1 permit.type=worker permit.model=claude-fable-5-2 permit.effort=medium permit.tier=best permit.step=s5 >/dev/null
out=$(DESC="s5#1 escalate" pre te5 "$(role worker "e five")" rotation:worker fable medium)
expect_eq "permit: the escalated dispatch is allowed" "$out" ""
expect_eq "permit: spent, and the dispatch expects the permit's values" \
  "$(kinds "$EV" | awk '{print $(NF-1), $NF}') $(field "$EV" agent.dispatch 'e["dispatch"]["expected"]["model"], e["dispatch"]["expected"]["permit"]')" \
  "agent.dispatch permit.use ('claude-fable-5-2', 'p1')"
transcript ae5 te5 "e five" claude-fable-5-2 medium
stop ae5
expect_eq "permit: actual = the permit's values → verified" "$(field "$EV" agent.verified 'e["check"]["agentId"]')" "ae5"
out=$(DESC="s5#2 again" pre te6 "e six" rotation:worker fable medium)
expect_has "permit spent: the same escalation again is refused" "$out" '"deny"'
pre te7 "e seven" rotation:worker >/dev/null
transcript ae7 te7 "e seven" claude-sonnet-5-5 low
stop ae7
out=$(henv bash "$KBIN/watchdog.sh" --once); rc=$?
expect_eq "enforce: watchdog after a deviation: DEVIATION (17)" "$rc" 17
expect_has "the DEVIATION line" "$out" '^DEVIATION n=[0-9]+ last=ae7 type=rotation:worker diff=model,effort expected=claude-opus-5-5/medium actual=claude-sonnet-5-5/low '

# ── off ─────────────────────────────────────────────────────────────────
mode off
n=$(grep -c . "$EV")
out=$(pre to1 "o one" general-purpose)
expect_eq "off: allowed, nothing recorded" "$out $(grep -c . "$EV")" " $n"
out=$(henv bash "$KBIN/watchdog.sh" --once); rc=$?
[ "$rc" -ne 17 ] && ok "off: the watchdog does not read deviations (exit $rc)" || bad "off: DEVIATION still reported" "$out"
: > "$CONF"
henv bash "$KBIN/manager_log.sh" stop done >/dev/null
n=$(grep -c . "$EV")
pre tz1 "after stop" rotation:worker >/dev/null
expect_eq "after manager.stop: the session's calls are no longer recorded" "$(grep -c . "$EV")" "$n"

# ── lanes: the caller's lane gets the record ────────────────────────────
R2="$TMP/repo2"
mkdir -p "$R2/.claude/rotation" "$R2/.claude/rotation-lanes/l2" "$R2/.claude/rotation-state/lanes/l2"
git -C "$R2" init -q -b develop
printf 'ROTATION_LANE_NAME=main\n' > "$R2/.claude/rotation/rotation.conf"
printf 'ROTATION_BASE_BRANCH=lane-l2\n' > "$R2/.claude/rotation-lanes/l2/rotation.conf"
(cd "$R2" && ROTATION_LANE=l2 ROTATION_AGENT_ID=ex-l2 bash "$KBIN/agent_log.sh" start rot-l2 rotation m "lane round" >/dev/null)
before=$(kinds "$R2/.claude/rotation-state/lanes/l2/events.jsonl")
printf '{"session_id":"s1","tool_name":"Agent","tool_input":{"subagent_type":"rotation:research","prompt":"%s"},"agent_id":"ex-l2","cwd":"%s"}' "$(role research x)" "$R2" \
  | (cd "$R2" && bash "$KBIN/dispatch_hook.sh")
expect_eq "lane: the dispatch is in the caller's lane log" "$(kinds "$R2/.claude/rotation-state/lanes/l2/events.jsonl")" "$before agent.dispatch"
expect_eq "lane: the dispatch names the lane" "$(field "$R2/.claude/rotation-state/lanes/l2/events.jsonl" agent.dispatch 'e.get("lane")')" "l2"
expect_eq "lane: nothing in the first lane's log" "$(kinds "$R2/.claude/rotation-state/events.jsonl")" "(none)"

# ── ROTATION_DISPATCH_STEP and the role-file note ───────────────────────
STATE="$TMP/state-step"; EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-1796000000-beef\n' > "$STATE/rotation.current"
henv bash "$KBIN/manager_log.sh" start >/dev/null
# conf <dispatch mode or -> <dispatch step or ->
conf() {
  printf 'ROTATION_MAX_COMMITTERS=0\n' > "$CONF"
  [ "$1" = - ] || printf 'ROTATION_DISPATCH_MODE=%s\n' "$1" >> "$CONF"
  [ "$2" = - ] || printf 'ROTATION_DISPATCH_STEP=%s\n' "$2" >> "$CONF"
}
decision() { printf '%s' "$1" | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t)["hookSpecificOutput"].get("permissionDecision", "allow") if t else "allow")'; }
context() { printf '%s' "$1" | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t)["hookSpecificOutput"].get("additionalContext", "") if t else "")'; }
REVIEW_NOTE="Review dispatch descriptions should start with <step>#<try>; this review's verdict will be advisory."
STEP_NOTE="Under ROTATION_DISPATCH_STEP=require a dispatch description starts with <step>#<try> (round#<n> for work outside any step); this one is recorded without a step."

conf enforce require
out=$(DESC="run the round" pre ts1 "$(role executor x)" rotation:executor)
expect_eq "require, enforce: an executor dispatch without a step is refused" "$(decision "$out")" deny
expect_has "…and the refusal says why" "$out" "ROTATION_DISPATCH_STEP=require: the description must start with <step>#<try>"
conf - require
out=$(DESC="run the round" pre ts2 "$(role executor x)" rotation:executor)
expect_eq "require, mode not set: allowed, step null" "$(decision "$out") $(field "$EV" agent.dispatch 'e["dispatch"]["decision"], e["dispatch"]["step"]')" "allow ('allow', None)"
expect_eq "…with the note" "$(context "$out")" "$STEP_NOTE"
expect_eq "…and nothing held: the step rule refuses under enforce alone" "$(field "$EV" agent.dispatch 'e["dispatch"]["held"]')" "[]"
conf enforce require
out=$(DESC="round#1 close up" pre ts3 "$(role worker x)" rotation:worker)
expect_eq "require, enforce: a worker on round#1 is allowed" "$out $(field "$EV" agent.dispatch 'e["dispatch"]["step"]')" " round"
for t in reviewer reviewer-plan; do
  out=$(DESC="look" pre "ts-$t" "$(role "$t" x)" "rotation:$t")
  expect_eq "require, enforce: a $t dispatch without a step is allowed with the review note alone" \
    "$(decision "$out") [$(context "$out")]" "allow [$REVIEW_NOTE]"
done
# a subagent the kernel has no type for is not a dispatch the step rule covers
for t in Explore Plan; do
  out=$(DESC="find the callers" pre "tx-$t" "find the callers" "$t")
  expect_eq "require, enforce: a dispatch to $t without a step is allowed, nothing said" "$out" ""
done
conf - require
out=$(DESC="find the callers" pre tx-none "find the callers" Explore)
expect_eq "require, mode not set: an Explore dispatch without a step has no note" "$out" ""
conf enforce require

# a review under `round` is a review without a step: two fails do not hold round#<n>
for k in 1 2; do
  out=$(DESC="round#$k final look" pre "tr$k" "$(role reviewer "final $k")" rotation:reviewer)
  expect_eq "require, enforce: review round#$k is recorded without a step, with the review note" \
    "$(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"], e["dispatch"]["decision"]') [$(context "$out")]" \
    "(None, None, 'allow') [$REVIEW_NOTE]"
  transcript "ar$k" "tr$k" "final $k" claude-opus-5-5 medium
  stop "ar$k"
  henv bash "$KBIN/event.sh" review.result review.step=round review.try=int:"$k" review.reviewer="ar$k" review.dispatch="tr$k" \
    review.verdict=fail review.points=int:1 review.sha=HEAD >/dev/null 2>&1
done
expect_eq "…both verdicts are review.unlinked" "$(kinds "$EV" | tr ' ' '\n' | grep -cE '^review\.unlinked$') $(kinds "$EV" | tr ' ' '\n' | grep -cE '^(review\.result|step\.redesign)$')" "2 0"
out=$(DESC="round#3 tidy" pre tr3 "$(role worker x)" rotation:worker)
expect_eq "…and a worker on round#3 is still allowed" "$(decision "$out")" allow

# Codex registrations
cenv() { ( cd "$REPO" && env -u CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID=th-codex ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
conf - require
out=$(cenv bash "$KBIN/event.sh" agent.start agent.name=cr1 agent.id=cr1 agent.role=reviewer agent.review.dispatch=gen-r1 \
  agent.review.family=codex agent.review.type=reviewer agent.review.step=round agent.review.attempt=int:1 2>&1); rc=$?
expect_eq "require: a Codex reviewer registered under round is refused" "$rc $(kinds "$EV" | awk '{print $NF}')" "2 review.rejected"
expect_has "…naming a step of its own for the round's review" "$out" "final-review"
out=$(ROTATION_AGENT_ID=a-cw1 cenv bash "$KBIN/agent_log.sh" start cw1 worker gpt-6.3-astra t 2>&1); rc=$?
expect_eq "require: a Codex worker registered without ROTATION_AGENT_STEP is recorded" "$rc $(field "$EV" agent.start 'e["agent"]["name"], "step" in e["agent"]')" "0 ('cw1', False)"
expect_has "…with a warning" "$out" "warning: ROTATION_DISPATCH_STEP=require: cw1 registered without ROTATION_AGENT_STEP"
out=$(ROTATION_AGENT_STEP='s3#2' ROTATION_AGENT_ID=a-cw2 cenv bash "$KBIN/agent_log.sh" start cw2 worker gpt-6.3-astra t 2>&1); rc=$?
expect_eq "…with s3#2: agent.step and agent.attempt, no warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"], e["agent"]["step"], e["agent"]["attempt"]') $(printf '%s' "$out" | grep -c warning)" "0 ('cw2', 's3', 2) 0"
for v in 's3#0' s3 '#2'; do
  out=$(ROTATION_AGENT_STEP="$v" ROTATION_AGENT_ID="a-cwx$v" cenv bash "$KBIN/agent_log.sh" start "cwx$v" worker gpt-6.3-astra t 2>&1); rc=$?
  expect_eq "ROTATION_AGENT_STEP=$v is not <step>#<try>: recorded without step or attempt" \
    "$rc $(field "$EV" agent.start 'e["agent"]["name"], "step" in e["agent"], "attempt" in e["agent"]')" "0 ('cwx$v', False, False)"
  expect_has "…with a warning naming it" "$out" "warning: ROTATION_AGENT_STEP '$v' is not <step>#<try>"
done
out=$(ROTATION_AGENT_ID=a-crv cenv bash "$KBIN/agent_log.sh" start crv reviewer gpt-6.3-astra t 2>&1)
expect_eq "require: a Codex reviewer registered without ROTATION_AGENT_STEP has no step warning" "$(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" 0
out=$(ROTATION_AGENT_ID=a-hw1 henv bash "$KBIN/agent_log.sh" start hw1 worker claude-opus-5-5 t 2>&1); rc=$?
expect_eq "require: a worker registered from a Claude session without ROTATION_AGENT_STEP has no step warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" "0 hw1 0"
# a designer's kernel role is manager; only a manager segment registered without a type is exempt
out=$(ROTATION_AGENT_TYPE=designer ROTATION_AGENT_ID=a-cd1 cenv bash "$KBIN/agent_log.sh" start cd1 manager gpt-6.3-astra t 2>&1); rc=$?
expect_eq "require: a Codex designer registered without ROTATION_AGENT_STEP is recorded" "$rc $(field "$EV" agent.start 'e["agent"]["name"]')" "0 cd1"
expect_has "…with a warning" "$out" "warning: ROTATION_DISPATCH_STEP=require: cd1 registered without ROTATION_AGENT_STEP"
out=$(cenv bash "$KBIN/agent_log.sh" start seg1 manager gpt-6.3-astra m 2>&1); rc=$?
expect_eq "require: a Codex manager segment without a type or ROTATION_AGENT_STEP is recorded without the step warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" "0 seg1 0"

# warn, or nothing set: the step rule is off, the role-file note is not
for v in warn -; do
  conf enforce "$v"
  out=$(DESC="run the round" pre "tw-$v" "$(role executor x)" rotation:executor)
  expect_eq "step rule $v: an executor without a step is allowed, nothing said" "$out" ""
  out=$(DESC="round#1 final look" pre "twr-$v" "$(role reviewer x)" rotation:reviewer)
  expect_eq "step rule $v: a review on round#1 keeps the step round" "$out $(field "$EV" agent.dispatch 'e["dispatch"]["step"]')" " round"
  out=$(cenv bash "$KBIN/event.sh" agent.start agent.name="crw-$v" agent.id="crw-$v" agent.role=reviewer agent.review.dispatch="gen-rw-$v" \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=round agent.review.attempt=int:1 2>&1); rc=$?
  expect_eq "step rule $v: a Codex reviewer registered under round is recorded" "$rc $(kinds "$EV" | awk '{print $NF}')" "0 agent.start"
  out=$(ROTATION_AGENT_ID="a-cww-$v" cenv bash "$KBIN/agent_log.sh" start "cww-$v" worker gpt-6.3-astra t 2>&1); rc=$?
  expect_eq "step rule $v: a Codex worker without ROTATION_AGENT_STEP is recorded, no warning" \
    "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c warning)" "0 cww-$v 0"
done
conf - -
out=$(DESC="s4#1 build" pre tn1 "build it" rotation:worker)
expect_eq "no role file in the prompt: allowed with the note" "$(decision "$out") [$(context "$out")]" \
  "allow [Start the prompt with: Read $KDIR/roles/worker.md first (hardev agent brief worker prints it as role_file).]"
out=$(DESC="s4#1 build" pre tn2 "$(role worker "build it")" rotation:worker)
expect_eq "the role file in the prompt: no note" "$out" ""
out=$(DESC="look" pre tn4 "look at it" rotation:reviewer)
expect_eq "a review without a step or the role file: one note, both sentences" "$(context "$out")" \
  "$REVIEW_NOTE Start the prompt with: Read $KDIR/roles/reviewer.md first (hardev agent brief reviewer prints it as role_file)."
conf - require
printf 'ROTATION_AGENT_TYPE_WORKER=mywork\n' >> "$CONF"
out=$(DESC="s4#1 build" pre tn6 "build it" mywork)
expect_eq "a project's own type without the kernel's role file: no note" "$out" ""
conf - require
out=$(DESC="build" pre tn5 "build it" rotation:worker)
expect_eq "require, a worker without a step or the role file: one note, both sentences" "$(context "$out")" \
  "$STEP_NOTE Start the prompt with: Read $KDIR/roles/worker.md first (hardev agent brief worker prints it as role_file)."
: > "$CONF"

echo
echo "dispatch_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
