# shellcheck shell=bash

# Two allowed Claude calls cannot be bound to the same real id, even through different entry forms.
claude_dispatch actor-call-1 rotation:reviewer s-id
claude_dispatch actor-call-2 rotation:reviewer s-id
start shared-actor actor-call-1 claude reviewer s-id
event review.result review.step=s-id review.try=int:1 review.reviewer=shared-actor review.verdict=fail review.points=int:0 >/dev/null
eq 'the first call can be linked automatically with the real id' "$?" 0
event agent.start agent.name=shared-actor agent.id=shared-actor agent.role=reviewer agent.review.family=claude   agent.review.type=reviewer agent.review.dispatch=actor-call-2 agent.review.step=s-id agent.review.attempt=int:1 >/dev/null 2>&1
eq 'a second allowed Claude dispatch cannot register the same real id' "$?" 2
verdict review.result review s-id shared-actor actor-call-2 fail >/dev/null 2>&1
eq 'automatic then explicit cannot create a second result for the same actor' "$?" 2
claude_stop actor-call-1 shared-actor rotation:reviewer

start manual-shared generation-one codex reviewer s-gen
verdict review.result review s-gen manual-shared generation-one fail >/dev/null
eq 'the real Codex identity can submit for its first generation' "$?" 0
event agent.start agent.name=some-new-name agent.id=manual-shared agent.role=reviewer agent.review.family=codex   agent.review.type=reviewer agent.review.dispatch=generation-two agent.review.step=s-gen agent.review.attempt=int:1 >/dev/null 2>&1
eq 'a different Codex generation and display name do not reset the same actual id' "$?" 2
verdict review.result review s-gen manual-shared generation-two fail >/dev/null 2>&1
eq 'a fabricated new generation does not authorize its own verdict' "$?" 2
claude_dispatch cross-family rotation:reviewer s-gen
event agent.start agent.name=manual-shared agent.id=manual-shared agent.role=reviewer agent.review.family=claude   agent.review.type=reviewer agent.review.dispatch=cross-family agent.review.step=s-gen agent.review.attempt=int:1 >/dev/null 2>&1
eq 'claiming a second family does not reset the same id' "$?" 2

# The late real hook identity conflicts with any earlier declaration of a different id.
claude_dispatch identity-conflict rotation:reviewer s-conflict
start claimed-id identity-conflict claude reviewer s-conflict
claude_stop identity-conflict actual-id rotation:reviewer
verdict review.result review s-conflict claimed-id identity-conflict fail >/dev/null 2>&1
eq 'a claimed id cannot submit after the real stop contradicted it' "$?" 2
verdict review.result review s-conflict actual-id identity-conflict fail >/dev/null
eq 'the unique actual reviewer can submit while the declaration conflict remains visible' "$?" 0
verdict review.result review s-conflict actual-id identity-conflict fail >/dev/null 2>&1
eq 'the confirmed reviewer cannot submit the same result twice' "$?" 2

# Match an old result by the actual reviewer's known historical display alias.
event_ok agent.start agent.name=legacy-alias agent.id=legacy-actual agent.role=reviewer
printf '%s
' '{"kind":"review.result","id":"old-alias-result","rotationId":"r-review","review":{"step":"s-old","try":1,"reviewer":"legacy-alias","verdict":"fail","points":0}}' >> "$EV"
start legacy-actual legacy-linked codex reviewer s-old
verdict review.result review s-old legacy-actual legacy-linked fail >/dev/null 2>&1
eq 'linked fail after its same actual aliased legacy verdict is a duplicate' "$?" 2
verdict review.result review s-old legacy-actual legacy-linked pass >/dev/null 2>&1
eq 'linked pass after its same actual aliased legacy fail is a conflict' "$?" 2

# An unregistered first pause records actual lifecycle; a later stop can finish the same dispatch.
claude_dispatch young-call rotation:reviewer s-young
claude_stop young-call young-id rotation:reviewer '[{"id":"fixture background job","type":"shell","status":"running"}]'
parked="$TMP/agent-young-id.parked"
mv "$TMP/agent-young-id.jsonl" "$parked"
mv "$TMP/agent-young-id.meta.json" "$parked.meta"
send_stop young-id rotation:reviewer '[{"id":"fixture background job","type":"shell","status":"running"}]'
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" paused <<'PYTEST'
import json, sys
from review_accounting import Reviews
events = [json.loads(line) for line in open(sys.argv[1])]
row = next(row for row in Reviews(events, "r-review").report()["dispatches"] if row["dispatch"] == "young-call")
assert row["state"] == sys.argv[2] and len(row["checks"]) == 1
PYTEST
eq 'a young reviewer stays paused even when a later transcript read is unavailable' "$?" 0
send_stop young-id rotation:reviewer

# An old unscoped description stays usable for an advisory result, never for a step decision.
git -C "$REPO" -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false commit --allow-empty -qm 'feat: base'
run bash "$BIN/step.sh" add s3 --class general implementation >/dev/null || exit 1
run bash "$BIN/step.sh" start s3 >/dev/null || exit 1
git -C "$REPO" -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false commit --allow-empty -qm 'feat: result'
sha=$(git -C "$REPO" rev-parse HEAD)
run bash "$BIN/step.sh" done s3 "$sha" >/dev/null || exit 1
event_ok gate.end "gate.sha=$sha" gate.pass=int:1 gate.fail=int:0 gate.skip=int:0
completed_reviews() {
  PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
print(Reviews([json.loads(line) for line in open(sys.argv[1])], "r-review").report()["completed"])
PYTEST
}
completed_before=$(completed_reviews)
notice=$(claude_dispatch scope-free rotation:reviewer s3 'review s3 change')
printf '%s
' "$notice" | python3 -c 'import json,sys; response=json.load(sys.stdin)["hookSpecificOutput"]; assert "<step>#<try>" in response["additionalContext"] and "permissionDecision" not in response'
eq 'the real unscoped dispatch warns without denying the call' "$?" 0
claude_stop scope-free scope-id rotation:reviewer
before=$(num review.result):$(num step.redesign):$(num arbiter.suggest)
out=$(event review.result review.step=s3 review.try=int:1 review.reviewer=scope-id review.verdict=fail review.points=int:1 2>&1)
eq 'the old command can submit one explicitly advisory verdict' "$?" 0
grep -qF 'event: review.unlinked' <<<"$out" && ! grep -q '^ARBITER' <<<"$out"
eq 'advisory receipt does not invoke the arbiter' "$?" 0
event review.result review.step=s3 review.try=int:1 review.reviewer=scope-id review.verdict=fail review.points=int:1 >/dev/null 2>&1
eq 'a repeated advisory verdict is refused' "$?" 2
event review.result review.step=s3 review.try=int:1 review.reviewer=scope-id review.verdict=pass review.points=int:0 >/dev/null 2>&1
eq 'a contradictory advisory verdict is refused' "$?" 2
eq 'an unscoped verdict leaves result, redesign and arbiter counts unchanged' "$(num review.result):$(num step.redesign):$(num arbiter.suggest)" "$before"
eq 'an unscoped verdict does not enter the normal completed denominator' "$(completed_reviews)" "$completed_before"
event review.unlinked reviewUnlinked.verdict=pass reviewUnlinked.dispatch=scope-free >/dev/null 2>&1
eq 'a caller cannot write a forged advisory receipt directly' "$?" 2
event review.rejected reviewRejection.reason=forged >/dev/null 2>&1
eq 'a caller cannot write a forged rejection directly' "$?" 2
event agent.start kind=review.unlinked agent.name=untracked reviewUnlinked.verdict=pass >/dev/null 2>&1
eq 'a caller cannot override the event kind to forge a receipt' "$?" 2
eq 'only the authorized advisory receipt is present' "$(num review.unlinked)" 1
claude_dispatch drift-model rotation:reviewer s-drift
claude_stop drift-model drift-id rotation:reviewer '[]' claude-sonnet-5-5
claude_dispatch late-done rotation:reviewer s-late
event_ok rotation.end trigger=manual next=r-next
printf 'r-next
' > "$STATE/rotation.current"
claude_stop late-done late-finisher rotation:reviewer

PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
events = [json.loads(line) for line in open(sys.argv[1])]
ledger = Reviews(events, "r-review")
report = ledger.report()
rows = {row["dispatch"]: row for row in report["dispatches"]}
assert rows["identity-conflict"]["status"] == "conflict"
assert rows["identity-conflict"]["declarationConflicts"] and not rows["identity-conflict"]["conflicts"]
assert rows["identity-conflict"]["results"][0]["authority"] == "confirmed"
assert rows["young-call"]["state"] == "completed" and len(rows["young-call"]["checks"]) == 1
assert rows["scope-free"]["status"] == "unlinkable" and report["unlinkableCompleted"] == 1
result = rows["scope-free"]["unlinkedResults"]
assert len(result) == 1 and (result[0]["verdict"], result[0]["step"], result[0]["try"]) == ("fail", "s3", 1)
assert not any(e.get("kind") == "review.result" and e.get("review", {}).get("reviewer") == "scope-id" for e in ledger.effective)
assert rows["drift-model"]["status"] == "missing" and rows["drift-model"]["abnormal"]
assert rows["late-done"]["state"] == "unresolved"
assert any(e["dispatch"] == "late-done" and e["observedRound"] == "r-next" for e in report["rejected"])
assert sum(e.get("review", {}).get("step") == "s-old" for e in ledger.effective) == 1
assert len([e for e in events if e.get("kind") == "step.redesign" and e["step"]["id"] == "s1"]) == 1
assert not any(e.get("kind") == "step.redesign" and e["step"]["id"] in {"s-id", "s-gen", "s-old"} for e in events)
PYTEST
eq 'report rebuilds identity conflicts, terminal lifecycle, unlinkable, abnormal and late-stop facts' "$?" 0
out=$(ROTATION_STAMP_DIR="$TMP" ROTATION_VERDICT_DIR="$TMP/verdicts" run bash "$BIN/close_verdict_fill.sh" r-review)
eq 'the old round can be refilled with unlinked and late-stop evidence' "$?" 0
grep -qF 'advisory unlinked verdict: fail' "$TMP/verdicts/r-review.verdict.md" &&
  grep -qF 'reviewer stopped after the dispatch' "$TMP/verdicts/r-review.verdict.md"
eq 'close Markdown shows the received verdict and the late-stop rejection' "$?" 0
printf 'r-lock-tests
' > "$STATE/rotation.current"
