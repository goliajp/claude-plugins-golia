#!/usr/bin/env bash
#
# rotation kernel — what keeps the watchdog from waking the manager while something of the round still runs, and the
# records around it, against a throwaway repository with hand-written events and transcripts:
#
#   paused    a registered worker that ends its reply while a shell it started itself runs: the SubagentStop hook
#             records agent.stop paused=[task], not agent.end; the watchdog does not say its wait is done, and its
#             silent transcript is a wait, not dead?; a later stop with no task of its own left is the agent.end
#   remote    the executor's reply ended while its last executor.waiting names a remote marker not seen yet, or one
#             that cannot be checked here: no `WAKE executor stopped`; the marker in the log: the waiting WAKE
#   unseen    a worker registered as running whose transcript is under another session is found by its id; one with
#             no transcript anywhere holds the stop WAKE for 3 × ROTATION_WORKER_STALE after its start, then the
#             WAKE says the state cannot be seen; a worker whose transcript stopped is still `dead?`
#   dispatch  an allowed dispatch no check answers yet (a foreground agent, registered only when its call returns)
#             holds the stop WAKE while the executor's reply is seen only through the hook; once checked it does not
#   agent_log a worker, reviewer or research agent without ROTATION_AGENT_ID is warned about
#   deviation in enforce mode DEVIATION reports the round's deviations not reported yet, also those from before the
#             watchdog started, once: the watchdog records deviation.reported
#   unverified an allowed dispatch with no check whose caller ended is listed by recover.sh, and recorded as
#             agent.unverified "no stop matched" when the round closes
#   protocol  the executor sends the manager nothing before its report but ROTATION-ASK; the manager answers only that
#
# exit: 0 every case passed · 1 otherwise

set -u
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
cat > "$TMP/grep_seen.sh" <<'EOF'
#!/bin/sh
[ -f "$1" ] || exit 1
grep -qE -- "$2" "$1"
EOF
printf '#!/bin/sh\nexit 3\n' > "$TMP/grep_unknown.sh"
chmod +x "$TMP/grep_seen.sh" "$TMP/grep_unknown.sh"

agent() { printf '"agent":{"name":"%s","role":"%s","model":"m"%s}' "$1" "$2" "${3:+,$3}"; }
CONF=/dev/null
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" CLAUDE_CODE_SESSION_ID=sess-A ROTATION_CONF="$CONF" \
    ROTATION_REMOTE_GREP_CMD="${GREP_CMD-$TMP/grep_seen.sh}" ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
watch() { run "$BIN/watchdog.sh" --once "$@"; }
# tx <agent id> <session> <seconds ago> <kind: done|bg> : a subagent transcript
tx() {
  local f="$TMP/cfg/projects/-x-repo/$2/subagents/agent-$1.jsonl"
  mkdir -p "$(dirname "$f")"
  case "$4" in
    done) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
            '{"type":"assistant","message":{"content":[{"type":"text","text":"done for now"}]}}' > "$f" ;;
    bg) printf '%s\n' '{"type":"user","message":{"content":"go"}}' \
          '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu9","name":"Bash","input":{"command":"ssh h wait","run_in_background":true}}]}}' \
          '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu9","content":"Command running in background with ID: bx1. Output is being written to: /tmp/x"}]}}' \
          '{"type":"assistant","message":{"content":[{"type":"text","text":"waiting for the notification"}]}}' > "$f" ;;
  esac
  set_fixture_mtime "$f" "$((NOW - $3))"
}
fresh() {  # an executor (ag-ex, sess-A) whose reply ended 400 s ago
  rm -rf "${TMP:?}/cfg" "${TMP:?}/state"
  : > "$EV"
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  tx ag-ex sess-A 400 done
}
hookstop() {  # hookstop <agent id> <transcript> <background_tasks json>
  printf '{"session_id":"sess-A","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"rotation:worker","agent_transcript_path":"%s","background_tasks":%s}' \
    "$1" "$2" "$3" | run bash "$BIN/subagent_stop_hook.sh"
}
lastkind() { tail -1 "$EV" | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e["kind"], (e.get("agent") or {}).get("paused"))'; }
later() { ROTATION_NOW=$((NOW + $1)); export ROTATION_NOW; }

# ── paused: a worker waiting on its own background shell ───────────────
fresh
ev 1500 agent.start "$(agent w-a worker '"id":"ag-wa"')"
ev 1490 executor.waiting '"workers":["w-a"]'
tx ag-wa sess-A 1400 bg
WA="$TMP/cfg/projects/-x-repo/sess-A/subagents/agent-ag-wa.jsonl"
hookstop ag-wa "$WA" '[{"id":"ag-wa","type":"subagent","status":"running"},{"id":"bx1","type":"shell","status":"running"},{"id":"bz9","type":"shell","status":"running"}]'
expect_eq "paused: agent.stop naming its own running task, not agent.end" "$(lastkind)" "agent.stop ['bx1']"
later 400
out=$(watch --stale 100000); rc=$?
expect_eq "paused: no WAKE 400 s on (its wait is not done, its silence is a wait)" "$rc" "0"
expect_not "paused: never 'is done'" "$out" "is done"
later 2400
out=$(watch --stale 100000); rc=$?
expect_has "paused: silent ≥ 3 × ROTATION_WORKER_STALE it is a WAKE" "$rc $out" "10 WAKE silent worker(s) w-a"
expect_has "…that says it paused on its task" "$out" "paused to wait on its own background task(s) bx1"
unset ROTATION_NOW
hookstop ag-wa "$WA" '[{"id":"ag-wa","type":"subagent","status":"running"},{"id":"bx1","type":"shell","status":"completed"}]'
expect_eq "paused: the stop after its task finished is the agent.end" "$(lastkind)" "agent.end None"
fresh
ev 1500 agent.start "$(agent w-b worker '"id":"ag-wb"')"
tx ag-wb sess-A 100 done
hookstop ag-wb "$TMP/cfg/projects/-x-repo/sess-A/subagents/agent-ag-wb.jsonl" '[{"id":"bq7","type":"shell","status":"running"}]'
expect_eq "a running shell the worker did not start (the session's own): agent.end" "$(lastkind)" "agent.end None"

# ── remote: the executor waits on a marker not seen yet ────────────────
fresh
ev 500 executor.waiting "\"remote\":{\"log\":\"$TMP/job.log\",\"marker\":\"^DONE\",\"host\":\"h1\"}"
out=$(watch --stale 100000); rc=$?
expect_has "remote marker looked for and not there: the stop WAKE as before" "$rc $out" "10 WAKE executor stopped"
GREP_CMD="$TMP/grep_unknown.sh"
out=$(watch --stale 100000); rc=$?
expect_eq "remote marker that cannot be checked here: no WAKE executor stopped" "$rc" "0"
GREP_CMD=
out=$(watch --stale 100000); rc=$?
expect_eq "no ROTATION_REMOTE_GREP_CMD: no WAKE executor stopped" "$rc" "0"
fresh
ev 500 executor.waiting '"remote":{"log":"lx64:/root/work/x/run.log","marker":"^end-mark"}'
out=$(watch --stale 100000); rc=$?
expect_eq "a host:path log with no remote.host and no grep command: no WAKE executor stopped" "$rc" "0"
unset GREP_CMD
out=$(watch --stale 100000); rc=$?
expect_has "…with a grep command, looked for on that host: not there, the stop WAKE" "$rc $out" "10 WAKE executor stopped"
fresh
ev 500 executor.waiting "\"remote\":{\"log\":\"$TMP/job.log\",\"marker\":\"^DONE\",\"host\":\"h1\"}"
echo DONE > "$TMP/job.log"
out=$(watch --stale 100000); rc=$?
expect_has "the marker in the log: the waiting WAKE" "$rc $out" "10 WAKE remote=$TMP/job.log is done"
fresh
ev 500 executor.waiting "\"remote\":{\"log\":\"$TMP/job2.log\",\"marker\":\"^DONE\",\"host\":\"h1\"}"
ev 450 remote.end "\"remote\":{\"log\":\"$TMP/job2.log\",\"status\":\"ok\"}"
ev 420 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
out=$(watch --stale 100000); rc=$?
expect_has "a remote.end of that log after the waiting: the stop WAKE again" "$rc $out" "10 WAKE executor stopped"

# ── unseen: a worker whose transcript is not under the executor's session ──
fresh
ev 900 agent.start "$(agent w-c worker '"id":"ag-wc"')"
tx ag-wc sess-OTHER 60 done
out=$(watch --stale 100000); rc=$?
expect_eq "transcript under another session: found by its id, alive, no WAKE" "$rc" "0"
fresh
ev 600 agent.start "$(agent w-d worker '"id":"ag-wd"')"
out=$(watch --stale 100000); rc=$?
expect_eq "no transcript anywhere, registered 600 s ago: no WAKE" "$rc" "0"
fresh
ev 3200 agent.start "$(agent w-e worker '"id":"ag-we"')"
printf 'ROTATION_WORKER_STALE=1000\n' > "$TMP/stale.conf"
out=$(CONF="$TMP/stale.conf" watch --stale 100000); rc=$?
expect_has "no transcript for ≥ 3 × ROTATION_WORKER_STALE: WAKE" "$rc $out" "10 WAKE executor stopped"
expect_has "…saying running and stopped cannot be told apart" "$out" "with no transcript to tell running from stopped: w-e(no transcript found)"
fresh
ev 1800 agent.start "$(agent w-f worker '"id":"ag-wf"')"
tx ag-wf sess-A 1300 done
out=$(watch --stale 100000); rc=$?
expect_has "a transcript that stopped 1300 s ago: dead?" "$rc $out" "10 WAKE dead? worker(s) w-f(ag-wf,13"

# ── dispatch: a foreground agent not registered yet ─────────────────────
# the executor's reply seen only through the hook (no transcript): its open call cannot be seen either
fresh
rm -rf "${TMP:?}/cfg"
ev 400 agent.stop "$(agent rotation-1 rotation '"id":"ag-ex"')"
ev 300 agent.dispatch '"dispatch":{"id":"tu-f","toolUseId":"tu-f","decision":"allow","subagentType":"rotation:worker","type":"worker","role":"worker","background":false,"caller":{"agentId":"ag-ex"}}'
out=$(watch --stale 100000); rc=$?
expect_eq "an allowed dispatch with no check yet and no agent.start: no WAKE" "$rc" "0"
ev 200 agent.verified '"check":{"dispatch":"tu-f","agentId":"ag-ff"}'
out=$(watch --stale 100000); rc=$?
expect_has "once checked: the stop WAKE" "$rc $out" "10 WAKE executor stopped"

# ── agent_log: a worker needs its id ────────────────────────────────────
# warned, not refused, while executors started on the text before 2.5.0 still register before the call
for role in worker reviewer research; do
  out=$(run bash "$BIN/agent_log.sh" start x-$role $role m "t" 2>&1); rc=$?
  expect_has "agent_log start $role without ROTATION_AGENT_ID: recorded with a warning" "$rc $out" "0 agent_log.sh: warning: $role x-$role registered without ROTATION_AGENT_ID"
done
out=$(ROTATION_AGENT_ID=x-worker run bash "$BIN/agent_log.sh" start x-worker worker m "t" 2>&1); rc=$?
expect_eq "agent_log start worker with its name as the id: refused" "$rc" "2"
out=$(ROTATION_AGENT_ID=ag-1 run bash "$BIN/agent_log.sh" start x-worker worker m "t" 2>&1); rc=$?
expect_eq "agent_log start worker with an id: recorded" "$rc" "0"
out=$(run bash "$BIN/agent_log.sh" start seg manager m "t" 2>&1); rc=$?
expect_eq "a manager segment needs no id" "$rc" "0"
out=$(run bash "$BIN/agent_log.sh" end x-worker 2>&1); rc=$?
expect_eq "an end needs no id" "$rc" "0"
# the type as the Agent call names it, rotation:<type>, in the variable or in place of the role
started() { python3 -c 'import json,sys; a=[e["agent"] for e in map(json.loads, open(sys.argv[1])) if "agent" in e][-1]; print(a["name"], a["role"], a.get("type"))' "$EV"; }
for t in reviewer:reviewer worker:worker worker-mech:worker research:research; do
  out=$(ROTATION_AGENT_ID=ag-2 ROTATION_AGENT_TYPE=rotation:${t%:*} run bash "$BIN/agent_log.sh" start x-typed "${t#*:}" m "t" 2>&1); rc=$?
  expect_eq "agent_log start with ROTATION_AGENT_TYPE=rotation:${t%:*}" "$rc $(started)" "0 x-typed ${t#*:} ${t%:*}"
  out=$(ROTATION_AGENT_ID=ag-3 run bash "$BIN/agent_log.sh" start x-named "rotation:${t%:*}" m "t" 2>&1); rc=$?
  expect_eq "agent_log start … rotation:${t%:*}" "$rc $(started)" "0 x-named ${t#*:} ${t%:*}"
  out=$(run bash "$BIN/agent_log.sh" end x-named "rotation:${t%:*}" m 2>&1); rc=$?
  expect_eq "agent_log end … rotation:${t%:*}" "$rc $(started)" "0 x-named ${t#*:} None"
done
for call in start end; do
  out=$(ROTATION_AGENT_ID=ag-4 run bash "$BIN/agent_log.sh" $call x-odd rotation:nope m "t" 2>&1); rc=$?
  expect_eq "agent_log $call … rotation:nope: refused" "$rc" "2"
done

# ── deviation: reported once, from the round's start ────────────────────
fresh
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$TMP/enforce.conf"
CONF="$TMP/enforce.conf"
dev() { ev "$1" agent.deviation "\"check\":{\"dispatch\":\"$2\",\"agentId\":\"$3\",\"subagentType\":\"rotation:worker\",\"diff\":[\"model\"],\"expected\":{\"model\":\"x\",\"effort\":\"medium\"},\"actual\":{\"model\":\"y\",\"effort\":\"medium\"}}"; }
dev 300 d1 a1
dev 200 d2 a2
out=$(ROTATION_EVENTS_LOG="$EV" ROTATION_ROTATIONS_LOG="$ROT" ROTATION_DISPATCH_MODE=enforce run python3 "$BIN/recover_lib.py" watch --stale 100000 --wake 300 --dirty 600 --floor "$NOW"); rc=$?
expect_has "deviations from before the watchdog started are reported" "$rc $out" "17 DEVIATION n=2 last=a2"
out=$(watch --stale 100000); rc=$?
expect_has "watchdog --once: DEVIATION" "$rc $out" "17 DEVIATION n=2"
expect_eq "…and records them as reported" "$(tail -1 "$EV" | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e["kind"], e["reported"]["dispatches"])')" "deviation.reported ['d1', 'd2']"
out=$(watch --stale 100000); rc=$?
expect_eq "the next watchdog does not repeat them" "$rc" "10"
expect_has "…and reaches the WAKE behind them" "$out" "WAKE executor stopped"
dev 1 d3 a3
out=$(watch --stale 100000); rc=$?
expect_has "a new deviation alone" "$rc $out" "17 DEVIATION n=1 last=a3"
CONF=/dev/null

# ── unverified: dispatched, never checked, caller ended ─────────────────
fresh
ev 900 agent.start "$(agent w-g worker '"id":"ag-wg"')"
ev 800 agent.dispatch '"dispatch":{"id":"tu-u","toolUseId":"tu-u","decision":"allow","subagentType":"rotation:research","role":"research","step":"s4","attempt":1,"caller":{"agentId":"ag-wg"}}'
ev 790 agent.dispatch '"dispatch":{"id":"tu-v","toolUseId":"tu-v","decision":"allow","subagentType":"rotation:research","role":"research","caller":{"agentId":"ag-wg"}}'
ev 780 agent.verified '"check":{"dispatch":"tu-v","agentId":"ag-v"}'
ev 770 agent.dispatch '"dispatch":{"id":"tu-w","toolUseId":"tu-w","decision":"allow","subagentType":"rotation:research","role":"research","caller":{"agentId":"ag-ex"}}'
ev 700 agent.end "$(agent w-g worker '"id":"ag-wg","status":"ok"')"
out=$(run bash "$BIN/recover.sh" --no-probe)
expect_has "recover lists the dispatch allowed, not verified, caller ended" "$out" "dispatches allowed, not verified, caller ended: 1"
expect_has "…with its step and id" "$out" "rotation:research step=s4#1 id=tu-u caller=ag-wg"
expect_not "…not the one whose caller still runs" "$out" "id=tu-w"
ev 650 agent.end "$(agent rotation-1 rotation '"id":"ag-ex","status":"ok"')"
: > "$TMP/empty.conf"
# the trigger's reaper wants a session ancestor: a shell whose command name says claude stands in for one
ln -s "$(command -v bash)" "$TMP/claude"
out=$(CONF="$TMP/empty.conf" run "$TMP/claude" "$BIN/trigger.sh" hook 2>&1); rc=$?
expect_eq "fixture: trigger.sh hook closes the round" "$rc" "0"
[ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5
expect_eq "the round's close records both as agent.unverified" \
  "$(python3 -c 'import json,sys; print([(e["check"]["dispatch"], e["check"]["reason"], e["rotationId"]) for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "agent.unverified"])' "$EV")" \
  "[('tu-u', 'no stop matched', 'r-test'), ('tu-w', 'no stop matched', 'r-test')]"

# ── protocol: no check-ins ──────────────────────────────────────────────
expect_has "executor definition: only ROTATION-ASK before the report" "$(cat "$KDIR/agents/executor.md")" "ROTATION-ASK"
expect_has "pinned manager procedure: answer only ROTATION-ASK" "$(cat "$KDIR/docs/manager.md")" "ROTATION-ASK"
expect_has "round prompt template: only ROTATION-ASK" "$(cat "$KDIR/templates/rotation-agent-prompt.md")" "ROTATION-ASK"
for f in roles/executor.md agents/executor.md docs/executor.md templates/rotation-agent-prompt.md; do
  expect_has "$f: ROTATION-ASK goes by SendMessage to main" "$(cat "$KDIR/$f")" 'with `SendMessage` to `main`'
  expect_has "$f: never asks the user" "$(cat "$KDIR/$f")" "never ask the user"
  expect_has "$f: keeps working on other rows" "$(cat "$KDIR/$f")" "keep working on the other rows"
done

echo
echo "wake_holds_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
