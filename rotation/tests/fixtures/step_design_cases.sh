# shellcheck shell=bash
# A commit made before the design clearance whose code did not change: its refusal prints the commands that make it
# anew, and the new commit gets its pass. Sourced by step_branch_self_test.sh.

enrolled() { # <step> <reviewer>: a reviewer registered now, whose result comes later
  run bash "$BIN/event.sh" agent.start "agent.name=$2" "agent.id=$2" agent.role=reviewer "agent.review.dispatch=$2" \
    agent.review.family=codex agent.review.type=reviewer "agent.review.step=$1" agent.review.attempt=int:1 >/dev/null || eq "enrolled $2" fail ok
}
late_result() { # <step> <reviewer> <commit>: the pass of a reviewer enrolled earlier
  run bash "$BIN/event.sh" review.result "review.step=$1" review.try=int:1 "review.reviewer=$2" "review.dispatch=$2" \
    review.verdict=pass review.points=int:0 "review.sha=$3" 2>&1
}
step.sh() { step_cmd "$@"; }
# anew <label> <step> <branch> <commit> [key=value ...]: refused with commands; run as printed, they give a commit that
# gets its pass
anew() {
  local said cmd made
  said=$(code "$2" "$2-old" pass "$4" "${@:5}")
  denied "$1: no completion on the old commit" "${UNDONE:-fresh code review pass}" step_cmd done "$2" "$4"
  cmd=$(printf '%s' "$said" | sed -n 's/.*With [^ ]* checked out: //p')
  eq "$1: the refusal names the commands" "$([ -n "$cmd" ] && echo yes || echo "$said")" yes
  on "$3"; (cd "$REPO" && eval "$cmd") >/dev/null 2>&1 || eq "$1: $cmd" fail ok
  made=$(id HEAD); on round
  eq "$1: a new commit with the same content" "$([ "$made" != "$4" ] && id "$made^{tree}")" "$(id "$4^{tree}")"
  denied "$1: no completion before the new review" 'fresh code review pass' step_cmd done "$2" "$made"
  if [ -n "${EARLY:-}" ]; then
    denied "$1: a review from before the clearance does not count" "dispatch predates the latest design clearance" late_result "$2" "$EARLY" "$made"
  fi
  recorded "$1: the new commit gets its pass" code "$2" "$2-new" pass "$made" "${@:5}"
  recorded "$1: the pass closes the step" step_cmd done "$2" "$made"
}
# no_way <label> <reason> <step> <commit>: refused for the reason, without commands
no_way() {
  local said; turn=$((turn + 1))
  said=$(code "$3" "$3-no$turn" pass "$4")
  eq "$1" "$(printf '%s' "$said" | grep -c -- "$2") $(printf '%s' "$said" | grep -c 'commit --amend')" "1 0"
  denied "$1: no completion" 'fresh code review pass' step_cmd done "$3" "$4"
}

unchanged_design() {
  made_anew
  passed_before
  anew_on_the_tree
  refused_anew
  not_its_own
  loose_files
}

made_anew() {
  local first second third
  # cleared under a kernel without step.branch, and never planned in the round
  on -b w/olden "$TRUNK"; first=$(commit olden); second=$(commit olden); on round
  returned_at olden "$first"
  older_kernel
  UNDONE="is not planned" anew "a commit of a step nobody planned" olden w/olden "$second"
  # nobody recorded the branch: two commits fail, a third is made, then the design is cleared
  new_step kept
  on -b w/kept "$TRUNK"; first=$(commit kept); second=$(commit kept)
  third=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commit kept); on round
  recorded "kept: first failed review" code kept kept-f1 fail "$first"
  recorded "kept: second failed review" code kept kept-f2 fail "$second"
  enrolled kept kept-early
  recorded "kept: design clearance" verdict design kept kept-d pass
  EARLY=kept-early anew "a commit no review named" kept w/kept "$third"
  # the head of the recorded branch
  begun tip; first=$(commit tip); on round
  returned_at tip "$first"
  on w/tip; vcs commit --amend -m 'feat: again'; on round
  no_way "a refused commit made anew before the clearance" "design clearance" tip "$(id w/tip)"
  begun head; first=$(commit head); second=$(commit head); on round
  returned_at head "$first"
  anew "the unreviewed head of the step's branch" head w/head "$second"
}

passed_before() {
  local first good
  begun ok1; first=$(commit ok1); good=$(commit ok1); on round
  recorded "ok1: first failed review" code ok1 ok1-f1 fail "$first"
  recorded "ok1: a pass before the clearance" code ok1 ok1-p pass "$good"
  recorded "ok1: second failed review" code ok1 ok1-f2 fail "$first"
  recorded "ok1: design clearance" verdict design ok1 ok1-d pass
  anew "a commit that had passed" ok1 w/ok1 "$good"
  # what came on top of it was refused and is taken off again
  begun ok2; good=$(commit ok2); first=$(commit ok2); on round
  recorded "ok2: a pass before the clearance" code ok2 ok2-p pass "$good"
  returned_at ok2 "$first"
  on w/ok2; vcs reset --hard "$good"; on round
  anew "a commit that had passed, under a refused one" ok2 w/ok2 "$good"
  # it repeats a refused change whose fix went into the commit under it
  begun ok3; commit ok3.a >/dev/null; first=$(commit ok3.b); on round
  recorded "ok3: first failed review" code ok3 ok3-f1 fail "$first"
  on w/ok3; vcs reset --hard "$TRUNK"; commit ok3.a >/dev/null; vcs cherry-pick "$first"; good=$(id HEAD); on round
  recorded "ok3: a pass before the clearance" code ok3 ok3-p pass "$good"
  recorded "ok3: second failed review" code ok3 ok3-f2 fail "$first"
  recorded "ok3: design clearance" verdict design ok3 ok3-d pass
  anew "a commit that had passed with a change refused before" ok3 w/ok3 "$good"
  # landed on the trunk before the clearance
  begun ok5; first=$(commit ok5); good=$(commit ok5); on round
  recorded "ok5: first failed review" code ok5 ok5-f1 fail "$first"
  recorded "ok5: a pass before the clearance" code ok5 ok5-p pass "$good"
  on "$TRUNK"; vcs merge --ff-only w/ok5; on round
  recorded "ok5: second failed review" code ok5 ok5-f2 fail "$first"
  recorded "ok5: design clearance" verdict design ok5 ok5-d pass
  anew "a commit that had passed and landed" ok5 w/ok5 "$good"
  # the last review of it counts
  begun ok4; good=$(commit ok4); on round
  recorded "ok4: a pass before the clearance" code ok4 ok4-p pass "$good"
  returned_at ok4 "$good"
  no_way "a commit refused after it had passed" "already there at the clearance" ok4 "$good"
}

anew_on_the_tree() {
  local first head
  new_step flat; first=$(commit flat)
  recorded "flat: first failed review" code flat flat-f1 fail "$first"
  recorded "flat: second failed review" code flat flat-f2 fail "$first"
  head=$(commit flat)
  enrolled flat flat-early
  recorded "flat: design clearance" verdict design flat flat-d pass
  EARLY=flat-early anew "the unreviewed head of the round's tree" flat round "$head"
  new_step flat2; first=$(commit flat2); head=$(commit flat2)
  recorded "flat2: first failed review" code flat2 flat2-f1 fail "$first"
  recorded "flat2: a pass before the clearance" code flat2 flat2-p pass "$head"
  recorded "flat2: second failed review" code flat2 flat2-f2 fail "$first"
  recorded "flat2: design clearance" verdict design flat2 flat2-d pass
  anew "a commit of the round's tree that had passed" flat2 round "$head"
}

# a refused commit made anew without a change, as the commands for others would have it
refused_anew() {
  local made
  begun bad; made=$(commit bad); on round
  returned bad
  no_way "a refused commit" "already there at the clearance" bad "$made"
  on w/bad; vcs commit --amend --no-edit; made=$(id HEAD); on round
  recorded "bad: the branch is recorded again" step_cmd branch bad --branch w/bad
  no_way "a refused commit made anew" "$old" bad "$made"
  new_step bad2; made=$(commit bad2)
  returned_at bad2 "$made"
  no_way "a refused commit of the round's tree" "already there at the clearance" bad2 "$made"
  vcs commit --amend --no-edit; made=$(id HEAD)
  recorded "bad2: the new commit is recorded" step_cmd branch bad2 --branch "$made" --base "$made^1"
  no_way "a refused commit of the round's tree made anew" "$old" bad2 "$made"
}

# the head at the clearance is another step's commit
not_its_own() {
  local made theirs was
  begun lender; commit lender >/dev/null; theirs=$(commit lender); on round
  begun taker; made=$(commit taker); on round
  recorded "taker: first failed review" code taker taker-f1 fail "$made"
  recorded "taker: second failed review" code taker taker-f2 fail "$made"
  on w/taker; vcs reset --hard "$theirs"; on round
  recorded "taker: design clearance" verdict design taker taker-d pass
  no_way "another step's commit at the head of the branch" "is on the branch recorded for step lender" taker "$theirs"
  # the other step recorded no branch: only its clearance names the commit, as base and head
  new_step lone; on -b w/lone "$TRUNK"; theirs=$(commit lone); on round
  returned lone
  eq "lone: the clearance records the reviewed commit alone" "$(last lone)" "clearance:None:$theirs:$theirs"
  new_step even; was=$(id round)
  recorded "even: first failed review" code even even-f1 fail "$SEED"
  recorded "even: second failed review" code even even-f2 fail "$SEED"
  vcs reset --hard "$theirs"
  recorded "even: design clearance" verdict design even even-d pass
  eq "even: a step on the round's tree" "$(last even)" none
  no_way "another step's commit at the head of the round's tree" "is on the branch recorded for step lone" even "$theirs"
  vcs reset --hard "$was"
}

# files in no commit that did not change
loose_files() {
  local head list=review.files=list:.claude/loose/f
  mkdir -p "$REPO/.claude/loose"; echo one > "$REPO/.claude/loose/f"
  begun loose; commit loose >/dev/null; on round
  returned loose "$list"
  denied "files in no commit that did not change are refused" "same content as in a review recorded before design clearance" \
    code loose loose-same pass "$(id w/loose)" "$list"
  on w/loose; mkdir -p "$REPO/kept"; cp "$REPO/.claude/loose/f" "$REPO/kept/f"; vcs add kept/f; vcs commit -m 'feat: the files'
  head=$(id HEAD); on round
  recorded "put in a commit and reviewed without review.files they get their pass" code loose loose-pass pass "$head"
  recorded "loose: the pass closes the step" step_cmd done loose "$head"
}
