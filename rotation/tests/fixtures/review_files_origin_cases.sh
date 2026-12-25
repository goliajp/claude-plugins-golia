# shellcheck shell=bash
# steps whose earlier reviews are under another id or in another round; run by review_files_cases.sh

# a step added in place of a dropped one was reviewed under the other id
replaced_step_cases() {
  cleared gone job/gone
  recorded "$BACKEND: the step is dropped" quiet step_cmd drop gone another way
  recorded "$BACKEND: another takes its place" quiet step_cmd add gone-b --class general --from gone work
  recorded "$BACKEND: gone-b: design clearance" verdict design gone-b g2-d pass
  denied "$BACKEND: content reviewed under the replaced step is refused" "$same" code gone-b g2-same pass job/gone
  echo three > "$REPO/job/gone"
  recorded "$BACKEND: changed content is recorded" code gone-b g2-new pass job/gone
  recorded "$BACKEND: gone-b: the step completes" quiet step_cmd done gone-b HEAD
}

# a held step's earlier reviews are in the round it was carried from, a split child's are its parent's
lineage_cases() {
  local f=job/held side main
  main=$("$VCS" -C "$REPO" rev-parse --abbrev-ref HEAD)
  (cd "$REPO" && "$VCS" checkout -b later && echo l > l && "$VCS" add l && "$VCS" commit -m 'chore: later') >/dev/null 2>&1
  side=$("$VCS" -C "$REPO" rev-parse HEAD)
  (cd "$REPO" && "$VCS" checkout "$main") >/dev/null 2>&1
  eq "$BACKEND: the later commit is not the round's head" "$([ "$side" != "$("$VCS" -C "$REPO" rev-parse HEAD)" ] && echo yes)" yes
  echo one > "$REPO/job/ahead"
  new_step ahead
  for n in 1 2 3 4; do
    recorded "$BACKEND: ahead: failed review $n" verdict review ahead ah-f$n fail "review.sha=$side" review.files=list:job/ahead
    [ $n != 2 ] || recorded "$BACKEND: ahead: design clearance" verdict design ahead ah-d1 pass
  done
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
  recorded "$BACKEND: ahead gets a new plan" quiet step_cmd rule ahead change-plan --plan "$TMP/plan.md" --reason redesign
  recorded "$BACKEND: ahead: second design clearance" verdict design ahead ah-d2 pass
  denied "$BACKEND: a commit and content reviewed in the round before are refused" "$same" \
    verdict review ahead ah-same pass "review.sha=$side" review.files=list:job/ahead
  echo two > "$REPO/job/ahead"
  recorded "$BACKEND: that commit with changed content is recorded" verdict review ahead ah-new pass "review.sha=$side" review.files=list:job/ahead
  recorded "$BACKEND: and completes the carried step" quiet step_cmd done ahead "$side"
  recorded "$BACKEND: the carried parent is split" quiet step_cmd rule parent split --into child-a,child-b --reason narrower
  next_round "r-files-3"
  recorded "$BACKEND: a split child is added a round later" quiet step_cmd add child-a --class general --from parent work
  recorded "$BACKEND: child: design clearance" verdict design child-a c-d pass
  denied "$BACKEND: content reviewed under the parent is refused" "$same" code child-a c-same pass $f
  echo five > "$REPO/$f"
  recorded "$BACKEND: changed content of the child is recorded" code child-a c-new pass $f
}

# the ids of an earlier round's split children are free again: a step that takes such an id with --from is still
# compared with the step it replaces in its own round, not with the parent of that old split
reused_split_id_cases() {
  local n kind
  for kind in kept bare; do  # whether the parent of the old split recorded the content of its files
    new_step $kind
    echo old > "$REPO/job/$kind"
    for n in 1 2 3 4; do
      if [ $kind = kept ]; then recorded "$BACKEND: $kind: old failed review $n" code $kind $kind-o$n fail job/$kind
      else recorded "$BACKEND: $kind: old failed review $n" verdict review $kind $kind-o$n fail review.sha=HEAD; fi
      [ $n != 2 ] || recorded "$BACKEND: $kind: old design clearance" verdict design $kind $kind-od pass
    done
    recorded "$BACKEND: $kind: split" quiet step_cmd rule $kind split --into $kind-b,$kind-c --reason narrower
    recorded "$BACKEND: $kind-b is added" quiet step_cmd add $kind-b --class general --from $kind work
    recorded "$BACKEND: $kind-c is added" quiet step_cmd add $kind-c --class general --from $kind work
  done
  next_round "r-reused"
  for kind in kept bare; do
    cleared $kind job/$kind
    recorded "$BACKEND: $kind is dropped" quiet step_cmd drop $kind another way
    recorded "$BACKEND: $kind-b takes its place" quiet step_cmd add $kind-b --class general --from $kind work
    recorded "$BACKEND: $kind-b: design clearance" verdict design $kind-b $kind-bd pass
    denied "$BACKEND: $kind-b: unchanged content of the replaced step is refused" "$same" code $kind-b $kind-b1 pass job/$kind
  done
  denied "$BACKEND: bare-b: nor does a statement pass it" 'does not apply' code bare-b bare-b2 pass job/bare "$stated"
}

# a split child added a round later is compared with the step that was split, not with a new step of the same name;
# when the log no longer holds the split, no pass is recorded
reused_parent_id_cases() {
  local n id
  for id in orig lost; do
    new_step $id
    echo old > "$REPO/job/$id"
    for n in 1 2 3 4; do
      recorded "$BACKEND: $id: failed review $n" code $id $id-p$n fail job/$id
      [ $n != 2 ] || recorded "$BACKEND: $id: first design clearance" verdict design $id $id-pd pass
    done
    recorded "$BACKEND: $id: split" quiet step_cmd rule $id split --into $id-x,$id-y --reason narrower
  done
  next_round "r-parent-2"
  next_round "r-parent-3"  # the children wait through a whole round
  for id in orig lost; do
    new_step $id
    echo new > "$REPO/job/$id-2"
    recorded "$BACKEND: $id: a new step of that name is reviewed" code $id $id-n1 fail job/$id-2
    recorded "$BACKEND: $id-x is added" quiet step_cmd add $id-x --class general --from $id work
    recorded "$BACKEND: $id-x: design clearance" verdict design $id-x $id-xd pass
  done
  denied "$BACKEND: unchanged content of the step that was split is refused" "$same" code orig-x orig-x1 pass job/orig
  denied "$BACKEND: nor does a statement pass it" 'does not apply' code orig-x orig-x2 pass job/orig "$stated"
  echo newer > "$REPO/job/orig"
  recorded "$BACKEND: changed, it is recorded, and the new step's file is not asked for" code orig-x orig-x3 pass job/orig
  recorded "$BACKEND: orig-x: the step completes" quiet step_cmd done orig-x HEAD
  python3 - "$STATE/events.jsonl" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
kept = [row for row in rows if not (row["kind"] == "step.ruling" and row["step"]["id"] == "lost")]
assert len(kept) == len(rows) - 1
with open(sys.argv[1], "w", encoding="utf-8") as out:
    out.writelines(json.dumps(row) + "\n" for row in kept)
PY
  denied "$BACKEND: a child whose split is not in the log is refused" 'does not show which step' code lost-x lost-x1 pass job/lost
  denied "$BACKEND: also with a statement" 'does not show which step' code lost-x lost-x2 pass job/lost "$stated"
}
