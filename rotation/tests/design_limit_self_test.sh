#!/usr/bin/env bash
# A step's design reviews that fail ROTATION_DESIGN_REVIEW_LIMIT times in a row are recorded once as a step.redesign
# with cause design; nothing is held for it.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
MANAGER=claude
SETUP=""

# a new round r-1 without helpers, its reviewers Claude subagents or Codex: limit [extra conf lines…]
round() {
  local limit=$1 line
  shift
  # fresh() of an earlier helper round set the machine's implementation to helper, which refuses those subagents
  worker_backend subagent
  n=$((n + 1))
  STATE="$TMP/state-$n"
  EV="$STATE/events.jsonl"
  mkdir -p "$STATE"
  : > "$CONF"
  [ -z "$limit" ] || echo "ROTATION_DESIGN_REVIEW_LIMIT=$limit" >> "$CONF"
  for line in "$@"; do echo "$line" >> "$CONF"; done
  printf 'r-1\n' > "$STATE/rotation.current"
  run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
}
# a round with helpers (best_helper_lib's fresh) and the limit
helper_round() { fresh claude; echo "ROTATION_DESIGN_REVIEW_LIMIT=4" >> "$CONF"; H=1700; }
must() { "$@" >/dev/null 2>&1 || { SETUP="${SETUP:+$SETUP; }failed: $*"; return 1; }; }

# a Codex reviewer-plan generation <name> [step] registers; verdict <name> <pass|fail> [step] answers for it
register() { must event agent.start "agent.name=$1" "agent.id=$1" agent.role=reviewer "agent.review.dispatch=d-$1" \
  agent.review.family=codex agent.review.type=reviewer-plan "agent.review.step=${2:-s1}" agent.review.attempt=int:1; }
verdict() { event design.review "design.step=${3:-s1}" design.try=int:1 "design.reviewer=$1" "design.dispatch=d-$1" \
  "design.verdict=$2" design.points=int:1; }
design() { register "$1" "${3:-s1}"; must verdict "$@"; }
designs() { local v=$1 i; shift; for i in "$@"; do design "$i" "$v"; done; }
# an implementation review by a Codex reviewer: code <name> <pass|fail>
code() {
  must event agent.start "agent.name=$1" "agent.id=$1" agent.role=reviewer "agent.review.dispatch=d-$1" \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=s1 agent.review.attempt=int:1
  must event review.result review.step=s1 review.try=int:1 "review.reviewer=$1" "review.dispatch=d-$1" "review.verdict=$2" \
    review.points=int:1 review.sha=HEAD
}
# a helper reviewer-plan of s1 at <rev> returns <REVIEW line>; RID collects the dispatch ids
helper_review() {
  H=$((H + 1))
  started reviewer-plan --step s1 --try 1 --rev "$1" --task-file "$TASK"
  [ "$rc" -eq 0 ] || { SETUP="${SETUP:+$SETUP; }rev $1 did not start: $(flat "$out")"; return; }
  RID="${RID:+$RID }$ID"
  finish "$H"
  printf '%s\n' "$2" > "$STANDIN/$H/result.md"
  collected
  HOUT=$out
  [ "$rc" -eq 0 ] || SETUP="${SETUP:+$SETUP; }rev $1 was not collected: $(flat "$out")"
}

# Claude subagents through the hooks: dispatch <tool use id> <subagent type> <description>
claude_dispatch() {
  printf '{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"%s","description":"%s","prompt":"fixture %s"}}\n' \
    "$1" "$2" "$3" "$1" | run bash "$BIN/dispatch_hook.sh" >/dev/null 2>&1
}
# claude_stop <tool use id> <agent id> <subagent type> <model>
claude_stop() {
  local transcript="$TMP/agent-$2.jsonl"
  printf '{"type":"assistant","effort":"medium","message":{"role":"assistant","model":"%s","content":[{"type":"text","text":"fixture"}]}}\n' \
    "$4" > "$transcript"
  printf '{"toolUseId":"%s"}\n' "$1" > "${transcript%.jsonl}.meta.json"
  printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"%s","agent_transcript_path":"%s","background_tasks":[]}\n' \
    "$2" "$3" "$transcript" | run bash "$BIN/subagent_stop_hook.sh" >/dev/null 2>&1
}

# one reading of the log: an expression over of(kind), design (the step.redesign rows with cause design), ids(kind),
# status (of s1 in r-1), effective, last(kind), ledger, pending (the cause-design records calculate() would write now)
# status is read with the limit the round's conf sets, so a verdict counted only for the limit cannot move it unseen
q() {
  # shellcheck disable=SC2046
  env -u ROTATION_DESIGN_REVIEW_LIMIT $(grep -E '^ROTATION_DESIGN_REVIEW_LIMIT=[0-9]+$' "$CONF") \
    PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" "$1" <<'PY'
import json, sys
from review_accounting import Reviews
from rework_lib import calculate

with open(sys.argv[1]) as f:
    events = [json.loads(line) for line in f]
def of(kind): return [e for e in events if e["kind"] == kind]
def last(kind): return (of(kind) or [{}])[-1]
def ids(kind, **match): return [e["id"] for e in of(kind) if all(e[kind.split(".")[1] if kind != "design.review" else "design"].get(k) == v for k, v in match.items())]
design = [e["step"] for e in of("step.redesign") if e["step"].get("cause") == "design"]
ledger = Reviews(events, "r-1")
state = calculate(ledger, "s1")
status = state.status
pending = [t for t in state.transitions if t.get("cause") == "design"]
effective = [e["design"]["dispatch"] for e in ledger.effective if e["kind"] == "design.review"]
print(eval(sys.argv[2]))
PY
}
shape='[(d["schema"], d["cause"], d["hold"], d["fails"], d["ordinal"]) for d in design]'
refused='len([e for e in of("review.rejected") if e["reviewRejection"].get("requestedKind") == "design.review"])'
check() { if [ -n "$SETUP" ]; then bad "$1 (setup: $SETUP)"; SETUP=""; else eq "$@"; fi; }

# ── 1. without the limit ────────────────────────────────────────────────
round ""
designs fail a1 a2 a3 a4 a5 a6 a7 a8 a9 a10
check '1 no limit, 10 failures in a row: no step.redesign at all' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(10, 0)'

# ── 2. four in a row, then a fifth and a sixth ──────────────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
designs fail b1 b2 b3
check '2 three failures: nothing yet' "$(q 'len(of("step.redesign"))')" 0
register b4
err=$(verdict b4 fail 2>&1 >/dev/null); rc=$?
check '2 the fourth failure is recorded' "$rc" 0
check '2 …with one step.redesign: schema 3, cause design, hold observe, fails 4, ordinal 1' "$(q "$shape")" \
  "[(3, 'design', 'observe', 4, 1)]"
check '2 …whose reviews are the four verdicts' "$(q 'design[0]["reviews"] == ids("design.review")')" True
has '2 …and the submitter is told on stderr' "$err" "^step s1: 4 design reviews in a row did not pass .*recorded only"
designs fail b5 b6
check '2 the fifth and the sixth write nothing more' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(6, 1)'

# ── 3. the record holds nothing ─────────────────────────────────────────
check '3 the record of row 2 is in the log and s1 is clear' "$(q 'len(design), status')" "(1, 'clear')"
echo "ROTATION_DISPATCH_MODE=enforce" >> "$CONF"
claude_dispatch tu-plan rotation:reviewer-plan 's1#1 plan review'
check '3 enforce: a reviewer-plan of s1 is dispatched' "$(q 'last("agent.dispatch")["dispatch"]["decision"], status')" "('allow', 'clear')"
claude_dispatch tu-work rotation:worker 's1#1 implement'
check '3 …and a worker of s1' "$(q 'last("agent.dispatch")["dispatch"]["decision"], last("agent.dispatch")["dispatch"]["type"], status')" \
  "('allow', 'worker', 'clear')"
design b7 pass
check '3 a design pass is recorded' "$(q 'last("design.review")["design"]["verdict"], status')" "('pass', 'clear')"
run bash "$BIN/step.sh" done s1 HEAD >/dev/null 2>&1; rc=$?
check '3 step done is not refused' "$rc $(q 'last("step.done")["step"]["id"], status')" "0 ('s1', 'clear')"

# ── 4. a pass and the end of the round start the count again ────────────
round 4
designs fail c1 c2 c3
designs pass c4
designs fail c5 c6 c7
check '4 three failures, a pass, three failures: none' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(7, 0)'
round 4
designs fail d1 d2 d3
printf 'r-2\n' > "$STATE/rotation.current"
must run bash "$BIN/manager_log.sh" start
designs fail d4 d5 d6
check '4 three failures in round 1, three in round 2: none' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(6, 0)'

# ── 5. a helper reviewer, rev 1 to rev 4 ────────────────────────────────
helper_round
RID=""
for r in 1 2 3 4; do helper_review "$r" 'REVIEW changes n=1'; done
check '5 four helper revs that fail: one step.redesign with cause design' "$(q "$shape")" "[(3, 'design', 'observe', 4, 1)]"
check "5 …effective holds only rev 4's verdict" "$(q 'effective') $(q 'design[0]["reviews"] == ids("design.review")')" \
  "['${RID##* }'] True"
has '5 …and the collector says so on stderr' "$HOUT" "step s1: 4 design reviews in a row did not pass .*recorded only"

# ── 6. a pass kept out of effective by a higher rev still starts the count again ──
helper_round
RID=""
helper_review 1 'REVIEW changes n=1'
helper_review 2 'REVIEW changes n=1'
helper_review 3 'REVIEW pass n=0'
helper_review 4 'REVIEW changes n=1'
helper_review 5 'REVIEW changes n=1'
check '6 rev 1, 2 fail, rev 3 passes, rev 4, 5 fail: none' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(5, 0)'
helper_review 6 'REVIEW changes n=1'
helper_review 7 'REVIEW changes n=1'
set -- $RID
check '6 rev 6, 7 fail: one, its reviews the verdicts of rev 4 to 7' \
  "$(q "len(design), design[0]['reviews'] == [i for d in '$4 $5 $6 $7'.split() for i in ids('design.review', dispatch=d)]")" \
  '(1, True)'

# ── 7. an implementation pass starts the count again ────────────────────
round 4
designs fail e1 e2
code e3 pass
designs fail e4 e5
check '7 two failures, an implementation pass, two failures: none' "$(q 'len(of("review.result")), len(of("step.redesign"))')" '(1, 0)'
designs fail e6 e7
check '7 …two more: one, its reviews the last four' "$(q 'len(design), design[0]["reviews"] == ids("design.review")[2:]')" '(1, True)'

# ── 8. not counted while the step waits for its manager ─────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
code f1 fail
code f2 fail
design f3 pass
code f4 fail
code f5 fail
check '8 four implementation failures (a design pass between): manager-hold' "$(q 'status, len(of("step.redesign"))')" "('manager-hold', 2)"
register f-early
designs fail f6 f7 f8 f9
check '8 four design failures in manager-hold: no step.redesign with cause design' "$(q 'len(design), status')" "(0, 'manager-hold')"

# ── 9. a review dispatched before the ruling and returned after it ──────
printf '# plan\n\n## s1\nrevised\n' > "$REPO/plan.md"
must run bash "$BIN/step.sh" rule s1 change-plan --plan plan.md --reason 'fixture'
check '9 the ruling is recorded' "$(q 'status')" 'design-required'
must verdict f-early fail
designs fail g1 g2 g3
check '9 the early review fails after the ruling, three new ones fail: none' "$(q 'len(design)')" 0
designs fail g4
check '9 …one more: one, without the early review' \
  "$(q 'len(design), design[0]["reviews"] == ids("design.review")[-4:], ids("design.review", reviewer="f-early")[0] in design[0]["reviews"]')" \
  '(1, True, False)'

# ── 10. a Claude subagent reviewer counts when its check arrives ────────
round 4
designs fail h1 h2 h3
claude_dispatch tu-h4 rotation:reviewer-plan 's1#1 plan review'
must event agent.start agent.name=aid-h4 agent.id=aid-h4 agent.role=reviewer agent.review.dispatch=tu-h4 \
  agent.review.family=claude agent.review.type=reviewer-plan agent.review.step=s1 agent.review.attempt=int:1
must event design.review design.step=s1 design.try=int:1 design.reviewer=aid-h4 design.dispatch=tu-h4 design.verdict=fail \
  design.points=int:1
check '10 the fourth verdict, from a Claude subagent before its stop: none yet' "$(q 'len(of("design.review")), len(design)')" '(4, 0)'
claude_stop tu-h4 aid-h4 rotation:reviewer-plan claude-fable-5-2
check '10 …its check is written: one, written with the check' \
  "$(q 'len(design), [e["kind"] for e in events if e["kind"] in ("agent.verified", "agent.deviation", "agent.unverified", "step.redesign")][-2:]')" \
  "(1, ['agent.verified', 'step.redesign'])"

# ── 11. a helper's REVIEW changes is the same as a fourth failure through event.sh ──
for via in helper event; do
  helper_round
  designs fail "i1-$via" "i2-$via" "i3-$via"
  if [ $via = helper ]; then
    helper_review 1 'REVIEW changes n=1'
  else
    design "i4-$via" fail
  fi
  eval "got_$via=\"\$(q '$shape, design[0][\"reviews\"] == ids(\"design.review\")')\""
done
check '11 a helper reviewer, the fourth failure: one step.redesign' "$got_helper" "([(3, 'design', 'observe', 4, 1)], True)"
check '11 …the same as the fourth through event.sh' "$got_helper" "$got_event"

# ── 12. verdicts that are not the round's evidence ──────────────────────
round 4
for i in 1 2 3 4; do
  event design.review design.step=s1 design.try=int:1 "design.reviewer=ghost-$i" "design.dispatch=ghost-$i" \
    design.verdict=fail design.points=int:1 >/dev/null 2>&1
done
check '12 four failures that name no dispatch of the round: all four refused, none' \
  "$(q "$refused"', len(of("design.review")), len(of("step.redesign"))')" '(4, 0, 0)'
for i in 1 2 3 4; do
  claude_dispatch "tu-j$i" rotation:reviewer-plan 'plan review'
  event agent.start "agent.name=aid-j$i" "agent.id=aid-j$i" agent.role=reviewer "agent.review.dispatch=tu-j$i" \
    agent.review.family=claude agent.review.type=reviewer-plan agent.review.step=s1 agent.review.attempt=int:1 >/dev/null 2>&1
  event design.review design.step=s1 design.try=int:1 "design.reviewer=aid-j$i" "design.dispatch=tu-j$i" \
    design.verdict=fail design.points=int:1 >/dev/null 2>&1
  claude_stop "tu-j$i" "aid-j$i" rotation:reviewer-plan claude-fable-5-2
done
check '12 four failures of dispatches without a step name: all refused too, none' \
  "$(q 'len(of("agent.dispatch")), '"$refused"', len(of("design.review")), len(of("step.redesign"))')" \
  '(4, 8, 0, 0)'
# verdicts that reach the log but whose reviewer is never checked: the stop names a transcript that does not exist
for i in 1 2 3 4; do
  claude_dispatch "tu-u$i" rotation:reviewer-plan 's1#1 plan review'
  must event agent.start "agent.name=aid-u$i" "agent.id=aid-u$i" agent.role=reviewer "agent.review.dispatch=tu-u$i" \
    agent.review.family=claude agent.review.type=reviewer-plan agent.review.step=s1 agent.review.attempt=int:1
  must event design.review design.step=s1 design.try=int:1 "design.reviewer=aid-u$i" "design.dispatch=tu-u$i" \
    design.verdict=fail design.points=int:1
  printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"aid-u%s","agent_type":"rotation:reviewer-plan","agent_transcript_path":"%s","background_tasks":[]}\n' \
    "$i" "$TMP/missing-u$i.jsonl" | run bash "$BIN/subagent_stop_hook.sh" >/dev/null 2>&1
done
check '12 four failures in the log whose reviewers are not trusted: none' \
  "$(q 'len(of("design.review")), len(effective), len(design)')" '(4, 0, 0)'

# ── 13. the implementation path as before ───────────────────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
code k1 fail
code k2 fail
check '13 two implementation failures: redesign' "$(q 'status')" redesign
design k3 pass
code k4 fail
code k5 fail
check '13 …two more after the design passes: manager-hold' "$(q 'status')" manager-hold
check '13 …two step.redesign of schema 2 without a cause' \
  "$(q '[(e["step"]["schema"], e["step"].get("cause"), e["step"]["hold"]) for e in of("step.redesign")]')" \
  "[(2, None, 'design'), (2, None, 'manager')]"

# ── 14. a ruling starts the count again ─────────────────────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
designs fail x1 x2
code x3 fail
code x4 fail
design x5 pass
designs fail x6 x7
code x8 fail
code x9 fail
check '14 two design failures before the hold, then manager-hold' "$(q 'status, len(design)')" "('manager-hold', 0)"
printf '# plan\n\n## s1\nrevised\n' > "$REPO/plan.md"
must run bash "$BIN/step.sh" rule s1 change-plan --plan plan.md --reason 'fixture'
designs fail x10 x11
check '14 after the ruling, two design failures: none' "$(q 'len(design)')" 0
designs fail x12 x13
check '14 …two more: one, its reviews the last four' \
  "$(q 'len(design), design[0]["reviews"] == ids("design.review")[-4:]')" '(1, True)'

# ── 15. not counted once the step is closed ─────────────────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
code y1 fail
code y2 fail
design y3 pass
code y4 fail
code y5 fail
must run bash "$BIN/step.sh" rule s1 abandon --reason fixture
check '15 the step is abandoned' "$(q 'status')" closed
designs fail y6 y7 y8 y9
check '15 four design failures after it closed: no step.redesign with cause design' \
  "$(q 'len(design), len(of("step.redesign"))')" '(0, 2)'

# ── 16. a second run in the same round is recorded again ───────────────
round 4
designs fail z1 z2 z3 z4
designs pass z5
designs fail z6 z7 z8 z9
check '16 four failures, a pass, four failures: two, ordinals 1 and 2' \
  "$(q '[d["ordinal"] for d in design], design[1]["reviews"] == ids("design.review")[-4:]')" '([1, 2], True)'

# ── 17. a superseded verdict counted for the limit does not move the step ──
helper_round
code w1 fail
code w2 fail
check '17 two implementation failures: redesign' "$(q 'status')" redesign
helper_review 1 'REVIEW pass n=0'
helper_review 2 'REVIEW changes n=1'
check '17 rev 1 passes, rev 2 fails: the step stays in redesign' "$(q 'status')" redesign

# ── 18. counted while the step is back in redesign ──────────────────────
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
code p1 fail; code p2 fail
check '18 two implementation failures: redesign' "$(q 'status')" redesign
designs fail p3 p4 p5 p6
check '18 …four design failures in redesign: one record, status still redesign' "$(q 'len(design), status')" "(1, 'redesign')"

# ── 19. an implementation pass checked after the step left clear still starts the count again ──
round 4
must run bash "$BIN/step.sh" add s1 --class general test
must run bash "$BIN/step.sh" start s1
designs fail q1 q2
claude_dispatch tu-q rotation:reviewer 's1#1 code review'
must event agent.start agent.name=aid-q agent.id=aid-q agent.role=reviewer agent.review.dispatch=tu-q \
  agent.review.family=claude agent.review.type=reviewer agent.review.step=s1 agent.review.attempt=int:1
must event review.result review.step=s1 review.try=int:1 review.reviewer=aid-q review.dispatch=tu-q review.verdict=pass \
  review.points=int:0 review.sha=HEAD
code q3 fail; code q4 fail
check '19 a pass not yet checked, two implementation failures: redesign' "$(q 'status')" redesign
claude_stop tu-q aid-q rotation:reviewer claude-opus-5-5
designs fail q5 q6
check '19 …q1 q2, the pass checked in redesign, q5 q6: none' "$(q 'len(design)')" 0
designs fail q7 q8
check '19 …two more: one, its reviews q5 to q8' "$(q 'len(design), design[0]["reviews"] == ids("design.review")[-4:]')" '(1, True)'

# ── 20. a superseded verdict whose reviewer is not trusted is not counted ──
helper_round
designs fail v1 v2 v3
H=$((H + 1))
started reviewer-plan --step s1 --try 1 --rev 1 --task-file "$TASK"
[ "$rc" -eq 0 ] || SETUP="rev 1 did not start: $(flat "$out")"
inject fail HelperStop
H=$((H + 1))
started reviewer-plan --step s1 --try 1 --rev 2 --task-file "$TASK"
[ "$rc" -eq 0 ] || SETUP="${SETUP:+$SETUP; }rev 2 did not start: $(flat "$out")"
check '20 rev 1 answered past hardev agent wait, so its reviewer is never checked; rev 2 dispatched: rev 1 not counted' \
  "$(q '[o["authority"] for o in ledger.outcomes[last("design.review")["design"]["dispatch"]]], len(ledger.superseded_designs), len(pending)')" \
  "(['pending'], 0, 0)"

# ── 21. a limit that is a digit only outside ASCII is off, as doctor fails it ──
round ²
designs fail t1 t2 t3 t4
check '21 limit ²: four failures recorded, no step.redesign' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(4, 0)'

# ── 22. a Claude subagent's verdict takes its place when its check arrives, after a later pass ──
round 4
designs fail m1 m2 m3
claude_dispatch tu-m4 rotation:reviewer-plan 's1#1 plan review'
must event agent.start agent.name=aid-m4 agent.id=aid-m4 agent.role=reviewer agent.review.dispatch=tu-m4 \
  agent.review.family=claude agent.review.type=reviewer-plan agent.review.step=s1 agent.review.attempt=int:1
must event design.review design.step=s1 design.try=int:1 design.reviewer=aid-m4 design.dispatch=tu-m4 design.verdict=fail \
  design.points=int:1
designs pass m5
claude_stop tu-m4 aid-m4 rotation:reviewer-plan claude-fable-5-2
check '22 three failures, a Claude failure submitted, a pass, then its check: none' "$(q 'len(design), len(pending)')" '(0, 0)'
designs fail m6 m7 m8
check '22 …three more: one, its reviews the Claude failure and those three' \
  "$(q 'len(design), design[0]["reviews"] == ids("design.review", reviewer="aid-m4") + ids("design.review")[-3:]')" '(1, True)'

# ── 23. only a dispatch's first verdict is counted when a higher rev supersedes it ──
helper_round
RID=""
designs fail o1 o2
helper_review 1 'REVIEW changes n=1'
inject fail HelperStop
H=$((H + 1))
started reviewer-plan --step s1 --try 1 --rev 2 --task-file "$TASK"
[ "$rc" -eq 0 ] || SETUP="${SETUP:+$SETUP; }rev 2 did not start: $(flat "$out")"
check '23 two failures, rev 1 fails and a second verdict reaches its dispatch, rev 2 dispatched: rev 1 counted once' \
  "$(q 'len(ledger.outcomes["'"$RID"'"]), len(ledger.superseded_designs), len(pending)')" '(2, 1, 0)'

# ── 24. an implementation failure does not start the count again ────────
round 4
designs fail l1 l2
code l3 fail
designs fail l4 l5
check '24 two failures, an implementation failure, two failures: one, its reviews the four design verdicts' \
  "$(q 'len(design), design[0]["reviews"] == ids("design.review")')" '(1, True)'

# ── 25. the limit is the configured number ──────────────────────────────
round 2
designs fail s1-a s1-b
check '25 limit 2, two failures: one record with fails 2' "$(q '[(d["fails"], len(d["reviews"])) for d in design]')" '[(2, 2)]'

# ── 26. the two keys left in the shell do nothing without rotation.conf ──
round "" "ROTATION_DISPATCH_MODE=enforce"
export ROTATION_DESIGN_REVIEW_LIMIT=2 ROTATION_DISPATCH_STEP=require
designs fail e1 e2 e3
check '26 limit 2 in the environment only, three failures: no step.redesign' "$(q 'len(of("design.review")), len(of("step.redesign"))')" '(3, 0)'
claude_dispatch tu-env rotation:worker 'implement without a step'
check '26 require in the environment only, enforce: a worker without a step is allowed' \
  "$(q 'last("agent.dispatch")["dispatch"]["decision"], [h["hold"] for h in last("agent.dispatch")["dispatch"]["held"]]')" "('allow', [])"
unset ROTATION_DESIGN_REVIEW_LIMIT ROTATION_DISPATCH_STEP

echo
echo "design_limit_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
