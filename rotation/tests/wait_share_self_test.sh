#!/usr/bin/env bash
# What the waits of one machine cost marspot together. marspot-peer is the stand-in of fixtures/, first on PATH, which
# logs every call; the cases run with a Claude and a Codex manager.
#
#   list    eleven waits ask for the helper list no more often than one; a refusal is shared as well; a helper that is
#           not in the shared list yet is not taken for gone; without a place to share, each asks for itself
#   refusal a refusal or a timeout another wait got does not end a wait: one that marspot answers again goes on, and
#           one that marspot never answers ends
#   apart   waits that reach different marspots share nothing
#   pace    a helper that has run long is asked after less often, and its end is seen within 30 s
#   second  a second wait for a dispatch says so, asks nothing, takes the result, and takes over from a first that died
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
within_of() { if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then echo yes; else echo "no: $1"; fi; }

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
