#!/usr/bin/env bash
# exercise watchdog decisions against events written by an actual gate adapter invocation

set -u
export ROTATION_SESSION_STARTED=0  # not the start of a session that happens to run this test
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

watch() {
  ROTATION_NOW=$(($(date +%s) + 390)) kenv bash "$BIN/watchdog.sh" --once --wake 60 --stale 86400
}

printf 'waiting\n' > "$TMP/inbox"
play "job pending $(printf %q "$(suite "$C1" '3 pass / 0 fail / 0 skip')")" \
  "ev executor.waiting remote.log=$TMP/inbox 'remote.marker=^DONE$'" \
  'ev remote.end remote.kind=bench remote.log=/logs/unrelated.log remote.status=ok' 'exit 3'
n0=$(lines); out=$(gate "$C1" 2>&1); rc=$?
expect_eq "gate exits 3 with a waiting and a lost runner job" "$rc" 3
expect_eq "gate.exit and remote.lost follow the waiting" \
  "$(since "$n0" gate.exit 'e["exit"]["rc"]') $(since "$n0" remote.lost 'e["remote"]["reason"]')" '3 no-marker'
out=$(watch); rc=$?
expect_eq "unmet waiting still holds the watchdog" "$rc" 0
expect_not "no spurious WAKE after an unfinished gate" "$out" '^WAKE'
out=$(kenv bash "$BIN/recover.sh")
expect_has "the waiting is still in force" "$out" 'still waiting=yes · satisfied=no'
printf 'DONE\n' > "$TMP/inbox"
out=$(watch); rc=$?
expect_eq "the existing WAKE fires once the marker is present" "$rc" 10
expect_has "WAKE names the awaited marker" "$out" "WAKE remote=$TMP/inbox is done"

: > "$EV"
play "job ended $(printf %q "$(suite "$C2" '3 pass / 0 fail / 0 skip')")" \
  "ev remote.end remote.kind=gate remote.sha=$C2 remote.log=$RUNNER/ended.log remote.status=ok" 'exit 3'
n0=$(lines); out=$(gate "$C2" 2>&1); rc=$?
expect_eq "a gate.exit followed the remote.end" "$rc $(count "$n0" gate.exit)" "3 1"
out=$(watch); rc=$?
expect_eq "gate.exit does not suppress the existing remote.end WAKE" "$rc" 10
expect_has "WAKE names the existing remote.end" "$out" "WAKE remote.end kind=gate sha=$C2"

echo "gate_watch_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
