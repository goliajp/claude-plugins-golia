# shellcheck shell=bash
STATE="$TMP/rework"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-rework\n' > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1

rework_verdict() {
  local step=$1 dispatch=$2 kind=$3 verdict=$4 role=reviewer key=review
  if [ "$kind" = design.review ]; then role=reviewer-plan; key=design; fi
  shift 4
  start "$dispatch" "$dispatch" codex "$role" "$step"
  event "$kind" "$key.step=$step" "$key.reviewer=$dispatch" "$key.dispatch=$dispatch" \
    "$key.verdict=$verdict" "$key.points=int:1" "$@"
}
step_cmd() { run bash "$BIN/step.sh" "$@"; }

plan_file="$TMP/rework-plan.md"
printf '## step held\n- intent: accepted\n' > "$plan_file"
step_cmd add held --class general --plan "$plan_file" implement >/dev/null || exit 1
step_cmd start held >/dev/null || exit 1
base=$(git -C "$REPO" rev-parse HEAD)
tree=$(git -C "$REPO" rev-parse 'HEAD^{tree}')
fixture_commit() { git -C "$REPO" -c user.name=t -c user.email=t@t commit-tree "$tree" "$@"; }
reviewed=$(fixture_commit -p "$base" -m 'fixture: reviewed before clearance')
unrelated=$(fixture_commit -m 'fixture: independent root')
rework_verdict held failure-1 review.result fail "review.sha=$reviewed" >/dev/null || exit 1
rework_verdict held early-clear design.review pass >/dev/null || exit 1
rework_verdict held failure-2 review.result fail >/dev/null || exit 1
eq 'a design pass while clear does not reset a failure' "$(num step.redesign)" 1
blocked=$(rework_verdict held blocked-pass review.result pass 2>&1); rc=$?
eq 'a held step rejects a code pass' "$rc" 2
eq 'a held step rejects completion through event.sh' "$(event step.done step.id=held step.evidence=HEAD >/dev/null 2>&1; echo $?)" 2
start before-clear before-clear codex reviewer held
claude_dispatch stale-failure rotation:reviewer held
start stale-reviewer stale-failure claude reviewer held
verdict review.result review held stale-reviewer stale-failure fail >/dev/null || exit 1
rework_verdict held real-clear design.review pass >/dev/null || exit 1
eq 'an old review cannot let the reopened step complete' "$(step_cmd done held HEAD >/dev/null 2>&1; echo $?)" 2
denied() {
  local label=$1 want=$2 out rc
  shift 2
  out=$("$@" 2>&1); rc=$?
  case "$rc:$out" in
    2:*"$want"*) eq "$label" yes yes ;;
    *) eq "$label" "$rc:$out" "2:$want" ;;
  esac
}
denied 'clearance HEAD cannot be reused' 'commit after' rework_verdict held same-head review.result pass
denied 'non-descendant code cannot be passed' 'commit after' rework_verdict held unrelated review.result pass "review.sha=$unrelated"
denied 'code reviewed before clearance cannot be passed' 'already recorded' rework_verdict held old-sha review.result pass "review.sha=$reviewed"
git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m 'fix: revised step' || exit 1
denied 'an earlier dispatch cannot approve new code after clearance' 'dispatch predates' event review.result review.step=held review.reviewer=before-clear review.dispatch=before-clear review.verdict=pass review.points=int:0
rework_verdict held after-clear review.result pass >/dev/null || exit 1
denied 'a different completion SHA does not borrow the pass' 'fresh code review pass' step_cmd done held "$reviewed"
step_cmd done held HEAD >/dev/null || exit 1
claude_stop stale-failure stale-reviewer rotation:reviewer
out=$(run python3 "$BIN/step_lib.py" view "$EV" r-rework info held)
eq 'a dispatch before clearance cannot reopen the new completion' "${out%%$'\037'*}:$(num step.reopen)" done:0
rework_verdict held failure-3 review.result fail >/dev/null || exit 1
out=$(run python3 "$BIN/step_lib.py" view "$EV" r-rework info held)
eq 'an effective failure reopens the raw completed step' "${out%%$'\037'*}:$(num step.reopen)" started:1
rework_verdict held failure-4 review.result fail >/dev/null || exit 1
eq 'the second batch survives design clearance and reopens the completion' "$(num step.redesign)" 2
rework_verdict held too-late-design design.review pass >/dev/null || exit 1
eq 'a design pass alone cannot clear the manager hold' "$(step_cmd done held HEAD >/dev/null 2>&1; echo $?)" 2
eq 'a foreign Codex thread cannot rule' "$(run env -u CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID=foreign bash "$BIN/step.sh" rule held abandon --reason denied >/dev/null 2>&1; echo $?)" 2
denied 'executor cannot drop a manager hold' 'requires a manager ruling' step_cmd drop held bypass
denied 'executor cannot replan a manager hold' 'requires a manager ruling' event step.replan step.id=held step.from=old step.to=new step.plan=plan
denied 'ruling needs a reason' 'needs step.reason=' step_cmd rule held abandon
denied 'change-plan rejects the same plan version' 'requires a different plan version' step_cmd rule held change-plan --plan "$plan_file" --reason unchanged
denied 'split rejects duplicate ids' 'distinct new step ids' step_cmd rule held split --into x,x --reason duplicate
denied 'unknown ruling action is refused' 'ruling must be split' event step.ruling step.id=held step.action=other step.reason=test
denied 'caller cannot supply manager identity' 'taken from the calling session' event step.ruling step.id=held step.action=abandon step.reason=test managerSession=s1
denied 'a supplied managed-launch identity cannot use the Claude manager session' 'current manager session' run env CLAUDE_CODE_AGENT_ID=child bash "$BIN/step.sh" rule held abandon --reason denied
denied 'an empty session cannot rule' 'current manager session' run env -u CLAUDE_CODE_SESSION_ID bash "$BIN/step.sh" rule held abandon --reason denied
run bash "$BIN/manager_log.sh" stop fixture >/dev/null || exit 1
denied 'a stopped manager cannot rule' 'current manager session' step_cmd rule held abandon --reason denied
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
printf '%s\n' '{"kind":"rplan.start","rotationId":"r-rework","rplan":{"bundle":"bound-bundle"}}' >> "$EV"
printf '# unrelated plan\n' > "$TMP/unbound.md"
denied 'a change-plan ruling must use a bound bundle' 'this round is bound to' step_cmd rule held change-plan --plan "$TMP/unbound.md" --reason denied
step_cmd add again --class general return a value >/dev/null || exit 1
for i in 1 2; do rework_verdict again "again-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'a step returned to design is not done again under another id' 'add this one with --from again' step_cmd add other --class general 'return a  value'
denied 'an id that extends it is the same step' 'add this one with --from again' step_cmd add againb --class general in other words
denied 'it ends before another takes its place' 'drop it (step drop)' step_cmd add again2 --class general --from again return a value
step_cmd add unrelated --class general something else >/dev/null
eq 'an unrelated step is added as before' "$?" 0
step_cmd drop again 'replaced by again2' >/dev/null || exit 1
denied 'dropping it does not clear it' 'add this one with --from again' step_cmd add again2 --class general return a value
step_cmd add again2 --class general --from again return a value >/dev/null
eq 'a dropped step is replaced with --from' "$?" 0
denied 'and the new one starts under design review' 'held for design-required' step_cmd done again2 HEAD
step_cmd add ruled --class general rule me out >/dev/null || exit 1
for i in 1 2; do rework_verdict ruled "ruled-fail-$i" review.result fail >/dev/null || exit 1; done
rework_verdict ruled ruled-clear design.review pass >/dev/null || exit 1
for i in 3 4; do rework_verdict ruled "ruled-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'a step the manager holds is not replaced before the ruling' 'the manager rules it' step_cmd add ruled2 --class general --from ruled rule me out
step_cmd rule ruled abandon --reason 'another way' >/dev/null || exit 1
step_cmd add ruled2 --class general --from ruled rule me out >/dev/null
eq 'a step ruled abandon is replaced with --from' "$?" 0
denied 'and that one starts under design review too' 'held for design-required' step_cmd done ruled2 HEAD
python3 "$HERE/fixtures/ruling_hook_cases.py" "$BIN"
eq 'configured Bash handlers deny ordinary subagent ruling commands' "$?" 0
event_ok rotation.end next=r-after-hold trigger=hook
out=$(run bash -c '. "$1/lib.sh"; ROTATION_CAPTURE_CLOSE_NEXT=1 autorun_record_event rotation.end next=r-duplicate trigger=hook' fixture "$BIN")
eq 'a retried close reuses its destination and writes no second carry' "$out:$(num rotation.end):$(num step.carry)" r-after-hold:1:1
out=$(event step.add step.id=after-close step.text=planned 2>&1); rc=$?
eq 'an add during an unfinished marker handoff preserves legacy admission' "$rc" 0
eq 'the add points to the pending marker update' "$(printf '%s\n' "$out" | grep -c 'advance the round marker')" 1
out=$(run bash "$BIN/recover.sh" --no-probe)
eq 'recovery points to the pending marker update' "$(printf '%s\n' "$out" | grep -c 'round marker: advance r-rework to r-after-hold')" 1
denied 'a completion cannot be written after its rotation closes' 'rotation closed or changed' event step.done step.id=held step.evidence=HEAD
printf 'r-after-hold\n' > "$STATE/rotation.current"
out=$(step_cmd list)
case "$out" in
  *manager-hold*) eq 'the next round automatically lists the carried hold' yes yes ;;
  *) eq 'the next round automatically lists the carried hold' "$out" 'manager-hold' ;;
esac
step_cmd rule held split --into held-a,held-b --reason narrower >/dev/null || exit 1
denied 'a repeated ruling is refused' 'not waiting for a manager ruling' step_cmd rule held abandon --reason duplicate
denied 'a closed step cannot be replanned' 'requires a manager ruling' event step.replan step.id=held step.from=old step.to=new step.plan=plan
denied 'split children must be named by the ruling' 'no manager split authorizes' step_cmd add held-z --class general --from held outside
denied 'a reserved split child must identify its parent' 'requires --from held' step_cmd add held-b --class general bypass
step_cmd add held-a --class general --from held first >/dev/null || exit 1
eq 'a split child starts under design' "$(step_cmd done held-a HEAD >/dev/null 2>&1; echo $?)" 2
PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" <<'PY'
import json, sys
from pathlib import Path
from dispatch_holds import holds
events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
rows = [e["review"] for e in events if e["kind"] == "review.result"]
assert [row["ordinal"] for row in rows] == list(range(1, 7))
assert all(row["try"] == 1 and row["type"] == "code" and len(row["sha"]) in (40, 64) for row in rows)
assert [e["step"]["ordinal"] for e in events if e["kind"] == "step.redesign"] == [1, 2]
carry = next(e["step"] for e in events if e["kind"] == "step.carry" and e["rotationId"] == "r-after-hold")
assert carry["class"] == "general" and carry["tries"][0]["try"] == 1
assert any(e["kind"] == "step.ruling" and e["managerSession"] == "s1" for e in events)
assert "requires design review" in holds(events, "r-after-hold", "worker", "held-a")[-1]["why"]
PY
eq 'the kernel derives the review try, ordinal, type and carried identity' "$?" 0


step_cmd add late --class general verify >/dev/null || exit 1
step_cmd start late >/dev/null || exit 1
claude_dispatch late-failure rotation:reviewer late
start late-reviewer late-failure claude reviewer late
verdict review.result review late late-reviewer late-failure fail >/dev/null || exit 1
step_cmd retry late --as retry-same >/dev/null || exit 1
step_cmd done late HEAD >/dev/null || exit 1
claude_stop late-failure late-reviewer rotation:reviewer
out=$(run python3 "$BIN/step_lib.py" view "$EV" r-after-hold info late)
eq 'one late failure from an earlier try reopens the raw step state' "${out%%$'\037'*}:$(num step.reopen)" started:2
eq 'one late failure does not count as a redesign' "$(num step.redesign)" 2
denied 'a clear step cannot be ruled' 'not waiting for a manager ruling' step_cmd rule late abandon --reason denied
denied 'caller cannot set code ordinal' 'assigned by the kernel' event review.result review.step=late review.verdict=pass review.reviewer=late-reviewer review.ordinal=int:9
denied 'caller cannot set code review type' 'assigned by the kernel' event review.result review.step=late review.verdict=pass review.reviewer=late-reviewer review.type=code
denied 'caller cannot supply review clearance evidence' "key 'reviewBasis' is reserved" event review.result review.step=late review.verdict=pass review.reviewer=late-reviewer reviewBasis=fake
denied 'review needs a SHA' 'needs review.sha' run bash "$BIN/event.sh" review.result review.step=late review.verdict=pass review.reviewer=late-reviewer
denied 'review SHA must resolve' 'does not resolve' event review.result review.step=late review.verdict=pass review.reviewer=late-reviewer review.sha=missing-r3-commit
denied 'design review does not take a commit' 'uses design.planVersion' event design.review design.step=late design.verdict=pass design.reviewer=late-reviewer design.sha=HEAD
for derived in step.redesign step.rejected step.carry step.reopen; do
  denied "$derived is kernel-owned" 'recorded by review submission' event "$derived" step.id=late
done

for terminal in dropped failed; do
  step_cmd add "terminal-$terminal" --class general verify >/dev/null || exit 1
  step_cmd start "terminal-$terminal" >/dev/null || exit 1
  rework_verdict "terminal-$terminal" "$terminal-first" review.result fail >/dev/null || exit 1
  rework_verdict "terminal-$terminal" "$terminal-second" review.result fail >/dev/null || exit 1
done
step_cmd drop terminal-dropped finished >/dev/null || exit 1
step_cmd fail terminal-failed --final finished >/dev/null || exit 1
step_cmd list --json | python3 -c 'import json,sys; rows={row["id"]:row["state"] for row in json.load(sys.stdin)}; assert rows["terminal-dropped"] == "dropped" and rows["terminal-failed"] == "failed"'
eq 'a redesign does not resurrect dropped or finally failed work' "$?" 0

event_ok rotation.end next=r-split-carry trigger=hook
printf 'r-split-carry\n' > "$STATE/rotation.current"
denied 'a carried split child still requires its parent' 'requires --from held' step_cmd add held-b --class general bypass
denied 'a consumed split reservation is not carried' 'no manager split authorizes' step_cmd add held-a --class general --from held duplicate
event_ok rotation.end next=r-split-later trigger=hook
printf 'r-split-later\n' > "$STATE/rotation.current"
step_cmd add held-b --class general --from held second >/dev/null || exit 1
denied 'a carried child enters design review when added' 'held for design-required' step_cmd done held-b HEAD
. "$HERE/fixtures/review_plan_ruling_cases.sh"
