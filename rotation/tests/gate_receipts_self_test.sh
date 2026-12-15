#!/usr/bin/env bash
# exercise the launcher's local evidence when the event log does not show a competing run, launch or exit

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

S=$(newc)
cat > "$TMP/earlier.sh" <<EOF_SCENE
job earlier $(printf %q "$(suite "$S" '3 pass / 0 fail / 0 skip')")
touch "$TMP/earlier.ready"
for i in {1..60}; do
  [ ! -e "$TMP/earlier.release" ] || break
  sleep 1
done
ev gate.end "gate.sha=$S" gate.pass=int:1 gate.fail=int:2 gate.skip=int:0
exit 1
EOF_SCENE
kenv env GATE_PLAY="$TMP/earlier.sh" bash "$BIN/adapter_run.sh" gate "$S" > "$TMP/earlier.out" 2>&1 &
EARLIER=$!; PIDS+=("$EARLIER")
for i in {1..30}; do
  [ ! -e "$TMP/earlier.ready" ] || break
  sleep 1
done
expect_eq "the older same-sha launcher has registered its job" "$(count 0 remote.start)" 1
earlier_token=$(token)
play "job later $(printf %q "$(suite "$S" '9 pass / 0 fail / 0 skip')")" 'exit 255'
out=$(gate "$S" 2>&1); rc=$?
expect_eq "the latest same-sha launcher exited 255" "$rc" 255
expect_eq "the earlier launcher is still alive" "$(kill -0 "$EARLIER" && echo yes)" yes
refused "an earlier launcher of the same commit is still alive" 12 "$S" "launcher.*$earlier_token|$earlier_token.*launcher"
touch "$TMP/earlier.release"
wait "$EARLIER"; rc=$?; PIDS=()
expect_eq "the earlier launcher exits with the failing result" "$rc" 1
expect_eq "the earlier run recorded its failure" "$(since 0 gate.end "e['gate']['fail'] if e.get('run') == '$earlier_token' else 0" | grep -x 2)" 2
refused "after the earlier run fails, its gate.end blocks the latest run's collect" 6 "$S"

S=$(newc)
play "job reused $(printf %q "$(suite "$S" '8 pass / 0 fail / 0 skip')")" \
  "job reused $(printf %q "$(suite "$S" '1 pass / 7 fail / 0 skip' 1)")"
n0=$(lines); out=$(gate "$S" 2>&1); rc=$?
expect_eq "the second invocation refused to start with the same wrapper path" "$rc" 73
expect_eq "there is only one remote.start for the two invocations" "$(count "$n0" remote.start)" 1
refused "the first log cannot represent two launch attempts" 11 "$S" "launch attempts"

S=$(newc)
REALPY=$(command -v python3)
mkdir -p "$TMP/write-shim"
cat > "$TMP/write-shim/python3" <<EOF_SHIM
#!/bin/sh
for arg do
  if [ "\$arg" = kind=gate.exit ]; then
    printf 'failed\n' > "$TMP/gate.exit.failed"
    exit 70
  fi
done
exec "$REALPY" "\$@"
EOF_SHIM
chmod +x "$TMP/write-shim/python3"
play "job verdict $(printf %q "$(suite "$S" '10 pass / 0 fail / 0 skip')")" 'exit 1'
n0=$(lines); out=$(PATH_PREFIX="$TMP/write-shim" gate "$S" 2>&1); rc=$?
expect_eq "the adapter received the project command's exit 1" "$rc" 1
expect_eq "the injected event append failed" "$(cat "$TMP/gate.exit.failed")" failed
expect_eq "no gate.exit was written for the failed append" "$(count "$n0" gate.exit)" 0
refused "the local exit receipt blocks collecting a gate that exited 1" 12 "$S" "exited 1"

for mismatch in order kind host; do
  S=$(newc)
  before=()
  after=()
  start='ev remote.start remote.kind=bench remote.log=/logs/aux.log remote.host=r2'
  case "$mismatch" in
    order) before=('ev remote.end remote.kind=bench remote.log=/logs/aux.log remote.host=r2 remote.status=ok') ;;
    kind) after=('ev remote.end remote.kind=report remote.log=/logs/aux.log remote.host=r2 remote.status=ok') ;;
    host) after=('ev remote.end remote.kind=bench remote.log=/logs/aux.log remote.host=r3 remote.status=ok') ;;
  esac
  play ${before[@]+"${before[@]}"} "$start" ${after[@]+"${after[@]}"} \
    "job aux $(printf %q "$(suite "$S" '7 pass / 0 fail / 0 skip')")" 'exit 255'
  gate "$S" >/dev/null 2>&1
  refused "$mismatch: an unrelated end cannot satisfy an auxiliary start" 11 "$S" "recorded no remote.end"
done

S=$(newc)
play "job contested $(printf %q "$(suite "$S" '5 pass / 0 fail / 0 skip')")" \
  "ev remote.end remote.kind=bench remote.log=$RUNNER/contested.log remote.host=r3 remote.status=ok" 'exit 255'
n0=$(lines); gate "$S" >/dev/null 2>&1
expect_eq "remote.lost: an unrelated end does not close the runner job" "$(count "$n0" remote.lost)" 1
n0=$(lines); out=$(collect "$S" 2>&1); rc=$?
expect_eq "collect: a distinct end leaves one gate remote.end to append" \
  "$rc $(since "$n0" remote.end 'e["remote"]["kind"]')" "0 gate"

echo "gate_receipts_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
