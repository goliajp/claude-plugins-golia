# shellcheck shell=bash
STATE="$TMP/rework"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-rework\n' > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1

rework_verdict() {
  local step=$1 dispatch=$2 kind=$3 verdict=$4 role=reviewer key=review
  if [ "$kind" = design.review ]; then role=reviewer-plan; key=design; fi
  start "$dispatch" "$dispatch" codex "$role" "$step"
  event "$kind" "$key.step=$step" "$key.reviewer=$dispatch" "$key.dispatch=$dispatch" \
    "$key.verdict=$verdict" "$key.points=int:1"
}
step_cmd() { run bash "$BIN/step.sh" "$@"; }

step_cmd add held --class general implement >/dev/null || exit 1
step_cmd start held >/dev/null || exit 1
rework_verdict held failure-1 review.result fail >/dev/null || exit 1
rework_verdict held early-clear design.review pass >/dev/null || exit 1
rework_verdict held failure-2 review.result fail >/dev/null || exit 1
eq 'a design pass while clear does not reset a failure' "$(num step.redesign)" 1
blocked=$(rework_verdict held blocked-pass review.result pass 2>&1); rc=$?
eq 'a held step rejects a code pass' "$rc" 2
eq 'a held step rejects completion through event.sh' "$(event step.done step.id=held step.evidence=HEAD >/dev/null 2>&1; echo $?)" 2
rework_verdict held real-clear design.review pass >/dev/null || exit 1
eq 'an old review cannot let the reopened step complete' "$(step_cmd done held HEAD >/dev/null 2>&1; echo $?)" 2
git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m 'fix: revised step' || exit 1
rework_verdict held after-clear review.result pass >/dev/null || exit 1
step_cmd done held HEAD >/dev/null || exit 1
rework_verdict held failure-3 review.result fail >/dev/null || exit 1
rework_verdict held failure-4 review.result fail >/dev/null || exit 1
eq 'the second batch survives design clearance and reopens the completion' "$(num step.redesign)" 2
rework_verdict held too-late-design design.review pass >/dev/null || exit 1
eq 'a design pass alone cannot clear the manager hold' "$(step_cmd done held HEAD >/dev/null 2>&1; echo $?)" 2
eq 'a foreign Codex thread cannot rule' "$(run env -u CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID=foreign bash "$BIN/step.sh" rule held abandon --reason denied >/dev/null 2>&1; echo $?)" 2
event_ok rotation.end next=r-after-hold trigger=hook
printf 'r-after-hold\n' > "$STATE/rotation.current"
out=$(step_cmd list)
case "$out" in
  *manager-hold*) eq 'the next round automatically lists the carried hold' yes yes ;;
  *) eq 'the next round automatically lists the carried hold' "$out" 'manager-hold' ;;
esac
step_cmd rule held split --into held-a,held-b --reason narrower >/dev/null || exit 1
step_cmd add held-a --class general --from held first >/dev/null || exit 1
eq 'a split child starts under design' "$(step_cmd done held-a HEAD >/dev/null 2>&1; echo $?)" 2
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PY'
import json, sys
from pathlib import Path
events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
rows = [e["review"] for e in events if e["kind"] == "review.result"]
assert [row["ordinal"] for row in rows] == list(range(1, 6))
assert all(row["try"] == 1 and row["type"] == "code" and len(row["sha"]) in (40, 64) for row in rows)
assert [e["step"]["ordinal"] for e in events if e["kind"] == "step.redesign"] == [1, 2]
assert any(e["kind"] == "step.carry" and e["rotationId"] == "r-after-hold" for e in events)
assert any(e["kind"] == "step.ruling" and e["managerSession"] == "s1" for e in events)
PY
eq 'the kernel derives the review try, ordinal, type and carried identity' "$?" 0


step_cmd add late --class general verify >/dev/null || exit 1
step_cmd start late >/dev/null || exit 1
rework_verdict late late-first review.result fail >/dev/null || exit 1
claude_dispatch late-failure rotation:reviewer late
start late-reviewer late-failure claude reviewer late
verdict review.result review late late-reviewer late-failure fail >/dev/null || exit 1
step_cmd done late HEAD >/dev/null || exit 1
claude_stop late-failure late-reviewer rotation:reviewer
out=$(step_cmd list)
case "$out" in
  *late*redesign*) eq 'a late confirmed failure reopens the recorded completion' yes yes ;;
  *) eq 'a late confirmed failure reopens the recorded completion' "$out" 'late redesign' ;;
esac
