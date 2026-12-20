# shellcheck shell=bash
# ── the machine's worker implementation ─────────────────────────────────
# PATH without any marspot-peer: worker-backend's path is the only way to the stand-in
nopeer=""
IFS=: read -r -a dirs <<<"$PATH"
for d in ${dirs[@]+"${dirs[@]}"}; do [ -x "$d/marspot-peer" ] || nopeer="$nopeer${nopeer:+:}$d"; done
fresh claude
started designer --task-file "$TASK"
has 'helper, no key in the conf: launch designer starts it' "$rc $out" '^0 LAUNCHED .* family=claude '
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_BEST_VIA=subagent\n' > "$CONF"
started designer --task-file "$TASK"
has 'helper, the conf still says ROTATION_BEST_VIA=subagent: it starts all the same' "$rc $out" '^0 LAUNCHED '
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
PATH="$nopeer" started designer --task-file "$TASK"
has 'worker-backend names the stand-in, none on PATH: launch starts it' "$rc $out" '^0 LAUNCHED '
printf '#!/bin/sh\necho helper\n' > "$HOME/.config/rotation/worker-backend"
started designer --task-file "$TASK"
has 'worker-backend says helper with no path, marspot-peer on PATH: launch starts it' "$rc $out" '^0 LAUNCHED '
printf '#!/bin/sh\nprintf "helper\\tHOME unset, x\\n"\n' > "$HOME/.config/rotation/worker-backend"
started designer --task-file "$TASK"
has 'worker-backend gives a reason, not a path, in its second column: marspot-peer on PATH starts it' "$rc $out" '^0 LAUNCHED '
worker_backend helper "$TMP/path/marspot-peer"
out=$(run env ROTATION_MARSPOT_PEER=/nonexistent "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'a ROTATION_MARSPOT_PEER brought in from outside is not used' "$rc $out" '^0 LAUNCHED '
printf '#!/bin/sh\n' > "$TMP/noexec-peer"
worker_backend helper "$TMP/noexec-peer"
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
has 'worker-backend names a marspot-peer that cannot run: exit 1 saying so' "$rc $(flat "$out")" \
  "^1 .*$TMP/noexec-peer is not an executable marspot-peer"
eq '…without a traceback' "$(printf '%s\n' "$out" | grep -c Traceback)" 0
worker_backend helper "$TMP"
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
has '…a directory: the same' "$rc $(flat "$out")" "^1 .*$TMP is not an executable marspot-peer"
worker_backend helper "$TMP/path/marspot-peer"

# a subagent of a best-tier type registered by hand: refused where the implementation is helper
fresh claude
register() { run env ROTATION_AGENT_ID="$1" ROTATION_AGENT_TYPE="$2" bash "$BIN/agent_log.sh" start "$1-name" "$3" claude-fable-5-2 2>&1; }
out=$(register d9 designer manager); rc=$?
has 'helper: agent_log.sh start of a designer subagent is refused and names launch' "$rc $(flat "$out")" \
  '^3 .*started as a subagent.*Stop it.*hardev agent launch designer'
eq '…and records no agent.start' "$(py '[e["agent"]["name"] for e in of("agent.start")]')" '[]'
out=$(register r9 reviewer-plan reviewer); rc=$?
eq 'helper: a reviewer-plan subagent is refused too' "$rc" 3
# tables_lib imports shutil: one that raises makes the embedded python fail with neither a refusal nor a TableError
mkdir -p "$TMP/badpy"
echo 'raise RuntimeError("broken")' > "$TMP/badpy/shutil.py"
out=$(run env PYTHONPATH="$TMP/badpy" ROTATION_AGENT_ID=x9 ROTATION_AGENT_TYPE=designer bash "$BIN/agent_log.sh" start x9-name manager claude-fable-5-2 2>&1); rc=$?
eq 'agent_log.sh start: the embedded python failing otherwise is exit 2, not its own 1' "$rc $(py '[e["agent"]["name"] for e in of("agent.start")]')" '2 []'
out=$(register w9 worker worker); rc=$?
eq 'helper: a worker registers as before' "$rc $(py 'last("agent.start")["agent"]["name"]')" '0 w9-name'
started designer --task-file "$TASK"
eq 'launch designer registers it itself, via=helper' "$rc $(py 'last("agent.start")["agent"]["via"], last("agent.start")["agent"]["role"]')" \
  "0 ('helper', 'manager')"
worker_backend subagent
out=$(register d8 designer manager); rc=$?
eq 'subagent: the designer subagent registers as before' "$rc $(py 'last("agent.start")["agent"]["name"]')" '0 d8-name'
worker_backend helper "$TMP/path/marspot-peer"

# a claude helper in a directory with a dot: marspot would not see it stop
fresh claude
mkdir -p "$REPO/.tmp/worktrees/x"
before=$(wc -l < "$EV")
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'claude, --worktree under .tmp/worktrees: refused with the reason' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $REPO/.tmp/worktrees/x: the path has a dot in it.*--family codex"
eq '…nothing recorded, nothing started' "$(wc -l < "$EV") $(grep -c . "$STANDIN/starts.jsonl" 2>/dev/null || echo 0)" "$before 0"
started debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" --family codex
has 'the same worktree with --family codex: started' "$rc $out" '^0 LAUNCHED .* family=codex '
first=$ID
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'the same launch again without --family: EXISTS for the codex one, not the dot refusal' "$rc $(flat "$out")" \
  "^0 EXISTS dispatch=$first .*wait: .*agent wait $first"
# the check reads the real path: a link without a dot to a dotted directory is refused, the other way round is not
ln -s "$REPO/.tmp/worktrees/x" "$TMP/xlink"
out=$(launch debug --step s2 --try 1 --task-file "$TASK" --worktree "$TMP/xlink" 2>&1); rc=$?
has 'claude, --worktree a link to a dotted directory: refused, naming the real path' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $REPO/.tmp/worktrees/x: the path has a dot"
mkdir -p "$TMP/plain"
ln -s "$TMP/plain" "$TMP/x.link"
started debug --step s3 --try 1 --task-file "$TASK" --worktree "$TMP/x.link"
has 'claude, --worktree a dotted link to a directory without a dot: started' "$rc $out" '^0 LAUNCHED .* family=claude '
fresh codex
echo '["codex"]' > "$STANDIN/no_account"
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'codex has no account, claude is tried in the dotted worktree: refused, exit 4' "$rc $(flat "$out")" \
  '^4 .*gpt-6.3-astra.*a claude helper cannot run in .*the path has a dot in it'
eq '…only the codex dispatch, ended; no claude start' \
  "$(py '[(e["dispatch"]["family"]) for e in of("agent.dispatch")], len(of("agent.end"))') $(grep -c '"claude"' "$STANDIN/starts.jsonl")" \
  "(['codex'], 1) 0"
DOTTED="$TMP/a.b/repo"
mkdir -p "$DOTTED/.claude/rotation"
git -C "$DOTTED" init -q -b develop
fresh claude
REAL_REPO=$REPO
REPO=$DOTTED
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
has 'claude, a project under a dotted directory, no --worktree: refused' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $TMP/a.b/repo: the path has a dot"
echo 'Make x appear.' > "$DOTTED/.claude/plan.md"
started reviewer-plan --plan "$DOTTED/.claude/plan.md" --task-file "$TASK" --family codex
has 'the plan of a dotted project with --family codex: started' "$rc $out" '^0 LAUNCHED .* family=codex '
first=$ID
out=$(launch reviewer-plan --plan "$DOTTED/.claude/plan.md" --task-file "$TASK" 2>&1); rc=$?
has 'the same plan again without --family: EXISTS for the codex one, not the dot refusal' "$rc $(flat "$out")" \
  "^0 EXISTS dispatch=$first "
REPO=$REAL_REPO
rm -rf "${REPO:?}/.tmp"

# a designer between two rounds: the trigger has published the next round, no executor is registered yet
fresh claude
python3 - "$EV" "$STATE/rotations.jsonl" <<'PY'
import json, sys
open(sys.argv[1], "a").write(json.dumps({"id": "e1", "ts": 2, "at": "x", "kind": "rotation.end", "rotationId": "r-1", "next": "r-2"}) + "\n")
open(sys.argv[2], "a").write(json.dumps({"rotationId": "r-2", "at": "x", "ts": 2}) + "\n")
PY
started designer --task-file "$TASK"
eq 'between two rounds the manager launches a designer, in the next round' "$rc $(py 'last("agent.dispatch")["rotationId"]')" '0 r-2'
# …and before the project's first round
n=$((n + 1))
STATE="$TMP/state-$n"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
started designer --task-file "$TASK"
eq 'before the first round the manager launches a designer, in no round' "$rc $(py 'last("agent.dispatch")["rotationId"]')" '0 None'
finish 1702
collected
has '…and wait collects it' "$rc $out" "^0 COLLECTED dispatch=$ID type=designer status=ok"
out=$(launch debug --task-file "$TASK" 2>&1); rc=$?
has 'before the first round other types still need a round' "$rc $out" '^3 .*no round is in progress'

before=$(py 'len(of("agent.dispatch"))')
out=$(run env CLAUDE_CODE_AGENT_ID=a1 "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'before the first round a subagent of the manager session launches no designer' "$rc $(flat "$out")" \
  "^3 .*only the lane's registered manager session launches a designer"
out=$(run env CLAUDE_CODE_SESSION_ID=s2 "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'before the first round another session launches no designer' "$rc $(flat "$out")" \
  "^3 .*only the lane's registered manager session launches a designer"
eq '…and neither records a dispatch' "$(py 'len(of("agent.dispatch"))')" "$before"

started designer --work w9 --task-file "$TASK"
out=$(run env CLAUDE_CODE_SESSION_ID=s2 "$BIN/hardev" agent cancel w9 2>&1); rc=$?
has 'before the first round another session cancels no designer' "$rc $(flat "$out")" \
  "^3 .*only the lane's registered manager session cancels a designer"
out=$(run "$BIN/hardev" agent cancel w9 2>&1); rc=$?
has 'before the first round the manager cancels its designer' "$rc $(flat "$out")" "^0 CANCELLED dispatch=$ID work=w9"

# the machine switched to subagent while a helper runs: wait still reaches marspot-peer, not worker-backend's reason text
fresh claude
started designer --task-file "$TASK"
hid=$(py 'last("agent.start")["agent"]["id"]')
worker_backend subagent
finish "${hid#marspot-}"
collected
has 'switched to subagent while a helper runs: wait collects it with marspot-peer from PATH' "$rc $out" "^0 COLLECTED dispatch=$ID "
worker_backend helper "$TMP/path/marspot-peer"

