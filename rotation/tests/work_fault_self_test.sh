#!/usr/bin/env bash
# Faults around one piece of work: a start that times out and comes up after its dispatch was cancelled or replaced,
# a launch that finds its dispatch ended and cannot stop the helper, the lock held for long, and a marspot that says
# running while its list shows nothing. marspot-peer is the stand-in of fixtures/, first on PATH; every case runs with
# a Claude and with a Codex manager. The processes killed at chosen points are in work_kill_self_test.sh.
#
#   late     the start times out; cancel or rev 2 before the helper comes up, then it comes up
#   register the dispatch is cancelled while its helper starts and the helper cannot be stopped
#   lock     a launch behind a lock held for long says so and gives up
#   unseen   marspot answers running for a start its list never shows
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
TASK2="$TMP/task2.md"
echo 'Review the plan at plan.md, second version.' > "$TASK2"
RP=repo.r-1.s1-reviewer-plan
quick_kernel
KERNEL_BIN=$BIN
# copies whose lock waiter speaks after 1 s and gives up after 3 s, and after 60 s
for give_up in 3 60; do
  mkdir -p "$TMP/lock$give_up"
  cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$TMP/lock$give_up/"
  if [ -f "$BIN/work_lock.py" ]; then
    sed -e 's/^SAY_AFTER = 10 /SAY_AFTER = 1 /' -e "s/^GIVE_UP = 300 /GIVE_UP = $give_up /" "$BIN/work_lock.py" > "$TMP/lock$give_up/bin/work_lock.py"
  fi
done

# launch $@ with the 1 s marspot timeout and a start that takes 3 s: the client gives up, exit 6
timed_out() {
  echo 3 > "$STANDIN/slow_start"
  BIN=$QUICK
  launch "$@" > "$TMP/l1" 2>&1; lrc=$?
  BIN=$KERNEL_BIN
  rm "$STANDIN/slow_start"
  newest
}
# the lock of the state's results/ held by another process for $1 seconds, or until the file $2 says a launch waits for it
hold_lock() {
  mkdir -p "$STATE/results"
  python3 - "$STATE/results" "$TMP/held" "$1" "${2:-}" <<'PY' &
import fcntl, os, sys, time
results, held, seconds, said = sys.argv[1:]
fcntl.flock(os.open(results, os.O_RDONLY), fcntl.LOCK_EX)
open(held, "w").close()
end = time.monotonic() + float(seconds)
while time.monotonic() < end and not (said and os.path.exists(said) and "waiting for the lock" in open(said).read()):
    time.sleep(0.05)
PY
  holder=$!
  until [ -f "$TMP/held" ]; do sleep 0.05; done
  rm -f "${TMP:?}/held"
}

for M in claude codex; do
# ── late ────────────────────────────────────────────────────────────────
# today's marspot cannot be asked about a start by its dispatch id (exit 2)
fresh "$M"
timed_out reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo exit2 > "$STANDIN/query_mode"
out=$(cancel "$RP" 2>&1); crc=$?
eq "$M: the start timed out (6), cancel within 120 s: exit 6, the dispatch stays open" "$lrc $crc $(ends_of "$ID")" '6 6 []'
late_up "$ID"
out=$(cancel "$RP" 2>&1); crc=$?
eq "$M: …the helper comes up: cancel stops it and ends the dispatch cancelled" "$crc $(labels) $(ends_of "$ID")" \
  "0 [] [('abandoned', 'cancelled')]"

fresh "$M"
timed_out reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo exit2 > "$STANDIN/query_mode"
aged "$ID" 121
out=$(cancel "$RP" 2>&1); crc=$?
eq "$M: the start timed out, cancel after 120 s: ended cancelled" "$crc $(ends_of "$ID")" "0 [('abandoned', 'cancelled')]"
late_up "$ID"
collected
eq "$M: …its helper comes up after all: wait stops it, exit 4" "$rc $(labels)" '4 []'

fresh "$M"
timed_out designer --work repo.ask.1 --task-file "$TASK"
old=$ID
echo exit2 > "$STANDIN/query_mode"
out=$(launch designer --work repo.ask.1 --rev 2 --task-file "$TASK2" 2>&1); rc=$?
eq "$M: rev 1's start timed out, rev 2 within 120 s: exit 6, nothing started, rev 1 open" \
  "$lrc $rc $(launched) $(py 'len(of("agent.dispatch"))') $(ends_of "$old")" '6 6 0 1 []'
late_up "$old"
started designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
eq "$M: …rev 1's helper comes up, rev 2 again: rev 1 stopped and stale, only rev 2 runs" \
  "$rc $(ends_of "$old") $(labels)" "0 [('abandoned', 'stale')] ['$ID']"

fresh "$M"
timed_out designer --work repo.ask.1 --task-file "$TASK"
old=$ID
echo exit2 > "$STANDIN/query_mode"
aged "$old" 121
started designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
new=$ID
late_up "$old"
ID=$old
collected
eq "$M: rev 2 after 120 s, then rev 1's helper comes up: wait on rev 1 stops it, exit 5, only rev 2 runs" \
  "$rc $(labels)" "5 ['$new']"

# ── register ────────────────────────────────────────────────────────────
fresh "$M"
echo 3 > "$STANDIN/slow_start"
echo '[1701]' > "$STANDIN/stop_refuses"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l1" 2>&1 &
job=$!
until grep -q '"kind":"agent.dispatch"' "$EV" 2>/dev/null; do kill -0 "$job" 2>/dev/null || break; sleep 0.1; done
out=$(cancel "$RP" 2>&1); crc=$?
wait "$job"; lrc=$?
newest
eq "$M: cancelled while its helper started, and the helper cannot be stopped: launch exits 6" \
  "$crc $lrc $(starts_of "$ID") $(labels)" "0 6 0 ['$ID']"
has "$M: …and says the helper is still running" "$(cat "$TMP/l1")" 'still running'

# ── lock ────────────────────────────────────────────────────────────────
fresh "$M"
hold_lock 8
t0=$SECONDS
out=$(BIN=$TMP/lock3/bin; launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
took=$((SECONDS - t0))
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
eq "$M: the lock held past the limit: launch exits 6 in time, nothing recorded or started" \
  "$rc $([ "$took" -le 6 ] && echo in-time || echo "after $took s") $(py 'len(of("agent.dispatch"))') $(launched)" '6 in-time 0 0'
has "$M: …it said it was waiting, and gave up" "$(flat "$out")" 'waiting for the lock.*gave up'

fresh "$M"
: > "$TMP/said"
hold_lock 30 "$TMP/said"
(BIN=$TMP/lock60/bin; launch reviewer-plan --step s1 --try 1 --task-file "$TASK") > "$TMP/said" 2>&1; rc=$?
out=$(cat "$TMP/said")
wait "$holder" 2>/dev/null
has "$M: the lock let go within the limit: the launch says it waited and starts" "$rc $(launched) $(flat "$out")" \
  '^0 1 .*waiting for the lock.*LAUNCHED'

# ── unseen ──────────────────────────────────────────────────────────────
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
grep -v '"kind":"agent.start"' "$EV" > "$TMP/cut" && cp "$TMP/cut" "$EV"
echo '[]' > "$STANDIN/helpers.json"
aged "$ID" 121
echo "{\"$ID\": \"running\"}" > "$STANDIN/query_states"
codes=""
for i in $(seq 1 10); do collected; codes="$codes$rc"; done
echo "{\"$ID\": \"starting\"}" > "$STANDIN/query_states"
collected; codes="$codes $rc "
echo "{\"$ID\": \"running\"}" > "$STANDIN/query_states"
for i in $(seq 1 20); do collected; codes="$codes$rc"; done
eq "$M: marspot says running and lists nothing: wait 6 until the 20th time in a row, then the 120 s rule ends it" \
  "$codes $(ends_of "$ID")" "6666666666 6 66666666666666666664 [('abandoned', 'launch cut off')]"
done

echo
echo "work_fault_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
