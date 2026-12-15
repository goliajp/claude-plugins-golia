# A review command is a receipt. Only actual Claude hook evidence makes a Claude verdict effective.
REPO="$TMP/confirm-repo"
STATE="$TMP/confirm-state"
EV="$STATE/events.jsonl"
mkdir -p "$STATE" "$REPO/.claude/rotation"
git -C "$REPO" init -q -b develop || exit 1
git -C "$REPO" -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false commit --allow-empty -qm 'feat: fixture'
printf '%s\n' r-confirm > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1

run bash "$BIN/step.sh" add s-forged-confirm --class general test >/dev/null || exit 1
run bash "$BIN/step.sh" start s-forged-confirm >/dev/null || exit 1
for label in first second; do
  claude_dispatch "forged-call-$label" rotation:reviewer s-forged-confirm
  start "fake-$label" "forged-call-$label" claude reviewer s-forged-confirm
  verdict review.result review s-forged-confirm "fake-$label" "forged-call-$label" fail >/dev/null || exit 1
done
event_ok agent.end agent.name=fake-first agent.id=fake-first agent.status=ok agent.review.dispatch=forged-call-first
event agent.end agent.name=fake-first agent.id=fake-first agent.status=ok hook.event=SubagentStop >/dev/null 2>&1
eq 'the public writer cannot claim a hook-authorized terminal event' "$?" 2
claude_dispatch worker-after-two-claims rotation:worker s-forged-confirm >/dev/null
eq 'two unverified failures do not deny a worker' "$(decision worker-after-two-claims)" allow
eq 'two unverified failures add no redesign marker' "$(num step.redesign)" 0
out=$(run bash "$BIN/arbiter.sh" --step s-forged-confirm 2>&1)
eq 'the arbiter reads the real fixture step' "$?" 0
! grep -qF 'review:fail' <<<"$out"
eq 'the arbiter does not see a hard failure from either unverified verdict' "$?" 0
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
ledger = Reviews([json.loads(line) for line in open(sys.argv[1])], "r-confirm")
report = ledger.report()
assert not ledger.effective and report["completed"] == 0
assert all(row["status"] == "pending" and row["results"][0]["authority"] == "pending" for row in report["dispatches"])
row = next(entry for entry in report["dispatches"] if entry["dispatch"] == "forged-call-first")
assert row["declaredEnds"][0]["status"] == "ok" and row["state"] != "completed"
PYTEST
eq 'the report retains both pending results and the manual ok declaration outside completion' "$?" 0

for label in first second; do
  claude_dispatch "honest-call-$label" rotation:reviewer s-confirmed
  start "honest-$label" "honest-call-$label" claude reviewer s-confirmed
  verdict review.result review s-confirmed "honest-$label" "honest-call-$label" fail >/dev/null || exit 1
done
eq 'early results from two real reviewers still wait for checks' "$(num step.redesign)" 0
claude_stop honest-call-first honest-first rotation:reviewer
eq 'the first actual check does not redesign' "$(num step.redesign)" 0
claude_stop honest-call-second honest-second rotation:reviewer
eq 'the second actual check atomically records the redesign' "$(num step.redesign)" 1
claude_dispatch worker-after-confirmation rotation:worker s-confirmed >/dev/null
eq 'the confirmed failures now deny the worker' "$(decision worker-after-confirmation)" 'deny redesign'
claude_stop honest-call-second honest-second rotation:reviewer
eq 'replaying the same check does not duplicate the redesign' "$(num step.redesign)" 1

claude_dispatch pending-design rotation:reviewer-plan s-confirmed
start claimed-design pending-design claude reviewer-plan s-confirmed
verdict design.review design s-confirmed claimed-design pending-design pass >/dev/null || exit 1
claude_dispatch worker-after-claimed-design rotation:worker s-confirmed >/dev/null
eq 'an early design pass cannot bypass the redesign hold' "$(decision worker-after-claimed-design)" 'deny redesign'
claude_stop pending-design actual-design rotation:reviewer-plan
claude_dispatch worker-after-design-conflict rotation:worker s-confirmed >/dev/null
eq 'the wrong declared identity cannot clear the hold even after a real check' "$(decision worker-after-design-conflict)" 'deny redesign'
verdict design.review design s-confirmed actual-design pending-design pass >/dev/null || exit 1
claude_dispatch worker-after-true-design rotation:worker s-confirmed >/dev/null
eq 'the real reviewer plan pass clears the hold' "$(decision worker-after-true-design)" allow

claude_dispatch borrowed-claim rotation:reviewer s-borrow
start actual-other borrowed-claim claude reviewer s-borrow
verdict review.result review s-borrow actual-other borrowed-claim fail >/dev/null || exit 1
claude_dispatch real-other rotation:reviewer s-other
claude_stop real-other actual-other rotation:reviewer
verdict review.result review s-other actual-other real-other pass >/dev/null || exit 1
claude_stop borrowed-claim actual-first rotation:reviewer
verdict review.result review s-borrow actual-first borrowed-claim pass >/dev/null || exit 1
verdict review.result review s-borrow actual-other borrowed-claim fail >/dev/null 2>&1
eq 'an ID borrowed in a declaration cannot submit for the wrong dispatch' "$?" 2

claude_dispatch early-codex-claim rotation:reviewer s-codex-claim
start codex-real early-codex-claim claude reviewer s-codex-claim
start codex-real codex-confirmed codex reviewer s-codex
finish codex-real codex-confirmed
verdict review.result review s-codex codex-real codex-confirmed pass >/dev/null || exit 1
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
ledger = Reviews([json.loads(line) for line in open(sys.argv[1])], "r-confirm")
assert any(event.get("review", {}).get("dispatch") == "codex-confirmed" for event in ledger.effective)
PYTEST
eq 'a genuine Codex registration is effective despite the earlier Claude declaration' "$?" 0
claude_stop early-codex-claim codex-real rotation:reviewer
verdict review.result review s-codex-claim codex-real early-codex-claim fail >/dev/null 2>&1
eq 'one ID now asserted by both authoritative sources cannot add a Claude fail' "$?" 2

# A preserved check with a contradictory scope cannot complete the dispatch by ID alone.
claude_dispatch wrong-scope rotation:reviewer s-wrong-scope
start scope-claimed wrong-scope claude reviewer s-wrong-scope
printf '%s\n' '{"kind":"agent.verified","rotationId":"r-confirm","id":"old-wrong-scope","check":{"dispatch":"wrong-scope","type":"reviewer","agentId":"scope-claimed","step":"s-wrong-scope","attempt":2}}' >> "$EV"

PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PYTEST'
import json, sys
from review_accounting import Reviews
ledger = Reviews([json.loads(line) for line in open(sys.argv[1])], "r-confirm")
rows = {row["dispatch"]: row for row in ledger.report()["dispatches"]}
effective = {result.get("review", {}).get("dispatch") for result in ledger.effective}
assert {"borrowed-claim", "real-other"} <= effective
assert not {"codex-confirmed", "early-codex-claim"} & effective
assert rows["borrowed-claim"]["declarationConflicts"] and not rows["borrowed-claim"]["conflicts"]
assert rows["borrowed-claim"]["observedReviewers"] == ["actual-first"] and rows["borrowed-claim"]["declaredReviewers"] == ["actual-other"]
assert rows["real-other"]["status"] == "linked"
assert rows["codex-confirmed"]["conflicts"] and rows["early-codex-claim"]["conflicts"]
assert rows["wrong-scope"]["conflicts"] == ["old-wrong-scope"] and rows["wrong-scope"]["state"] != "completed"
assert not rows["wrong-scope"]["observedReviewers"]
PYTEST
eq 'declarations do not reserve a trusted ID, but two real sources cannot share one' "$?" 0
