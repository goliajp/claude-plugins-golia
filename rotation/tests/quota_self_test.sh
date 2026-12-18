#!/usr/bin/env bash
# No account: `hardev agent launch` asks ROTATION_QUOTA_CMD whether to wait or to move to the other family, and a full
# top-level pane is no failure. marspot-peer is the stand-in of fixtures/, first on PATH; the quota command is a script
# of this test that reads its one JSON line on stdin. Every case runs with a Claude and with a Codex manager.
#
#   decide   the five decisions, each with its dispatch.quota; retry, then wait, then leave, with the states passed
#   failing  the command fails, times out, prints no JSON: the other family at once; extra output fields are dropped
#   stable   a dispatch whose work id is its dispatch id does not ask
#   panes    limit_count and limit_rate: exit 7, PANE-FULL, the other family is not tried
#   forged   a handwritten dispatch.quota
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/work_lib.sh"
RP=repo.r-1.s1-reviewer-plan
QUOTA="$TMP/quota.sh"
cat > "$QUOTA" <<'EOF'
#!/bin/sh
# the quota command: its stdin goes to quota_in.jsonl, its answer follows $STANDIN/quota_mode
input=$(cat)
printf '%s\n' "$input" >> "$STANDIN/quota_in.jsonl"
mode=$(cat "$STANDIN/quota_mode")
case $mode in
  fail) echo 'quota-decide: the devops API refused' >&2; exit 1 ;;
  slow) sleep 5; echo '{"decision":"switch_family","waitS":0,"why":"late"}' ;;
  garbage) echo 'switch, please' ;;
  extra) echo '{"decision":"switch_family","waitS":0,"why":"P3 resets later","account":"P3","token":"tok-123"}' ;;
  rules) printf '%s' "$input" | python3 -c '
import json, sys
w = json.load(sys.stdin)
d = "retry" if not w["retried"] else "wait" if not w["waited"] else "switch_family"
print(json.dumps({"decision": d, "waitS": 0 if d == "switch_family" else 120, "why": "rules"}))' ;;
  *) echo "{\"decision\":\"$mode\",\"waitS\":120,\"why\":\"fixture\"}" ;;
esac
EOF
chmod +x "$QUOTA"
model_of() { if [ "$1" = claude ]; then echo claude-fable-5-2; else echo gpt-6.3-astra; fi; }

# a round under manager $1 whose own family has no account, the quota command answering $2
setup() {
  fresh "$1"
  FIRST=$1
  OTHER=$([ "$1" = claude ] && echo codex || echo claude)
  printf 'ROTATION_QUOTA_CMD=%s\nROTATION_QUOTA_TIMEOUT_S=1\n' "$QUOTA" >> "$CONF"
  echo "[\"$FIRST\"]" > "$STANDIN/no_account"
  echo "$2" > "$STANDIN/quota_mode"
}
# a launch of the step's review: stdout in $out, its first line in $line, stderr in $err
review() {
  out=$(launch reviewer-plan --step s1 --try 1 --task-file "$TASK" 2>"$TMP/err"); rc=$?
  line=$(head -1 <<<"$out")
  err=$(cat "$TMP/err")
}
asked() { if [ -f "$STANDIN/quota_in.jsonl" ]; then wc -l < "$STANDIN/quota_in.jsonl" | tr -d ' '; else echo 0; fi; }
# whether the line's until= is $2 seconds from now, give or take 10
until_in() {
  python3 - "$1" "$2" <<'PY'
import datetime, re, sys, time
found = re.search(r"until=(\S+)", sys.argv[1])
if not found:
    sys.exit(print("no until="))
at = datetime.datetime.strptime(found[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()
off = at - time.time()
print("yes" if abs(off - float(sys.argv[2])) <= 10 else f"{off:.0f} s from now")
PY
}

for M in claude codex; do
# ── decide ──────────────────────────────────────────────────────────────
for d in wait retry; do
  setup "$M" "$d"
  review
  eq "$M: $d: exit 7, no helper" "$rc $(launched)" '7 0'
  has "$M: $d: the first line is QUOTA-WAIT" "$line" '^QUOTA-WAIT until=[^ ]+'
  eq "$M: $d: until is the command's waitS from now (wait), a minute (retry)" \
    "$(until_in "$line" "$([ "$d" = wait ] && echo 120 || echo 60)")" yes
  eq "$M: $d: one dispatch.quota with the decision, the work, the family and model asked" \
    "$(found dispatch.quota decision) $(found dispatch.quota work) $(found dispatch.quota family) $(found dispatch.quota model)" \
    "['$d'] ['$RP'] ['$FIRST'] ['$(model_of "$FIRST")']"
done
setup "$M" switch_family
review
has "$M: switch_family: the other family is started" "$rc $line" "^0 LAUNCHED .* family=$OTHER "
eq "$M: switch_family: one helper, both dispatches of one work, one dispatch.quota" \
  "$(launched) $(py 'sorted({e["dispatch"].get("work") for e in of("agent.dispatch")})') $(found dispatch.quota decision)" \
  "1 ['$RP'] ['switch_family']"
for d in defer give_up; do
  setup "$M" "$d"
  review
  eq "$M: $d: exit 4, no helper, the other family not tried" \
    "$rc $(launched) $(py '[e["dispatch"]["family"] for e in of("agent.dispatch")]') $(found dispatch.quota decision)" \
    "4 0 ['$FIRST'] ['$d']"
done

setup "$M" rules
review; r1="$rc $line"
review; r2="$rc $line"
review; r3="$rc $line"
has "$M: three launches: retry, wait, then the other family" "$r1 | $r2 | $r3" \
  "^7 QUOTA-WAIT until=.* \| 7 QUOTA-WAIT until=.* \| 0 LAUNCHED .* family=$OTHER "
eq "$M: …the decisions on record, one retry only" "$(found dispatch.quota decision)" "['retry', 'wait', 'switch_family']"
eq "$M: …the states the command was given" "$(python3 -c '
import json, os, sys
if not os.path.exists(sys.argv[1]):
    sys.exit(print("the command was not asked"))
print([(w.get("retried"), w.get("waited"), w.get("tried")) for w in map(json.loads, open(sys.argv[1]))])' "$STANDIN/quota_in.jsonl")" \
  "[(False, False, ['$FIRST']), (True, False, ['$FIRST']), (True, True, ['$FIRST'])]"
eq "$M: …and what it asks about" "$(python3 -c '
import json, os, re, sys
if not os.path.exists(sys.argv[1]):
    sys.exit(print("the command was not asked"))
w = json.loads(open(sys.argv[1]).readline())
print(w.get("task"), w.get("family"), w.get("model"), w.get("work"), bool(re.fullmatch(r"h-[0-9a-f]{16}", w.get("dispatch") or "")))' \
  "$STANDIN/quota_in.jsonl")" "plan-review $FIRST $(model_of "$FIRST") $RP True"

# ── failing ─────────────────────────────────────────────────────────────
for mode in fail slow garbage; do
  setup "$M" "$mode"
  t0=$SECONDS
  review
  took=$((SECONDS - t0))
  has "$M: the command goes wrong ($mode): the other family at once" "$rc $line" "^0 LAUNCHED .* family=$OTHER "
  eq "$M: …it was asked, and its failure is on record ($mode)" "$(asked) $(found dispatch.quota decision)" "1 ['cmd_failed']"
  eq "$M: …within the timeout ($mode)" "$([ "$took" -le 3 ] && echo yes || echo "no, $took s")" yes
done
setup "$M" extra
review
has "$M: output with extra fields: its decision is taken" "$rc $line" "^0 LAUNCHED .* family=$OTHER "
eq "$M: …and only the listed fields are recorded" \
  "$(found dispatch.quota why) $(py '"tok-123" in str(of("dispatch.quota")), "P3\x27" in str(of("dispatch.quota")), len(of("dispatch.quota"))')" \
  "['P3 resets later'] (False, False, 1)"

# ── stable ──────────────────────────────────────────────────────────────
setup "$M" wait
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
has "$M: without --work and --step the command is not asked: the other family at once" "$rc $(asked) $(flat "$out")" \
  "^0 0 .*LAUNCHED .* family=$OTHER "
eq "$M: …and both dispatches are their own work" \
  "$(py 'len(of("dispatch.quota")), [e["dispatch"].get("work") == e["dispatch"]["id"] for e in of("agent.dispatch")]')" '(0, [True, True])'

# ── panes ───────────────────────────────────────────────────────────────
for limit in limit_count limit_rate; do
  fresh "$M"
  if [ "$limit" = limit_rate ]; then
    echo '{"error":"limit_rate","retry_after":42}' > "$STANDIN/limit"
  else
    echo '{"error":"limit_count"}' > "$STANDIN/limit"
  fi
  review
  eq "$M: $limit: exit 7, no helper, the other family not tried" \
    "$rc $(launched) $(py '[e["dispatch"]["family"] for e in of("agent.dispatch")]')" "7 0 ['$M']"
  has "$M: $limit: the first line is PANE-FULL" "$line" '^PANE-FULL'
  eq "$M: $limit: the dispatch is abandoned for it" "$(py '[(e["agent"]["status"], e["agent"].get("reason")) for e in of("agent.end")]')" \
    "[('abandoned', '$limit')]"
done
has "$M: limit_rate: …with marspot's retry_after" "$line" '^PANE-FULL.*42'

# ── forged ──────────────────────────────────────────────────────────────
fresh "$M"
out=$(event dispatch.quota quota.decision=wait quota.work="$RP" quota.waitS=int:60 2>&1); rc=$?
eq "$M: a handwritten dispatch.quota is refused" "$rc $(py 'len(of("dispatch.quota"))')" '2 0'
done

echo
echo "quota_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
