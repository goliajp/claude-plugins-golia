# shellcheck shell=bash
STATE="$TMP/rework-plan-state"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-bound\n' > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
bundle_cmd() { run bash "$BIN/bundle.sh" "$@"; }
bundle_cmd open ruling-plan fixture >/dev/null || exit 1
plan_dir="$REPO/.claude/bundles/main/ruling-plan"
write_ruling_plan() {
  cat <<EOF
# plan
- base: HEAD
- goal: \`git status --short\`
- expect: ready
- budget: 1 commit

## step change
- class: general
- intent: $1
- change: \`src/stub.rs\` (new)
- affected: \`git grep -n needle -- src/\` hits=0 — the new entry point has no callers at the base
- claim: src/**
- how: add the new file
- accept: \`git status --short\`
- expect: ready
- baseline: empty
- deps: none
EOF
}
write_ruling_plan initial > "$plan_dir/r1.plan.md"
write_ruling_plan changed > "$plan_dir/r2.plan.md"
bundle_cmd rplan accept ruling-plan 1 >/dev/null || exit 1
bundle_cmd rplan start ruling-plan 1 >/dev/null || exit 1
step_cmd add change --class general --plan "$plan_dir/r1.plan.md#change" plan >/dev/null || exit 1
for i in 1 2; do rework_verdict change "plan-fail-$i" review.result fail >/dev/null || exit 1; done
rework_verdict change plan-clear design.review pass >/dev/null || exit 1
for i in 3 4; do rework_verdict change "plan-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'a bound change-plan refuses a sibling plan without acceptance' 'requires an accepted round plan' step_cmd rule change change-plan --plan "$plan_dir/r2.plan.md#change" --reason next
bundle_cmd rplan accept ruling-plan 2 --pre >/dev/null || exit 1
denied 'pre-acceptance alone cannot authorize a change-plan' 'requires an accepted round plan' step_cmd rule change change-plan --plan "$plan_dir/r2.plan.md#change" --reason next
bundle_cmd rplan accept ruling-plan 2 >/dev/null || exit 1
for accepted_plan in "$plan_dir"/r2.plan.*.md; do :; done
write_ruling_plan drifted > "$plan_dir/r2.plan.md"
denied 'a changed editable file loses its acceptance' 'requires an accepted round plan' step_cmd rule change change-plan --plan "$plan_dir/r2.plan.md#change" --reason next
step_cmd rule change change-plan --plan "$accepted_plan#change" --reason next >/dev/null
eq 'a matching frozen accepted plan can resolve the manager hold' "$?" 0
denied 'changing the plan still requires a fresh design review' 'held for design-required' step_cmd done change HEAD

STATE="$TMP/rework-no-rotation"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
step_cmd add cold --class general before opening >/dev/null
eq 'a cold step add keeps its existing successful exit' "$?" 0
python3 - "$EV" <<'PY'
import json, sys
with open(sys.argv[1]) as source:
    record, = map(json.loads, source)
assert record["kind"] == "step.add" and record["rotationId"] is None and record["step"]["id"] == "cold"
PY
eq 'a cold step add preserves null rotation ownership' "$?" 0
