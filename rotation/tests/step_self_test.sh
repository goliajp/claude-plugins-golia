#!/usr/bin/env bash
#
# Self-test for step.sh: a throwaway repository and events file; nothing reaches the project's own logs.
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "$TMP"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/src/api"; EV="$TMP/events.jsonl"; ROT="$TMP/rotations.jsonl"
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
mkdir -p "$REPO"; g init -q -b develop; echo a > "$REPO/a.txt"; g add a.txt; g commit -q -m "feat: first"
: > "$EV"
printf '{"rotationId":"r-one","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$(date +%s)" "$(g rev-parse --short HEAD)" > "$ROT"
step() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF="${CONF:-/dev/null}" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH="${BASEB:-develop}" bash "$BIN/step.sh" "$@"
}

# conf <KEY=value>...: a rotation.conf holding them (ROTATION_STEP_CLASS is read from the conf only)
conf() { local f; f=$(mktemp "$TMP/conf.XXXXXX"); printf '%s\n' "$@" > "$f"; echo "$f"; }

out=$(step next 2>&1); expect_eq "1 next with nothing planned exits 1" "$?" 1
step add s1 merge the lane tag >/dev/null; step add s2 clear the two red cells >/dev/null; step add s3 close bench >/dev/null
out=$(step add s2 again 2>&1); expect_eq "2 an id is planned once" "$?" 2
out=$(step start nope 2>&1); expect_eq "3 a step that was not planned cannot start" "$?" 2
out=$(step next); expect_has "4 next is the first planned step" "$out" "s1	planned	merge the lane tag"
step start s1 >/dev/null; step note s1 "merged on batch/1, full pre-flight passed, gate not started" >/dev/null
out=$(step next); expect_has "5 a started step is still next, with its checkpoint" "$out" "s1	started	merge the lane tag	merged on batch/1, full pre-flight passed, gate not started"
out=$(step done s1 2>&1); expect_eq "6 done needs evidence" "$?" 2
step done s1 "gate 8517/0/0 at a50992341" >/dev/null
out=$(step done s1 again 2>&1); expect_eq "7 a step closes once" "$?" 2
out=$(step next); expect_has "8 next moves on" "$out" "s2	planned"
step drop s2 "root cause is in the lane's design, returned with evidence" >/dev/null
out=$(step list)
expect_has "9 list: counts" "$out" "3 planned, 1 done, 1 dropped"
expect_has "10 list: done with evidence" "$out" "[x] s1  merge the lane tag — gate 8517/0/0 at a50992341"
expect_has "11 list: dropped with reason" "$out" "[-] s2  clear the two red cells — root cause is in the lane's design, returned with evidence"
expect_has "12 list: planned" "$out" "[ ] s3  close bench"
step note s3 "P1 Q1 P2 Q2 in the ledger" >/dev/null
out=$(step list); expect_has "13 a note starts the step" "$out" "[>] s3  close bench — at: P1 Q1 P2 Q2 in the ledger"
out=$(step list --json); expect_has "14 json view" "$out" '"id": "s3"'
step done s3 "stamp c58066ea4" >/dev/null
out=$(step next 2>&1); expect_eq "15 nothing left exits 1" "$?" 1
# a new round starts with no steps: the old round's stay its own
printf '{"at":"x","ts":%s,"kind":"trigger.result","rotationId":"r-two","head":"x"}\n' "$(date +%s)" >> "$EV"
printf '{"rotationId":"r-two","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$(date +%s)" "$(g rev-parse --short HEAD)" >> "$ROT"
out=$(step list); expect_has "16 the next round has its own list" "$out" "0 planned"
out=$(step add 'bad id' x 2>&1); expect_eq "17 an id with a space is refused" "$?" 2

# step 14: class, plan version per section, claim, try and branch, retry, fail, replan, features, list --all
printf '{"at":"x","ts":%s,"kind":"trigger.result","rotationId":"r-three","head":"x"}\n' "$(date +%s)" >> "$EV"
printf '{"rotationId":"r-three","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$(date +%s)" "$(g rev-parse --short HEAD)" >> "$ROT"
cd "$TMP" || exit 1
last() { grep "\"kind\":\"$1\"" "$EV" | tail -1; }
out=$(step add c1 --class bogus x 2>&1); expect_eq "18 --class outside mech|general|hard is refused" "$?" 2
out=$(CONF=$(conf ROTATION_STEP_CLASS=require) step add c1 text 2>&1); expect_eq "19 ROTATION_STEP_CLASS=require refuses a step without class" "$?" 2
out=$(ROTATION_STEP_CLASS=require step add cz text 2>&1); expect_eq "19b … set in the shell instead of the conf it has no effect" "$?" 0
out=$(step add c0 old style text 2>&1); expect_has "20 without a class: warned" "$out" "has no class"
expect_has "21 … and recorded as class null" "$(last step.add)" '"class":null'
PLANF="$TMP/r1.plan.md"
printf '# r1\n## step c1\nchange the parser\n## step c2\nrename\n' > "$PLANF"
step add c1 --class general --plan "$PLANF" --claim 'src/**' --claim 'b.txt' --by manager change the parser >/dev/null 2>&1
a=$(last step.add)
expect_has "22 class recorded" "$a" '"class":"general"'
expect_has "23 claims recorded as a list" "$a" '"claim":["src/**","b.txt"]'
expect_has "24 plan version from its section" "$a" '"planScope":"section"'
v1=$(printf '%s' "$a" | sed 's/.*"planVersion":"\([0-9a-f]*\)".*/\1/')
printf '# r1\n## step c1\nchange the parser\n## step c2\nrename everything\n' > "$PLANF"
step add c2 --class mech --plan "$PLANF#c1" x >/dev/null 2>&1
v2=$(last step.add | sed 's/.*"planVersion":"\([0-9a-f]*\)".*/\1/')
expect_eq "25 editing another step's section keeps this one's version" "$v2" "$v1"
step add c3 --class mech --plan "$TMP/r1.plan.md#nosuch" x >/dev/null 2>&1
expect_has "26 no such section: the whole file's version" "$(last step.add)" '"planScope":"file"'
base=$(g rev-parse HEAD)
step start c1 --branch develop --worktree "$REPO" >/dev/null
s=$(last step.start)
expect_has "27 start records the branch" "$s" '"branch":"develop"'
expect_has "28 … and the base commit" "$s" "\"base\":\"$base\""
mkdir -p "$REPO/src"; for i in 1 2 3; do echo "$i" > "$REPO/src/f$i.txt"; done; echo x > "$REPO/out.txt"
g add -A; g commit -q -m "feat: parser"; sha=$(g rev-parse HEAD)
out=$(step list); expect_has "29 list: class, branch head and how far it is ahead" "$out" "[>] c1 (general)  change the parser · branch develop head $(g rev-parse --short HEAD) ahead 1"
out=$(step done c1 "$sha" 2>&1)
f=$(last step.features)
expect_has "30 done on a commit: features files" "$f" '"files":4'
expect_has "31 … out of claim (out.txt)" "$f" '"outOfClaim":1'
expect_has "32 … source vcs" "$f" '"source":"vcs"'
expect_has "33 out of claim above the general bound: step.misclassified under" "$(last step.misclassified)" '"direction":"under"'
expect_has "34 done runs the arbiter" "$out" "ARBITER"
expect_has "34b … in observe its line says it asks for nothing" "$out" "(observe: recorded, no action asked)"
out=$(step retry c1 --as retry-same 2>&1); expect_has "35 retry reopens the step" "$(step list)" "[>] c1"
expect_has "36 retry-same counts an attempt" "$(last step.try)" '"try":2,"attempt":2'
step retry c1 --as rerun-same >/dev/null 2>&1
expect_has "37 rerun-same does not" "$(last step.try)" '"try":3,"attempt":2'
out=$(step retry c1 --as whatever 2>&1); expect_eq "38 retry needs a ladder action" "$?" 2
step retry c1 --as escalate >/dev/null 2>&1
expect_has "39 escalate moves main to best" "$(last step.try)" '"tier":"best"'
out=$(step replan c1 --plan "$PLANF" 2>&1); expect_eq "40 replan to the same version is refused" "$?" 2
printf '# r1\n## step c1\nchange the parser, differently\n' > "$PLANF"
step replan c1 --plan "$PLANF" >/dev/null 2>&1
expect_has "41 replan records from → to" "$(last step.replan)" "\"from\":\"$v1\""
step fail c1 "cannot reach the fixture host" --final >/dev/null 2>&1
out=$(step list); expect_has "42 fail --final closes the step" "$out" "[!] c1 (general)"
expect_has "43 … and the count says so" "$out" "1 failed"
step start c0 >/dev/null; step done c0 "a reading, no commit" >/dev/null 2>&1
expect_has "44 done without a commit writes no features" "$(last step.done)" '"id":"c0"'
expect_eq "45 … (no features for c0)" "$(grep -c '"kind":"step.features","rotationId":"r-three","head":"[^"]*","step":{"id":"c0"' "$EV" | tr -d ' ')" 0
printf '{"at":"x","ts":%s,"kind":"trigger.result","rotationId":"r-four","head":"x"}\n' "$(date +%s)" >> "$EV"
printf '{"rotationId":"r-four","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$(date +%s)" "$(g rev-parse --short HEAD)" >> "$ROT"
out=$(step list --all); expect_has "46 list --all: an open step of an earlier round" "$out" "r-three [ ] c2 (mech)"
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] in [$2]" ;; *) ok "$1" ;; esac; }
expect_not "47 … not the closed ones" "$out" "r-three [!] c1"
pick() { python3 -c 'import json, sys; print(" ".join("%s/%s/%s" % (s["rid"], s["id"], s["state"]) for s in json.load(sys.stdin)))'; }
step add z1 --class mech "of this round" >/dev/null
expect_eq "46a list --all --json: the earlier round's open steps, then this round's" "$(step list --all --json | pick)" "r-three/cz/planned r-three/c2/planned r-three/c3/planned r-four/z1/planned"
expect_eq "46b either order" "$(step list --json --all)" "$(step list --all --json)"
expect_eq "46c --json alone keeps to this round" "$(step list --json | pick)" "r-four/z1/planned"
out=$(step list); expect_not "48 plain list keeps to this round" "$out" "r-three"

# a step with no branch of its own: its base..sha is a range of the tree, never judged against its class
step add r1 --class mech --claim 'nothing/**' x >/dev/null 2>&1
step start r1 >/dev/null 2>&1
for i in 1 2 3 4 5 6; do echo "$i" > "$REPO/r$i.txt"; done; g add -A; g commit -q -m "feat: range"
nmis=$(grep -c '"kind":"step.misclassified"' "$EV" | tr -d ' ')
step done r1 "$(g rev-parse HEAD)" >/dev/null 2>&1
f=$(last step.features)
expect_has "49 no branch: the features say range" "$f" '"range":true'
expect_has "50 … checked as a range" "$f" '"check":"range"'
expect_eq "51 … and no step.misclassified however large" "$(grep -c '"kind":"step.misclassified"' "$EV" | tr -d ' ')" "$nmis"

# in a lane, a step started without a branch takes the lane's head, not the main tree's
g checkout -q -b lane/biz; echo l > "$REPO/l.txt"; g add l.txt; g commit -q -m "feat: lane"; lh=$(g rev-parse HEAD); g checkout -q develop
step add l1 --class mech x >/dev/null 2>&1
ROTATION_LANE=biz BASEB=lane/biz step start l1 >/dev/null 2>&1
expect_has "52 lane: the step's base is the lane's head" "$(last step.start)" "\"base\":\"$lh\""

# a round bound to round plans: every step names a plan file under a bound bundle
printf '{"at":"x","ts":%s,"kind":"trigger.result","rotationId":"r-four","head":"x"}\n' "$(date +%s)" >> "$EV"
printf '{"rotationId":"r-four","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$(date +%s)" "$(g rev-parse --short HEAD)" >> "$ROT"
mkdir -p "$REPO/.claude/bundles/main/api" "$REPO/.claude/bundles/main/web"
printf '## step b1\nchange it\n' > "$REPO/.claude/bundles/main/api/r1.plan.md"
cp "$REPO/.claude/bundles/main/api/r1.plan.md" "$REPO/.claude/bundles/main/web/r1.plan.md"
step add f1 --class mech free step before any rplan.start >/dev/null 2>&1; expect_eq "53 unbound round: --plan is optional" "$?" 0
printf '{"at":"x","ts":%s,"kind":"rplan.start","rotationId":"r-four","head":"x","rplan":{"bundle":"api","n":1}}\n' "$(date +%s)" >> "$EV"
out=$(step add b1 --class mech change it 2>&1); rc=$?
expect_eq "54 bound round: add without --plan is refused" "$rc" 2
expect_has "55 the refusal names the bound bundle" "$out" "this round is bound to api"
out=$(step add b1 --class mech --plan ".claude/bundles/main/web/r1.plan.md#b1" change it 2>&1); rc=$?
expect_eq "56 bound round: the project root named api does not authorize the web bundle" "$rc" 2
step add b1 --class mech --plan ".claude/bundles/main/api/r1.plan.md#b1" change it >/dev/null 2>&1
expect_eq "57 bound round: a plan under the bound bundle is recorded" "$?" 0

printf '## step b1\nrevise it\n' > "$REPO/.claude/bundles/main/web/r2.plan.md"
cp "$REPO/.claude/bundles/main/web/r2.plan.md" "$REPO/.claude/bundles/main/api/r2.plan.md"
out=$(step replan b1 --plan ".claude/bundles/main/web/r2.plan.md#b1" 2>&1); rc=$?
expect_eq "58 bound round: a replan cannot move the step to another bundle" "$rc" 2
expect_has "59 the replan refusal names the bound bundle" "$out" "not under a bundle this round is bound to (api)"
expect_eq "60 the rejected replan wrote no event for the step" "$(last step.replan | grep -Fc '"id":"b1"')" 0
out=$(step replan b1 --plan ".claude/bundles/main/api/r2.plan.md#b1" 2>&1); rc=$?
expect_eq "61 bound round: a replan in the bound bundle is recorded" "$rc" 0
expect_has "62 the accepted replan records the new plan" "$(last step.replan)" '/api/r2.plan.md#b1'

# A linked lane resolves its plan relative to the worktree, but the bundle lives in the main tree.
lane_tree="$TMP/lane"
(cd "$REPO" && bash "$BIN/init.sh" >/dev/null && bash "$BIN/init.sh" --lane plan >/dev/null) || exit 1
g worktree add -q -b lane/plan "$lane_tree" || exit 1
lane_state="$REPO/.claude/rotation-state/lanes/plan"
mkdir -p "$REPO/.claude/bundles/plan/alpha" || exit 1
printf '## step p1\nchange it\n' > "$REPO/.claude/bundles/plan/alpha/r1.plan.md"
printf 'r-200-aaaa\n' > "$lane_state/rotation.current"
printf '%s\n' '{"kind":"rplan.start","rotationId":"r-200-aaaa","rplan":{"bundle":"alpha","n":1}}' > "$lane_state/events.jsonl"
(cd "$lane_tree" && bash "$BIN/lane_enter.sh" plan >/dev/null) || exit 1
out=$(cd "$lane_tree" && ROTATION_LANE=plan bash "$BIN/step.sh" add p1 --class mech \
  --plan .claude/bundles/plan/alpha/r1.plan.md#p1 'change it' 2>&1); rc=$?
expect_eq "63 bound lane worktree: the shared plan is admitted" "$rc" 0
expect_has "64 bound lane worktree: plan uses the shared configuration path" \
  "$(tail -n 1 "$lane_state/events.jsonl")" '"plan":".claude/bundles/plan/alpha/r1.plan.md#p1"'

# a call that asks for help, or carries an option the script does not know, records nothing
printf '{"rotationId":"r-help","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"x"}\n' "$(date +%s)" >> "$ROT"
: > "$EV"
step add h1 a step >/dev/null 2>&1; step start h1 >/dev/null 2>&1
before=$(wc -l < "$EV")
n=65
for call in "done h1 --help" "done h1 -h" "drop h1 --help" "note h1 --help" "add --help" "done --help" "--help" "list --help" "next -h"; do
  # shellcheck disable=SC2086
  out=$(step $call 2>&1); rc=$?
  expect_eq "$n step.sh $call: help, exit 0, nothing recorded" "$rc $(wc -l < "$EV") $(printf '%s\n' "$out" | grep -c 'step.sh done <id> <evidence')" "0 $before 1"
  n=$((n + 1))
done
out=$(step done h1 --evidence abc 2>&1); rc=$?
expect_eq "74 an unknown option where the text begins is refused, nothing recorded" "$rc $(wc -l < "$EV")" "2 $before"
expect_has "75 …named" "$out" "unknown option '--evidence'"
step add -x text >/dev/null 2>&1; expect_eq "76 an id that begins with - is refused" "$?" 2
before=$(wc -l < "$EV")
out=$(step note h1 added --help to the tool 2>&1); rc=$?
expect_eq "77 --help inside the text prints the usage, nothing recorded" "$rc $(wc -l < "$EV") $(printf '%s\n' "$out" | grep -c 'step.sh done <id> <evidence')" "0 $before 1"
step note h1 -- added --help to the tool >/dev/null 2>&1; expect_eq "77b after -- it is text" "$?" 0
expect_has "78 …whole" "$(tail -1 "$EV")" "added --help to the tool"
step note h1 -- --evidence is the new option >/dev/null 2>&1; expect_eq "79 text after -- may begin with one" "$?" 0
expect_has "80 …whole" "$(tail -1 "$EV")" '"--evidence is the new option"'
step done h1 "--release gate 5/0/0" >/dev/null 2>&1; expect_eq "81 a quoted text that begins with one is text" "$?" 0

before=$(wc -l < "$EV")
out=$(step add h2 --class mech "--claim=src/*" a step 2>&1); rc=$?
expect_eq "82 an option written with = is refused, nothing recorded" "$rc $(wc -l < "$EV")" "2 $before"
expect_has "83 …saying how to write it" "$out" "write --claim <value>"
step add h2 --class mech a step "--claim=src/*" >/dev/null 2>&1; expect_eq "84 …also after the text" "$? $(wc -l < "$EV")" "2 $before"
step add h2 --class mech -- "--claim=src/*" is a step >/dev/null 2>&1; expect_eq "85 …and is text after --" "$?" 0

before=$(wc -l < "$EV")
step add h3 --class mech "--claim=src/a b/c" a step >/dev/null 2>&1; expect_eq "86 --claim= with a blank in its value is refused too, not taken as text" "$? $(wc -l < "$EV")" "2 $before"
step add h3 --class mech --claim "src/a/** src/b.rs" --claim docs/x.md a step >/dev/null 2>&1
expect_has "87 a claim that lists globs is one entry each" "$(tail -1 "$EV")" '"claim":["src/a/**","src/b.rs","docs/x.md"]'
step start h3 >/dev/null 2>&1; step "done" h3 "a reading" >/dev/null 2>&1; step fail h3 "it was wrong" >/dev/null 2>&1
expect_has "88 a step done that then failed is open again" "$(step list)" "[>] h3 "
step "done" h3 "read again" >/dev/null 2>&1; expect_eq "89 …and can be done again" "$?" 0

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
