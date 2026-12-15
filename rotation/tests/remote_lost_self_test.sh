#!/usr/bin/env bash
# token-scoped lost records, recovery, and a close that spares lost jobs until abandoned

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

play "job single $(printf %q "$(suite "$C1" '3 pass / 0 fail / 0 skip')")" 'exit 255'
n0=$(lines); out=$(gate "$C1" 2>&1); rc=$?
expect_eq "single: exit 255" "$rc" 255
expect_eq "single: lost job has the run's token and reason" \
  "$(since "$n0" remote.lost '(e["run"], e["remote"]["kind"], e["remote"]["reason"])')" "('$(token)', 'gate', 'ssh-255')"
SINGLE_PID=$(since "$n0" remote.start 'e["remote"]["pid"]')
out=$(collect "$C1" 2>&1); rc=$?
expect_eq "single: collected a completed job" "$rc" 0

play 'ev remote.start remote.kind=gate "remote.sha=$ROTATION_GATE_SHA" remote.log=sum.log remote.platforms=list:mac,linux,vision' \
  'ev remote.start remote.kind=gate-mac "remote.sha=$ROTATION_GATE_SHA" remote.log=/logs/mac.log remote.host=r1 remote.pid=int:11' \
  'ev remote.start remote.kind=gate-linux "remote.sha=$ROTATION_GATE_SHA" remote.log=/logs/linux.log remote.host=r2 remote.pid=int:22' \
  'ev remote.end remote.kind=gate-mac "remote.sha=$ROTATION_GATE_SHA" remote.log=/logs/mac.log remote.status=ok' 'exit 3'
n0=$(lines); out=$(gate "$C2" 2>&1); rc=$?
expect_eq "multi: exit 3" "$rc" 3
expect_eq "multi: only the registered unfinished platform is lost" \
  "$(since "$n0" remote.lost '(e["run"], e["remote"]["platform"], e["remote"]["host"], e["remote"]["reason"])')" \
  "('$(token)', 'linux', 'r2', 'no-marker')"
expect_has "multi: the missing platform is named" "$out" "platform\(s\) vision listed"
refused "multi: collect is unsupported" 13 "$C2" "multi-platform collect is not in this version"

play 'ev gate.end "gate.sha=$ROTATION_GATE_SHA" gate.pass=int:8 gate.fail=int:2 gate.skip=int:0' 'exit 255'
n0=$(lines); out=$(gate "$C3" 2>&1); rc=$?
expect_eq "contract: exit 255 passed through" "$rc" 255
expect_has "contract: warning names the failing gate.end" "$out" "WARN gate.contract .*sha=$C3 with 2 fail"
expect_eq "contract: no remote.lost" "$(count "$n0" remote.lost)" 0
refused "contract: the recorded failure is kept" 6 "$C3" "already has gate.end"

play "job ended $(printf %q "$(suite "$C4" '4 pass / 0 fail / 0 skip')")" \
  "ev remote.end remote.kind=gate remote.sha=$C4 remote.log=$RUNNER/ended.log remote.status=ok" 'exit 3'
n0=$(lines); out=$(gate "$C4" 2>&1); rc=$?
expect_eq "recorded remote.end: gate exit 3" "$rc" 3
expect_eq "recorded remote.end: no remote.lost" "$(count "$n0" remote.lost)" 0
n0=$(lines); out=$(collect "$C4" 2>/dev/null); rc=$?
expect_eq "recorded remote.end: collection succeeds" "$rc $out" "0 4 pass / 0 fail / 0 skip"
expect_eq "recorded remote.end: no duplicate" "$(count "$n0" remote.end)" 0

# ── the close spares a lost job until it is collected or given up ───────
# the runner is a recording ssh: the reaper's command for a pid is observed, never run
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/ssh" <<'EOF'
#!/bin/sh
echo "$*" >> "$SSH_CALLS"
echo "ended pid (recorded)"
EOF
chmod +x "$TMP/fakebin/ssh"
ln -s /bin/bash "$TMP/claude-sim"
SSH_CALLS="$TMP/ssh.calls"
START='Mon Jan  1 00:00:00 2001'
reap() {  # reap <rotationId>: a session-mode close of that round, under a fake session process
  : > "$SSH_CALLS"
  "$TMP/claude-sim" -c 'PATH="$1:$PATH" SSH_CALLS="$2" ROTATION_STATE_DIR="$3" ROTATION_EVENTS_LOG="$4" ROTATION_REAP_ROTATION_ID="$5" bash "$6/kill_stray_shells.sh"; exit $?' \
    reap "$TMP/fakebin" "$SSH_CALLS" "$STATE" "$EV" "$1" "$BIN" 2>&1
}
killed() { grep -c -- "-p $1)" "$SSH_CALLS" 2>/dev/null || true; }  # the command reads the pid's start time first
ev remote.start remote.kind=gate-linux "remote.sha=$C9" remote.log=/logs/reap-a.log "remote.marker=^DONE gate" remote.host=r2 remote.pid=int:777001 "remote.pidStart=$START"
ev remote.start remote.kind=gate-mac "remote.sha=$C9" remote.log=/logs/reap-b.log "remote.marker=^DONE gate" remote.host=r1 remote.pid=int:777002 "remote.pidStart=$START"
ev remote.lost remote.kind=gate-linux "remote.sha=$C9" remote.log=/logs/reap-a.log remote.reason=ssh-255
out=$(reap r-1)
expect_eq "reap: the lost job's pid is not ended" "$(killed 777001)" 0
expect_has "reap: a SPARE line names it and how it leaves that state" "$out" \
  "^SPARE pid 777001 on r2: gate-linux $C9 log /logs/reap-a.log is lost \(remote.lost ssh-255 .*remote.abandon remote.log=/logs/reap-a.log"
expect_eq "reap: an open job that is not lost is ended as before" "$(killed 777002)" 1
out=$(kenv bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "recover: the spared job is still listed with unknown end" "$out" "log=/logs/reap-a.log host=r2 .* end unknown \(remote.lost"
expect_not "recover: no end-it command for the lost job" "$(printf '%s\n' "$out" | grep -A4 'log=/logs/reap-a.log')" "end it"

# remote.abandon: only a lost job, with a reason
n0=$(lines)
out=$(kenv bash "$BIN/event.sh" remote.abandon remote.log=/logs/reap-b.log remote.reason=x 2>&1); rc=$?
expect_eq "abandon: a job that is not lost is refused (2)" "$rc" 2
expect_has "abandon: the refusal says why" "$out" "/logs/reap-b.log is not a lost job .*no remote.lost: the close ends it as it is"
out=$(kenv bash "$BIN/event.sh" remote.abandon remote.log=/logs/reap-a.log 2>&1); rc=$?
expect_eq "abandon: without a reason is refused (2)" "$rc" 2
out=$(kenv bash "$BIN/event.sh" remote.abandon "remote.log=$RUNNER/single.log" remote.reason=x 2>&1); rc=$?
expect_eq "abandon: a lost job already collected is refused (2)" "$rc:$(printf '%s' "$out" | grep -c 'its end is recorded')" "2:1"
expect_eq "abandon: nothing appended by the refusals" "$(lines)" "$n0"

ev remote.abandon remote.log=/logs/reap-a.log "remote.reason=the runner was reimaged"
expect_eq "abandon: recorded" "$(count "$n0" remote.abandon)" 1
out=$(kenv bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "recover: the given-up job is listed until the close ends it" "$out" "log=/logs/reap-a.log .* lost, given up \(remote.abandon .*: the runner was reimaged\): the next close ends its registered pid"
out=$(reap r-1)
expect_eq "reap after the abandon: the pid is ended" "$(killed 777001)" 1
expect_not "reap after the abandon: no SPARE line for it" "$out" "^SPARE pid 777001 "

# a job lost in one round and given up in the next: that next round's close ends it
ev remote.start remote.kind=gate-vision "remote.sha=$C9" remote.log=/logs/reap-c.log "remote.marker=^DONE gate" remote.host=r3 remote.pid=int:777003 "remote.pidStart=$START"
ev remote.lost remote.kind=gate-vision "remote.sha=$C9" remote.log=/logs/reap-c.log remote.reason=no-marker
reap r-1 >/dev/null
expect_eq "reap: lost in r-1, spared at its close" "$(killed 777003)" 0
printf '{"rotationId":"r-2","at":"x","ts":2,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" >> "$STATE/rotations.jsonl"
reap r-2 >/dev/null
expect_eq "reap: r-2's close leaves r-1's lost job alone" "$(killed 777003)" 0
ev remote.abandon remote.log=/logs/reap-c.log remote.reason=gone
expect_eq "abandon: recorded in r-2" "$(since "$(( $(lines) - 1 ))" remote.abandon 'e["rotationId"]')" "r-2"
reap r-2 >/dev/null
expect_eq "reap: the close of the round that gave it up ends it" "$(killed 777003)" 1
# a collected job (gate.end) is ended by its end, and gets no command at all
reap r-1 >/dev/null
expect_eq "reap: the collected single-platform job is not touched" "$(grep -c -- "-p $SINGLE_PID)" "$SSH_CALLS")" 0

# ── the event itself ────────────────────────────────────────────────────
n0=$(lines)
out=$(kenv bash "$BIN/event.sh" remote.lost remote.kind=gate remote.log=/logs/z.log remote.reason=timeout 2>&1); rc=$?
expect_eq "event: remote.lost with another reason is refused (2)" "$rc" 2
expect_has "event: the refusal names the two reasons" "$out" 'remote.reason=ssh-255 or remote.reason=no-marker'
expect_eq "event: nothing appended" "$(lines)" "$n0"

for bad in 'remote.platforms=' 'remote.platforms=list:' 'remote.platforms=list:mac,a b' 'remote.platforms=int:3'; do
  out=$(kenv bash "$BIN/event.sh" remote.start remote.kind=gate remote.log=/logs/z.log "$bad" 2>&1); rc=$?
  expect_eq "event: remote.start with $bad is refused (2)" "$rc" 2
done
expect_has "event: the refusal says what remote.platforms is" "$out" 'remote.platforms= is a non-empty list of platform names'
expect_eq "event: nothing appended for the bad lists" "$(lines)" "$n0"
ev remote.start remote.kind=gate remote.log=/logs/z.log remote.platforms=mac,linux
expect_eq "event: a comma-separated remote.platforms is written as a list" "$(since "$n0" remote.start 'e["remote"]["platforms"]')" "['mac', 'linux']"

echo "remote_lost_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
