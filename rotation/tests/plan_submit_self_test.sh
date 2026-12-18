#!/usr/bin/env bash
# A plan review around its round: submitted again after it was collected, cancelled, moved to the other family, and which
# review a round of a bundle, a round outside every bundle and a second executor open on. Claude and Codex managers.
#
# usage: plan_submit_self_test.sh [claude | codex]    only the cases of that manager
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/plan_review_lib.sh"

for manager in ${1:-claude codex}; do
  c="$manager manager"
  other=codex
  [ "$manager" = claude ] || other=claude

  # ── submitted again, cancelled, no account ────────────────────────────
  project "$manager" plain enforce
  reviewed
  opens ex
  close_round "$(current)" r-2
  echo 'Review it again.' > "$TMP/task2.md"
  submitted --task-file "$TMP/task2.md"
  answers 'REVIEW pass n=0'
  collected
  passes "$c: a version whose review was used is reviewed again, with another task file, and opens the next round" ex2

  project "$manager" plain enforce
  submitted
  answers 'REVIEW changes n=2'
  collected
  eq "$c: findings are recorded as fail" "$SETUP, $rc $(py '[e["plan"]["verdict"] for e in of("plan.review")]')" "ready, 0 ['fail']"
  SETUP=ready
  blocked "$c: a review with findings opens nothing"

  project "$manager" plain enforce
  submitted
  answers 'The plan is fine.'
  collected
  has "$c: a result without a verdict records none and says so" "$rc $(py 'len(of("plan.review"))') $(flat "$out")" '^0 0 .*no verdict is recorded'

  project "$manager" plain off
  submitted
  W=$(py 'last("agent.dispatch")["dispatch"]["work"]')
  out=$(run env CLAUDE_CODE_AGENT_ID=a1 "$BIN/hardev" agent cancel "$W" 2>&1); by_agent=$?
  out=$(kernel agent cancel "$W" 2>&1); rc=$?
  eq "$c: the manager cancels it without a round, an agent of the manager does not" \
    "$SETUP, $by_agent $rc $(py '[(e["agent"]["reason"], e["rotationId"]) for e in of("agent.end")]')" "ready, 3 0 [('cancelled', None)]"
  cancelled=$ID
  submitted
  eq "$c: …that version can be submitted again" "$SETUP $([ "$ID" = "$cancelled" ] || echo another)" 'ready another'
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1); rc=$?
  has "$c: …and once only" "$rc $(flat "$out")" "^0 EXISTS dispatch=$ID"

  project "$manager" plain enforce
  submitted
  answers 'REVIEW pass n=0'
  out=$(PATH="$TMP/noend:$PATH" wait_for "$ID" 2>&1)
  out=$(kernel agent cancel "$(py 'last("agent.dispatch")["dispatch"]["work"]')" 2>&1)
  SETUP=$(py '[e["plan"]["verdict"] for e in of("plan.review")], [e["agent"]["reason"] for e in of("agent.end")]')
  [ "$SETUP" != "(['pass'], ['cancelled'])" ] || SETUP=ready
  blocked "$c: a cancelled review opens nothing, though its pass was on record"

  project "$manager" plain off
  close_round r-1 r-2
  printf '["%s"]' "$manager" > "$STANDIN/no_account"
  printf 'ROTATION_QUOTA_CMD=false\n' >> "$CONF"
  submitted
  eq "$c: no account: the other family reviews it, and every event of both tries is outside the round" \
    "$SETUP, $(py '([e["dispatch"]["family"] for e in of("agent.dispatch")], [len(of(k)) for k in ("dispatch.quota", "agent.end", "agent.start")],
      {e["rotationId"] for e in events if e["kind"] in ("agent.dispatch", "dispatch.quota", "agent.end", "agent.start")})')" \
    "ready, (['$manager', '$other'], [1, 1, 1], {None})"

  # ── usage ─────────────────────────────────────────────────────────────
  project "$manager" plain off
  codes=""
  for args in '--step s1 --try 1' '--work w' '--rev 2'; do
    # shellcheck disable=SC2086
    launch reviewer-plan --plan "$PLAN" --task-file "$TASK" $args >/dev/null 2>&1; codes="$codes$? "
  done
  launch designer --plan "$PLAN" --task-file "$TASK" >/dev/null 2>&1; codes="$codes$? "
  launch reviewer-plan --plan "$REPO/none.md" --task-file "$TASK" >/dev/null 2>&1; codes="$codes$?"
  eq "$c: --plan is reviewer-plan's, without --step, --work or --rev, and names a file" "$codes $(py 'len(of("agent.dispatch"))')" '2 2 2 2 2 0'

  # ── which review a round opens on ─────────────────────────────────────
  project "$manager" bundles enforce
  bundle b1
  reviewed --bundle b1
  mine=$ID
  bind b1
  opens ex
  SETUP="$SETUP $GOT"
  cp "$PLAN" "${PLAN%/*}/r2.plan.md"
  PLAN="${PLAN%/*}/r2.plan.md"
  next=$SETUP
  reviewed --bundle b1
  eq "$c: fixture: r2's review beside the running r1" "$next, $SETUP" "ready opened silent $mine, ready"
  kernel agent end ex >/dev/null 2>&1
  ID=$mine
  passes "$c: a second executor goes on the round's own review, the next round's is left alone" ex2

  project "$manager" bundles enforce
  bundle b1
  first=$PLAN
  PLAN="${PLAN%/*}/r2.plan.md"
  cp "$first" "$PLAN"
  reviewed --bundle b1
  bind b1
  blocked "$c: r2's review does not open r1"

  project "$manager" bundles enforce
  bundle b1
  reviewed --bundle b1
  manage round bind --none close-only 'Deliver what is there'
  blocked "$c: a bundle's review does not open a round outside every bundle"
  PLAN="$REPO/.claude/plan.md"
  reviewed
  passes "$c: …one submitted without a bundle does" ex2

  project "$manager" bundles enforce
  bundle b1
  PLAN="$REPO/.claude/plan.md"
  reviewed --bundle b1
  bind b1
  blocked "$c: a file outside the bundle does not open its round"

  for layout in plain bundles; do
    project "$manager" "$layout" enforce
    if [ "$layout" = plain ]; then reviewed; else bundle b1; reviewed --bundle b1; bind b1; fi
    opens ex
    SETUP="$SETUP $GOT"
    kernel agent end ex >/dev/null 2>&1
    echo '- progress: half of it' >> "$PLAN"
    opens ex2
    eq "$c, $layout: progress written into the plan does not stop the round's second executor: a warning, and the sha256 of then" \
      "$SETUP, $GOT, $(py '[e.get("planSha256") for e in of("rotation.start")]')" \
      "ready opened silent $ID, opened warned $ID, [None, '$(sha "$PLAN")']"
    [ "$layout" = plain ] || continue
    kernel agent end ex2 >/dev/null 2>&1
    close_round "$(current)" r-2
    SETUP=ready
    blocked "$c: …the next round needs its own review" ex3
  done

  # ── what a refusal leaves ─────────────────────────────────────────────
  project "$manager" plain enforce
  before=$(cd "$REPO/.claude" && find . -type f ! -name events.jsonl | sort)
  opens ex
  after=$(cd "$REPO/.claude" && find . -type f ! -name events.jsonl | sort)
  [ "$before" = "$after" ] && kept=same || kept=$(diff <(echo "$before") <(echo "$after"))
  eq "$c: a refused cold start leaves no round id and no manager marker" "$GOT, $kept" 'refused warned None, same'
  reviewed
  opens ex2
  echo changed >> "$PLAN"
  out=$(run bash -c '. "$1/lib.sh"; autorun_record_event agent.start "$2"' "$BIN/x.sh" "$BIN" \
    'agent=raw:{"name":"ex2","id":"id-ex2","role":"rotation","model":"m","reopened":"trigger.result FAIL"}' 2>&1); rc=$?
  eq "$c: an executor registered again after a blocked close is not checked" "$SETUP, $rc$out $(py '[e["agent"].get("reopened") is not None for e in of("agent.start")][-1]')" 'ready, 0 True'
done

echo
echo "plan_submit_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
