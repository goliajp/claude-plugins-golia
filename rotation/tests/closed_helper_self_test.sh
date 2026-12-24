#!/usr/bin/env bash
# A helper that was closed by hand, by marspot or by the end of a session, and that marspot (since 0.26.0) goes on
# listing with the state closed, is gone: `wait` and `cancel` end its dispatch. marspot-peer is the stand-in of
# fixtures/, first on PATH, with closed helpers kept in its list; every case runs with a Claude and a Codex manager.
#
#   wait      the kept result when it has its result_sha, else abandoned with the reason; within one round
#   cancel    of a closed helper, and of one closed as it is stopped; the newest draft is kept
#   label     a launch cut off before agent.start; two rows of one label
#   planned   a cancel cut off after its stop ends the dispatch cancelled, whatever the helper left
#   others    a helper that is stopped, starting or running is none of these; recover; a higher rev
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
RP=repo.r-1.s1-reviewer-plan
TASK2="$TMP/task2.md"
echo 'Review the plan at plan.md, second version.' > "$TASK2"
pause_kernel "[
  ('helper_launch.py', '    return (ident, register(', 'before_register'),
  ('work_lib.py', '    present, closed = map(by_id, helper_rows())', 'after_stop'),
]"
kept() { fresh "$1"; touch "$STANDIN/keeps_closed"; }
# one helper under review, closed with $2 as what it wrote (nothing without it)
closed_one() {
  kept "$1"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  [ $# -lt 2 ] || printf '%s\n' "$2" > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  : > "$STANDIN/calls"
}
calls() { grep -c "^$1" "$STANDIN/calls"; }
saved() { cat "$STATE/results/$ID.md" 2>/dev/null; }
# (state, id) of every row, and a row closed at $2 added with id $1 and the label of dispatch $ID
rows() { python3 -c 'import json,sys; print([(r["state"], r["id"]) for r in json.load(open(sys.argv[1]))])' "$STANDIN/helpers.json"; }
closed_row() {
  python3 - "$STANDIN" "$1" "$2" "$ID" <<'PY'
import hashlib, json, os, sys
state, ident, at, label = sys.argv[1:]
os.makedirs(f"{state}/results", exist_ok=True)
text = f"REVIEW pass n=0\nof {ident}\n"
with open(f"{state}/results/{ident}.md", "w") as f:
    f.write(text)
with open(f"{state}/helpers.json") as f:
    rows = json.load(f)
rows.insert(0, {"name": f"repo#{ident}", "id": int(ident), "parent": "repo#1", "agent": "claude", "account": "P2", "state": "closed", "task": "",
                "label": label, "stopped_ms": int(at), "result_path": f"{state}/results/{ident}.md",
                "result_sha": hashlib.sha256(text.encode()).hexdigest(), "dispatch_id": None})
with open(f"{state}/helpers.json", "w") as f:
    json.dump(rows, f)
PY
}

for M in ${MANAGERS:-claude codex}; do
# ── wait ────────────────────────────────────────────────────────────────
closed_one "$M" 'REVIEW changes n=2'
eq "$M: the stand-in lists the closed helper" "$(rows)" "[('closed', 1701)]"
collected
eq "$M: closed with a whole result before the wait: collected with its verdict, after one look at the list" \
  "$rc $(ends_of "$ID") $(py 'last("design.review")["design"]["points"]') $(saved) $(calls 'helper list')" "0 [('ok', None)] 2 REVIEW changes n=2 1"
collected
eq "$M: …waiting again reports it and records nothing more" "$rc $(py 'len(of("agent.end")), len(checks), len(of("design.review"))')" '0 (1, 1, 1)'

kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
: > "$STANDIN/calls"
printf '{}\n{}\n{"1701":null}\n' > "$STANDIN/steps.jsonl"
collected
eq "$M: closed while a wait polls: collected at the next look, no stop" \
  "$rc $(ends_of "$ID") $(saved) $(calls 'helper list') $(calls 'helper stop')" "0 [('ok', None)] REVIEW pass n=0 3 0"
[ "$M" = codex ] || eq "$M: …and what it ran on is known from the look before" "$(py 'checks[-1]["kind"]')" agent.verified

closed_one "$M"
collected
eq "$M: closed without a result: abandoned, exit 4" "$rc $(ends_of "$ID") $(calls 'helper list')" "4 [('abandoned', 'helper gone, no result file')] 1"

closed_one "$M" 'REVIEW pass n=0'
echo 'more' >> "$STANDIN/results/1701.md"
collected
eq "$M: closed with a result that is not the one marspot kept: abandoned with that reason, not taken" "$rc $(ends_of "$ID") [$(saved)]" \
  "4 [('abandoned', 'helper gone, the result marspot kept differs from its result_sha')] []"

# ── cancel ──────────────────────────────────────────────────────────────
closed_one "$M" 'half of it'
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: cancel of a closed helper: exit 0, one end, the draft kept, nothing stopped" "$rc $(ends_of "$ID") $(saved) $(calls 'helper stop')" \
  "0 [('abandoned', 'cancelled')] half of it 0"
eq "$M: …the end names the helper" "$(py 'last("agent.end")["agent"]["id"]')" marspot-1701
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: …cancelled again: nothing open, no second end" "$rc $(ends_of "$ID")" "1 [('abandoned', 'cancelled')]"
collected
eq "$M: …wait says cancelled" "$rc $(ends_of "$ID")" "4 [('abandoned', 'cancelled')]"

closed_one "$M"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: cancel of a closed helper without a result: exit 0" "$rc $(ends_of "$ID")" "0 [('abandoned', 'cancelled')]"

closed_one "$M" 'half of it'
echo 'more' >> "$STANDIN/results/1701.md"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: cancel of a closed helper with a changed result: exit 0, no draft" "$rc $(ends_of "$ID") [$(saved)]" "0 [('abandoned', 'cancelled')] []"

for by in kernel other; do
  kept "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  echo 'half of it' > "$STANDIN/1701/result.md"
  [ "$by" = kernel ] || touch "$STANDIN/closed_on_stop"
  out=$(cancel "$RP" 2>&1); rc=$?
  eq "$M: cancel of a running helper that stays listed as closed (closed by: $by): exit 0, one end" "$rc $(rows) $(ends_of "$ID") $(saved)" \
    "0 [('closed', 1701)] [('abandoned', 'cancelled')] half of it"
done

kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo '[1701]' > "$STANDIN/stuck"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: a helper that still runs after its stop is not gone: exit 6, the dispatch open" "$rc $(ends_of "$ID") $(grep -c 'still in marspot' <<<"$out")" '6 [] 1'

# what the helper writes between the copy of its draft and its stop is in the result marspot keeps
kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo 'first' > "$STANDIN/1701/result.md"
gated=$TMP/late-writer
printf '#!/bin/sh\n[ "$1 $2" != "helper stop" ] || echo second >> "$STANDIN/1701/result.md"\nexec "%s" "$@"\n' "$HERE/fixtures/marspot-peer" > "$gated"
chmod +x "$gated"
worker_backend helper "$gated"
out=$(cancel "$RP" 2>&1); rc=$?
worker_backend helper "$TMP/path/marspot-peer"
eq "$M: written after the draft was copied: the kept result is the draft" "$rc $(flat "$(saved)")" '0 first second'

# ── label ───────────────────────────────────────────────────────────────
for how in wait cancel; do
  kept "$M"
  pause_at before_register launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
  newest
  echo exit2 > "$STANDIN/query_mode"
  echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  if [ "$how" = wait ]; then
    collected
    eq "$M: never registered, then closed: wait finds it by its label and collects it" "$rc $(starts_of "$ID") $(ends_of "$ID") $(saved)" "0 1 [('ok', None)] REVIEW pass n=0"
  else
    out=$(cancel "$RP" 2>&1); rc=$?
    eq "$M: never registered, then closed: cancel ends it at once" "$rc $(ends_of "$ID") $(py 'last("agent.end")["agent"]["id"]')" "0 [('abandoned', 'cancelled')] marspot-1701"
  fi
done

for how in wait cancel; do
  kept "$M"
  pause_at before_register launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
  newest
  closed_row 1600 5000
  if [ "$how" = wait ]; then
    if [ "$M" = codex ]; then finish 1701 gpt-6.3-astra medium; else finish 1701; fi
    collected
    eq "$M: a closed and an open row of one label: wait takes the open one" "$rc $(py 'last("agent.start")["agent"]["id"]') $(saved)" '0 marspot-1701 REVIEW pass n=0'
  else
    out=$(cancel "$RP" 2>&1); rc=$?
    eq "$M: a closed and an open row of one label: cancel stops the open one" "$rc $(rows) $(ends_of "$ID")" "0 [('closed', 1600), ('closed', 1701)] [('abandoned', 'cancelled')]"
  fi
done

kept "$M"
pause_at before_register launch reviewer-plan --step s1 --try 1 --task-file "$TASK"
newest
echo '[]' > "$STANDIN/helpers.json"
closed_row 1602 9000
closed_row 1601 5000
collected
eq "$M: two closed rows of one label: the last closed is taken" "$rc $(flat "$(saved)")" '0 REVIEW pass n=0 of 1602'

closed_one "$M" 'REVIEW pass n=0'
closed_row 1601 9999999999999
collected
eq "$M: a registered helper is told by its id, whatever else has its label" "$rc $(saved)" '0 REVIEW pass n=0'

# ── planned ─────────────────────────────────────────────────────────────
kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
pause_at after_stop cancel "$RP"
collected
eq "$M: cancel killed after its stop: the wait ends it cancelled, no verdict, the draft kept" \
  "$rc $(ends_of "$ID") $(py 'len(of("design.review"))') $(saved)" "4 [('abandoned', 'cancelled')] 0 REVIEW pass n=0"

# ── others ──────────────────────────────────────────────────────────────
for state in preparing starting running; do
  kept "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
  printf '{"1701":{"state":"%s"}}\n{}\n{}\n{"1701":{"state":"stopped"}}\n' "$state" > "$STANDIN/steps.jsonl"
  : > "$STANDIN/calls"
  collected
  eq "$M: $state is waited for, stopped is collected and stopped" "$rc $(calls 'helper list') $(calls 'helper stop') $(rows)" "0 4 1 [('closed', 1701)]"
done

kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
has "$M: recover: a running helper is alive" "$(run bash "$BIN/recover.sh" --no-probe 2>&1)" "reviewer-plan-$ID .*transcript=alive"
marspot-peer helper stop repo#1701 >/dev/null
out=$(run bash "$BIN/recover.sh" --no-probe 2>&1)
has "$M: …a closed one is not, and is listed with its wait" "$out" "reviewer-plan-$ID .*transcript=unknown"
has "$M: …with the command that collects it" "$out" "hardev agent wait $ID$"

kept "$M"
started designer --work repo.ask.1 --task-file "$TASK"
old=$ID
marspot-peer helper stop repo#1701 >/dev/null
started designer --work repo.ask.1 --rev 2 --task-file "$TASK2"
eq "$M: a higher rev over a closed helper: started, the old one stale" "$rc $(ends_of "$old") $(launched)" "0 [('abandoned', 'stale')] 2"
done

echo
echo "closed_helper_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
