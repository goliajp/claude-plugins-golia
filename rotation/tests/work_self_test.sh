#!/usr/bin/env bash
# One piece of work is started once: `hardev agent launch --work W --rev N`, `hardev agent cancel W`, and how `wait`
# treats a start marspot has queued. marspot-peer is the stand-in of fixtures/, first on PATH; every case runs with a
# Claude and with a Codex manager.
#
#   ids      the default work id of a step, a new try, no work id at all
#   once     two launches at once, the same work again, CONFLICT, a lower rev, a higher rev and its stale helper
#   cancel   cancel, a cancel before the helper is listed
#   queue    marspot's six cases: queued 121 s, a garbled answer, cancel as the queue lets go, the parent pane gone, one
#            dispatch replayed at once, no account in either family; each starts at most one helper
#   query    a marspot without the status query falls back to the 120 s rule; one that times out or refuses does not
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
TASK2="$TMP/task2.md"
echo 'Review the plan at plan.md, second version.' > "$TASK2"
SHA=$(shasum -a 256 "$TASK" | cut -d' ' -f1)
RP=repo.r-1.s1-reviewer-plan
quick_kernel
KERNEL_BIN=$BIN

for M in claude codex; do
# ── ids ─────────────────────────────────────────────────────────────────
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"; first=$rc
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
eq "$M: a designer and a reviewer-plan of one step both start" "$first $rc $(launched)" '0 0 2'
eq "$M: …each under the work id of its step and type, rev 1" \
  "$(py '[(e["dispatch"].get("work"), e["dispatch"].get("rev")) for e in of("agent.dispatch")]')" \
  "[('repo.r-1.s1-designer', 1), ('$RP', 1)]"
eq "$M: the dispatch carries the task file's sha256" "$(py 'last("agent.dispatch")["dispatch"].get("contentSha")')" "$SHA"

fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
started reviewer-plan --step s1 --try 2 --task-file "$TASK2"
eq "$M: try 2 of the review with another task file starts" "$rc $(launched)" '0 2'
eq "$M: …the same work, two tries" "$(py '[(e["dispatch"].get("work"), e["dispatch"]["attempt"]) for e in of("agent.dispatch")]')" \
  "[('$RP', 1), ('$RP', 2)]"

fresh "$M"
started designer --task-file "$TASK"; first=$rc
started designer --task-file "$TASK"
eq "$M: without --work and --step, two launches start two helpers" "$first $rc $(launched)" '0 0 2'
eq "$M: …each dispatch is its own work" \
  "$(py 'len(of("agent.dispatch")), all(e["dispatch"].get("work") == e["dispatch"]["id"] for e in of("agent.dispatch"))')" '(2, True)'

# an old call: what 2.8.1 records, and the three fields of the work
fresh "$M"
started designer --task-file "$TASK"; first=$rc
if [ "$M" = codex ]; then finish 1701 gpt-6.3-astra medium; else finish 1701; fi
collected
eq "$M: an old call starts and is collected as in 2.8.1" "$first $rc $(launched)" '0 0 1'
eq "$M: …its dispatch has the fields of 2.8.1 and work, rev, contentSha" \
  "$(py 'sorted(last("agent.dispatch")["dispatch"])')" \
  "['attempt', 'background', 'caller', 'contentSha', 'decision', 'description', 'effort', 'expected', 'family', 'held', 'id', 'mismatch', 'mode', 'model', 'projectType', 'promptSha', 'rev', 'role', 'step', 'subagentType', 'tables', 'toolUseId', 'type', 'via', 'work']"
eq "$M: …and the events of 2.8.1" "$(py '[e["kind"] for e in events if e["kind"].startswith(("agent.", "process."))][-5:]')" \
  "['agent.dispatch', 'agent.start', 'agent.verified', 'agent.end']"

# ── once ────────────────────────────────────────────────────────────────
fresh "$M"
echo 2 > "$STANDIN/slow_start"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l1" 2>&1 &
j1=$!
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l2" 2>&1 &
j2=$!
wait "$j1"; x1=$?
wait "$j2"; x2=$?
eq "$M: two launches of one work at once start one helper" "$x1 $x2 $(launched) $(py 'len(of("agent.dispatch"))')" '0 0 1 1'
has "$M: …the other answers EXISTS" "$(cat "$TMP/l1" "$TMP/l2")" '^EXISTS dispatch=h-[0-9a-f]{16}'

fresh "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
first=$ID
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
has "$M: the same work, rev and try while it runs: EXISTS with its wait command" "$rc $(flat "$out")" \
  "^0 EXISTS dispatch=$first .*agent wait $first"
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK2" 2>&1); rc=$?
has "$M: the same rev and try with other content: CONFLICT" "$rc $(flat "$out")" '^2 .*CONFLICT'
eq "$M: …neither started or recorded anything" "$(launched) $(py 'len(of("agent.dispatch"))')" '1 1'

fresh "$M"
started designer --work repo.ask.1 --rev 2 --task-file "$TASK"
out=$(launch designer --work repo.ask.1 --rev 1 --task-file "$TASK" 2>&1); rc=$?
eq "$M: a rev below the highest: exit 2, nothing more started" "$rc $(launched) $(py 'len(of("agent.dispatch"))')" '2 1 1'

fresh "$M"
started designer --work repo.ask.1 --task-file "$TASK"
old=$ID
started designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
new=$ID
eq "$M: rev 2 starts" "$rc $(launched)" '0 2'
eq "$M: …after the rev 1 helper is stopped" "$(helpers | python3 -c 'import json,sys; print([r["id"] for r in json.load(sys.stdin)])')" '[1702]'
eq "$M: …and its dispatch ended stale" "$(ends_of "$old")" "[('abandoned', 'stale')]"
eq "$M: …before the rev 2 dispatch" \
  "$(py '[e["kind"] for e in events if (e.get("dispatch") or {}).get("id") in ("'"$old"'", "'"$new"'")][-3:]')" \
  "['agent.end', 'agent.dispatch', 'agent.start']"
out=$(bounded_wait "$old" 2>&1); rc=$?
has "$M: waiting for the stale dispatch: exit 5, the first line says stale" "$rc $(head -1 <<<"$out")" '^5 .*stale'
for how in stuck stop_refuses; do
  fresh "$M"
  started designer --work repo.ask.1 --task-file "$TASK"
  old=$ID
  echo '[1701]' > "$STANDIN/$how"
  out=$(launch designer --work repo.ask.1 --rev 2 --task-file "$TASK2" 2>&1); rc=$?
  eq "$M: rev 2 while the rev 1 helper cannot be stopped ($how): exit 6, nothing started" \
    "$rc $(launched) $(py 'len(of("agent.dispatch"))')" '6 1 1'
  eq "$M: …the rev 1 dispatch stays open ($how)" "$(ends_of "$old")" '[]'
done

fresh "$M"
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
finish 1701
collected
eq "$M: rev 1's pass clears the redesign" "$(py hold)" clear
started reviewer-plan --step s1 --try 2 --rev 2 --task-file "$TASK2"
eq "$M: once rev 2 is dispatched, the pass collected for rev 1 no longer counts" "$rc $(py hold)" '0 redesign'

# without --rev a launch takes the work's highest rev
fresh "$M"
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
started reviewer-plan --step s1 --try 2 --rev 2 --task-file "$TASK2"
out=$(launch reviewer-plan --step s1 --try 3 --task-file "$TASK" 2>&1); rc=$?
has "$M: without --rev, the task file of a lower rev is refused" "$rc $(launched) $(flat "$out")" '^2 2 .*this task file is rev 1 of .* highest is rev 2'
eq "$M: …and nothing is recorded" "$(py 'len(of("agent.dispatch"))') $(py hold)" '2 redesign'
started reviewer-plan --step s1 --try 3 --task-file "$TASK2"
has "$M: a launch says which rev it runs under" "$out" '^LAUNCHED .* rev=2$'
eq "$M: a new try without --rev starts under the highest rev of the work" "$rc $(launched) $(py 'last("agent.dispatch")["dispatch"]["rev"]')" '0 3 2'
finish 1703
collected
eq "$M: …and its pass counts" "$(py hold)" clear
out=$(launch reviewer-plan --step s1 --try 4 --rev 1 --task-file "$TASK" 2>&1); rc=$?
eq "$M: …a lower rev named is still refused" "$rc $(launched)" '2 3'
cancel "$RP" >/dev/null 2>&1
echo 'Review the plan at plan.md, third version.' > "$TMP/task3.md"
out=$(launch reviewer-plan --step s1 --try 3 --task-file "$TMP/task3.md" 2>&1); rc=$?
eq "$M: …the same try with other content is no silent second start" "$rc $(launched)" '2 3'

fresh "$M"
started designer --work repo.ask.1 --task-file "$TASK"
finish 1701
started designer --work repo.ask.1 --rev 2 --task-file "$TASK"
finish 1702
started designer --work repo.ask.1 --try 2 --step s1 --task-file "$TASK"
has "$M: a task file both revs have is the highest's" "$rc $(head -1 <<<"$out")" '^0 LAUNCHED .* rev=2$'

# ── cancel ──────────────────────────────────────────────────────────────
fresh "$M"
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
touch "$STANDIN/stop_removes"
echo 'half a review' > "$STANDIN/1701/result.md"
out=$(cd "$REPO" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=stranger HARDEV_KERNEL=self ROTATION_PROJECT_DIR="$REPO" \
  ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$BIN/hardev" agent cancel "$RP" 2>&1); rc=$?
has "$M: a session outside the round cannot cancel" "$rc $(helpers) $(flat "$out")" '^3 \[\{.*neither this round'
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: cancel stops the helper" "$rc $(helpers)" '0 []'
eq "$M: …after copying its draft" "$(cat "$STATE/results/$ID.md" 2>/dev/null)" 'half a review'
eq "$M: …and records abandoned, reason cancelled" "$(ends_of "$ID")" "[('abandoned', 'cancelled')]"
eq "$M: …which the review accounting counts as abandoned, not running" "$(py 'row["state"], row["status"]')" "('abandoned', 'abandoned')"
collected
has "$M: waiting for it: exit 4, the first line says cancelled" "$rc $(head -1 <<<"$out")" '^4 .*cancelled'
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
eq "$M: the cancelled rev is not launched again" "$rc $(launched)" '2 1'

fresh "$M"
echo 3 > "$STANDIN/slow_start"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l1" 2>&1 &
job=$!
until grep -q '"kind":"agent.dispatch"' "$EV" 2>/dev/null; do kill -0 "$job" 2>/dev/null || break; sleep 0.1; done
out=$(cancel "$RP" 2>&1); crc=$?
wait "$job"
newest
eq "$M: cancelled before its helper is listed: the helper that comes up is stopped" \
  "$crc $(helpers) $(grep -c '^helper stop' "$STANDIN/calls")" '0 [] 1'
eq "$M: …never registered, ended once as cancelled" "$(starts_of "$ID") $(ends_of "$ID")" "0 [('abandoned', 'cancelled')]"

# ── marspot's six cases ─────────────────────────────────────────────────
fresh "$M"
touch "$STANDIN/queue"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" >/dev/null 2>&1; lrc=$?
newest
aged "$ID" 121
collected
eq "$M: queued for 121 s: launch exits 0, wait 6, nothing ended" "$lrc $rc $(py 'len(of("agent.end"))')" '0 6 0'
has "$M: …wait asked marspot by dispatch id" "$(cat "$STANDIN/calls")" "^helper status $ID"
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
has "$M: …launching it again: EXISTS" "$rc $(flat "$out")" "^0 EXISTS dispatch=$ID"
dequeue "$ID"
finish 1701
collected
eq "$M: …out of the queue it is registered and collected, one helper" "$rc $(starts_of "$ID") $(launched)" '0 1 1'

fresh "$M"
touch "$STANDIN/garble"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" >/dev/null 2>&1
newest
rm "$STANDIN/garble"
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
finish 1701
collected
eq "$M: a start whose answer is garbled: launching again starts nothing, wait collects the one helper" \
  "$(launched) $(py 'len(of("agent.dispatch"))') $rc $(py '[e["agent"]["id"] for e in of("agent.start")]')" "1 1 0 ['marspot-1701']"

fresh "$M"
touch "$STANDIN/queue"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" >/dev/null 2>&1
newest
touch "$STANDIN/dequeue_on_stop"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: cancelled as the queue lets it go: no helper left, at most one started" "$rc $(helpers) $(launched)" '0 [] 1'
eq "$M: …ended once as cancelled" "$(ends_of "$ID")" "[('abandoned', 'cancelled')]"
out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>&1); rc=$?
eq "$M: …and not launched again" "$rc $(launched)" '2 1'

fresh "$M"
touch "$STANDIN/queue"
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" >/dev/null 2>&1; lrc=$?
newest
echo '{}' > "$STANDIN/queue.json"
aged "$ID" 121
collected
eq "$M: the parent pane is gone while queued: launch 0, wait 4, no helper started" "$lrc $rc $(launched)" '0 4 0'
has "$M: …wait asked marspot before it gave up" "$(cat "$STANDIN/calls")" "^helper status $ID"

fresh "$M"
touch "$STANDIN/hang_start"
BIN=$QUICK
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" >/dev/null 2>&1; lrc=$?
BIN=$KERNEL_BIN
newest
rm "$STANDIN/hang_start"
bounded_wait "$ID" > "$TMP/w1" 2>&1 &
w1=$!
bounded_wait "$ID" > "$TMP/w2" 2>&1 &
w2=$!
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l1" 2>&1 &
j1=$!
launch reviewer-plan --step s1 --try 1 --task-file "$TASK" > "$TMP/l2" 2>&1 &
j2=$!
wait "$j1"; x1=$?
wait "$j2"; x2=$?
finish 1701
wait "$w1"
wait "$w2"
eq "$M: one dispatch replayed by two waits and two launches at once: one helper, one start, one end" \
  "$lrc $x1 $x2 $(launched) $(starts_of "$ID") $(py 'len(of("agent.end")), len(of("agent.dispatch"))')" '6 0 0 1 1 (1, 1)'

fresh "$M"
echo '["claude","codex"]' > "$STANDIN/no_account"
started designer --work repo.ask.2 --task-file "$TASK"; first=$rc
started designer --work repo.ask.2 --task-file "$TASK"
eq "$M: no account in either family, launched twice: exit 4 both times, no helper" "$first $rc $(launched)" '4 4 0'
eq "$M: …every dispatch carries the work" "$(py 'len(of("agent.dispatch")), sorted({e["dispatch"].get("work") for e in of("agent.dispatch")})')" \
  "(4, ['repo.ask.2'])"

# ── a marspot without the status query ─────────────────────────────────
cut_off() {
  fresh "$M"
  started designer --step s1 --try 1 --task-file "$TASK"
  grep -v '"kind":"agent.start"' "$EV" > "$TMP/cut" && cp "$TMP/cut" "$EV"
  echo '[]' > "$STANDIN/helpers.json"
  aged "$ID" 121
}
for mode in exit2 unknown_op not_supported; do
  cut_off
  echo "$mode" > "$STANDIN/query_mode"
  collected
  eq "$M: marspot does not know the status query ($mode): the 120 s rule ends it" "$rc $(ends_of "$ID")" \
    "4 [('abandoned', 'launch cut off')]"
  has "$M: …after asking ($mode)" "$(cat "$STANDIN/calls")" "^helper status $ID"
done
cut_off
echo bad_args > "$STANDIN/query_mode"
collected
eq "$M: a status query refused for its arguments: exit 6, nothing ended" "$rc $(ends_of "$ID")" '6 []'
cut_off
touch "$STANDIN/hang_query"
BIN=$QUICK
collected
BIN=$KERNEL_BIN
eq "$M: a status query that times out: exit 6, nothing ended" "$rc $(ends_of "$ID")" '6 []'
cut_off
echo "{\"$ID\": \"starting\"}" > "$STANDIN/query_states"
collected
eq "$M: a start marspot reports as starting: exit 6, nothing ended" "$rc $(ends_of "$ID")" '6 []'
done

echo
echo "work_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
