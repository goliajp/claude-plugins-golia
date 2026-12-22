#!/usr/bin/env bash
# Review identity, verdicts, transitions and close evidence through the kernel entry points.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$HERE/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
STATE="$TMP/state"
EV="$STATE/events.jsonl"
mkdir -p "$STATE" "$REPO/.claude/rotation" "$TMP/verdicts"
git -C "$REPO" init -q -b develop
git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "test: reviewed fixture"
printf 'r-review\n' > "$STATE/rotation.current"
printf 'ROTATION_AGENT_TYPE_REVIEWER_PLAN=plan-local\n' > "$TMP/conf"
printf 'ROTATION_CLOSE_RULES=%s\n' "$TMP/rules" >> "$TMP/conf"
cp "$BIN/../templates/close_rules.tsv.example" "$TMP/rules"
pass=0
fail=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); printf 'FAIL %s\n     expected [%s], got [%s]\n' "$1" "$3" "$2"; fi; }
run() { env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_PROJECT_DIR="$REPO" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null "$@"; }
event() {
  if [ "$1" = review.result ]; then
    local arg
    for arg in "$@"; do
      case "$arg" in review.sha=*) run bash "$BIN/event.sh" "$@"; return ;; esac
    done
    run bash "$BIN/event.sh" "$@" review.sha=HEAD
  else
    run bash "$BIN/event.sh" "$@"
  fi
}
event_ok() { event "$@" >/dev/null || exit 1; }
start() { event_ok agent.start "agent.name=$1" "agent.id=$1" agent.role=reviewer "agent.review.dispatch=$2" \
  "agent.review.family=$3" "agent.review.type=$4" "agent.review.step=$5" agent.review.attempt=int:1; }
finish() { event_ok agent.end "agent.name=$1" "agent.id=$1" "agent.review.dispatch=$2"; }
verdict() {
  event "$1" "$2.step=$3" "$2.try=int:1" "$2.reviewer=$4" "$2.dispatch=$5" "$2.verdict=$6" "$2.points=int:0" "$2.subject=fixture"
}
# the prompt names the kernel's role file, so the hook adds no note about it
claude_dispatch() {
  printf '{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"%s","description":"%s","prompt":"Read %s/roles/%s.md first. fixture %s"}}\n' \
    "$1" "$2" "${4:-$3#1 review}" "$(cd "$BIN/.." && pwd)" "${2#rotation:}" "$1" | run bash "$BIN/dispatch_hook.sh" || exit 1
}
send_stop() {
  printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"%s","agent_transcript_path":"%s","background_tasks":%s}
'     "$1" "$2" "$TMP/agent-$1.jsonl" "${3:-[]}" | run bash "$BIN/subagent_stop_hook.sh" || exit 1
}
claude_stop() {
  local transcript="$TMP/agent-$2.jsonl" model=claude-opus-5-6
  [ "$3" != plan-local ] || model=claude-fable-5-2
  printf '{"type":"assistant","effort":"medium","message":{"role":"assistant","model":"%s","content":[{"type":"text","text":"fixture"}]}}
'     "${5:-$model}" > "$transcript"
  printf '%s
' '{"type":"user","message":{"content":[{"type":"tool_result","content":"fixture background job"}]}}' >> "$transcript"
  printf '{"toolUseId":"%s"}
' "$1" > "${transcript%.jsonl}.meta.json"
  send_stop "$2" "$3" "${4:-[]}"
}
num() { python3 - "$EV" "$1" <<'PY'
import json,sys
print(sum(json.loads(line).get("kind") == sys.argv[2] for line in open(sys.argv[1])))
PY
}
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
claude_dispatch claude-a rotation:reviewer s1
start aid-a claude-a claude reviewer s1
verdict review.result review s1 aid-a claude-a fail >/dev/null
eq 'Claude verdict before stop uses the early identity' "$?" 0
claude_stop claude-a aid-a rotation:reviewer
verdict review.result review s1 aid-a claude-a fail >/dev/null 2>&1
eq 'the same dispatch cannot repeat its verdict' "$?" 2
eq 'one distinct fail does not redesign' "$(num step.redesign)" 0

claude_dispatch claude-b rotation:reviewer s1
claude_stop claude-b aid-b rotation:reviewer
event review.result review.step=s1 review.try=int:1 review.reviewer=aid-b review.verdict=fail review.points=int:0 >/dev/null
eq 'the old result entry finds a distinct allowed Claude review of the same try after stop' "$?" 0
eq 'two real failures retain the K267 trigger' "$(num step.redesign)" 1

claude_dispatch claude-design plan-local s1
start aid-design claude-design claude reviewer-plan s1
verdict review.result review s1 aid-design claude-design pass >/dev/null 2>&1
eq 'normalized Claude alias cannot submit the other kind' "$?" 2
verdict design.review design s2 aid-design claude-design pass >/dev/null 2>&1
eq 'a linked design review cannot name a different step' "$?" 2
claude_stop claude-design aid-design plan-local '[{"id":"fixture background job","type":"shell","status":"running"}]'
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
rows = Reviews([json.loads(line) for line in open(sys.argv[1])], "r-review").report()["dispatches"]
assert next(row for row in rows if row["dispatch"] == "claude-design")["state"] == "paused"
PYTEST
eq 'an identity check following a pause is not a terminal review' "$?" 0
verdict design.review design s1 aid-design claude-design pass >/dev/null
eq 'a design pass resets K267 without an implementation result' "$?" 0
eq 'the design pass is not a third implementation result' "$(num review.result)" 2
claude_stop claude-design aid-design plan-local

start codex-id codex-1 codex reviewer s2
finish codex-id codex-1
verdict review.result review s2 codex-id codex-1 pass >/dev/null
eq 'registered Codex generation works after its terminal event' "$?" 0
verdict review.result review s2 codex-id codex-1 fail >/dev/null 2>&1
eq 'a contradictory verdict is refused' "$?" 2
start codex-missing codex-2 codex reviewer s2
finish codex-missing codex-2
start codex-open codex-3 codex reviewer s3
claude_dispatch claude-unresolved rotation:reviewer s3
claude_dispatch claude-abandoned rotation:reviewer s3
start aid-abandoned claude-abandoned claude reviewer s3
event_ok agent.end agent.name=aid-abandoned agent.id=aid-abandoned agent.status=abandoned   agent.review.dispatch=claude-abandoned
claude_stop claude-abandoned aid-abandoned rotation:reviewer

event_ok agent.start agent.name=old-manual agent.id=old-manual agent.role=reviewer
before_reviews=$(num review.result)
before_redesigns=$(num step.redesign)
for submission in 1 2; do
  event review.result review.step=s-legacy review.try=int:1 review.reviewer=old-manual     review.verdict=fail review.points=int:1 >/dev/null 2>&1
  eq "old manual registration cannot write fresh unlinked fail $submission" "$?" 2
done
eq 'the two unlinked submissions add no verdict or K267 hold' "$(num review.result):$(num step.redesign)"   "$before_reviews:$before_redesigns"

# A legacy result whose reviewer-plan identity only arrived on the later stop.
claude_dispatch late-role plan-local s8
printf '%s\n' '{"kind":"review.result","id":"historical-first","rotationId":"r-review","review":{"step":"s8","try":1,"reviewer":"late-id","verdict":"fail","points":1}}' >> "$EV"
claude_stop late-role late-id plan-local
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PY'
import json,sys
from review_accounting import Reviews
from rework_lib import calculate
events = [json.loads(line) for line in open(sys.argv[1])]
assert calculate(Reviews(events, "r-review"), "s8").failures == ["historical-first"]
assert any(item["event"] == "historical-first" and "conflicts" in item["reason"]
           for item in Reviews(events, "r-review").report()["unmatched"])
PY
eq 'late role evidence reports the old wrong kind without rewriting K267' "$?" 0

printf 'r-next\n' > "$STATE/rotation.current"
verdict review.result review s2 codex-id codex-1 pass >/dev/null 2>&1
eq 'old Codex generation cannot submit a result in the next round' "$?" 2
out=$(event agent.start agent.name=codex-id agent.id=codex-id agent.role=reviewer agent.review.dispatch=codex-1 \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=s2 agent.review.attempt=int:1 2>&1)
eq 'the old Codex generation cannot be reused across rounds' "$?" 2
printf 'r-review\n' > "$STATE/rotation.current"

printf '%s\n' '{"kind":"review.result","id":"empty-review","rotationId":"r-review","review":null}' >> "$EV"
printf '{"prevSha":"abc","headSha":"def","checks":[],"rotationId":"r-review"}\n' > "$TMP/verdicts/r-review.verdict.json"
printf '<!-- results:begin -->\n<!-- results:end -->\n' > "$TMP/verdicts/r-review.verdict.md"
out=$(ROTATION_STAMP_DIR="$TMP" ROTATION_VERDICT_DIR="$TMP/verdicts" run bash "$BIN/close_verdict_fill.sh" r-review)
eq 'review evidence is advisory at the actual close entrypoint' "$?" 0
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$TMP/verdicts/r-review.verdict.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))["results"]
report = row["reviewEvidence"]
by_id = {item["dispatch"]: item for item in report["dispatches"]}
assert row["red"] == row["amber"] == []
assert report["properlyLinked"] == 4 and report["completed"] == 6 and report["completedTries"] == 3, report
assert report["abnormalCompleted"] == 2, report
assert by_id["claude-design"]["status"] == "linked" and by_id["claude-design"]["abnormal"]
assert by_id["codex-2"]["status"] == "missing"
assert by_id["codex-3"]["state"] == "running" and by_id["claude-unresolved"]["state"] == "unresolved"
assert by_id["claude-design"]["state"] == "completed"
assert by_id["claude-abandoned"]["state"] == "abandoned"
assert {item["class"] for item in report["rejected"]} >= {"duplicate", "conflict"}
assert {"event": "empty-review", "kind": "review.result", "reason": "empty review body"} in report["unmatched"]
PY
eq 'close JSON use one denominator and distinguishes missing, unresolved and rejected results' "$?" 0
grep -q 'codex-2.*completed / missing' "$TMP/verdicts/r-review.verdict.md"
eq 'close Markdown names the completed reviewer with no result' "$?" 0
grep -qF 'unmatched · `empty-review` · `unknown subject`: empty review body' "$TMP/verdicts/r-review.verdict.md"
eq 'close Markdown retains the empty review in the audit' "$?" 0

. "$HERE/fixtures/review_identity_cases.sh"

for race in duplicate round rework; do
  run python3 "$HERE/fixtures/review_append_race.py" "$BIN" "$STATE" "$TMP" "$race"
  eq "$race is decided under the actual append lock" "$?" 0
  out=$(run python3 "$HERE/fixtures/review_append_race.py" "$BIN" "$STATE" "$TMP" "$race" --without-lock 2>&1)
  eq "$race rejects the no-flock control" "$?" 1
  printf '%s
' "$out"
  grep -qF "$race: review writer did not block while the parent held the append lock" <<<"$out"
  eq "$race negative control reached the emitter and failed the lock assertion" "$?" 0
done
run python3 "$HERE/fixtures/review_append_race.py" "$BIN" "$STATE" "$TMP" hook
eq 'rotation change after actual stop hook decision preserves both late receipts in the dispatch round' "$?" 0
run python3 "$HERE/fixtures/review_append_race.py" "$BIN" "$STATE" "$TMP" step-round
eq 'a step add is rejected when its rotation changes while waiting for the lock' "$?" 0
. "$HERE/fixtures/review_lane_cases.sh"
. "$HERE/fixtures/review_audit_cases.sh"
. "$HERE/fixtures/review_confirmation_cases.sh"
. "$HERE/fixtures/review_arbiter_cases.sh"
for race in hook result intent trusted receipt retry-close; do
  run python3 "$HERE/fixtures/review_handover_race.py" "$BIN" "$TMP/handover-$race" "$race"
  eq "review handover preserves $race evidence through the real append and close entries" "$?" 0
done
out=$(run python3 "$HERE/fixtures/review_handover_race.py" "$BIN" "$TMP/stale-receipt-control" receipt --without-effective-check 2>&1)
eq 'a stale receipt fails the regression when its effective-result guard is removed' "$?" 1
printf '%s\n' "$out"
grep -qE 'effective-result guard did not stop advice: .*ARBITER .*suggestions=1' <<<"$out"
eq 'the isolated negative control issues and records advice after invalidation' "$?" 0
. "$HERE/fixtures/review_rework_cases.sh"

# ── tryCount: the kernel's own count of a step's tries beside the declared attempt ──
STATE="$TMP/state-tries"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-tries\n' > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
run bash "$BIN/step.sh" add s3 --class general tries >/dev/null || exit 1
run bash "$BIN/step.sh" start s3 >/dev/null || exit 1
run bash "$BIN/step.sh" fail s3 log:first >/dev/null || exit 1
run bash "$BIN/step.sh" retry s3 --as retry-same >/dev/null || exit 1
# of_start <agent id> <expression over r, its agent.review> · of_dispatch <tool call id> <expression over r, the dispatch>
of_start() { python3 - "$EV" "$1" "$2" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
r = next(e["agent"]["review"] for e in rows if e["kind"] == "agent.start" and e["agent"].get("id") == sys.argv[2])
print(eval(sys.argv[3], {"r": r}))
PY
}
of_dispatch() { python3 - "$EV" "$1" "$2" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
r = next(e["dispatch"] for e in rows if e["kind"] == "agent.dispatch" and e["dispatch"].get("toolUseId") == sys.argv[2])
print(eval(sys.argv[3], {"r": r}))
PY
}
codex_review() { event agent.start "agent.name=$1" "agent.id=$1" agent.role=reviewer "agent.review.dispatch=gen-$1" \
  agent.review.family=codex agent.review.type=reviewer "agent.review.step=$2" "agent.review.attempt=int:$3"; }
dispatches=$(num agent.dispatch)
codex_review cx1 s3 14804 >/dev/null
eq 'a Codex reviewer with attempt 14804 on a step of 2 tries is registered' "$?" 0
eq '…its agent.review carries tryCount 2 and tryMismatch' "$(of_start cx1 'r.get("tryCount"), r.get("tryMismatch")')" "(2, True)"
eq '…and no agent.dispatch is written for it' "$(num agent.dispatch)" "$dispatches"
codex_review cx2 s3 2 >/dev/null
eq 'attempt 2: tryCount 2, no tryMismatch' "$(of_start cx2 'r.get("tryCount"), "tryMismatch" in r')" "(2, False)"
codex_review cx3 s9 1 >/dev/null
eq 'a step not registered: neither field' "$(of_start cx3 '"tryCount" in r, "tryMismatch" in r')" "(False, False)"
claude_dispatch tc-1 rotation:reviewer s3 's3#14804 review'
eq 'the same review through the hook: tryCount 2 and tryMismatch on the agent.dispatch' "$(of_dispatch tc-1 'r.get("tryCount"), r.get("tryMismatch")')" "(2, True)"
claude_dispatch tc-2 rotation:reviewer s3 's3#2 review'
eq '…attempt 2 through the hook: tryCount 2, no tryMismatch' "$(of_dispatch tc-2 'r.get("tryCount"), "tryMismatch" in r')" "(2, False)"
claude_dispatch tc-3 rotation:reviewer s9 's9#1 review'
eq '…a step not registered through the hook: neither field' "$(of_dispatch tc-3 '"tryCount" in r, "tryMismatch" in r')" "(False, False)"
run bash "$BIN/step.sh" add s4 --class general planned >/dev/null || exit 1
codex_review cx4 s4 1 >/dev/null
claude_dispatch tc-5 rotation:reviewer s4 's4#1 review'
eq 'a step registered and not started: neither field, registered or through the hook' \
  "$(of_start cx4 '"tryCount" in r') $(of_dispatch tc-5 '"tryCount" in r')" "False False"
claude_dispatch tc-4 rotation:worker s3 's3#14804 work'
eq '…a worker dispatch: neither field' "$(of_dispatch tc-4 '"tryCount" in r, "tryMismatch" in r')" "(False, False)"
echo "review_accounting_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
