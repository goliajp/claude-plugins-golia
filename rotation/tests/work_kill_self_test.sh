#!/usr/bin/env bash
# One piece of work when a launch or cancel is killed (SIGKILL) at a chosen point, and when launch, cancel and wait
# run at once. marspot-peer is the stand-in of fixtures/, first on PATH; the kernel copy with pause points is made by
# pause_kernel. Every case runs with a Claude and with a Codex manager.
#
#   launch   killed after agent.dispatch; killed between the start and agent.start; cancelled meanwhile
#   stale    a higher rev killed before, after the stop of the lower rev's helper, and before its end; with a wait on it
#   cancel   cancel killed after the stop while a wait polls
#   races    two launches, a wait and a cancel at once, in eight orders
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
TASK2="$TMP/task2.md"
echo 'Review the plan at plan.md, second version.' > "$TASK2"
RP=repo.r-1.s1-reviewer-plan
pause_kernel "[
  ('helper_launch.py', '    if refused:\n        die(\"; \"', 'after_dispatch'),
  ('helper_launch.py', '    return (ident, register(', 'before_register'),
  ('work_lib.py', '        marspot(\"helper\", \"stop\", row[\"name\"], \"--json\")', 'before_stop'),
  ('work_lib.py', '    present, closed = map(by_id, helper_rows())', 'after_stop'),
  ('work_lib.py', '    if end_abandoned(event, reason,', 'before_end'),
]"
count() { helpers | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }

for M in claude codex; do
# ── launch ──────────────────────────────────────────────────────────────
fresh "$M"
pause_at after_dispatch launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
newest
eq "$M: killed after agent.dispatch: one open dispatch, nothing started" "$(py 'len(of("agent.dispatch"))') $(launched) $(ends_of "$ID")" '1 0 []'
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
has "$M: …launching again: EXISTS with its wait command" "$rc $(flat "$out")" "^0 EXISTS dispatch=$ID"
collected
eq "$M: …its wait within 120 s: exit 6, nothing ended" "$rc $(ends_of "$ID")" '6 []'
aged "$ID" 121
collected
eq "$M: …after 120 s: ended launch cut off, exit 4" "$rc $(ends_of "$ID")" "4 [('abandoned', 'launch cut off')]"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
eq "$M: …then a launch starts one helper" "$rc $(launched)" '0 1'

fresh "$M"
pause_at before_register launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
newest
eq "$M: killed between the start and agent.start: one helper, no start on record" "$(launched) $(starts_of "$ID")" '1 0'
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
has "$M: …launching again: EXISTS, nothing more started" "$rc $(launched) $(flat "$out")" "^0 1 EXISTS dispatch=$ID"
if [ "$M" = codex ]; then finish 1701 gpt-6.3-astra medium; else finish 1701; fi
collected
eq "$M: …wait adopts the helper and collects it: one start, one end ok, the result kept" \
  "$rc $(starts_of "$ID") $(ends_of "$ID") $(head -1 "$STATE/results/$ID.md" 2>/dev/null)" "0 1 [('ok', None)] REVIEW pass n=0"

fresh "$M"
pause_at before_register launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
newest
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: killed before agent.start, then cancel: the helper is found by its label and stopped" \
  "$rc $(count) $(ends_of "$ID")" "0 0 [('abandoned', 'cancelled')]"

fresh "$M"
echo 2 > "$STANDIN/slow_start"
rm -f "${TMP:?}/at.before_register"
(BIN=$PAUSE_KERNEL PAUSE_AT=before_register PAUSE_DIR=$TMP run "$PAUSE_KERNEL/hardev" agent launch reviewer-plan --step s1 \
  --try 1 --task-file "$TASK") > "$TMP/l1" 2>&1 &
job=$!
until grep -q '"kind":"agent.dispatch"' "$EV" 2>/dev/null; do sleep 0.1; done
newest
out=$(cancel "$RP" 2>&1); crc=$?
until [ -s "$TMP/at.before_register" ]; do sleep 0.1; done
kill -9 "$(cat "$TMP/at.before_register")"
wait "$job" 2>/dev/null
collected
eq "$M: cancelled while starting, the launch killed before it registers: wait stops the helper, exit 4" \
  "$crc $rc $(ends_of "$ID") $(count)" "0 4 [('abandoned', 'cancelled')] 0"

# ── stale ───────────────────────────────────────────────────────────────
for point in before_stop after_stop before_end; do
  fresh "$M"
  started designer --work repo.ask.1 --task-file "$TASK"
  old=$ID
  touch "$STANDIN/stop_removes"
  echo 'rev 1 draft' > "$STANDIN/1701/result.md"
  pause_at "$point" launch designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
  eq "$M: killed $point of the stale stop: no rev 2 dispatch, rev 1 not ended" "$(py 'len(of("agent.dispatch"))') $(ends_of "$old")" '1 []'
  started designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
  eq "$M: …rev 2 again ($point): rev 1 ended stale once, only rev 2 runs, rev 1's draft kept" \
    "$rc $(ends_of "$old") $(labels) $(cat "$STATE/results/$old.md" 2>/dev/null)" "0 [('abandoned', 'stale')] ['$ID'] rev 1 draft"
  out=$(bounded_wait "$old" 2>&1); rc=$?
  has "$M: …waiting for rev 1 ($point): exit 5 stale" "$rc $(head -1 <<<"$out")" '^5 .*stale'
done

fresh "$M"
started designer --work repo.ask.1 --task-file "$TASK"
old=$ID
touch "$STANDIN/stop_removes"
echo 'rev 1 draft' > "$STANDIN/1701/result.md"
bounded_wait "$old" > "$TMP/w1" 2>&1 &
w1=$!
sleep 1
pause_at after_stop launch designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
wait "$w1"; wrc=$?
eq "$M: rev 2's launch killed after it stopped rev 1 while a wait polls rev 1: the wait ends it stale, exit 5" \
  "$wrc $(ends_of "$old") $(cat "$STATE/results/$old.md" 2>/dev/null)" "5 [('abandoned', 'stale')] rev 1 draft"

# ── cancel ──────────────────────────────────────────────────────────────
fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
bounded_wait "$ID" > "$TMP/w1" 2>&1 &
w1=$!
sleep 1
pause_at after_stop cancel "$RP"
wait "$w1"; wrc=$?
eq "$M: cancel killed after the stop while a wait polls: the wait ends it cancelled, exit 4" \
  "$wrc $(head -1 "$TMP/w1" | grep -o 'reason=[a-z]*') $(ends_of "$ID")" "4 reason=cancelled [('abandoned', 'cancelled')]"
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
eq "$M: …and the cancelled rev is not launched again" "$rc $(launched)" '2 1'

# ── races ───────────────────────────────────────────────────────────────
bad_runs=0
for i in 1 2 3 4 5 6 7 8; do
  fresh "$M"
  echo "0.$i" > "$STANDIN/slow_start"
  launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l1" 2>&1 &
  j1=$!
  sleep "0.0$i"
  launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l2" 2>&1 &
  j2=$!
  until grep -q '"kind":"agent.dispatch"' "$EV" 2>/dev/null; do sleep 0.02; done
  newest
  bounded_wait "$ID" > "$TMP/w1" 2>&1 &
  w1=$!
  sleep "0.$((i % 4))"
  cancel "$RP" > "$TMP/c1" 2>&1; crc=$?
  wait "$j1"; wait "$j2"
  wait "$w1"; wrc=$?
  # whichever order: one dispatch, at most one helper ever, none left after a cancel, at most one start and one end
  got="$(launched) $(py 'len(of("agent.dispatch")), len(of("agent.end")), len(of("agent.start"))') $(count)"
  case "$crc:$got" in
    0:"1 (1, 1, 0) 0" | 0:"0 (1, 1, 0) 0" | 0:"1 (1, 1, 1) 0" | 1:*) [ "$wrc" != 124 ] || { bad_runs=$((bad_runs + 1)); echo "     run $i: wait stuck"; } ;;
    *) bad_runs=$((bad_runs + 1)); echo "     run $i: cancel $crc, wait $wrc: launched (dispatches, ends, starts) left = $got" ;;
  esac
done
eq "$M: two launches, a wait and a cancel at once, 8 orders: one dispatch, at most one helper, none left" "$bad_runs" 0
done

echo
echo "work_kill_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
