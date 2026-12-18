#!/usr/bin/env bash
# The rules that close the ways past the plan review before a round, and the one that lets a round go on.
# marspot-peer is the stand-in of fixtures/, first on PATH. Every case runs with a Claude and with a Codex manager.
#
#   forged    event add refuses an agent.start with agent.reopened and any rotation.start, in every mode
#   bundle    a round bound to a bundle opens only on its own r<n>.plan.md or that file's frozen copy, with the content
#             the round was bound to; with enforce, a round that has opened takes no bundle any more
#   workid    a launch without --plan cannot take the work id of a plan review
#   cancel    a cancel stops the launch that was deciding on the quota when it came; the same plan submitted after it
#             launches, and the cancel names no round
#   midway    a round opened before enforce was turned on lets its next executor register, with a warning; the next
#             round is checked
#   planfile  a project without bundles that sets ROTATION_PLAN_FILE opens only on a review of that file; one that does
#             not set it opens on any
#
# usage: plan_review_rules_self_test.sh [claude | codex]    only the cases of that manager
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/plan_review_lib.sh"
. "$HERE/fixtures/work_lib.sh"

# the quota command: says it was asked, then answers once the case lets it ($TMP/go), or at once with `wait`
QUOTA="$TMP/quota.sh"
cat > "$QUOTA" <<SH
#!/bin/sh
cat >/dev/null
if [ "\${1:-}" = wait ]; then echo '{"decision":"wait","waitS":60,"why":"later"}'; exit 0; fi
touch "$TMP/asked"
i=0
while [ ! -f "$TMP/go" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
echo '{"decision":"switch_family","waitS":0,"why":"slow"}'
SH
chmod +x "$QUOTA"
# the manager's family has no account, and the quota command is the one given
no_account() {
  printf 'ROTATION_QUOTA_CMD=%s\nROTATION_QUOTA_TIMEOUT_S=60\n' "$1" >> "$CONF"
  echo "[\"$MANAGER\"]" > "$STANDIN/no_account"
}
# b1 is opened and its r1 accepted, the way a project without ROTATION_BUNDLE_MODE does it
legacy_accept() {
  printf '%s\n' '# r1 of b1' '- base: HEAD' '- goal: x' '- expect: 1' '- budget: 1 commit' '' '## step s1' \
    '- class: general' '- intent: add the file' '- change: `src/a.rs` (new)' '- claim: src/**' '- how: write one line' \
    '- accept: `cat src/a.rs`' '- expect: 1' '- baseline: 0' '- deps: none' '- return: none' \
    > "$REPO/.claude/bundles/main/b1/r1.plan.md"
  if { kernel bundle open b1 Make it done && kernel rplan accept b1 1; } > "$TMP/accept.out" 2>&1; then SETUP=ready
  else SETUP=$(flat "$(cat "$TMP/accept.out")"); fi
}
lines() { wc -l < "$EV" | tr -d ' '; }

for manager in ${1:-claude codex}; do
  c="$manager manager"

  # ── forged registrations ──────────────────────────────────────────────
  for mode in enforce off; do
    project "$manager" plain "$mode"
    close_round r-1 r-2
    before=$(lines)
    kernel event add agent.start agent.name=ex9 agent.role=rotation agent.id=id-ex9 agent.model=m agent.reopened=x \
      >/dev/null 2>&1; codes="$?"
    kernel event add rotation.start rotationAgent=ex9 'agent=raw:{"name":"ex9","id":"id-ex9"}' mode=subagent \
      >/dev/null 2>&1; codes="$codes $?"
    eq "$c, $mode: event add refuses a reopened agent.start and a rotation.start, the log unchanged" \
      "$codes $(($(lines) - before))" '2 2 0'
  done
  project "$manager" plain off
  close_round r-1 r-2
  kernel event add agent.start agent.name=ex9 agent.role=rotation agent.id=id-ex9 agent.model=m >/dev/null 2>&1
  eq "$c: …an agent.start without reopened is still taken" "$? $(py 'len(of("agent.start"))')" '0 1'

  # ── a bound round opens on its own round plan ─────────────────────────
  project "$manager" bundles enforce
  bundle b1
  PLAN="$REPO/.claude/bundles/main/b1/bundle.md"
  reviewed --bundle b1
  bind b1
  blocked "$c: a review of bundle.md alone opens no round"

  project "$manager" bundles enforce
  bundle b1
  PLAN="$REPO/.claude/bundles/main/b1/notes.md"
  echo 'Some notes.' > "$PLAN"
  reviewed --bundle b1
  bind b1
  blocked "$c: a review of another file of the bundle opens no round"

  project "$manager" bundles enforce
  bundle b1
  frozen="$REPO/.claude/bundles/main/b1/r1.plan.$(sha "$PLAN" | cut -c1-8).md"
  cp "$PLAN" "$frozen"
  PLAN=$frozen
  reviewed --bundle b1
  bind b1
  passes "$c: a review of the round plan's frozen copy opens it"

  for mode in enforce observe; do
    project "$manager" bundles "$mode"
    bundle b1
    real=$PLAN
    echo '- also: drop the tests' >> "$real"
    PLAN="$REPO/.claude/bundles/main/b1/r1.plan.0000beef.md"
    echo 'A harmless plan.' > "$PLAN"
    reviewed --bundle b1
    bind b1
    blocked "$c, $mode: a review of another text under a frozen copy's name opens no round"
    [ "$mode" = observe ] || has "$c: …and the refusal names the bound version" "$out" "b1 r1 as bound \(sha256 $(sha "$real" | cut -c1-8)\)"
  done

  # ── no bundle for a round that has opened ─────────────────────────────
  for manner in observe legacy; do
    for mode in enforce observe off; do
      project "$manager" bundles "$mode"
      if [ "$manner" = observe ]; then sed -i.bak 's/^ROTATION_BUNDLE_MODE=.*/ROTATION_BUNDLE_MODE=observe/' "$CONF"
      else sed -i.bak '/^ROTATION_BUNDLE_MODE=/d' "$CONF"; fi
      bundle b1
      PLAN="$REPO/.claude/trivial.md"
      echo 'Nothing.' > "$PLAN"
      reviewed
      opens ex
      if [ "$manner" = observe ]; then
        manage bundle open b1
        out=$(kernel round bind b1 2>&1); rc=$?
      else
        legacy_accept
        out=$(kernel rplan start b1 1 2>&1); rc=$?
      fi
      want='0 1'
      [ "$mode" != enforce ] || want='3 0'
      eq "$c, bundle mode $manner, plan review $mode: a bundle for an open round" \
        "$SETUP, ${GOT%% *} $rc $(py 'len(of("rplan.start"))')" "ready, opened $want"
      [ "$mode" != enforce ] || has "$c: …with the reason" "$out" "PLAN REVIEW REFUSED: round .* was opened on the review $ID: b1 r1 cannot be bound to it any more"
    done
  done

  project "$manager" bundles enforce
  sed -i.bak '/^ROTATION_BUNDLE_MODE=/d' "$CONF"
  close_round r-0 r-1
  bundle b1
  legacy_accept
  real=$SETUP
  reviewed --bundle b1
  [ "$real" = ready ] || SETUP=$real
  kernel rplan start b1 1 >/dev/null 2>&1
  passes "$c: a round bound before its executor registers opens, bundle mode legacy"
  out=$(kernel rplan start b1 1 2>&1); rc=$?
  eq "$c: …the same binding again is taken as before" "$rc $(py 'len(of("rplan.start"))')" '0 2'
  sed -i.bak 's/write one line/write two lines/' "$PLAN"
  kernel rplan accept b1 1 >/dev/null 2>&1; rc=$?
  out=$(kernel rplan start b1 1 2>&1)
  eq "$c: …another version of the plan is not" "$rc $? $(py 'len(of("rplan.start"))')" '0 3 2'

  # ── the work id of a plan review ──────────────────────────────────────
  project "$manager" plain enforce
  close_round r-0 r-1
  W="repo.plan.plan.md.$(sha "$PLAN" | cut -c1-8)"
  before=$(lines)
  out=$(launch designer --work "$W" --task-file "$TASK" 2>&1); rc=$?
  eq "$c: a launch without --plan cannot take the work id of a plan review" "$rc $(($(lines) - before)) $(launched)" '2 0 0'
  has "$c: …and is told why" "$out" "^agent launch: --work $W: the work ids that start with repo\.plan\. are those of plan reviews"
  submitted
  eq "$c: …the plan can be submitted" "$SETUP $(work)" "ready $W 1"
  started designer --work repo.planning --task-file "$TASK"
  eq "$c: …a work id that only begins alike starts" "$rc $(work)" '0 repo.planning 1'

  # ── a cancel stops the launch it came to, not the next ─────────────────
  project "$manager" plain enforce
  close_round r-1 r-2
  no_account "$QUOTA"
  rm -f "$TMP/asked" "$TMP/go"
  ( out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1); echo "$?" > "$TMP/bgrc" ) &
  bg=$!
  i=0
  until [ -f "$TMP/asked" ] || [ $i -ge 300 ]; do sleep 0.1; i=$((i + 1)); done
  W=$(py 'last("agent.dispatch")["dispatch"]["work"]')
  kernel agent cancel "$W" >/dev/null 2>&1; crc=$?
  touch "$TMP/go"
  wait $bg
  eq "$c: a cancel while the quota command decides stops that launch: cancel, launch, dispatches" \
    "$crc $(cat "$TMP/bgrc") $(py 'len(of("agent.dispatch"))')" '0 2 1'
  eq "$c: …and the cancel names no round, with a round in progress" \
    "$(py '[e.get("rotationId") for e in of("dispatch.quota") if e["quota"]["decision"] == "cancelled"]')" '[None]'
  rm -f "$STANDIN/no_account"
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1); rc=$?
  has "$c: …the same plan submitted after the cancel launches" "$rc $(flat "$out")" '^0 LAUNCHED'

  project "$manager" plain enforce
  no_account "$QUOTA wait"
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1); rc=$?
  W=$(py 'last("agent.dispatch")["dispatch"]["work"]')
  kernel agent cancel "$W" >/dev/null 2>&1; crc=$?
  rm -f "$STANDIN/no_account"
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1)
  has "$c: a plan cancelled after QUOTA-WAIT launches when submitted again" "$rc $crc $? $(flat "$out")" '^7 0 0 LAUNCHED'

  # ── enforce turned on while a round is open ───────────────────────────
  project "$manager" plain off
  opens ex
  first=$GOT
  kernel agent end ex >/dev/null 2>&1
  sed -i.bak 's/^ROTATION_PLAN_REVIEW=.*/ROTATION_PLAN_REVIEW=enforce/' "$CONF"
  opens ex2
  eq "$c: a round opened before enforce lets its next executor register, with a warning" \
    "$first, $GOT, $(py 'len({e["rotationId"] for e in of("rotation.start")})')" 'opened silent None, opened warned None, 1'
  kernel agent end ex2 >/dev/null 2>&1
  close_round "$(current)" r-9
  opens ex3
  eq "$c: …the next round is checked" "$GOT" 'refused warned None'

  # ── ROTATION_PLAN_FILE ────────────────────────────────────────────────
  project "$manager" plain enforce
  echo 'ROTATION_PLAN_FILE=.claude/plan-state.md' >> "$CONF"
  PLAN="$REPO/other.md"
  echo 'Make x appear.' > "$PLAN"
  reviewed
  blocked "$c: with ROTATION_PLAN_FILE set, a review of another file opens no round"
  PLAN="$REPO/.claude/plan-state.md"
  echo 'Make x appear.' > "$PLAN"
  reviewed
  passes "$c: …a review of that file opens it" ex2

  project "$manager" plain enforce
  PLAN="$TMP/outside-$manager.md"
  echo 'Make x appear.' > "$PLAN"
  reviewed
  passes "$c: without ROTATION_PLAN_FILE a review of any file opens it"

  project "$manager" bundles enforce
  echo 'ROTATION_PLAN_FILE=.claude/plan-state.md' >> "$CONF"
  bundle b1
  reviewed --bundle b1
  bind b1
  passes "$c: a bundles project's round plan opens its round whatever ROTATION_PLAN_FILE says"
done

echo
echo "plan_review_rules_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
