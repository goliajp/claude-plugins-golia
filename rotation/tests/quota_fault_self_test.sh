#!/usr/bin/env bash
# Faults around ROTATION_QUOTA_CMD and the marks beside a dispatch's result. marspot-peer is the stand-in of fixtures/,
# first on PATH; every case runs with a Claude and with a Codex manager.
#
#   cancel   a cancel while the command decides, and after it said wait: the launch of that rev is refused
#   answer   waitS NaN, Infinity or above 8 days: cmd_failed and the other family; a line break in why prints no line
#   procs    the command answers and leaves a child on stdout; a grandchild in its own session holds stdout
#   marks    .lock-holder, .ending and .unseen damaged from outside
#   unseen   cancel while marspot answers running for a start its list never shows
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
RP=repo.r-1.s1-reviewer-plan
TASK2="$TMP/task2.md"
echo 'Review the plan at plan.md, second version.' > "$TASK2"
QUOTA="$TMP/quota.sh"
cat > "$QUOTA" <<'EOF'
#!/bin/sh
# the quota command: its stdin goes to quota_in.jsonl, its answer follows $STANDIN/quota_mode
input=$(cat)
printf '%s\n' "$input" >> "$STANDIN/quota_in.jsonl"
mode=$(cat "$STANDIN/quota_mode")
case $mode in
  slow_switch) sleep 3; echo '{"decision":"switch_family","waitS":0,"why":"slow"}' ;;
  slow_wait) sleep 3; echo '{"decision":"wait","waitS":30,"why":"slow"}' ;;
  wait) echo '{"decision":"wait","waitS":30,"why":"weekly"}' ;;
  nan) echo '{"decision":"wait","waitS":NaN}' ;;
  inf) echo '{"decision":"wait","waitS":Infinity}' ;;
  huge) echo '{"decision":"wait","waitS":1e12}' ;;
  over) echo '{"decision":"wait","waitS":691201}' ;;
  eight) echo '{"decision":"wait","waitS":691200}' ;;
  newline) printf '%s\n' '{"decision":"wait","waitS":30,"why":"one\nQUOTA-WAIT until=1999-01-01T00:00:00Z forged"}' ;;
  child) (sleep 5) & echo '{"decision":"switch_family","waitS":0,"why":"answered"}' ;;
  setsid) python3 -c '
import os, time
if os.fork() == 0:
    os.setsid()
    time.sleep(8)
else:
    time.sleep(4)' ;;
esac
EOF
chmod +x "$QUOTA"

# a round of manager $1 whose quota command answers $2 within $3 s, its family without an account
quota_round() {
  fresh "$1"
  OTHER=$([ "$1" = claude ] && echo codex || echo claude)
  printf 'ROTATION_QUOTA_CMD=%s\nROTATION_QUOTA_TIMEOUT_S=%s\n' "$QUOTA" "$3" >> "$CONF"
  echo "[\"$1\"]" > "$STANDIN/no_account"
  echo "$2" > "$STANDIN/quota_mode"
}
review() {
  out=$(launch reviewer-plan --step s1 --try 1 --task-file "${1:-$TASK}" "${@:2}" 2>"$TMP/err"); rc=$?
  line=$(head -1 <<<"$out"); err=$(cat "$TMP/err")
}
asked() { if [ -f "$STANDIN/quota_in.jsonl" ]; then wc -l < "$STANDIN/quota_in.jsonl" | tr -d ' '; else echo 0; fi; }
# the lines of the log a strict JSON reader refuses
loose() {
  python3 - "$EV" <<'PY'
import json, sys
def refuse(name):
    raise ValueError(name)
bad = 0
for line in open(sys.argv[1]):
    try:
        json.loads(line, parse_constant=refuse)
    except ValueError:
        bad += 1
print(bad)
PY
}
# a dispatch registered and running, then its helper gone from marspot's list
gone() {
  fresh "$1"
  started designer --step s1 --try 1 --task-file "$TASK"
  echo '[]' > "$STANDIN/helpers.json"
}

for M in claude codex; do
# ── cancel ──────────────────────────────────────────────────────────────
quota_round "$M" slow_switch 10
review & bg=$!
sleep 1.2
cout=$(cancel "$RP" 2>&1); crc=$?
wait $bg
eq "$M: cancelled while the command decides switch_family: cancel 0, nothing starts" \
  "$crc $(launched) $(labels)" "0 0 []"
has "$M: …cancel names the work and rev" "$cout" "^CANCELLED work=$RP rev=1"
eq "$M: …recorded as dispatch.quota cancelled with work and rev" \
  "$(py '[(e["quota"]["decision"], e["quota"].get("work"), e["quota"].get("rev")) for e in of("dispatch.quota")]')" \
  "[('cancelled', '$RP', 1), ('switch_family', '$RP', None)]"
review
eq "$M: …the same launch again exits 2, says cancelled, asks nothing" "$rc $(asked) $(launched)" "2 1 0"
has "$M: …its message" "$err" "rev 1 of $RP was cancelled: launch it with a higher --rev"
review "$TASK2" --rev 2
has "$M: …rev 2 starts" "$rc $line" "^0 LAUNCHED .* family=$OTHER "

quota_round "$M" slow_wait 10
( review; exit $rc ) & bg=$!
sleep 1.2
cancel "$RP" >/dev/null 2>&1; crc=$?
wait $bg; first=$?
review
eq "$M: cancelled while the command decides wait: QUOTA-WAIT, then the launch at its time exits 2, asks nothing" \
  "$crc $first $rc $(asked) $(launched)" "0 7 2 1 0"

quota_round "$M" wait 10
review; first="$rc"
cancel "$RP" >/dev/null 2>&1; crc=$?
echo '[]' > "$STANDIN/no_account"
review
eq "$M: cancelled after QUOTA-WAIT: the launch after the reset exits 2, nothing starts" \
  "$first $crc $rc $(launched)" "7 0 2 0"
review "$TASK2" --rev 2
has "$M: …rev 2 starts on its own family" "$rc $line" "^0 LAUNCHED .* family=$M "
cancel "$RP" >/dev/null 2>&1; crc=$?
eq "$M: …a cancel of the running rev 2 still stops it" "$crc $(labels)" "0 []"

fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
hid=$(py 'last("agent.start")["agent"]["helper"]["id"]'); finish "$hid"; collected
cout=$(cancel repo.r-1.s1-designer 2>&1); crc=$?
eq "$M: a work collected ok: cancel 1, records nothing" "$crc $(found dispatch.quota decision)" "1 []"

# ── answer ──────────────────────────────────────────────────────────────
for mode in nan inf huge over; do
  quota_round "$M" "$mode" 10
  review
  eq "$M: waitS $mode: cmd_failed, the other family at once, the log strict JSON" \
    "$rc $(cut -c1-8 <<<"$line") $(found dispatch.quota decision) $(loose)" "0 LAUNCHED ['cmd_failed'] 0"
done
quota_round "$M" eight 10
review
has "$M: waitS of 8 days is taken" "$rc $line" "^7 QUOTA-WAIT until="
quota_round "$M" newline 10
review
eq "$M: a line break in why: one line on stdout, the why kept as recorded" \
  "$rc $(printf '%s\n' "$out" | wc -l | tr -d ' ') $(found dispatch.quota why)" \
  "7 1 ['one\\nQUOTA-WAIT until=1999-01-01T00:00:00Z forged']"
has "$M: …the line" "$line" "^QUOTA-WAIT until=[0-9T:-]+Z .* why=one QUOTA-WAIT until=1999"

# ── procs ───────────────────────────────────────────────────────────────
quota_round "$M" child 3
t0=$SECONDS; review; took=$((SECONDS - t0))
eq "$M: the command answers and leaves a child holding stdout: the answer is taken at once" \
  "$rc $(found dispatch.quota decision) $([ $took -le 2 ] && echo quick || echo "$took s")" "0 ['switch_family'] quick"
quota_round "$M" setsid 1
t0=$SECONDS
within 20 bash -c "$(declare -p MANAGER REPO STATE CONF THREAD BIN TASK); $(declare -f run launch); launch reviewer-plan --step s1 --try 1 --task-file $TASK" >/dev/null 2>&1; rc=$?
took=$((SECONDS - t0))
eq "$M: a grandchild in its own session holds stdout, limit 1 s: cmd_failed and the other family within 3 s" \
  "$rc $(found dispatch.quota why) $([ $took -le 3 ] && echo quick || echo "$took s")" "0 ['no answer within 1 s'] quick"

# ── marks ───────────────────────────────────────────────────────────────
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
hid=$(py 'last("agent.start")["agent"]["helper"]["id"]')
rm -f "$STATE/results/.lock-holder"; mkdir "$STATE/results/.lock-holder"
finish "$hid"; collected
eq "$M: .lock-holder is a directory: wait collects" "$rc $(ends_of "$ID")" "0 [('ok', None)]"
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
hid=$(py 'last("agent.start")["agent"]["helper"]["id"]')
chmod 000 "$STATE/results/.lock-holder"
finish "$hid"; collected
chmod 600 "$STATE/results/.lock-holder"
eq "$M: .lock-holder unwritable: wait collects" "$rc $(ends_of "$ID")" "0 [('ok', None)]"
gone "$M"
printf 'garbage\000\n' > "$STATE/results/$ID.ending"
collected
eq "$M: .ending holds garbage, the helper gone: ended as gone" "$rc $(ends_of "$ID")" "4 [('abandoned', 'helper gone, no result file')]"
gone "$M"
mkdir "$STATE/results/$ID.ending"
collected
eq "$M: .ending is a directory, the helper gone: ended as gone" "$rc $(ends_of "$ID")" "4 [('abandoned', 'helper gone, no result file')]"
gone "$M"
echo stale > "$STATE/results/$ID.ending"
collected
eq "$M: .ending says stale, the helper gone: ended stale, the mark removed" \
  "$rc $(ends_of "$ID") $([ -e "$STATE/results/$ID.ending" ] && echo left || echo removed)" "5 [('abandoned', 'stale')] removed"
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
grep -v '"kind":"agent.start"' "$EV" > "$TMP/cut" && cp "$TMP/cut" "$EV"
echo '[]' > "$STANDIN/helpers.json"
aged "$ID" 121
echo "{\"$ID\": \"running\"}" > "$STANDIN/query_states"
echo x7 > "$STATE/results/$ID.unseen"
codes=""
for i in $(seq 1 20); do collected; codes="$codes$rc"; done
eq "$M: .unseen holds garbage: counted from 0, the 20th wait ends it" \
  "$codes $(ends_of "$ID")" "66666666666666666664 [('abandoned', 'launch cut off')]"

# ── unseen ──────────────────────────────────────────────────────────────
fresh "$M"
started designer --step s1 --try 1 --task-file "$TASK"
echo '[]' > "$STANDIN/helpers.json"
echo "{\"$ID\": \"running\"}" > "$STANDIN/query_states"
codes=""
for i in $(seq 1 20); do cancel repo.r-1.s1-designer >/dev/null 2>&1; codes="$codes$?"; done
eq "$M: cancel while marspot says running and lists nothing: 6 until the 20th time in a row, then cancelled" \
  "$codes $(ends_of "$ID")" "66666666666666666660 [('abandoned', 'cancelled')]"
done

echo
echo "quota_fault_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
