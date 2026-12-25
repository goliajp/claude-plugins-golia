#!/usr/bin/env bash
# When `hardev agent wait` ends without its helper having told it to. marspot-peer is the stand-in of fixtures/, first on
# PATH; every case runs with a Claude and a Codex manager.
#
#   recorded  the end is on record while marspot goes on listing the helper as running
#   caller    the process that started the wait is killed: with the helper at work the wait leaves, its budget
#             extended, and the next wait records the verdict; with the helper finished the wait records it itself
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
. "$HERE/fixtures/wait_lib.sh"
verdicts() { py '[(d["design"]["verdict"], d["design"]["points"]) for d in of("design.review")]'; }

for M in ${MANAGERS:-claude codex}; do
# ── recorded ────────────────────────────────────────────────────────────
# two waits for one helper; the first to see it finished records the end, and marspot does not close the helper
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo '[1701]' > "$STANDIN/stuck"
called one 0.2; called two 0.2
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
until_true 10 'ends_of "$ID" | grep -q ok'
standin patch 1701 '{"state":"running"}'
eq "$M: the end on record, the helper still listed as running: both waits end" "$(over one) $(over two)" 'yes yes'
eq "$M: …each with the result" "$(cat "$TMP/one.out" "$TMP/two.out" | grep -c "^COLLECTED dispatch=$ID .*status=ok result=/")" 2
eq "$M: …one end and one verdict" "$(ends_of "$ID") $(verdicts)" "[('ok', None)] [('pass', 0)]"

# ── caller ──────────────────────────────────────────────────────────────
for who in parent session; do
  fresh "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  called one 1
  : > "$STANDIN/calls"
  drop one "$who"
  eq "$M: the $who killed, the helper at work: the wait ends within an interval" "$(over one 4)" yes
  eq "$M: …nothing recorded, the helper's budget at marspot's limit" \
    "$(ends_of "$ID") $(helpers | python3 -c 'import json,sys; r=json.load(sys.stdin)[0]; print(r["budget_left_s"] + r["running_s"])')" '[] 21600'
  has "$M: …recover names the command that collects it" "$(run bash "$BIN/recover.sh" --no-probe 2>&1)" "hardev agent wait $ID$"
  echo 'REVIEW changes n=2' > "$STANDIN/1701/result.md"
  standin patch 1701 '{"state":"stopped"}'
  collected
  eq "$M: …and the next wait records the verdict" "$rc $(ends_of "$ID") $(verdicts)" "0 [('ok', None)] [('fail', 2)]"

  fresh "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  called one 2
  echo 'REVIEW changes n=3' > "$STANDIN/1701/result.md"
  standin patch 1701 '{"state":"stopped"}'
  drop one "$who"
  eq "$M: the $who killed after the helper finished: the wait ends" "$(over one 6)" yes
  eq "$M: …and has recorded the verdict itself, once" "$(ends_of "$ID") $(verdicts)" "[('ok', None)] [('fail', 3)]"
done

fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
touch "$STANDIN/refuse_extend"
called one 0.5
drop one parent
eq "$M: a budget that cannot be extended: the wait stays with the helper" "$(over one 2)" no
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
eq "$M: …and records its verdict" "$(over one 5) $(verdicts)" "yes [('pass', 0)]"
done

echo
echo "wait_ends_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
