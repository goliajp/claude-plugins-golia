#!/usr/bin/env bash
# review.result resolves review.sha with the project's own version control: one run on a git repository and
# one on a native alt repository (an .alt store, no .git), each recording a pass verdict for a reviewed commit.
# The alt run puts a `git` first on PATH that logs its calls, so a resolution that still reaches git shows up.
#
# exit: 0 every case passed (an absent alt is a skip) · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$HERE/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
printf '[user]\n\tname = t\n\temail = t@t\n' > "$HOME/.gitconfig"  # the installed alt commits under it
trap 'rm -rf "${TMP:?}"' EXIT
export ALT_NO_DAEMON=1  # an altd started for the fixture would outlive its deleted repository
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
REALGIT=$(command -v git)
pass=0
fail=0
skip=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); printf 'FAIL %s\n     expected [%s], got [%s]\n' "$1" "$3" "$2"; fi; }

mkdir -p "$TMP/pathbin"
printf '#!/bin/sh\necho "$*" >> "%s/direct.log"\nexec "%s" "$@"\n' "$TMP" "$REALGIT" > "$TMP/pathbin/git"
chmod +x "$TMP/pathbin/git"

# done_sha <state dir> <step id>: the step.sha its step.done recorded, "missing" with no step.done
done_sha() {
  python3 - "$1/events.jsonl" "$2" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
row = next((r for r in rows if r.get("kind") == "step.done" and r["step"]["id"] == sys.argv[2]), None)
print("missing" if row is None else row["step"].get("sha", ""))
PY
}

# review_case <label> <repo> <vcs command>: a Codex reviewer's pass on the repo's HEAD, given by its short sha
review_case() {
  local label=$1 repo=$2 vcs=$3 state="$TMP/state-$1" full short out rc recorded
  mkdir -p "$state" "$repo/.claude/rotation"
  printf 'r-review\n' > "$state/rotation.current"
  : > "$TMP/conf-$label"
  run() {
    env -u CODEX_THREAD_ID -u ROTATION_VCS -u ROTATION_ALT_BIN PATH="$TMP/pathbin:$PATH" CLAUDE_CODE_SESSION_ID=s1 \
      ROTATION_PROJECT_DIR="$repo" ROTATION_STATE_DIR="$state" ROTATION_CONF="$TMP/conf-$label" ROTATION_PROJECT_SH=/dev/null "$@"
  }
  full=$("$vcs" -C "$repo" rev-parse HEAD)
  short=$("$vcs" -C "$repo" rev-parse --short HEAD)
  run bash "$BIN/manager_log.sh" start >/dev/null || { eq "$label: manager log" fail ok; return; }
  run bash "$BIN/event.sh" agent.start agent.name=rv agent.id=rv agent.role=reviewer agent.review.dispatch=d1 \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=s1 agent.review.attempt=int:1 >/dev/null \
    || { eq "$label: agent.start" fail ok; return; }
  run bash "$BIN/event.sh" agent.end agent.name=rv agent.id=rv agent.review.dispatch=d1 >/dev/null \
    || { eq "$label: agent.end" fail ok; return; }
  run bash "$BIN/event.sh" review.result review.sha=-q review.step=s1 review.try=int:1 review.reviewer=rv \
    review.dispatch=d1 review.verdict=pass review.points=int:0 review.subject=fixture >/dev/null 2>&1
  eq "$label: a review.sha that reads as an option is refused" "$?" 2
  run bash "$BIN/event.sh" review.result "review.sha=^$short" review.step=s1 review.try=int:1 review.reviewer=rv \
    review.dispatch=d1 review.verdict=pass review.points=int:0 review.subject=fixture >/dev/null 2>&1
  eq "$label: a negated review.sha is refused" "$?" 2
  : > "$TMP/direct.log"
  out=$(run bash "$BIN/event.sh" review.result "review.sha=$short" review.step=s1 review.try=int:1 review.reviewer=rv \
    review.dispatch=d1 review.verdict=pass review.points=int:0 review.subject=fixture 2>&1); rc=$?
  eq "$label: review.result with the reviewed commit is recorded" "$rc" 0
  [ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5 | sed 's/^/     | /'
  recorded=$(python3 - "$state/events.jsonl" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
print(next((r["review"]["sha"] for r in rows if r.get("kind") == "review.result"), ""))
PY
)
  eq "$label: review.sha is stored as the full commit id" "$recorded" "$full"

  # step.sh resolves a done step's first word with the same command; one read as an option is no commit
  (cd "$repo" && run bash "$BIN/step.sh" add d1 first >/dev/null 2>&1 && run bash "$BIN/step.sh" add d2 second >/dev/null 2>&1)
  (cd "$repo" && run bash "$BIN/step.sh" done d1 -- -h >/dev/null 2>&1)
  (cd "$repo" && run bash "$BIN/step.sh" done d2 "$short" >/dev/null 2>&1)
  (cd "$repo" && run bash "$BIN/step.sh" add d4 fourth >/dev/null 2>&1 && run bash "$BIN/step.sh" done d4 "^$short" >/dev/null 2>&1)
  eq "$label: step done with a negated commit records no step.sha" "$(done_sha "$state" d4)" ""
  eq "$label: step done with -h records no step.sha" "$(done_sha "$state" d1)" ""
  eq "$label: step done with the commit records its full id" "$(done_sha "$state" d2)" "$full"
  (cd "$repo" && run bash "$BIN/step.sh" add d3 third >/dev/null 2>&1)
  (cd "$repo" && run bash "$BIN/step.sh" start d3 --branch -h >/dev/null 2>&1)
  eq "$label: step start with a branch read as an option is refused" "$?" 2
  (cd "$repo" && run bash "$BIN/step.sh" start d3 --branch "^$short" >/dev/null 2>&1)
  eq "$label: step start with a negated branch is refused" "$?" 2

  printf '# p\nbase: %s\ngoal: g\nexpect: e\nbudget: b\n## step x\ndo x\n' "$short" > "$TMP/plan-$label.md"
  out=$(cd "$repo" && run python3 "$BIN/plan_check.py" "$TMP/plan-$label.md" --base -h 2>&1)
  case "$out" in *"plan base '-h' is not a commit"*) out=refused ;; esac
  eq "$label: plan base -h is not a commit" "$out" refused
}

GR="$TMP/git-repo"
"$REALGIT" init -q -b develop "$GR"
"$REALGIT" -C "$GR" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "test: reviewed fixture"
review_case git "$GR" "$REALGIT"

ALT=$(command -v alt || true)
if [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP native alt: no alt on PATH"
else
  AR="$TMP/alt-repo"
  mkdir -p "$AR"
  (cd "$AR" && "$ALT" init >/dev/null 2>&1 && printf '.claude/\n' > .gitignore && echo a > a \
    && "$ALT" add .gitignore a >/dev/null 2>&1 && "$ALT" commit -m 'chore: seed' >/dev/null 2>&1)
  eq "native alt: the fixture has an .alt store and no .git" "$([ -d "$AR/.alt" ] && echo alt):$([ -e "$AR/.git" ] && echo git)" "alt:"
  review_case alt "$AR" "$ALT"
  eq "native alt: resolving review.sha called no git" "$(grep -E 'rev-parse --verify|merge-base' "$TMP/direct.log")" ""
fi

echo "review_sha_vcs_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
