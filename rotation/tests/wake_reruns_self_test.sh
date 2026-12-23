#!/usr/bin/env bash
#
# rotation kernel — a job run again in the log of its earlier run, a job that ran nothing, and a wait on a local queue,
# against a throwaway repository, through event.sh and the watchdog:
#
#   rerun     the terminal line of an earlier run in the same local log neither satisfies the executor.waiting of the
#             run going on nor makes it collectable; this run's own line does, also when the log was written anew
#   first     a log's first run, a run registered twice, and a remote.start of an older kernel are read whole
#   noresult  a job's own status no-result is shown and is no failed check; rc 3 alone never makes one of a fail
#   process   executor.waiting waiting.process=<pid>: no WAKE and no STALE while that shell runs, the WAKE once it ended;
#             refused for a shell that is not registered or not running
#   running   a remote job whose launcher lives, one whose log is being written, and for an hour a declared wait, are no
#             STALE; one whose launcher died, whose end is on record or whose marker is in its log is no sign of life
#   machine   a close segment that ends with 75 is recorded as no-result
#   status    an unknown remote.status is recorded with a warning
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"; EV="$TMP/events.jsonl"; ROT="$TMP/rotations.jsonl"
NOW=$(date +%s)
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] present in [$2]" ;; *) ok "$1" ;; esac; }

g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
export GIT_COMMITTER_DATE="$((NOW - 86400)) +0000"
mkdir -p "$REPO/.claude/rotation" "$REPO/logs"
g init -q -b develop
printf '.claude/\nlogs/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 3600))" "$(g rev-parse --short HEAD)" > "$ROT"
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" ROTATION_CONF=/dev/null \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" CLAUDE_CODE_SESSION_ID=sess-A ROTATION_REMOTE_GREP_CMD= \
    ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
event() { run bash "$BIN/event.sh" "$@" 2>&1; }
# the watchdog as it reads <seconds> from now
watch_in() { ROTATION_NOW=$(($(date +%s) + $1)) run "$BIN/watchdog.sh" --once --stale "${2:-100000}"; echo "rc=$?"; }
page() { run bash "$BIN/recover.sh" --no-probe; }
last() { python3 -c 'import json,sys; e=json.loads(open(sys.argv[1]).readlines()[-1]); print(eval(sys.argv[2]))' "$EV" "$1"; }

SHA=abc1234
LOG=logs/close-sweep.log
MARK='^DONE segment=sweep '
sweep() { event remote.start remote.kind=close.sweep remote.sha=$SHA "remote.log=${1:-$LOG}" "remote.marker=$MARK"; }
ended() { event remote.end remote.kind=close.sweep remote.sha=$SHA "remote.log=$LOG" remote.status="$1" "remote.rc=int:$2"; }
wait_sweep() { event executor.waiting "remote.log=$LOG" "remote.marker=$MARK"; }
# fresh: an executor at work, and a first sweep that was refused a runner
fresh() {
  rm -rf "${TMP:?}/cfg" "${TMP:?}/state" "${REPO:?}/logs"
  mkdir "$REPO/logs"; : > "$EV"
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start '"agent":{"name":"rotation-1","role":"rotation","model":"m","id":"ag-ex"},"managerSession":"sess-A"'
  sweep > /dev/null
  printf 'no runner\nDONE segment=sweep rc=3\n' > "$REPO/$LOG"
  ended fail 3 > /dev/null
}

# ── rerun ───────────────────────────────────────────────────────────────
fresh
sweep >/dev/null; echo "started again" >> "$REPO/$LOG"; wait_sweep >/dev/null
out=$(watch_in 400)
expect_eq "rerun: the line of the run before is no WAKE" "${out##*$'\n'}" "rc=0"
out=$(run bash "$BIN/recover.sh")
expect_not "rerun: …and the job is not collectable" "$out" "collect:"
expect_has "rerun: …the page says the wait is not satisfied" "$out" "satisfied=no"
echo "DONE segment=sweep rc=0" >> "$REPO/$LOG"
out=$(watch_in 400)
expect_has "rerun: this run's own line is the WAKE" "$out" "WAKE remote=$LOG is done"
expect_has "rerun: …and makes it collectable" "$(run bash "$BIN/recover.sh")" "collect:"
fresh
sweep "$REPO/./$LOG" >/dev/null; wait_sweep >/dev/null
out=$(watch_in 400)
expect_eq "rerun: the same log written another way is the same log" "${out##*$'\n'}" "rc=0"
fresh
printf 'no end of line' >> "$REPO/$LOG"
sweep >/dev/null; wait_sweep >/dev/null; printf '\nDONE segment=sweep rc=0\n' >> "$REPO/$LOG"
expect_has "rerun: a log whose last line had no end" "$(watch_in 400)" "is done"
fresh
python3 - "$EV" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]) if '"remote.end"' not in l]
open(sys.argv[1], 'w').writelines(lines)
PY
event remote.lost remote.kind=close.sweep remote.sha=$SHA "remote.log=$LOG" remote.reason=ssh-255 >/dev/null
event remote.abandon "remote.log=$LOG" remote.reason=rerun >/dev/null
sweep >/dev/null; wait_sweep >/dev/null
out=$(watch_in 400)
expect_eq "rerun: the line of a run that was lost and given up is no WAKE" "${out##*$'\n'}" "rc=0"
for how in shorter longer same; do
  fresh
  sweep >/dev/null; wait_sweep >/dev/null
  case "$how" in
    shorter) echo "DONE segment=sweep rc=0" > "$REPO/$LOG" ;;
    longer) { echo "DONE segment=sweep rc=0"; seq 1 200; } > "$REPO/$LOG" ;;
    same) sleep 0.1; printf 'no runner\nDONE segment=sweep rc=3\n' > "$REPO/$LOG" ;;
  esac
  expect_has "rerun: a log written anew, $how: its line is this run's" "$(watch_in 400)" "is done"
done

# ── first ───────────────────────────────────────────────────────────────
fresh
: > "$EV"; ev 3000 agent.start '"agent":{"name":"rotation-1","role":"rotation","model":"m","id":"ag-ex"}'
sweep >/dev/null
expect_eq "first: a log no run of which is on record has no position" "$(last '"logFrom" in e["remote"]')" False
wait_sweep >/dev/null
expect_has "first: …and is read whole" "$(watch_in 400)" "is done"
fresh
sweep >/dev/null; first=$(last 'e["remote"]["logFrom"]["bytes"]')
echo "DONE segment=sweep rc=0" >> "$REPO/$LOG"; sweep >/dev/null
expect_eq "first: a run registered twice keeps its position" "$(last 'e["remote"]["logFrom"]["bytes"]')" "${first:-a position}"
wait_sweep >/dev/null
expect_has "first: …so its line counts" "$(watch_in 400)" "is done"
fresh
ev 0 remote.start "\"remote\":{\"kind\":\"close.sweep\",\"sha\":\"$SHA\",\"log\":\"$LOG\",\"marker\":\"$MARK\"}"
wait_sweep >/dev/null
expect_has "first: a remote.start without a position reads the log whole, as before" "$(watch_in 400)" "is done"
fresh
event remote.start remote.kind=close.sweep remote.sha=$SHA remote.host=h1 "remote.log=$LOG" "remote.marker=$MARK" >/dev/null
expect_eq "first: a log on another host has no position" "$(last '"logFrom" in e["remote"]')" False
expect_has "first: nobody passes the position" "$(event remote.start remote.kind=x remote.log=/x remote.logFrom.bytes=int:1; echo "rc=$?")" "rc=2"

# ── noresult ────────────────────────────────────────────────────────────
fresh
expect_eq "noresult: rc 3 with status fail stays a fail: one check may have failed and another had no runner" \
  "$(last 'e["remote"]["status"], e["remote"]["rc"]')" "('fail', 3)"
expect_not "noresult: …the WAKE does not call it no-result" "$(watch_in 400)" "no-result"
sweep >/dev/null; out=$(ended no-result 3)
expect_eq "noresult: the job's own word is recorded" "$(last 'e["remote"]["status"], e["remote"]["rc"]')" "('no-result', 3)"
expect_has "noresult: …the WAKE says so" "$(watch_in 400)" "status=no-result rc=3 is on record"
expect_has "noresult: …and the page" "$(page)" "sha=$SHA status=no-result rc=3"
event remote.end remote.kind=bench-build remote.log=/x remote.status=fail remote.rc=int:3 >/dev/null
expect_eq "noresult: a bench build that failed with 3 is a fail" "$(last 'e["remote"]["status"]')" fail
check() {
  PYTHONPATH="$BIN" python3 -B -c 'import sys
from evidence_lib import check_of
e = {"kind": "remote.end", "ts": 5, "remote": {"kind": "close-segment", "sha": "abc1234", "log": "/x", "status": sys.argv[1], "rc": 3}}
print((check_of([e], {"try": 1, "ts": 1, "done": {"sha": "abc1234", "ts": 1}}, sys.argv[2]) or {}).get("state"))' "$1" "$REPO"
}
expect_eq "noresult: the arbiter reads it as the environment's, a fail as the product's" "$(check no-result) $(check fail)" "env fail"

# ── process ─────────────────────────────────────────────────────────────
fresh
sleep 300 & queue=$!
out=$(event executor.waiting "waiting.process=int:$queue"; echo "rc=$?")
expect_has "process: a shell nobody registered is refused" "$out" "rc=2"
expect_has "process: …with why" "$out" "no process.start of it"
event process.start "process.pid=int:$queue" 'process.what=studio-build cargo test' >/dev/null
out=$(event executor.waiting "waiting.process=int:$queue"; echo "rc=$?")
expect_has "process: a registered one is recorded" "$out" "rc=0"
ev 0 agent.stop '"agent":{"name":"rotation-1","role":"rotation","id":"ag-ex"}'
out=$(watch_in 2400 1800)
expect_eq "process: 40 min in the queue: no WAKE, no STALE" "${out##*$'\n'}" "rc=0"
expect_has "process: the page names it" "$(page)" "process $queue (running)"
kill "$queue"; wait "$queue" 2>/dev/null
expect_has "process: the shell gone, the executor silent: WAKE" "$(watch_in 400)" "WAKE process=$queue is done"
expect_has "process: waiting on one that is gone is refused" "$(event executor.waiting "waiting.process=int:$queue")" "it is not running"
event process.end "process.pid=int:$queue" >/dev/null
out=$(watch_in 200)
expect_eq "process: --wake counts from its process.end" "${out##*$'\n'}" "rc=0"
expect_has "process: …and past it is the WAKE" "$(watch_in 400)" "WAKE process=$queue is done"
event executor.note note.text=on >/dev/null
expect_not "process: an executor that moved on is not woken for it" "$(watch_in 400)" "WAKE process="
expect_has "process: a pid that is no number is refused" "$(event executor.waiting waiting.process=x; echo "rc=$?")" "rc=2"

# ── running ─────────────────────────────────────────────────────────────
fresh
sleep 300 & launcher=$!
event remote.start remote.kind=close.sweep remote.sha=$SHA remote.log=/r/sweep.log remote.host=h1 "remote.launcher=int:$launcher" >/dev/null
out=$(watch_in 2400 1800)
expect_eq "running: a job whose launcher lives is no STALE after 40 min" "${out##*$'\n'}" "rc=0"
expect_has "running: …it is after 12 h" "$(watch_in 45100 1800)" "STALE no event"
kill "$launcher"; wait "$launcher" 2>/dev/null
expect_has "running: the launcher gone, it is" "$(watch_in 2400 1800)" "STALE no event"
fresh
sweep >/dev/null; wait_sweep >/dev/null
echo "waiting for a lock" >> "$REPO/$LOG"
out=$(watch_in 2400 1800)
expect_eq "running: a declared wait whose log lacks the marker is no STALE after 40 min" "${out##*$'\n'}" "rc=0"
expect_has "running: …it is after 100 min, no launcher on record" "$(watch_in 6000 1800)" "STALE no event"
python3 -c 'import os,sys,time; os.utime(sys.argv[1], (time.time() + 5000,) * 2)' "$REPO/$LOG"
out=$(watch_in 6000 1800)
expect_eq "running: …not while its log is still written" "${out##*$'\n'}" "rc=0"
expect_has "running: …it is half an hour after the last write" "$(watch_in 7000 1800)" "STALE no event and no commit for 20"
fresh
event remote.start remote.kind=gate remote.sha=$SHA remote.log=logs/never.log "remote.marker=$MARK" >/dev/null
event executor.waiting remote.log=logs/never.log "remote.marker=$MARK" >/dev/null
expect_has "running: a declared wait whose log never appeared is STALE after 100 min" "$(watch_in 6000 1800)" "STALE no event"
fresh
sleep 300 & launcher=$!
event remote.start remote.kind=close.sweep remote.sha=$SHA "remote.log=$LOG" "remote.marker=$MARK" "remote.launcher=int:$launcher" >/dev/null
echo started >> "$REPO/$LOG"; wait_sweep >/dev/null
out=$(watch_in 9000 1800)
expect_eq "running: a declared wait whose launcher lives is no STALE after 150 min" "${out##*$'\n'}" "rc=0"
kill "$launcher"; wait "$launcher" 2>/dev/null
expect_has "running: …its launcher dead and no marker, it is after 40 min" "$(watch_in 2400 1800)" "STALE no event"
fresh
sweep >/dev/null; wait_sweep >/dev/null; ended fail 1 >/dev/null
expect_has "running: a declared wait whose job's end is on record without the marker is STALE after 40 min" "$(watch_in 2400 1800)" "STALE no event"
fresh
sleep 300 & launcher=$!
event remote.start remote.kind=close.sweep remote.sha=$SHA "remote.log=$LOG" "remote.marker=$MARK" "remote.launcher=int:$launcher" >/dev/null
echo "DONE segment=sweep rc=0" >> "$REPO/$LOG"
expect_has "running: a launcher that hangs after its job's marker is STALE after 40 min" "$(watch_in 2400 1800)" "STALE no event"
kill "$launcher"; wait "$launcher" 2>/dev/null

# waited for together with a worker, both have to be over
fresh
sweep >/dev/null
ev 200 agent.start '"agent":{"name":"w-a","role":"worker","model":"m","id":"ag-wa"}'
event executor.waiting workers=list:w-a "remote.log=$LOG" "remote.marker=$MARK" >/dev/null
event agent.end 'agent=raw:{"name":"w-a","role":"worker","model":"m","id":"ag-wa","status":"ok"}' >/dev/null
event agent.stop 'agent=raw:{"name":"rotation-1","role":"rotation","id":"ag-ex"}' >/dev/null
out=$(watch_in 1000)
expect_eq "running: the worker ended, the job it is waited for with has not: no WAKE" "${out##*$'\n'}" "rc=0"
echo "DONE segment=sweep rc=0" >> "$REPO/$LOG"
expect_has "running: …the marker written: WAKE" "$(watch_in 1000)" "WAKE workers=w-a remote=$LOG is done"

# ── machine ─────────────────────────────────────────────────────────────
fresh
event remote.start remote.kind=close.lint remote.sha=$SHA remote.log=/r/lint.log >/dev/null
out=$(event remote.end remote.log=/r/lint.log remote.status=fail remote.rc=int:75)
expect_eq "machine: a close segment that ends with 75 got no machine: no-result" "$(last 'e["remote"]["status"], e["remote"]["rc"]')" "('no-result', 75)"
expect_has "machine: …said" "$out" "got no machine"
event remote.end remote.kind=close.lint remote.sha=$SHA remote.status=fail remote.rc=int:1 >/dev/null
expect_eq "machine: one that ends with 1 failed" "$(last 'e["remote"]["status"]')" fail
event remote.end remote.kind=test remote.sha=$SHA remote.status=fail remote.rc=int:75 >/dev/null
expect_eq "machine: another job's 75 stays its own word" "$(last 'e["remote"]["status"]')" fail

# ── status ──────────────────────────────────────────────────────────────
out=$(event remote.end remote.kind=test remote.sha=$SHA remote.status=passed remote.rc=int:0; echo "rc=$?")
expect_has "status: a word the kernel does not know is recorded" "$out $(last 'e["remote"]["status"]')" "rc=0 passed"
expect_has "status: …with a warning naming the ones it knows" "$out" "none of ok, fail, abandoned, timeout, no-result"
expect_not "status: a known one gets none" "$(event remote.end remote.kind=test remote.sha=$SHA remote.status=ok)" "warning"

echo
echo "wake_reruns_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
