# Exercise the actual arbiter after both orders of verdict and SubagentStop.
STATE="$TMP/review-arbiter-state"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf '%s\n' r-arbiter > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1

arbiter_step() {
  run bash "$BIN/step.sh" add "$1" --class general test >/dev/null || exit 1
  run bash "$BIN/step.sh" start "$1" >/dev/null || exit 1
  arbiter_work "$1" 0
}
arbiter_work() {
  local sha
  git -C "$REPO" -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false commit --allow-empty -qm "feat: $1" || exit 1
  sha=$(git -C "$REPO" rev-parse HEAD) || exit 1
  run bash "$BIN/step.sh" done "$1" "$sha" >/dev/null || exit 1
  event_ok gate.end "gate.sha=$sha" gate.pass=int:1 "gate.fail=int:$2" gate.skip=int:0
}
suggestions() {
  python3 - "$EV" "$1" <<'PYTEST'
import json, sys
rows = (json.loads(line) for line in open(sys.argv[1]))
print(sum(event["kind"] == "arbiter.suggest" and event["arbiter"]["step"] == sys.argv[2] for event in rows))
PYTEST
}
expect_silent_arbiter() {
  ! grep -q '^ARBITER ' <<<"$2"
  eq "$1" "$?" 0
}
expect_arbiter() {
  grep -qF "$3" <<<"$2" && [ "$(grep -c '^ARBITER ' <<<"$2")" = 1 ]
  local match=$?
  [ "$match" = 0 ] || printf '%s\n' "$2"
  eq "$1" "$match" 0
}

arbiter_step s-checked-first
claude_dispatch checked-first rotation:reviewer s-checked-first
out=$(claude_stop checked-first real-checked-first rotation:reviewer 2>&1) || exit 1
expect_silent_arbiter 'a real check without a verdict does not run automatic arbitration' "$out"
out=$(verdict review.result review s-checked-first real-checked-first checked-first pass 2>&1) || exit 1
expect_arbiter 'a result after the check arbitrates through the result CLI' "$out" 'ARBITER pass step=s-checked-first try=1 '
eq 'the checked-first arbitration persisted its suggestion' "$(suggestions s-checked-first)" 1

for decision in fail pass; do
  step="s-early-$decision"
  arbiter_step "$step"
  claude_dispatch "call-$decision" rotation:reviewer "$step"
  start "real-$decision" "call-$decision" claude reviewer "$step"
  out=$(verdict review.result review "$step" "real-$decision" "call-$decision" "$decision" 2>&1) || exit 1
  expect_silent_arbiter "early $decision stays pending without invoking the arbiter" "$out"
  eq "early $decision leaves no suggestion" "$(suggestions "$step")" 0
  out=$(claude_stop "call-$decision" "real-$decision" rotation:reviewer 2>&1) || exit 1
  expect_arbiter "the authentic stop arbitrates $decision once on its own step" "$out" "step=$step try=1 "
  if [ "$decision" = fail ]; then
    grep -qF 'reason=review:fail(0)' <<<"$out"
  else
    grep -qF "ARBITER pass step=$step" <<<"$out"
  fi
  eq "the arbiter acts on the newly effective $decision" "$?" 0
  out=$(claude_stop "call-$decision" "real-$decision" rotation:reviewer 2>&1) || exit 1
  expect_silent_arbiter "the repeated $decision stop does not reissue advice" "$out"
  out=$(verdict review.result review "$step" "real-$decision" "call-$decision" "$decision" 2>&1)
  eq "the repeated $decision submission is rejected" "$?" 2
  expect_silent_arbiter "the repeated $decision submission does not reissue advice" "$out"
  eq "the $decision advice was appended just once" "$(suggestions "$step")" 1
done

arbiter_step s-conflict
claude_dispatch call-conflict rotation:reviewer s-conflict
start bad-claim call-conflict claude reviewer s-conflict
verdict review.result review s-conflict bad-claim call-conflict fail >/dev/null || exit 1
out=$(claude_stop call-conflict real-conflict rotation:reviewer 2>&1) || exit 1
expect_silent_arbiter 'the check does not arbitrate an invalidated declaration' "$out"
eq 'the claim conflict leaves no arbiter suggestion' "$(suggestions s-conflict)" 0

arbiter_step s-old-try
claude_dispatch call-old-try rotation:reviewer s-old-try
start real-old-try call-old-try claude reviewer s-old-try
verdict review.result review s-old-try real-old-try call-old-try pass >/dev/null || exit 1
run bash "$BIN/step.sh" retry s-old-try --as retry-same >/dev/null || exit 1
arbiter_work s-old-try 1
out=$(claude_stop call-old-try real-old-try rotation:reviewer 2>&1) || exit 1
expect_silent_arbiter 'the prior try verdict does not arbitrate the new try' "$out"
eq 'the stale callback did not record advice for either try' "$(suggestions s-old-try)" 0
out=$(run bash "$BIN/arbiter.sh" --step s-old-try 2>&1) || exit 1
expect_arbiter 'manual arbitration still sees the failing new try' "$out" 'step=s-old-try try=2 '

arbiter_step s-ended-round
claude_dispatch call-ended-round rotation:reviewer s-ended-round
start real-ended-round call-ended-round claude reviewer s-ended-round
verdict review.result review s-ended-round real-ended-round call-ended-round pass >/dev/null || exit 1
cat > "$TMP/close-before-advice.sh" <<'SH'
#!/usr/bin/env bash
if tail -1 "$1" | grep -q '"kind":"agent.verified"'; then
  env -u ROTATION_AFTER_WRITE_CMD bash "$2/event.sh" rotation.end next=r-after-advice
fi
SH
out=$(ROTATION_AFTER_WRITE_CMD="bash '$TMP/close-before-advice.sh' '$EV' '$BIN'" \
  claude_stop call-ended-round real-ended-round rotation:reviewer 2>&1) || exit 1
eq 'the real end event precedes advice while the round pointer still points at the origin' \
  "$(num rotation.end):$(cat "$STATE/rotation.current")" '1:r-arbiter'
expect_silent_arbiter 'the receipt callback skips the ended round despite an unchanged pointer' "$out"
eq 'the round closure prevented durable automatic advice' "$(suggestions s-ended-round)" 0
out=$(run bash "$BIN/arbiter.sh" --step s-ended-round 2>&1) || exit 1
expect_arbiter 'manual arbitration retains its existing behavior across round closure' "$out" 'ARBITER pass step=s-ended-round try=1 '
