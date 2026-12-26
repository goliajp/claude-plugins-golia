#!/usr/bin/env bash
# A step whose reviewed files are in no commit: the commit id stays the same when they change, so after a design
# clearance the kernel tells a new review from an old one by the content of review.files. One run on a git
# repository and one on a native alt repository.
#
# usage: review_files_self_test.sh [git|alt]   one of the two only, so that they can run side by side
# exit: 0 every case passed (an absent alt is a skip) · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$HERE/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
printf '[user]\n\tname = t\n\temail = t@t\n[commit]\n\tgpgsign = false\n' > "$HOME/.gitconfig"
trap 'rm -rf "${TMP:?}"' EXIT
export ALT_NO_DAEMON=1  # an altd started for the fixture would outlive its deleted repository
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
skip=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); printf 'FAIL %s\n     expected [%s], got [%s]\n' "$1" "$3" "$2"; fi; }
run() {
  env -u CODEX_THREAD_ID -u ROTATION_VCS -u ROTATION_ALT_BIN CLAUDE_CODE_SESSION_ID=s1 \
    ROTATION_PROJECT_DIR="$REPO" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null \
    ${LIMIT[@]+"${LIMIT[@]}"} "$@"
}
LIMIT=()
# bounded <command ...>: a kernel call that must not wait for ever is ended after 30 seconds, with exit code 124
bounded() { local LIMIT=(python3 "$TMP/limit.py" 30); "$@"; }
cat > "$TMP/limit.py" <<'PY'
import os, signal, subprocess, sys
child = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    sys.exit(child.wait(int(sys.argv[1])))
except subprocess.TimeoutExpired:
    os.killpg(child.pid, signal.SIGKILL)
    print("no answer after", sys.argv[1], "seconds")
    sys.exit(124)
PY
step_cmd() { (cd "$REPO" && run bash "$BIN/step.sh" "$@"); }
# verdict <review|design> <step> <reviewer> <pass|fail> [key=value ...]: a registered Codex reviewer's verdict
verdict() {
  local key=$1 step=$2 who=$3 result=$4 role=reviewer kind=review.result
  shift 4
  [ "$key" = review ] || { role=reviewer-plan; kind=design.review; }
  run bash "$BIN/event.sh" agent.start "agent.name=$who" "agent.id=$who" agent.role=reviewer "agent.review.dispatch=$who" \
    agent.review.family=codex "agent.review.type=$role" "agent.review.step=$step" agent.review.attempt=int:1 >/dev/null || return 9
  run bash "$BIN/event.sh" "$kind" "$key.step=$step" "$key.try=int:1" "$key.reviewer=$who" "$key.dispatch=$who" \
    "$key.verdict=$result" "$key.points=int:0" "$@" 2>&1
}
recorded() {
  local label=$1 out rc
  shift
  out=$("$@"); rc=$?
  eq "$label" "$rc:$([ "$rc" -eq 0 ] || printf '%s' "$out")" "0:"
}
denied() {
  local label=$1 want=$2 out rc
  shift 2
  out=$("$@" 2>&1); rc=$?
  case "$rc:$out" in 2:*"$want"*) eq "$label" yes yes ;; *) eq "$label" "$rc:$out" "2:$want" ;; esac
}
new_step() { step_cmd add "$1" --class general "work on $1" >/dev/null && step_cmd start "$1" >/dev/null || eq "$BACKEND: step $1" fail ok; }
. "$HERE/fixtures/review_files_cases.sh"
. "$HERE/fixtures/review_files_origin_cases.sh"

ONLY=${1:-}
if [ "$ONLY" != alt ]; then
  BACKEND=git REPO="$TMP/git-repo" STATE="$TMP/state-git" VCS=git
  git init -q -b develop "$REPO"
  review_files_cases
fi

ALT=$(command -v alt || true)
if [ "$ONLY" = git ]; then
  :
elif [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP native alt: no alt on PATH"
else
  BACKEND=alt REPO="$TMP/alt-repo" STATE="$TMP/state-alt" VCS=$ALT
  mkdir -p "$REPO"
  (cd "$REPO" && "$ALT" init >/dev/null 2>&1)
  review_files_cases
fi

echo "review_files_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
