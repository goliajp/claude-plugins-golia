#!/usr/bin/env bash
# The plan review made before a round opens: `hardev agent launch reviewer-plan --plan FILE [--bundle B]` records it as
# plan.review outside any round, and ROTATION_PLAN_REVIEW=observe|enforce looks for it when an executor registers.
# marspot-peer is the stand-in of fixtures/, first on PATH. Every case runs with a Claude and with a Codex manager.
#
#   guard    enforce refuses the executor, observe registers it with a warning: no finished review, a plan changed since,
#            a bundle of the same name in another lane, reviews that were no plan review, a review with no end on record,
#            a review an earlier round has used
#   pass     a valid review opens its round, and the round's next executor too; the newest review being of another bundle
#            takes nothing away
#   record   the events of such a dispatch carry no round, on a cold start, between rounds and with a round open by the
#            time it is collected; an interrupted wait records one plan.review; nobody writes one by hand; one file has
#            one path however it was named; --task-file stays required; only rotation.conf sets ROTATION_PLAN_REVIEW
#   submit   only the lane's manager session submits a plan; the same version submitted again is EXISTS
#
# usage: plan_review_self_test.sh [claude | codex]    only the cases of that manager
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/plan_review_lib.sh"

for manager in ${1:-claude codex}; do
  # ── what opens no round ───────────────────────────────────────────────
  for mode in enforce observe; do
    c="$manager manager, $mode"
    project "$manager" plain "$mode"
    submitted
    blocked "$c: a review still running, no round yet"
    if [ "$mode" = enforce ]; then
      answers 'REVIEW pass n=0'
      collected
      passes "$c: …collected, it opens the first round" ex2
    fi

    project "$manager" plain "$mode"
    reviewed
    first=$(work)
    echo 'Make y appear too.' >> "$PLAN"
    blocked "$c: the plan changed after its review"
    if [ "$mode" = enforce ]; then
      reviewed
      passes "$c: …the review of the new version opens it" ex2
      now=$(work)
      [ "$first" = "$now" ] || now="$now differs"
      has "$c: …as another piece of work" "$now" "^[^ ]+\.plan\.plan(\.md)?\.$(sha "$PLAN" | cut -c1-8) 1 differs$"
    fi

    project "$manager" bundles "$mode"
    bundle b1
    reviewed --bundle b1
    enter two
    bundle b1
    manage manager start
    bind b1
    blocked "$c: the review is of another lane's b1"

    project "$manager" plain "$mode"
    close_round r-1 r-2
    started reviewer-plan --task-file "$TASK" --bundle b1
    answers 'REVIEW pass n=0'
    collected
    SETUP="$rc"
    started reviewer-plan --step s1 --try 1 --task-file "$TASK"
    answers 'REVIEW pass n=0'
    collected
    SETUP="$SETUP $rc $(py 'len(of("design.review")), len(of("plan.review"))')"
    [ "$SETUP" != '0 0 (1, 0)' ] || SETUP=ready
    blocked "$c: a consultation and a step's review passed, the plan has none"

    project "$manager" plain "$mode"
    submitted
    answers 'REVIEW pass n=0'
    [ "$SETUP" != ready ] || {
      out=$(PATH="$TMP/noend:$PATH" wait_for "$ID" 2>&1); rc=$?
      SETUP="$rc $(py 'len(of("plan.review")), len(of("agent.end"))')"
      [ "$SETUP" != '6 (1, 0)' ] || SETUP=ready
    }
    blocked "$c: the review has no end on record"
    if [ "$mode" = enforce ]; then
      collected
      eq "$c: …the same wait again ends it, with one plan.review" \
        "$SETUP, $rc $(py 'len(of("plan.review")), len(checks), [e["agent"]["status"] for e in of("agent.end")]')" "ready, 0 (1, 1, ['ok'])"
      passes "$c: …and it opens the round" ex2
    fi

    project "$manager" plain "$mode"
    reviewed
    opens ex
    [ "$SETUP, $GOT" != "ready, opened silent $ID" ] || SETUP=used
    close_round "$(current)" r-2
    [ "$SETUP" != used ] && SETUP="not used before ($SETUP, $GOT)" || SETUP=ready
    blocked "$c: an earlier round has used the review" ex2
  done

  # ── what opens one ────────────────────────────────────────────────────
  c="$manager manager"
  project "$manager" bundles enforce
  bundle b1
  reviewed --bundle b1
  session=s1
  [ "$manager" = claude ] || session="codex:$THREAD"
  eq "$c: what plan.review says" \
    "$SETUP, $(py '[(last("plan.review").get("plan") or {}).get(k) for k in ("lane", "bundle", "path", "sha256", "verdict", "reviewer", "dispatch")] + [last("plan.review").get("managerSession")]')" \
    "ready, ['main', 'b1', '${PLAN#"$REPO"/}', '$(sha "$PLAN")', 'pass', 'marspot-1701', '$ID', '$session']"
  bind b1
  passes "$c: the review of the bound bundle opens its round"
  kernel agent end ex >/dev/null 2>&1
  passes "$c: the round's second executor registers on the same review" ex2
  eq "$c: …in the same round" "$SETUP, $(py 'len({e["rotationId"] for e in of("rotation.start")}), len(of("rotation.start"))')" 'ready, (1, 2)'

  project "$manager" bundles enforce
  bundle a
  reviewed --bundle a
  mine=$ID
  kept=$SETUP
  bundle b
  reviewed --bundle b
  [ "$kept" = ready ] || SETUP=$kept
  bind a
  ID=$mine
  passes "$c: the newest review is bundle b's, the round is bound to a"

  # ── how it is recorded ────────────────────────────────────────────────
  project "$manager" plain off
  reviewed
  outside "$c: on a cold start none of its events names a round"
  project "$manager" plain off
  close_round r-1 r-2
  reviewed
  outside "$c: nor between two rounds"
  project "$manager" plain off
  submitted
  opens ex
  answers 'REVIEW pass n=0'
  collected
  outside "$c: nor when a round has opened before it is collected, and no late end"

  project "$manager" plain off
  before=$(wc -l < "$EV")
  out=$(event plan.review plan.path="$PLAN" plan.verdict=pass 2>&1); rc=$?
  eq "$c: a handwritten plan.review is refused" "$rc $(($(wc -l < "$EV") - before))" '2 0'

  project "$manager" plain off
  ln -s .claude/plan.md "$REPO/link.md"
  for PLAN in "$REPO/.claude/plan.md" .claude/plan.md .claude/../.claude/plan.md link.md "$TMP/outside.md"; do
    [ "$PLAN" != "$TMP/outside.md" ] || echo 'Make x appear.' > "$PLAN"
    reviewed
  done
  rm "$REPO/link.md"
  eq "$c: the path is relative to the project, however the file was named, and absolute outside it" \
    "$SETUP, $(py '[e["plan"].get("path") for e in of("plan.review")]')" \
    "ready, ['.claude/plan.md', '.claude/plan.md', '.claude/plan.md', '.claude/plan.md', '$TMP/outside.md']"

  project "$manager" plain off
  submitted
  before=$(wc -l < "$EV")
  out=$(launch reviewer-plan --plan "$PLAN" 2>&1); rc=$?
  has "$c: --plan without --task-file is a usage error" \
    "$SETUP, $rc $(($(wc -l < "$EV") - before)) $(flat "$out")" '^ready, 2 0 .*required: --task-file'

  project "$manager" plain enforce
  opens ex
  SETUP=$GOT
  sed -i.bak '/PLAN_REVIEW/d' "$CONF"
  export ROTATION_PLAN_REVIEW=enforce
  opens ex2
  unset ROTATION_PLAN_REVIEW
  eq "$c: enforce in rotation.conf refuses, in the environment it does nothing" "$SETUP, $GOT" \
    'refused warned None, opened silent None'

  # ── who submits it, and how often ─────────────────────────────────────
  project "$manager" plain off
  before=$(wc -l < "$EV")
  submit_as() { out=$(run env -u CODEX_THREAD_ID -u CLAUDE_CODE_SESSION_ID "$@" "$BIN/hardev" agent launch reviewer-plan --plan "$PLAN" \
    --task-file "$TASK" 2>&1); codes="$codes$? "; }
  codes=""
  submit_as CLAUDE_CODE_SESSION_ID=s2                       # another session, of either family
  submit_as CODEX_THREAD_ID=01a28265-f4b9-71f0-b09b-000000000002
  if [ "$manager" = claude ]; then me=CLAUDE_CODE_SESSION_ID=s1; else me=CODEX_THREAD_ID=$THREAD; fi
  submit_as "$me" CLAUDE_CODE_AGENT_ID=a1                   # an agent of the manager session
  refused="$codes$(($(wc -l < "$EV") - before))"
  submitted
  eq "$c: only the manager session submits a plan" "$refused, $SETUP" '3 3 3 0, ready'

  first=$ID
  before=$(wc -l < "$EV")
  echo 'Review the plan at plan.md once more.' > "$TMP/task2.md"
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TASK" 2>&1); rc=$?
  again="$rc $(printf '%s\n' "$out" | sed -n '1s/^\(EXISTS dispatch=[^ ]*\).*/\1/p')"
  out=$(launch reviewer-plan --plan "$PLAN" --task-file "$TMP/task2.md" 2>&1); rc=$?
  eq "$c: the same version of a plan submitted again is EXISTS" \
    "$again, $rc $(printf '%s\n' "$out" | sed -n '1s/^\(EXISTS dispatch=[^ ]*\).*/\1/p'), $(($(wc -l < "$EV") - before)) $(wc -l < "$STANDIN/launched" | tr -d ' ')" \
    "0 EXISTS dispatch=$first, 0 EXISTS dispatch=$first, 0 1"
done

echo
echo "plan_review_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
