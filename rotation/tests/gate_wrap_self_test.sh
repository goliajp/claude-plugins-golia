#!/usr/bin/env bash
# the gate wrapper owns its capture file and starts only in the local launcher tree

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

for shell in sh bash zsh dash; do
  if ! command -v "$shell" >/dev/null; then
    echo "skip $shell: unavailable"
    continue
  fi
  S=$(newc); name="$shell/job"
  job_cmd="printf '%s' 'suite output'; printf '%s' ' on stderr' >&2; exec sh -c 'exit 3'"
  play "job '$name' $(printf %q "$job_cmd")"
  n0=$(lines); out=$(SSH_SHELL="$shell" gate "$S" 2>&1); rc=$?
  T=$(token); file=$(runlog "$name")
  expect_eq "$shell: wrapper returns the subshell status" "$rc" 3
  expect_eq "$shell: wrapper created its own file with the RUN, output and END" \
    "$(cat "$file")" "$(printf 'ROTATION-RUN %s kind=gate sha=%s\nsuite output on stderr\nROTATION-END %s rc=3' "$T" "$S" "$T")"
  expect_has "$shell: wrapper output reaches the launcher" "$out" '^suite output on stderr$'
  expect_eq "$shell: exactly one remote.start" "$(count "$n0" remote.start)" 1
done
expect_eq "ssh never inherits descriptor 198" "$(cat "$SSH_NOTE")" ""

S=$(newc)
job_cmd="printf original > '$RUNNER/reused.log'; echo gate sha=$S; echo '8 pass / 0 fail / 0 skip'; exit 0 # trailing comment"
play "job reused $(printf %q "$job_cmd")" 'exit 255'
out=$(gate "$S" 2>&1); rc=$?
expect_eq "job using the project log: gate exit" "$rc" 255
expect_eq "the project log contains only project output" "$(cat "$RUNNER/reused.log")" original
out=$(collect "$S" 2>&1); rc=$?
expect_eq "collect uses the wrapper log and returns successfully" "$rc" 0
expect_has "collect counted the job output from the wrapper log" "$out" '^8 pass / 0 fail / 0 skip$'

done_token=$(token)
S=$(newc)
play 'exit 3'
gate "$S" >/dev/null 2>&1
open_token=$(token)
python3 "$BIN/gate_live.py" prune "$STATE/gate-run" "$EV" "$(hostname)"
expect_eq "round-close pruning removes a released lock for a collected gate" \
  "$([ -e "$STATE/gate-run/$done_token.live" ] && echo present || echo gone)" gone
expect_eq "round-close pruning keeps the lock file for an uncollected gate" \
  "$([ -e "$STATE/gate-run/$open_token.live" ] && echo present || echo gone)" present

for shape in file symlink; do
  S=$(newc)
  play "existing=$RUNNER/collision.log.rotation-\$ROTATION_GATE_RUN-gate" \
    "printf kept > $RUNNER/target-$shape" \
    "if [ '$shape' = file ]; then cp $RUNNER/target-$shape \"\$existing\"; else ln -s $RUNNER/target-$shape \"\$existing\"; fi" \
    "job collision 'echo ran > $TMP/collision.ran'"
  n0=$(lines); out=$(gate "$S" 2>&1); rc=$?
  expect_eq "$shape: pre-existing wrapper log yields 73" "$rc" 73
  expect_has "$shape: creation error says the job did not start" "$out" 'the job was not started'
  expect_eq "$shape: no remote.start" "$(count "$n0" remote.start)" 0
  expect_eq "$shape: the pre-existing file stays whole" "$(cat "$(runlog collision)")" kept
  expect_eq "$shape: job never ran" "$([ -e "$TMP/collision.ran" ] && echo yes || echo no)" no
done

S=$(newc)
play "job detached $(printf %q "$(suite "$S" '5 pass / 0 fail / 0 skip')") 198>&-" 'exit 255'
n0=$(lines); out=$(gate "$S" 2>&1); rc=$?
expect_eq "detached job still runs" "$rc" 255
expect_has "detached job is outside the launcher tree" "$out" 'outside the launcher tree'
expect_eq "detached job row is unwrapped" "$(since "$n0" remote.start 'e["remote"].get("wrapped")')" None
refused "detached job cannot be collected" 13 "$S"

S=$(newc)
sed -i.bak 's/^ROTATION_GATE_WRAP=1$/ROTATION_GATE_WRAP=0/' "$TMP/rotation.conf"
project_sh 'export ROTATION_GATE_WRAP=1'
play "job nowrap $(printf %q 'printf old-text')" 'exit 3'
n0=$(lines); out=$(ROTATION_GATE_WRAP=1 gate "$S" 2>&1); rc=$?
expect_eq "conf is the only source of the wrapper switch" "$rc $(since "$n0" remote.start 'e["remote"].get("wrapped")')" "3 None"
expect_eq "unwrapped command text matches the legacy SSH invocation" "$(cat "$SSH_NOTE.text")" \
  'set -- $(ps -o lstart= -p $$); echo "ROTATION_REMOTE_PID=$$ $*"; printf old-text'

echo "gate_wrap_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
