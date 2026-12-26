# shellcheck shell=bash
# Commits that are on a step's branch without being its new work: the old content under another id, what others landed,
# another step's commits, what the branch held at the clearance. Sourced by step_branch_self_test.sh.

vcs() { (cd "$REPO" && "$VCS" "$@") >/dev/null 2>&1 || eq "$VCS $*" fail ok; }
# content <file> <text>: one commit that puts the text in the file; prints its id
content() { mkdir -p "$REPO/$(dirname "$1")"; printf '%b' "$2" > "$REPO/$1"; vcs add "$1"; vcs commit -m "feat: $1"; id HEAD; }
# returned <step>: two failed reviews of the head of its branch w/<step>, then a design clearance
returned() {
  local step=$1 head
  head=$(id "w/$step")
  recorded "$step: first failed review" code "$step" "$step-f1" fail "$head" "${@:2}"
  recorded "$step: second failed review" code "$step" "$step-f2" fail "$head" "${@:2}"
  recorded "$step: design clearance" verdict design "$step" "$step-d" pass
}
# begun <step> [start]: the step, started on a branch of its own
begun() { on -b "w/$1" "${2:-$TRUNK}"; on round; new_step "$1" --branch "w/$1"; on "w/$1"; }
landed() { on "$TRUNK"; commit "$1"; on round; }
old='changes nothing against'

followed() { # <label> <step> <reviewer> <commit>: refused with a command; the command, then the same pass
  local out cmd
  out=$(code "$2" "$3" pass "$4" 2>&1)
  cmd=$(printf '%s' "$out" | sed -n 's/.*: step\.sh \(branch [^ ]* --branch [^ ;]*\).*/\1/p')
  eq "$1: the refusal names a command" "$([ -n "$cmd" ] && echo yes || echo "$out")" yes
  # shellcheck disable=SC2086  # the words of the command
  recorded "$1: the command is taken" step_cmd $cmd
  recorded "$1: then the pass is" code "$2" "$3-2" pass "$4"
}
# unhelped <label> <step> <reviewer> <commit>: refused without a command that would be refused as well
unhelped() {
  local out rc
  out=$(code "$2" "$3" pass "$4" 2>&1); rc=$?
  eq "$1" "$rc $(printf '%s' "$out" | grep -c -- "$old") $(printf '%s' "$out" | grep -c 'step.sh branch')" "2 1 0"
}

foreign_work() {
  landed_cases
  early_cases
  same_content_cases
  binary_cases
  same_files_cases
  trunk_cases
  other_step_cases
  round_head_cases
  merged_cases
  base_cases
}

# old content on the trunk or on the round's branch, others' commits below it
landed_cases() {
  local first last made
  # two commits, rebased and landed by fast-forward
  begun ff; commit ff >/dev/null; commit ff2 >/dev/null; on round
  returned ff
  landed ff.other >/dev/null
  on w/ff; vcs rebase "$TRUNK"; made=$(id HEAD); on "$TRUNK"; vcs merge --ff-only w/ff; on round
  unhelped "a rebased commit landed on the trunk is refused" ff ff-landed "$made"
  recorded "ff: it is recorded by its id" step_cmd branch ff --branch "$made"
  denied "ff: it stays refused" "$old" code ff ff-landed2 pass "$made"
  denied "ff: nor does it close the step" "fresh code review pass" step_cmd done ff "$made"
  on w/ff; vcs commit --allow-empty -m 'chore: nothing'; last=$(id HEAD); on "$TRUNK"; vcs merge --ff-only w/ff; on round
  recorded "ff: the empty commit on top is recorded" step_cmd branch ff --branch "$last"
  denied "an empty commit landed on top is refused" "$old" code ff ff-empty pass "$last"
  on w/ff; made=$(commit ff2); on "$TRUNK"; vcs merge --ff-only w/ff; on round
  followed "a new line landed by fast-forward" ff ff-new "$made"
  recorded "ff: the pass closes the step" step_cmd done ff "$made"
  # squashed into the trunk
  begun sq; content sq.a 'a\n' >/dev/null; content sq.b 'b\n' >/dev/null; on round
  returned sq
  landed sq.other >/dev/null
  on "$TRUNK"; printf 'a\n' > "$REPO/sq.a"; printf 'b\n' > "$REPO/sq.b"; vcs add sq.a sq.b; vcs commit -m 'feat: squashed'; made=$(id HEAD); on round
  unhelped "a branch squashed into the trunk is refused" sq sq-landed "$made"
  recorded "sq: it is recorded by its id" step_cmd branch sq --branch "$made"
  denied "sq: it stays refused" "$old" code sq sq-landed2 pass "$made"
  on "$TRUNK"; on -b sq.new "$made~1"
  printf 'a\n' > "$REPO/sq.a"; printf 'b\nc\n' > "$REPO/sq.b"; vcs add sq.a sq.b; vcs commit -m 'feat: squashed'; made=$(id HEAD); on round
  landed_at "$made"
  followed "a squash with one more line" sq sq-new "$made"
  recorded "sq: the pass closes the step" step_cmd done sq "$made"
  # picked, then squashed, onto the round's branch
  begun pick; content pick.a 'a\n' >/dev/null; first=$(content pick.b 'b\n'); on round
  returned pick
  commit pick.other >/dev/null
  vcs cherry-pick "$first"
  unhelped "a commit picked onto the round's branch is refused" pick pick-old "$(id HEAD)"
  denied "pick: it does not close the step" "fresh code review pass" step_cmd done pick "$(id HEAD)"
  recorded "pick: a new line there gets its pass" code pick pick-new pass "$(commit pick.b)"
  begun squash; content squash.a 'a\n' >/dev/null; content squash.b 'b\n' >/dev/null; on round
  returned squash
  commit squash.other >/dev/null
  printf 'a\n' > "$REPO/squash.a"; printf 'b\n' > "$REPO/squash.b"; vcs add squash.a squash.b; vcs commit -m 'feat: squashed'
  unhelped "a branch squashed onto the round's branch is refused" squash squash-old "$(id HEAD)"
  printf 'c\n' >> "$REPO/squash.b"; vcs add squash.b; vcs commit --amend -m 'feat: squashed'
  recorded "the squash with one more line gets its pass" code squash squash-new pass "$(id HEAD)"
  recorded "squash: the pass closes the step" step_cmd done squash "$(id HEAD)"
}
# the trunk at another commit, as after a push that replaced its head
landed_at() { on "$TRUNK"; vcs reset --hard "$1"; on round; }

# a commit made on top of the step's branch before the clearance, on it only after
early_cases() {
  local early made
  begun soon; commit soon >/dev/null
  on -b soon.next w/soon; early=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commit soon); on round
  returned soon
  on w/soon; vcs merge --ff-only soon.next; on round
  denied "a commit made before the clearance is refused on the branch it came to later" "commit --amend --no-edit" code soon soon-early pass "$early"
  on w/soon; vcs commit --amend -m 'feat: soon'; made=$(id HEAD); on round
  recorded "amended once it gets its pass" code soon soon-pass pass "$made"
  recorded "soon: the pass closes the step" step_cmd done soon "$made"
}

same_content_cases() {
  local first made
  begun same; content same.a 'a\nb\nc\n' >/dev/null; first=$(content same.b 'one\n'); on round
  returned same
  on w/same; vcs commit --amend -m 'feat: reworded'; made=$(id HEAD); on round
  denied "an amend that only rewords is refused" "$old" code same same-amend pass "$made"
  recorded "same: the branch is recorded again" step_cmd branch same --branch w/same
  denied "a reworded commit is refused on a branch recorded by hand too" "$old" code same same-amend2 pass "$made"
  denied "it does not close the step" "fresh code review pass" step_cmd done same "$made"
  on w/same; vcs commit --allow-empty -m 'chore: nothing'; made=$(id HEAD); on round
  denied "an empty commit on top is refused" "$old" code same same-empty pass "$made"
  landed same.other >/dev/null
  on w/same; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  denied "a merge of the trunk without a new line is refused" "$old" code same same-merge pass "$made"
  on -B w/same "$first"; vcs rebase "$TRUNK"; made=$(id HEAD); on round
  eq "the rebase changed the tree" "$([ "$(id "$made^{tree}")" = "$(id "$first^{tree}")" ] || echo yes)" yes
  denied "a rebase without a new line is refused" "$old" code same same-rebase pass "$made"
  on -B w/same "$TRUNK"; vcs cherry-pick "$first~1"; vcs cherry-pick "$first"; made=$(id HEAD); on round
  denied "a branch made again by cherry-pick is refused" "$old" code same same-pick pass "$made"
  on -B w/same "$TRUNK"; content same.a 'a\nb\nc\n' >/dev/null; printf 'one\n' > "$REPO/same.b"; vcs add same.b
  vcs commit --amend -m 'feat: squashed'; made=$(id HEAD); on round
  denied "the same change squashed into one commit is refused" "$old" code same same-squash pass "$made"
  on w/same; content same.b 'one\ntwo\n' >/dev/null; vcs commit --amend -m 'feat: new'; made=$(id HEAD); on round
  denied "a base the rebase left behind is named with the command" "step.sh branch same --branch w/same" code same same-base pass "$made"
  recorded "same: the branch is recorded after the rebase" step_cmd branch same --branch w/same
  recorded "one new line after the rebase gets its pass" code same same-pass pass "$made"
  recorded "same: the pass closes the step" step_cmd done same "$made"
}

binary_cases() {
  local made
  begun blob; content blob.bin 'x\0one' >/dev/null; on round
  returned blob
  landed blob.other >/dev/null
  on w/blob; vcs rebase "$TRUNK"; made=$(id HEAD); on round
  denied "a rebased binary file without a change is refused" "$old" code blob blob-same pass "$made"
  on w/blob; printf 'x\0two' > "$REPO/blob.bin"; vcs add blob.bin; vcs commit --amend -m 'feat: blob'; made=$(id HEAD); on round
  recorded "a binary file with new content gets its pass" code blob blob-pass pass "$made"
}

same_files_cases() {
  local made list=review.files=list:.claude/job2/f
  mkdir -p "$REPO/.claude/job2"; echo one > "$REPO/.claude/job2/f"
  begun kept; commit kept >/dev/null; on round
  returned kept "$list"
  on w/kept; vcs commit --amend -m 'feat: reworded'; made=$(id HEAD); on round
  denied "a reworded commit with unchanged files is refused" "same content" code kept kept-same pass "$made" "$list"
  echo two > "$REPO/.claude/job2/f"
  recorded "a reworded commit with changed files gets its pass" code kept kept-pass pass "$made" "$list"
  recorded "kept: the pass closes the step" step_cmd done kept "$made"
}

trunk_cases() {
  local side foreign made first
  begun up; first=$(commit up); on round
  returned up
  on -b side "$TRUNK"; side=$(commit side.part); on "$TRUNK"; vcs merge --no-ff -m 'merge: side' side; on round
  foreign=$(landed foreign)
  on w/up; vcs merge --no-edit "$TRUNK"; on round
  denied "a trunk commit brought in by a merge is refused" "by a merge" code up up-merged pass "$foreign"
  on -B w/up "$first"; commit up >/dev/null; vcs rebase "$TRUNK"; made=$(id HEAD); on round
  denied "a trunk commit under a rebased branch is refused" "is a commit of $TRUNK" code up up-rebased pass "$foreign"
  denied "a commit merged into the trunk is refused" "by a merge" code up up-side pass "$side"
  recorded "up: the branch is recorded again" step_cmd branch up --branch w/up
  denied "the trunk commit stays refused" "commit after the recorded design clearance" code up up-again pass "$foreign"
  recorded "the rebased commit with a new line gets its pass" code up up-pass pass "$made"
  recorded "up: the pass closes the step" step_cmd done up "$made"
}

other_step_cases() {
  local theirs made
  begun theirs; commit theirs >/dev/null; on round
  begun mine; commit mine >/dev/null; on round
  returned mine
  on w/theirs; theirs=$(commit theirs); on round
  denied "the branch of another step is not recorded" "is recorded for step theirs" step_cmd branch mine --branch w/theirs
  denied "nor is a commit on it" "is recorded for step theirs" step_cmd branch mine --branch "$theirs"
  on w/mine; commit mine >/dev/null; vcs rebase w/theirs; made=$(id HEAD); on round
  denied "a commit of the other step under a rebased branch is refused" "recorded for step theirs" code mine mine-theirs pass "$theirs"
  recorded "the step's own commit on top gets its pass" code mine mine-pass pass "$made"
  recorded "mine: the pass closes the step" step_cmd done mine "$made"
  # one branch for two steps, one after the other
  new_step next --branch w/theirs
  on w/theirs; made=$(commit theirs); on round
  returned_at next "$made"
  on w/theirs; made=$(commit theirs); on round
  denied "a commit on a branch two steps share is refused" "recorded for step theirs" code next next-shared pass "$made"
  recorded "the first step's last commit is recorded" step_cmd branch theirs --branch "$theirs"
  recorded "then the second step gets its pass" code next next-pass pass "$made"
}
returned_at() {
  recorded "$1: first failed review" code "$1" "$1-f1" fail "$2"
  recorded "$1: second failed review" code "$1" "$1-f2" fail "$2"
  recorded "$1: design clearance" verdict design "$1" "$1-d" pass
}

# the branch leaves the head of the round's tree, and the tree stays there until the clearance
round_head_cases() {
  local early head stray made
  begun top round; early=$(commit top); commit top >/dev/null; on round
  recorded "top: first failed review" code top top-f1 fail "$early"
  recorded "top: second failed review" code top top-f2 fail "$early"
  on w/top; head=$(commit top); on round
  recorded "top: design clearance" verdict design top top-d pass
  denied "the unreviewed head at the clearance is refused" "already there at the clearance" code top top-head pass "$head"
  denied "an unreviewed commit before it is refused" "history the step had" code top top-early pass "$head~1"
  on -b stray round; stray=$(commit stray); on round
  denied "a branch nobody recorded is refused" "is not on the step's branch w/top" code top top-stray pass "$stray"
  on w/top; made=$(commit top); on round
  recorded "a new commit on the branch gets its pass" code top top-pass pass "$made"
  # not begun at the clearance: the branch is recorded all the same
  begun bare round; on round
  recorded "bare: first failed review" code bare bare-f1 fail "$(id round)"
  recorded "bare: second failed review" code bare bare-f2 fail "$(id round)"
  recorded "bare: design clearance" verdict design bare bare-d pass
  denied "bare: a branch nobody recorded is refused" "is not on the step's branch w/bare" code bare bare-stray pass "$stray"
  on w/bare; commit bare >/dev/null; on round; vcs merge --no-ff -m 'merge: bare' w/bare
  recorded "the merge into the round's tree gets its pass" code bare bare-pass pass "$(id HEAD)"
  recorded "bare: the pass closes the step" step_cmd done bare "$(id HEAD)"
}

merged_cases() {
  local made
  begun gone; commit gone >/dev/null; on round
  returned gone
  older_kernel
  on w/gone; made=$(commit gone); on "$TRUNK"; vcs merge --no-ff -m 'merge: gone' w/gone; on w/gone; vcs merge --ff-only "$TRUNK"; on round
  recorded "gone: the merged branch is recorded afterwards" step_cmd branch gone --branch "$made"
  denied "the merge commit of the trunk is refused" "is not on the step's branch" code gone gone-merge pass "$(id "$TRUNK")"
  recorded "a commit merged into the trunk gets its pass" code gone gone-pass pass "$made"
  recorded "gone: the pass closes the step" step_cmd done gone "$made"
  begun fast; commit fast >/dev/null; on round
  returned fast
  on w/fast; made=$(commit fast); on "$TRUNK"; vcs merge --no-ff -m 'merge: fast' w/fast; on w/fast; vcs merge --ff-only "$TRUNK"; on round
  recorded "a merged commit counts when its branch followed the trunk" code fast fast-pass pass "$made"
}

base_cases() {
  local made
  on -b w/begin "$TRUNK"; commit begin >/dev/null; on round
  new_step begin --branch w/begin
  returned begin
  on w/begin; made=$(commit begin --amend); on round
  denied "a base that was amended away is named with the command" "step.sh branch begin --branch w/begin" code begin begin-base pass "$made"
  recorded "begin: the branch is recorded again" step_cmd branch begin --branch w/begin
  recorded "then the amended commit gets its pass" code begin begin-pass pass "$made"
  # no review yet: the base is where the branch left the trunk, not its head
  new_step fresh
  on -b w/fresh "$TRUNK"; commit fresh >/dev/null; made=$(commit fresh); on round
  recorded "fresh: a branch with commits is recorded" step_cmd branch fresh --branch w/fresh
  eq "its base is where it left the trunk" "$(last fresh)" "registered:w/fresh:$(id "$TRUNK"):$made"
}
