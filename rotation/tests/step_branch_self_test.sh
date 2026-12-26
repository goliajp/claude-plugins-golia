#!/usr/bin/env bash
# A step worked on another branch than the round's tree: after a design clearance its code reviews are judged by the
# branch recorded for the step. One run on a git repository and one on a native alt repository, with Codex
# reviewers except in the last case, where Claude reviewers answer through the hooks.
#
# usage: step_branch_self_test.sh [git|alt] [own_work|foreign_work|refused_work|refused_later|unchanged_design]     each part has a repository of its own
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
. "$HERE/fixtures/step_branch_cases.sh"
. "$HERE/fixtures/step_refused_cases.sh"
. "$HERE/fixtures/step_design_cases.sh"
pass=0
fail=0
skip=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $BACKEND: $1"; else fail=$((fail + 1)); printf 'FAIL %s: %s\n     expected [%s], got [%s]\n' "$BACKEND" "$1" "$3" "$2"; fi; }
run() {
  env -u CODEX_THREAD_ID -u CLAUDE_CODE_SESSION_ID -u ROTATION_VCS -u ROTATION_ALT_BIN "$MANAGER=s1" \
    ROTATION_PROJECT_DIR="$REPO" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null "$@"
}
step_cmd() { (cd "$REPO" && run bash "$BIN/step.sh" "$@"); }
verdict() { # <review|design> <step> <reviewer> <pass|fail> [key=value ...]
  local key=$1 step=$2 who=$3 result=$4 role=reviewer kind=review.result
  shift 4
  [ "$key" = review ] || { role=reviewer-plan; kind=design.review; }
  run bash "$BIN/event.sh" agent.start "agent.name=$who" "agent.id=$who" agent.role=reviewer "agent.review.dispatch=$who" \
    agent.review.family=codex "agent.review.type=$role" "agent.review.step=$step" agent.review.attempt=int:1 >/dev/null || return 9
  run bash "$BIN/event.sh" "$kind" "$key.step=$step" "$key.try=int:1" "$key.reviewer=$who" "$key.dispatch=$who" \
    "$key.verdict=$result" "$key.points=int:0" "$@" 2>&1
}
code() { verdict review "$1" "$2" "$3" "review.sha=$4" "${@:5}"; }
recorded() {
  local label=$1 out rc
  shift
  out=$("$@" 2>&1); rc=$?
  eq "$label" "$rc:$([ "$rc" -eq 0 ] || printf '%s' "$out")" "0:"
}
denied() {
  local label=$1 want=$2 out rc
  shift 2
  out=$("$@" 2>&1); rc=$?
  case "$rc:$out" in 2:*"$want"*) eq "$label" yes yes ;; *) eq "$label" "$rc:$out" "2:$want" ;; esac
}
id() { "$VCS" -C "$REPO" rev-parse "$1"; }
# commit <file> [--amend]: one commit on the branch checked out; prints its id
commit() {
  local n
  # not $RANDOM: in a nested subshell bash 3.2 repeats it, and equal lines are an equal change
  n=$(($(cat "$TMP/lines" 2>/dev/null || echo 0) + 1)); echo "$n" > "$TMP/lines"
  printf '%s\n' "$1 $n" >> "$REPO/$1"
  (cd "$REPO" && "$VCS" add "$1" && "$VCS" commit ${2:+"$2"} -m "feat: $1") >/dev/null 2>&1 || echo "commit $1 failed" >&2
  id HEAD
}
on() { (cd "$REPO" && "$VCS" checkout -q "$@") >/dev/null 2>&1 || echo "checkout $* failed" >&2; }
# last <step>: cause, branch, base and head of its last step.branch event
last() {
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
rows = [e["step"] for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "step.branch" and e["step"]["id"] == sys.argv[2]]
print(":".join(str(rows[-1][k]) for k in ("cause", "branch", "base", "head")) if rows else "none")
PY
}
# last_times <step>: author and commit time of the head in its last step.branch event
last_times() {
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
rows = [e["step"] for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "step.branch" and e["step"]["id"] == sys.argv[2]]
print(rows[-1].get("authored"), rows[-1].get("committed"))
PY
}
# older_kernel: the log as a kernel without step.branch leaves it
older_kernel() {
  python3 - "$STATE/events.jsonl" <<'PY'
import sys
rows = [line for line in open(sys.argv[1]) if '"kind":"step.branch"' not in line]
open(sys.argv[1], "w").writelines(rows)
PY
}
new_step() { step_cmd add "$1" --class general "work on $1" >/dev/null && step_cmd start "$@" >/dev/null || eq "step $1" fail ok; }

cases() { # <part>, own_work with a Claude session as the manager, the others with a Codex one
  MANAGER=CLAUDE_CODE_SESSION_ID
  [ "$1" = own_work ] || MANAGER=CODEX_THREAD_ID
  mkdir -p "$STATE" "$REPO/.claude/rotation"
  printf 'r-branch\n' > "$STATE/rotation.current"
  : > "$TMP/conf"
  (cd "$REPO" && printf '.claude/\n' > .gitignore && "$VCS" add .gitignore && "$VCS" commit -m 'chore: seed') >/dev/null 2>&1
  TRUNK=$( (cd "$REPO" && "$VCS" rev-parse --abbrev-ref HEAD) )
  SEED=$(id HEAD)
  on -b round "$TRUNK"; commit tree >/dev/null
  run bash "$BIN/manager_log.sh" start >/dev/null || { eq "manager log" fail ok; return; }
  "$1"
}

own_work() {
  started_with_branch
  no_branch_recorded
  older_round
  ignored_files
  round_tree
  refusals
  claude_reviewers
  uncounted_pass
  wording
}

started_with_branch() {
  local first second made other between
  on -b w/own "$TRUNK"; commit own >/dev/null; on round
  new_step own --branch w/own
  on w/own; first=$(commit own); between=$(commit own); second=$(commit own); on round
  recorded "own: first failed review" code own own-f1 fail "$first"
  recorded "own: second failed review" code own own-f2 fail "$second"
  recorded "own: design clearance" verdict design own own-d pass
  eq "the clearance records where the step's branch stands" "$(last own)" "clearance:w/own:$(id "$first~1"):$second"
  eq "with the author and commit time of its head" "$(last_times own)" "$("$VCS" -C "$REPO" log -n 1 '--format=%at %ct' "$second")"
  denied "the commit at the clearance is refused" "already there at the clearance" code own own-same pass "$second"
  denied "a commit before the one at the clearance is refused" "history the step had" code own own-old pass "$between"
  on -b w/other "$TRUNK"; other=$(commit other); on round
  denied "a commit of another branch is refused" "is not on the step's branch w/own" code own own-other pass "$other"
  denied "the base branch is refused" "history the step had" code own own-seed pass "$SEED"
  on w/own; made=$(commit own); on round
  recorded "a failed review on the branch is still recorded" code own own-f3 fail "$made"
  on w/own; made=$(commit own --amend); on round
  denied "no completion before the pass" 'fresh code review pass' step_cmd done own "$made"
  recorded "an amended commit of the branch gets its pass" code own own-pass pass "$made"
  recorded "the pass closes the step" step_cmd done own "$made"
}

no_branch_recorded() {
  local first made
  new_step side
  on -b w/side "$TRUNK"; first=$(commit side); on round
  recorded "side: first failed review" code side side-f1 fail "$first"
  recorded "side: second failed review" code side side-f2 fail "$first"
  recorded "side: design clearance" verdict design side side-d pass
  eq "with no branch recorded the clearance records the last reviewed commit" "$(last side)" "clearance:None:$first:$first"
  denied "side: a commit of another branch is refused" "is not on the step's branch" code side side-other pass "$(id w/other)"
  on w/side; made=$(commit side); on round
  recorded "a commit on top of the last reviewed one gets its pass" code side side-pass pass "$made"
  recorded "side: the pass closes the step" step_cmd done side "$made"
}

older_round() {
  local fork first made before
  new_step late
  on -b w/late "$TRUNK"; fork=$(commit shared)
  before=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commit late)
  on -b w/late2 "$fork"; first=$(commit late); on round
  recorded "late: first failed review" code late late-f1 fail "$first"
  recorded "late: second failed review" code late late-f2 fail "$first"
  recorded "late: design clearance" verdict design late late-d pass
  older_kernel
  on w/late2; made=$(commit late --amend); on round
  denied "without a recorded branch the refusal names the command" "step.sh branch <id> --branch" code late late-none pass "$made"
  denied "late: a base before the fork is refused" "lies before the point" step_cmd branch late --branch w/late2 --base "$SEED"
  recorded "the branch of a cleared step is recorded afterwards" step_cmd branch late --branch w/late2
  eq "its base is where it left the reviewed commits" "$(last late)" "registered:w/late2:$fork:$made"
  eq "late: the event has the times of the head" "$(last_times late)" "$("$VCS" -C "$REPO" log -n 1 '--format=%at %ct' "$made")"
  denied "late: a commit from before the clearance is refused" "already there at the clearance" code late late-first pass "$first"
  recorded "late: the pass is recorded" code late late-pass pass "$made"
  recorded "late: the pass closes the step" step_cmd done late "$made"
  # the branch named afterwards holds a commit made before the clearance that no review ever named
  new_step past
  recorded "past: first failed review" code past past-f1 fail "$first"
  recorded "past: second failed review" code past past-f2 fail "$first"
  recorded "past: design clearance" verdict design past past-d pass
  older_kernel
  recorded "past: the branch is recorded afterwards" step_cmd branch past --branch w/late
  denied "a commit made before the clearance is refused" "committed before the clearance" code past past-old pass "$before"
  # amended it counts, and the event shows how old the work is
  on w/late; GIT_AUTHOR_DATE='2019-01-01T00:00:00Z' commit late >/dev/null; vcs commit --amend -m 'feat: late'; on round
  recorded "past: the amended branch is recorded" step_cmd branch past --branch w/late
  eq "the author time of amended work stays in the event" "$(last_times past)" "1546300800 $("$VCS" -C "$REPO" log -n 1 --format=%ct w/late)"
}

# reviewed files that are in no commit, on a branch whose commit stays the same
ignored_files() {
  local first
  new_step files
  on -b w/files "$TRUNK"; first=$(commit files); on round
  mkdir -p "$REPO/.claude/job"; echo one > "$REPO/.claude/job/f"
  recorded "files: first failed review" code files files-f1 fail "$first" review.files=list:.claude/job/f
  recorded "files: second failed review" code files files-f2 fail "$first" review.files=list:.claude/job/f
  recorded "files: design clearance" verdict design files files-d pass
  denied "unchanged files at the old commit are refused" "same content" code files files-same pass "$first" review.files=list:.claude/job/f
  echo two > "$REPO/.claude/job/f"
  recorded "changed files at the old commit get their pass" code files files-pass pass "$first" review.files=list:.claude/job/f
  recorded "files: the pass closes the step" step_cmd done files "$first"
}

round_tree() {
  local first made
  new_step main
  first=$(commit main)
  recorded "main: first failed review" code main main-f1 fail "$first"
  recorded "main: second failed review" code main main-f2 fail "$first"
  recorded "main: design clearance" verdict design main main-d pass
  eq "a step on the round's tree gets no branch" "$(last main)" none
  step_cmd retry main --as retry-same --branch round >/dev/null
  denied "main: the commit at the clearance is refused" "commit after" code main main-same pass "$first"
  denied "main: a commit of another branch is refused" "commit after" code main main-other pass "$(id w/other)"
  made=$(commit main)
  recorded "main: the next commit gets its pass" code main main-pass pass "$made"
  recorded "main: the pass closes the step" step_cmd done main "$made"
}

refusals() {
  new_step odd
  denied "an unknown branch is refused" "neither a branch nor a commit" step_cmd branch odd --branch nowhere
  denied "a base outside the branch is refused" "not a commit the branch descends from" step_cmd branch odd --branch w/other --base "$(id w/own)"
  denied "a step of no round is refused" "is not a step of this round" run bash "$BIN/event.sh" step.branch step.id=nobody step.branch=w/other
  denied "the caller cannot set the cause" "assigned by the kernel" run bash "$BIN/event.sh" step.branch step.id=odd step.branch=w/other step.cause=clearance
  denied "the caller cannot set the times" "assigned by the kernel" run bash "$BIN/event.sh" step.branch step.id=odd step.branch=w/other step.authored=int:1
  denied "the caller cannot set review.line" "assigned by the kernel" code odd odd-line pass HEAD review.line=x
  denied "branch without --branch is a usage error" "usage:" step_cmd branch odd
}

# a review of wording after the clearance, answered on the step's branch without another review
wording() {
  local early made list=review.categories=list:wording
  begun_at words; early=$(commented words 'one'); on round
  recorded "words: first failed review" code words words-f1 fail "$(id "$early~1")"
  recorded "words: second failed review" code words words-f2 fail "$(id "$early~1")"
  recorded "words: design clearance" verdict design words words-d pass
  recorded "words: a review of wording on an old commit" verdict review words words-w1 fail "review.sha=$early" review.points=int:1 "$list"
  on w/words; made=$(commented words 'two'); on round
  denied "it cannot be answered: the reviewed commit was there before" "already there at the clearance" reword words "$made"
  recorded "words: a review of wording on a new commit" verdict review words words-w2 fail "review.sha=$made" review.points=int:1 "$list"
  on w/words; made=$(commented words 'three' --amend); on round
  recorded "wording changed by an amend on the step's branch is recorded" reword words "$made"
  recorded "words: it closes the step" step_cmd done words "$made"
}
begun_at() { on -b "w/$1" round; commit "$1" >/dev/null; on round; new_step "$1" --branch "w/$1"; on "w/$1"; }
commented() { # <file> <word> [--amend]: a commit that changes only the comment of <file>.py
  printf '# the comment says %s\nx = 1\n' "$2" > "$REPO/$1.py"
  (cd "$REPO" && "$VCS" add "$1.py" && "$VCS" commit ${3:+"$3"} -m "feat: $1") >/dev/null 2>&1 || echo "commit $1.py failed" >&2
  id HEAD
}
reword() {
  echo '[{"finding":1,"before":"old text","after":"new text"}]' > "$TMP/changes.json"
  step_cmd reword "$1" "$2" --changes "$TMP/changes.json"
}

claude_dispatch() { # <call> <type> <step>
  printf '{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"rotation:%s","description":"%s#1 review","prompt":"review"}}\n' \
    "$1" "$2" "$3" | run bash "$BIN/dispatch_hook.sh" >/dev/null
}
claude_stop() { # <call> <agent> <type>
  local transcript="$TMP/agent-$2.jsonl" model=claude-opus-5-6
  [ "$3" = reviewer ] || model=claude-fable-5-2
  printf '{"type":"assistant","effort":"medium","message":{"role":"assistant","model":"%s","content":[{"type":"text","text":"x"}]}}\n' "$model" > "$transcript"
  printf '{"toolUseId":"%s"}\n' "$1" > "${transcript%.jsonl}.meta.json"
  printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"rotation:%s","agent_transcript_path":"%s","background_tasks":[]}\n' \
    "$2" "$3" "$transcript" | run bash "$BIN/subagent_stop_hook.sh"
}
claude_verdict() { # <review|design> <type> <who> <pass|fail> [review.sha=]
  local kind=review.result step=${HOOKED:-hooked}
  [ "$1" = review ] || kind=design.review
  claude_dispatch "call-$3" "$2" "$step"
  run bash "$BIN/event.sh" agent.start "agent.name=$3" "agent.id=$3" agent.role=reviewer "agent.review.dispatch=call-$3" \
    agent.review.family=claude "agent.review.type=$2" "agent.review.step=$step" agent.review.attempt=int:1 >/dev/null || return 9
  run bash "$BIN/event.sh" "$kind" "$1.step=$step" "$1.try=int:1" "$1.reviewer=$3" "$1.dispatch=call-$3" "$1.verdict=$4" "$1.points=int:0" "${@:5}" || return
  claude_stop "call-$3" "$3" "$2"
}
# the verdict of a Claude reviewer counts from its stop on: the clearance is the hook's event
claude_reviewers() {
  local first made
  new_step hooked
  on -b w/hooked "$TRUNK"; first=$(commit hooked); on round
  recorded "hooked: first failed review" claude_verdict review reviewer ha1 fail "review.sha=$first"
  recorded "hooked: second failed review" claude_verdict review reviewer ha2 fail "review.sha=$first"
  recorded "hooked: design clearance" claude_verdict design reviewer-plan had pass
  eq "a clearance confirmed by the hook records the branch" "$(last hooked)" "clearance:None:$first:$first"
  on w/hooked; made=$(commit hooked); on round
  recorded "hooked: the pass is recorded" claude_verdict review reviewer ha3 pass "review.sha=$made"
  recorded "hooked: the pass closes the step" step_cmd done hooked "$made"
}

ONLY=${1:-}
ALT=$(command -v alt || true)
if [ "$ONLY" != git ] && [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP native alt: no alt on PATH"
fi
# git and alt run at once, each with files of its own; what they print comes in order
one() { # <git|alt> <part>
  BACKEND=$1 REPO="$TMP/$1-$2" STATE="$TMP/state-$1-$2" VCS=git
  pass=0 fail=0 TMP="$TMP/files-$1-$2"
  mkdir -p "$TMP" "$REPO"
  if [ "$1" = git ]; then git init -q -b develop "$REPO"; else VCS=$ALT; (cd "$REPO" && "$ALT" init >/dev/null 2>&1); fi
  cases "$2"
  echo "$pass $fail" > "$TMP/count"
}
for part in ${2:-own_work foreign_work refused_work refused_later unchanged_design}; do
  backends=""
  [ "$ONLY" = alt ] || backends="git"
  { [ "$ONLY" = git ] || [ -z "$ALT" ]; } || backends="$backends alt"
  for backend in $backends; do (one "$backend" "$part") > "$TMP/$backend-$part.out" 2>&1 & done
  wait
  for backend in $backends; do
    cat "$TMP/$backend-$part.out"
    read -r passed failed < "$TMP/files-$backend-$part/count" || { passed=0 failed=1; echo "FAIL $backend: $part did not end"; }
    pass=$((pass + passed)) fail=$((fail + failed))
  done
done

echo "step_branch_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
