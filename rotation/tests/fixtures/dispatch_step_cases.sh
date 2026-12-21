# shellcheck shell=bash
# ── ROTATION_DISPATCH_STEP and the role-file note ───────────────────────
STATE="$TMP/state-step"; EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-1796000000-beef\n' > "$STATE/rotation.current"
henv bash "$KBIN/manager_log.sh" start >/dev/null
# conf <dispatch mode or -> <dispatch step or ->
conf() {
  printf 'ROTATION_MAX_COMMITTERS=0\n' > "$CONF"
  [ "$1" = - ] || printf 'ROTATION_DISPATCH_MODE=%s\n' "$1" >> "$CONF"
  [ "$2" = - ] || printf 'ROTATION_DISPATCH_STEP=%s\n' "$2" >> "$CONF"
}
decision() { printf '%s' "$1" | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t)["hookSpecificOutput"].get("permissionDecision", "allow") if t else "allow")'; }
context() { printf '%s' "$1" | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t)["hookSpecificOutput"].get("additionalContext", "") if t else "")'; }
REVIEW_NOTE="Review dispatch descriptions should start with <step>#<try>; this review's verdict will be advisory."
STEP_NOTE="Under ROTATION_DISPATCH_STEP=require a dispatch description starts with <step>#<try> (round#<n> for work outside any step); this one is recorded without a step."

conf enforce require
out=$(DESC="run the round" pre ts1 "$(role executor x)" rotation:executor)
expect_eq "require, enforce: an executor dispatch without a step is refused" "$(decision "$out")" deny
expect_has "…and the refusal says why" "$out" "ROTATION_DISPATCH_STEP=require: the description must start with <step>#<try>"
out=$(DESC="s3#0 build" pre ts0 "$(role worker x)" rotation:worker)
expect_eq "require, enforce: a worker on s3#0 names no try and is refused" \
  "$(decision "$out") $(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"]')" "deny (None, None)"
conf enforce warn
out=$(DESC="s3#0 build" pre ts0w "$(role worker x)" rotation:worker)
expect_eq "warn, enforce: a worker on s3#0 is allowed with its step, as before" \
  "$(decision "$out") $(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"]')" "allow ('s3', 0)"
conf - require
out=$(DESC="run the round" pre ts2 "$(role executor x)" rotation:executor)
expect_eq "require, mode not set: allowed, step null" "$(decision "$out") $(field "$EV" agent.dispatch 'e["dispatch"]["decision"], e["dispatch"]["step"]')" "allow ('allow', None)"
expect_eq "…with the note" "$(context "$out")" "$STEP_NOTE"
expect_eq "…and nothing held: the step rule refuses under enforce alone" "$(field "$EV" agent.dispatch 'e["dispatch"]["held"]')" "[]"
conf enforce require
out=$(DESC="round#1 close up" pre ts3 "$(role worker x)" rotation:worker)
expect_eq "require, enforce: a worker on round#1 is allowed" "$out $(field "$EV" agent.dispatch 'e["dispatch"]["step"]')" " round"
for t in reviewer reviewer-plan; do
  out=$(DESC="look" pre "ts-$t" "$(role "$t" x)" "rotation:$t")
  expect_eq "require, enforce: a $t dispatch without a step is allowed with the review note alone" \
    "$(decision "$out") [$(context "$out")]" "allow [$REVIEW_NOTE]"
done
# a subagent the kernel has no type for is not a dispatch the step rule covers
for t in Explore Plan; do
  out=$(DESC="find the callers" pre "tx-$t" "find the callers" "$t")
  expect_eq "require, enforce: a dispatch to $t without a step is allowed, nothing said" "$out" ""
done
conf - require
out=$(DESC="find the callers" pre tx-none "find the callers" Explore)
expect_eq "require, mode not set: an Explore dispatch without a step has no note" "$out" ""
conf enforce require

# a review under `round` is a review without a step: two fails do not hold round#<n>
for k in 1 2; do
  out=$(DESC="round#$k final look" pre "tr$k" "$(role reviewer "final $k")" rotation:reviewer)
  expect_eq "require, enforce: review round#$k is recorded without a step, with the review note" \
    "$(field "$EV" agent.dispatch 'e["dispatch"]["step"], e["dispatch"]["attempt"], e["dispatch"]["decision"]') [$(context "$out")]" \
    "(None, None, 'allow') [$REVIEW_NOTE]"
  transcript "ar$k" "tr$k" "final $k" claude-opus-5-6 medium
  stop "ar$k"
  henv bash "$KBIN/event.sh" review.result review.step=round review.try=int:"$k" review.reviewer="ar$k" review.dispatch="tr$k" \
    review.verdict=fail review.points=int:1 review.sha=HEAD >/dev/null 2>&1
done
expect_eq "…both verdicts are review.unlinked" "$(kinds "$EV" | tr ' ' '\n' | grep -cE '^review\.unlinked$') $(kinds "$EV" | tr ' ' '\n' | grep -cE '^(review\.result|step\.redesign)$')" "2 0"
out=$(DESC="round#3 tidy" pre tr3 "$(role worker x)" rotation:worker)
expect_eq "…and a worker on round#3 is still allowed" "$(decision "$out")" allow

# Codex registrations
cenv() { ( cd "$REPO" && env -u CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID=th-codex ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
conf - require
out=$(cenv bash "$KBIN/event.sh" agent.start agent.name=cr1 agent.id=cr1 agent.role=reviewer agent.review.dispatch=gen-r1 \
  agent.review.family=codex agent.review.type=reviewer agent.review.step=round agent.review.attempt=int:1 2>&1); rc=$?
expect_eq "require: a Codex reviewer registered under round is refused" "$rc $(kinds "$EV" | awk '{print $NF}')" "2 review.rejected"
expect_has "…naming a step of its own for the round's review" "$out" "final-review"
out=$(ROTATION_AGENT_ID=a-cw1 cenv bash "$KBIN/agent_log.sh" start cw1 worker gpt-6.3-astra t 2>&1); rc=$?
expect_eq "require: a Codex worker registered without ROTATION_AGENT_STEP is recorded" "$rc $(field "$EV" agent.start 'e["agent"]["name"], "step" in e["agent"]')" "0 ('cw1', False)"
expect_has "…with a warning" "$out" "warning: ROTATION_DISPATCH_STEP=require: cw1 registered without ROTATION_AGENT_STEP"
out=$(ROTATION_AGENT_STEP='s3#2' ROTATION_AGENT_ID=a-cw2 cenv bash "$KBIN/agent_log.sh" start cw2 worker gpt-6.3-astra t 2>&1); rc=$?
expect_eq "…with s3#2: agent.step and agent.attempt, no warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"], e["agent"]["step"], e["agent"]["attempt"]') $(printf '%s' "$out" | grep -c warning)" "0 ('cw2', 's3', 2) 0"
for v in 's3#0' s3 '#2'; do
  out=$(ROTATION_AGENT_STEP="$v" ROTATION_AGENT_ID="a-cwx$v" cenv bash "$KBIN/agent_log.sh" start "cwx$v" worker gpt-6.3-astra t 2>&1); rc=$?
  expect_eq "ROTATION_AGENT_STEP=$v is not <step>#<try>: recorded without step or attempt" \
    "$rc $(field "$EV" agent.start 'e["agent"]["name"], "step" in e["agent"], "attempt" in e["agent"]')" "0 ('cwx$v', False, False)"
  expect_has "…with a warning naming it" "$out" "warning: ROTATION_AGENT_STEP '$v' is not <step>#<try>"
done
out=$(ROTATION_AGENT_ID=a-crv cenv bash "$KBIN/agent_log.sh" start crv reviewer gpt-6.3-astra t 2>&1)
expect_eq "require: a Codex reviewer registered without ROTATION_AGENT_STEP has no step warning" "$(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" 0
out=$(ROTATION_AGENT_ID=a-hw1 henv bash "$KBIN/agent_log.sh" start hw1 worker claude-opus-5-6 t 2>&1); rc=$?
expect_eq "require: a worker registered from a Claude session without ROTATION_AGENT_STEP has no step warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" "0 hw1 0"
# a designer's kernel role is manager; only a manager segment registered without a type is exempt
out=$(ROTATION_AGENT_TYPE=designer ROTATION_AGENT_ID=a-cd1 cenv bash "$KBIN/agent_log.sh" start cd1 manager gpt-6.3-astra t 2>&1); rc=$?
expect_eq "require: a Codex designer registered without ROTATION_AGENT_STEP is recorded" "$rc $(field "$EV" agent.start 'e["agent"]["name"]')" "0 cd1"
expect_has "…with a warning" "$out" "warning: ROTATION_DISPATCH_STEP=require: cd1 registered without ROTATION_AGENT_STEP"
out=$(cenv bash "$KBIN/agent_log.sh" start seg1 manager gpt-6.3-astra m 2>&1); rc=$?
expect_eq "require: a Codex manager segment without a type or ROTATION_AGENT_STEP is recorded without the step warning" \
  "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c ROTATION_DISPATCH_STEP)" "0 seg1 0"

# warn, or nothing set: the step rule is off, the role-file note is not
for v in warn -; do
  conf enforce "$v"
  out=$(DESC="run the round" pre "tw-$v" "$(role executor x)" rotation:executor)
  expect_eq "step rule $v: an executor without a step is allowed, nothing said" "$out" ""
  out=$(DESC="round#1 final look" pre "twr-$v" "$(role reviewer x)" rotation:reviewer)
  expect_eq "step rule $v: a review on round#1 keeps the step round" "$out $(field "$EV" agent.dispatch 'e["dispatch"]["step"]')" " round"
  out=$(cenv bash "$KBIN/event.sh" agent.start agent.name="crw-$v" agent.id="crw-$v" agent.role=reviewer agent.review.dispatch="gen-rw-$v" \
    agent.review.family=codex agent.review.type=reviewer agent.review.step=round agent.review.attempt=int:1 2>&1); rc=$?
  expect_eq "step rule $v: a Codex reviewer registered under round is recorded" "$rc $(kinds "$EV" | awk '{print $NF}')" "0 agent.start"
  out=$(ROTATION_AGENT_ID="a-cww-$v" cenv bash "$KBIN/agent_log.sh" start "cww-$v" worker gpt-6.3-astra t 2>&1); rc=$?
  expect_eq "step rule $v: a Codex worker without ROTATION_AGENT_STEP is recorded, no warning" \
    "$rc $(field "$EV" agent.start 'e["agent"]["name"]') $(printf '%s' "$out" | grep -c warning)" "0 cww-$v 0"
done
conf - -
out=$(DESC="s4#1 build" pre tn1 "build it" rotation:worker)
expect_eq "no role file in the prompt: allowed with the note" "$(decision "$out") [$(context "$out")]" \
  "allow [Start the prompt with: Read $KDIR/roles/worker.md first (hardev agent brief worker prints it as role_file).]"
out=$(DESC="s4#1 build" pre tn2 "$(role worker "build it")" rotation:worker)
expect_eq "the role file in the prompt: no note" "$out" ""
out=$(DESC="look" pre tn4 "look at it" rotation:reviewer)
expect_eq "a review without a step or the role file: one note, both sentences" "$(context "$out")" \
  "$REVIEW_NOTE Start the prompt with: Read $KDIR/roles/reviewer.md first (hardev agent brief reviewer prints it as role_file)."
conf - require
printf 'ROTATION_AGENT_TYPE_WORKER=mywork\n' >> "$CONF"
out=$(DESC="s4#1 build" pre tn6 "build it" mywork)
expect_eq "a project's own type without the kernel's role file: no note" "$out" ""
conf - require
out=$(DESC="build" pre tn5 "build it" rotation:worker)
expect_eq "require, a worker without a step or the role file: one note, both sentences" "$(context "$out")" \
  "$STEP_NOTE Start the prompt with: Read $KDIR/roles/worker.md first (hardev agent brief worker prints it as role_file)."
: > "$CONF"
