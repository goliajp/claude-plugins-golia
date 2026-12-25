#!/usr/bin/env bash
# What the waits of one machine cost marspot together. marspot-peer is the stand-in of fixtures/, first on PATH, which
# logs every call; the cases run with a Claude and a Codex manager.
#
#   list    eleven waits ask for the helper list no more often than one; a refusal is shared as well; a helper that is
#           not in the shared list yet is not taken for gone; without a place to share, each asks for itself
#   refusal a refusal or a timeout another wait got does not end a wait: one that marspot answers again goes on, and
#           one that marspot never answers ends
#   stale   an answer another wait got may be older than what the helper did since: it ends no wait and changes nothing
#   apart   waits that reach different marspots share nothing
#   pace    a helper that has run long is asked after less often, and its end is seen within 30 s
#   second  a second wait for a dispatch says so, asks nothing, takes the result, and takes over from a first that died or
#           is suspended
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
. "$HERE/fixtures/wait_lib.sh"
looks() { grep -c '^helper list' "$STANDIN/calls"; }
# the helper lists asked for in the next $1 seconds
asked_in() { : > "$STANDIN/calls"; sleep "$1"; looks; }
one_more() { started reviewer-plan --task-file "$TASK"; }
verdicts() { py '[(d["design"]["verdict"], d["design"]["points"]) for d in of("design.review")]'; }
budget_left() { helpers | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["budget_left_s"])'; }
prompt_screen() { printf 'Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel\n'; }
# another wait asked just now, and the only helper had these fields then; `null`: it was not in the list
planted() {
  PYTHONPATH="$BIN" ROTATION_MARSPOT_PEER="$TMP/path/marspot-peer" python3 -B - "$STANDIN/helpers.json" "$1" <<'PY'
import json, os, sys, time
from wait_share import SharedList
with open(sys.argv[1]) as f:
    rows = json.load(f)
then = json.loads(sys.argv[2])
rows = [] if then is None else [{**rows[0], **then}]
shared = SharedList()
with shared.locked():
    shared.write({"rows": rows, "at": time.time()})
PY
}
within_of() { if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then echo yes; else echo "no: $1"; fi; }

# a copy of the kernel that gives up on a helper stopped without a result at the first look; IMPATIENT is its bin
impatient_kernel() {
  IMPATIENT="$TMP/impatient/bin"
  [ ! -d "$IMPATIENT" ] || return 0
  mkdir -p "$TMP/impatient"
  cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$TMP/impatient/"
  sed 's/^PATIENCE = 20$/PATIENCE = 1/' "$BIN/wait_poll.py" > "$IMPATIENT/wait_poll.py"
  grep -q '^PATIENCE = 1$' "$IMPATIENT/wait_poll.py" || exit 1
}

for M in ${MANAGERS:-claude codex}; do
# ── list ────────────────────────────────────────────────────────────────
fresh "$M"
ids=()
for i in 1 2 3 4 5 6 7 8 9 10 11; do one_more; ids+=("$ID"); done
called w1 1 "${ids[0]}"
alone=$(asked_in 6)
eq "$M: one wait asks once an interval" "$(within_of "$alone" 4 7)" yes
for i in 2 3 4 5 6 7 8 9 10 11; do called "w$i" 1 "${ids[$((i - 1))]}"; done
together=$(asked_in 6)
eq "$M: eleven waits ask no more often than one ($alone alone, $together together)" "$(within_of "$together" 4 7)" yes
touch "$STANDIN/down"
eq "$M: …nor while marspot does not answer" "$(within_of "$(asked_in 4)" 2 5)" yes
rm -f "${STANDIN:?}/down"
for i in 1 2 3 4 5 6 7 8 9 10 11; do echo "REVIEW pass n=0" > "$STANDIN/$((1700 + i))/result.md"; standin patch "$((1700 + i))" '{"state":"stopped"}'; done
got=0
for i in 1 2 3 4 5 6 7 8 9 10 11; do
  [ "$(over "w$i" 10)" = yes ] && grep -q "^COLLECTED dispatch=${ids[$((i - 1))]} .*status=ok" "$TMP/w$i.out" && got=$((got + 1))
done
eq "$M: each of the eleven collects its own result" "$got $(py 'len(of("agent.end"))')" '11 11'

fresh "$M"
one_more; first=$ID
called one 5
one_more
called two 5
eq "$M: a helper started since the shared list was asked for is waited for" "$(over two 1) $(ends_of "$ID") $(ends_of "$first")" 'no [] []'
put_down

fresh "$M"
one_more
mkdir -p "$HOME/.local/state/rotation-kernel"
rm -rf "${HOME:?}/.local/state/rotation-kernel/waits"
echo 'no directory' > "$HOME/.local/state/rotation-kernel/waits"
finish 1701
collected
eq "$M: nowhere to share the list: the wait asks for itself" "$rc $(ends_of "$ID")" "0 [('ok', None)]"
rm -f "${HOME:?}/.local/state/rotation-kernel/waits"

# ── refusal ─────────────────────────────────────────────────────────────
# the interval of a helper that has run for an hour is longer than --interval: a refusal may be counted once only, or a
# short absence uses up the patience of a long one
fresh "$M"
one_more
standin patch 1701 '{"running_s":3600}'
called one 1
: > "$STANDIN/calls"; touch "$STANDIN/down"
eq "$M: marspot refuses three times: the wait stays" "$(until_true 15 '[ "$(looks)" -ge 3 ]' && over one 1)" no
rm -f "${STANDIN:?}/down"
finish 1701
eq "$M: …and collects once marspot is back" "$(over one 9) $(ends_of "$ID")" "yes [('ok', None)]"

fresh "$M"
quick_kernel
kernel=$BIN; BIN=$QUICK
ids=()
for i in 1 2 3 4 5 6; do one_more; ids+=("$ID"); done
for i in 1 2 3 4 5 6; do called "w$i" 4 "${ids[$((i - 1))]}"; done
: > "$STANDIN/calls"; touch "$STANDIN/hang"
until_true 10 '[ "$(looks)" -ge 1 ]'; sleep 0.2
rm -f "${STANDIN:?}/hang"
until_true 3 '[ "$(looks)" -ge 2 ]'; sleep 0.5
eq "$M: a list that timed out: the other five waits ask at once, together one time" "$(looks)" 2
sleep 6; ended=0
for i in 1 2 3 4 5 6; do [ "$(over "w$i" 0)" = no ] || ended=$((ended + 1)); done
eq "$M: …only the wait that had asked ends" "$ended" 1
for i in 1 2 3 4 5 6; do finish "$((1700 + i))"; done
got=0
for i in 1 2 3 4 5 6; do [ "$(over "w$i" 10)" = yes ] && grep -q '^COLLECTED .*status=ok' "$TMP/w$i.out" && got=$((got + 1)); done
eq "$M: …and the others collect" "$got" 5
BIN=$kernel

fresh "$M"
one_more; first=$ID; one_more
called one 0.2 "$first"; called two 0.2
touch "$STANDIN/down"
eq "$M: marspot never answers again: both waits end, nothing recorded" \
  "$(over one 20) $(over two 20) $(cat "$TMP/one.out" "$TMP/two.out" | grep -c 'marspot does not answer') $(ends_of "$first")" 'yes yes 2 []'

# ── stale ───────────────────────────────────────────────────────────────
# the helper stopped at a question with a draft written; the wait says so and ends; answered, the helper goes on; the next
# wait finds the list the first one left
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
prompt_screen > "$STANDIN/1701/screen"
standin patch 1701 '{"state":"stopped"}'
eq "$M: a question on the screen: the wait says so" "$(run "$BIN/hardev" agent wait "$ID" 2>&1 | grep -c '^PROMPT')" 1
echo 'working' > "$STANDIN/1701/screen"
standin patch 1701 '{"state":"running"}'
called again 15
eq "$M: …answered, the helper at work again on a draft: the next wait stays" "$(over again 1) $(ends_of "$ID") $(helpers | grep -c 1701)" 'no [] 1'
put_down
echo 'REVIEW changes n=3' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
called again 1
eq "$M: …and the final result is the one recorded" "$(over again 6) $(verdicts)" "yes [('fail', 3)]"

# the helper stopped for its own background command, a wait with a shorter interval asked, and the helper goes on
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"; first=$ID
one_more; other=$ID; ID=$first
standin patch 1701 '{"state":"stopped","running_s":3600}'
called other 6 "$other"; called again 3 "$first"
: > "$STANDIN/calls"; until_true 15 '[ "$(looks)" -ge 1 ]'; sleep 0.5
standin patch 1701 '{"state":"running"}'
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
eq "$M: a helper that went on after the shared list was asked for: its draft is not collected" \
  "$(over again 12) $(ends_of "$first") $(helpers | grep -c 1701)" 'no [] 1'
echo 'REVIEW changes n=3' > "$STANDIN/1701/result.md"
standin patch 1701 '{"state":"stopped"}'
eq "$M: …and its final result is" "$(over again 20) $(verdicts)" "yes [('fail', 3)]"
put_down

# every other way out of a wait, and its one change to a running helper, met with a list that is no longer true
impatient_kernel
for then in 'stopped, no result|{"state":"stopped"}' 'closed|{"state":"closed","result_path":null}' 'not there|null' \
  'little budget left|{"budget_left_s":300}'; do
  fresh "$M"
  one_more
  left=$(budget_left)
  planted "${then#*|}"
  BIN=$IMPATIENT called one 15
  eq "$M: in another wait's list the helper was: ${then%%|*}. The wait asks itself, stays and changes nothing" \
    "$(over one 1) $(looks) $(ends_of "$ID") $(($(budget_left) - left))" 'no 1 [] 0'
  put_down  # its next look would count for the next case
done

fresh "$M"
one_more
prompt_screen > "$STANDIN/1701/screen"
planted '{"state":"stopped"}'
called one 15
eq "$M: …stopped, a question still on its screen: the wait stays" "$(over one 1) $(looks)" 'no 1'
put_down

fresh "$M"
one_more
called one 8
finish 1701
sleep 2; planted '{"state":"running"}'
drop one session
eq "$M: the caller gone, the helper finished after the shared list: collected, not left behind" "$(over one 12) $(ends_of "$ID")" "yes [('ok', None)]"

# a wait that another one with a shorter interval keeps in answers never has to ask because its own is old
fresh "$M"
one_more; first=$ID; one_more
called other 1; called one 4 "$first"
standin patch 1701 '{"budget_left_s":300}'
eq "$M: a wait that only reads another's list extends its helper's budget all the same" "$(until_true 12 '[ "$(budget_left)" -gt 300 ]' && budget_left) $(over one 0)" '2100 no'
drop one session
eq "$M: …and leaves when its caller is gone" "$(over one 12) $(ends_of "$first")" 'yes []'
has "$M: …with the budget at marspot's limit" "$(budget_left)" '^21[0-9]{3}$'
put_down

# ── apart ───────────────────────────────────────────────────────────────
# another marspot has a closed helper of the same id, and a wait there asked just now
for by in MARSPOT_CONTROL MARSPOT_STATE_DIR; do
  fresh "$M"
  one_more
  rm -rf "${TMP:?}/other"; mkdir -p "$TMP/other"
  helpers | python3 -c 'import json,sys
rows = json.load(sys.stdin); rows[0].update(state="closed", result_path=None, result_sha=None); print(json.dumps(rows))' > "$TMP/other/helpers.json"
  eq "$M: $by: the other marspot has closed its helper of that id" "$(env "$by=$TMP/other" STANDIN="$TMP/other" PYTHONPATH="$BIN" \
    ROTATION_MARSPOT_PEER="$TMP/path/marspot-peer" python3 -B -c 'from wait_share import SharedList
print([len(rows) for rows in SharedList().look(15)])')" '[0, 1]'
  called one 8
  eq "$M: …and this one's is waited for" "$(over one 1) $(ends_of "$ID")" 'no []'
  finish 1701
  eq "$M: …and collected" "$(over one 14) $(ends_of "$ID")" "yes [('ok', None)]"
done

# ── pace ────────────────────────────────────────────────────────────────
eq "$M: 15 s at first, never more than 25 whatever was asked for, nothing guessed" "$(PYTHONPATH="$BIN" python3 -B -c '
from wait_share import pace
print([round(pace(i, {"running_s": r})) for i, r in ((15, 0), (15, 600), (15, 1800), (15, 20000), (60, 20000), (15, None))], round(pace(15, None)))')" \
  '[15, 20, 25, 25, 25, 15] 15'
fresh "$M"
one_more
standin patch 1701 '{"running_s":14400}'
called one 0.5
eq "$M: a helper that has run for four hours is asked after less often" "$(within_of "$(asked_in 9)" 1 3)" yes
finish 1701
eq "$M: …and collected" "$(over one 6) $(ends_of "$ID")" "yes [('ok', None)]"

# ── second ──────────────────────────────────────────────────────────────
fresh "$M"
one_more
called one 20
called two 0.2
eq "$M: a second wait asks marspot nothing" "$(asked_in 2)" 0
has "$M: …and says whose wait it follows" "$(cat "$TMP/two.out")" "^agent wait: pid $(cut -d' ' -f1 "$TMP/one.pids") already waits for $ID"
kill "$(cut -d' ' -f1 "$TMP/one.pids")"
finish 1701
eq "$M: the first one killed: the second takes over and collects" "$(over two 8) $(ends_of "$ID") $(grep -c '^COLLECTED' "$TMP/two.out")" "yes [('ok', None)] 1"

# suspended between two looks, not while it asks
fresh "$M"
one_more
called one 6
called two 1
: > "$STANDIN/calls"; until_true 15 '[ "$(looks)" -ge 1 ]'; sleep 1
kill -STOP "$(cut -d' ' -f1 "$TMP/one.pids")"
finish 1701
eq "$M: the first one suspended: the second asks after two intervals and collects" "$(over two 20) $(ends_of "$ID") $(grep -c '^COLLECTED' "$TMP/two.out")" "yes [('ok', None)] 1"
has "$M: …and says why it asks" "$(cat "$TMP/two.out")" 'has not looked after .* for two intervals'
kill -CONT "$(cut -d' ' -f1 "$TMP/one.pids")"
eq "$M: …the first, resumed, ends with the same result, one end on record" "$(over one 10) $(grep -c '^COLLECTED .*status=ok' "$TMP/one.out") $(ends_of "$ID")" "yes 1 [('ok', None)]"

fresh "$M"
one_more
called one 1
called two 1
finish 1701
eq "$M: both end with the result" "$(over one 8) $(over two 8) $(cat "$TMP/one.out" "$TMP/two.out" | grep -c "^COLLECTED dispatch=$ID .*status=ok result=/")" 'yes yes 2'
eq "$M: …one end on record, no seat left behind" "$(ends_of "$ID") $(find "$STATE/results" -name '*.wait' | wc -l | tr -d ' ')" "[('ok', None)] 0"
done

echo
echo "wait_share_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
