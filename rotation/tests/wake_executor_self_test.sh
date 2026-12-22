#!/usr/bin/env bash
#
# Self-test for which executor recover.sh and watchdog.sh read once trigger.sh reopened one after a block:
# a real round's events (fixtures/reopened-superseded, home paths replaced), replayed up to a moment with the
# clock pinned there. In that round executor X (exec-ui-r11b, ag affd…) recorded its agent.end, the trigger
# blocked twice and reopened it each time (agent.start with agent.reopened), X reported ROTATION-OPEN and ended
# its reply at 02:23:56; at 03:11:50 the manager recorded manager.spawn for a new executor Y (exec-ui-r12,
# ag aec…), whose agent.start and rotation.start came at 03:12:09. X never recorded another agent.end.
#
# exit: 0 every case passed · 1 otherwise

set -u
export ROTATION_SESSION_STARTED=0  # not the start of a session that happens to run this test
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
FIX="$SCRIPT_DIR/fixtures/reopened-superseded"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
EV="$TMP/events.jsonl"
SESS=6edbd398-a564-4ad5-a77c-7b380813dd9d
X=affd92363e8f7433c
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] present in [$2]" ;; *) ok "$1" ;; esac; }

# a clean repository whose only commit is a day older than the round, so no commit reads as activity
mkdir -p "$REPO"
GIT_COMMITTER_DATE="1796776904 +0000" GIT_AUTHOR_DATE="1796776904 +0000" \
  git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c init.defaultBranch=develop \
  init -q
echo a > "$REPO/a.txt"
git -C "$REPO" add a.txt
GIT_COMMITTER_DATE="1796776904 +0000" GIT_AUTHOR_DATE="1796776904 +0000" \
  git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m "feat: first"

# upto <epoch>: the fixture's events recorded at or before that moment
upto() { python3 -c 'import json,sys
t = int(sys.argv[1])
for line in open(sys.argv[2]):
    if json.loads(line)["ts"] <= t:
        sys.stdout.write(line)' "$1" "$FIX/events.jsonl" > "$EV"; NOW=$1; }
# X's transcript: its last entry is the ROTATION-OPEN report, written when its reply ended (02:23:56)
transcript() {
  local f="$TMP/cfg/projects/-x-repo/$SESS/subagents/agent-$X.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '%s\n' '{"type":"user","message":{"content":"continue"}}' \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"ROTATION-OPEN reason=TRIG-1,TRIG-3 leftover=implement B0 in this round\n\ncommits: 0"}]}}' \
    '{"type":"attachment"}' > "$f"
  set_fixture_mtime "$f" 1796869436
}
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF=/dev/null ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$FIX/rotations.jsonl" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" CLAUDE_CODE_SESSION_ID="$SESS" ROTATION_NOW="$NOW" \
    ROTATION_REMOTE_PROBE_CMD= ROTATION_REMOTE_GREP_CMD= ROTATION_REMOTE_COLLECT_CMD= \
    ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
watch() { run "$BIN/watchdog.sh" --once --stale 1800 --wake 2400 --dirty 600; }
page() { run "$BIN/recover.sh" --no-probe; }

# ── X's transcript ends on its ROTATION-OPEN report: X has ended ──
transcript
upto 1796872326   # 03:12:06, after manager.spawn of Y, before Y registered: the moment the watchdog woke on X
out=$(watch); rc=$?
expect_eq "after the spawn of Y, before Y registered: no WAKE" "$rc" "0"
expect_not "and nothing names X" "$out" "$X"
expect_has "recover: no executor running" "$(page)" "running rotation executors: 0"

upto 1796872400   # 03:13:20, Y registered
out=$(watch); rc=$?
expect_eq "Y registered: no MULTI-EXECUTOR, no WAKE" "$rc" "0"
out=$(page)
expect_has "recover: Y is the one executor" "$out" "running rotation executors: 1 — exec-ui-r12(aec897161aa3651ed)"
expect_eq "recover: RESUME Y" "$(printf '%s\n' "$out" | tail -1)" "RESUME aec897161aa3651ed"

upto 1796871900   # 03:05:00, before the spawn, 2459 s after the last executor event: X ended on its report
out=$(watch); rc=$?
# no executor is running and nothing moved for over --stale: STALE sends the manager to recover.sh
expect_eq "X ended on ROTATION-OPEN, before any spawn: STALE, not WAKE" "$rc" "11"
expect_not "and nothing names X" "$out" "$X"
out=$(page)
expect_has "recover: X is resumable after the blocked trigger" "$out" "resumable: executor ended right after a blocked trigger"
expect_eq "recover: RESUME X" "$(printf '%s\n' "$out" | tail -1)" "RESUME $X"

# ── no transcript to read: X stays registered until another executor supersedes it ──
rm -rf "${TMP:?}/cfg"
upto 1796871900
out=$(watch); rc=$?
expect_eq "no transcript, no spawn yet: the stopped X is still the executor → WAKE" "$rc" "10"
expect_has "and the line names X" "$out" "agent=$X"

upto 1796872326
out=$(watch); rc=$?
expect_eq "no transcript: the manager.spawn of Y supersedes the reopened X → no WAKE" "$rc" "0"
expect_not "and nothing names X" "$out" "$X"

upto 1796872400
out=$(watch); rc=$?
expect_eq "no transcript, Y registered: no MULTI-EXECUTOR" "$rc" "0"
expect_has "recover: Y is the one executor" "$(page)" "running rotation executors: 1 — exec-ui-r12(aec897161aa3651ed)"

echo
echo "wake_executor_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
