# shellcheck shell=bash
# A throwaway project, a home directory of its own and the marspot-peer stand-in first on PATH, for the best-tier
# helper self-tests. The sourcing test sets HERE.
BIN="$(cd "$HERE/../bin" && pwd)"
KDIR="$(dirname "$BIN")"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rotation-bh-XXXXXX") || exit 1
TMP=$(cd "$TMP" && pwd -P) || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home" STANDIN="$TMP/standin"
mkdir -p "$HOME/.local/bin" "$TMP/path" "$STANDIN"
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
ln -s "$BIN/hardev" "$HOME/.local/bin/hardev"
ln -s "$HERE/fixtures/marspot-peer" "$TMP/path/marspot-peer"
export PATH="$TMP/path:$PATH"
REPO="$TMP/repo"
CONF="$TMP/rotation.conf"
TASK="$TMP/task.md"
echo 'Review the plan at plan.md.' > "$TASK"
mkdir -p "$REPO/.claude/rotation"
git -C "$REPO" init -q -b develop
git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "test: fixture"
THREAD=01a28265-f4b9-71f0-b09b-27a28e3977b8
ID=""
n=0
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
flat() { printf '%s' "$1" | tr '\n' ' '; }

# a command in the project, run by its manager: $MANAGER is claude or codex
run() {
  local who=CLAUDE_CODE_SESSION_ID=s1
  [ "$MANAGER" = claude ] || who=CODEX_THREAD_ID=$THREAD
  (cd "$REPO" && env -u CODEX_THREAD_ID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_AGENT_ID -u ROTATION_AGENT_FAMILY -u CODEX_HOME \
    "$who" HARDEV_KERNEL=self ROTATION_PROJECT_DIR="$REPO" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" \
    ROTATION_PROJECT_SH=/dev/null "$@")
}
event() { run bash "$BIN/event.sh" "$@"; }
launch() { run "$BIN/hardev" agent launch "$@"; }
wait_for() { run "$BIN/hardev" agent wait "$1" --interval 0.05; }
started() { out=$(launch "$@" 2>&1); rc=$?; ID=$(printf '%s\n' "$out" | sed -n 's/^LAUNCHED dispatch=\([^ ]*\).*/\1/p'); }
collected() { out=$(wait_for "$ID" 2>&1); rc=$?; }

# one reading of the log: an expression over of(kind), last(kind), checks, ledger, row, hold and ID
py() {
  PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" "$1" "$ID" <<'PY'
import json, sys
from review_accounting import Reviews
from rework_lib import calculate

with open(sys.argv[1]) as f:
    events = [json.loads(line) for line in f]
ID = sys.argv[3]
def of(kind): return [e for e in events if e["kind"] == kind]
def last(kind): return (of(kind) or [{}])[-1]
checks = [dict(e["check"], kind=e["kind"]) for e in events if "check" in e]
ledger = Reviews(events, "r-1")
hold = calculate(ledger, "s1").status
row = next((r for r in ledger.report()["dispatches"] if r["dispatch"] == ID), {})
print(eval(sys.argv[2]))
PY
}

# standin patch <helper id> <json>: change its row · text | argv: the task and arguments of the last start
standin() {
  python3 - "$STANDIN" "$@" <<'PY'
import fcntl, json, os, sys
state, what, *args = sys.argv[1:]
if what == "patch":
    # the stand-in's own lock: a wait may be closing another helper just now, and one of the two changes would be lost
    lock = os.open(os.path.join(state, ".lock"), os.O_CREAT | os.O_RDWR)
    fcntl.flock(lock, fcntl.LOCK_EX)
    path = os.path.join(state, "helpers.json")
    with open(path) as f:
        rows = json.load(f)
    for row in rows:
        if str(row["id"]) == args[0]:
            row.update(json.loads(args[1]))
    with open(path, "w") as f:
        json.dump(rows, f)
else:
    with open(os.path.join(state, "starts.jsonl")) as f:
        start = json.loads(f.read().splitlines()[-1])
    print(start["text"] if what == "text" else json.dumps(start["argv"]))
PY
}

# the helpers that are there: a closed one the stand-in still lists is none
helpers() { python3 -c 'import json,os,sys; p=sys.argv[1]; print(json.dumps([r for r in (json.load(open(p)) if os.path.exists(p) else []) if r["state"] != "closed"]))' "$STANDIN/helpers.json"; }

# a new round r-1 managed by the family, the stand-in without helpers, on a machine whose worker implementation is helper.
# With a Codex manager the stand-in goes on listing closed helpers as marspot does since 0.26.0, with a Claude one not
fresh() {
  MANAGER=$1
  n=$((n + 1))
  STATE="$TMP/state-$n"
  EV="$STATE/events.jsonl"
  mkdir -p "$STATE"
  # its helper ids start over, which marspot's never do: nothing an earlier case shared may be read for them
  rm -rf "${STANDIN:?}" "${HOME:?}/.local/state/rotation-kernel/waits"
  mkdir -p "$STANDIN"
  [ "$MANAGER" = claude ] || touch "$STANDIN/keeps_closed"
  printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
  worker_backend helper "$TMP/path/marspot-peer"
  printf 'r-1\n' > "$STATE/rotation.current"
  run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
}

# the helper wrote its result and stopped; with a model and effort, a Codex one left its rollout
finish() {
  echo "REVIEW pass n=0" > "$STANDIN/$1/result.md"
  standin patch "$1" '{"state":"stopped","quiet_s":3}'
  [ -n "${2:-}" ] || return 0
  local dir="$HOME/.codex/sessions/2026/12/17"
  mkdir -p "$dir"
  printf '{"type":"session_meta","payload":{}}\n{"type":"turn_context","payload":{"model":"%s","effort":"%s"}}\n' "$2" "$3" \
    > "$dir/rollout-2026-12-17T09-00-00-01a28265-f4b9-71f0-b09b-$(printf '%012d' "$1").jsonl"
}

# somebody answers for the helper through event.sh
submit() { event design.review design.step=s1 design.try=int:1 "design.reviewer=${2:-marspot-1701}" "design.dispatch=$ID" \
  "design.verdict=$1" design.points=int:0; }
# …or past it, straight into the log: <verdict> [hook event]
inject() {
  python3 - "$EV" "$ID" "$1" "${2:-}" <<'PY'
import json, sys
log, ident, verdict, hook = sys.argv[1:]
with open(log) as f:
    agent = next(e["agent"]["id"] for e in map(json.loads, f) if e["kind"] == "agent.start" and (e.get("dispatch") or {}).get("id") == ident)
event = {"id": "injected", "ts": 1, "at": "x", "kind": "design.review", "rotationId": "r-1", "design": {
    "step": "s1", "try": 1, "reviewer": agent, "dispatch": ident, "verdict": verdict, "points": 0}}
if hook:
    event["hook"] = {"event": hook}
with open(log, "a") as f:
    f.write(json.dumps(event) + "\n")
PY
}
# the step's implementation fails two reviews, so it is back to design
redesign() {
  run bash "$BIN/step.sh" add s1 --class general test >/dev/null || exit 1
  run bash "$BIN/step.sh" start s1 >/dev/null || exit 1
  local r
  for r in a b; do
    event agent.start agent.name=rev-$r agent.id=rev-$r agent.role=reviewer agent.review.dispatch=gen-$r \
      agent.review.family=codex agent.review.type=reviewer agent.review.step=s1 agent.review.attempt=int:1 >/dev/null || exit 1
    event review.result review.step=s1 review.try=int:1 review.reviewer=rev-$r review.dispatch=gen-$r review.verdict=fail \
      review.points=int:1 review.sha=HEAD >/dev/null 2>&1 || exit 1
  done
}
