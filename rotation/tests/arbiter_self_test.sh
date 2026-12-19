#!/usr/bin/env bash
#
# Self-test for arbiter.sh: constructed event logs for each rung of the ladder, the budgets, the project overrides
# (ROTATION_LADDER_BUDGETS, ROTATION_PLAN_MODE=bundles), the idempotency key, and event.sh's check of
# review.result / debug.result. A throwaway repository and state; nothing reaches a project's logs.
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] in [$2]" ;; *) ok "$1" ;; esac; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
mkdir -p "$REPO"; g init -q -b develop; echo a > "$REPO/a.txt"; g add a.txt; g commit -q -m "feat: first"
cd "$TMP" || exit 1

# a fresh log per case: EV, ROT, state dir; events get increasing past timestamps (T), so a suggestion the arbiter
# records (at the real time) always comes after them
T=0
fresh() {
  CASE="$TMP/$1"; mkdir -p "$CASE"; EV="$CASE/events.jsonl"; : > "$EV"
  printf '{"rotationId":"r-one","at":"x","ts":1,"project":"repo","trigger":"self","prevHead":"x"}\n' > "$CASE/rot.jsonl"
  T=$(( $(date +%s) - 50000 ))
}
ev() { T=$((T + 10)); printf '{"at":"x","ts":%s,"rotationId":"r-one","head":"x",%s}\n' "$T" "$1" >> "$EV"; }
evnow() { printf '{"at":"x","ts":%s,"rotationId":"r-one","head":"x",%s}\n' "$(( $(date +%s) + $1 ))" "$2" >> "$EV"; }
envs() { env ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF="${CONF:-/dev/null}" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$CASE/state" \
  HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$CASE/rot.jsonl" ROTATION_BASE_BRANCH=develop "$@"; }
arb() { envs bash "$BIN/arbiter.sh" "$@" 2>&1; }
# conf <KEY=value>...: a rotation.conf holding them (the arbiter's keys are read from the conf only)
conf() { local f; f=$(mktemp "$TMP/conf.XXXXXX"); printf '%s\n' "$@" > "$f"; echo "$f"; }
count() { grep -c "\"kind\":\"$1\"" "$EV" | tr -d ' '; }

# the start every log shares: a general step, try 1 at main, its dispatch and the worker's end
opening() {
  ev '"kind":"step.add","step":{"id":"s3","class":"general","planVersion":"3fa1c2d0","classifiedBy":"plan-only:claude-fable-5-2","claim":["crates/pdf-core/**"],"text":"t"}'
  ev "\"kind\":\"step.start\",\"step\":{\"id\":\"s3\",\"base\":\"aaa111\",\"tier\":\"${1:-main}\"}"
  ev "\"kind\":\"agent.dispatch\",\"dispatch\":{\"id\":\"d1\",\"step\":\"s3\",\"attempt\":1,\"subagentType\":\"rotation:worker\",\"model\":${2:-null},\"effort\":null,\"expected\":{\"tier\":\"${1:-main}\",\"model\":\"claude-opus-5-5\",\"effort\":\"medium\"}}"
}
reviewer() { ev "\"kind\":\"agent.verified\",\"check\":{\"agentId\":\"$1\",\"subagentType\":\"rotation:reviewer\",\"step\":null}"; }
done_try() {  # done_try <try> <sha> [<gate fail count>]
  ev "\"kind\":\"agent.end\",\"agent\":{\"id\":\"w$1\",\"name\":\"w$1\",\"role\":\"worker\"},\"dispatch\":{\"id\":\"d$1\"},\"actual\":{\"model\":\"claude-opus-5-5\",\"effort\":\"medium\",\"calls\":61,\"maxContext\":182000}}"
  ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s3\",\"try\":$1,\"evidence\":\"$2\",\"sha\":\"$2\"}"
  ev "\"kind\":\"step.features\",\"step\":{\"id\":\"s3\",\"try\":$1,\"sha\":\"$2\",\"files\":6,\"crates\":2,\"diffLines\":392,\"outOfClaim\":0,\"calls\":61,\"maxContext\":182000,\"source\":\"vcs\"}"
}
gate() { ev "\"kind\":\"gate.end\",\"gate\":{\"sha\":\"$1\",\"pass\":412,\"fail\":$2,\"skip\":3,\"log\":\"/tmp/g.log\"}"; }
review() { ev "\"kind\":\"review.result\",\"review\":{\"step\":\"s3\",\"try\":$1,\"sha\":\"x\",\"verdict\":\"$2\",\"points\":$3,\"reviewer\":\"rv$1\"}"; }
try_n() {  # try_n <try> <attempt> <tier> <as> <base>
  ev "\"kind\":\"step.try\",\"step\":{\"id\":\"s3\",\"try\":$1,\"attempt\":$2,\"tier\":\"$3\",\"as\":\"$4\",\"base\":\"$5\"}"
  ev "\"kind\":\"agent.dispatch\",\"dispatch\":{\"id\":\"d$1\",\"step\":\"s3\",\"attempt\":$2,\"subagentType\":\"rotation:worker\",\"expected\":{\"tier\":\"$3\"}}"
}

# log 1: a correct product → pass, once the review is in
fresh log1; opening; reviewer rv1; done_try 1 bbb222
out=$(arb); expect_has "1a after the features: wait (no check, review pending)" "$out" "ARBITER wait step=s3 try=1 reason=no check on its commit, review pending"
gate bbb222 0
out=$(arb); expect_has "1b after a passing gate: still waiting for the review" "$out" "ARBITER wait step=s3 try=1 reason=review pending"
expect_eq "1c nothing recorded while waiting" "$(count arbiter.suggest)" 0
review 1 pass 0
out=$(arb); expect_has "1d after the review: pass" "$out" "ARBITER pass step=s3 try=1 attempt=1 class=general tier=main rung=0 key=r-one/-/s3/3fa1c2d0/1/pass reason=clean"
expect_eq "1e one arbiter.suggest" "$(count arbiter.suggest)" 1
expect_eq "1f no step.misclassified (6 files / 2 crates / 392 lines: inside general, above mech)" "$(count step.misclassified)" 0
out=$(arb); expect_has "1g the same call again prints the recorded one, duplicate" "$out" "rung=0 key=r-one/-/s3/3fa1c2d0/1/pass reason=clean duplicate"
expect_eq "1h still one arbiter.suggest" "$(count arbiter.suggest)" 1

# log 2: passes its tests, fails review twice → retry-same, then escalate (wouldPermit, observe)
log2() {
  fresh "$1"; opening "${2:-main}"; reviewer rv1; reviewer rv2; done_try 1 bbb222; gate bbb222 0; review 1 fail 3
}
log2 log2; out=$(arb)
expect_has "2a review fail on try 1 → retry-same" "$out" "ARBITER retry-same step=s3 try=1 attempt=1 class=general tier=main rung=3"
expect_has "2b reason names the review" "$out" "reason=review:fail(3)"
try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(arb)
expect_has "2c review fail after the retry → escalate" "$out" "ARBITER escalate step=s3 try=2 attempt=2 class=general tier=main rung=4"
expect_has "2d its reason" "$out" "reason=review:fail(2)"
expect_has "2e observe: wouldPermit best's model" "$out" "wouldPermit=rotation:worker:claude-fable-5-2/medium"
expect_eq "2f observe: no permit issued" "$(count permit.issue)" 0
expect_has "2g the event carries wouldPermit toTier best" "$(tail -1 "$EV")" '"toTier":"best"'
# enforce: the same log issues the permit, its id from the key
log2 log2e; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(CONF=$(conf ROTATION_ARBITER_MODE=enforce) arb)
expect_has "2h enforce: the line names the permit" "$out" "permit=p-"
expect_eq "2i enforce: one permit.issue" "$(count permit.issue)" 1
# variant: the step already runs at best → debug
log2 log2b best; try_n 2 2 best retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(arb); expect_has "2j at best the escalation is skipped: debug" "$out" "ARBITER debug step=s3 try=2 attempt=2 class=general tier=best rung=5"
# overrides
log2 log2o; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(CONF=$(conf ROTATION_LADDER_BUDGETS=escalate=0) arb); expect_has "2k ROTATION_LADDER_BUDGETS=escalate=0: debug instead" "$out" "ARBITER debug step=s3 try=2"
expect_not "2l … and no escalate" "$out" "ARBITER escalate"
log2 log2u; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(CONF=$(conf ROTATION_PLAN_MODE=bundles) arb); expect_has "2m bundles: back to the designer (replan) after the retry" "$out" "ARBITER replan step=s3 try=2 attempt=2 class=general tier=main rung=6"
expect_not "2n bundles: never escalate" "$out" "escalate"
log2 log2v; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(CONF=$(conf ROTATION_PLAN_MODE=bundles ROTATION_LADDER_BUDGETS=debug=1) arb)
expect_has "2o bundles with a debug budget: debug, report-only" "$out" "ARBITER debug step=s3 try=2"
expect_has "2p … the line says report-only" "$out" "report-only"
expect_has "2q … the event says commit false" "$(tail -1 "$EV")" '"commit":false'

# log 3: the runner times out → rerun-same (job), recorded once; the rerun passes → pass at attempt 1
fresh log3; opening; reviewer rv1; done_try 1 bbb222
ev '"kind":"remote.start","remote":{"kind":"gate","log":"/tmp/g1.log","sha":"bbb222","host":"lx64"}'
ev '"kind":"remote.end","remote":{"kind":"gate","log":"/tmp/g1.log","sha":"bbb222","status":"timeout","rc":124}'
out=$(arb --after gate --rc 124 --sha bbb222)
expect_has "3a timeout → rerun-same what=job" "$out" "ARBITER rerun-same step=s3 try=1 attempt=1 class=general tier=main rung=2 what=job key=r-one/-/s3/3fa1c2d0/1/rerun-same"
out=$(arb --after gate --rc 124 --sha bbb222)
expect_has "3b the same notice again: duplicate" "$out" "duplicate"
expect_eq "3c one arbiter.suggest for the key" "$(grep -c '"key":"r-one/-/s3/3fa1c2d0/1/rerun-same"' "$EV" | tr -d ' ')" 1
gate bbb222 0; review 1 pass 0
out=$(arb); expect_has "3d the rerun passes: pass, attempt still 1" "$out" "ARBITER pass step=s3 try=1 attempt=1"
# the adapter's exit code alone (no remote.end): 75 is the environment's
fresh log3b; opening; done_try 1 bbb222
out=$(arb --after gate --rc 75 --sha bbb222); expect_has "3e adapter exit 75 → rerun-same" "$out" "ARBITER rerun-same step=s3 try=1"

# log 4: the wrong model → launch-chain before the result, attempt not counted
fresh log4; opening main '"claude-sonnet-5-5"'; done_try 1 bbb222
ev '"kind":"agent.deviation","check":{"dispatch":"d1","step":"s3","attempt":1,"agentId":"w1","subagentType":"rotation:worker","diff":["model"],"expected":{"model":"claude-opus-5-5","effort":"medium"},"actual":{"model":"claude-sonnet-5-5","effort":"low"}}'
gate bbb222 4
out=$(arb); expect_has "4a deviation + failing gate → launch-chain" "$out" "ARBITER launch-chain step=s3 try=1 attempt=1 class=general tier=main rung=1"
expect_has "4b the reason names the deviation" "$out" "reason=deviation:model(expected claude-opus-5-5, actual claude-sonnet-5-5)"
fresh log4b; opening; done_try 1 bbb222
ev '"kind":"agent.unverified","check":{"dispatch":"d1","step":"s3","attempt":1,"agentId":"w1","reason":"model and effort not in the transcript"}'
gate bbb222 4
out=$(arb); expect_has "4c no evidence of the model → launch-chain reason=no-evidence" "$out" "rung=1 key=r-one/-/s3/3fa1c2d0/1/launch-chain reason=no-evidence"

# log 5: an unsatisfiable plan → retry-same, escalate, debug, replan; then the budgets
log5() {
  fresh "$1"; opening; done_try 1 bbb222; gate bbb222 12; arb >/dev/null
  try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 12; out2=$(arb)
  try_n 3 3 best escalate ccc333; done_try 3 ddd444; gate ddd444 11; out3=$(arb)
  try_n 4 4 best debug ddd444
}
log5 log5
expect_has "5a after the retry fails: escalate" "$out2" "ARBITER escalate step=s3 try=2 attempt=2"
expect_has "5b after the escalation fails: debug" "$out3" "ARBITER debug step=s3 try=3 attempt=3 class=general tier=best rung=5"
ev '"kind":"debug.result","debug":{"step":"s3","try":4,"cause":"plan","report":"r.md"}'
out=$(arb); expect_has "5c debug says plan → replan" "$out" "ARBITER replan step=s3 try=4 attempt=4 class=general tier=best rung=6 key=r-one/-/s3/3fa1c2d0/4/replan reason=debug:plan"
expect_eq "5d four suggestions in all" "$(count arbiter.suggest)" 4
ev '"kind":"step.replan","step":{"id":"s3","from":"3fa1c2d0","to":"9b2e7f14"}'
out=$(arb); expect_eq "5e after step.replan the old try is not judged again" "$out" ""
ev '"kind":"step.try","step":{"id":"s3","try":5,"attempt":4,"tier":"main","as":"replan","base":"ddd444"}'
ev '"kind":"debug.result","debug":{"step":"s3","try":5,"cause":"plan","report":"r2.md"}'
out=$(arb); expect_has "5f (a) plan again under the new version: to-manager (replan budget 1)" "$out" "ARBITER to-manager step=s3 try=5"
expect_has "5g … keyed under the new version" "$out" "/s3/9b2e7f14/5/to-manager"
log5 log5b
ev '"kind":"debug.result","debug":{"step":"s3","try":4,"cause":"code","report":"r.md"}'
done_try 4 eee555; gate eee555 3
out=$(arb); expect_has "5h (b) debug fixed the code, the gate still fails: to-manager" "$out" "ARBITER to-manager step=s3 try=4"

# mech class: no debug rung; after retry and escalation, back to design
fresh mech
ev '"kind":"step.add","step":{"id":"s3","class":"mech","planVersion":"aa","text":"t"}'
ev '"kind":"step.start","step":{"id":"s3","base":"aaa111","tier":"main"}'
done_try 1 bbb222; gate bbb222 1; arb >/dev/null
try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 1; arb >/dev/null
try_n 3 3 best escalate ccc333; done_try 3 ddd444; gate ddd444 1
out=$(arb); expect_has "6a mech: after retry and escalation → replan" "$out" "ARBITER replan step=s3 try=3"

# the measuring tool must fail: a step larger than its class, and a step without one
fresh size
ev '"kind":"step.add","step":{"id":"s3","class":"mech","planVersion":"aa","text":"t"}'
ev '"kind":"step.start","step":{"id":"s3","base":"aaa111","tier":"main"}'
done_try 1 bbb222
ev '"kind":"step.misclassified","step":{"id":"s3","try":1,"direction":"under","declared":"mech","observed":"general","over":{"files":12}}'
gate bbb222 2
out=$(arb); expect_has "7a a failing try of an under-classified step: judged as the observed class" "$out" "class=general"
expect_eq "7b … and step.reclass is recorded" "$(count step.reclass)" 1
fresh over
ev '"kind":"step.add","step":{"id":"s3","class":"general","planVersion":"aa","text":"t"}'
ev '"kind":"step.start","step":{"id":"s3","base":"aaa111","tier":"main"}'
ev '"kind":"step.done","step":{"id":"s3","try":1,"evidence":"bbb222","sha":"bbb222"}'
ev '"kind":"step.features","step":{"id":"s3","try":1,"sha":"bbb222","files":2,"crates":1,"diffLines":40,"outOfClaim":0,"source":"vcs"}'
reviewer rv1; gate bbb222 0; review 1 pass 0
out=$(arb); expect_has "7c a small general step passing first time" "$out" "ARBITER pass step=s3 try=1"
expect_has "7d … is recorded as classified over" "$(grep step.misclassified "$EV")" '"direction":"over"'
fresh noclass
ev '"kind":"step.add","step":{"id":"s3","class":null,"text":"t"}'
ev '"kind":"step.start","step":{"id":"s3","base":"aaa111","tier":"main"}'
ev '"kind":"step.done","step":{"id":"s3","try":1,"evidence":"bbb222","sha":"bbb222"}'
gate bbb222 0
out=$(arb); expect_has "7e a step without a class passes with the flag no-class, never as checked" "$out" "flags=no-class"

# observe: a dispatch for the step after a retry-same with no step.try opens try 2 (inferred)
log2 infer
arb >/dev/null
evnow 99 '"kind":"agent.dispatch","dispatch":{"id":"denied-sonnet","decision":"deny","step":"s3","attempt":2,"subagentType":"rotation:worker-sonnet","type":"worker-sonnet"}'
out=$(arb); expect_has "8 Sonnet denial does not advance the attempt" "$out" "ARBITER retry-same step=s3 try=1"
evnow 100 '"kind":"agent.dispatch","dispatch":{"id":"d2","step":"s3","attempt":2,"subagentType":"rotation:worker","expected":{"tier":"main"}}'
out=$(arb); expect_has "8 a dispatch after the suggestion is the next try, inferred" "$out" "ARBITER wait step=s3 try=2 reason=step not done"

fresh infer_sonnet; opening; reviewer rv1; done_try 1 bbb222; gate bbb222 1
out=$(arb); expect_has "8 Sonnet fixture starts with a product retry" "$out" "ARBITER retry-same step=s3 try=1"
evnow 100 '"kind":"agent.dispatch","dispatch":{"id":"sonnet-rework","decision":"allow","step":"s3","attempt":1,"subagentType":"rotation:worker-sonnet","type":"worker-sonnet","expected":{"tier":"main"}}'
out=$(arb); expect_has "8 an allowed legacy Sonnet rework dispatch advances the attempt" "$out" "ARBITER wait step=s3 try=2 reason=step not done"

fresh resume_sonnet; opening; done_try 1 bbb222
out=$(arb --after gate --rc 124 --sha bbb222)
expect_has "8 Sonnet recovery fixture starts with an environment rerun" "$out" "ARBITER rerun-same step=s3 try=1"
evnow 100 '"kind":"agent.dispatch","dispatch":{"id":"sonnet-resume","decision":"allow","step":"s3","attempt":1,"subagentType":"rotation:worker-sonnet","type":"worker-sonnet","expected":{"tier":"sonnet-medium"}}'
evnow 101 '"kind":"step.done","step":{"id":"s3","try":1,"evidence":"bbb222","sha":"bbb222"}'
out=$(arb --after gate --rc 124 --sha bbb222)
expect_has "8 a Sonnet recovery opens try 2 without consuming an attempt" "$out" "ARBITER rerun-same step=s3 try=2 attempt=1"
evnow 200 '"kind":"agent.dispatch","dispatch":{"id":"sonnet-resume-again","decision":"allow","step":"s3","attempt":1,"subagentType":"rotation:worker-sonnet","type":"worker-sonnet","expected":{"tier":"sonnet-medium"}}'
evnow 201 '"kind":"step.done","step":{"id":"s3","try":1,"evidence":"bbb222","sha":"bbb222"}'
out=$(arb --after gate --rc 124 --sha bbb222)
expect_has "8 a third environment fault exhausts the Sonnet recovery budget" "$out" "ARBITER to-manager step=s3 try=3 attempt=1"

# one failing gate over two steps with no verdict: nobody is blamed
fresh unattr
echo b > "$REPO/b.txt"; g add b.txt; g commit -q -m "feat: b"; c1=$(g rev-parse HEAD)
echo c > "$REPO/c.txt"; g add c.txt; g commit -q -m "feat: c"; c2=$(g rev-parse HEAD)
for s in s1 s2; do ev "\"kind\":\"step.add\",\"step\":{\"id\":\"$s\",\"class\":\"mech\",\"text\":\"t\"}"; ev "\"kind\":\"step.start\",\"step\":{\"id\":\"$s\",\"base\":\"aaa\"}"; done
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s1\",\"try\":1,\"evidence\":\"$c1\",\"sha\":\"$c1\"}"
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s2\",\"try\":1,\"evidence\":\"$c2\",\"sha\":\"$c2\"}"
ev "\"kind\":\"gate.end\",\"gate\":{\"sha\":\"$c2\",\"pass\":1,\"fail\":1,\"skip\":0}"
out=$(arb); expect_has "9a a gate covering two open steps: unattributed" "$out" "ARBITER unattributed steps=s1,s2 check=gate:$c2"
expect_eq "9b … nothing recorded" "$(count arbiter.suggest)" 0

# a final step.fail goes to the manager
fresh final; opening
ev '"kind":"step.fail","step":{"id":"s3","try":1,"evidence":"cannot build on this host","final":true}'
out=$(arb); expect_has "10 step.fail --final → to-manager" "$out" "ARBITER to-manager step=s3 try=1 attempt=1 class=general tier=main rung=7"

# off mode: nothing
fresh off; opening; done_try 1 bbb222; gate bbb222 3
out=$(CONF=$(conf ROTATION_ARBITER_MODE=off) arb); expect_eq "11 ROTATION_ARBITER_MODE=off prints and records nothing" "$out|$(count arbiter.suggest)" "|0"

# event.sh holds review.result and debug.result to their fields and their writer
fresh evsh; opening; done_try 1 bbb222
e() {
  if [ "$1" = review.result ]; then
    envs bash "$BIN/event.sh" "$@" review.sha=HEAD 2>&1
  else
    envs bash "$BIN/event.sh" "$@" 2>&1
  fi
}
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=pass review.points=int:0 review.reviewer=rvx); rc=$?
expect_eq "12a a review with no reviewer dispatched or registered is refused" "$rc" 2
expect_has "12b … saying why" "$out" "no matching reviewer registration"
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=maybe review.points=int:0 review.reviewer=rvx); expect_eq "12c verdict must be pass|fail" "$?" 2
ev '"kind":"agent.verified","check":{"agentId":"w1","subagentType":"rotation:worker","step":"s3"}'
ev '"kind":"agent.dispatch","dispatch":{"id":"dr","subagentType":"rotation:reviewer"}'
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=pass review.points=int:0 review.reviewer=w1); expect_eq "12d the step's implementer cannot review it" "$?" 2
gate bbb222 0
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=fail review.points=int:2 review.reviewer=rvnew)
expect_eq "12e an unrelated dispatch does not prove reviewer identity" "$?" 2
ev '"kind":"agent.start","agent":{"id":"rvnew","name":"rvnew","role":"reviewer"}'
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=fail review.points=int:2 review.reviewer=rvnew)
expect_eq "12e a legacy registration alone cannot submit a new review" "$?" 2
e agent.start agent.id=rvnew agent.name=rvnew agent.role=reviewer agent.review.family=codex   agent.review.dispatch=manual-rvnew agent.review.type=reviewer agent.review.step=s3 agent.review.attempt=int:1 >/dev/null || exit 1
out=$(e review.result review.step=s3 review.try=int:1 review.verdict=fail review.points=int:2 review.reviewer=rvnew); rc=$?
expect_eq "12e the same command links a uniquely registered generation" "$rc" 0
expect_has "12f … and the arbiter reads it at once" "$out" "ARBITER retry-same step=s3 try=1"
out=$(e debug.result debug.step=s3 debug.try=int:1 debug.cause=maybe debug.report=r); expect_eq "12g debug.cause must be code|plan|env" "$?" 2
out=$(e debug.result debug.step=s3 debug.try=int:1 debug.cause=env debug.report=r); expect_eq "12h a debug.result is recorded" "$?" 0

# observe: every line says it asks for nothing; enforce does not
log2 obs; out=$(arb)
expect_has "13a observe: the line ends saying it is a record only" "$out" "rung=3 key=r-one/-/s3/3fa1c2d0/1/retry-same reason=review:fail(3) (observe: recorded, no action asked)"
log2 obse; out=$(CONF=$(conf ROTATION_ARBITER_MODE=enforce) arb)
expect_not "13b enforce: no observe suffix" "$out" "(observe:"

# the conf alone sets the arbiter's mode: a shell's ROTATION_ARBITER_MODE=enforce is ignored
log2 shellenv; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(ROTATION_ARBITER_MODE=enforce arb)
expect_eq "14a a shell's ROTATION_ARBITER_MODE=enforce issues no permit" "$(count permit.issue)" 0
expect_not "14b … the line names none" "$out" "permit=p-"
log2 shellplan; try_n 2 2 main retry-same bbb222; done_try 2 ccc333; gate ccc333 0; review 2 fail 2
out=$(ROTATION_PLAN_MODE=bundles arb)
expect_has "14c a shell's ROTATION_PLAN_MODE=bundles is ignored: escalate as without it" "$out" "ARBITER escalate step=s3 try=2"

# only a dispatch that carries the step out opens the next try: a reviewer for the step does not
log2 inferrv
arb >/dev/null
evnow 100 '"kind":"agent.dispatch","dispatch":{"id":"r2","step":"s3","attempt":1,"subagentType":"rotation:reviewer","type":"reviewer","expected":{"tier":"main"}}'
out=$(arb)
expect_not "15a a reviewer dispatched for the step after the suggestion is no new try" "$out" "try=2"
expect_has "15b … the suggestion for try 1 stands" "$out" "ARBITER retry-same step=s3 try=1"

# a failing pre-flight over two open steps: nobody is blamed, as for a gate
fresh unattrpf
echo d > "$REPO/d.txt"; g add d.txt; g commit -q -m "feat: d"; c3=$(g rev-parse HEAD)
echo e > "$REPO/e.txt"; g add e.txt; g commit -q -m "feat: e"; c4=$(g rev-parse HEAD)
for s in s1 s2; do ev "\"kind\":\"step.add\",\"step\":{\"id\":\"$s\",\"class\":\"mech\",\"text\":\"t\"}"; ev "\"kind\":\"step.start\",\"step\":{\"id\":\"$s\",\"base\":\"aaa\"}"; done
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s1\",\"try\":1,\"evidence\":\"$c3\",\"sha\":\"$c3\"}"
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s2\",\"try\":1,\"evidence\":\"$c4\",\"sha\":\"$c4\"}"
ev "\"kind\":\"preflight.end\",\"preflight\":{\"sha\":\"$c4\",\"result\":\"FAIL\"}"
out=$(arb); expect_has "16a a failing pre-flight covering two open steps: unattributed" "$out" "ARBITER unattributed steps=s1,s2 check=preflight:$c4"
expect_eq "16b … nothing recorded" "$(count arbiter.suggest)" 0
fresh unattrrm
for s in s1 s2; do ev "\"kind\":\"step.add\",\"step\":{\"id\":\"$s\",\"class\":\"mech\",\"text\":\"t\"}"; ev "\"kind\":\"step.start\",\"step\":{\"id\":\"$s\",\"base\":\"aaa\"}"; done
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s1\",\"try\":1,\"evidence\":\"$c3\",\"sha\":\"$c3\"}"
ev "\"kind\":\"step.done\",\"step\":{\"id\":\"s2\",\"try\":1,\"evidence\":\"$c4\",\"sha\":\"$c4\"}"
ev "\"kind\":\"remote.end\",\"remote\":{\"kind\":\"gate\",\"log\":\"/tmp/r.log\",\"sha\":\"$c4\",\"status\":\"fail\",\"rc\":1}"
out=$(arb); expect_has "16c a failing remote gate job covering two open steps: unattributed" "$out" "ARBITER unattributed steps=s1,s2 check=remote:/tmp/r.log"
expect_eq "16d … nothing recorded" "$(count arbiter.suggest)" 0

# H: only a check event proves who is a reviewer; another kind carrying the same fields does not
out=$(python3 - "$BIN" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from arbiter_lib import reviewed_by

check = {"agentId": "rv9", "subagentType": "rotation:reviewer"}
print(reviewed_by([{"kind": "executor.note", "check": check}], {"reviewer": "rv9"}),
      reviewed_by([{"kind": "agent.verified", "check": check}], {"reviewer": "rv9"}))
PY
)
expect_eq "H: a non-check event with check.agentId is no reviewer; agent.verified is" "$out" "False True"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
