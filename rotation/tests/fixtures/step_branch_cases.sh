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

foreign_work() {
  same_content_cases
  binary_cases
  same_files_cases
  trunk_cases
  other_step_cases
  round_head_cases
  merged_cases
  base_cases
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
