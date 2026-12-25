#!/usr/bin/env bash
# CARVE-OUT: integration fixtures for recovery and watchdog decisions
#
# Self-test for recover.sh / watchdog.sh / event.sh / agent_log.sh ids,
# and for kill_stray_shells.sh ending only registered pids: a throwaway
# repository, hand-written events, fake probe commands and a throwaway
# process tree. Nothing here reaches a remote host or the project's own logs.
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
. "$SCRIPT_DIR/fixtures/sessions.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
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
# the fixture's commits are a day old, so only what a case adds counts as recent activity
export GIT_COMMITTER_DATE="$((NOW - 86400)) +0000"
mkdir -p "$REPO"
g init -q -b develop
echo a > "$REPO/a.txt"; g add a.txt; g commit -q -m "feat: first"
C0=$(g rev-parse --short HEAD)
echo b > "$REPO/b.txt"; g add b.txt; g commit -q -m "feat: second"
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 3600))" "$C0" > "$ROT"

cat > "$TMP/fake_grep.sh" <<'EOF'
#!/bin/sh
# stands in for the remote marker check: the "remote" log is a local file
[ -f "$1" ] || exit 1
grep -qE -- "$2" "$1"
EOF
chmod +x "$TMP/fake_grep.sh"

reset() { : > "$EV"; }
# MARKER: the manager marker the FOREIGN-COMMIT check keys on; absent for every case but its own
MARKER="$TMP/no-marker"
# SESSION: the session id the scripts under test run in (CLAUDE_CODE_SESSION_ID); empty = not in a session
SESSION=sess-A
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF=/dev/null ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$MARKER" CLAUDE_CODE_SESSION_ID="$SESSION" ROTATION_CONF="${CONF:-/dev/null}" \
    ROTATION_REMOTE_PROBE_CMD='echo probe-ok' ROTATION_REMOTE_GREP_CMD="${GREP_CMD:-$TMP/fake_grep.sh}" \
    ROTATION_REMOTE_COLLECT_CMD="${COLLECT_CMD:-}" ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg-a:$TMP/cfg-b" "$@"
}
action() { run "$BIN/recover.sh" | tail -1; }
watch() { run "$BIN/watchdog.sh" --once "$@"; }
agent() { printf '"agent":{"name":"%s","role":"%s","model":"m"%s}' "$1" "$2" "${3:+,$3}"; }

# ── recover: the four actions ───────────────────────────────────────────
reset
ev 3500 rotation.end '"trigger":"self"'
expect_eq "recover IDLE" "$(action)" "IDLE"

reset
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-123"')"
expect_eq "recover RESUME by id" "$(action)" "RESUME ag-123"
echo x > "$REPO/dirty.txt"
expect_eq "recover RESUME wins over a dirty tree" "$(action)" "RESUME ag-123"
rm "$REPO/dirty.txt"

reset
ev 3000 agent.start "$(agent rotation-1 rotation)"
expect_eq "an executor registered without an id cannot be resumed: RESPAWN" "$(action)" "RESPAWN executor leftover=executor:rotation-1(no-id)"

# Codex sessions use the same lifecycle and a per-thread rollout.
(
  TMP="$TMP/codex-fixture"
  mkdir -p "$TMP"
  EV="$TMP/events.jsonl"
  export SESSION='' CODEX_THREAD_ID=manager-a CODEX_HOME="$TMP/codex"
  # a Codex session has no Claude session id; the python below must not see the one of a Claude session running this test
  unset CLAUDE_CODE_SESSION_ID
  aid=01234567-1234-4567-abcd-0123456789ab
  run "$BIN/manager_log.sh" start >/dev/null || exit 1
  ROTATION_AGENT_ID="$aid" run "$BIN/agent_log.sh" start codex-ex rotation gpt-6.2-astra > /dev/null || exit 1
  [ "$(action)" = "RESUME $aid" ] || exit 1
  case "$(CODEX_THREAD_ID=manager-b action)" in RESPAWN*) ;; *) exit 1 ;; esac
  export HOME="$TMP/home"
  worker_backend subagent
  rollout="$HOME/.codex-profile-2/sessions/2026/12/05/rollout-now-$aid.jsonl"
  mkdir -p "$(dirname "$rollout")"
  echo '{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{}"}}' > "$rollout"
  ROTATION_REPO="$REPO" ROTATION_EVENTS_LOG="$EV" ROTATION_ROTATIONS_LOG="$ROT" python3 -B - "$BIN" "$aid" "$rollout" <<'PYTEST' || exit 1
import json, sys
sys.path.insert(0, sys.argv[1])
import recover_lib as recovery

events = recovery.read_jsonl(recovery.EVENTS)
for kind in ('manager.start', 'agent.start', 'rotation.start'):
    assert next(e for e in events if e['kind'] == kind)['managerSession'] == 'codex:manager-a'
aid, path = sys.argv[2:]
executor = {'name': 'codex-ex', 'id': aid, 'managerSession': recovery.CURRENT_SESSION}
assert recovery.executor_turn(executor, events)['openTool'] == 'exec_command'
with open(path, 'a') as out:
    print(json.dumps({'type': 'event_msg', 'payload': {'type': 'task_complete'}}), file=out)
assert recovery.executor_turn(executor, events)['state'] == 'stopped'
PYTEST
  run "$BIN/agent_log.sh" end codex-ex >/dev/null || exit 1
  [ "$(action)" = IDLE ]
) && ok "Codex start, attached rollout, same-thread resume, foreign respawn and end" || bad "Codex lifecycle"

# ── recover: RESUME only from the session that registered the executor ──
# an agent.start without the managerSession field predates it: taken as this session, and the page says so
reset
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
out=$(run "$BIN/recover.sh")
expect_eq "no managerSession on the event (older): RESUME" "$(printf '%s\n' "$out" | tail -1)" "RESUME ag-1"
expect_has "page marks the session as not recorded" "$out" "executor session: registered=not recorded"
reset
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-1"'),\"managerSession\":\"sess-A\""
out=$(run "$BIN/recover.sh")
expect_eq "same session: RESUME" "$(printf '%s\n' "$out" | tail -1)" "RESUME ag-1"
expect_has "page shows the match" "$out" "executor session: registered=sess-A current=sess-A → match"
SESSION=sess-B
out=$(run "$BIN/recover.sh")
expect_eq "another session: RESPAWN with the executor as leftover" "$(printf '%s\n' "$out" | tail -1)" "RESPAWN executor leftover=executor:rotation-1(ag-1,mismatch)"
expect_has "page shows the mismatch" "$out" "registered=sess-A current=sess-B → mismatch"
SESSION=
expect_eq "no session id here: RESPAWN" "$(action)" "RESPAWN executor leftover=executor:rotation-1(ag-1,no-session)"
SESSION=sess-A
reset
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-1"'),\"managerSession\":null"
expect_eq "registered with a null session: RESPAWN" "$(action)" "RESPAWN executor leftover=executor:rotation-1(ag-1,no-session)"
echo x > "$REPO/dirty.txt"
expect_eq "an unreachable executor does not outrank a dirty tree" "$(action)" "CLEAN main tree first"
rm "$REPO/dirty.txt"
expect_eq "--json carries the session verdict" \
  "$(run "$BIN/recover.sh" --json --no-probe | python3 -c 'import json,sys; s=json.load(sys.stdin)["session"]; print(s["verdict"], s["current"], s["registered"])')" "no-session sess-A None"

reset
ev 7200 agent.start "$(agent rotation-0 rotation '"id":"ag-old"')"
ev 3500 rotation.end '"trigger":"self"'
expect_eq "an executor left open by an earlier round is not resumed" "$(action)" "IDLE"

reset
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-123"')"
ev 2000 agent.end "$(agent rotation-1 rotation '"status":"fail"')"
echo x > "$REPO/dirty.txt"
out=$(run "$BIN/recover.sh")
expect_eq "recover CLEAN" "$(printf '%s\n' "$out" | tail -1)" "CLEAN main tree first"
expect_has "recover lists the dirty file" "$out" "?? dirty.txt"
rm "$REPO/dirty.txt"

g worktree add -q -b agent-w1 "$TMP/wt-w1" develop
echo w > "$TMP/wt-w1/w.txt"
git -C "$TMP/wt-w1" add w.txt
git -C "$TMP/wt-w1" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m "feat: worker change"
echo "4874 pass / 0 fail / 4 skip" > "$TMP/gate-abc.log"
ev 1900 agent.start "$(agent w1 worker "\"id\":\"ag-w1\",\"worktree\":\"$TMP/wt-w1\"")"
ev 1800 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass / [0-9]+ fail\",\"host\":\"h\"}"
ev 1700 remote.start "\"remote\":{\"kind\":\"sweep\",\"sha\":\"abc\",\"log\":\"$TMP/sweep.log\",\"marker\":\"DONE\",\"host\":\"h\"}"
out=$(run "$BIN/recover.sh")
last=$(printf '%s\n' "$out" | tail -1)
expect_has "recover RESPAWN" "$last" "RESPAWN executor leftover="
expect_has "leftover names the worktree and its commit count" "$last" "worktree:wt-w1(+1)"
expect_has "leftover: remote job whose marker is in the log" "$last" "remote:gate@abc(seen)"
expect_has "leftover: remote job still running" "$last" "remote:sweep@abc(not-seen)"
expect_has "leftover: live worker with its id" "$last" "worker:w1(ag-w1)"
expect_has "leftover: the executor that ended badly" "$last" "executor:rotation-1(fail)"
expect_has "page shows the worktree's commit" "$out" "feat: worker change"
expect_has "page shows the probe output" "$out" "probe-ok"
expect_has "page shows this round's commit count" "$out" "commits 1 (main 1 · agent 0)"
json=$(run "$BIN/recover.sh" --json)
expect_eq "--json carries the same action" \
  "$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["action"])')" "$last"
expect_has "--no-probe leaves the terminal state unknown" "$(run "$BIN/recover.sh" --no-probe | tail -1)" "remote:gate@abc(unknown)"
ev 1600 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
ev 1500 gate.end "\"gate\":{\"sha\":\"abc\",\"pass\":1,\"fail\":0,\"skip\":0,\"log\":\"$TMP/sweep.log\"}"
expect_not "remote.end / gate.end close their remote.start" "$(action)" "remote:"
g worktree remove --force "$TMP/wt-w1"
g branch -q -D agent-w1

# ── watchdog: the four exits ────────────────────────────────────────────
reset
ev 10 preflight.end '"preflight":{"result":"PASS"}'
out=$(watch); expect_eq "watchdog quiet → exit 0" "$?" "0"
expect_has "watchdog quiet line" "$out" "OK "

reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass / [0-9]+ fail\"}"
out=$(watch); expect_eq "WAKE: remote marker seen → exit 10" "$?" "10"
expect_has "WAKE line" "$out" "WAKE remote=$TMP/gate-abc.log"
watch --wake 900 >/dev/null; expect_eq "WAKE holds until --wake seconds passed" "$?" "0"
reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/sweep.log\",\"marker\":\"DONE\"}"
watch >/dev/null; expect_eq "no WAKE while the marker is absent" "$?" "0"
reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass\"}"
ev 350 preflight.end '"preflight":{"result":"PASS"}'
watch >/dev/null; expect_eq "no WAKE once the executor recorded something later" "$?" "0"

# ── WAKE without an executor.waiting: a remote.end of this round and nothing from the executor after it ──
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
out=$(watch); expect_eq "WAKE: remote.end 400 s ago, no event since → exit 10" "$?" "10"
expect_has "WAKE line names the ended job" "$out" "WAKE remote.end kind=close.checks sha=abc log=$TMP/seg.log is on record and no executor event followed for"
expect_has "WAKE line says the clock started at the remote.end" "$out" " s since remote.end "
expect_has "recover shows the silence after the remote.end" "$(run "$BIN/recover.sh")" " kind=close.checks sha=abc · executor moved since=no"
reset
ev 100 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
watch >/dev/null; expect_eq "no WAKE inside the 300 s default" "$?" "0"
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
ev 350 preflight.end '"preflight":{"result":"PASS"}'
watch >/dev/null; expect_eq "no WAKE once the executor recorded an event after the remote.end" "$?" "0"
expect_has "recover shows what moved" "$(run "$BIN/recover.sh")" "executor moved since=yes (event preflight.end)"
# a job split into sub-jobs (one per platform): the executor waits for all of them, so one sub-job's end with
# another of this round still open is no WAKE; the last end is
sub() { printf '"remote":{"kind":"%s","sha":"abc","log":"%s/%s.log"%s}' "$1" "$TMP" "$2" "${3:+,$3}"; }
reset
ev 900 remote.start "$(sub gate gate-mac)"
ev 890 remote.start "$(sub gate gate-linux)"
ev 400 remote.end "$(sub gate gate-mac '"status":"ok"')"
out=$(watch); rc=$?
expect_eq "sub-jobs: one ended, the other still open, silent past --wake → no WAKE" "$rc:$(printf '%s' "$out" | grep -c 'WAKE remote.end')" "0:0"
expect_has "recover: the last remote.end says how many sub-jobs still run" "$(run "$BIN/recover.sh" --no-probe)" " · executor moved since=no · 1 other job of this round still running"
ev 380 remote.end "$(sub gate gate-linux '"status":"ok"')"
out=$(watch); expect_eq "sub-jobs: both ended, silent past --wake → WAKE" "$?" "10"
expect_has "sub-jobs: the WAKE names the last end" "$out" "WAKE remote.end kind=gate sha=abc log=$TMP/gate-linux.log is on record"
expect_not "recover: no running count once every sub-job ended" "$(run "$BIN/recover.sh" --no-probe)" "still running"
reset
ev 900 remote.start "$(sub gate gate-mac)"
ev 890 remote.start "$(sub gate gate-linux)"
ev 400 gate.end '"gate":{"kind":"gate","sha":"abc","log":"'"$TMP"'/gate-linux.log"}'
ev 380 remote.end "$(sub gate gate-mac '"status":"ok"')"
watch >/dev/null; expect_eq "sub-jobs: a gate.end closes a sub-job as a remote.end does → WAKE" "$?" "10"
reset
ev 4000 remote.start "$(sub gate gate-old)"
ev 900 remote.start "$(sub gate gate-mac)"
ev 400 remote.end "$(sub gate gate-mac '"status":"ok"')"
watch >/dev/null; expect_eq "sub-jobs: an open job from before this round does not hold the WAKE" "$?" "10"
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
ev 350 manager.start '"managerSession":"sess-A"'
ev 340 agent.start "$(agent seg-1 manager)"
ev 330 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'
watch >/dev/null; expect_eq "WAKE still due: the manager's own events are not the executor moving" "$?" "10"
reset
ev 1000 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
ev 100 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-1"},"reason":"wake"}'
watch >/dev/null; expect_eq "no WAKE within 300 s of a manager.resume: the clock restarts there" "$?" "0"
expect_has "recover shows the restarted clock" "$(run "$BIN/recover.sh")" "clock restarted by manager.resume"
reset
ev 1000 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
ev 400 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-1"},"reason":"wake"}'
out=$(watch); expect_eq "WAKE again 300 s after the manager.resume with nothing from the executor" "$?" "10"
expect_has "WAKE line counts from the manager.resume" "$out" " s since manager.resume "
reset
ev 7200 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"old\",\"log\":\"$TMP/old.log\",\"status\":\"ok\"}"
ev 100 preflight.end '"preflight":{"result":"PASS"}'
watch >/dev/null; expect_eq "a remote.end from before this round is not a WAKE" "$?" "0"
expect_has "recover says the round has no remote.end" "$(run "$BIN/recover.sh")" "last remote.end: none this round"
# --wake is the one wait after a remote.end too; ROTATION_WAKE_AFTER is read from neither the conf nor the environment
printf 'ROTATION_CONF_KERNEL=1\nROTATION_WAKE_AFTER=1\n' > "$TMP/wake.conf"
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
watch --wake 1000 >/dev/null; expect_eq "--wake 1000: 400 s after a remote.end is not yet a WAKE" "$?" "0"
out=$(watch --wake 350); expect_eq "--wake 350: 400 s after a remote.end is a WAKE" "$?" "10"
expect_has "the --wake WAKE counts from the remote.end" "$out" "WAKE remote.end kind=close.checks sha=abc"
CONF="$TMP/wake.conf" watch --wake 1000 >/dev/null; expect_eq "ROTATION_WAKE_AFTER=1 in the conf is not read: --wake 1000 holds" "$?" "0"
ROTATION_WAKE_AFTER=1 watch --wake 1000 >/dev/null 2>&1; expect_eq "ROTATION_WAKE_AFTER=1 in the environment is not read: --wake 1000 holds" "$?" "0"
# an executor.waiting still unmet holds the remote.end WAKE: the executor started a job, then declared it waits
# for a line in an inbox file; the job's remote.end is not what it waits for
printf '# inbox\nother line\n' > "$TMP/inbox.md"
plat_seq() {
  reset
  ev 2900 remote.start "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\"}"
  ev 2886 executor.waiting "\"remote\":{\"log\":\"$TMP/inbox.md\",\"marker\":\"收尾重测.*已结束\"}"
  ev 400 remote.end "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\",\"status\":\"ok\"}"
}
plat_seq
out=$(watch); rc=$?
expect_eq "executor.waiting unmet, then a remote.end: no WAKE" "$rc" "0"
expect_not "no remote.end WAKE line while the executor waits on its inbox marker" "$out" "WAKE remote.end"
expect_has "recover: the waiting is still in force after the remote.end" "$(run "$BIN/recover.sh")" "still waiting=yes · satisfied=no"
reset
ev 2900 remote.start "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\"}"
ev 2886 executor.waiting "\"remote\":{\"log\":\"$TMP/inbox.md\",\"marker\":\"x\",\"host\":\"h\"}"
ev 400 remote.end "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\",\"status\":\"ok\"}"
expect_has "a remote marker whose probe fails is unknown" "$(GREP_CMD="$TMP/no-such-grep" run "$BIN/recover.sh" 2>/dev/null)" "satisfied=unknown"
GREP_CMD="$TMP/no-such-grep" watch >/dev/null 2>&1
expect_eq "executor.waiting that cannot be checked (satisfied unknown) also holds the remote.end WAKE" "$?" "0"
plat_seq
printf '收尾重测 r9 已结束\n' >> "$TMP/inbox.md"
out=$(watch); expect_eq "the awaited inbox line appears: WAKE" "$?" "10"
expect_has "that WAKE is for the waited-on marker" "$out" "WAKE remote=$TMP/inbox.md is done"
printf '# inbox\nother line\n' > "$TMP/inbox.md"
plat_seq
ev 380 preflight.end '"preflight":{"result":"PASS"}'
ev 350 remote.end "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"def\",\"log\":\"$TMP/plat2.log\",\"status\":\"ok\"}"
out=$(watch); expect_eq "an executor event after the executor.waiting ends it: a later remote.end WAKEs again" "$?" "10"
expect_has "that WAKE is the remote.end one" "$out" "WAKE remote.end kind=close.plat-test sha=def"
reset
ev 2900 remote.start "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\"}"
ev 400 remote.end "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\",\"status\":\"ok\"}"
out=$(watch); expect_eq "the same remote.end without an executor.waiting: WAKE" "$?" "10"
expect_has "that WAKE names the ended job" "$out" "WAKE remote.end kind=close.plat-test sha=abc"

reset
ev 900 agent.start "$(agent w1 worker)"
ev 900 agent.start "$(agent w2 worker)"
ev 800 executor.waiting '"workers":["w1","w2"]'
ev 700 agent.end "$(agent w1 worker '"status":"ok"')"
watch >/dev/null; expect_eq "no WAKE while a listed worker is still running" "$?" "0"
ev 400 agent.end "$(agent w2 worker '"status":"ok"')"
out=$(watch); expect_eq "WAKE: every listed worker ended → exit 10" "$?" "10"
expect_has "WAKE workers line" "$out" "WAKE workers=w1,w2"

# ── the dispatch hooks' records are not executor activity: WAKE and STALE read the same with them ──
# inject <seconds ago>: one of each record-only kind, naming the round's agents the way the hooks do
inject() {
  local chk='"check":{"dispatch":"tu-x","agentId":"w2","subagentType":"rotation:worker","expected":{"model":"a","effort":"medium"},"actual":{"model":"b","effort":"low"},"diff":["model"]}'
  ev "$1" agent.dispatch '"dispatch":{"id":"tu-x","decision":"allow","subagentType":"rotation:worker","toolUseId":"tu-x","caller":{"agentId":"ex1"}}'
  ev "$1" agent.verified "$chk"
  ev "$1" agent.deviation "$chk"
  ev "$1" agent.unverified "$chk"
  ev "$1" permit.issue '"permit":{"id":"p1","type":"worker","model":"a","effort":"high"}'
  ev "$1" permit.use '"permit":{"id":"p1","dispatch":"tu-x"}'
}
# same_with_records <label> <expected exit>: watchdog --once and the recover page, before and after inject, byte for byte
same_with_records() {
  local w1 w2 r1 r2 rc1 rc2
  w1=$(ROTATION_NOW=$NOW watch); rc1=$?; r1=$(ROTATION_NOW=$NOW run "$BIN/recover.sh" --no-probe)
  inject 60
  w2=$(ROTATION_NOW=$NOW watch); rc2=$?; r2=$(ROTATION_NOW=$NOW run "$BIN/recover.sh" --no-probe)
  expect_eq "$1: watchdog exit $2 with and without the records" "$rc1/$rc2" "$2/$2"
  expect_eq "$1: watchdog line unchanged by the records" "$w2" "$w1"
  expect_eq "$1: recover page unchanged by the records" "$r2" "$r1"
}
reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass\"}"
same_with_records "records after a remote executor.waiting" 10
reset
ev 900 agent.start "$(agent w1 worker)"
ev 900 agent.start "$(agent w2 worker)"
ev 800 executor.waiting '"workers":["w1","w2"]'
ev 700 agent.end "$(agent w1 worker '"status":"ok"')"
ev 400 agent.end "$(agent w2 worker '"status":"ok"')"
same_with_records "records after a workers executor.waiting" 10
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
same_with_records "records after a remote.end" 10
reset
ev 2000 preflight.end '"preflight":{"result":"PASS"}'
same_with_records "records in a silent round" 11

reset
ev 2000 preflight.end '"preflight":{"result":"PASS"}'
out=$(watch); expect_eq "STALE → exit 11" "$?" "11"
expect_has "STALE line" "$out" "STALE no event and no commit for"
watch --stale 3000 >/dev/null; expect_eq "STALE respects --stale" "$?" "0"
g worktree add -q -b agent-w2 "$TMP/wt-w2" develop
GIT_COMMITTER_DATE="$((NOW - 60)) +0000" git -C "$TMP/wt-w2" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "feat: worker progress"
watch >/dev/null; expect_eq "no STALE: no event, but a fresh commit in a worktree" "$?" "0"
g worktree remove --force "$TMP/wt-w2"; g branch -q -D agent-w2
watch >/dev/null; expect_eq "STALE again once neither events nor commits are recent" "$?" "11"
GIT_COMMITTER_DATE="$((NOW - 60)) +0000" g commit -q --allow-empty -m "feat: executor progress"
watch >/dev/null; expect_eq "no STALE: no event, but a fresh commit on the main tree" "$?" "0"
expect_has "recover shows the same last activity" "$(run "$BIN/recover.sh")" "· commit on the main tree"
# the fresh commit (NOW-60) also answers a remote.end: the executor is at work
reset
ev 400 remote.end "\"remote\":{\"kind\":\"close.checks\",\"sha\":\"abc\",\"log\":\"$TMP/seg.log\",\"status\":\"ok\"}"
watch >/dev/null; expect_eq "no WAKE after a remote.end when the main tree got a commit since" "$?" "0"
expect_has "recover names the commit as the movement" "$(run "$BIN/recover.sh")" "executor moved since=yes (commit on the main tree)"

reset
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 10)),\"agent\":\"ag-123\"}"
out=$(watch); expect_eq "QUOTA: reset time passed → exit 12" "$?" "12"
expect_has "QUOTA line names the agent" "$out" "agent=ag-123"
reset
ev 100 quota.hit "\"quota\":{\"resets\":\"$(fixture_utc_at "$((NOW + 600))")\"}"
watch >/dev/null; expect_eq "no QUOTA before the reset time" "$?" "0"
reset
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 50))}"
ev 20 agent.start "$(agent rotation-1 rotation)"
watch >/dev/null; expect_eq "no QUOTA once an event followed" "$?" "0"
# the manager continuing the executor (manager.resume) answers the quota.hit; its other bookkeeping does not
reset
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 50)),\"agent\":\"ag-1\"}"
ev 20 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-1"},"reason":"quota"}'
watch >/dev/null; expect_eq "no QUOTA once the manager recorded manager.resume" "$?" "0"
expect_has "recover shows the quota as answered" "$(run "$BIN/recover.sh")" "events since=yes"
reset
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 50)),\"agent\":\"ag-1\"}"
ev 20 agent.start "$(agent seg-1 manager)"
ev 15 manager.verify '"managerSession":"sess-A","manager":{"checks":{"1":"pass"},"result":"pass"}'
watch >/dev/null; expect_eq "QUOTA still due after a manager segment and a manager.verify" "$?" "12"
# the same for WAKE: a manager.resume after the awaited marker counts as the executor having moved
reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass\"}"
ev 350 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-1"},"reason":"wake"}'
watch >/dev/null; expect_eq "no WAKE once the manager recorded manager.resume" "$?" "0"
reset
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass\"}"
ev 350 manager.start '"managerSession":"sess-A"'
watch >/dev/null; expect_eq "WAKE still due after a manager.start" "$?" "10"

# ── MULTI-EXECUTOR: the protocol runs one rotation executor at a time ──
reset
ev 300 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
ev 200 agent.start "$(agent rotation-2 rotation '"id":"ag-2"')"
out=$(watch); expect_eq "MULTI-EXECUTOR: two running executors → exit 15" "$?" "15"
expect_has "MULTI-EXECUTOR line names both" "$out" "MULTI-EXECUTOR n=2 executors=rotation-1(ag-1),rotation-2(ag-2)"
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 50))}"
watch >/dev/null; expect_eq "MULTI-EXECUTOR outranks QUOTA" "$?" "15"
out=$(run "$BIN/recover.sh")
expect_has "recover page flags more than one executor" "$out" "running rotation executors: 2 — rotation-1(ag-1), rotation-2(ag-2) · MORE THAN ONE"
ev 50 agent.end "$(agent rotation-1 rotation '"status":"abandoned"')"
watch >/dev/null; expect_eq "no MULTI-EXECUTOR once the stale one is ended" "$?" "0"
expect_has "recover page counts one executor" "$(run "$BIN/recover.sh")" "running rotation executors: 1 — rotation-2(ag-2)"
reset
ev 300 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
ev 200 agent.start "$(agent rotation-1 rotation '"id":"ag-1b"')"
watch >/dev/null; expect_eq "re-registering the same name supersedes, not MULTI-EXECUTOR" "$?" "0"

reset
ev 1500 preflight.end '"preflight":{"result":"PASS"}'
echo x > "$REPO/stray.txt"
watch --stale 99999 >/dev/null; expect_eq "no DIRTY for a file written just now" "$?" "0"
set_fixture_mtime "$REPO/stray.txt" "$((NOW - 700))"
out=$(watch --stale 99999); expect_eq "DIRTY → exit 13" "$?" "13"
expect_has "DIRTY line names the file" "$out" "files=stray.txt"
ev 60 preflight.end '"preflight":{"result":"PASS"}'
watch --stale 99999 >/dev/null; expect_eq "no DIRTY when the executor has been active since" "$?" "0"
rm "$REPO/stray.txt"

# the loop itself: a hit ends it; staleness is counted from its own start, not from an old log
# ── FOREIGN-COMMIT: a commit on the main tree that no running executor accounts for ──
# HEAD is now "feat: executor progress" (committed NOW-60), one first-parent commit past the round's prevHead.
reset
touch "$TMP/manager.active"
MARKER="$TMP/manager.active"
out=$(watch); expect_eq "FOREIGN-COMMIT: marker present, no executor ever registered → exit 14" "$?" "14"
expect_has "FOREIGN-COMMIT line" "$out" "FOREIGN-COMMIT n=2 head="
expect_has "recover page counts the foreign commits" "$(run "$BIN/recover.sh")" "foreign commits: 2 on the main tree"
expect_has "recover leftover names them" "$(action)" "foreign-commits:2"
reset
ev 200 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
watch >/dev/null; expect_eq "no FOREIGN-COMMIT while an executor is registered as running" "$?" "0"
reset
ev 200 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
ev 120 agent.end "$(agent rotation-1 rotation '"status":"ok"')"
out=$(watch); expect_eq "FOREIGN-COMMIT: HEAD committed after the executor ended → exit 14" "$?" "14"
expect_has "FOREIGN-COMMIT names the executor's last event" "$out" "after the last executor event"
reset
ev 200 agent.start "$(agent rotation-1 rotation '"id":"ag-1"')"
ev 30 agent.end "$(agent rotation-1 rotation '"status":"ok"')"
watch >/dev/null; expect_eq "no FOREIGN-COMMIT when the commit landed while the executor ran" "$?" "0"
MARKER="$TMP/no-marker"
reset
watch >/dev/null; expect_eq "no FOREIGN-COMMIT without the manager marker" "$?" "0"
expect_has "recover says the check did not run without the marker" "$(run "$BIN/recover.sh")" "foreign commits: not checked"

reset
ev 100 quota.hit "\"quota\":{\"resets\":$((NOW - 10))}"
run "$BIN/watchdog.sh" --interval 1 >/dev/null; expect_eq "loop exits on a hit" "$?" "12"
reset
ev 5000 preflight.end '"preflight":{"result":"PASS"}'
t0=$(date +%s)
out=$(run "$BIN/watchdog.sh" --interval 1 --stale 2); rc=$?
expect_eq "loop STALE → exit 11" "$rc" "11"
[ $(( $(date +%s) - t0 )) -ge 2 ] && ok "loop counts staleness from its own start" || bad "loop counts staleness from its own start"
run "$BIN/watchdog.sh" --bogus >/dev/null 2>&1; expect_eq "watchdog usage error → exit 2" "$?" "2"
before=$(g status --porcelain | wc -l | tr -d ' ')
expect_eq "watchdog and recover left the tree untouched" "$before" "0"

# ── event.sh and agent_log.sh write what the readers read ───────────────
reset
run "$BIN/event.sh" remote.start remote.kind=gate remote.sha=abc "remote.log=$TMP/gate-abc.log" 'remote.marker=[0-9]+ pass' >/dev/null
expect_eq "event.sh remote.start" "$?" "0"
run "$BIN/event.sh" executor.waiting workers=list:w1,w2 >/dev/null
run "$BIN/event.sh" quota.hit "quota.resets=int:$((NOW - 5))" quota.agent=ag-9 >/dev/null
shape=$(python3 - "$EV" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(rows[0]["kind"], rows[0]["remote"]["kind"], rows[0]["remote"]["marker"], rows[1]["workers"], type(rows[2]["quota"]["resets"]).__name__, rows[2]["quota"]["agent"])
PY
)
expect_eq "event.sh nests dotted keys and types values" "$shape" "remote.start gate [0-9]+ pass ['w1', 'w2'] int ag-9"
out=$(watch); expect_eq "an event.sh quota.hit is read back as QUOTA" "$?" "12"
expect_has "recover reads the same log (waiting and quota lines)" "$(run "$BIN/recover.sh")" "quota.hit: "
run "$BIN/event.sh" quota.hit resets=1 >/dev/null 2>&1; expect_eq "event.sh refuses a quota.hit without quota.resets" "$?" "2"
run "$BIN/event.sh" remote.start remote.kind=gate >/dev/null 2>&1; expect_eq "event.sh refuses remote.start without a log" "$?" "2"
run "$BIN/event.sh" executor.waiting >/dev/null 2>&1; expect_eq "event.sh refuses an empty executor.waiting" "$?" "2"
run "$BIN/event.sh" Bad >/dev/null 2>&1; expect_eq "event.sh refuses a malformed kind" "$?" "2"
expect_eq "refused events were not written" "$(wc -l < "$EV" | tr -d ' ')" "3"

reset
run "$BIN/agent_log.sh" end w9 worker m "task" >/dev/null
run env ROTATION_AGENT_ID=ag-77 ROTATION_AGENT_WORKTREE=/wt/w9 ROTATION_AGENT_SCRATCH=/s/w9 ROTATION_AGENT_GATE_LOG=/tmp/g.log \
  "$BIN/agent_log.sh" start w10 worker m "task" >/dev/null
shape=$(python3 - "$EV" <<'PY'
import json, sys
a, b = [json.loads(l)["agent"] for l in open(sys.argv[1])]
print("id" in a, b["id"], b["worktree"], b["scratch"], b["gateLog"])
PY
)
expect_eq "agent_log.sh: ids only when given, old call unchanged" "$shape" "False ag-77 /wt/w9 /s/w9 /tmp/g.log"
run "$BIN/agent_log.sh" start rot-x rotation m "task" >/dev/null 2>&1
expect_eq "agent_log.sh refuses a rotation start without ROTATION_AGENT_ID" "$?" "2"
expect_eq "the refused start wrote nothing" "$(wc -l < "$EV" | tr -d ' ')" "2"
[ -f "$TMP/state/manager.active" ] && bad "refused start must not write the manager marker" || ok "refused start leaves no manager marker"
run env ROTATION_AGENT_ID=ag-rot "$BIN/agent_log.sh" start rot-x rotation m "task" >/dev/null
expect_eq "agent_log.sh records a rotation start with an id" "$?" "0"
shape=$(python3 - "$EV" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(" ".join(r["kind"] for r in rows))
s = [r for r in rows if r["kind"] == "rotation.start"]
print(s[0]["mode"], s[0]["rotationAgent"], s[0]["agent"]["name"], s[0]["agent"]["id"], s[0]["rotationId"]) if s else print("none")
PY
)
expect_eq "a rotation start also records rotation.start; worker starts do not" "$(printf '%s' "$shape" | head -1)" "agent.end agent.start agent.start rotation.start"
expect_eq "rotation.start carries mode, the executor name and its id" "$(printf '%s' "$shape" | tail -1)" "subagent rot-x rot-x ag-rot r-test"
expect_has "the manager marker carries the executor id" "$(cat "$TMP/state/manager.active")" "id=ag-rot"
expect_has "the manager marker carries the session" "$(cat "$TMP/state/manager.active")" "session=sess-A"
expect_eq "recover resumes it by id" "$(action)" "RESUME ag-rot"
shape=$(python3 - "$EV" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(" ".join(f"{r['kind']}:{r['managerSession']}" if "managerSession" in r else f"{r['kind']}:-" for r in rows))
PY
)
expect_eq "agent_log.sh records managerSession on the rotation start and rotation.start, not on worker starts" \
  "$shape" "agent.end:- agent.start:- agent.start:sess-A rotation.start:sess-A"
SESSION=sess-B
expect_has "from another session the same executor is RESPAWN" "$(action)" "RESPAWN executor leftover=executor:rot-x(ag-rot,mismatch);"
SESSION=sess-A
run env ROTATION_MANAGER_IDLE=1 "$BIN/agent_log.sh" end rot-x rotation m "task" >/dev/null
[ -f "$TMP/state/manager.active" ] && bad "idle end removes the manager marker" || ok "idle end removes the manager marker"
reset
SESSION=
run env ROTATION_AGENT_ID=ag-n "$BIN/agent_log.sh" start rot-n rotation m "task" >/dev/null
expect_eq "no session id when registering: managerSession is null" \
  "$(python3 -c 'import json,sys; r=json.loads(open(sys.argv[1]).readline()); print("managerSession" in r, r["managerSession"])' "$EV")" "True None"
SESSION=sess-A
expect_eq "an executor registered with a null session is not resumed" "$(action)" "RESPAWN executor leftover=executor:rot-n(ag-n,no-session)"

# ── manager_log.sh: the manager session's five events ───────────────────
reset
run "$BIN/manager_log.sh" start >/dev/null; expect_eq "manager_log.sh start" "$?" "0"
run "$BIN/manager_log.sh" spawn ag-1 rotation-1 >/dev/null; expect_eq "manager_log.sh spawn" "$?" "0"
run "$BIN/manager_log.sh" resume ag-1 quota >/dev/null; expect_eq "manager_log.sh resume" "$?" "0"
run "$BIN/manager_log.sh" verify 1=pass 2=pass 3=fail 4=pass >/dev/null; expect_eq "manager_log.sh verify" "$?" "0"
run "$BIN/manager_log.sh" stop user-stop >/dev/null; expect_eq "manager_log.sh stop" "$?" "0"
shape=$(python3 - "$EV" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(" ".join(r["kind"] for r in rows))
print(" ".join(str(r["managerSession"]) for r in rows))
sp, rs, vf, st = rows[1]["manager"], rows[2]["manager"], rows[3]["manager"], rows[4]["manager"]
print(sp["agent"]["id"], sp["agent"]["name"], rs["agent"]["id"], "name" in rs["agent"], rs["reason"])
print(vf["result"], vf["failed"], vf["checks"]["3"], len(vf["checks"]), st["reason"])
PY
)
expect_eq "the five kinds in order" "$(printf '%s\n' "$shape" | sed -n 1p)" "manager.start manager.spawn manager.resume manager.verify manager.stop"
expect_eq "every manager event carries the session" "$(printf '%s\n' "$shape" | sed -n 2p)" "sess-A sess-A sess-A sess-A sess-A"
expect_eq "spawn / resume carry the agent and the reason" "$(printf '%s\n' "$shape" | sed -n 3p)" "ag-1 rotation-1 ag-1 False quota"
expect_eq "verify carries every check, the failed list and the overall result" "$(printf '%s\n' "$shape" | sed -n 4p)" "fail ['3'] fail 4 user-stop"
SESSION=
run "$BIN/manager_log.sh" start >/dev/null
expect_eq "manager.start outside a session writes managerSession null" \
  "$(tail -1 "$EV" | python3 -c 'import json,sys; r=json.load(sys.stdin); print("managerSession" in r, r["managerSession"])')" "True None"
SESSION=sess-A
run "$BIN/manager_log.sh" resume ag-1 bored >/dev/null 2>&1; expect_eq "manager_log.sh refuses an unknown resume reason" "$?" "2"
run "$BIN/manager_log.sh" resume >/dev/null 2>&1; expect_eq "manager_log.sh refuses a resume without an agent" "$?" "2"
run "$BIN/manager_log.sh" verify 1=maybe >/dev/null 2>&1; expect_eq "manager_log.sh refuses a verify result that is not pass|fail" "$?" "2"
run "$BIN/manager_log.sh" verify >/dev/null 2>&1; expect_eq "manager_log.sh refuses an empty verify" "$?" "2"
run "$BIN/manager_log.sh" pause >/dev/null 2>&1; expect_eq "manager_log.sh refuses an unknown verb" "$?" "2"
run "$BIN/event.sh" manager.spawn managerSession=sess-A >/dev/null 2>&1; expect_eq "event.sh refuses manager.spawn without an agent id" "$?" "2"
run "$BIN/event.sh" manager.start >/dev/null 2>&1; expect_eq "event.sh refuses a manager event without managerSession" "$?" "2"
run "$BIN/event.sh" manager.pause managerSession=sess-A >/dev/null 2>&1; expect_eq "event.sh refuses an unknown manager kind" "$?" "2"
expect_eq "refused manager events were not written" "$(wc -l < "$EV" | tr -d ' ')" "6"

# ── kill_stray_shells.sh: only the pids this round registered die; the watchdog and other agents' shells live ──
# A throwaway process tree whose root's comm contains "claude" (bash under a symlink named so; the
# reaper walks up to the first such ancestor). Under it, Bash-tool-like shells (the shell-snapshots
# marker on their command line): one the executor registered (process.start with its pid in a
# throwaway events log), one registered and then ended (process.end), one nobody registered (another
# agent's), one registered under an earlier round's id, and one running a watchdog.sh. A sleeper
# started outside the fake session is registered too: a pid that is not under the session is STALE.
RT="$TMP/reaper"; mkdir -p "$RT/kernel"
ln -s /bin/bash "$RT/claude-sim"
printf '#!/bin/bash\nsleep 300\n' > "$RT/kernel/watchdog.sh"
cp "$BIN/kill_stray_shells.sh" "$BIN/help.sh" "$BIN/cli_help.py" "$BIN/remote_kill.py" "$BIN/vcs.sh" "$BIN/proc_lib.py" "$RT/kernel/"
REV="$RT/events.jsonl"
sleep 300 & outside=$!
# registrations as the kernel writes them, {pid, what} only, stamped after the shell started; `old` is one stamped
# long before its pid's process started: the pid was handed to another process since (REUSED)
cat > "$RT/tree.sh" <<EOF
reg() { printf '{"at":"x","ts":%s,"kind":"%s","rotationId":"%s","head":"x","process":{"pid":%s,"what":"t"}}\n' "\$(date +%s)" "\$1" "\$3" "\$2" >> "$REV"; }
old() { printf '{"at":"then","ts":%s,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":%s,"what":"t"}}\n' "\$((\$(date +%s) - 3600))" "\$1" >> "$REV"; }
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & reused=\$!
/bin/zsh -c 'true shell-snapshots; trap "sleep 300 & wait" TERM; sleep 300 & wait; sleep 300' >/dev/null 2>&1 & late=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & mine=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & ended=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & other=\$!
/bin/zsh -c 'true shell-snapshots; bash $RT/kernel/watchdog.sh; :' >/dev/null 2>&1 & wd=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & lastround=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & regwd=\$!
: > "$REV"
reg process.start \$mine r-test
printf '{"at":"x","ts":$NOW,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":%s,"what":"watchdog-lane-7"}}\n' "\$regwd" >> "$REV"
reg process.start \$ended r-test; reg process.end \$ended r-test
reg process.start $outside r-test
reg process.start \$lastround r-old
old \$reused
reg process.start 1 r-test
printf '{"at":"x","ts":1,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":"12x","what":"t"}}\n' >> "$REV"
sleep 1
reg process.start \$late r-test
lc=\$(pgrep -P \$late)
ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test ROTATION_REAP_REMOTE_CMD="touch $RT/remote-reaped" \
  bash "$RT/kernel/kill_stray_shells.sh" > "$RT/reaper.out" 2>&1; echo "rc=\$?" > "$RT/reaper.rc"
sleep 1
alive() { kill -0 "\$1" 2>/dev/null && echo alive || echo dead; }
# the child \$late started on TERM, after the check listed its tree
lc2=\$(pgrep -P \$late | grep -vx "\$lc" | head -1)
echo "mine=\$(alive \$mine) ended=\$(alive \$ended) other=\$(alive \$other) watchdog=\$(alive \$wd) lastround=\$(alive \$lastround) regwd=\$(alive \$regwd) reused=\$(alive \$reused) latechild=\$([ -n "\$lc2" ] && alive \$lc2 || echo none) init=\$(ps -p 1 >/dev/null && echo alive || echo dead)"
echo "reusedpid=\$reused" > "$RT/reaper.pids"
down() { local c; for c in \$(pgrep -P "\$1"); do down "\$c"; done; kill "\$1" 2>/dev/null; }
down "\$mine"; down "\$ended"; down "\$other"; down "\$wd"; down "\$lastround"; down "\$regwd"; down "\$reused"; down "\$late"
EOF
tree=$("$RT/claude-sim" "$RT/tree.sh" 2>/dev/null)
expect_eq "reaper: the registered shell dies; the ended, the unregistered, the earlier round's, the watchdog shell, a registered watchdog, a reused pid and a child started after the check live" \
  "$tree" "mine=dead ended=alive other=alive watchdog=alive lastround=alive regwd=alive reused=alive latechild=alive init=alive"
expect_eq "reaper: KILL lines name the registered shells and the children listed at the check only" "$(grep -c '^KILL ' "$RT/reaper.out")" "4"
reusedpid=$(sed -n 's/^reusedpid=//p' "$RT/reaper.pids")
expect_has "L: a pid that started after its registration is REUSED, with both times" "$(cat "$RT/reaper.out")" "REUSED $reusedpid (registered then, now started "
expect_not "L: the reused pid is not killed" "$(cat "$RT/reaper.out")" "KILL $reusedpid:"
expect_has "L: a registration of pid 1 is refused" "$(cat "$RT/reaper.out")" "REFUSED 1: "
expect_has "L: a pid that is not a number is refused" "$(cat "$RT/reaper.out")" 'REFUSED "12x": '
expect_not "L: pid 1 is never ended" "$(cat "$RT/reaper.out")" "KILL 1:"
# one rule in both places: the watchdog's live processes and the reaper agree on the same registrations
same=$(python3 - "$BIN" "$$" "$outside" <<'PY'
import sys, time
sys.path.insert(0, sys.argv[1])
import proc_lib, watch_lib
me, other = int(sys.argv[2]), int(sys.argv[3])
now = int(time.time())
events = [{"kind": "process.start", "ts": now, "process": {"pid": me, "what": "t"}},
          {"kind": "process.start", "ts": now - 86400 * 30, "process": {"pid": other, "what": "t"}},
          {"kind": "process.start", "ts": now, "process": {"pid": 1, "what": "t"}}]
live = sorted(p["pid"] for p in watch_lib.live_processes(events))
direct = sorted(e["process"]["pid"] for e in events[:2] if proc_lib.same_process(e["process"]["pid"], e["ts"]))
print(live == direct == [me], watch_lib.same_process is proc_lib.same_process)
PY
)
expect_eq "L: watch_lib.live_processes and the reaper's check use one rule" "$same" "True True"
expect_has "reaper: the registered pid outside the session is STALE, not killed" "$(cat "$RT/reaper.out")" "STALE $outside"
expect_eq "reaper: the sleeper outside the session is alive" "$(kill -0 "$outside" 2>/dev/null && echo alive || echo dead)" "alive"
expect_has "reaper: reports the count" "$(cat "$RT/reaper.out")" "REAPED 4"
expect_eq "reaper: exits 0" "$(cat "$RT/reaper.rc")" "rc=0"
expect_eq "reaper: the project's pattern reap command is no longer run" "$([ -e "$RT/remote-reaped" ] && echo ran || echo no)" "no"
expect_has "reaper: and says it ignored it" "$(cat "$RT/reaper.out")" "IGNORED ROTATION_REAP_REMOTE_CMD"
kill "$outside" 2>/dev/null
# manager mode: manager.active in the state directory. Registered pids are still this round's own and die;
# the runner reap is skipped and said so. An empty registry is CLEAN.
mkdir -p "$RT/state-managed"; echo "rotation=r-x executor=e id=a since=t session=s" > "$RT/state-managed/manager.active"
rm -f "$RT/remote-reaped"
cat > "$RT/tree2.sh" <<EOF
reg() { printf '{"at":"x","ts":%s,"kind":"%s","rotationId":"%s","head":"x","process":{"pid":%s,"what":"t"}}\n' "\$(date +%s)" "\$1" "\$3" "\$2" >> "$REV"; }
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & mine=\$!
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & other=\$!
/bin/zsh -c 'true shell-snapshots; bash $RT/kernel/watchdog.sh; :' >/dev/null 2>&1 & wd=\$!
: > "$REV"
reg process.start \$mine r-test
sleep 1
ROTATION_STATE_DIR="$RT/state-managed" ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test ROTATION_REAP_REMOTE_CMD="touch $RT/remote-reaped" \
  bash "$RT/kernel/kill_stray_shells.sh" > "$RT/reaper2.out" 2>&1; echo "rc=\$?" > "$RT/reaper2.rc"
sleep 1
alive() { kill -0 "\$1" 2>/dev/null && echo alive || echo dead; }
echo "mine=\$(alive \$mine) other=\$(alive \$other) watchdog=\$(alive \$wd)"
: > "$REV"
ROTATION_STATE_DIR="$RT/state-managed" ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test \
  bash "$RT/kernel/kill_stray_shells.sh" > "$RT/reaper3.out" 2>&1
sleep 1
echo "other=\$(alive \$other) watchdog=\$(alive \$wd)"
down() { local c; for c in \$(pgrep -P "\$1"); do down "\$c"; done; kill "\$1" 2>/dev/null; }
down "\$mine"; down "\$other"; down "\$wd"
EOF
ln -s /bin/bash "$RT/codex"
tree2=$("$RT/codex" "$RT/tree2.sh" 2>/dev/null)
expect_eq "reaper: Codex manager mode — the registered shell dies, the other agent's shell and the watchdog live" \
  "$tree2" "$(printf 'mine=dead other=alive watchdog=alive\nother=alive watchdog=alive')"
expect_has "reaper: manager mode skips the remote reap and says so" "$(cat "$RT/reaper2.out")" "SKIP remote reap: manager mode"
expect_eq "reaper: manager mode did not run the remote reap command" "$([ -e "$RT/remote-reaped" ] && echo ran || echo no)" "no"
expect_eq "reaper: manager mode exits 0" "$(cat "$RT/reaper2.rc")" "rc=0"
expect_has "reaper: an empty registry is CLEAN" "$(cat "$RT/reaper3.out")" "CLEAN: no registered process"
expect_not "reaper: an empty registry kills nothing" "$(cat "$RT/reaper3.out")" "KILL"
# the check itself cannot run (a `ps` first on PATH answers lstart with nothing, or with text that is no date):
# the reaper says so, ends nothing and exits 3, never CLEAN
mkdir -p "$RT/ps-empty" "$RT/ps-junk" "$RT/ps-nosession"
printf '#!/bin/sh\ncase "$*" in *lstart=*) exit 0 ;; esac\nexec /bin/ps "$@"\n' > "$RT/ps-empty/ps"
printf '#!/bin/sh\ncase "$*" in *lstart=*) echo "not a date"; exit 0 ;; esac\nexec /bin/ps "$@"\n' > "$RT/ps-junk/ps"
printf '#!/bin/sh\ncase "$*" in *comm=*) echo bash; exit 0 ;; esac\nexec /bin/ps "$@"\n' > "$RT/ps-nosession/ps"
chmod +x "$RT/ps-empty/ps" "$RT/ps-junk/ps" "$RT/ps-nosession/ps"
cat > "$RT/tree3.sh" <<EOF
/bin/zsh -c 'true shell-snapshots; sleep 300; :' >/dev/null 2>&1 & mine=\$!
printf '{"at":"x","ts":%s,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":%s,"what":"t"}}\n' "\$(date +%s)" "\$mine" > "$REV"
sleep 1
alive() { kill -0 "\$1" 2>/dev/null && echo alive || echo dead; }
for v in empty junk; do
  PATH="$RT/ps-\$v:\$PATH" ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test \
    bash "$RT/kernel/kill_stray_shells.sh" > "$RT/reaper-\$v.out" 2>&1
  echo "\$v rc=\$? mine=\$(alive \$mine)"
done
down() { local c; for c in \$(pgrep -P "\$1"); do down "\$c"; done; kill "\$1" 2>/dev/null; }
down "\$mine"
EOF
tree3=$("$RT/claude-sim" "$RT/tree3.sh" 2>/dev/null)
expect_eq "L: no start time for a live pid, or one that is no date: exit 3, nothing ended" "$tree3" \
  "$(printf 'empty rc=3 mine=alive\njunk rc=3 mine=alive')"
for v in empty junk; do
  expect_has "L: the check that did not run says so ($v)" "$(cat "$RT/reaper-$v.out")" "REAP CHECK FAILED"
  expect_not "L: and is not CLEAN ($v)" "$(cat "$RT/reaper-$v.out")" "CLEAN"
done
# the operator's terminal (no session ancestor: a `ps` that names every command bash) prints REUSED and REFUSED
# too; a registration without a label keeps its fields in place
sleep 300 & opd=$!
sleep 1
{
  printf '{"at":"then","ts":%s,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":%s}}\n' "$(( $(date +%s) - 3600 ))" "$opd"
  printf '{"at":"x","ts":%s,"kind":"process.start","rotationId":"r-test","head":"x","process":{"pid":1,"what":"t"}}\n' "$(date +%s)"
} > "$REV"
out=$(PATH="$RT/ps-nosession:$PATH" ROTATION_REAP_OPERATOR=1 ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test \
  bash "$RT/kernel/kill_stray_shells.sh" 2>&1); rc=$?
kill "$opd" 2>/dev/null
expect_eq "L: operator mode exits 0" "$rc" 0
expect_eq "L: operator mode prints REUSED, a label-less registration with its fields in place" \
  "$(printf '%s\n' "$out" | grep -cE "^REUSED $opd \(registered then, now started [A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]+ [0-9:]{8} [0-9]{4}\): registered as ''")" 1
expect_has "L: operator mode prints REFUSED" "$out" "REFUSED 1: registered as 't'"
expect_has "L: operator mode still ends nothing" "$out" "OPERATOR — outside a CLI session: nothing reaped, 0 registered"
# the registration itself: event.sh accepts process.start / process.end with a pid and refuses them without
run "$BIN/event.sh" process.start process.pid=int:4242 process.what=gate >/dev/null 2>&1; expect_eq "event.sh records process.start with a pid" "$?" "0"
expect_eq "process.start row carries the pid" "$(tail -1 "$EV" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["kind"], r["process"]["pid"], r["process"]["what"])')" "process.start 4242 gate"
run "$BIN/event.sh" process.end process.pid=int:4242 >/dev/null 2>&1; expect_eq "event.sh records process.end" "$?" "0"
run "$BIN/event.sh" process.start process.what=gate >/dev/null 2>&1; expect_eq "event.sh refuses process.start without a pid" "$?" "2"
run "$BIN/event.sh" process.start process.pid=4242 >/dev/null 2>&1; expect_eq "event.sh refuses a pid that is not int:" "$?" "2"

# ── a job recorded without a host is local: its log is read here, the remote grep is never called ──
# never.sh stands in for a remote grep that must not run (exit 7 = unknown, which would show as `(unknown)`)
printf '#!/bin/sh\nexit 7\n' > "$TMP/never.sh"; chmod +x "$TMP/never.sh"
MARKER="$TMP/no-marker"; SESSION=sess-A
reset
ev 3500 rotation.end '"trigger":"self"'
ev 900 remote.start "\"remote\":{\"kind\":\"close.plan\",\"sha\":\"abc\",\"log\":\"$TMP/local-seg.log\",\"marker\":\"^DONE segment=plan \"}"
GREP_CMD="$TMP/never.sh"
local_action() { run "$BIN/recover.sh" | tail -1; }
expect_eq "local job (no host), no log yet: not-seen without calling the remote grep" "$(local_action)" "RESPAWN executor leftover=remote:close.plan@abc(not-seen)"
echo "START plan" > "$TMP/local-seg.log"
expect_eq "local job, log without the marker: not-seen" "$(local_action)" "RESPAWN executor leftover=remote:close.plan@abc(not-seen)"
echo "DONE segment=plan head=abc rc=0" >> "$TMP/local-seg.log"
expect_eq "local job, marker in the local log: seen" "$(local_action)" "RESPAWN executor leftover=remote:close.plan@abc(seen)"
expect_has "page prints the local job without a host" "$(run "$BIN/recover.sh")" "kind=close.plan sha=abc log=$TMP/local-seg.log host=— "
ev 400 executor.waiting "\"remote\":{\"log\":\"$TMP/local-seg.log\",\"marker\":\"^DONE segment=plan \"}"
out=$(watch); expect_eq "WAKE on a local job's marker (no host) → exit 10" "$?" "10"
ev 1100 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"abd\",\"log\":\"$TMP/with-host.log\",\"marker\":\"DONE\",\"host\":\"h\"}"
expect_has "a job with a host still goes through the remote grep (unknown here)" "$(local_action)" "remote:gate@abd(unknown)"

# ── a finished job nobody recorded the end of: the page offers the commands that collect it ──
# collect.sh stands in for the project's ROTATION_REMOTE_COLLECT_CMD: it knows where a gate leaves its results and
# nothing else (prints nothing for other kinds)
cat > "$TMP/collect.sh" <<'EOF'
#!/bin/sh
# <kind> <sha> <log> <host> <rotationId>
[ "$1" = gate ] || exit 0
echo "fetch-gate-results $2 from $4 log=$3 round=$5"
echo "record-gate-end $2"
EOF
chmod +x "$TMP/collect.sh"
GREP_CMD="$TMP/fake_grep.sh"
reset
ev 3500 rotation.end '"trigger":"self"'
ev 900 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"marker\":\"[0-9]+ pass\",\"host\":\"h\"}"
ev 800 remote.start "\"remote\":{\"kind\":\"close.plan\",\"sha\":\"abc\",\"log\":\"$TMP/local-seg.log\",\"marker\":\"^DONE segment=plan \"}"
ev 700 remote.start "\"remote\":{\"kind\":\"sweep\",\"sha\":\"abc\",\"log\":\"$TMP/sweep.log\",\"marker\":\"DONE\",\"host\":\"h\"}"
out=$(COLLECT_CMD="$TMP/collect.sh" run "$BIN/recover.sh")
expect_has "page: the project's collect commands for a kind it knows, with every argument passed" "$out" "    collect: fetch-gate-results abc from h log=$TMP/gate-abc.log round=r-test"
expect_has "page: every line the project printed" "$out" "    collect: record-gate-end abc"
expect_has "page: a kind the project does not know gets the record-the-end command, host left out for a local job" "$out" \
  "    collect: bash $BIN/event.sh remote.end remote.kind=close.plan remote.sha=abc remote.log=$TMP/local-seg.log remote.status=ok"
expect_not "page: a job whose marker is not in the log gets no command" "$out" "remote.kind=sweep"
out=$(run "$BIN/recover.sh")
expect_has "no collect command configured: the record-the-end command, with the host" "$out" \
  "    collect: bash $BIN/event.sh remote.end remote.kind=gate remote.sha=abc remote.log=$TMP/gate-abc.log remote.host=h remote.status=ok"
expect_eq "--json carries the commands" \
  "$(COLLECT_CMD="$TMP/collect.sh" run "$BIN/recover.sh" --json | python3 -c 'import json,sys; r=json.load(sys.stdin)["remotes"]; print(len(r[0]["collect"]), len(r[1]["collect"]), len(r[2]["collect"]))')" "2 1 0"
expect_not "--no-probe: the marker is unknown, no command is offered" "$(COLLECT_CMD="$TMP/collect.sh" run "$BIN/recover.sh" --no-probe)" "    collect:"
# the command printed is the one that closes the record: running it leaves nothing open
run sh -c "$(printf '%s\n' "$out" | sed -n 's/^    collect: //p' | head -1)" >/dev/null
expect_eq "running the offered command records the end" "$(action)" "RESPAWN executor leftover=remote:close.plan@abc(seen);remote:sweep@abc(not-seen)"

# ages below are measured against a pinned clock (ROTATION_NOW = NOW, the time the fixtures are dated from), so
# they do not grow while a loaded machine runs the test slowly
export ROTATION_NOW="$NOW"
# ── a worker registered as running whose transcript stopped (dead?) ───────
# transcripts live in config dirs as <dir>/projects/<project>/<session>/subagents/agent-<id>.jsonl; the worker's
# start event carries no session, so the round's executor's managerSession (sess-A) is where it is looked for
tr_file() {  # tr_file <config dir> <session> <agent id> <seconds ago>
  local f="$1/projects/-x-repo/$2/subagents/agent-$3.jsonl"
  mkdir -p "$(dirname "$f")"; echo '{}' > "$f"
  set_fixture_mtime "$f" "$((NOW - $4))"
}
reset
ev 3500 rotation.end '"trigger":"self"'
ev 600 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 500 agent.start "$(agent w9 worker '"id":"ag-w9"')"
tr_file "$TMP/cfg-b" sess-A ag-w9 1500
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "dead?: the agent line shows the transcript state and its age" "$out" "transcript=dead? (25 min since written)"
expect_has "dead?: the page says what to do, with the id, the session and the task" "$out" "dead? w9: its transcript $TMP/cfg-b/projects/-x-repo/sess-A/subagents/agent-ag-w9.jsonl"
expect_has "dead?: continue or end and re-dispatch" "$out" "continue it (SendMessage to ag-w9, from session sess-A)"
expect_has "dead?: a worker without a worktree may be continued by SendMessage" "$out" "continue it (SendMessage to ag-w9"
# a dead? worker WITH a worktree is never continued by SendMessage: re-spawn from its branch
ev 450 agent.start "$(agent w10 worker '"id":"ag-w10","worktree":"/x/repo/.claude/worktrees/agent-ag-w10"')"
tr_file "$TMP/cfg-b" sess-A ag-w10 1500
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "dead? worktree worker: re-spawn from its branch" "$out" "dispatch a fresh isolated worker that first cherry-picks the commits of branch agent-ag-w10"
expect_has "dead? worktree worker: says why SendMessage is out" "$out" "do not SendMessage a worktree agent"
expect_not "dead? worktree worker is not offered SendMessage" "$out" "SendMessage to ag-w10"
expect_eq "--json carries the transcript state" \
  "$(run "$BIN/recover.sh" --json --no-probe | python3 -c 'import json,sys; w=json.load(sys.stdin)["workers"]; print(w[0]["name"], w[0]["transcript"]["state"], w[0]["transcript"]["session"])')" "w9 dead? sess-A"
out=$(watch); rc=$?
expect_eq "watchdog: a dead? worker is a WAKE" "$rc" "10"
expect_has "watchdog: WAKE names the worker and its id" "$out" "WAKE dead? worker(s) w9(ag-w9,"
# a manager.resume recorded before the worker went dead? relays nothing: still a WAKE
ev 400 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex"},"reason":"wake"}'
watch >/dev/null; expect_eq "dead?: a manager.resume from before it went dead? is no relay, still a WAKE" "$?" "10"
# the manager relays it (manager.resume after the WAKE): the page still says dead?, the watchdog stays quiet
ev 100 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex"},"reason":"wake"}'
watch >/dev/null; expect_eq "dead?: relayed by a manager.resume, no WAKE" "$?" "0"
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "relayed: the page still shows dead?" "$out" "dead? w9: its transcript"
expect_has "relayed: the page says when it was relayed" "$out" "relayed $(fixture_utc_at "$((NOW - 100))") (manager.resume"
# another worker that went dead? after that resume was never relayed: a WAKE naming it alone
ev 90 agent.start "$(agent w10 worker '"id":"ag-w10"')"
tr_file "$TMP/cfg-b" sess-A ag-w10 1250
out=$(watch); rc=$?
expect_eq "relayed w9 + unrelayed dead? w10: a WAKE" "$rc" "10"
expect_has "the WAKE names w10" "$out" "w10(ag-w10,"
expect_not "the WAKE leaves out the relayed w9" "$out" "w9(ag-w9,"
ev 80 agent.end "$(agent w10 worker '"id":"ag-w10"')"
# written again after the resume, then silent for the threshold once more: a WAKE again
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3400 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3350 agent.start "$(agent w9 worker '"id":"ag-w9"')"
ev 2000 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex"},"reason":"wake"}'
tr_file "$TMP/cfg-b" sess-A ag-w9 3300
watch >/dev/null; expect_eq "relayed at 2000 s ago, not written since: no WAKE" "$?" "0"
tr_file "$TMP/cfg-b" sess-A ag-w9 1300
out=$(watch); rc=$?
expect_eq "written after the resume, silent ≥ the threshold again: a WAKE" "$rc" "10"
expect_has "the renewed WAKE names w9" "$out" "w9(ag-w9,"
expect_not "the renewed dead? is not marked relayed" "$(run "$BIN/recover.sh" --no-probe)" "relayed "
tr_file "$TMP/cfg-b" sess-A ag-w9 60
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "a transcript written a minute ago is alive" "$out" "transcript=alive (1 min since written)"
expect_not "alive: no dead? line" "$out" "dead? w9"
watch >/dev/null; expect_eq "watchdog: an alive worker is no WAKE" "$?" "0"
# the session process (this test) started after the worker's last write: the worker went with the earlier one, however
# fresh its transcript
export CLAUDE_PID=$$
expect_has "session process not registered: only the age counts" "$(run "$BIN/recover.sh" --no-probe)" "transcript=alive"
register_session "$TMP/cfg-a" $$ sess-A
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "restarted session: a transcript written before the restart is dead?, not alive" "$out" "transcript=dead? ("
expect_has "restarted session: the page says why" "$out" "and this session restarted at "
expect_has "restarted session: the page says what to do" "$out" "which ended it while it is still registered as running. Tell the executor: "
out=$(watch); rc=$?
expect_eq "restarted session: the worker is a WAKE at once" "$rc" "10"
expect_has "restarted session: the WAKE names it" "$out" "WAKE dead? worker(s) w9(ag-w9,"
ev 0 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex"},"reason":"restart"}'
watch >/dev/null; expect_eq "restarted session: relayed by the manager.resume, no WAKE" "$?" "0"
expect_has "restarted session: the page says how long that holds" "$(run "$BIN/recover.sh" --no-probe)" "no WAKE for 20 min after it"
out=$(ROTATION_NOW=$((NOW + 1390)) watch); rc=$?
expect_eq "restarted session: no end recorded 1390 s after the manager.resume: a WAKE" "$rc" "10"
expect_has "that WAKE names the worker" "$out" "w9(ag-w9,"
SESSION=sess-B
expect_has "another session restarted: the worker is alive" "$(run "$BIN/recover.sh" --no-probe)" "transcript=alive"
SESSION=sess-A
tr_file "$TMP/cfg-b" sess-A ag-w9 -5
expect_has "written after the restart (continued): alive" "$(run "$BIN/recover.sh" --no-probe)" "transcript=alive"
# the session opened again in a second process while the worker's own is still up
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3400 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3350 agent.start "$(agent w9 worker '"id":"ag-w9"')"
f="$TMP/cfg-b/projects/-x-repo/sess-A/subagents/agent-ag-w9.jsonl"
sleep 300 & host=$!
host_up=$(date +%s)
sleep 1.1
touch "$f"
sleep 1.1
session_caller "$TMP/caller.sh" "$TMP/cfg-a" sess-A
register_session "$TMP/cfg-a" $$ sess-test
register_session "$TMP/cfg-b" $host sess-A
second() { run bash "$TMP/caller.sh" "$@"; }
expect_has "session opened in a second process, the worker's still up: alive" "$(second "$BIN/recover.sh" --no-probe)" "transcript=alive"
second "$BIN/watchdog.sh" --once >/dev/null; expect_eq "session opened in a second process: no WAKE" "$?" "0"
register_session "$TMP/cfg-b" $host sess-B "$host_up" here "\"sessionSince\":$(date +%s)000"
expect_has "session opened again after the worker's process went to another (/resume): alive" "$(second "$BIN/recover.sh" --no-probe)" "transcript=alive"
second "$BIN/watchdog.sh" --once >/dev/null; expect_eq "session opened again after /resume: no WAKE" "$?" "0"
kill $host; wait $host 2>/dev/null
expect_has "the worker's process gone: dead?" "$(second "$BIN/recover.sh" --no-probe)" "transcript=dead? ("
# which process is the session's: a bash named like the CLI stands in for it; the worker writes once it is up
mkdir "$TMP/cli"; ln -s /bin/bash "$TMP/cli/claude"
unset CLAUDE_PID
{ echo ". '$SCRIPT_DIR/fixtures/sessions.sh'; register_session '$TMP/cfg-a' \$\$ sess-A"
  echo "touch '$f'; sleep 1.1"
  # shellcheck disable=SC2016
  echo '"$@"; exit $?'; } > "$TMP/in_session.sh"
printf '#!/bin/bash\n"$@"\nexit $?\n' > "$TMP/my-claude-wrap.sh"; cp "$TMP/my-claude-wrap.sh" "$TMP/claude"
chmod +x "$TMP/my-claude-wrap.sh" "$TMP/claude"
# own <script line>: whether the pid that line's session process prints is the one found below it. The search runs as a
# plain child: a command substitution would put a fork of the same name in between
cat > "$TMP/own.sh" <<EOF
python3 -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import proc_lib; print(proc_lib.session_process())' "$BIN"
exit \$?
EOF
own() { "$TMP/cli/claude" -c "echo \$\$; $1; exit \$?" | awk 'NR == 1 {p = $1} NR == 2 {print ($1 == p)}'; }
expect_eq "session process: found by its name through a script with claude in its name" \
  "$(own "'$TMP/my-claude-wrap.sh' bash '$TMP/own.sh'")" "1"
expect_eq "session process: CLAUDE_PID names it through a script called claude" \
  "$(own "export CLAUDE_PID=\$\$; '$TMP/claude' bash '$TMP/own.sh'")" "1"
sleep 300 & other=$!
expect_eq "session process: a CLAUDE_PID not above this one is not used" "$(CLAUDE_PID=$other own "bash '$TMP/own.sh'")" "1"
kill $other; wait $other 2>/dev/null
expect_has "found by its name, the worker written since its start: alive" "$(run "$TMP/cli/claude" "$TMP/in_session.sh" "$BIN/recover.sh" --no-probe)" "transcript=alive"
export CLAUDE_PID=$$; register_session "$TMP/cfg-a" $$ sess-A
tr_file "$TMP/cfg-b" sess-A ag-w9 60
ROTATION_AGENT_STATUS=abandoned run "$BIN/agent_log.sh" end w9 >/dev/null
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "ended as abandoned: the page shows it so" "$out" "w9 role=worker status=abandoned"
expect_not "ended as abandoned: no longer alive or dead?" "$out" "transcript="
unset CLAUDE_PID; rm -rf "$TMP/cfg-a/sessions" "$TMP/cfg-b/sessions"
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3400 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3350 agent.start "$(agent w9 worker '"id":"ag-w9"')"
# the threshold is the conf's
tr_file "$TMP/cfg-b" sess-A ag-w9 1500
printf 'ROTATION_CONF_KERNEL=1\nROTATION_WORKER_STALE=2000\n' > "$TMP/stale.conf"
CONF="$TMP/stale.conf" watch >/dev/null; expect_eq "ROTATION_WORKER_STALE=2000 in the conf: 1500 s is not dead" "$?" "0"
ROTATION_WORKER_STALE=60 watch >/dev/null 2>&1; expect_eq "ROTATION_WORKER_STALE from the environment is ignored (conf-only): 1500 s ≥ 1200 default is a WAKE" "$?" "10"
# no transcript anywhere: unknown, never a WAKE
rm -rf "$TMP/cfg-b"
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "no transcript found: unknown" "$out" "transcript=unknown (no transcript found)"
watch >/dev/null; expect_eq "watchdog: an unknown transcript is no WAKE" "$?" "0"
# a dead? worker that may only be waiting: its transcript ends on a tool call nothing has answered, or the
# executor recorded that it is waiting on it. The page asks instead of prescribing a re-dispatch, and the
# watchdog stays quiet until 3 × ROTATION_WORKER_STALE
tr_file_open() {  # tr_file_open <config dir> <session> <agent id> <seconds ago>: last entry an open Bash call
  local f="$1/projects/-x-repo/$2/subagents/agent-$3.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"polling"},{"type":"tool_use","id":"tu1","name":"Bash","input":{}}]}}' > "$f"
  set_fixture_mtime "$f" "$((NOW - $4))"
}
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3450 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3400 agent.start "$(agent w6 worker '"id":"ag-w6","worktree":"/x/repo/.claude/worktrees/agent-ag-w6"')"
tr_file_open "$TMP/cfg-b" sess-A ag-w6 1500
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "open tool call: the page says it may be waiting" "$out" "but its last Bash call has no result yet: it may be waiting on a remote job"
expect_has "open tool call: the page asks the executor" "$out" "Do not re-dispatch it on the transcript alone"
expect_not "open tool call: no re-dispatch is prescribed" "$out" "dispatch a fresh isolated worker"
watch >/dev/null; expect_eq "open tool call, 1500 s: no WAKE" "$?" "0"
tr_file_open "$TMP/cfg-b" sess-A ag-w6 3700
out=$(watch); rc=$?
expect_eq "open tool call, ≥ 3 × the threshold: a WAKE" "$rc" "10"
expect_has "that WAKE asks before re-dispatching" "$out" "WAKE silent worker(s) w6(ag-w6,"
expect_has "that WAKE says why" "$out" "ask the executor before re-dispatching"
# a transcript ending on an answered call is a plain dead?
f="$TMP/cfg-b/projects/-x-repo/sess-A/subagents/agent-ag-w6.jsonl"
printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1"}]}}' >> "$f"
set_fixture_mtime "$f" "$((NOW - 1500))"
expect_has "answered call: the re-dispatch line is back" "$(run "$BIN/recover.sh" --no-probe)" "dispatch a fresh isolated worker"
watch >/dev/null; expect_eq "answered call, 1500 s: a WAKE" "$?" "10"
# the executor recorded that it waits on the worker: softened the same way
ev 1400 executor.waiting '"waiting":{"workers":["w6"]}'
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "executor.waiting names it: the page says so" "$out" "the executor recorded at"
expect_not "executor.waiting names it: no re-dispatch is prescribed" "$out" "dispatch a fresh isolated worker"
watch >/dev/null; expect_eq "executor.waiting names it, 1500 s: no WAKE" "$?" "0"
rm -rf "$TMP/cfg-b"
# the open call queues for a shared host (ROTATION_WAIT_COMMANDS): waiting, not dead?, until 3 × the threshold
tr_file_cmd() {  # tr_file_cmd <seconds ago> <command>: last entry an open Bash call running that command
  local f="$TMP/cfg-b/projects/-x-repo/sess-A/subagents/agent-ag-w6.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
    "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu2\",\"name\":\"Bash\",\"input\":{\"command\":\"$2\"}}]}}" > "$f"
  set_fixture_mtime "$f" "$((NOW - $1))"
}
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3450 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 3400 agent.start "$(agent w6 worker '"id":"ag-w6"')"
tr_file_cmd 1500 'cd /w && bash .dev/autorun/mini_slot.sh wait && cargo build -j 8'
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "wait command, 1500 s: waiting, with what it waits on" "$out" "waiting w6: its transcript has not been written for 25 min, and its open Bash call waits on mini_slot.sh wait (ROTATION_WAIT_COMMANDS)"
expect_has "wait command: the command is shown" "$out" "· cd /w && bash .dev/autorun/mini_slot.sh wait && cargo build -j 8"
expect_not "wait command: no dead? line" "$out" "dead? w6"
expect_eq "wait command: --json state and match" "$(run "$BIN/recover.sh" --json --no-probe | python3 -c 'import json,sys; t=json.load(sys.stdin)["workers"][0]["transcript"]; print(t["state"], t["waitingOn"])')" "waiting mini_slot.sh wait"
watch >/dev/null; expect_eq "wait command, 1500 s: no WAKE" "$?" "0"
tr_file_cmd 3700 'cd /w && bash .dev/autorun/mini_slot.sh wait && cargo build -j 8'
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "wait command, ≥ 3 × the threshold: dead? again, saying what it waited on" "$out" "but its last Bash call (waiting on mini_slot.sh wait) has no result yet"
watch >/dev/null; expect_eq "wait command, ≥ 3 × the threshold: a WAKE" "$?" "10"
tr_file_cmd 1500 'bench-lock heavy cargo test'
printf 'ROTATION_CONF_KERNEL=1\nROTATION_WAIT_COMMANDS=\n' > "$TMP/nowait.conf"
expect_has "default list: bench-lock heavy waits" "$(run "$BIN/recover.sh" --no-probe)" "waits on bench-lock heavy"
expect_has "ROTATION_WAIT_COMMANDS set empty: no command counts, dead? (softened)" "$(CONF="$TMP/nowait.conf" run "$BIN/recover.sh" --no-probe)" "but its last Bash call has no result yet"
printf 'ROTATION_CONF_KERNEL=1\nROTATION_WAIT_COMMANDS=my_queue\\.sh\n' > "$TMP/ownwait.conf"
tr_file_cmd 1500 'sh my_queue.sh take'
expect_has "a project's own list from the conf" "$(CONF="$TMP/ownwait.conf" run "$BIN/recover.sh" --no-probe)" "waits on my_queue.sh"
rm -rf "$TMP/cfg-b"
# the worker's own session on its start event wins over the executor's
reset
ev 3500 rotation.end '"trigger":"self"'
ev 600 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 500 agent.start "$(agent w8 worker '"id":"ag-w8"'),\"managerSession\":\"sess-Z\""
tr_file "$TMP/cfg-a" sess-Z ag-w8 1500
tr_file "$TMP/cfg-a" sess-A ag-w8 10
out=$(watch); rc=$?
expect_eq "the worker's own managerSession is where its transcript is read (sess-Z: dead?)" "$rc" "10"
# no session anywhere on record: found by the id alone (2.6.0), else unknown
reset
ev 3500 rotation.end '"trigger":"self"'
ev 600 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"')"
ev 500 agent.start "$(agent w7 worker '"id":"ag-w7"')"
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "no managerSession on record, no transcript anywhere: unknown" "$out" "transcript=unknown (no transcript found)"
# an ended worker is not judged
ev 100 agent.end "$(agent w7 worker '"id":"ag-w7"')"
expect_not "an ended worker has no transcript state" "$(run "$BIN/recover.sh" --no-probe)" "transcript="
rm -rf "$TMP/cfg-a"

unset ROTATION_NOW

# ── runner jobs end only by their registered pid (remote.pid) and its descendants, never by a pattern ──
# A fake ssh runs its last argument here with /bin/sh, so "the runner" is this machine and its process
# table; the trees below stand in for jobs there.
FS="$TMP/fake-ssh"; mkdir -p "$FS"
cat > "$FS/ssh" <<'EOF'
#!/bin/sh
# stands in for ssh: options and host are dropped, the command runs here
while [ "$#" -gt 1 ]; do shift; done
exec /bin/sh -c "$1"
EOF
chmod +x "$FS/ssh"
lstart() { set -- $(ps -o lstart= -p "$1"); echo "$*"; }
tree_alive() { local n=0 p; for p in "$@"; do kill -0 "$p" 2>/dev/null && n=$((n + 1)); done; echo "$n"; }
down() { local c; for c in $(pgrep -P "$1"); do down "$c"; done; kill "$1" 2>/dev/null; }

# remote_run.sh: records remote.start with the pid line's pid, its start time, the host and its own pid;
# the pid line is not passed on, everything else is; the exit code is the job's
reset
out=$(PATH="$FS:$PATH" run "$BIN/remote_run.sh" h 'echo first; echo second; exit 3' remote.kind=gate remote.sha=abc "remote.log=$TMP/rr.log" 'remote.marker=DONE'); rc=$?
expect_eq "remote_run: the job's exit code passes through" "$rc" "3"
expect_eq "remote_run: the job's output passes through, the pid line does not" "$out" "$(printf 'first\nsecond')"
shape=$(python3 -c '
import json,sys
r=[json.loads(l) for l in open(sys.argv[1])][-1]; m=r["remote"]
print(r["kind"], m["kind"], m["host"], type(m["pid"]).__name__, bool(m["pidStart"].strip()), type(m["launcher"]).__name__)' "$EV")
expect_eq "remote_run: remote.start carries host, int pid, its start time and the launcher pid" "$shape" "remote.start gate h int True int"
PATH="$FS:$PATH" run "$BIN/remote_run.sh" h true remote.kind=gate "remote.log=$TMP/rr.log" remote.host=x >/dev/null 2>&1
expect_eq "remote_run: refuses a caller-set remote.host" "$?" "2"
PATH="$FS:$PATH" run "$BIN/remote_run.sh" 'h;rm' true remote.kind=gate "remote.log=$TMP/rr.log" >/dev/null 2>&1
expect_eq "remote_run: refuses a host that is not a plain name" "$?" "2"
cat > "$FS/ssh-mute" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FS/ssh-mute"; mkdir -p "$FS/mute"; cp "$FS/ssh-mute" "$FS/mute/ssh"
reset
PATH="$FS/mute:$PATH" run "$BIN/remote_run.sh" h true remote.kind=gate "remote.log=$TMP/rr.log" >/dev/null 2>&1
expect_eq "remote_run: exit 0 without a pid line is 65" "$?" "65"
expect_eq "remote_run: and records nothing" "$(wc -l < "$EV" | tr -d ' ')" "0"

# the recorded pid is the root of the job's tree: a lock-like wrapper that defers TERM while its child runs
# (as bench-lock does) and the child itself both end when the registered pid's tree is ended
reset
PATH="$FS:$PATH" run "$BIN/remote_run.sh" h "bash -c 'trap \"exit 143\" TERM; sleep 300; :'" remote.kind=gate "remote.log=$TMP/tree.log" >/dev/null 2>&1 &
rr=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$EV" ] && break; sleep 0.3; done
rpid=$(python3 -c 'import json,sys; print([json.loads(l) for l in open(sys.argv[1])][-1]["remote"]["pid"])' "$EV")
members="$rpid $(pgrep -P "$rpid") $(for c in $(pgrep -P "$rpid"); do pgrep -P "$c"; done)"
expect_eq "the registered pid has the job under it (wrapper and its sleep)" "$([ "$(tree_alive $members)" -ge 2 ] && echo yes || echo no)" "yes"
kcmd=$(python3 "$BIN/remote_kill.py" "$EV" r-test)
expect_has "remote_kill: the command addresses the registered pid on its host" "$kcmd" "ssh -o BatchMode=yes -o ConnectTimeout=5 h "
expect_has "remote_kill: the command checks the pid's start time first" "$kcmd" "ps -o lstart= -p $rpid"
PATH="$FS:$PATH" sh -c "$kcmd" >/dev/null 2>&1
sleep 1
expect_eq "remote_kill: the registered pid and every descendant are gone" "$(tree_alive $members)" "0"
wait "$rr" 2>/dev/null

# a registered pid whose start time no longer matches is another process now: nothing is killed
sleep 300 & victim=$!
reset
ev 600 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/r1.log\",\"host\":\"h\",\"pid\":$victim,\"pidStart\":\"Mon Jan  1 00:00:00 2001\"}"
out=$(PATH="$FS:$PATH" sh -c "$(python3 "$BIN/remote_kill.py" "$EV" r-test)" 2>&1)
expect_has "remote_kill: a pid with another start time is reported, not killed" "$out" "is not the registered job"
expect_eq "remote_kill: that process is alive" "$(tree_alive $victim)" "1"
# a job with a remote.end, a job from another round and a job without a pid get no command at all
reset
ev 600 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/r1.log\",\"host\":\"h\",\"pid\":$victim,\"pidStart\":\"$(lstart $victim)\"}"
ev 500 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/r1.log\",\"status\":\"ok\"}"
ev 400 remote.start "\"remote\":{\"kind\":\"sweep\",\"sha\":\"abc\",\"log\":\"$TMP/r2.log\",\"host\":\"h\"}"
printf '{"at":"x","ts":%s,"kind":"remote.start","rotationId":"r-old","head":"x","remote":{"kind":"gate","log":"%s","host":"h","pid":%s,"pidStart":"%s"}}\n' "$NOW" "$TMP/r3.log" "$victim" "$(lstart $victim)" >> "$EV"
expect_eq "remote_kill: no command for an ended job, a job without a pid, or another round's job" "$(python3 "$BIN/remote_kill.py" "$EV" r-test)" ""

# the reaper ends this round's open runner job by its pid in session mode, and only that
RJ="$RT/remote-job"; mkdir -p "$RJ"
cat > "$RT/tree3.sh" <<EOF
/bin/sh -c 'sleep 300; :' >/dev/null 2>&1 & job=\$!
sleep 0.5
set -- \$(ps -o lstart= -p \$job); st="\$*"
: > "$REV"
printf '{"at":"x","ts":$NOW,"kind":"remote.start","rotationId":"r-test","head":"x","remote":{"kind":"gate","log":"$RJ/g.log","host":"h","pid":%s,"pidStart":"%s"}}\n' "\$job" "\$st" >> "$REV"
printf '{"at":"x","ts":$NOW,"kind":"remote.start","rotationId":"r-test","head":"x","remote":{"kind":"bench.A","log":"$RJ/b.log","host":"h","pid":%s,"pidStart":"%s"}}\n' "$victim" "\$(set -- \$(ps -o lstart= -p $victim); echo "\$*")" >> "$REV"
printf '{"at":"x","ts":$NOW,"kind":"remote.end","rotationId":"r-test","head":"x","remote":{"kind":"bench.A","log":"$RJ/b.log","status":"ok"}}\n' >> "$REV"
PATH="$FS:\$PATH" ROTATION_STATE_DIR="$RT/state-session" ROTATION_EVENTS_LOG="$REV" ROTATION_REAP_ROTATION_ID=r-test \
  bash "$RT/kernel/kill_stray_shells.sh" > "$RT/reaper4.out" 2>&1
sleep 1
kill -0 \$job 2>/dev/null && echo job=alive || echo job=dead
kill \$job 2>/dev/null
EOF
mkdir -p "$RT/state-session"
expect_eq "reaper: session mode ends the open runner job by its registered pid" "$("$RT/claude-sim" "$RT/tree3.sh" 2>/dev/null)" "job=dead"
expect_has "reaper: and reports it" "$(cat "$RT/reaper4.out")" "REMOTE ended pid"
expect_eq "reaper: a job whose end is recorded is left alone" "$(tree_alive $victim)" "1"

# recover: orphan? only when the local launcher is gone; the hint ends the registered pid, or says to confirm
# by hand when none is registered; no pattern command ever appears on the page
sleep 300 & live=$!
sh -c 'exit 0' & gone=$!; wait "$gone"
reset
ev 3500 rotation.end '"trigger":"self"'
ev 900 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"o1\",\"log\":\"$TMP/o1.log\",\"marker\":\"DONE\",\"host\":\"h\",\"pid\":$victim,\"pidStart\":\"$(lstart $victim)\",\"launcher\":$gone}"
ev 800 remote.start "\"remote\":{\"kind\":\"bench.A\",\"sha\":\"o2\",\"log\":\"$TMP/o2.log\",\"marker\":\"DONE\",\"host\":\"h\",\"launcher\":$gone}"
ev 700 remote.start "\"remote\":{\"kind\":\"close.sweep\",\"sha\":\"o3\",\"log\":\"$TMP/o3.log\",\"marker\":\"DONE\",\"host\":\"h\",\"pid\":$victim,\"pidStart\":\"$(lstart $victim)\",\"launcher\":$live}"
page=$(run "$BIN/recover.sh" --no-probe)
last=$(printf '%s\n' "$page" | tail -1)
expect_has "recover: launcher gone, pid registered → orphan?" "$last" "remote:gate@o1(unknown,orphan?)"
expect_has "recover: launcher gone, no pid → orphan?" "$last" "remote:bench.A@o2(unknown,orphan?)"
expect_has "recover: launcher alive → not marked" "$last" "remote:close.sweep@o3(unknown)"
expect_has "recover: the orphan's hint ends its registered pid on its host" "$page" "end it (its registered pid and descendants only): ssh -o BatchMode=yes -o ConnectTimeout=5 h "
expect_has "recover: the hint names that pid" "$page" "ps -o lstart= -p $victim"
expect_has "recover: no pid registered → confirm by hand" "$page" "end it: no PID registered: do not look for it by command-line pattern; confirm by hand"
expect_eq "recover: one hint per orphan, none for the job whose launcher lives" "$(printf '%s\n' "$page" | grep -c '    end it')" "2"
expect_not "recover: the page has no pkill -f" "$page" "pkill -f"
expect_not "recover: the page has no pgrep -f" "$page" "pgrep -f"
json=$(run "$BIN/recover.sh" --no-probe --json)
expect_eq "recover --json: orphan flags in order" "$(printf '%s' "$json" | python3 -c 'import json,sys; print([r["orphan"] for r in json.load(sys.stdin)["remotes"]])')" "[True, True, False]"
expect_not "recover --json: no pkill -f / pgrep -f" "$(printf '%s' "$json" | grep -E 'pkill -f|pgrep -f')" "-f"
# a job recorded before launchers were (no remote.launcher) is not judged
reset
ev 3500 rotation.end '"trigger":"self"'
ev 900 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"o4\",\"log\":\"$TMP/o4.log\",\"marker\":\"DONE\",\"host\":\"h\"}"
expect_eq "recover: no launcher on record → not marked" "$(run "$BIN/recover.sh" --no-probe | tail -1)" "RESPAWN executor leftover=remote:gate@o4(unknown)"
{ kill "$victim" "$live"; wait "$victim" "$live"; } 2>/dev/null

# ages below are measured against a pinned clock (ROTATION_NOW = NOW, the time the fixtures are dated from), so
# they do not grow while a loaded machine runs the test slowly
export ROTATION_NOW="$NOW"
# ── a running worker whose transcript is being written: the executor is waiting on it, not stopped ──
# the executor polls its workers in one foreground tool call, which records no event and leaves its own
# transcript alone; a worker / reviewer / research transcript written within --wake seconds answers both WAKEs
# and counts as a sign of life for STALE. The main tree's HEAD goes back to the day-old commit first, so a fresh
# commit answers nothing here.
g reset -q --hard HEAD~1
live_round() {  # live_round <worker name> <role>: the executor (session sess-A) and one running agent of this round
  reset
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  ev 2900 agent.start "$(agent "$1" "$2" "\"id\":\"ag-$1\"")"
}
live_round w5 worker
ev 400 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
tr_file "$TMP/cfg-b" sess-A ag-w5 30
out=$(watch); expect_eq "remote.end 400 s ago, worker transcript written 30 s ago: no WAKE" "$?" "0"
expect_has "the OK line names the live worker" "$out" "live_workers=w5"
tr_file "$TMP/cfg-b" sess-A ag-w5 400
out=$(watch); expect_eq "the worker's transcript is as old as the remote.end (400 s ≥ --wake 300): WAKE" "$?" "10"
expect_has "that WAKE is the remote.end one" "$out" "WAKE remote.end kind=gate sha=abc"
watch --wake 500 >/dev/null; expect_eq "the same under --wake 500: no WAKE" "$?" "0"
live_round r5 reviewer
ev 400 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
tr_file "$TMP/cfg-b" sess-A ag-r5 30
watch >/dev/null; expect_eq "a running reviewer whose transcript is being written counts the same: no WAKE" "$?" "0"
# a satisfied executor.waiting: the listed worker ended, another one still writes
live_round w5 worker
ev 2800 agent.start "$(agent w6 worker '"id":"ag-w6"')"
ev 2700 executor.waiting '"workers":["w6"]'
ev 2000 agent.end "$(agent w6 worker '"id":"ag-w6","status":"ok"')"
tr_file "$TMP/cfg-b" sess-A ag-w5 30
watch >/dev/null; expect_eq "awaited worker ended, another running worker writes: no WAKE" "$?" "0"
tr_file "$TMP/cfg-b" sess-A ag-w5 400
out=$(watch); expect_eq "awaited worker ended, the other one silent 400 s: WAKE" "$?" "10"
expect_has "that WAKE is the executor.waiting one" "$out" "WAKE workers=w6 is done"
# an ended worker writing its transcript is no sign that the executor waits on it
live_round w5 worker
ev 2500 agent.end "$(agent w5 worker '"id":"ag-w5","status":"ok"')"
ev 400 remote.end "\"remote\":{\"kind\":\"gate\",\"sha\":\"abc\",\"log\":\"$TMP/gate-abc.log\",\"status\":\"ok\"}"
tr_file "$TMP/cfg-b" sess-A ag-w5 30
watch >/dev/null; expect_eq "an ended worker's fresh transcript does not hold off the WAKE" "$?" "10"
# STALE: every event and commit is old; a running worker's transcript write is the last sign of life
live_round w5 worker
tr_file "$TMP/cfg-b" sess-A ag-w5 60
out=$(watch); expect_eq "events 2900 s old, the worker wrote 60 s ago: no STALE" "$?" "0"
# the open worker holds STALE off for ROTATION_OPEN_WORKER_STALE (default 7200); 1 here, so the older rule shows
printf 'ROTATION_CONF_KERNEL=1\nROTATION_OPEN_WORKER_STALE=1\n' > "$TMP/open1.conf"
tr_file "$TMP/cfg-b" sess-A ag-w5 1100
out=$(CONF="$TMP/open1.conf" watch --stale 1000); expect_eq "the worker's transcript is 1100 s old: STALE under --stale 1000" "$?" "11"
expect_has "the STALE line names the transcript as the last sign of life" "$out" "(last: transcript of w5 at "
rm -rf "$TMP/cfg-b"
CONF="$TMP/open1.conf" watch >/dev/null; expect_eq "no transcript found and every event 2900 s old: STALE" "$?" "11"

# ── an open worker: the executor waits on it in a foreground Agent call, which records nothing ──
# no transcript is found (a foreground worker has no id until it ends); every event and commit is old
ROT_SAVED=$(cat "$ROT")
open_round() {  # open_round <seconds the worker has been open>: the round opened just before the worker
  reset
  printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - $1 - 300))" "$C0" > "$ROT"
  ev $(( $1 + 200 )) rotation.end '"trigger":"self"'
  ev $(( $1 + 100 )) agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  ev "$1" agent.start "$(agent w-open worker)"
}
open_round 2400
out=$(watch); expect_eq "a worker open 40 min, nothing else for 40 min: no STALE" "$?" "0"
expect_has "the OK line names the open worker" "$out" "open_workers=w-open (oldest w-open open 24"
open_round 7300
out=$(watch); expect_eq "a worker open over 2 h: STALE" "$?" "11"
expect_has "the STALE line names the worker and how long it has been open" "$out" "STALE worker w-open open for 73"
expect_has "and says over 7200 s" "$out" " s (over 7200 s) since "
ev 100 agent.end "$(agent w-open worker '"id":"ag-wo","status":"ok"')"
watch >/dev/null; expect_eq "the worker ended 100 s ago: no STALE" "$?" "0"
printf 'ROTATION_CONF_KERNEL=1\nROTATION_OPEN_WORKER_STALE=1800\n' > "$TMP/open1800.conf"
open_round 2400
out=$(CONF="$TMP/open1800.conf" watch); expect_eq "ROTATION_OPEN_WORKER_STALE=1800 in the conf: 40 min open is STALE" "$?" "11"
expect_has "and the line says over 1800 s" "$out" " s (over 1800 s) since "
printf '%s\n' "$ROT_SAVED" > "$ROT"

export ROTATION_NOW="$NOW"

# ── windows: window.sh records them, status derives them from the events, the watchdog reads them ──
win_round() {
  reset
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
}
. "$SCRIPT_DIR/fixtures/window_clock_cases.sh"
win_round
out=$(run "$BIN/window.sh" status bench); rc=$?
expect_eq "window: none recorded → status CLOSED, exit 1" "$rc:$out" "1:CLOSED name=bench"
run "$BIN/window.sh" open bench --host mini --until +3600 --reason "r77 close bench" >/dev/null
expect_eq "window: open is recorded" "$?" "0"
out=$(run "$BIN/window.sh" status bench); rc=$?
expect_eq "window: open → status exit 0" "$rc" "0"
expect_eq "window: status prints the full OPEN deadline" "$out" "OPEN name=bench host=mini until=$(fixture_utc_at "$((NOW + 3600))") overdue=no"
expect_has "window.open carries the exact deadline as epoch and ISO, host and reason" "$(grep '"window.open"' "$EV")" "\"until\":$((NOW + 3600)),\"untilAt\":\"$(fixture_utc_at "$((NOW + 3600))")\",\"host\":\"mini\",\"reason\":\"r77 close bench\""
expect_eq "window: status --json" "$(run "$BIN/window.sh" status bench --json | python3 -c 'import json,sys; w=json.load(sys.stdin); print(w["open"], w["host"], isinstance(w["until"], int), w["overdue"])')" "True mini True False"
expect_eq "window: status without a name lists the open ones" "$(run "$BIN/window.sh" status)" "$out"
out=$(run "$BIN/window.sh" open bench --until +7200); rc=$?
expect_has "window: opening an open window records an extend" "$rc:$out" "0:window.sh: bench is already open; recording window.extend"
expect_eq "window: one open, one extend on record" "$(grep -c '"window.open"' "$EV"):$(grep -c '"window.extend"' "$EV")" "1:1"
expect_has "window: the extend kept the host" "$(run "$BIN/window.sh" status bench)" "host=mini"
watch >/dev/null; expect_eq "window open, end ahead: watchdog OK" "$?" "0"
run "$BIN/window.sh" extend bench --until "$((NOW - 400))" >/dev/null
out=$(watch); rc=$?
expect_eq "window end 400 s past, no extend or close since: WINDOW-OVERDUE (16)" "$rc" "16"
expect_has "WINDOW-OVERDUE names the window and its host" "$out" "WINDOW-OVERDUE name=bench host=mini until=$(fixture_utc_at "$((NOW - 400))") passed"
watch --wake 1000 >/dev/null; expect_eq "WINDOW-OVERDUE waits --wake past the end (--wake 1000: OK)" "$?" "0"
expect_has "window: status says overdue" "$(run "$BIN/window.sh" status bench)" "overdue=yes"
run "$BIN/window.sh" extend bench --until +600 >/dev/null
watch >/dev/null; expect_eq "window extended past now: no WINDOW-OVERDUE" "$?" "0"
run "$BIN/window.sh" close bench >/dev/null
out=$(run "$BIN/window.sh" status bench); rc=$?
expect_eq "window closed → status CLOSED, exit 1" "$rc:$out" "1:CLOSED name=bench"
run "$BIN/window.sh" close bench >/dev/null 2>&1; expect_eq "window: closing a closed window exits 1" "$?" "1"
run "$BIN/window.sh" extend bench --until +60 >/dev/null 2>&1; expect_eq "window: extending a closed window exits 1" "$?" "1"
run "$BIN/window.sh" open bench >/dev/null 2>&1; expect_eq "window: open without --until is usage (exit 2)" "$?" "2"
run "$BIN/window.sh" open bench --until tomorrow >/dev/null 2>&1; expect_eq "window: an unreadable --until is usage (exit 2)" "$?" "2"
expect_eq "window: the closed window wrote nothing more" "$(grep -c '"kind":"window\.' "$EV")" "5"
run "$BIN/event.sh" window.open window.name=x >/dev/null 2>&1; expect_eq "event.sh: window.open without window.until is refused" "$?" "2"
run "$BIN/event.sh" executor.waiting waiting.window=bench >/dev/null; expect_eq "event.sh: executor.waiting with waiting.window alone is accepted" "$?" "0"
# a window never opened would read as already closed and wake the manager: refused at record time
n0=$(grep -c . "$EV")
out=$(run "$BIN/event.sh" executor.waiting waiting.window=bnech 2>&1); rc=$?
expect_eq "event.sh: executor.waiting on a window never opened is refused (2)" "$rc" "2"
expect_has "…the refusal names the window and says to open it first" "$out" "waiting.window=bnech: no window.open of 'bnech' in any lane's events log; a wait on a window never opened would be satisfied at once. Open it first (window.sh open bnech --until"
expect_eq "…nothing appended" "$(grep -c . "$EV")" "$n0"
out=$(run "$BIN/event.sh" executor.waiting workers=list:w5 waiting.window=bnech 2>&1); rc=$?
expect_eq "event.sh: the same with workers named too is refused (2)" "$rc" "2"

# ── CLOSE-OVERDUE: the close has a limit (ROTATION_CLOSE_LIMIT_SEC, default 10800) from its latest close.plan ──
printf 'ROTATION_CONF_KERNEL=2\nROTATION_CLOSE_LIMIT_SEC=3600\n' > "$TMP/close-hour.conf"
ROT_SAVED=$(cat "$ROT")
export ROTATION_NOW="$NOW"
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 9000))" "$C0" > "$ROT"
close_round() {
  reset
  ev 9500 rotation.end '"trigger":"self"'
  ev 8000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
}
close_round
ev 8700 close.plan '"plan":{"rid":"r-test"}'
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":0}'
watch >/dev/null; expect_eq "a close open for 145 min is within the default" "$?" "0"
close_round
ev 10900 close.plan '"plan":{"rid":"r-test"}'
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":0}'
watch >/dev/null; expect_eq "…one open for over 180 min is not" "$?" "18"
CONF="$TMP/close-hour.conf"
close_round
ev 1000 close.plan '"plan":{"rid":"r-test"}'
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":0}'
watch >/dev/null; expect_eq "close.plan 1000 s ago: no CLOSE-OVERDUE" "$?" "0"
close_round
ev 4000 close.plan '"plan":{"rid":"r-test"}'
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":2}'
out=$(watch); rc=$?
expect_eq "close.plan 4000 s ago, round not ended: CLOSE-OVERDUE (18)" "$rc" "18"
expect_has "CLOSE-OVERDUE names the round, its age and the last result" "$out" "CLOSE-OVERDUE rid=r-test close.plan at $(fixture_utc_at "$((NOW - 4000))"), open 66 min (limit 60 min), report 1, last close.result red=1 amber=2"
expect_not "CLOSE-OVERDUE prints one line" "$out" '"openSec"'
expect_has "CLOSE-OVERDUE is recorded as close.overdue" "$(grep '"close.overdue"' "$EV")" '"close":{"rid":"r-test","openSec":4000,"limitSec":3600,"report":1}'
watch >/dev/null; expect_eq "reported once: the next pass is OK until another limit passes" "$?" "0"
close_round
ev 4000 close.plan '"plan":{"rid":"r-old"}'
ev 100 close.result '"result":{"rid":"r-old","red":0,"amber":0}'
watch >/dev/null; expect_eq "a close.plan of another round: no CLOSE-OVERDUE" "$?" "0"
close_round
ev 4000 close.plan '"plan":{"rid":"r-test"}'
ev 100 agent.start "$(agent w-x worker '"id":"ag-wx"')"
printf 'ROTATION_CONF_KERNEL=2\nROTATION_CLOSE_LIMIT_SEC=0\n' > "$TMP/close-off.conf"
CONF="$TMP/close-off.conf" watch >/dev/null; rc=$?
expect_eq "ROTATION_CLOSE_LIMIT_SEC=0: never CLOSE-OVERDUE" "$rc" "0"
printf 'ROTATION_CONF_KERNEL=2\nROTATION_CLOSE_LIMIT_SEC=5000\n' > "$TMP/close-long.conf"
CONF="$TMP/close-long.conf" watch >/dev/null; rc=$?
expect_eq "ROTATION_CLOSE_LIMIT_SEC=5000: 4000 s is within it" "$rc" "0"
# the trigger refused the close and the round landed another batch: a gate past the planned head voids that close
# until the round plans it again, and the clock runs from the latest close.plan
CP=$(g rev-parse --short HEAD~1); CN=$(g rev-parse --short HEAD)
close_round
ev 5000 close.plan "\"head\":\"$CP\",\"plan\":{\"rid\":\"r-test\"}"
ev 4900 trigger.result '"trig":{"result":"fail","failed":["TRIG-1"]}'
ev 4000 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"$CN\",\"log\":\"$TMP/batch-gate.log\"}"
ev 100 close.result '"result":{"rid":"r-test","red":0,"amber":0}'
watch >/dev/null; expect_eq "a gate past the planned head after close.plan: no CLOSE-OVERDUE though the plan is 5000 s old" "$?" "0"
ev 3900 gate.end "\"gate\":{\"sha\":\"$CN\",\"pass\":1,\"fail\":0,\"skip\":0,\"log\":\"$TMP/batch-gate.log\"}"
ev 3900 remote.end "\"remote\":{\"log\":\"$TMP/batch-gate.log\",\"status\":\"ok\"}"
ev 50 executor.note '"note":{"text":"the batch gated, closing again"}'
watch >/dev/null; expect_eq "…and after that gate's end: still none until the next close.plan" "$?" "0"
ev 3800 close.plan "\"head\":\"$CN\",\"plan\":{\"rid\":\"r-test\"}"
out=$(watch); rc=$?
expect_eq "the close planned again past the limit: CLOSE-OVERDUE (18)" "$rc" "18"
expect_has "…counted from the latest close.plan" "$out" "CLOSE-OVERDUE rid=r-test close.plan at $(fixture_utc_at "$((NOW - 3800))"), open 63 min (limit 60 min), report 1,"
close_round
ev 5000 close.plan "\"head\":\"$CP\",\"plan\":{\"rid\":\"r-test\"}"
ev 1000 close.plan "\"head\":\"$CP\",\"plan\":{\"rid\":\"r-test\"}"
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":0}'
watch >/dev/null; expect_eq "a close planned again 1000 s ago after one 5000 s ago: no CLOSE-OVERDUE" "$?" "0"
close_round
ev 4000 close.plan "\"head\":\"$CN\",\"plan\":{\"rid\":\"r-test\"}"
ev 3000 remote.start "\"remote\":{\"kind\":\"gate\",\"sha\":\"$CP\",\"log\":\"$TMP/bisect-gate.log\"}"
ev 100 close.result '"result":{"rid":"r-test","red":1,"amber":0}'
watch >/dev/null; expect_eq "a gate of an earlier commit after close.plan (a bisect) does not stop the clock: CLOSE-OVERDUE" "$?" "18"
unset CONF
printf '%s\n' "$ROT_SAVED" > "$ROT"
unset ROTATION_NOW

# executor.waiting waiting.window=<name>: no WAKE and no dead? worker while the window is open
win_wait() {  # win_wait <window open|closed seconds ago, or "open">
  # the page prints a transcript's age in whole minutes against the real clock; this far into the suite
  # NOW can be more than a minute old, so take it afresh for the events and transcripts of this case
  NOW=$(date +%s)
  win_round
  ev 2900 agent.start "$(agent w5 worker '"id":"ag-w5"')"
  ev 2800 window.open "\"window\":{\"name\":\"bench\",\"host\":\"mini\",\"until\":$((NOW + 3600)),\"untilAt\":\"x\"}"
  ev 2700 executor.waiting '"waiting":{"window":"bench"}'
  ev 400 remote.end "\"remote\":{\"kind\":\"close.plat-test\",\"sha\":\"abc\",\"log\":\"$TMP/plat.log\",\"status\":\"ok\"}"
}
win_wait
tr_file "$TMP/cfg-b" sess-A ag-w5 1500
out=$(watch); rc=$?
expect_eq "executor.waiting window=bench, window open: remote.end 400 s ago is no WAKE, the silent worker no dead?" "$rc" "0"
expect_not "no WAKE line while the window is open" "$out" "WAKE"
out=$(run "$BIN/recover.sh" --no-probe)
expect_has "recover: the silent worker waits with the window" "$out" "waiting w5: its transcript has not been written for 25 min, and the executor waits for window bench, still open"
expect_not "recover: no dead? line for it" "$out" "dead? w5"
expect_has "recover: the waiting names the window" "$out" "for window bench (open) · still waiting=yes · satisfied=no"
expect_has "recover: the open windows are listed" "$out" "OPEN name=bench host=mini"
expect_eq "recover --json: the worker's state is waiting" "$(run "$BIN/recover.sh" --json --no-probe | python3 -c 'import json,sys; w=json.load(sys.stdin)["workers"][0]["transcript"]; print(w["state"], w["window"])')" "waiting bench"
watch --stale 1000 >/dev/null; expect_eq "an open window the executor waits on is a sign of life until its end: no STALE" "$?" "0"
rm -rf "$TMP/cfg-b"
# closed: the close satisfies the waiting, and the --wake clock runs from it
win_wait
ev 100 window.close '"window":{"name":"bench"}'
out=$(watch); rc=$?
expect_eq "window closed 100 s ago (< --wake 300): no WAKE yet" "$rc" "0"
win_wait
ev 350 window.close '"window":{"name":"bench"}'
out=$(watch); rc=$?
expect_eq "window closed 350 s ago and the executor silent: WAKE" "$rc" "10"
expect_has "that WAKE is the waiting's" "$out" "WAKE window=bench is done"
expect_has "recover: the waiting is satisfied" "$(run "$BIN/recover.sh" --no-probe)" "for window bench (closed) · still waiting=yes · satisfied=yes"
# the executor records its waiting and then ends its reply: the hook's agent.stop for the executor
# itself does not answer the waiting, with workers or without
for spec in '"workers":["w5"],"waiting":{"window":"bench"}' '"waiting":{"window":"bench"}'; do
  win_round
  ev 2900 agent.start "$(agent w5 worker '"id":"ag-w5"')"
  ev 2800 window.open "\"window\":{\"name\":\"bench\",\"host\":\"mini\",\"until\":$((NOW + 3600)),\"untilAt\":\"x\"}"
  ev 2700 executor.waiting "$spec"
  ev 2695 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
  out=$(watch); rc=$?
  expect_eq "waiting {$spec}, then the executor's own agent.stop, window open: no WAKE" "$rc" "0"
  expect_has "recover: that waiting is still in force" "$(run "$BIN/recover.sh" --no-probe)" "still waiting=yes · satisfied=no"
done
# another lane's window: read for the waiting, never reported overdue here
win_round
mkdir -p "$REPO/.claude/rotation-state"
printf '.claude/\n' >> "$REPO/.git/info/exclude"
printf '{"at":"x","ts":%s,"kind":"window.open","rotationId":"r-1","head":"x","window":{"name":"bench","host":"mini","until":%s}}\n' \
  "$((NOW - 2000))" "$((NOW - 900))" > "$REPO/.claude/rotation-state/events.jsonl"
ev 1500 executor.waiting '"waiting":{"window":"bench"}'
out=$(watch); rc=$?
expect_eq "a window opened in the first lane's log holds this lane's waiting; overdue there is not this lane's" "$rc" "0"
expect_has "status reads every lane's log" "$(run "$BIN/window.sh" status bench)" "OPEN name=bench host=mini"
expect_eq "event.sh: a wait on a window opened only in another lane's log is accepted" \
  "$(run "$BIN/event.sh" executor.waiting waiting.window=bench >/dev/null 2>&1; echo $?)" "0"
rm -rf "$REPO/.claude"

# a relative remote.log of a local job is read from the project root, whatever directory the watchdog runs in
win_round
mkdir -p "$REPO/.claude"
printf '# inbox\n' > "$REPO/.claude/inbox.md"
ev 1000 executor.waiting '"remote":{"log":".claude/inbox.md","marker":"bench window .* closed"}'
out=$(cd "$TMP" && watch); rc=$?
expect_eq "relative remote.log, marker not there yet: no WAKE (run from another directory)" "$rc" "0"
printf 'bench window r9 closed\n' >> "$REPO/.claude/inbox.md"
out=$(cd "$TMP" && watch); rc=$?
expect_eq "relative remote.log, the marker appears: WAKE from another directory" "$rc" "10"
expect_has "that WAKE names the waited-on log" "$out" "WAKE remote=.claude/inbox.md is done"
expect_has "recover from another directory: satisfied" "$(cd "$TMP" && run "$BIN/recover.sh")" "satisfied=yes"
rm -rf "$REPO/.claude"

# a remote.end whose rc is a timeout (75, 124) is not recorded as ok
reset
err=$(run "$BIN/event.sh" remote.end remote.log=/x/a.log remote.status=ok remote.rc=int:75 2>&1 >/dev/null)
expect_has "remote.end rc=75 status=ok: recorded as timeout" "$(tail -1 "$EV")" '"status":"timeout"'
expect_has "… and stderr says so" "$err" "remote.rc=75 is a timeout, not ok"
run "$BIN/event.sh" remote.end remote.log=/x/b.log remote.status=ok remote.rc=124 >/dev/null 2>&1
expect_has "remote.end rc=124 (a string) status=ok: timeout" "$(tail -1 "$EV")" '"status":"timeout"'
run "$BIN/event.sh" remote.end remote.log=/x/c.log remote.status=ok remote.rc=int:0 >/dev/null 2>&1
expect_has "remote.end rc=0 status=ok stays ok" "$(tail -1 "$EV")" '"status":"ok"'
run "$BIN/event.sh" remote.end remote.log=/x/d.log remote.status=fail remote.rc=int:75 >/dev/null 2>&1
expect_has "remote.end rc=75 status=fail stays fail" "$(tail -1 "$EV")" '"status":"fail"'

# an executor that ended right after a blocked trigger is resumable, not a respawn
blocked_round() {  # blocked_round <trigger result> <agent.end seconds ago>
  reset
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-77"'),\"managerSession\":\"sess-A\""
  ev 1000 trigger.result "\"trig\":{\"result\":\"$1\",\"failed\":[\"TRIG-1\"],\"observed\":[]}"
  ev "$2" agent.end "$(agent rotation-1 rotation '"id":"ag-77","status":"ok"')"
}
blocked_round FAIL 900
out=$(run "$BIN/recover.sh" --no-probe)
expect_eq "agent.end 100 s after a blocked trigger: RESUME, not RESPAWN" "$(printf '%s\n' "$out" | tail -1)" "RESUME ag-77"
expect_has "the page says why" "$out" "resumable: executor ended right after a blocked trigger; re-register with agent_log.sh start · rotation-1(ag-77)"
blocked_round FAIL 300
expect_not "agent.end 700 s after the block (> 10 min): not resumable" "$(action)" "RESUME"
blocked_round PASS 900
expect_not "after a trigger that passed: not resumable" "$(action)" "RESUME"
SESSION=sess-B
blocked_round FAIL 900
expect_not "resumable only from the session that registered it" "$(action)" "RESUME"
SESSION=sess-A

# ── the executor's reply ended and nothing of the round is running: WAKE (executor stopped) ──
# (--stale 100000 where a case expects no WAKE: its events are old enough for a STALE)
# the executor is a subagent like the workers: its transcript is <cfg>/projects/<p>/<managerSession>/subagents/
# agent-<id>.jsonl. A reply that ended is a last assistant entry without a tool call; an unanswered call is a
# foreground wait. Nothing but the manager can move an executor whose reply ended while nothing it started runs.
tr_exec() {  # tr_exec <done|open|user> <seconds ago>: the executor's (ag-ex, sess-A) transcript
  local f="$TMP/cfg-b/projects/-x-repo/sess-A/subagents/agent-ag-ex.jsonl"
  mkdir -p "$(dirname "$f")"
  case "$1" in
    done) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
            '{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"waiting for your answer"}]}}' \
            '{"type":"attachment"}' > "$f" ;;
    open) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
            '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"Monitor","input":{}}]}}' > "$f" ;;
    user) printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"Bash","input":{}}]}}' \
            '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","content":"x"}]}}' > "$f" ;;
  esac
  set_fixture_mtime "$f" "$((NOW - $2))"
}
stop_round() {
  rm -rf "$TMP/cfg-b"
  reset
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
}
stop_round
ev 2000 close.result '"result":{"red":0}'
tr_exec done 400
out=$(watch); expect_eq "stopped: reply ended 400 s ago, nothing running → WAKE" "$?" "10"
expect_has "stopped: the line says why" "$out" "WAKE executor stopped: its transcript ends on a finished reply"
watch --stale 100000 --stopped 500 >/dev/null; expect_eq "stopped: --stopped 500 holds the WAKE" "$?" "0"
watch --stale 100000 --wake 500 >/dev/null; expect_eq "stopped: --stopped defaults to --wake" "$?" "0"
tr_exec done 100
watch --stale 100000 >/dev/null; expect_eq "stopped: reply ended 100 s ago → no WAKE yet" "$?" "0"
tr_exec open 400
watch --stale 100000 >/dev/null; expect_eq "stopped: an unanswered tool call is a foreground wait, no WAKE" "$?" "0"
tr_exec open 3700
watch >/dev/null; expect_eq "stopped: an unanswered call silent ≥ 3 × ROTATION_WORKER_STALE counts as stopped" "$?" "10"
tr_exec user 400
watch >/dev/null; expect_eq "stopped: a reply cut off after a tool result (session gone) is a stop" "$?" "10"
# an event after the reply restarts the clock
tr_exec done 400
ev 100 process.end '"process":{"pid":1}'
watch >/dev/null; expect_eq "stopped: an event 100 s ago restarts the clock" "$?" "0"
watch --stopped 50 >/dev/null; expect_eq "stopped: … and --stopped 50 after it is a WAKE" "$?" "10"
# a running worker that writes is what the executor waits on
stop_round
ev 2900 agent.start "$(agent w1 worker '"id":"ag-w1"')"
tr_exec done 400
tr_file "$TMP/cfg-b" sess-A ag-w1 30
watch >/dev/null; expect_eq "stopped: a running worker wrote 30 s ago → no WAKE" "$?" "0"
tr_file_open "$TMP/cfg-b" sess-A ag-w1 400
watch >/dev/null; expect_eq "stopped: a running worker in an unanswered call → no WAKE" "$?" "0"
tr_file "$TMP/cfg-b" sess-A ag-w1 400
out=$(watch); expect_eq "stopped: the running worker's reply ended too, 400 s ago → WAKE" "$?" "10"
expect_has "stopped: that is the stop rule" "$out" "WAKE executor stopped"
# the SubagentStop hook records agent.end at every stop of a worker; a worker writing again after it is at work
stop_round
ev 2900 agent.start "$(agent w1 worker '"id":"ag-w1"')"
ev 2850 executor.waiting '"workers":["w1"]'
ev 2800 remote.start "\"remote\":{\"kind\":\"close.x\",\"log\":\"$TMP/cx.log\",\"marker\":\"DONE\"}"
ev 2790 remote.end "\"remote\":{\"kind\":\"close.x\",\"log\":\"$TMP/cx.log\",\"status\":\"ok\"}"
ev 2780 process.end '"process":{"pid":1}'
ev 2770 close.result '"result":{"red":0}'
ev 2700 agent.end "$(agent w1 worker '"id":"ag-w1","status":"ok"'),\"hook\":{\"event\":\"SubagentStop\"}"
tr_exec done 2690
tr_file "$TMP/cfg-b" sess-A ag-w1 100
watch --stale 100000 >/dev/null; expect_eq "event A shape: the hook-ended worker wrote 100 s ago → no WAKE" "$?" "0"
tr_file "$TMP/cfg-b" sess-A ag-w1 400
out=$(watch); expect_eq "event A shape: it stopped writing 400 s ago → WAKE" "$?" "10"
expect_has "event A shape: the stop rule, not the executor.waiting one" "$out" "WAKE executor stopped"
tr_file "$TMP/cfg-b" sess-A ag-w1 2698
watch >/dev/null; expect_eq "event A shape: a write within 5 s of the hook end is no new work → WAKE" "$?" "10"
# event B shape: no executor.waiting this round, the last remote.end followed by preflight.end and the manager's
# own process.start; the executor's reply ended
reset
rm -rf "$TMP/cfg-b"
ev 5000 executor.waiting '"workers":["old-w"]'
ev 4900 agent.end "$(agent old-w worker '"status":"ok"')"
ev 3500 rotation.end '"trigger":"self"'
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 2000 remote.end "\"remote\":{\"kind\":\"preflight\",\"log\":\"$TMP/pf.log\",\"status\":\"ok\"}"
ev 1990 preflight.end '"preflight":{"result":"pass"}'
ev 1700 process.start '"process":{"pid":1,"what":"watchdog"}'
tr_exec done 1600
out=$(watch --wake 1500); expect_eq "event B shape: reply ended 1600 s ago, only the manager's event since → WAKE" "$?" "10"
expect_has "event B shape: the stop rule" "$out" "WAKE executor stopped"
# remote jobs of the round: a live local launcher is a background task that will answer the executor
stop_round
tr_exec done 400
ev 500 remote.start "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/g2.log\",\"marker\":\"DONE\",\"launcher\":$$}"
watch >/dev/null; expect_eq "stopped: an open remote job with a live launcher → no WAKE" "$?" "0"
sleep 0 & gone=$!; wait "$gone"
stop_round
tr_exec done 400
ev 500 remote.start "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/g2.log\",\"marker\":\"DONE\",\"launcher\":$gone}"
watch >/dev/null; expect_eq "stopped: an open remote job whose launcher is gone → WAKE" "$?" "10"
# a registered local shell (a bounded CI poll) is what the executor waits on while its waiting is not seen to hold:
# smix 2026-12-08, executor.waiting on a GitHub CI run, process.start of the poller, then the executor's agent.stop
sleep 600 & poller=$!
proc_round() {  # proc_round <pid> <registration seconds ago>
  stop_round
  ev 500 executor.waiting "\"remote\":{\"log\":\"$TMP/ci-wait.log\",\"marker\":\"^CI-WAIT\"}"
  ev "$2" process.start "\"process\":{\"pid\":$1,\"what\":\"ci-wait\"}"
  ev 400 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
}
proc_round "$poller" "$((NOW - $(date +%s)))"
out=$(watch --stale 100000); expect_eq "stopped: a live registered poller while the waiting is unmet → no WAKE" "$?" "0"
ev 300 process.end "\"process\":{\"pid\":$poller}"
watch >/dev/null; expect_eq "stopped: the poller registered as ended → WAKE" "$?" "10"
proc_round "$poller" 3000
watch >/dev/null; expect_eq "stopped: a live pid that started after its registration (reused) → WAKE" "$?" "10"
kill "$poller"; wait "$poller" 2>/dev/null
proc_round "$poller" "$((NOW - $(date +%s)))"
out=$(watch); expect_eq "stopped: the registered poller is dead → WAKE" "$?" "10"
expect_has "stopped: dead poller, the stop rule" "$out" "WAKE executor stopped: agent.stop"
# only an event of the current wait ends it. smix 2026-12-08 11:29–11:34 UTC, in this order: the pair job and a
# gate start, the executor waits on the gate, the gate ends, a second gate starts, the executor waits on the pair
# log and a research agent, then the second gate (started before that declaration) ends
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 2000 process.start '"process":{"pid":38799,"what":"c9-pair-f425ad0f7"}'
ev 1998 process.start '"process":{"pid":39107,"what":"gate-f425ad0f7"}'
ev 1998 remote.start "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/gate-f4.log\",\"marker\":\"pass\"}"
ev 1968 executor.waiting "\"remote\":{\"log\":\"$TMP/gate-f4.log\",\"marker\":\"tests passed\"}"
ev 1940 remote.start "\"remote\":{\"kind\":\"c9.pair\",\"log\":\"$TMP/pair-f4.log\",\"marker\":\"^PAIR-EXIT rc=\"}"
ev 1881 gate.end '"gate":{"pass":1,"fail":1}'
ev 1881 remote.end "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/gate-f4.log\",\"status\":\"fail\",\"rc\":1}"
ev 1881 process.end '"process":{"pid":39107,"what":"gate-f425ad0f7"}'
ev 1852 preflight.end '"preflight":{"result":"pass"}'
ev 1837 process.start '"process":{"pid":51591,"what":"gate-9b8f9b152"}'
ev 1836 remote.start "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/gate-9b.log\",\"marker\":\"pass\"}"
ev 1810 agent.start "$(agent r-c9-backfill research '"id":"ag-rb"')"
ev 1810 executor.waiting "\"remote\":{\"log\":\"$TMP/pair-f4.log\",\"marker\":\"^PAIR-EXIT rc=\"},\"workers\":[\"r-c9-backfill\"]"
ev 1800 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
ev 1696 gate.end '"gate":{"pass":1,"fail":0}'
ev 1696 remote.end "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/gate-9b.log\",\"status\":\"ok\",\"rc\":0}"
ev 1695 process.end '"process":{"pid":51591,"what":"gate-9b8f9b152"}'
expect_has "smix order: an older gate's process.end after the declaration leaves it in force" \
  "$(run "$BIN/recover.sh" --no-probe)" "still waiting=yes"
# a shell started after the declaration is the wait's own: its start leaves the waiting in force, its end ends it
ev 1600 executor.waiting '"remote":{"log":"github:ci 94e230fd4","marker":"^CI-WAIT"}'
ev 1590 process.start '"process":{"pid":19121,"what":"ci-wait-run"}'
expect_has "the wait's own poller starting leaves it in force" "$(run "$BIN/recover.sh" --no-probe)" "still waiting=yes"
ev 1500 process.end '"process":{"pid":19121,"what":"ci-wait-run"}'
expect_has "the wait's own poller ending ends it" "$(run "$BIN/recover.sh" --no-probe)" "still waiting=no"
# without a transcript: the hook's agent.stop is the end of the reply; with neither, the older rules alone
stop_round
ev 400 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
out=$(watch); expect_eq "no transcript, agent.stop 400 s ago → WAKE" "$?" "10"
expect_has "the line names agent.stop" "$out" "WAKE executor stopped: agent.stop"
stop_round
ev 400 close.result '"result":{"red":0}'
out=$(watch); expect_eq "no transcript and no agent.stop: no stop WAKE" "$?" "0"
expect_has "the OK line says the reply is unseen" "$out" "executor_reply=unseen(id ag-ex)"
# waiting.manager: the executor ended its reply to wait for the manager's answer
stop_round
ev 400 executor.waiting '"waiting":{"manager":true}'
out=$(watch); expect_eq "waiting.manager 400 s ago, nothing since → WAKE" "$?" "10"
expect_has "waiting.manager: the line asks for the answer" "$out" "WAKE the executor is waiting for the manager's answer"
ev 100 manager.resume '"managerSession":"sess-A","manager":{"agent":{"id":"ag-ex"},"reason":"answered"}'
watch >/dev/null; expect_eq "waiting.manager: a manager.resume after it ends it" "$?" "0"
# agent_log.sh: an executor's name is not its id
out=$(run env ROTATION_AGENT_ID=rot-z "$BIN/agent_log.sh" start rot-z rotation m "task" 2>&1); rc=$?
expect_eq "agent_log: ROTATION_AGENT_ID equal to the executor's name is refused" "$rc" "2"
expect_has "agent_log: and says why" "$out" "not the id the Agent call returned"
rm -rf "$TMP/cfg-b"


# ── a worker paused on its own background task: the page prints it ──────
reset
ev 3500 rotation.end '"trigger":"self"'
ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
ev 2000 agent.start "$(agent w-p worker '"id":"ag-wp"')"
ev 1500 agent.stop "$(agent w-p worker '"id":"ag-wp","paused":["bg1"]')"
tr_file "$TMP/cfg-b" sess-A ag-wp 1500
out=$(run "$BIN/recover.sh" --no-probe 2>&1); rc=$?
expect_eq "paused worker: recover.sh prints its page" "$rc" "0"
expect_has "paused worker: the page names the task it waits on" "$out" "it paused to wait on its own background task(s) bg1"
expect_not "paused worker: no traceback" "$out" "Traceback"


echo
echo "recover_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
