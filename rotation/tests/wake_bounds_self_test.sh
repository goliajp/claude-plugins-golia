#!/usr/bin/env bash
#
# rotation kernel — every watchdog hold ends without a signal that may never come, and the records around the
# holds, against a throwaway repository with hand-written events and transcripts:
#
#   worktree   the SubagentStop hook fired in a linked worktree (an isolation: worktree agent) writes to the main
#              tree's events
#   dispatch   an allowed dispatch with no check holds `WAKE executor stopped` only while the executor's reply is
#              seen through the hook alone, the hook will check that type, its caller runs and no agent was
#              registered after it
#   remote     an executor.waiting whose marker cannot be checked holds the stop WAKE only while it is this round's,
#              not moved on from, not answered by a remote.end of the same log (host:path or host + path), and
#              younger than 3 × ROTATION_WORKER_STALE
#   call       the executor's transcript ending on an unanswered Agent call is a foreground wait for STALE, up to
#              ROTATION_OPEN_WORKER_STALE
#   agent_log  a worker registered without its id (an executor following the text before 2.5.0) is recorded, warned
#   paused     the executor's text and the recovery doc say who ends an agent that paused and answered
#   permit     a permit id already issued cannot be issued again
#   deviation  the deviation.reported ids are the watch pass's own
#   unverified the round's close counts its executor as ended
#   carve-out  recover_lib.py is marked and not longer than at 2.4.1
#
# exit: 0 every case passed · 1 otherwise

set -u
export ROTATION_SESSION_STARTED=0  # not the start of a session that happens to run this test
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
KDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
EV="$TMP/events.jsonl"
ROT="$TMP/rotations.jsonl"
NOW=$(date +%s)
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] present in [$2]" ;; *) ok "$1" ;; esac; }

g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
export GIT_COMMITTER_DATE="$((NOW - 86400)) +0000"
mkdir -p "$REPO/.claude/rotation"
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
C0=$(g rev-parse --short HEAD)
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 3600))" "$C0" > "$ROT"

agent() { printf '"agent":{"name":"%s","role":"%s","model":"m"%s}' "$1" "$2" "${3:+,$3}"; }
CONF=/dev/null
GREP_CMD=
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" CLAUDE_CODE_SESSION_ID=sess-A ROTATION_CONF="$CONF" \
    ROTATION_REMOTE_GREP_CMD="$GREP_CMD" ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
watch() { run "$BIN/watchdog.sh" --once "$@"; }
TXD="$TMP/cfg/projects/-x-repo/sess-A/subagents"
# tx <agent id> <seconds ago> <kind: done|agent> : a transcript ending on a finished reply, or on an unanswered Agent call
tx() {
  local f="$TXD/agent-$1.jsonl"
  mkdir -p "$TXD"
  case "$3" in
    done) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
            '{"type":"assistant","message":{"content":[{"type":"text","text":"done for now"}]}}' > "$f" ;;
    agent) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
             '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu7","name":"Agent","input":{"subagent_type":"rotation:worker","prompt":"p"}}]}}' > "$f" ;;
  esac
  set_fixture_mtime "$f" "$((NOW - $2))"
}
fresh() {  # an executor (ag-ex, sess-A) whose reply ended 400 s ago, seen in its transcript
  rm -rf "${TMP:?}/cfg" "${TMP:?}/state"
  : > "$EV"
  unset ROTATION_NOW
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  tx ag-ex 400 done
}
fresh_hook() {  # the same executor with no transcript anywhere: its reply's end is the hook's agent.stop
  fresh
  rm -rf "${TMP:?}/cfg"
  ev 400 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
}
dispatch() {  # dispatch <seconds ago> <id> <subagentType> <type or null>
  ev "$1" agent.dispatch "\"dispatch\":{\"id\":\"$2\",\"toolUseId\":\"$2\",\"decision\":\"allow\",\"subagentType\":\"$3\",\"type\":$4,\"role\":\"worker\",\"isolation\":\"worktree\",\"caller\":{\"agentId\":\"ag-ex\"}}"
}
later() { ROTATION_NOW=$((NOW + $1)); export ROTATION_NOW; }

# ── worktree: the hook fired in a linked worktree ───────────────────────
fresh
mkdir -p "$REPO/.claude/rotation-state"
ev 900 agent.start "$(agent w-t worker '"id":"ag-wt"')"
cp "$EV" "$REPO/.claude/rotation-state/events.jsonl"
g worktree add -q "$REPO/.claude/worktrees/agent-wt" -b wt-branch
out=$(cd "$REPO/.claude/worktrees/agent-wt" && printf '{"session_id":"sess-A","hook_event_name":"SubagentStop","agent_id":"ag-wt","agent_type":"rotation:worker","agent_transcript_path":"%s"}' "$TMP/none.jsonl" \
  | env -u ROTATION_PROJECT_DIR -u ROTATION_STATE_DIR -u HARDEV_EVENTS_LOG -u ROTATION_EVENTS_LOG ROTATION_PROJECT_SH=/dev/null ROTATION_CONF=/dev/null \
    bash "$BIN/subagent_stop_hook.sh" 2>&1); rc=$?
expect_eq "worktree: the hook exits 0" "$rc" "0"
expect_eq "worktree: the worker's agent.end is in the main tree's events" \
  "$(tail -1 "$REPO/.claude/rotation-state/events.jsonl" | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e["kind"], e["agent"]["id"])')" "agent.end ag-wt"
expect_eq "worktree: nothing written inside the worktree" "$(ls "$REPO/.claude/worktrees/agent-wt/.claude" 2>/dev/null)" ""
g worktree remove --force "$REPO/.claude/worktrees/agent-wt"
rm -rf "${REPO:?}/.claude/rotation-state"

# ── dispatch: what a dispatch with no check holds ───────────────────────
fresh
dispatch 1500 tu-x Explore null
out=$(watch --stale 100000); rc=$?
expect_has "dispatch: executor transcript ends its reply, an Explore dispatch with no check: the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh
dispatch 1500 tu-w rotation:worker '"worker"'
out=$(watch --stale 100000); rc=$?
expect_has "dispatch: executor transcript ends its reply, a worker dispatch with no check: the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh_hook
dispatch 1500 tu-x Explore null
out=$(watch --stale 100000); rc=$?
expect_has "dispatch: reply seen by the hook only, an Explore dispatch (never checked): the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh_hook
dispatch 1500 tu-w rotation:worker '"worker"'
out=$(watch --stale 100000); rc=$?
expect_eq "dispatch: reply seen by the hook only, a worker dispatch with no check yet: held" "$rc" "0"
ev 1000 agent.start "$(agent w-1 worker '"id":"ag-w1"')"
ev 1000 agent.end "$(agent w-1 worker '"id":"ag-w1","status":"ok"')"
out=$(watch --stale 100000); rc=$?
expect_has "dispatch: …a worker registered with its id after it: the stop WAKE" "$rc $out" "10 WAKE executor stopped"

# ── remote: a marker that cannot be checked ─────────────────────────────
fresh
ev 2500 executor.waiting '"remote":{"log":"lx64:/root/work/x/run.log","marker":"^DONE"}'
out=$(watch --stale 100000); rc=$?
expect_eq "remote: a waiting this round, not moved on from, within the bound: held" "$rc" "0"
ev 2000 preflight.end '"preflight":{"status":"ok"}'
out=$(watch --stale 100000); rc=$?
expect_has "remote: the executor moved on (preflight.end after it): the stop WAKE" "$rc $out" "10 WAKE executor stopped"
later 864000
out=$(watch --stale 100000000); rc=$?
expect_eq "remote: …and ten days later still not held" "$rc" "10"
fresh
ev 3700 executor.waiting '"remote":{"log":"lx64:/root/work/x/run.log","marker":"^DONE"}'
printf 'ROTATION_WORKER_STALE=10000\n' > "$TMP/long.conf"
out=$(CONF="$TMP/long.conf" watch --stale 100000); rc=$?
expect_has "remote: a waiting from before this round: the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh
ev 2000 executor.waiting '"remote":{"log":"lx64:/root/work/x/run.log","marker":"^DONE"}'
ev 1000 remote.end '"remote":{"host":"lx64","log":"/root/work/x/run.log","status":"ok"}'
out=$(watch --stale 100000); rc=$?
expect_has "remote: remote.end of host lx64 + /root/work/x/run.log answers lx64:/root/work/x/run.log" "$rc $out" "10 WAKE executor stopped"
fresh
ev 2000 executor.waiting '"remote":{"log":"lx64:/root/work/x/run.log","marker":"^DONE"}'
printf 'ROTATION_WORKER_STALE=500\n' > "$TMP/short.conf"
out=$(CONF="$TMP/short.conf" watch --stale 100000); rc=$?
expect_has "remote: past 3 × ROTATION_WORKER_STALE: the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh
echo DONE > "$REPO/gate-12:30.log"
ev 2000 executor.waiting '"remote":{"log":"gate-12:30.log","marker":"^DONE"}'
out=$(watch --stale 100000); rc=$?
expect_has "remote: a local log whose name holds a colon is read here: the waiting WAKE" "$rc $out" "10 WAKE remote=gate-12:30.log is done"
rm -f "${REPO:?}/gate-12:30.log"

# ── call: the executor waits in a foreground Agent call ─────────────────
fresh
tx ag-ex 2000 agent
dispatch 2000 tu-c rotation:worker '"worker"'
out=$(watch); rc=$?
expect_has "call: an unanswered Agent call 2000 s old, no registration: no STALE" "$rc $out" "0 OK"
expect_has "…naming the call" "$out" "rotation-1's Agent call"
later 5300
out=$(watch --stopped 100000000); rc=$?
expect_has "call: past ROTATION_OPEN_WORKER_STALE: STALE naming the call" "$rc $out" "11 STALE call rotation-1's Agent call open for 7300 s"

# ── agent_log: a worker without its id ──────────────────────────────────
fresh
out=$(run bash "$BIN/agent_log.sh" start w-old worker m "t" 2>&1); rc=$?
expect_eq "agent_log: start of a worker without ROTATION_AGENT_ID is recorded" "$rc $(tail -1 "$EV" | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e["kind"], e["agent"]["name"], e["agent"].get("id"))')" "0 agent.start w-old None"
expect_has "…with a warning" "$out" "warning: worker w-old registered without ROTATION_AGENT_ID"
out=$(run bash "$BIN/agent_log.sh" end w-old 2>&1); rc=$?
expect_eq "…and its end by name" "$rc" "0"
out=$(run bash "$BIN/agent_log.sh" start rotation-2 rotation m "t" 2>&1); rc=$?
expect_eq "agent_log: an executor without its id is still refused" "$rc" "2"

# ── paused: who ends an agent that answered with a task left running ────
expect_has "paused: the executor records the end of an agent whose result reached it" "$(cat "$KDIR/agents/executor.md")" "record its \`end\` even when the hook recorded \`agent.stop\` with \`paused\`"
expect_has "paused: the recovery doc names the case" "$(cat "$KDIR/docs/recovery.md")" "The caller that received the answer records \`agent_log.sh end\` for it"

# ── permit: an id is issued once ────────────────────────────────────────
fresh
issue() { run bash "$BIN/event.sh" permit.issue permit.id="$1" permit.type=worker permit.model=claude-opus-x permit.effort=high permit.step=s1 2>&1; }
out=$(issue p1); rc=$?
expect_eq "permit: first issue of p1" "$rc" "0"
out=$(issue p1); rc=$?
expect_has "permit: p1 again is refused" "$rc $out" "2 event.sh: permit.id 'p1' was issued before"
out=$(issue p2); rc=$?
expect_eq "permit: another id is fine" "$rc" "0"

# ── deviation: the reported ids come from the same pass ────────────────
fresh
ev 300 agent.deviation '"check":{"dispatch":"d1","agentId":"a1","subagentType":"rotation:worker","diff":["model"],"expected":{"model":"x","effort":"m"},"actual":{"model":"y","effort":"m"}}'
out=$(ROTATION_EVENTS_LOG="$EV" ROTATION_ROTATIONS_LOG="$ROT" ROTATION_DISPATCH_MODE=enforce run python3 "$BIN/recover_lib.py" watch --stale 100000 --wake 300 --dirty 600); rc=$?
expect_eq "deviation: the watch pass's second line holds the ids it counted" "$rc $(printf '%s\n' "$out" | sed -n 2p)" '17 {"dispatches":["d1"]}'
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$TMP/enforce.conf"
out=$(CONF="$TMP/enforce.conf" watch --stale 100000); rc=$?
expect_eq "deviation: watchdog prints one line" "$rc $(printf '%s\n' "$out" | wc -l | tr -d ' ')" "17 1"
expect_eq "deviation: …and records those ids" "$(tail -1 "$EV" | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e["kind"], e["reported"])')" "deviation.reported {'dispatches': ['d1']}"

# ── unverified: the close counts its executor as ended ──────────────────
fresh
dispatch 800 tu-e rotation:research '"research"'
: > "$TMP/empty.conf"
ln -sf "$(command -v bash)" "$TMP/claude"
out=$(CONF="$TMP/empty.conf" run "$TMP/claude" "$BIN/trigger.sh" hook 2>&1); rc=$?
expect_eq "fixture: trigger.sh hook closes the round" "$rc" "0"
[ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5
expect_eq "unverified: the executor's dispatch with no check, no agent.end of the executor: recorded at the close" \
  "$(python3 -c 'import json,sys; print([e["check"]["dispatch"] for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "agent.unverified"])' "$EV")" "['tu-e']"

# ── carve-out: recover_lib.py ───────────────────────────────────────────
expect_has "carve-out: recover_lib.py is marked" "$(head -3 "$BIN/recover_lib.py")" "# CARVE-OUT: "
# 1424 lines at 2.4.1: a marked file only shrinks
n=$(wc -l < "$BIN/recover_lib.py" | tr -d ' ')
[ "$n" -lt 1424 ] && ok "carve-out: recover_lib.py $n lines, under 1424" || bad "carve-out: recover_lib.py grew" "$n lines"

echo
echo "wake_bounds_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
