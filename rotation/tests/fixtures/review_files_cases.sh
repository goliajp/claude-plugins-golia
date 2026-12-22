# shellcheck shell=bash
# code <step> <reviewer> <verdict> <path,path>: a code review of files that are in no commit, at the current HEAD
code() { local step=$1 who=$2 result=$3 files=$4; shift 4; verdict review "$step" "$who" "$result" review.sha=HEAD "review.files=list:$files" "$@"; }
# cleared <step> <path>: two failed reviews of <path>, the second of content "two", then a design clearance
cleared() {
  new_step "$1"
  echo one > "$REPO/$2"
  recorded "$BACKEND: $1: first failed review" code "$1" "$1-f1" fail "$2"
  echo two > "$REPO/$2"
  recorded "$BACKEND: $1: second failed review" code "$1" "$1-f2" fail "$2"
  recorded "$BACKEND: $1: design clearance" verdict design "$1" "$1-d" pass
}
next_round() {
  run bash "$BIN/event.sh" rotation.end "next=$1" trigger=hook >/dev/null || eq "$BACKEND: round $1" fail ok
  printf '%s\n' "$1" > "$STATE/rotation.current"
}
same='same content as in a review recorded before'

review_files_cases() {
  mkdir -p "$STATE" "$REPO/.claude/rotation" "$REPO/job"
  printf 'r-files\n' > "$STATE/rotation.current"
  : > "$TMP/conf"
  (cd "$REPO" && printf '.claude/\njob/\n' > .gitignore && echo a > a && "$VCS" add .gitignore a \
    && "$VCS" commit -m 'chore: seed') >/dev/null 2>&1
  run bash "$BIN/manager_log.sh" start >/dev/null || { eq "$BACKEND: manager log" fail ok; return; }

  same_commit_cases
  recorded_commit_cases
  listing_cases
  missing_baseline_cases
  lineage_cases
}

same_commit_cases() {
  local f=job/build.sh
  cleared job $f
  denied "$BACKEND: a new review of the content reviewed last is refused after clearance" "$same" code job same-last pass $f
  echo one > "$REPO/$f"
  denied "$BACKEND: a new review of content an earlier review failed is refused after clearance" "$same" code job same-first pass $f
  mv "$REPO/$f" "$REPO/job/moved.sh"
  denied "$BACKEND: the same content at another path is refused" "$same" code job same-moved pass job/moved.sh
  mv "$REPO/job/moved.sh" "$REPO/$f"
  echo three > "$REPO/$f"
  denied "$BACKEND: without review.files the old commit is still refused" 'commit after' verdict review job bare pass review.sha=HEAD
  denied "$BACKEND: no completion before the new review" 'fresh code review pass' step_cmd done job HEAD
  recorded "$BACKEND: a review of changed files at the same commit is recorded after clearance" code job new pass $f
  echo four > "$REPO/$f"
  denied "$BACKEND: files changed after the pass cannot complete the step" 'changed after their code review' step_cmd done job HEAD
  echo three > "$REPO/$f"
  recorded "$BACKEND: the reviewed content completes the step" quiet step_cmd done job HEAD
}
quiet() { "$@" >/dev/null 2>&1; }

# the reviewed commit is a descendant of the round's head, and was recorded before the clearance
recorded_commit_cases() {
  local f=job/side.sh side seed main
  main=$("$VCS" -C "$REPO" rev-parse --abbrev-ref HEAD)
  seed=$("$VCS" -C "$REPO" rev-parse HEAD)
  (cd "$REPO" && "$VCS" checkout -b side && echo b > b && "$VCS" add b && "$VCS" commit -m 'chore: side') >/dev/null 2>&1
  side=$("$VCS" -C "$REPO" rev-parse HEAD)
  (cd "$REPO" && "$VCS" checkout "$main") >/dev/null 2>&1
  eq "$BACKEND: the side commit is not the round's head" "$([ "$side" != "$seed" ] && "$VCS" -C "$REPO" rev-parse HEAD)" "$seed"
  new_step side
  echo one > "$REPO/$f"
  recorded "$BACKEND: side: first failed review" verdict review side s-f1 fail "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: side: second failed review" verdict review side s-f2 fail "review.sha=$side" review.files=list:$f
  run bash "$BIN/event.sh" agent.start agent.name=s-old agent.id=s-old agent.role=reviewer agent.review.dispatch=s-old \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=side agent.review.attempt=int:1 >/dev/null
  recorded "$BACKEND: side: design clearance" verdict design side s-d pass
  denied "$BACKEND: a recorded commit without review.files is refused" 'already recorded before' verdict review side s-bare pass "review.sha=$side"
  denied "$BACKEND: a recorded commit with the same content is refused" "$same" verdict review side s-same pass "review.sha=$side" review.files=list:$f
  echo two > "$REPO/$f"
  denied "$BACKEND: a reviewer dispatched before clearance cannot pass changed files" 'dispatch predates' \
    run bash "$BIN/event.sh" review.result review.step=side review.try=int:1 review.reviewer=s-old review.dispatch=s-old \
    review.verdict=pass review.points=int:0 "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: a recorded commit with changed files is recorded" verdict review side s-new pass "review.sha=$side" review.files=list:$f
  recorded "$BACKEND: that commit completes the step" quiet step_cmd done side "$side"
}

listing_cases() {
  mkdir -p "$REPO/job/dir"
  echo x > "$REPO/job/dir/x"
  cleared listing job/listed
  echo three > "$REPO/job/other"
  denied "$BACKEND: an earlier file that still exists cannot be left out" 'leaves out job/listed' code listing l-out pass job/other
  denied "$BACKEND: one more file does not make the old content new" "$same" code listing l-more pass job/listed,job/other
  denied "$BACKEND: a missing file is refused" 'no file or directory job/none' code listing l-none pass job/none
  denied "$BACKEND: a file of the commit is refused" 'is in the reviewed commit' code listing l-tracked pass a
  denied "$BACKEND: the whole project is refused" 'holds the whole project' code listing l-root pass .
  denied "$BACKEND: review.files must be a list" 'is a list of paths' verdict review listing l-str pass review.sha=HEAD review.files=job/listed
  denied "$BACKEND: the kernel's mark cannot be supplied" 'assigned by the kernel' code listing l-basis pass job/listed review.contentBasis=x
  new_step below
  (cd "$REPO/job" && env -u ROTATION_PROJECT_DIR -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" \
    ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null bash "$BIN/event.sh" agent.start agent.name=below agent.id=below \
    agent.role=reviewer agent.review.dispatch=below agent.review.family=codex agent.review.type=reviewer \
    agent.review.step=below agent.review.attempt=int:1 >/dev/null 2>&1
   env -u ROTATION_PROJECT_DIR -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" \
    ROTATION_CONF="$TMP/conf" ROTATION_PROJECT_SH=/dev/null bash "$BIN/event.sh" review.result review.step=below \
    review.try=int:1 review.reviewer=below review.dispatch=below review.verdict=fail review.points=int:1 review.sha=HEAD \
    review.files=list:job/listed >/dev/null 2>&1)
  eq "$BACKEND: paths are read from the project directory, called from below it" "$?" 0
  new_step dir
  recorded "$BACKEND: a failed review of a directory" code dir dir-f1 fail job/dir
  recorded "$BACKEND: a second one" code dir dir-f2 fail "$REPO/job/dir"
  recorded "$BACKEND: dir: design clearance" verdict design dir dir-d pass
  denied "$BACKEND: an unchanged directory is refused" "$same" code dir dir-same pass ./job/dir
  echo y > "$REPO/job/dir/y"
  recorded "$BACKEND: a file added to the directory is a change" code dir dir-new pass job/dir
}

missing_baseline_cases() {
  new_step blind
  echo one > "$REPO/job/blind"
  recorded "$BACKEND: blind: first failed review" verdict review blind b-f1 fail review.sha=HEAD
  recorded "$BACKEND: blind: second failed review" verdict review blind b-f2 fail review.sha=HEAD
  recorded "$BACKEND: blind: design clearance" verdict design blind b-d pass
  denied "$BACKEND: with no content recorded before clearance a change is not shown" 'recorded no review.files' code blind b-new pass job/blind
}

# a held step's earlier reviews are in the round it was carried from, a split child's are its parent's
lineage_cases() {
  local f=job/held
  for id in held parent; do
    cleared $id $f
    recorded "$BACKEND: $id: third failed review" code $id $id-f3 fail $f
    recorded "$BACKEND: $id: fourth failed review" code $id $id-f4 fail $f
  done
  next_round "r-files-2"
  printf 'new plan\n' > "$TMP/plan.md"
  recorded "$BACKEND: the carried step gets a new plan" quiet step_cmd rule held change-plan --plan "$TMP/plan.md" --reason redesign
  recorded "$BACKEND: held: design clearance" verdict design held h-d pass
  denied "$BACKEND: content reviewed in the round before is refused" "$same" code held h-same pass $f
  recorded "$BACKEND: the carried parent is split" quiet step_cmd rule parent split --into child-a,child-b --reason narrower
  next_round "r-files-3"
  recorded "$BACKEND: a split child is added a round later" quiet step_cmd add child-a --class general --from parent work
  recorded "$BACKEND: child: design clearance" verdict design child-a c-d pass
  denied "$BACKEND: content reviewed under the parent is refused" "$same" code child-a c-same pass $f
  echo five > "$REPO/$f"
  recorded "$BACKEND: changed content of the child is recorded" code child-a c-new pass $f
}
