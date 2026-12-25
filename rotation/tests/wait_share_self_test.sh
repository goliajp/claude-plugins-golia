#!/usr/bin/env bash
# What the waits of one machine cost marspot together. marspot-peer is the stand-in of fixtures/, first on PATH, which
# logs every call; the cases run with a Claude and a Codex manager.
#
#   list    eleven waits ask for the helper list no more often than one; a refusal is shared as well; a helper that is
#           not in the shared list yet is not taken for gone; without a place to share, each asks for itself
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

# ── pace ────────────────────────────────────────────────────────────────
eq "$M: 15 s at first, never more than 25, nothing below what was asked for, nothing guessed" "$(PYTHONPATH="$BIN" python3 -B -c '
from wait_share import pace
print([round(pace(i, {"running_s": r})) for i, r in ((15, 0), (15, 600), (15, 1800), (15, 20000), (60, 20000), (15, None))], pace(15, None))')" \
  '[15, 20, 25, 25, 60, 15] 15'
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
