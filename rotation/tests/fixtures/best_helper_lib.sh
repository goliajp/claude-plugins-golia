# shellcheck shell=bash
# A throwaway project, a home directory of its own and the marspot-peer stand-in first on PATH, for the best-tier
# helper self-tests. The sourcing test sets HERE.
BIN="$(cd "$HERE/../bin" && pwd)"
KDIR="$(dirname "$BIN")"
TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home" STANDIN="$TMP/standin"
mkdir -p "$HOME/.local/bin" "$TMP/path" "$STANDIN"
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
import json, os, sys
state, what, *args = sys.argv[1:]
if what == "patch":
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

# a new round r-1 managed by the family, the stand-in without helpers
fresh() {
  MANAGER=$1
  n=$((n + 1))
  STATE="$TMP/state-$n"
  EV="$STATE/events.jsonl"
  mkdir -p "$STATE"
  rm -rf "${STANDIN:?}"
  mkdir -p "$STANDIN"
  printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_BEST_VIA=helper\n' > "$CONF"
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

# the verdict command of the helper's task, run as the helper would: another session, another directory
submit() {
  local cmd
  cmd=$(standin text | grep 'design.review' | tail -1 | sed "s/<pass|fail>/$1/; s/<n>/0/")
  (cd "$TMP" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=helper-session HARDEV_KERNEL=self ROTATION_STATE_DIR="$STATE" \
    ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null bash -c "$cmd")
}
