#!/usr/bin/env bash
#
# rotation kernel — the agents around a round in 2.6.0, against a throwaway repository with hand-written events and
# transcripts:
#
#   designer  roles.tsv has the designer type (tier best, kernel role manager); registered and running it holds
#             nothing of the round: the executor's stop is still a WAKE, its dispatch with no check yet does not
#             hold that WAKE, its open registration is no open worker for STALE, its events are no executor activity
#   agent_log a worker, reviewer or research start without ROTATION_AGENT_ID is recorded with a warning (still not refused);
#             with the id it is recorded; the manager role needs none
#   by id     a worker registered with its id is found by that id when no session is on record (its executor was
#             registered without managerSession): alive while its transcript is written, dead? once it stopped
#   protocol  the executor's texts dispatch every agent in the background; the manager's texts pass a stray
#             completion notice to the executor and record notice.relayed (text checks only)
#   remote    a worker's remote job the executor recorded (remote.by, launcher = its waiting script) is the round's
#             running job while that script is alive, for at most 3 × ROTATION_WORKER_STALE; otherwise the stop is a WAKE
#   idle      a lane whose executor ended, verified pass by the manager since, with no spawn, executor, remote job or
#             registered shell open after, is idle: no STALE for up to ROTATION_IDLE_LANE_MAX; otherwise STALE as in 2.5.0
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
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
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 5000))" "$C0" > "$ROT"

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
  set_fixture_mtime "$f" "$((NOW - $3))"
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

frontmatter() { awk 'NR > 1 && /^---$/ { exit } NR > 1 { print }' "$1"; }
expect_has "executor: nested one-hour cache TTL" "$(frontmatter "$BIN/../agents/executor.md")" \
  $'\nexperimental:\n  cacheTtl: 1h\n'
for agent_file in "$BIN"/../agents/*.md; do
  agent_name=${agent_file##*/}
  [ "$agent_name" = executor.md ] && continue
  expect_not "${agent_name%.md}: uses the default cache TTL" "$(frontmatter "$agent_file")" 'cacheTtl:'
done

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

# a designer helper the executor waits for, by the dispatch id `hardev agent launch` printed or in a running `agent wait`
export STANDIN="$TMP/standin"; mkdir -p "$STANDIN"
worker_backend helper
hid=h-1234567890abcdef
helper_lane() {  # helper_lane <state> <quiet_s>
  fresh
  printf '[{"id":77,"name":"repo#9","label":"%s","state":"%s","quiet_s":%s,"agent_alive":true}]\n' "$hid" "$1" "$2" > "$STANDIN/helpers.json"
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  tx ag-ex sess-A 2400
  ev 2500 agent.start "$(agent "designer-$hid" manager '"id":"marspot-77"'),\"dispatch\":{\"id\":\"$hid\"}"
}
helper_lane running 0
ev 2450 executor.waiting "\"workers\":[\"$hid\"]"
out=$(watch --stale 1800)
expect_has "designer helper: the executor waits for its dispatch id: no WAKE, no STALE" "$out" "rc=0"
helper_lane running 0
out=$(watch --stale 100000)
expect_has "designer helper: one nobody says it waits for does not hold the WAKE" "$out" "WAKE executor stopped"
sleep 300 & waiter=$!
NOW=$(date +%s)
helper_lane running 0
ev 0 process.start "\"process\":{\"pid\":$waiter,\"what\":\"helper wait $hid\"}"
out=$(ROTATION_NOW=$((NOW + 5000)) watch --stale 1800)
expect_has "designer helper: its agent wait runs: no WAKE, no STALE" "$out" "rc=0"
kill "$waiter"; wait "$waiter" 2>/dev/null
helper_lane stopped 700
ev 2450 executor.waiting "\"workers\":[\"$hid\"]"
out=$(watch --stale 100000)
expect_has "designer helper: stopped and not collected for over 10 minutes: WAKE" "$out" "WAKE executor stopped"
ev 1000 agent.end "$(agent "designer-$hid" manager '"id":"marspot-77","status":"ok"')"
out=$(watch --stale 100000)
expect_has "designer helper: ended, the executor silent: WAKE names it" "$out" "WAKE workers=designer-$hid is done"
worker_backend subagent

# ── agent_log: a start without the id is warned about ─────────────────────────────────
for role in worker reviewer research; do
  : > "$EV"
  out=$(run bash "$BIN/agent_log.sh" start "x-$role" "$role" m 2>&1); rc=$?
  expect_eq "agent_log: $role start without ROTATION_AGENT_ID is recorded (warned, not refused, in 2.6.0)" "$rc" "0"
  expect_has "…with a warning saying how to register it" "$out" "warning: $role x-$role registered without ROTATION_AGENT_ID"
  expect_eq "…one agent.start" "$(grep -c '"agent.start"' "$EV")" "1"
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
out=$(ROTATION_NOW=$((NOW + 14400)) watch --stale 1800)
expect_has "idle: past ROTATION_IDLE_LANE_MAX (4 h) it is STALE again" "$out" "rc=11"
expect_has "…saying how long it has been idle" "$out" "idle since the manager verified rotation-1"
idle_base() {
  fresh
  ev 4500 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  ev 4000 agent.end "$(agent rotation-1 rotation '"id":"ag-ex","status":"ok"')"
}
idle_base
ev 3990 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"fail"},"result":"fail"}'
out=$(watch --stale 1800)
expect_has "idle: a verify that failed is no idle lane (STALE)" "$out" "rc=11"
idle_base
ev 3990 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'
ev 3980 manager.spawn '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex2","name":"rotation-2"}}'
out=$(watch --stale 1800)
expect_has "idle: a manager.spawn after the verify with no executor registered is STALE" "$out" "rc=11"
idle_base
ev 4200 remote.start '"remote":{"kind":"bench","log":"~/work/x/b.log","marker":"^DONE"}'
ev 3990 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'
out=$(watch --stale 1800)
expect_has "idle: a remote job of the last executor still open is STALE" "$out" "rc=11"
idle_verified() { idle_base; ev 3990 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'; }
idle_verified
ev 3900 step.add '"step":{"id":"s9","text":"x"}'
ev 3890 step.start '"step":{"id":"s9"}'
ev 3880 gate.start '"gate":{"sha":"abc1234"}'
out=$(watch --stale 1800)
expect_has "idle (S-1): executor activity after the verify (step.add, step.start, gate.start) is STALE" "$out" "rc=11"
idle_verified
ev 3900 manager.resume '"managerSession":"sess-A","manager":{"reason":"wake"}'
out=$(watch --stale 1800)
expect_has "idle (S-1): a manager.resume after the verify is STALE" "$out" "rc=11"
idle_verified
ev 3900 agent.start "$(agent w-z worker '"id":"ag-wz"')"
out=$(watch --stale 1800)
expect_not "idle (S-1): a worker registered after the verify and not ended is no idle lane" "$out" "idle:"
expect_has "…it is judged as an open worker, as in 2.5.1" "$out" "open_workers=w-z"
idle_verified
ev 3900 deviation.reported '"deviation":{"n":1}'
out=$(watch --stale 1800)
expect_has "idle (S-1): an event kinds.tsv does not count as activity keeps it idle" "$out" "idle: no executor"
ev 100 agent.start "$(agent rotation-2 rotation '"id":"ag-ex2"'),\"managerSession\":\"sess-A\""
ev 90 agent.end "$(agent rotation-2 rotation '"id":"ag-ex2","status":"ok"')"
out=$(watch --stale 10)
expect_not "idle: a later executor not verified yet is no idle lane" "$out" "idle:"

# ── a remote job a worker left to the executor ────────────────────────
# the worker records nothing; the executor records the job with remote.by and launcher = its own waiting script
DEADPID=$(sh -c 'echo $$')
sleep 900 & LIVEPID=$!
left() {  # left <launcher json member or empty> [<job age>]: a worker ended, the executor recorded its job and stopped
  fresh
  ev 4800 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  ev 4700 agent.start "$(agent w-a worker '"id":"ag-wa"')"
  ev 4000 agent.end "$(agent w-a worker '"id":"ag-wa","status":"ok"')"
  ev "${2:-1400}" remote.start "\"remote\":{\"kind\":\"bench\",\"log\":\"~/work/x/bench.log\",\"marker\":\"^DONE\",\"host\":\"u@h\",\"pid\":4242,\"by\":\"w-a\"$1}"
  tx ag-ex sess-A 1300
}
left ",\"launcher\":$LIVEPID"
out=$(watch --stale 100000)
expect_not "worker remote: a worker's job with the executor's waiting script alive holds the stop WAKE" "$out" "WAKE executor stopped"
expect_has "…exit 0" "$out" "rc=0"
page=$(run bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "worker remote: recover names the worker and that the executor waits for it" "$page" "a worker's job (w-a), the executor waits for it"
ev 1350 remote.end '"remote":{"log":"~/work/x/bench.log","status":"ok"}'
out=$(watch --stale 100000)
expect_has "worker remote: after its remote.end the executor is woken to collect it" "$out" "WAKE remote.end"
left ",\"launcher\":$DEADPID"
out=$(watch --stale 100000)
expect_has "worker remote: the executor's waiting script gone, the stop is a WAKE" "$out" "WAKE executor stopped"
left ''
out=$(watch --stale 100000)
expect_has "worker remote: no launcher on record (a worker writing it itself), the stop is a WAKE" "$out" "WAKE executor stopped"
out=$(ROTATION_NOW=$((NOW + 864000)) watch --stale 100000000)
expect_has "…ten days on, still a WAKE" "$out" "WAKE executor stopped"
left ",\"launcher\":$LIVEPID" 3700
out=$(watch --stale 100000)
expect_has "worker remote: held at most 3 × ROTATION_WORKER_STALE (3600 s), its script alive" "$out" "WAKE executor stopped"
kill "$LIVEPID" 2>/dev/null; wait "$LIVEPID" 2>/dev/null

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
for f in roles/executor.md docs/executor.md docs/roles.md templates/rotation-agent-prompt.md; do
  t=$(cat "$KDIR/$f")
  expect_not "protocol: $f no longer says workers run in the foreground" "$t" "run in the foreground, never with"
  expect_has "protocol: $f dispatches with run_in_background" "$t" "run_in_background: true"
done
for f in docs/manager.md docs/roles.md templates/manager-start.md; do
  expect_has "protocol: $f relays a notice and records notice.relayed" "$(cat "$KDIR/$f")" "event.sh notice.relayed notice.agent="
done

for f in roles/worker.md roles/worker-mech.md; do
  expect_not "protocol: $f has the worker record no remote.start" "$(cat "$KDIR/$f")" "remote.start"
  expect_has "…it reports host, pid, log and marker" "$(cat "$KDIR/$f")" "waiting: host=<host> pid=<pid on the runner> log=<log> marker=<regexp>"
done
for f in roles/worker.md roles/worker-mech.md; do
  expect_has "protocol: $f never pauses on its own background command" "$(cat "$KDIR/$f")" "Never end your turn to wait for a background command of your own"
done
expect_has "protocol: the executor records a worker's job with its waiting script as launcher" "$(cat "$KDIR/roles/executor.md")" "remote.by=<worker> remote.launcher=int:<the waiting script's pid>"
expect_has "protocol: the executor waits for a job a worker left" "$(cat "$KDIR/roles/executor.md")" "A worker never waits for a long remote job"

echo "designer_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
