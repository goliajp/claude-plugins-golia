#!/usr/bin/env bash
# When `hardev agent wait` ends without its helper having told it to. marspot-peer is the stand-in of fixtures/, first on
# PATH; every case runs with a Claude and a Codex manager.
#
#   recorded  the end is on record while marspot goes on listing the helper as running
#   caller    the process that started the wait is killed: with the helper at work the wait leaves, its budget
#             extended, and the next wait records the verdict; with the helper finished the wait records it itself.
#             Where ps cannot be run, the parent alone is watched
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
# two waits for one helper; the first sees it finished and records the end, marspot does not close the helper, and by the
# next look of the second lists it as running again
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo '[1701]' > "$STANDIN/stuck"
called one 0.2; called two 3
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
until_true 10 'ends_of "$ID" | grep -q ok'
standin patch 1701 '{"state":"running"}'
eq "$M: the end on record, the helper still listed as running: both waits end" "$(over one) $(over two)" 'yes yes'
eq "$M: …each with the result" "$(cat "$TMP/one.out" "$TMP/two.out" | grep -c "^COLLECTED dispatch=$ID .*status=ok result=/")" 2
eq "$M: …one end and one verdict" "$(ends_of "$ID") $(verdicts)" "[('ok', None)] [('pass', 0)]"

# the first wait closes the helper before the second looks again, and marspot lists it as closed from then on
fresh "$M"
touch "$STANDIN/keeps_closed"
started designer --task-file "$TASK"
called one 0.2; called two 3
echo 'the design' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
eq "$M: a design collected by one wait and its helper closed: the other wait ends too" \
  "$(over one) $(over two) $(cat "$TMP/one.out" "$TMP/two.out" | grep -c "^COLLECTED dispatch=$ID .*status=ok")" 'yes yes 2'

# the same for the wait that asks marspot itself: the end is written past it
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
called one 0.5
python3 - "$EV" "$ID" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"id": "past", "ts": 1, "at": "x", "kind": "agent.end", "rotationId": "r-1", "hook": {"event": "HelperStop"},
                        "dispatch": {"id": sys.argv[2]}, "agent": {"id": "marspot-1701", "status": "abandoned", "reason": "cancelled"}}) + "\n")
PY
eq "$M: a dispatch cancelled while its helper stays listed as running: its only wait ends" "$(over one)" yes
eq "$M: …says so, and leaves the one end" "$(grep -c "status=abandoned .*reason=cancelled" "$TMP/one.out") $(ends_of "$ID")" "1 [('abandoned', 'cancelled')]"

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

# ps is missing, or there and refused, as a sandbox has it
mkdir -p "$TMP/refused"; : > "$TMP/refused/ps"
for at in missing refused; do
  eq "ps $at: the caller is the parent alone, and it is there" "$(PATH="$TMP/$at" PYTHONPATH="$BIN" "$(command -v python3)" -B -c '
import os
from wait_ends import Caller
c = Caller()
print(c.pids == [os.getppid()], c.gone())' 2>&1 | tail -1)" 'True False'
done

echo
echo "wait_ends_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
