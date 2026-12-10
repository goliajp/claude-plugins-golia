#!/usr/bin/env bash
#
# rotation kernel — the agents around a round in 2.6.0, against a throwaway repository with hand-written events and
# transcripts:
#
#   designer  roles.tsv has the designer type (tier best, kernel role manager); registered and running it holds
#             nothing of the round: the executor's stop is still a WAKE, its dispatch with no check yet does not
#             hold that WAKE, its open registration is no open worker for STALE, its events are no executor activity
#   agent_log a worker, reviewer or research start without ROTATION_AGENT_ID is refused (exit 2, nothing written);
#             with the id it is recorded; the manager role needs none
#   by id     a worker registered with its id is found by that id when no session is on record (its executor was
#             registered without managerSession): alive while its transcript is written, dead? once it stopped
#   protocol  the executor's texts dispatch every agent in the background; the manager's texts pass a stray
#             completion notice to the executor and record notice.relayed (text checks only)
#   remote    a remote job a worker started and left to the executor (remote.by) is the round's running job until its
#             remote.end, for at most 3 × ROTATION_WORKER_STALE; recover shows it as the worker's, not as an orphan
#   idle      a lane whose executor ended and whose manager verified it since, with no executor started after, is
#             idle: no STALE however long it is quiet; without the verify it is still STALE
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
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
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 5000))" "$C0" > "$ROT"

ev() {
  local ts=$((NOW - $1))
  printf '{"at":"%s","ts":%s,"kind":"%s","rotationId":"r-test","head":"x"%s}\n' \
    "$(date -u -r "$ts" +%Y-%m-%dT%H:%M:%SZ)" "$ts" "$2" "${3:+,$3}" >> "$EV"
}
agent() { printf '"agent":{"name":"%s","role":"%s","model":"m"%s}' "$1" "$2" "${3:+,$3}"; }
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" CLAUDE_CODE_SESSION_ID=sess-A ROTATION_CONF=/dev/null \
    ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
watch() { run "$BIN/watchdog.sh" --once "$@" 2>&1; echo "rc=$?"; }
tx() {  # tx <agent id> <session> <seconds ago>: a transcript whose reply ended
  local f="$TMP/cfg/projects/-x-repo/$2/subagents/agent-$1.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"done for now"}]}}' > "$f"
  touch -t "$(date -r "$((NOW - $3))" +%Y%m%d%H%M.%S)" "$f"
}
fresh() {
  rm -rf "${TMP:?}/cfg" "${TMP:?}/state"
  : > "$EV"
  ev 4900 rotation.end '"trigger":"self"'
}
export ROTATION_NOW="$NOW"

# ── designer ──────────────────────────────────────────────────────────
list=$(bash "$BIN/gen_agents.sh" --list 2>&1)
expect_has "designer: a type of roles.tsv, kernel role manager, tier best" "$list" "designer role=manager tier=best"
expect_eq "designer: its agent definition is generated" "$(bash "$BIN/gen_agents.sh" --check >/dev/null 2>&1; echo $?)" "0"

fresh
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
tx ag-ex sess-A 400
ev 2000 agent.start "$(agent designer-r2 manager '"id":"ag-d"')"
tx ag-d sess-A 20
out=$(watch --stale 100000)
expect_has "designer: running, the executor's stop is still a WAKE" "$out" "WAKE executor stopped"
expect_has "…exit 10" "$out" "rc=10"

fresh
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 400 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
ev 300 agent.dispatch '"dispatch":{"id":"tu-d","toolUseId":"tu-d","decision":"allow","subagentType":"rotation:designer","type":"designer","role":"manager","caller":{"session":"sess-M"}}'
ev 300 manager.start '"managerSession":"sess-M"'
out=$(watch --stale 100000)
expect_has "designer: its dispatch with no check yet does not hold the stop WAKE" "$out" "WAKE executor stopped"

fresh
ev 4000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3990 agent.end "$(agent rotation-1 rotation '"id":"ag-ex","status":"ok"')"
ev 3000 agent.start "$(agent designer-r2 manager '"id":"ag-d"')"
out=$(watch --stale 1800)
expect_not "designer: its open registration is no open worker for STALE" "$out" "open_workers=designer"
expect_has "…STALE stays the plain one" "$out" "STALE no event and no commit"

fresh
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 1000 agent.start "$(agent w-a worker '"id":"ag-wa"')"
ev 990 executor.waiting '"workers":["w-a"]'
ev 800 agent.end "$(agent w-a worker '"id":"ag-wa","status":"ok"')"
ev 100 agent.end "$(agent designer-r2 manager '"id":"ag-d","status":"ok"')"
tx ag-ex sess-A 700
out=$(watch --stale 100000)
expect_has "designer: its end after the executor's waiting is no executor activity" "$out" "WAKE workers=w-a is done"

# ── agent_log: a start without the id ─────────────────────────────────
for role in worker reviewer research; do
  : > "$EV"
  out=$(run bash "$BIN/agent_log.sh" start "x-$role" "$role" m 2>&1); rc=$?
  expect_eq "agent_log: $role start without ROTATION_AGENT_ID is refused" "$rc" "2"
  expect_has "…saying how to register it" "$out" "dispatch it in the background"
  expect_eq "…and records nothing" "$(grep -c . "$EV")" "0"
done
: > "$EV"
ROTATION_AGENT_ID=ag-9 run bash "$BIN/agent_log.sh" start x-w worker m >/dev/null 2>&1
expect_eq "agent_log: with the id the worker start is recorded" "$(grep -c '"agent.start"' "$EV")" "1"
run bash "$BIN/agent_log.sh" start seg-1 manager m >/dev/null 2>&1
expect_eq "agent_log: a manager segment needs no id" "$(grep -c '"agent.start"' "$EV")" "2"
out=$(run bash "$BIN/agent_log.sh" start rotation-9 rotation m 2>&1); rc=$?
expect_eq "agent_log: an executor without the id is still refused" "$rc" "2"

# ── by id: no session on record ───────────────────────────────────────
fresh
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"')"
tx ag-ex sess-X 400
ev 1000 agent.start "$(agent w-a worker '"id":"ag-wa"')"
tx ag-wa sess-X 30
out=$(watch --stale 100000)
expect_has "by id: the worker's transcript is found without a session (alive)" "$out" "live_workers=w-a"
tx ag-wa sess-X 1300
out=$(watch --stale 100000)
expect_has "by id: once it stopped writing it is dead?" "$out" "WAKE dead? worker(s) w-a"

# ── idle lane ─────────────────────────────────────────────────────────
fresh
ev 4500 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 4000 agent.end "$(agent rotation-1 rotation '"id":"ag-ex","status":"ok"')"
out=$(watch --stale 1800)
expect_has "idle: an ended executor the manager has not verified is still STALE" "$out" "rc=11"
ev 3990 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'
out=$(watch --stale 1800)
expect_has "idle: verified by the manager, no STALE" "$out" "OK"
expect_has "…it says why" "$out" "idle: no executor; the manager verified rotation-1"
expect_has "…exit 0" "$out" "rc=0"
ev 100 agent.start "$(agent rotation-2 rotation '"id":"ag-ex2"'),\"managerSession\":\"sess-A\""
ev 90 agent.end "$(agent rotation-2 rotation '"id":"ag-ex2","status":"ok"')"
out=$(watch --stale 10)
expect_not "idle: a later executor not verified yet is no idle lane" "$out" "idle:"

# ── a remote job a worker left to the executor ────────────────────────
DEADPID=$(sh -c 'echo $$')
left() {  # left <by field or empty> [<job age>]: the executor stopped, a worker started a job, ended, and its launcher is gone
  fresh
  ev 4800 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  ev 4700 agent.start "$(agent w-a worker '"id":"ag-wa"')"
  ev "${2:-1500}" remote.start "\"remote\":{\"kind\":\"bench\",\"log\":\"~/work/x/bench.log\",\"marker\":\"^DONE\",\"host\":\"u@h\",\"pid\":4242,\"launcher\":$DEADPID$1}"
  ev 1400 agent.end "$(agent w-a worker '"id":"ag-wa","status":"ok"')"
  tx ag-ex sess-A 1300
}
left ',"by":"w-a"'
out=$(watch --stale 100000)
expect_not "worker remote: a job a worker left (remote.by) holds the executor's stop WAKE" "$out" "WAKE executor stopped"
expect_has "…exit 0" "$out" "rc=0"
page=$(run bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "worker remote: recover names the worker and that the executor waits for it" "$page" "left by worker w-a: the executor waits for it"
expect_not "…and does not mark it orphan" "$page" "orphan?"
ev 1350 remote.end '"remote":{"log":"~/work/x/bench.log","status":"ok"}'
out=$(watch --stale 100000)
expect_has "worker remote: after its remote.end the executor is woken to collect it" "$out" "WAKE remote.end"
left ''
out=$(watch --stale 100000)
expect_has "worker remote: the same job without remote.by and its launcher gone does not hold" "$out" "WAKE executor stopped"
left ',"by":"w-a"' 3700
out=$(watch --stale 100000)
expect_has "worker remote: held at most 3 × ROTATION_WORKER_STALE (3600 s)" "$out" "WAKE executor stopped"

# ── recover: a worker paused on its own background task ──────────────
fresh
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
tx ag-ex sess-A 60
ev 2000 agent.start "$(agent w-p worker '"id":"ag-wp"')"
ev 1500 agent.stop "$(agent w-p worker '"id":"ag-wp","paused":["bg1"]')"
tx ag-wp sess-A 1500
page=$(run bash "$BIN/recover.sh" --no-probe 2>&1); rc=$?
expect_eq "recover: a worker paused on its own background task prints the page" "$rc" "0"
expect_has "…naming the task it waits on" "$page" "it paused to wait on its own background task(s) bg1"
expect_not "…without a traceback" "$page" "Traceback"

# ── protocol: background dispatch, the manager relays a stray notice ──
KDIR="$(cd "$SCRIPT_DIR/.." && pwd)"
for f in roles/executor.md skills/rotation/SKILL.md docs/roles.md templates/rotation-agent-prompt.md; do
  t=$(cat "$KDIR/$f")
  expect_not "protocol: $f no longer says workers run in the foreground" "$t" "run in the foreground, never with"
  expect_has "protocol: $f dispatches with run_in_background" "$t" "run_in_background: true"
done
for f in skills/rotation-manager/SKILL.md docs/roles.md templates/manager-start.md; do
  expect_has "protocol: $f relays a notice and records notice.relayed" "$(cat "$KDIR/$f")" "event.sh notice.relayed notice.agent="
done

for f in roles/worker.md roles/worker-mech.md; do
  expect_has "protocol: $f records a remote job it leaves with remote.by" "$(cat "$KDIR/$f")" "remote.by=<your agent name>"
done
expect_has "protocol: the executor waits for a job a worker left" "$(cat "$KDIR/roles/executor.md")" "A worker never waits for a long remote job"

echo "designer_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
