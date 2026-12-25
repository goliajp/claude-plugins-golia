#!/usr/bin/env bash
# A code review whose findings are all about wording: it does not count towards a redesign, the kernel compares the
# commit that answers it with the reviewed one, and a change of code needs another review. One run on a git repository
# and one on a native alt repository.
#
# usage: review_wording_self_test.sh [git|alt]   one of the two only, so that they can run side by side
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
    ROTATION_PROJECT_DIR="$REPO" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null "$@"
}
step_cmd() { (cd "$REPO" && run bash "$BIN/step.sh" "$@" 2>&1); }
event() { run bash "$BIN/event.sh" "$@" 2>&1; }
num() { grep -c "\"kind\":\"$1\"" "$STATE/events.jsonl"; }
# has <label> <exit code> <text> <command...>: the command ends with that code and says the text
has() {
  local label="$BACKEND: $1" want=$2 text=$3 out rc
  shift 3
  out=$("$@"); rc=$?
  case "$rc:$out" in "$want:"*"$text"*) eq "$label" yes yes ;; *) eq "$label" "$rc:$out" "${want}:…${text}…" ;; esac
}
# commit <message>: the working tree as a new commit; its id is in SHA
commit() { (cd "$REPO" && "$VCS" add . && "$VCS" commit -m "$1") >/dev/null 2>&1; SHA=$(cd "$REPO" && "$VCS" rev-parse HEAD); }
# source_file <number> <comment>: a file with one line of comment and one of code
source_file() { printf '// the comment says %s\nfn a() -> u32 { %s }\n' "$2" "$1" > "$REPO/a.rs"; }
new_step() { step_cmd add "$1" --class general "work on $1" >/dev/null && step_cmd start "$1" >/dev/null || eq "$BACKEND: step $1" fail ok; }

# stopped <reviewer>: the hook sees a Claude reviewer end, which confirms its verdict
stopped() {
  local who=$1
  printf '{"type":"assistant","effort":"medium","message":{"role":"assistant","model":"claude-opus-5-6","content":[{"type":"text","text":"x"}]}}\n' > "$TMP/agent-a-$who.jsonl"
  printf '{"toolUseId":"%s"}\n' "$who" > "$TMP/agent-a-$who.meta.json"
  printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"a-%s","agent_type":"rotation:reviewer","agent_transcript_path":"%s","background_tasks":[]}\n' \
    "$who" "$TMP/agent-a-$who.jsonl" | run bash "$BIN/subagent_stop_hook.sh" >/dev/null 2>&1
}
# review <family> <step> <reviewer> <pass|fail> <points> [key=value ...]: a verdict on $SHA by a registered reviewer.
# a Claude one goes through the hooks: its dispatch, and the check at its stop that makes its verdict count
review() {
  local family=$1 step=$2 who=$3 result=$4 points=$5
  shift 5
  [ "$family" = codex ] || printf '{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"rotation:reviewer","description":"%s#1 review","prompt":"fixture"}}\n' \
    "$who" "$step" | run bash "$BIN/dispatch_hook.sh" >/dev/null 2>&1 || return 9
  event agent.start "agent.name=$who" "agent.id=a-$who" agent.role=reviewer "agent.review.dispatch=$who" \
    "agent.review.family=$family" agent.review.type=reviewer "agent.review.step=$step" agent.review.attempt=int:1 >/dev/null || return 9
  [ "$family" = codex ] || [ -n "${LATE:-}" ] || stopped "$who" || return 9
  event review.result "review.step=$step" review.try=int:1 "review.reviewer=a-$who" "review.dispatch=$who" \
    "review.verdict=$result" "review.points=int:$points" "review.sha=$SHA" "$@"
}
clearance() {
  event agent.start "agent.name=$2" "agent.id=$2" agent.role=reviewer "agent.review.dispatch=$2" agent.review.family=codex \
    agent.review.type=reviewer-plan "agent.review.step=$1" agent.review.attempt=int:1 >/dev/null || return 9
  event design.review "design.step=$1" design.try=int:1 "design.reviewer=$2" "design.dispatch=$2" design.verdict=pass design.points=int:0
}
W=review.categories=list:wording
changes() { printf '%s' "$1" > "$TMP/changes.json"; }
ONE='[{"finding":1,"before":"one","after":"two"}]'
reword() { step_cmd reword "$1" "$2" --changes "$TMP/changes.json"; }

wording_cases() {
  mkdir -p "$STATE" "$REPO/.claude/rotation"
  printf 'r-wording\n' > "$STATE/rotation.current"
  : > "$TMP/conf"
  printf '.claude/\n' > "$REPO/.gitignore"
  source_file 1 zero
  commit 'feat: seed'
  run bash "$BIN/manager_log.sh" start >/dev/null || { eq "$BACKEND: manager log" fail ok; return; }
  changes "$ONE"
  not_counted_cases
  code_cases
  record_cases
  earlier_cases
  late_cases
  clearance_cases
  two_reviewer_cases
  two_reviewers_cleared_cases
  included_cases
}

not_counted_cases() {
  new_step s1
  source_file 1 one; commit 'feat: the fisrt one'
  has 'a Claude reviewer writes the category' 0 'does not count towards a redesign' review claude s1 c1 fail 1 $W
  has 'a Codex reviewer writes the category' 0 'does not count towards a redesign' review codex s1 x1 fail 1 $W
  has 'a third review of wording' 0 'does not count' review claude s1 c2 fail 2 "$W,wording"
  eq "$BACKEND: three reviews of wording alone return no step to design" "$(num step.redesign)" 0
  has 'the step cannot close before the changes are recorded' 2 'asks for wording changes' step_cmd done s1 "$SHA"
  has 'nor on a reading' 2 'asks for wording changes' step_cmd done s1 reading: 1
  reviewed=$SHA
  has 'the reviewed commit does not answer its own review' 2 'this is the reviewed commit' reword s1 "$reviewed"
  (cd "$REPO" && "$VCS" commit --amend -m 'feat: the fisrt one') >/dev/null 2>&1
  if [ "$(cd "$REPO" && "$VCS" rev-parse HEAD)" = "$reviewed" ]; then eq "$BACKEND: the amended commit has another id" no yes; fi
  has 'a new id for the same files and message is no change' 2 'neither a file nor the commit message changed' reword s1 HEAD
  source_file 1 two; commit 'feat: the first one'
  has 'a change is recorded for each finding' 2 'no change is recorded for finding 2 of 2' reword s1 "$SHA"
  changes '[{"finding":1,"before":"one","after":"two"},{"finding":2,"before":"fisrt","after":"first"}]'
  has 'a comment and the commit message changed: recorded' 0 'step: reword s1' reword s1 "$SHA"
  has 'another commit does not borrow the record' 2 'asks for wording changes' step_cmd done s1 "$reviewed"
  has 'the arbiter asks for no retry, and for no further review' 0 'ARBITER wait step=s1 try=1 reason=no check on its commit (' step_cmd done s1 "$SHA"
  eq "$BACKEND: the record names the review and both commits" "$(python3 - "$STATE/events.jsonl" "$reviewed" "$SHA" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
step = next(r["step"] for r in rows if r["kind"] == "step.reword")
review = [r["id"] for r in rows if r["kind"] == "review.result"][-1]
print((step["review"], step["reviewed"], step["sha"]) == (review, *sys.argv[2:]), len(step["changes"]))
PY
)" "True 2"
  changes "$ONE"
}

code_cases() {
  local before
  before=$(num step.redesign)
  new_step k1
  source_file 1 one; commit 'feat: k1'
  review codex k1 k1-a fail 1 $W >/dev/null
  source_file 2 two; commit 'feat: k1 reworded'
  has 'a change of code cannot be recorded as wording' 2 'a.rs: more than whole-line comments changed' reword k1 "$SHA"
  has 'nor can the step close on it' 2 'asks for wording changes' step_cmd done k1 "$SHA"
  has 'another review of the commit answers it' 0 'review.result' review codex k1 k1-b pass 0
  has 'then the step closes' 0 'step: done k1' step_cmd done k1 "$SHA"
  new_step k2
  has 'a finding without a category is code' 0 'review.result' review claude k2 k2-a fail 1
  has 'a word that is no category makes every finding code' 0 'every finding counts as code' review codex k2 k2-b fail 1 review.categories=list:typo
  eq "$BACKEND: two such reviews return the step to design" "$(num step.redesign)" "$((before + 1))"
  new_step k3
  review codex k3 k3-a fail 2 "$W,code" >/dev/null
  review codex k3 k3-b fail 1 $W >/dev/null
  eq "$BACKEND: one finding of code counts, a review of wording after it does not" "$(num step.redesign)" "$((before + 1))"
  has 'too few categories count as code' 0 'every finding counts as code' review claude k3 k3-c fail 2 $W
  eq "$BACKEND: the reviews of code on both sides of one of wording add up" "$(num step.redesign)" "$((before + 2))"
  has 'a held step takes no record' 2 'held for redesign' reword k3 "$SHA"
}

record_cases() {
  new_step r1
  has 'nothing to record without such a review' 2 'nothing to record' reword r1 "$SHA"
  source_file 2 one; printf 'x\n' > "$REPO/data.json"; commit 'feat: r1'
  review claude r1 r1-a fail 1 $W >/dev/null
  source_file 2 two; printf 'y\n' > "$REPO/data.json"; commit 'feat: r1 with data'
  has 'a file whose comments the kernel cannot tell' 2 'data.json: only the comments of Rust and Python files' reword r1 "$SHA"
  printf 'x\n' > "$REPO/data.json"; printf '# new\n' > "$REPO/new.md"; commit 'feat: r1 with a new file'
  has 'an added file' 2 'new.md: it was added' reword r1 "$SHA"
  rm -f "${REPO:?}/new.md"; chmod +x "$REPO/a.rs"; commit 'feat: r1 with another mode'
  has 'a changed mode' 2 'a.rs: it was added, removed, or changed its type or mode' reword r1 "$SHA"
  chmod -x "$REPO/a.rs"; commit 'feat: r1 comment only'
  has 'the kernel names the review, the caller cannot' 2 'assigned by the kernel' event step.reword step.id=r1 "step.sha=$SHA" "step.changes=raw:$ONE" step.review=x
  has 'the caller cannot supply the comparison' 2 "key 'wordingCheck' is reserved" event step.reword step.id=r1 "step.sha=$SHA" "step.changes=raw:$ONE" wordingCheck=x
  has 'the change that is left is wording' 0 'step: reword r1' reword r1 "$SHA"
  has 'a later review of wording needs its own record' 0 'does not count' review codex r1 r1-b fail 1 $W
  has 'so the old record does not close the step' 2 'asks for wording changes' step_cmd done r1 "$SHA"
}

# two reviews of wording on one commit: the last one is answered, the earlier one is named
earlier_cases() {
  local first
  new_step e1
  source_file 2 e1; commit 'feat: e1'
  review codex e1 e1-a fail 3 "$W,wording,wording" >/dev/null
  first=$(python3 -c 'import json, sys; print([r["id"] for r in map(json.loads, open(sys.argv[1])) if r["kind"] == "review.result"][-1])' "$STATE/events.jsonl")
  local note="earlier reviews of wording without a record of their changes ($first on commit ${SHA:0:9}, findings: 3)"
  review codex e1 e1-b fail 1 $W >/dev/null
  has 'a refused record names the earlier review' 2 "$note" reword e1 "$SHA"
  source_file 2 'e1 reworded'; commit 'feat: e1 reworded'
  has 'so does an accepted one' 0 "$note" reword e1 "$SHA"
  has 'and the step closes as before' 0 'step: done e1' step_cmd done e1 "$SHA"
  new_step e2
  review codex e2 e2-a fail 1 $W >/dev/null
  review codex e2 e2-b pass 0 >/dev/null
  review codex e2 e2-c fail 1 $W >/dev/null
  eq "$BACKEND: a review answered by a pass is not named" "$(reword e2 "$SHA" | grep -c 'earlier reviews')" 0
}

late_cases() {
  local before
  before=$(num step.redesign)
  new_step l1
  LATE=1 review claude l1 l1-a fail 1 $W >/dev/null
  has 'a verdict not confirmed yet holds nothing' 0 'step: done l1' step_cmd done l1 "$SHA"
  stopped l1-a
  eq "$BACKEND: confirmed later, it opens the step again and does not count" "$(num step.reopen) $(num step.redesign)" "1 $before"
  has 'and the step waits for the changes' 2 'asks for wording changes' step_cmd done l1 "$SHA"
}

clearance_cases() {
  new_step d1
  source_file 3 one; commit 'feat: d1'
  review codex d1 d1-a fail 1 >/dev/null
  review codex d1 d1-b fail 1 >/dev/null
  clearance d1 d1-design >/dev/null
  has 'an old commit reviewed again after the clearance' 0 'does not count' review codex d1 d1-c fail 1 $W
  source_file 3 two; commit 'feat: d1 reworded'
  has 'cannot be completed by wording' 2 'no new commit after the recorded design clearance' reword d1 "$SHA"
  source_file 4 one; commit 'feat: d1 redesigned'
  has 'the redesigned commit has only wording to change' 0 'does not count' review claude d1 d1-d fail 1 $W
  source_file 4 two; commit 'feat: d1 redesigned, reworded'
  has 'it is recorded' 0 'step: reword d1' reword d1 "$SHA"
  has 'and completes the step without another review' 0 'step: done d1' step_cmd done d1 "$SHA"
}

two_reviewer_cases() {
  local reviewed
  new_step t1
  source_file 5 one; commit 'feat: t1'; reviewed=$SHA
  review codex t1 t1-a fail 3 >/dev/null
  review codex t1 t1-b fail 1 $W >/dev/null
  source_file 5 two; commit 'feat: t1 reworded'
  has 'code, then wording: the finding of code still stands' 2 'has a finding of code on commit' reword t1 "$SHA"
  has 'nor can the step close' 2 'asks for wording changes' step_cmd done t1 "$SHA"
  has 'the arbiter names the finding of code' 0 'ARBITER retry-same step=t1 try=1 attempt=1 class=general tier=main rung=3 key=r-wording/-/t1/-/1/retry-same reason=review:fail(3)' \
    run bash "$BIN/arbiter.sh" --step t1
  SHA=$reviewed review codex t1 t1-c pass 0 >/dev/null
  SHA=$reviewed review codex t1 t1-d fail 1 $W >/dev/null
  has 'a pass of the same commit answers it' 0 'step: reword t1' reword t1 "$SHA"

  new_step t2
  source_file 6 one; commit 'feat: t2'; reviewed=$SHA
  review codex t2 t2-a fail 1 $W >/dev/null
  review codex t2 t2-b fail 3 >/dev/null
  source_file 6 two; commit 'feat: t2 reworded'
  has 'wording, then code: nothing to record' 2 'nothing to record' reword t2 "$SHA"
  has 'the step can be called done' 0 'reason=review:fail(3)' step_cmd done t2 "$SHA"

  new_step t3
  source_file 7 one; commit 'feat: t3'; reviewed=$SHA
  review codex t3 t3-a fail 1 $W >/dev/null
  source_file 7 two; commit 'feat: t3 reworded'
  has 'recorded before the finding of code comes' 0 'step: reword t3' reword t3 "$SHA"
  SHA=$reviewed review codex t3 t3-b fail 3 >/dev/null
  review codex t3 t3-c fail 1 $W >/dev/null
  source_file 7 three; commit 'feat: t3 reworded again'
  has 'it stands on the reworded commit too, whose code is the same' 2 'has a finding of code on commit' reword t3 "$SHA"
}

# cleared <step>: a step twice returned to design and cleared, then a commit to review
cleared() {
  new_step "$1"
  review codex "$1" "$1-a" fail 1 >/dev/null
  review codex "$1" "$1-b" fail 1 >/dev/null
  clearance "$1" "$1-design" >/dev/null
  source_file 8 "$1"; commit "feat: $1"; reviewed=$SHA
}

two_reviewers_cleared_cases() {
  local reviewed
  cleared c1
  review codex c1 c1-c fail 3 >/dev/null
  review codex c1 c1-d fail 1 $W >/dev/null
  source_file 8 'c1 reworded'; commit 'feat: c1 reworded'
  has 'after a clearance, code then wording' 2 'has a finding of code on commit' reword c1 "$SHA"
  has 'and the step does not close' 2 'asks for wording changes' step_cmd done c1 "$SHA"

  cleared c2
  review codex c2 c2-c fail 1 $W >/dev/null
  review codex c2 c2-d fail 3 >/dev/null
  source_file 8 'c2 reworded'; commit 'feat: c2 reworded'
  has 'after a clearance, wording then code' 2 'nothing to record' reword c2 "$SHA"
  has 'and the step does not close either' 2 'requires a fresh code review pass' step_cmd done c2 "$SHA"
  has 'nor on a reading' 2 'requires a fresh code review pass' step_cmd done c2 reading: 1

  cleared c3
  review codex c3 c3-c fail 1 $W >/dev/null
  source_file 8 'c3 reworded'; commit 'feat: c3 reworded'
  has 'after a clearance, wording recorded' 0 'step: reword c3' reword c3 "$SHA"
  review codex c3 c3-d fail 3 >/dev/null
  has 'a later finding of code on the recorded commit takes the record away' 2 'requires a fresh code review pass' step_cmd done c3 "$SHA"
}

# included <step> <file> <first line>: a review of wording, then a commit that changes only a comment of that file
included() {
  new_step "$1"
  printf '%s one\n' "$3" > "$REPO/$2"; commit "feat: $1"
  review codex "$1" "$1-a" fail 1 $W >/dev/null
  printf '%s two\n' "$3" > "$REPO/$2"; commit "feat: $1 reworded"
}

included_cases() {
  mkdir -p "$REPO/src" "$REPO/help" "$REPO/config" "$REPO/scripts" "$REPO/plain"
  included i1 scripts/r.py '# the comment says'
  has 'a Python file, nothing is embedded' 0 'step: reword i1' reword i1 "$SHA"
  printf 'macro_rules! page { ($p:literal) => { include_str!($p) } }\n' > "$REPO/src/mac.rs"
  printf 'page!("../help/usage.rs");\n' > "$REPO/src/lib.rs"
  included i2 help/usage.rs '// the comment says'
  has 'a file named to a macro of another file' 2 'help/usage.rs: a Rust file may compile its text in' reword i2 "$SHA"
  included i3 plain/more.rs '// the comment says'
  has 'a Rust file no string names' 0 'step: reword i3' reword i3 "$SHA"
  rm -f "${REPO:?}/src/mac.rs"
  printf 'static C: Dir = include_dir!("$CARGO_MANIFEST_DIR/config");\n' > "$REPO/src/lib.rs"
  included i8 src/other.rs '// the comment says'
  has 'a file beside the embedded directory' 0 'step: reword i8' reword i8 "$SHA"
  included i4 config/default.rs '// the comment says'
  has 'a file of an embedded directory' 2 'config/default.rs: a Rust file embeds a directory of this name' reword i4 "$SHA"
  included i5 config/default.toml '# the comment says'
  has 'a TOML file of an embedded directory' 2 'config/default.toml: only the comments of' reword i5 "$SHA"
  printf '#[derive(RustEmbed)]\n#[folder = "scripts/"]\nstruct Scripts;\n' > "$REPO/src/lib.rs"
  included i6 scripts/r.py '# the comment says'
  has 'a Python file when a Rust file embeds files' 2 'scripts/r.py: a Rust file of this commit compiles in' reword i6 "$SHA"
  printf 'macro_rules! dir { ($p:literal) => { include_dir!($p) } }\nstatic S: Dir = dir!("plain");\n' > "$REPO/src/lib.rs"
  included i9 plain/more.rs '// the comment says'
  has 'a directory handed over by a macro' 2 'plain/more.rs: a Rust file compiles in files whose names or directory' reword i9 "$SHA"
  local form=0 name
  for name in 'include_str!(concat!("../plain/", stringify!($n), "_impl.rs"))' \
              'include_str!(concat!("../plain/more_", "impl.rs"))' \
              'include_str!(std::concat!("../plain/", $n, "_impl.rs"))' \
              'page!(concat!("../plain/", stringify!(more), "_impl.rs"))'; do
    form=$((form + 1))
    printf 'macro_rules! page { ($p:expr) => { include_str!($p) } }\n' > "$REPO/src/mac.rs"
    printf 'macro_rules! m { ($n:tt) => { %s } }\n' "$name" > "$REPO/src/lib.rs"
    included "j$form" plain/more_impl.rs '// the comment says'
    has "an assembled name, $name" 2 'plain/more_impl.rs: a Rust file compiles in files whose names or directory' reword "j$form" "$SHA"
    has "and the step does not close, form $form" 2 'asks for wording changes' step_cmd done "j$form" "$SHA"
  done
  rm -f "${REPO:?}/src/mac.rs"
  printf 'macro_rules! m { ($n:tt) => { include!(concat!("../plain/", stringify!($n), "_impl.rs")); } }\n' > "$REPO/src/lib.rs"
  included j5 plain/more_impl.rs '// the comment says'
  has 'an assembled name of code' 0 'step: reword j5' reword j5 "$SHA"
  included i7 README.md 'the text says'
  has 'a document' 2 'README.md: only the comments of' reword i7 "$SHA"
}

if [ "${1:-git}" = git ]; then
  out=$(python3 "$HERE/fixtures/comment_lexer_cases.py" "$BIN" 2>&1); rc=$?
  eq "comments and code are told apart ($out)" "$rc" 0
  BACKEND=git VCS=git REPO="$TMP/git" STATE="$TMP/state-git"
  mkdir -p "$REPO" && git -C "$REPO" init -q -b develop
  wording_cases
fi
if [ "${1:-alt}" = alt ]; then
  if ALT=$(command -v alt); then
    BACKEND=alt VCS=$ALT REPO="$TMP/alt" STATE="$TMP/state-alt"
    mkdir -p "$REPO" && (cd "$REPO" && "$ALT" init . >/dev/null 2>&1)
    wording_cases
  else
    skip=1
    echo 'skip alt: not installed'
  fi
fi
echo "review_wording_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
