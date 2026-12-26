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
  refused_files
  merged_before
  moved_after
  bound_round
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

# files in no commit that a review refused stay refused beside a commit made anew
refused_files() {
  local head list=review.files=list:.claude/loose/r both=review.files=list:.claude/loose/r,.claude/loose/s
  local same="same content as in a review that refused them"
  echo one > "$REPO/.claude/loose/r"; echo one more > "$REPO/.claude/loose/s"
  begun rf1; commit rf1 >/dev/null; on round
  recorded "rf1: first failed review" code rf1 rf1-f1 fail "$(id w/rf1)" "$list"
  recorded "rf1: second failed review" code rf1 rf1-f2 fail "$(id w/rf1)" "$list"
  on w/rf1; head=$(commit rf1); on round
  recorded "rf1: design clearance" verdict design rf1 rf1-d pass
  made_again rf1
  denied "nor do they pass when the pass leaves them out" "is as a review refused it" code rf1 rf1-0 pass "$(id w/rf1)"
  denied "refused files with an unreviewed head made anew" "$same" code rf1 rf1-1 pass "$(id w/rf1)" "$list"
  denied "it does not close the step" 'fresh code review pass' step_cmd done rf1 "$(id w/rf1)"
  denied "a commit that is not repeated is named" "$same" code rf1 rf1-2 pass "$(id w/rf1)" "$list" "review.again=$SEED"
  recorded "the review names the commit it repeats" code rf1 rf1-3 pass "$(id w/rf1)" "$list" "review.again=$head"
  begun rf2; head=$(commit rf2); on round
  recorded "rf2: a pass without the files" code rf2 rf2-p pass "$head"
  on w/rf2; commit rf2 >/dev/null; on round
  recorded "rf2: first failed review" code rf2 rf2-f1 fail "$(id w/rf2)" "$list"
  recorded "rf2: second failed review" code rf2 rf2-f2 fail "$(id w/rf2)"
  recorded "rf2: design clearance" verdict design rf2 rf2-d pass
  on w/rf2; vcs reset --hard "$head"; on round; made_again rf2
  denied "a commit that had passed, made anew, with refused files left out" "is as a review refused it" code rf2 rf2-0 pass "$(id w/rf2)"
  denied "refused files with a commit that had passed, made anew" "$same" code rf2 rf2-1 pass "$(id w/rf2)" "$list"
  echo two > "$REPO/.claude/loose/r"
  passes "with changed files" rf2 "$(id w/rf2)" "$list"
  new_step rf3; head=$(commit rf3)
  recorded "rf3: first failed review" code rf3 rf3-f1 fail "$head" "$list"
  recorded "rf3: second failed review" code rf3 rf3-f2 fail "$head" "$list"
  commit rf3 >/dev/null
  recorded "rf3: design clearance" verdict design rf3 rf3-d pass
  sleep 1.1; vcs commit --amend --no-edit; head=$(id HEAD)
  recorded "rf3: the new commit is recorded" step_cmd branch rf3 --branch "$head" --base "$head^1"
  denied "refused files with the unreviewed head of the round's tree made anew" "$same" code rf3 rf3-1 pass "$head" "$list"
  # passed later, with one more file
  begun rf4; head=$(commit rf4); on round
  recorded "rf4: first failed review" code rf4 rf4-f1 fail "$head" "$list"
  on w/rf4; commit rf4 >/dev/null; on round
  recorded "rf4: a pass before the clearance" code rf4 rf4-p pass "$(id w/rf4)" "$both"
  recorded "rf4: second failed review" code rf4 rf4-f2 fail "$head"
  recorded "rf4: design clearance" verdict design rf4 rf4-d pass
  made_again rf4
  passes "files that passed after they were refused" rf4 "$(id w/rf4)" "$both"
}
# an amend within the second of the commit gives the same id
made_again() { on "w/$1"; sleep 1.1; vcs commit --amend --no-edit; on round; } # <step>

# a pass that no stop hook confirmed, and one of an older rev, lift no refusal
uncounted_pass() {
  local first next last kind HOOKED=lapsed list=review.files=list:.claude/loose/r
  mkdir -p "$REPO/.claude/loose"; echo one > "$REPO/.claude/loose/r"
  begun lapsed; first=$(commit lapsed); on round
  recorded "lapsed: first failed review" claude_verdict review reviewer un1 fail "review.sha=$first" "$list"
  claude_dispatch call-un2 reviewer lapsed
  run bash "$BIN/event.sh" agent.start agent.name=un2 agent.id=un2 agent.role=reviewer agent.review.dispatch=call-un2 \
    agent.review.family=claude agent.review.type=reviewer agent.review.step=lapsed agent.review.attempt=int:1 >/dev/null
  recorded "lapsed: a pass without its stop" run bash "$BIN/event.sh" review.result review.step=lapsed review.try=int:1 \
    review.reviewer=un2 review.dispatch=call-un2 review.verdict=pass review.points=int:0 "review.sha=$first" "$list"
  on w/lapsed; next=$(commit lapsed); on round
  recorded "lapsed: second failed review" claude_verdict review reviewer un3 fail "review.sha=$next"
  on w/lapsed; last=$(commit lapsed); on round
  recorded "lapsed: design clearance" claude_verdict design reviewer-plan un-d pass
  on -B w/lapsed "$first"; vcs commit --amend --no-edit; on round
  recorded "lapsed: the branch is recorded again" step_cmd branch lapsed --branch w/lapsed
  for kind in unconfirmed superseded; do
    denied "a refused commit made anew, after a pass that is $kind" "$old" claude_verdict review reviewer "un-$kind" pass "review.sha=$(id w/lapsed)"
    [ "$kind" = superseded ] || { claude_stop call-un2 un2 reviewer; older_rev call-un2; }
  done
  denied "it does not close the step" 'fresh code review pass' step_cmd done lapsed "$(id w/lapsed)"
  on -B w/lapsed "$last"; vcs commit --amend --no-edit; on round
  denied "nor does such a pass lift the refusal of files" "same content as in a review that refused them" \
    claude_verdict review reviewer un4 pass "review.sha=$(id w/lapsed)" "$list"
}
older_rev() { # <dispatch>: the log as if the work had been dispatched again under a higher rev
  python3 - "$STATE/events.jsonl" "$1" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
row = next(e for e in rows if e["kind"] == "agent.dispatch" and e["dispatch"].get("id") == sys.argv[2])
row["dispatch"].update(work="w-un2", rev=1)
rows.append({**row, "id": "x-rev2", "dispatch": {**row["dispatch"], "id": "call-rev2", "rev": 2}})
open(sys.argv[1], "w").writelines(json.dumps(e, separators=(",", ":")) + "\n" for e in rows)
PY
}

# the commit to be made anew is a merge: the reviewed commits lie on its other side
merged_before() {
  local first
  begun me1; first=$(commit me1); on round
  recorded "me1: first failed review" code me1 me1-f1 fail "$first"
  recorded "me1: second failed review" code me1 me1-f2 fail "$first"
  on w/me1; commit me1 >/dev/null; on round; commit me1.other >/dev/null; vcs merge --no-ff -m 'merge: me1' w/me1
  recorded "me1: design clearance" verdict design me1 me1-d pass
  anew "a mended step merged into the round's tree" me1 round "$(id HEAD)"
  new_step me2; on -b w/me2 "$TRUNK"; first=$(commit me2); on round
  recorded "me2: first failed review" code me2 me2-f1 fail "$first"
  on w/me2; commit me2 >/dev/null; on round; commit me2.other >/dev/null; vcs merge --no-ff -m 'merge: me2' w/me2
  recorded "me2: the merge passes before the clearance" code me2 me2-p pass "$(id HEAD)"
  recorded "me2: second failed review" code me2 me2-f2 fail "$first"
  recorded "me2: design clearance" verdict design me2 me2-d pass
  anew "a merge that had passed, no branch recorded" me2 round "$(id HEAD)"
}

# the step's branch was put on another commit from before the clearance, outside its recorded base
moved_after() {
  local early
  on -b w/mo "$TRUNK"; commit mo >/dev/null; on round; new_step mo --branch w/mo
  on w/mo; commit mo >/dev/null; on round; returned mo
  on -b mo.next "$TRUNK"; early=$(GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' commit mo.n)
  on w/mo; vcs reset --hard "$early"; on round
  anew "an old commit on a branch that was moved" mo w/mo "$early"
}

# nobody planned the step, and the round takes steps with a plan only
bound_round() {
  local first second dir=.claude/bundles/main/parser
  mkdir -p "$REPO/$dir"; printf '## step bo\nx\n' > "$REPO/$dir/r1.plan.md"
  on -b w/bo "$TRUNK"; first=$(commit bo); second=$(commit bo); on round
  returned_at bo "$first"
  python3 - "$STATE/events.jsonl" "$dir" <<'PY'
import json, sys
row = json.loads(open(sys.argv[1]).readlines()[-1])
row = {key: row[key] for key in ("at", "ts", "rotationId", "head") if key in row}
row.update(id="x-bound", kind="rplan.start", rplan={"bundle": "parser", "n": 1, "file": sys.argv[2] + "/r1.plan.01234567.md"})
open(sys.argv[1], "a").write(json.dumps(row, separators=(",", ":")) + "\n")
PY
  UNDONE="is not planned" anew "a step nobody planned in a round bound to a plan" bo w/bo "$second"
}
