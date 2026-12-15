#!/usr/bin/env bash
#
# rotation kernel — the holds the dispatch hook puts on a new dispatch beyond its type, model and effort, against a
# throwaway project with hand-written payloads and a synthetic events log:
#
#   cap       committing workers (worker / worker-mech) of the round still running, counted from the log: the
#             fourth is refused in enforce mode under the default ROTATION_MAX_COMMITTERS=3, naming the three; a
#             reviewer is not counted; one whose end is recorded frees a place, a paused one does not; a running
#             worker of an earlier round is not counted; the conf raises the cap and 0 turns it off; observe mode
#             records the hold and allows the call
#   redesign  a step whose review fails twice in the round goes back to design: event.sh records step.redesign once;
#             worker dispatches for the step are refused until a design.review pass of it (a fail does not clear it),
#             other steps and a reviewer-plan dispatch for it are not; fails of an earlier round do not count
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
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
henv() { ( cd "$REPO" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
# fresh <name>: a new state directory for round r-cur with the manager session s1 open
fresh() {
  STATE="$TMP/$1"; mkdir -p "$STATE"
  echo r-cur > "$STATE/rotation.current"
  henv bash "$KBIN/manager_log.sh" start >/dev/null
}
# ev <json>: one synthetic event line
ev() { printf '%s\n' "$1" >> "$STATE/events.jsonl"; }
# pre <tool_use_id> <subagent_type> <description>: the PreToolUse payload of the manager session's Agent call
pre() {
  python3 -c '
import json, sys
tid, st, desc = sys.argv[1:4]
print(json.dumps({"session_id": "s1", "hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_use_id": tid,
                  "tool_input": {"subagent_type": st, "description": desc, "prompt": "p " + tid}, "cwd": sys.argv[4]}))' \
    "$1" "$2" "$3" "$REPO" | henv bash "$KBIN/dispatch_hook.sh"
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

echo
echo "dispatch_holds_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
