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
