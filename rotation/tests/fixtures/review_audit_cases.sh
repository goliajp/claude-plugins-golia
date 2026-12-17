# Real writes for the review evidence added after a manual end or a rotation change.
STATE="$TMP/audit-state"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf '%s\n' r-audit > "$STATE/rotation.current"
printf '%s\n' ROTATION_DISPATCH_MODE=enforce ROTATION_MAX_COMMITTERS=0 >> "$TMP/conf"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1

agent_log() {
  local ident=$1
  shift
  ROTATION_AGENT_ID="$ident" run bash "$BIN/agent_log.sh" "$@" >/dev/null || exit 1
}
decision() {
  python3 - "$EV" "$1" <<'PYTEST'
import json, sys
rows = [row["dispatch"] for line in open(sys.argv[1]) for row in [json.loads(line)]
        if row["kind"] == "agent.dispatch" and row["dispatch"].get("toolUseId") == sys.argv[2]]
assert len(rows) == 1, rows
print(rows[0]["decision"], *(hold["hold"] for hold in rows[0]["held"]))
PYTEST
}
claude_dispatch abandoned-audit rotation:reviewer s-abandon
agent_log abandoned-real start same-name reviewer opus
ROTATION_AGENT_STATUS=abandoned agent_log abandoned-real end same-name reviewer opus
claude_dispatch same-name-audit rotation:reviewer s-name
agent_log same-name-other start same-name reviewer opus
ROTATION_AGENT_STATUS=abandoned agent_log abandoned-real end same-name reviewer opus
ROTATION_AGENT_STATUS=abandoned agent_log '' end same-name reviewer opus
claude_stop abandoned-audit abandoned-real rotation:reviewer
claude_stop same-name-audit same-name-other rotation:reviewer
claude_dispatch name-only-audit rotation:reviewer s-name-only
agent_log name-only-real start unique-name reviewer opus
ROTATION_AGENT_STATUS=abandoned agent_log '' end unique-name
claude_dispatch name-reuse-audit rotation:reviewer s-name-reuse
agent_log name-reuse-real start unique-name reviewer opus
claude_stop name-only-audit name-only-real rotation:reviewer
claude_stop name-reuse-audit name-reuse-real rotation:reviewer
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
events = [json.loads(line) for line in open(sys.argv[1])]
report = Reviews(events, "r-audit").report()
rows = {row["dispatch"]: row for row in report["dispatches"]}
ends = [row["agent"] for row in events if row["kind"] == "agent.end"]
assert [(row.get("id"), row["status"]) for row in ends] == [
    ("abandoned-real", "abandoned"), ("abandoned-real", "abandoned"), (None, "abandoned"),
    (None, "abandoned"), ("name-reuse-real", "ok")], ends
assert rows["abandoned-audit"]["state"] == "abandoned" and rows["abandoned-audit"]["status"] == "abandoned", report
assert rows["same-name-audit"]["state"] == "abandoned" and rows["same-name-audit"]["status"] == "abandoned", report
assert rows["name-only-audit"]["state"] == "abandoned" and rows["name-only-audit"]["status"] == "abandoned", report
assert rows["name-reuse-audit"]["state"] == "completed" and rows["name-reuse-audit"]["status"] == "missing", report
assert report["completed"] == 1
PYTEST
eq 'name-only abandonment belongs to the sole live same-name registration' "$?" 0

for kind in agent.dispatch agent.verified agent.deviation agent.unverified agent.stop permit.use; do
  out=$(event "$kind" dispatch.id=fake-dispatch dispatch.decision=allow dispatch.type=reviewer dispatch.step=s-forged \
    dispatch.attempt=int:1 check.dispatch=fake-dispatch check.agentId=fake-reviewer 2>&1)
  eq "public event writer rejects $kind" "$?" 2
  grep -qF 'recorded only by the kernel' <<<"$out"
  eq "public event writer rejects $kind via the author check" "$?" 0
done
out=$(event agent.start agent.name=fake-reviewer agent.id=fake-reviewer agent.role=reviewer reviewHookRound=r-other 2>&1)
eq 'public event writer keeps reviewHookRound reserved' "$?" 2
agent_log fake-reviewer start fake-name reviewer opus
for attempt in 1 2; do
  verdict review.result review s-forged fake-reviewer fake-dispatch fail >/dev/null 2>&1
  eq "the forged identity cannot submit result $attempt" "$?" 2
done
eq 'the forged identity leaves no implementation result or redesign marker' "$(num review.result):$(num step.redesign)" 0:0
claude_dispatch still-allowed rotation:worker s-forged >/dev/null
eq 'enforce admits a worker after the rejected identity and results' "$(decision still-allowed)" allow

claude_dispatch early-late-conflict rotation:reviewer s-live
start early-claim early-late-conflict claude reviewer s-live
verdict review.result review s-live early-claim early-late-conflict fail >/dev/null || exit 1
claude_dispatch live-second rotation:reviewer s-live
claude_stop live-second second-real rotation:reviewer
verdict review.result review s-live second-real live-second fail >/dev/null || exit 1
claude_dispatch allowed-before-conflict rotation:worker s-live >/dev/null
eq 'an early unconfirmed fail and a true fail do not hold the worker' "$(decision allowed-before-conflict)" allow
claude_stop early-late-conflict actual-not-claimed rotation:reviewer
claude_dispatch allowed-after-conflict rotation:worker s-live >/dev/null
eq 'the actual late identity conflict leaves the worker free' "$(decision allowed-after-conflict)" allow
verdict review.result review s-live actual-not-claimed early-late-conflict fail >/dev/null || exit 1
hold=$(claude_dispatch denied-after-confirmation rotation:worker s-live)
grep -q 'permissionDecision.*deny' <<<"$hold" && [ "$(decision denied-after-confirmation)" = 'deny redesign' ]
eq 'the actual reviewer and second real fail hold the worker' "$?" 0
eq 'the append-only log retains the invalid declaration and marker for the two confirmed results' "$(num review.result):$(num step.redesign)" 3:1

claude_dispatch linked-abnormal rotation:reviewer s-abnormal
claude_stop linked-abnormal abnormal-id rotation:reviewer '[]' claude-sonnet-5-5
verdict review.result review s-abnormal abnormal-id linked-abnormal pass >/dev/null || exit 1
claude_dispatch missing-abnormal rotation:reviewer s-missing
claude_stop missing-abnormal missing-id rotation:reviewer '[]' claude-sonnet-5-5
# A manager who already ended gives trigger.sh its real no-stop evidence.
run bash "$BIN/step.sh" add s-no-stop --class general test >/dev/null || exit 1
run bash "$BIN/step.sh" start s-no-stop >/dev/null || exit 1
claude_dispatch missing-stop rotation:reviewer s-no-stop-unclaimed
claude_dispatch declared-no-stop rotation:reviewer s-no-stop
start missing-stop-claim declared-no-stop claude reviewer s-no-stop
out=$(verdict review.result review s-no-stop missing-stop-claim declared-no-stop fail 2>&1) || exit 1
! grep -q '^ARBITER ' <<<"$out"
eq 'the no-stop candidate verdict stays pending before reaping' "$?" 0
claude_dispatch past-stop rotation:reviewer s-past-stop
run bash "$BIN/manager_log.sh" stop >/dev/null || exit 1
# Give the reaper a session ancestor in this isolated repository.
ln -s "$(command -v bash)" "$TMP/claude"
out=$(run "$TMP/claude" "$BIN/trigger.sh" hook 2>&1)
rc=$?
eq 'actual trigger closes the origin and writes no-stop checks' "$rc" 0
[ "$rc" -eq 0 ] || printf '%s\n' "$out"
! grep -q '^ARBITER ' <<<"$out"
eq 'the synthetic no-stop check does not arbitrate the pending fail' "$?" 0
next=$(awk '/^rotation / {print $2; exit}' <<<"$out")
[ -n "$next" ] || exit 1
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
claude_stop past-stop stop-after-close rotation:reviewer

export ROTATION_STAMP_DIR="$TMP" ROTATION_VERDICT_DIR="$TMP/verdicts"
sha=$(git -C "$REPO" rev-parse HEAD)
run bash "$BIN/close_plan.sh" "$sha" "$sha" --rid "$next" >/dev/null || exit 1
run bash "$BIN/close_verdict_fill.sh" "$next" >/dev/null || exit 1
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" "$TMP/verdicts/$next.verdict.json" "$next" <<'PYTEST'
import json, sys
from review_accounting import Reviews
events = [json.loads(line) for line in open(sys.argv[1])]
report = Reviews(events, "r-audit").report()
rows = {row["dispatch"]: row for row in report["dispatches"]}
assert rows["linked-abnormal"]["abnormal"] and rows["linked-abnormal"]["status"] == "linked"
assert rows["missing-abnormal"]["abnormal"] and rows["missing-abnormal"]["status"] == "missing"
no_stop = rows["missing-stop"]
assert no_stop["state"] == "unresolved" and no_stop["abnormal"] and no_stop["status"] == "pending", no_stop
assert no_stop["checks"][0]["reason"] == "no stop matched", no_stop
claimed = rows["declared-no-stop"]
assert claimed["state"] == "running" and claimed["abnormal"] and claimed["status"] == "pending", claimed
assert claimed["checks"][0]["reason"] == "no stop matched" and claimed["results"][0]["authority"] == "pending", claimed
assert not any(row["kind"] == "arbiter.suggest" and row["arbiter"]["step"] == "s-no-stop" for row in events)
current = json.load(open(sys.argv[2]))["results"]["reviewEvidence"]
assert current["completed"] == current["properlyLinked"] == current["tracked"] == 0
late = [row for row in current["rejected"] if row.get("dispatch") == "past-stop"]
assert len(late) == 1 and late[0]["originRound"] == "r-audit" and late[0]["observedRound"] == sys.argv[3], current
assert late[0] in report["rejected"]
PYTEST
eq 'current close reports late evidence once and leaves no-stop checks out of completion' "$?" 0
grep -qF 'original rotation `r-audit`' "$TMP/verdicts/$next.verdict.md"
eq 'current close Markdown names the original round' "$?" 0
