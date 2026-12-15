#!/usr/bin/env bash
# refusals that require comparing the event snapshot and the identified run

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

lost() {
  play "job g $(printf %q "$(suite "${2:-$1}" '9 pass / 0 fail / 0 skip')")" 'exit 255'
  gate "$1" >/dev/null 2>&1
}

X=abcdef1111111111111111111111111111111111
Y=abcdef2222222222222222222222222222222222
ev remote.start remote.kind=gate "remote.sha=$X" remote.log=/logs/x.log
ev remote.start remote.kind=gate "remote.sha=$Y" remote.log=/logs/y.log
refused "a prefix of two shas on record" 2 abcdef "names more than one commit"
refused "fewer than four hex digits" 2 abc "is not a sha"

tree=$(g rev-parse "HEAD^{tree}")
: > "$TMP/made"
collision=
for i in $(seq 1 3000); do
  h=$(echo "x$i" | g commit-tree "$tree" -p HEAD)
  prefix=${h:0:4}
  if grep -q "^$prefix" "$TMP/made"; then
    collision=$prefix
    break
  fi
  echo "$h" >> "$TMP/made"
done
expect_has "git produced a colliding commit prefix" "$collision" '^[0-9a-f]{4}$'
ev remote.start remote.kind=gate "remote.sha=$h" remote.log=/logs/ga.log
refused "a prefix of two commits in git" 2 "$collision" "names more than one commit"

S=$(newc); lost "$S" "${S:0:6}"
refused "six hex digits in the parser result" 8 "$S"
S=$(newc); lost "$S" "${S:0:7}"
out=$(collect "${S:0:12}" 2>&1); rc=$?
expect_eq "seven hex digits in the parser result: collected" "$rc" 0
expect_has "the result names the full sha" "$out" "^gate --collect: collected $S run=[0-9a-f]{32}$"
expect_has "the parser got the full sha" "$(tail -n 7 "$PARSE_CALLS")" "args $S "

S=$(newc); lost "$S"; prior=$(runlog g)
lost "$S" "${S:0:7}"; latest=$(runlog g)
printf 'old output\n' >> "$prior"
expect_not "sequential runs using one project path have distinct wrapper log paths" "$latest" "^$prior$"
out=$(collect "$S" 2>&1); rc=$?
expect_eq "an invalid earlier wrapper log does not taint the latest run" "$rc" 0
expect_has "the gate.end records the latest copy's token" "$out" "run=$(token)$"

S=$(newc)
play "job a $(printf %q "$(suite "$S" '3 pass / 0 fail / 0 skip')")" \
  "job b $(printf %q "$(suite "$S" '4 pass / 0 fail / 0 skip')")" 'exit 255'
gate "$S" >/dev/null 2>&1
refused "two jobs in a single-platform gate" 11 "$S" "2 gate rows"

S=$(newc); lost "$S"; T=$(token)
RUN=$T ev gate.end "gate.sha=$C1" gate.pass=int:1 gate.fail=int:0 gate.skip=int:0
refused "a gate.end of the right run and a different sha" 6 "$S" "already has gate.end"

S=$(newc); lost "$S"
cp "$EV" "$TMP/whole.jsonl"
printf 'null\n' >> "$EV"
refused "a non-object event after gate.start" 11 "$S" "is not a JSON object"
cp "$TMP/whole.jsonl" "$EV"
printf '{"kind":"note.cut"}' >> "$EV"
refused "a complete object without a trailing newline" 11 "$S" "does not end with a newline"
cp "$TMP/whole.jsonl" "$EV"

cat > "$TMP/fetch_rewrite.sh" <<'SH'
python3 - "$EVENT_FILE" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
data = path.read_bytes()
assert b'"note":"original"' in data
path.write_bytes(data.replace(b'"note":"original"', b'"note":"modified"'))
PY
cat "$2" > "$3"
SH
printf '{"kind":"note.example","note":"original"}\n' >> "$EV"
project_sh "export ROTATION_GATE_COLLECT_FETCH_CMD=$TMP/fetch_rewrite.sh" "export EVENT_FILE=$EV"
n0=$(lines); d0=$(digest); out=$(collect "$S" 2>&1); rc=$?
expect_eq "same-size log rewrite during fetch is refused" "$rc" 11
expect_has "the refusal says the events log changed" "$out" "events log changed during the collect"
expect_eq "the fetch appended no collect event" "$(lines)" "$n0"
expect_not "the fetch actually changed the digest" "$(digest)" "^$d0$"
project_sh

path="$TMP/rejected-log"; mkdir "$path"
play "echo ran > $TMP/unrecorded.ran" 'exit 0'
out=$(ROTATION_EVENTS_LOG="$path" gate "$C5" 2>&1); rc=$?
expect_eq "gate.start append fails: adapter exits 2" "$rc" 2
expect_has "gate.start append fails: named on stderr" "$out" "gate.start was not recorded"
expect_eq "gate.start append fails: gate command never runs" "$([ -e "$TMP/unrecorded.ran" ] && echo yes || echo no)" no

echo "collect_guard_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
