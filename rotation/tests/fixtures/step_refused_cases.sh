# shellcheck shell=bash
# A change that was refused, made again by other means: on another step's branch, on one nobody recorded, through a
# merge, after the clearance. And what a review has to say to pass it all the same. Sourced by step_branch_self_test.sh
# after step_branch_cases.sh.

turn=0
# stays <label> <step> <commit> [key=value ...]: no pass, and the step is not finished
stays() {
  turn=$((turn + 1))
  denied "$1" "$old" code "$2" "$2-n$turn" pass "$3" "${@:4}"
  denied "$1: it does not close the step" "fresh code review pass" step_cmd done "$2" "$3"
}
# passes <label> <step> <commit> [key=value ...]
passes() {
  turn=$((turn + 1))
  recorded "$1" code "$2" "$2-n$turn" pass "$3" "${@:4}"
  recorded "$1: it closes the step" step_cmd done "$2" "$3"
}
again_at() { recorded "$1: the branch is recorded again" step_cmd branch "$1" --branch "w/$1"; }
two_files() { # <step>: one commit with two files
  printf 'a\n' > "$REPO/$1.a"; printf 'b\n' > "$REPO/$1.b"; vcs add "$1.a" "$1.b"; vcs commit -m "feat: $1"; id HEAD
}
squashed_onto() { vcs reset --soft "$1"; vcs commit -m 'feat: squashed'; id HEAD; }

refused_work() {
  begun dep; commit dep >/dev/null; on round
  on -b feature/x "$TRUNK"; commit fx >/dev/null; on round
  on -b feature/y "$TRUNK"; commit fy >/dev/null; on round
  other_branch_cases
  stacked_cases
  joined_cases
  nothing_new_cases
}

refused_later() {
  on -b feature/x "$TRUNK"; commit fx >/dev/null; on round
  since_cases
  since_files_cases
  stated_files_cases
  named_cases
  hint_cases
  accepted_cases
  worded_cases
}

other_branch_cases() {
  local first last made
  begun st1; commit st1 >/dev/null; on round; returned st1
  on w/st1; vcs rebase w/dep; made=$(id HEAD); on round
  stays "a refused commit rebased onto another step's branch" st1 "$made"
  begun st2; commit st2 >/dev/null; on round; returned st2
  on w/st2; vcs merge --no-ff -m 'merge: dep' w/dep; made=$(id HEAD); on round
  stays "a refused commit with another step's branch merged in" st2 "$made"
  begun st3; commit st3 >/dev/null; on round; returned st3
  on w/st3; vcs rebase feature/x; made=$(id HEAD); on round
  stays "a refused commit rebased onto a branch nobody recorded" st3 "$made"
  on w/st3; made=$(commit st3); on round
  passes "a new line on top of it" st3 "$made"
  begun st4; commit st4 >/dev/null; on round; returned st4
  on w/st4; vcs merge --no-ff -m 'merge: x' feature/x; made=$(id HEAD); on round
  stays "a refused commit with a branch nobody recorded merged in" st4 "$made"
  # several commits
  begun st5; first=$(commit st5.a); commit st5.b >/dev/null; last=$(commit st5.c); on round; returned st5
  on -B w/st5 feature/x; vcs cherry-pick "$first"; made=$(id HEAD); on round
  stays "the first of three refused commits alone" st5 "$made"
  on w/st5; vcs cherry-pick "$last~1"; vcs cherry-pick "$last"; made=$(id HEAD); on round
  stays "all three picked onto a branch nobody recorded" st5 "$made"
  on w/st5; made=$(squashed_onto feature/x); on round
  stays "all three squashed there" st5 "$made"
  # one commit made two
  begun st6; two_files st6 >/dev/null; on round; returned st6
  on -B w/st6 "$TRUNK"; content st6.b 'b\n' >/dev/null; made=$(content st6.a 'a\n'); on round
  stays "a refused commit split in two" st6 "$made"
  on -B w/st6 w/dep; content st6.b 'b\n' >/dev/null; made=$(content st6.a 'a\n'); on round
  again_at st6
  stays "a refused commit split in two on another step's branch" st6 "$made"
}

# a step begun on top of another step's branch
stacked_cases() {
  local made
  begun up1 w/dep; commit up1 >/dev/null; on round; returned up1
  on w/dep; commit dep >/dev/null; on w/up1; vcs rebase w/dep; made=$(id HEAD); on round
  again_at up1
  stays "a stacked step rebased after the branch below it moved" up1 "$made"
  on w/up1; vcs merge --no-edit "$TRUNK"; landed up1.other >/dev/null; on w/up1; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  stays "and with the trunk merged in" up1 "$made"
  on w/up1; made=$(commit up1); on round
  passes "a new line on the stacked branch" up1 "$made"
  begun up2 w/dep; commit up2.a >/dev/null; commit up2.b >/dev/null; on round; returned up2
  on w/dep; commit dep >/dev/null; on w/up2; vcs rebase w/dep; made=$(squashed_onto w/dep); on round
  again_at up2
  stays "two commits of a stacked step squashed on the moved branch" up2 "$made"
}

# a merge that only joins
joined_cases() {
  local made
  begun jo1; commit jo1 >/dev/null; on round; returned jo1
  on w/jo1; vcs rebase feature/x; vcs merge --no-ff -m 'merge: y' feature/y; made=$(id HEAD); on round
  stays "a refused commit rebased onto one branch and merged with another" jo1 "$made"
  on w/jo1; vcs commit --allow-empty -m 'chore: nothing'; landed jo1.other >/dev/null; on w/jo1; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  stays "an empty commit and another merge on top" jo1 "$made"
  on w/jo1; commit jo1 >/dev/null; landed jo1.other >/dev/null; on w/jo1; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  passes "a merge above a new line" jo1 "$made"
  # both sides changed one file: the merge has nothing of its own until a line is added in it
  begun jo5; content jo5 '1\n2\n3\n4\n5\n6\n7\n8\n9\n' >/dev/null; on "$TRUNK"; vcs merge --ff-only w/jo5
  on -b feature/w; commit fw >/dev/null; on w/jo5
  content jo5 'x\n1\n2\n3\n4\n5\n6\n7\n8\n9\n' >/dev/null; on round; returned jo5
  on "$TRUNK"; content jo5 '1\n2\n3\n4\n5\n6\n7\n8\n9\ny\n' >/dev/null; on w/jo5; vcs rebase feature/w; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  stays "a merge of two changes to one file" jo5 "$made"
  on w/jo5; content jo5 'x\n1\n2\n3\n4\nz\n5\n6\n7\n8\n9\ny\n' >/dev/null; vcs reset --soft HEAD~1; vcs commit --amend --no-edit; made=$(id HEAD); on round
  passes "a line added in the merge itself" jo5 "$made"
  begun jo2; commit jo2 >/dev/null; on round; returned jo2
  on w/jo2; vcs rebase w/dep; on round; vcs merge --no-ff -m 'merge: jo2' w/jo2
  stays "a refused commit on another step's branch merged into the round's tree" jo2 "$(id HEAD)"
  begun jo3; commit jo3 >/dev/null; on round; returned jo3
  vcs merge --no-ff -m 'merge: jo3' w/jo3
  stays "a refused commit merged into the round's tree" jo3 "$(id HEAD)"
  # a fix after the refused change landed, then the trunk with that change merged in
  begun jo4; content jo4.a 'a\n' >/dev/null; on round; returned jo4
  landed jo4.other >/dev/null; on "$TRUNK"; content jo4.a 'a\n' >/dev/null
  on w/jo4; commit jo4.b >/dev/null; vcs merge --no-edit "$TRUNK"; made=$(id HEAD); on round
  passes "a new line, with the trunk that holds the refused change merged in" jo4 "$made"
}

nothing_new_cases() {
  local first made
  begun no1; commit no1 >/dev/null; on round; returned no1
  on -B w/no1 "$TRUNK"; vcs commit --allow-empty -m 'chore: nothing'; made=$(id HEAD); on round
  again_at no1
  stays "an empty commit in place of the refused one" no1 "$made"
  on w/no1; commit no1 >/dev/null; vcs commit --allow-empty -m 'chore: nothing'; made=$(id HEAD); on round
  stays "an empty commit on top of a new one" no1 "$made"
  passes "the new one itself" no1 "$made~1"
  # started after its first commit, which is then all that is left
  on -b w/no2 "$TRUNK"; first=$(commit no2); on round; new_step no2 --branch w/no2
  on w/no2; commit no2 >/dev/null; on round; returned no2
  on -B w/no2 "$first"; vcs commit --amend -m 'feat: reworded'; made=$(id HEAD); on round
  again_at no2
  stays "the first commit of a refused branch, reworded" no2 "$made"
  # on the round's own branch
  new_step no3; commit no3 >/dev/null; made=$(id HEAD)
  returned_at no3 "$made"
  vcs commit --amend -m 'feat: reworded'; made=$(id HEAD)
  denied "a reworded commit of the round's tree is refused" "design clearance" code no3 no3-a pass "$made"
  recorded "no3: the round's branch is recorded" step_cmd branch no3 --branch round
  stays "a reworded commit on the round's branch" no3 "$made"
  new_step no4; commit no4 >/dev/null
  returned_at no4 "$(id HEAD)"
  vcs commit --allow-empty -m 'chore: nothing'
  passes "a step on the round's tree takes an empty commit as before" no4 "$(id HEAD)"
}

# refused after the clearance
since_cases() {
  local first made
  begun si1; commit si1 >/dev/null; on round; returned si1
  on w/si1; first=$(commit si1); on round
  recorded "si1: a failed review after the clearance" code si1 si1-f3 fail "$first"
  stays "the commit refused after the clearance" si1 "$first"
  on w/si1; vcs commit --amend -m 'feat: again'; made=$(id HEAD); on round
  stays "it reworded" si1 "$made"
  on w/si1; vcs rebase feature/x; made=$(id HEAD); on round
  stays "it rebased onto a branch nobody recorded" si1 "$made"
  on w/si1; made=$(commit si1); on round
  passes "a new line on top" si1 "$made"
  # the reviewer changes its mind about the commit itself
  begun si2; commit si2 >/dev/null; on round; returned si2
  on w/si2; first=$(commit si2); on round
  recorded "si2: a failed review after the clearance" code si2 si2-f3 fail "$first"
  passes "the commit itself, when the review names it" si2 "$first" "review.again=$first"
}

since_files_cases() {
  local first made list=review.files=list:.claude/job3/f
  mkdir -p "$REPO/.claude/job3"; echo one > "$REPO/.claude/job3/f"
  begun sf; commit sf >/dev/null; on round; returned sf "$list"
  on w/sf; first=$(commit sf); on round; echo two > "$REPO/.claude/job3/f"
  recorded "sf: a failed review after the clearance" code sf sf-f3 fail "$first" "$list"
  on w/sf; vcs commit --amend -m 'feat: again'; made=$(id HEAD); on round
  denied "a commit refused after the clearance, with the files it was refused with" "same content" code sf sf-same pass "$made" "$list"
  echo three > "$REPO/.claude/job3/f"
  passes "with changed files" sf "$made" "$list"
}

# review.filesChanged on a step's branch: it stands in for content that was not recorded before the clearance only
stated_files_cases() {
  local first made list=review.files=list:.claude/job4/f said='review.filesChanged=the path is quoted'
  mkdir -p "$REPO/.claude/job4"; echo one > "$REPO/.claude/job4/f"
  begun sa; first=$(commit sa); on round; returned sa
  denied "files no review recorded, at the refused commit" "review.filesChanged=<what changed" code sa sa-1 pass "$first" "$list"
  recorded "sa: a failed review after the clearance, with files" code sa sa-f3 fail "$first" "$list"
  denied "a statement where the review after the clearance recorded the files" "after design clearance recorded the content" code sa sa-2 pass "$first" "$list" "$said"
  denied "the files of that review" "same content" code sa sa-3 pass "$first" "$list"
  echo two > "$REPO/.claude/job4/f"
  passes "the files changed since that review" sa "$first" "$list"
  begun sb; commit sb >/dev/null; on round; returned sb
  on w/sb; vcs commit --amend -m 'feat: again'; made=$(id HEAD); on round
  passes "a statement for files no review recorded" sb "$made" "$list" "$said"
  begun sc; commit sc >/dev/null; on round; returned sc
  on w/sc; first=$(commit sc); on round
  recorded "sc: a failed review after the clearance, without files" code sc sc-f3 fail "$first"
  denied "a statement after a review that refused the commit alone" "after design clearance recorded no review.files" code sc sc-1 pass "$first" "$list" "$said"
  passes "that commit, when the review names it" sc "$first" "$list" "review.again=$first"
  begun sd; first=$(commit sd); on round; returned sd
  recorded "sd: a failed review after the clearance, without files" code sd sd-f3 fail "$first"
  denied "for a commit from before the clearance the refusal names both steps" "both are needed: amend it once" code sd sd-1 pass "$first" "$list"
  denied "naming the refused commit alone does not help it" "both are needed" code sd sd-2 pass "$first" "$list" "review.again=$first"
  on w/sd; vcs commit --amend -m 'feat: again'; made=$(id HEAD); on round
  denied "amended, a statement on the files is still refused" "review.filesChanged does not" code sd sd-3 pass "$made" "$list" "$said" "review.again=$first"
  passes "amended, when the review names the refused commit" sd "$made" "$list" "review.again=$first"
}

# the fix went into an earlier commit: the last one makes the change it made before
named_cases() {
  local first last made said
  begun na; first=$(commit na.a); last=$(commit na.b); on round; returned na
  on -B w/na "$first"; commit na.a --amend >/dev/null; vcs cherry-pick "$last"; made=$(id HEAD); on round
  again_at na
  said=$(code na na-1 pass "$made" 2>&1)
  eq "the refusal says what to add and when" "$(printf '%s' "$said" | grep -c "earlier commit of the branch.*add review.again=$last to the review.result")" 1
  stays "another commit is named" na "$made" "review.again=$first"
  denied "review.again with a fail is refused" "goes with a pass" code na na-2 fail "$made" "review.again=$last"
  denied "review.again that is no commit is refused" "does not resolve" code na na-3 pass "$made" review.again=nowhere
  on w/na; vcs commit --allow-empty -m 'chore: nothing'; on round
  stays "an empty commit is refused whatever the review names" na "$(id w/na)" "review.again=$last"
  passes "the refused commit is named" na "$made" "review.again=$last"
  eq "the event keeps the name" "$(grep '"kind":"review.result"' "$STATE/events.jsonl" | grep -c "\"again\":\"$last\"")" 1
}

# what the refusal says of the commit that is repeated, and the merge of a fix made elsewhere
hint_cases() {
  local first last made said
  begun hi1; commit hi1 >/dev/null; on round; returned hi1
  on w/hi1; first=$(commit hi1); last=$(commit hi1); on round
  recorded "hi1: a failed review after the clearance" code hi1 hi1-f3 fail "$last"
  said=$(code hi1 hi1-1 pass "$first" 2>&1)
  eq "a commit under the refused one is not called older than the clearance" "$(printf '%s' "$said" | grep -c "already there at the clearance") $(printf '%s' "$said" | grep -c "lies in the history of ${last:0:9}, a commit a review refused after the clearance.*add review.again=$first ")" "0 1"
  passes "it, when the review names it" hi1 "$first" "review.again=$first"
  # the fix on a branch from the trunk, merged into the step's
  begun hi2; commit hi2.a >/dev/null; last=$(commit hi2.b); on round; returned hi2
  on -b hi2.fix "$TRUNK"; commit hi2.c >/dev/null; on w/hi2; vcs merge --no-ff -m 'merge: fix' hi2.fix; made=$(id HEAD); on round
  stays "the merge of a fix made on a branch from the trunk" hi2 "$made"
  passes "that merge, when the review names the refused commit" hi2 "$made" "review.again=$last"
}

# what docs/steps.md says the kernel cannot see: a change here is a change of that page
accepted_cases() {
  local made foreign
  on -b feature/z "$TRUNK"; commit fz >/dev/null; on round
  begun ac1; two_files ac1 >/dev/null; on round; returned ac1
  on -B w/ac1 feature/z; content ac1.b 'b\n' >/dev/null; made=$(content ac1.a 'a\n'); on round
  again_at ac1
  passes "known limit: split in two on a branch nobody recorded" ac1 "$made"
  begun ac2; commit ac2.a >/dev/null; commit ac2.b >/dev/null; commit ac2.c >/dev/null; made=$(id HEAD); on round; returned ac2
  on -B w/ac2 feature/z; vcs cherry-pick "$made~1"; vcs cherry-pick "$made"; made=$(squashed_onto feature/z); on round
  again_at ac2
  passes "known limit: the last two of three squashed on a branch nobody recorded" ac2 "$made"
  begun ac3; commit ac3 >/dev/null; on round; returned ac3
  on -b feature/v "$TRUNK"; commit fv >/dev/null; on w/ac3; vcs rebase feature/v; on round
  passes "known limit: a commit of the branch below, which nobody recorded" ac3 "$(id feature/v)"
  begun ac4; commit ac4 >/dev/null; on round
  on -b ac4.other "$TRUNK"; commit ac4.o >/dev/null; on round; returned ac4
  on ac4.other; vcs commit --amend --no-edit; made=$(id HEAD); on round
  recorded "ac4: another branch is recorded" step_cmd branch ac4 --branch ac4.other --base "$TRUNK"
  passes "known limit: work from before the clearance, on a branch recorded for the step" ac4 "$made"
  on -b ac5.other round; foreign=$(commit ac5.o); on round
  new_step ac5; returned_at ac5 "$(id HEAD)"
  vcs merge --ff-only ac5.other
  passes "known limit: a commit from before the clearance brought into the round's tree" ac5 "$foreign"
}

# a review with only wording to change, on a branch from the trunk that has parted from the round's tree
worded_cases() {
  local mode step made first last said list=review.categories=list:wording
  worded_review() { recorded "$1: a review of wording" verdict review "$1" "$1-w" fail "review.sha=$2" review.points=int:1 "$list"; }
  for mode in new amend; do
    step=wo-$mode
    landed "$step.other" >/dev/null; begun "$step"; commit "$step" >/dev/null; on round; commit tree >/dev/null; returned "$step"
    on "w/$step"; commented "$step-old" one >/dev/null; made=$(commented "$step" two); on round
    worded_review "$step" "$made"
    on "w/$step"; if [ "$mode" = new ]; then made=$(commented "$step" three); else made=$(commented "$step" three --amend); fi; on round
    recorded "$step: the changed wording is recorded" reword "$step" "$made"
    recorded "$step: it closes the step" step_cmd done "$step" "$made"
  done
  begun wo-land; commit wo-land >/dev/null; on round; returned wo-land
  on w/wo-land; made=$(commented wo-land two); on round
  worded_review wo-land "$made"
  on w/wo-land; made=$(commented wo-land three); on "$TRUNK"; vcs merge --no-ff -m 'merge: wo-land' w/wo-land; on round
  recorded "wording recorded after the merge into the trunk" reword wo-land "$made"
  recorded "wo-land: it closes the step" step_cmd done wo-land "$made"
  # only the message changes: the reviewed commit was not refused for its code
  begun wo-text; commit wo-text >/dev/null; on round; returned wo-text
  on w/wo-text; made=$(commit wo-text); on round
  worded_review wo-text "$made"
  on w/wo-text; vcs commit --amend -m 'feat: better words'; made=$(id HEAD); on round
  recorded "a new message is recorded" reword wo-text "$made"
  recorded "wo-text: it closes the step" step_cmd done wo-text "$made"
  begun wo-early; commit wo-early >/dev/null
  on -b wo-early.next; made=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commented wo-early one); on round; returned wo-early
  on w/wo-early; vcs merge --ff-only wo-early.next; on round
  worded_review wo-early "$made"
  on w/wo-early; made=$(commented wo-early two --amend); on round
  denied "wording of a commit from before the clearance" "committed before the clearance" reword wo-early "$made"
  begun wo-old; commented wo-old one >/dev/null; on round; returned wo-old
  on w/wo-old; vcs commit --amend -m 'feat: again'; made=$(id HEAD); on round
  worded_review wo-old "$made"
  on w/wo-old; made=$(commented wo-old two --amend); on round
  denied "wording of a refused commit made again" "$old" reword wo-old "$made"
  # the reviewed commit makes a refused change again, its fix lies under it: only another review helps
  begun wo-under; commit wo-under.a >/dev/null; on round; returned wo-under
  on w/wo-under; first=$(commit wo-under.a); last=$(commit wo-under.b); on round
  recorded "wo-under: a failed review after the clearance" code wo-under wo-under-f3 fail "$last"
  on -B w/wo-under "$first"; commit wo-under.a --amend >/dev/null; vcs cherry-pick "$last"; made=$(id HEAD); on round
  recorded "wo-under: the branch is recorded again" step_cmd branch wo-under --branch w/wo-under
  worded_review wo-under "$made"
  on w/wo-under; made=$(commented wo-under one); on round
  said=$(reword wo-under "$made" 2>&1)
  eq "its wording is refused with the one thing that helps" "$(printf '%s' "$said" | grep -c "$old ${last:0:9}, which a review refused after the clearance\. Have ${made:0:9} reviewed again") $(printf '%s' "$said" | grep -c 'review.again\|review.files')" "1 0"
  passes "the commit with the wording changed, reviewed again" wo-under "$made"
  begun wo-far; commit wo-far >/dev/null; on round; returned wo-far
  on w/wo-far; made=$(commented wo-far one); on round
  worded_review wo-far "$made"
  on -b wo-far.other w/wo-far; made=$(commented wo-far two --amend); on round
  denied "wording changed on a branch nobody recorded" "is not on the step's branch" reword wo-far "$made"
}
