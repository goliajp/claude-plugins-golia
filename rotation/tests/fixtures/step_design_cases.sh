# shellcheck shell=bash
# A commit made before the design clearance whose code did not change: its pass counts when the review names the
# clearance as the design it judged the commit against (review.design). Sourced by step_branch_self_test.sh.

# cleared <step>: the id of the event that cleared its design
cleared() {
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
rows = [e["id"] for e in map(json.loads, open(sys.argv[1]))
        if e["kind"] == "design.review" and e["design"]["step"] == sys.argv[2] and e["design"]["verdict"] == "pass"]
print(rows[-1])
PY
}
# kept <step>: review.design of its last recorded code review
kept() {
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
rows = [e["review"] for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "review.result" and e["review"]["step"] == sys.argv[2]]
print(rows[-1].get("design"))
PY
}
enrolled() { # <step> <reviewer>: a code reviewer dispatched now, its result still to come
  run bash "$BIN/event.sh" agent.start "agent.name=$2" "agent.id=$2" agent.role=reviewer "agent.review.dispatch=$2" \
    agent.review.family=codex agent.review.type=reviewer "agent.review.step=$1" agent.review.attempt=int:1 >/dev/null
}
late_result() { # <step> <reviewer> <commit> [key=value ...]: the result of a reviewer enrolled earlier
  run bash "$BIN/event.sh" review.result "review.step=$1" review.try=int:1 "review.reviewer=$2" "review.dispatch=$2" \
    review.verdict=pass review.points=int:0 "review.sha=$3" "${@:4}" 2>&1
}

stated_design() {
  unreviewed_before
  reviewed_before
  on_the_tree
  not_its_own
  cleared_twice
  ways_out
  no_use
}

# as on the round's own tree a branch nobody recorded: two commits fail, a third is made, then the design is cleared
unreviewed_before() {
  local first second third said empty made design
  new_step kept
  on -b w/kept "$TRUNK"; first=$(commit kept); second=$(commit kept)
  third=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commit kept); on round
  recorded "kept: first failed review" code kept kept-f1 fail "$first"
  recorded "kept: second failed review" code kept kept-f2 fail "$second"
  enrolled kept kept-early
  recorded "kept: design clearance" verdict design kept kept-d pass
  design=$(cleared kept)
  said=$(code kept kept-plain pass "$third")
  eq "a commit made before the clearance is refused, and the refusal names the statement" \
    "$(printf '%s' "$said" | grep -c "committed before the clearance; no new commit is needed when the reviewer's own result says .*only then add review.design=$design ")" 1
  denied "a statement that names another event is refused" "is not the clearance of this step's design in force ($design)" \
    code kept kept-wrong pass "$third" review.design="$(cleared own 2>/dev/null || echo 1-00000000)"
  denied "a review dispatched before the clearance does not count with the statement either" "dispatch predates the latest design clearance" \
    late_result kept kept-early "$third" "review.design=$design"
  denied "no completion on the statement of a refused result" 'fresh code review pass' step_cmd done kept "$third"
  recorded "with the statement the unchanged commit gets its pass" code kept kept-pass pass "$third" "review.design=$design"
  eq "the pass keeps the statement" "$(kept kept)" "$design"
  recorded "kept: the pass closes the step" step_cmd done kept "$third"
  # what the statement does not answer for
  new_step kept2
  on -b w/kept2 "$TRUNK"; first=$(commit kept2); on round
  recorded "kept2: first failed review" code kept2 kept2-f1 fail "$first"
  recorded "kept2: second failed review" code kept2 kept2-f2 fail "$first"
  recorded "kept2: design clearance" verdict design kept2 kept2-d pass
  design=$(cleared kept2)
  on w/kept2; vcs commit --allow-empty -m 'chore: nothing'; empty=$(id HEAD); made=$(commit kept2); on round
  denied "an empty commit stays refused with the statement" "changes nothing against" code kept2 kept2-empty pass "$empty" "review.design=$design"
  recorded "kept2: a review after the clearance refuses a new commit" code kept2 kept2-f3 fail "$made"
  denied "a commit refused after the clearance stays refused with the statement" "which a review refused after the clearance" \
    code kept2 kept2-since pass "$made" "review.design=$design"
  denied "a commit of another branch stays refused with the statement" "is not on the step's branch" \
    code kept2 kept2-other pass "$(id w/kept)" "review.design=$design"
}

# a commit a review named before the clearance stays refused, whatever the review says now
reviewed_before() {
  local head design said
  begun same; head=$(commit same); on round
  returned same
  design=$(cleared same)
  said=$(code same same-plain pass "$head")
  eq "a commit reviewed before the clearance is refused, and no statement is offered" \
    "$(printf '%s' "$said" | grep -c 'already there at the clearance') $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "it stays refused with the statement" "already there at the clearance" code same same-stated pass "$head" "review.design=$design"
  denied "same: no completion" 'fresh code review pass' step_cmd done same "$head"
  # the branch's head at the clearance, which no review named
  begun tip; head=$(commit tip); on round
  recorded "tip: first failed review" code tip tip-f1 fail "$head"
  recorded "tip: second failed review" code tip tip-f2 fail "$head"
  on w/tip; head=$(commit tip); on round
  recorded "tip: design clearance" verdict design tip tip-d pass
  design=$(cleared tip)
  denied "the unreviewed head at the clearance is refused, and the refusal names the statement" "add review.design=$design " code tip tip-plain pass "$head"
  denied "a commit under it stays refused with the statement" "history the step had" code tip tip-under pass "$head~1~1" "review.design=$design"
  recorded "with the statement the unreviewed head gets its pass" code tip tip-pass pass "$head" "review.design=$design"
  recorded "tip: the pass closes the step" step_cmd done tip "$head"
}

on_the_tree() {
  local first head design made
  new_step flat
  first=$(commit flat)
  recorded "flat: first failed review" code flat flat-f1 fail "$first"
  recorded "flat: second failed review" code flat flat-f2 fail "$first"
  head=$(commit flat)
  recorded "flat: design clearance" verdict design flat flat-d pass
  design=$(cleared flat)
  denied "on the round's tree the reviewed commit stays refused with the statement" "already there at the clearance" \
    code flat flat-old pass "$first" "review.design=$design"
  denied "on the round's tree the unreviewed head at the clearance is refused, and the refusal names the statement" "add review.design=$design " \
    code flat flat-plain pass "$head"
  recorded "on the round's tree the statement lets the unreviewed head pass" code flat flat-pass pass "$head" "review.design=$design"
  recorded "flat: the pass closes the step" step_cmd done flat "$head"
  made=$(commit flat)
  denied "a commit made after the clearance takes no statement" "review.design does not apply, leave it out: the reviewed commit was made after" \
    code flat flat-new pass "$made" "review.design=$design"
}

# the head at the clearance is not the step's work: the statement does not make it so, and no refusal offers it
not_its_own() {
  local made theirs design said was
  # the step's branch was moved forward to the trunk, whose head others made
  begun moved; made=$(commit moved); on round
  recorded "moved: first failed review" code moved moved-f1 fail "$made"
  recorded "moved: second failed review" code moved moved-f2 fail "$made"
  on "$TRUNK"; vcs merge --no-ff -m 'merge: moved' w/moved; theirs=$(commit landed); on w/moved; vcs merge --ff-only "$TRUNK"; on round
  recorded "moved: design clearance" verdict design moved moved-d pass
  design=$(cleared moved)
  denied "a commit of the trunk that is the branch's head at the clearance stays refused with the statement" \
    "is a commit of $TRUNK, not of the step's branch w/moved" code moved moved-stated pass "$theirs" "review.design=$design"
  said=$(code moved moved-plain pass "$theirs")
  eq "and without it the refusal says whose it is and offers no statement" \
    "$(printf '%s' "$said" | grep -c "is a commit of $TRUNK") $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "moved: no completion" 'fresh code review pass' step_cmd done moved "$theirs"
  # the step's branch was put on a commit of another step, refused there
  begun lender; commit lender >/dev/null; theirs=$(commit lender); on round
  recorded "lender: a failed review" code lender lender-f1 fail "$theirs"
  begun taker; made=$(commit taker); on round
  recorded "taker: first failed review" code taker taker-f1 fail "$made"
  recorded "taker: second failed review" code taker taker-f2 fail "$made"
  on w/taker; vcs reset --hard "$theirs"; on round
  recorded "taker: design clearance" verdict design taker taker-d pass
  design=$(cleared taker)
  denied "another step's commit that is the branch's head at the clearance stays refused with the statement" \
    "is on the branch recorded for step lender" code taker taker-stated pass "$theirs" "review.design=$design"
  said=$(code taker taker-plain pass "$theirs")
  eq "and without it the refusal names that step and offers no statement" \
    "$(printf '%s' "$said" | grep -c 'recorded for step lender') $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "taker: no completion" 'fresh code review pass' step_cmd done taker "$theirs"
  # the step's branch starts on another step's and has no commit of its own
  begun bare w/lender; on round
  recorded "bare: first failed review" code bare bare-f1 fail "$SEED"
  recorded "bare: second failed review" code bare bare-f2 fail "$SEED"
  recorded "bare: design clearance" verdict design bare bare-d pass
  design=$(cleared bare)
  denied "the base of the step's branch stays refused with the statement" "is the base of the step's branch w/bare" \
    code bare bare-stated pass "$(id w/bare)" "review.design=$design"
  denied "bare: no completion" 'fresh code review pass' step_cmd done bare "$(id w/bare)"
  # a step on the round's tree, whose head at the clearance another step made on its branch
  begun giver round; commit giver >/dev/null; on round
  new_step level; made=$(commit level)
  recorded "level: first failed review" code level level-f1 fail "$made"
  recorded "level: second failed review" code level level-f2 fail "$made"
  on w/giver; vcs rebase round; theirs=$(id HEAD); on round; vcs merge --ff-only w/giver
  recorded "level: design clearance" verdict design level level-d pass
  design=$(cleared level)
  denied "on the round's tree another step's commit at its head stays refused with the statement" \
    "is on the branch recorded for step giver" code level level-stated pass "$theirs" "review.design=$design"
  said=$(code level level-plain pass "$theirs")
  eq "and without it the refusal names that step and offers no statement" \
    "$(printf '%s' "$said" | grep -c 'recorded for step giver') $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "level: no completion" 'fresh code review pass' step_cmd done level "$theirs"
  # the other step recorded no branch: only its clearance names the commit, as base and head
  new_step lone; on -b w/lone "$TRUNK"; theirs=$(commit lone); on round
  recorded "lone: first failed review" code lone lone-f1 fail "$theirs"
  recorded "lone: second failed review" code lone lone-f2 fail "$theirs"
  recorded "lone: design clearance" verdict design lone lone-d pass
  eq "lone: the clearance records the reviewed commit alone" "$(last lone)" "clearance:None:$theirs:$theirs"
  begun picker; made=$(commit picker); on round
  recorded "picker: first failed review" code picker picker-f1 fail "$made"
  recorded "picker: second failed review" code picker picker-f2 fail "$made"
  on w/picker; vcs reset --hard "$theirs"; on round
  recorded "picker: design clearance" verdict design picker picker-d pass
  design=$(cleared picker)
  denied "a commit that only another step's clearance records stays refused with the statement" \
    "is on the branch recorded for step lone" code picker picker-stated pass "$theirs" "review.design=$design"
  said=$(code picker picker-plain pass "$theirs")
  eq "and without it the refusal names that step and offers no statement" \
    "$(printf '%s' "$said" | grep -c 'recorded for step lone') $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "picker: no completion" 'fresh code review pass' step_cmd done picker "$theirs"
  # such a commit as the head of the round's tree, for a step worked there
  new_step apart; on -b w/apart "$TRUNK"; theirs=$(commit apart); on round
  recorded "apart: first failed review" code apart apart-f1 fail "$theirs"
  recorded "apart: second failed review" code apart apart-f2 fail "$theirs"
  recorded "apart: design clearance" verdict design apart apart-d pass
  eq "apart: the clearance records the reviewed commit alone" "$(last apart)" "clearance:None:$theirs:$theirs"
  new_step even; was=$(id round)
  recorded "even: first failed review" code even even-f1 fail "$SEED"
  recorded "even: second failed review" code even even-f2 fail "$SEED"
  vcs reset --hard "$theirs"
  recorded "even: design clearance" verdict design even even-d pass
  design=$(cleared even)
  eq "even: a step on the round's tree" "$(last even)" none
  denied "on the round's tree a commit that only another step's clearance records stays refused with the statement" \
    "is on the branch recorded for step apart" code even even-stated pass "$theirs" "review.design=$design"
  said=$(code even even-plain pass "$theirs")
  eq "and without it the refusal names that step and offers no statement" \
    "$(printf '%s' "$said" | grep -c 'recorded for step apart') $(printf '%s' "$said" | grep -c 'review.design')" "1 0"
  denied "even: no completion" 'fresh code review pass' step_cmd done even "$theirs"
  vcs reset --hard "$was"
}

# a step cleared twice: only the head at the clearance in force takes the statement
cleared_twice() {
  local made first design said
  begun twice; made=$(commit twice); on round
  recorded "twice: first failed review" code twice twice-f1 fail "$made"
  recorded "twice: second failed review" code twice twice-f2 fail "$made"
  on w/twice; first=$(commit twice); on round
  recorded "twice: design clearance" verdict design twice twice-d pass
  on w/twice; made=$(commit twice); on round
  recorded "twice: a failed review after the clearance" code twice twice-f3 fail "$made"
  recorded "twice: another one" code twice twice-f4 fail "$made"
  printf 'a corrected plan\n' > "$TMP/plan.md"
  recorded "twice: back to design" step_cmd rule twice change-plan --plan "$TMP/plan.md" --reason redesign
  recorded "twice: second design clearance" verdict design twice twice-d2 pass
  design=$(cleared twice)
  denied "the head at an earlier clearance stays refused with the statement" \
    "at an earlier clearance of its design, not at the one in force" code twice twice-stated pass "$first" "review.design=$design"
  denied "and with the commit named as the one passed again" "at an earlier clearance of its design, not at the one in force" \
    code twice twice-again pass "$first" "review.design=$design" "review.again=$first"
  said=$(code twice twice-plain pass "$first")
  eq "and without it the refusal says so and offers no statement" \
    "$(printf '%s' "$said" | grep -c 'at an earlier clearance') $(printf '%s' "$said" | grep -c 'add review.design')" "1 0"
  denied "twice: no completion" 'fresh code review pass' step_cmd done twice "$first"
}

# what the pages name as the way: a refusal the reviewer takes back, and files in no commit that did not change
ways_out() {
  local head design list=review.files=list:.claude/loose/f
  begun back; head=$(commit back); on round
  recorded "back: first failed review" code back back-f1 fail "$head"
  recorded "back: second failed review" code back back-f2 fail "$head"
  on w/back; head=$(commit back); on round
  recorded "back: design clearance" verdict design back back-d pass
  design=$(cleared back)
  recorded "back: a review after the clearance refuses the head it had" code back back-f3 fail "$head"
  denied "the head refused after the clearance stays refused with the statement" "add review.again=$head" \
    code back back-stated pass "$head" "review.design=$design"
  recorded "with the statement and the refusal taken back it gets its pass" \
    code back back-pass pass "$head" "review.design=$design" "review.again=$head"
  mkdir -p "$REPO/.claude/loose"; echo one > "$REPO/.claude/loose/f"
  begun loose; commit loose >/dev/null; on round
  returned loose "$list"
  design=$(cleared loose)
  denied "files in no commit that did not change are refused" "same content as in a review recorded before design clearance" \
    code loose loose-same pass "$(id w/loose)" "$list"
  denied "and take no statement" "review.design goes with a pass on a commit" \
    code loose loose-stated pass "$(id w/loose)" "$list" "review.design=$design"
  on w/loose; mkdir -p "$REPO/kept"; cp "$REPO/.claude/loose/f" "$REPO/kept/f"; vcs add kept/f; vcs commit -m 'feat: the files'
  head=$(id HEAD); on round
  recorded "put in a commit and reviewed without review.files they get their pass" code loose loose-pass pass "$head"
  recorded "loose: the pass closes the step" step_cmd done loose "$head"
}

no_use() {
  local head
  new_step plain
  head=$(commit plain)
  denied "a step without a clearance takes no statement" "review.design does not apply, leave it out: the step has no design clearance" \
    code plain plain-pass pass "$head" review.design=1-00000000
  denied "a fail takes no statement" "review.design goes with a pass" code plain plain-fail fail "$head" review.design=1-00000000
  echo one > "$REPO/.claude/loose"
  denied "files in no commit take no statement" "review.design goes with a pass on a commit" \
    code plain plain-files pass "$head" review.design=1-00000000 review.files=list:.claude/loose
}
