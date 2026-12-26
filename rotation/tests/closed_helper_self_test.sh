#!/usr/bin/env bash
# A helper that was closed by hand, by marspot or by the end of a session, and that marspot (since 0.26.0) goes on
# listing with the state closed, is gone: `wait` and `cancel` end its dispatch. marspot-peer is the stand-in of
# fixtures/, first on PATH, with closed helpers kept in its list; every case runs with a Claude and a Codex manager.
#
#   wait      the kept result when it has its result_sha, else abandoned with the reason; within one round
#   draft     closed without having been seen to stop with this result: a draft, no verdict, until it is accepted or
#             cancelled; one whose file is gone
#   last look closed while the wait or the cancel was reading; a result that cannot be read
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
  ('helper_wait.py', '    caller.gone()  # a dead', 'after_poll'),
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
# …that had stopped before, which marspot says in the closed row
stopped_one() {
  kept "$1"
  echo stopped > "$STANDIN/says_closed_from"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  [ $# -lt 2 ] || printf '%s\n' "$2" > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  : > "$STANDIN/calls"
}
prompt_screen() { printf 'Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel\n'; }
accepted() { out=$(run "$BIN/hardev" agent wait "$ID" --accept 2>&1); rc=$?; }
# (ends, checks, verdicts, drafts) on record
tally() { py 'len(of("agent.end")), len(checks), len(of("design.review")), len(of("agent.draft"))'; }
# a marspot that runs the shell text $1 before each call it answers; N is the count of its `helper list` calls so far
between() {
  cat > "$TMP/between" <<SH
#!/bin/sh
N=\$(cat "\$STANDIN/n" 2>/dev/null || echo 0)
[ "\$1 \$2" != "helper list" ] || { N=\$((N + 1)); echo \$N > "\$STANDIN/n"; }
$1
exec "$HERE/fixtures/marspot-peer" "\$@"
SH
  chmod +x "$TMP/between"
  worker_backend helper "$TMP/between"
}
direct() { worker_backend helper "$TMP/path/marspot-peer"; }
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
                "result_sha": hashlib.sha256(text.encode()).hexdigest(), "dispatch_id": None, "closed_from": "stopped", "idle_since_ms": int(at)})
with open(f"{state}/helpers.json", "w") as f:
    json.dump(rows, f)
PY
}

for M in ${MANAGERS:-claude codex}; do
# ── wait ────────────────────────────────────────────────────────────────
stopped_one "$M" 'REVIEW changes n=2'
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
eq "$M: closed while a wait saw it at work: a draft at the next look, no stop" \
  "$rc $(tally) $(saved) $(calls 'helper list') $(calls 'helper stop')" "7 (0, 0, 0, 1) REVIEW pass n=0 3 0"
has "$M: …the output has the state seen last and when" "$out" 'saw it last running at 20[0-9-]+ [0-9:]+ [+-][0-9]{4}'
has "$M: …where the draft is" "$out" "^DRAFT dispatch=$ID type=reviewer-plan result=$STATE/results/$ID.md$"
has "$M: …how it is collected" "$out" "hardev .*agent wait $ID --accept$"
has "$M: …and how the work is ended instead" "$out" "hardev .*agent cancel $RP$"
: > "$STANDIN/calls"
rm -rf "${STANDIN:?}/results"
echo '[]' > "$STANDIN/helpers.json"
collected
eq "$M: …waited for again, after marspot let go of it: the same draft, nothing asked or recorded" \
  "$rc $(tally) $(wc -l < "$STANDIN/calls" | tr -d ' ')" "7 (0, 0, 0, 1) 0"
cp "$STATE/results/$ID.md" "$TMP/draft"
echo more >> "$STATE/results/$ID.md"
accepted
eq "$M: …accepted with a file that is not the draft: refused, nothing recorded" "$rc $(tally) $(grep -c 'not the draft on record' <<<"$out")" "1 (0, 0, 0, 1) 1"
cp "$TMP/draft" "$STATE/results/$ID.md"
accepted
eq "$M: …accepted: collected with its verdict" "$rc $(ends_of "$ID") $(tally) $(py 'last("design.review")["design"]["verdict"]')" "0 [('ok', None)] (1, 1, 1, 1) pass"
accepted
eq "$M: …accepted again: the same report, no second end" "$rc $(tally)" "0 (1, 1, 1, 1)"
[ "$M" = codex ] || eq "$M: …and what it ran on is known from the look before" "$(py 'checks[-1]["kind"]')" agent.verified

closed_one "$M"
collected
eq "$M: closed without a result: abandoned, exit 4" "$rc $(ends_of "$ID") $(calls 'helper list')" "4 [('abandoned', 'helper gone, no result file')] 1"

stopped_one "$M" 'REVIEW pass n=0'
echo 'more' >> "$STANDIN/results/1701.md"
collected
eq "$M: closed with a result that is not the one marspot kept: abandoned with that reason, not taken" "$rc $(ends_of "$ID") [$(saved)]" \
  "4 [('abandoned', 'helper gone, the result marspot kept differs from its result_sha: $STANDIN/results/1701.md')] []"
has "$M: …and the output says where it is" "$out" "differs from its result_sha: $STANDIN/results/1701.md$"

# ── draft ───────────────────────────────────────────────────────────────
closed_one "$M" 'REVIEW pass n=0'
collected
eq "$M: closed and never seen before: a draft" "$rc $(tally) $(grep -c 'no wait saw its state' <<<"$out")" "7 (0, 0, 0, 1) 2"
accepted
eq "$M: …accepted" "$rc $(ends_of "$ID")" "0 [('ok', None)]"

closed_one "$M" 'REVIEW pass n=0'
accepted
eq "$M: accepted before a wait made a draft of it: usage, nothing recorded" "$rc $(tally)" "2 (0, 0, 0, 0)"
collected
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: a draft cancelled: abandoned, no verdict, the draft kept" "$rc $(ends_of "$ID") $(tally) $(saved)" "0 [('abandoned', 'cancelled')] (1, 0, 0, 1) REVIEW pass n=0"
accepted
eq "$M: …accepted after that: still cancelled" "$rc $(tally)" "4 (1, 0, 0, 1)"

for from in preparing starting running paused; do
  kept "$M"
  echo "$from" > "$STANDIN/says_closed_from"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  collected
  eq "$M: closed_from=$from: a draft, the value printed" "$rc $(tally) $(grep -c "\\b$from\\b" <<<"$out")" "7 (0, 0, 0, 1) 2"
done

# a wait that saw it stopped without a result, then closed with one that came late: it had gone on, and may have been
# at work again; the third time marspot says it had stopped
for from in none running stopped; do
  kept "$M"
  [ "$from" = none ] || echo "$from" > "$STANDIN/says_closed_from"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  printf '{"1701":{"state":"stopped"}}\n{}\n{"1701":null}\n' > "$STANDIN/steps.jsonl"
  between '[ $N -ne 3 ] || echo "REVIEW pass n=0" > "$STANDIN/1701/result.md"'
  collected
  direct
  case $from in
    none) eq "$M: seen stopped without a result, closed with one: a draft, which says so" \
      "$rc $(tally) $(grep -c 'saw it last stopped at .*, with no result yet or at a question' <<<"$out")" "7 (0, 0, 0, 1) 2" ;;
    running) eq "$M: …closed_from=running: a draft" "$rc $(tally)" "7 (0, 0, 0, 1)" ;;
    stopped) eq "$M: …closed_from=stopped: marspot's word counts, collected" "$rc $(tally)" "0 (1, 1, 1, 0)" ;;
  esac
done

# a wait left it at a question, with nothing written yet or with its result there; answered, it went on and was closed
for wrote in later before; do
  kept "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  [ "$wrote" = later ] || echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
  prompt_screen > "$STANDIN/1701/screen"
  standin patch 1701 '{"state":"stopped"}'
  collected
  eq "$M: at a question (result written $wrote): exit 3" "$rc $(tally)" "3 (0, 0, 0, 0)"
  standin patch 1701 '{"state":"running"}'
  [ "$wrote" = before ] || printf 'REVIEW pass n=0\nhalf of' > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  collected
  eq "$M: …then closed at work: a draft, no verdict" "$rc $(tally) $(grep -c 'at a question' <<<"$out")" "7 (0, 0, 0, 1) 2"
done

# a wait killed after it saw the helper stopped, waiting for its background command: the helper went on and was closed
for type in reviewer-plan designer; do
  kept "$M"
  if [ "$type" = designer ]; then started designer --work repo.ask.1 --task-file "$TASK"
  else started reviewer-plan --step s1 --try 1 --task-file "$TASK"; fi
  standin patch 1701 '{"state":"stopped"}'
  killed_after_seeing stopped || bad "$M: $type: the wait never saw it stopped"
  standin patch 1701 '{"state":"running"}'
  printf 'REVIEW pass n=0\nhalf of' > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  collected
  eq "$M: $type seen stopped by a killed wait, closed at work: a draft" "$rc $(tally) $(grep -c 'saw it last stopped at' <<<"$out")" "7 (0, 0, 0, 1) 2"
done

# a wait killed after it saw the helper stopped with its result, before it recorded anything
for then in same changed running unread; do
  kept "$M"
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  printf 'REVIEW pass n=0\nAll of it.\n' > "$STANDIN/1701/result.md"
  standin patch 1701 '{"state":"stopped"}'
  [ "$then" != unread ] || between '[ "$1 $2" != "pane read" ] || { echo "{\"ok\":false,\"error\":\"busy\",\"message\":\"no screen\"}"; exit 1; }'
  pause_at after_poll wait "$ID" --interval 0.05 || bad "$M: $then: the wait never got to its result"
  direct
  case $then in
    changed) printf 'REVIEW pass n=0\nhalf of' > "$STANDIN/1701/result.md" ;;
    running)
      standin patch 1701 '{"state":"running"}'
      killed_after_seeing running || bad "$M: the second wait never saw it running" ;;
  esac
  marspot-peer helper stop repo#1701 >/dev/null
  collected
  case $then in
    same) eq "$M: seen stopped with its result, closed with the same: collected" \
      "$rc $(tally) $(grep -c 'saw it last stopped at .*, with this result' <<<"$out")" "0 (1, 1, 1, 0) 1" ;;
    changed) eq "$M: …with another: a draft, which says so" "$rc $(tally) $(grep -c 'changed after that' <<<"$out")" "7 (0, 0, 0, 1) 2" ;;
    running) eq "$M: …seen at work again after that: a draft" "$rc $(tally) $(grep -c 'saw it last running at' <<<"$out")" "7 (0, 0, 0, 1) 2" ;;
    unread) eq "$M: …its screen unreadable, so it may have been at a question: a draft" "$rc $(tally)" "7 (0, 0, 0, 1)" ;;
  esac
done

# the file of a draft deleted
closed_one "$M" 'REVIEW pass n=0'
collected
rm -f "${STATE:?}/results/${ID:?}.md"
rm -rf "${STANDIN:?}/results"
collected
eq "$M: a draft whose file is gone: said, nobody is sent to read or accept it" \
  "$rc $(tally) $(grep -c "$STATE/results/$ID.md is gone" <<<"$out") $(grep -c -- '--accept\|^Read ' <<<"$out")" "7 (0, 0, 0, 1) 1 0"
has "$M: …how the work is ended" "$out" "hardev .*agent cancel $RP$"
accepted
eq "$M: …accepted: refused with the path" "$rc $(tally) $(grep -c "$STATE/results/$ID.md is gone" <<<"$out")" "1 (0, 0, 0, 1) 1"
echo '[]' > "$STANDIN/helpers.json"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: …cancelled, after marspot let go of it: ended" "$rc $(ends_of "$ID")" "0 [('abandoned', 'cancelled')]"

stopped_one "$M" 'I looked at the plan and'
collected
eq "$M: a review that had stopped, without its verdict line: a draft" "$rc $(tally) $(grep -c 'does not start with' <<<"$out")" "7 (0, 0, 0, 1) 1"

for from in stopped running; do
  kept "$M"
  echo "$from" > "$STANDIN/says_closed_from"
  started designer --work repo.ask.1 --task-file "$TASK"
  echo 'The design.' > "$STANDIN/1701/result.md"
  marspot-peer helper stop repo#1701 >/dev/null
  collected
  if [ "$from" = stopped ]; then want="0 (1, 1, 0, 0)"; else want="7 (0, 0, 0, 1)"; fi
  eq "$M: a designer closed_from=$from, which has no verdict line" "$rc $(tally)" "$want"
done

# a wait that was killed saw it at work: the next one knows
kept "$M"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
killed_after_seeing running || bad "$M: the wait never saw it at work"
echo 'REVIEW pass n=0' > "$STANDIN/1701/result.md"
marspot-peer helper stop repo#1701 >/dev/null
collected
eq "$M: closed after the wait that saw it at work was killed: a draft, with that sighting" "$rc $(tally) $(grep -c 'saw it last running at' <<<"$out")" "7 (0, 0, 0, 1) 2"

# ── last look ───────────────────────────────────────────────────────────
# the moment marspot has moved the result and does not list the closed row yet: the row is hidden from the first look
hide='if [ $N -eq 1 ] && [ ! -f "$STANDIN/all" ]; then cp "$STANDIN/helpers.json" "$STANDIN/all"; echo "[]" > "$STANDIN/helpers.json"
elif [ $N -eq 2 ] && [ -f "$STANDIN/all" ]; then mv "$STANDIN/all" "$STANDIN/helpers.json"; fi'
stopped_one "$M" 'REVIEW pass n=0'
between "$hide"
collected
direct
eq "$M: in neither list at first, closed at the second look: collected" "$rc $(ends_of "$ID") $(saved)" "0 [('ok', None)] REVIEW pass n=0"

closed_one "$M" 'half of it'
between "$hide"
out=$(cancel "$RP" 2>&1); rc=$?
direct
eq "$M: …cancelled in that moment: the draft is kept" "$rc $(ends_of "$ID") $(saved)" "0 [('abandoned', 'cancelled')] half of it"

# seen stopped with its result, closed by somebody else before that is read
kept "$M"
echo stopped > "$STANDIN/says_closed_from"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
standin patch 1701 '{"state":"stopped"}'
between 'if [ $N -eq 2 ] && [ ! -f "$STANDIN/was" ]; then touch "$STANDIN/was"; echo "REVIEW pass n=0" > "$STANDIN/1701/result.md"; "'"$HERE"'/fixtures/marspot-peer" helper stop "repo#1701" >/dev/null; fi'
sed 's/^PATIENCE = 20$/PATIENCE = 1/' "$BIN/wait_poll.py" > "$TMP/wait_poll.py"
cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$(mkdir -p "$TMP/quick1" && echo "$TMP/quick1")/"
cp "$TMP/wait_poll.py" "$TMP/quick1/bin/wait_poll.py"
out=$(BIN="$TMP/quick1/bin" bounded_wait "$ID" 2>&1); rc=$?
direct
eq "$M: stopped at the last look and closed before its result is read: collected" "$rc $(ends_of "$ID") $(saved)" "0 [('ok', None)] REVIEW pass n=0"

# a file without read permission; root reads that too, so there a link to itself
if [ "$(id -u)" -ne 0 ]; then said='Permission denied'; else said='Too many levels of symbolic links'; fi
unreadable() { if [ "$(id -u)" -ne 0 ]; then chmod 000 "$1"; else rm -f "${1:?}"; ln -s "$1" "$1"; fi; }
stopped_one "$M" 'REVIEW pass n=0'
unreadable "$STANDIN/results/1701.md"
collected
eq "$M: a kept result that cannot be read: wait ends it with the reason" "$rc $(ends_of "$ID")" \
  "4 [('abandoned', 'helper gone, its result cannot be read ($said): $STANDIN/results/1701.md')]"
has "$M: …which it prints" "$out" "cannot be read \\($said\\): $STANDIN/results/1701.md$"
closed_one "$M" 'REVIEW pass n=0'
unreadable "$STANDIN/results/1701.md"
out=$(cancel "$RP" 2>&1); rc=$?
eq "$M: …cancel ends it too" "$rc $(ends_of "$ID")" "0 [('abandoned', 'cancelled')]"
has "$M: …and prints the reason" "$out" "cannot be read \\($said\\): $STANDIN/results/1701.md$"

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
eq "$M: cancel of a closed helper with a changed result: exit 0, no draft" "$rc $(ends_of "$ID") [$(saved)] $(grep -c "differs from its result_sha: $STANDIN/results/1701.md" <<<"$out")" "0 [('abandoned', 'cancelled')] [] 1"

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
  echo stopped > "$STANDIN/says_closed_from"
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

stopped_one "$M" 'REVIEW pass n=0'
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
