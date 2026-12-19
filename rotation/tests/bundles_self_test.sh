#!/usr/bin/env bash
#
# rotation kernel — the plan / bundle / round-plan layers (bundle.sh, plan_check.py, state.sh), against a throwaway
# repository:
#
#   check    the mechanical check of a round plan fails on each defect it names: an empty field, a path missing at
#            the base, an unresolved file:line, a claim not covering a changed file, a baseline equal to the
#            expectation, an acceptance with no command, a reference outside the step, a word leaving a decision open,
#            a header field missing, a base that is no commit; a well-formed plan passes
#   accept   accepting freezes the file as r<n>.plan.<sha8>.md (and bundle.md as bundle.<sha8>.md) and records its
#            sha256; a plan failing the check is not accepted; a bundle this lane never opened is not accepted, its
#            round plans neither accepted nor started, and nothing is recorded or frozen
#   start    rplan.start is refused before acceptance, after a pre acceptance only, and once the file changed after
#            the final one; it binds the round (rotationId) and carries the version
#   close    a bundle closed unmet blocks the next bundle.open until a plan.revise
#   state    the rotation / bundle / plan pages are computed from the events and the frozen files: the accepted text,
#            the steps of the bound rounds, issues and rulings with their event ids; --json carries the same; the plan
#            page names each bundle's lane by the log its events are in, from either lane; a page
#            written with --write and then deleted is written again byte for byte; doctor reports a written page
#            the events moved past (state.stale), and is silent for a current one
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] present in [$2]" ;; *) ok "$1" ;; esac; }

g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
mkdir -p "$REPO/.claude/rotation" "$REPO/src"
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
printf 'one\ntwo\nthree\n' > "$REPO/src/a.rs"
g add -A; g commit -q -m "feat: first"
BASE=$(g rev-parse HEAD)
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_CONF=/dev/null ROTATION_REPO="$REPO" \
    ROTATION_BASE_BRANCH="${ROTATION_BASE_BRANCH:-develop}" "$@"
}
B="$REPO/.claude/bundles/main/b1"
mkdir -p "$B"

good_plan() {
  cat <<P
# r1 of b1
- base: $BASE
- goal: \`grep -c x src/a.rs\`
- expect: 1
- budget: 2 commits

## step s1
- class: general
- intent: add the x line; one commit "feat: add x"
- change: \`src/a.rs\`
- affected: \`git grep -n needle -- src/\` hits=1
  - src/a.rs:1 — change: update the match
- claim: src/**
- how: append the line after src/a.rs:3
- accept: \`grep -c x src/a.rs\`
- expect: 1
- baseline: 0
- deps: none
- return: the file has no third line
P
}
chk() { printf '%s\n' "$1" > "$TMP/p.md"; run python3 "$BIN/plan_check.py" "$TMP/p.md" "${@:2}" 2>&1; echo "rc=$?"; }

# ── check ─────────────────────────────────────────────────────────────
expect_eq "check: a well-formed plan passes" "$(chk "$(good_plan)")" "rc=0"
without_affected=$(good_plan | sed '/^- affected:/d; /src\/a.rs:1 —/d')
expect_eq "v1 check accepts its original general step fields" "$(chk "$without_affected")" "rc=0"
expect_has "v2 check requires affected for a general step" "$(chk "$without_affected" --bundle-v2)" "field affected is empty or missing"
expect_has "check: affected needs a quoted command" "$(chk "$(good_plan | sed 's#^- affected: .*#- affected: unquoted hits=1#')")" "needs a command in backquotes"
expect_has "check: affected counts match the handling lines" "$(chk "$(good_plan | sed 's/hits=1/hits=2/')")" 'lists 1 matches, expected hits=2'
expect_eq "check: affected supports grouped matches" "$(chk "$(good_plan | sed 's/hits=1/hits=2/; s#src/a.rs:1 —#src/a.rs x2 —#')")" "rc=0"
expect_has "check: affected handling lines need a decision" "$(chk "$(good_plan | sed 's/ — change: update the match/ — inspect/')")" "needs a path and a change or keep decision"
zero_hits=$(good_plan | sed 's/hits=1/hits=0/; /src\/a.rs:1 —/d')
expect_has "R26 check: zero affected calls needs a reason" "$(chk "$zero_hits")" 'hits=0 needs a reason'
expect_eq "R26 check: accept a reason on the header" "$(chk "$(printf '%s\n' "$zero_hits" | sed 's/hits=0/hits=0 — the entry point is new/')")" "rc=0"
expect_eq "R26 check: accept a none entry with a reason" "$(chk "$(good_plan | sed 's/hits=1/hits=0/; s#- src/a.rs:1 — change: update the match#- none — the entry point is new#')")" "rc=0"
expect_has "R26 check: reject a bare none entry" "$(chk "$(good_plan | sed 's/hits=1/hits=0/; s#- src/a.rs:1 — change: update the match#- none#')")" 'hits=0 needs a reason'
expect_has "check: an empty field" "$(chk "$(good_plan | sed 's/^- deps: none/- deps:/')")" "FAIL s1 field deps is empty"
good_plan | sed 's/^- class: general/- class: mech/; s#^- change: `src/a.rs`#- change: `/etc/hosts` (new)#' > "$TMP/abs.md"
out=$(run python3 - "$BIN/plan_check.py" "$TMP/abs.md" <<'PY'
import subprocess
import sys

try:
    done = subprocess.run([sys.executable, sys.argv[1], sys.argv[2]], capture_output=True, text=True, timeout=10)
    print(done.stdout + done.stderr)
except subprocess.TimeoutExpired:
    print("TIMEOUT after 10 s")
PY
)
expect_has "F: an absolute change path is refused within 10 s" "$out" "FAIL s1 change: /etc/hosts is an absolute path; write it relative to the repository root"
expect_has "check: a path missing at the base" "$(chk "$(good_plan | sed 's#^- change: `src/a.rs`#- change: `src/b.rs`#')")" "FAIL s1 change: src/b.rs does not exist"
expect_eq "check: a new file marked (new) is fine" "$(chk "$(good_plan | sed 's#^- change: `src/a.rs`#- change: `src/b.rs` (new)#')")" "rc=0"
expect_has "check: file:line past the end" "$(chk "$(good_plan | sed 's#src/a.rs:3#src/a.rs:9#')")" "how: src/a.rs:9 does not resolve"
expect_has "check: claim not covering a file" "$(chk "$(good_plan | sed 's#^- claim: src/\*\*#- claim: docs/**#')")" "claim does not cover src/a.rs"
expect_has "check: baseline equals the expectation" "$(chk "$(good_plan | sed 's/^- baseline: 0/- baseline: 1/')")" "cannot fail"
expect_has "check: acceptance with no command" "$(chk "$(good_plan | sed 's/^- accept: .*/- accept: count the lines/')")" "accept has no command"
expect_has "check: a reference outside the step" "$(chk "$(good_plan | sed 's/^- how: /- how: same as above; /')")" "points outside the step"
expect_has "check: a decision left open" "$(chk "$(good_plan | sed 's/^- how: /- how: if necessary /')")" "leaves a decision to the executor"
expect_has "check: a header field missing" "$(chk "$(good_plan | sed '/^- budget/d')")" "FAIL plan header budget"
expect_has "check: a base that is no commit" "$(chk "$(good_plan | sed 's/^- base: .*/- base: deadbeef/')")" "is not a commit"
expect_has "check: no step section" "$(chk "$(good_plan | sed '/^## step/,$d')")" "has no \`## step <id>\` section"

# ── accept / start ────────────────────────────────────────────────────
bs() { run bash "$BIN/bundle.sh" "$@" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}"; }
EV="$REPO/.claude/rotation-state/events.jsonl"
last() { tail -1 "$EV" | python3 -c "import json,sys; e=json.load(sys.stdin); print($1)"; }
# a bundle with a page and a round plan but no bundle.open: nothing about it is accepted or started
B0="$REPO/.claude/bundles/main/b0"; mkdir -p "$B0" "$(dirname "$EV")"; touch "$EV"
printf 'bundle page\nrounds: 1\n' > "$B0/bundle.md"
good_plan | sed 's/^# r1 of b1/# r1 of b0/' > "$B0/r1.plan.md"
n0=$(grep -c . "$EV")
out=$(bs accept b0)
expect_has "never opened: bundle accept is refused, naming bundle open" "$out" "bundle 'b0' was never opened in lane main: bundle.sh open b0"
expect_has "…exit 2" "$out" "rc=2"
out=$(bs rplan accept b0 1)
expect_has "never opened: rplan accept is refused the same way" "$out" "bundle 'b0' was never opened in lane main"
expect_has "…exit 2" "$out" "rc=2"
out=$(bs rplan start b0 1)
expect_has "never opened: rplan start is refused the same way" "$out" "bundle 'b0' was never opened in lane main"
expect_has "…exit 2" "$out" "rc=2"
expect_eq "never opened: nothing recorded" "$(grep -c . "$EV")" "$n0"
expect_eq "never opened: nothing frozen" "$(ls "$B0")" "$(printf 'bundle.md\nr1.plan.md')"
expect_has "open: bundle.open" "$(bs open b1 make x appear)" "rc=0"
echo "bundle page" > "$B/bundle.md"
out=$(bs accept b1)
expect_has "accept: a page naming no rounds is not accepted" "$out" "does not say how many rounds it plans"
expect_has "accept: and exits 1" "$out" "not accepted rc=1"
printf 'bundle page\n\n| round | goal |\n|---|---|\n| r1 | a |\n| r2 | b |\n' > "$B/bundle.md"
expect_has "accept: the table's r<n> rows give the rounds" "$(bs accept b1)" "rc=0"
expect_eq "accept: bundle.rounds from the table" "$(last "e['bundle']['rounds']")" "2"
printf 'bundle page\nrounds: 3\n' > "$B/bundle.md"
bs accept b1 >/dev/null
expect_eq "accept: a rounds: line gives the rounds" "$(last "e['bundle']['rounds']")" "3"
SHA=$(shasum -a 256 "$B/bundle.md" | cut -d' ' -f1)
expect_eq "accept: bundle.accept carries the page's sha256" "$(last "e['bundle']['sha256']")" "$SHA"
[ -f "$B/bundle.${SHA:0:8}.md" ] && ok "accept: bundle.${SHA:0:8}.md frozen" || bad "accept: frozen bundle page" "$(ls "$B")"
good_plan | sed 's/^- deps: none/- deps:/' > "$B/r1.plan.md"
out=$(bs rplan accept b1 1 --pre)
expect_has "accept: a plan failing the check is not accepted" "$out" "not accepted"
expect_has "…exit 1" "$out" "rc=1"
good_plan > "$B/r1.plan.md"
out=$(bs rplan start b1 1)
expect_has "start: refused before any acceptance" "$out" "never accepted"
expect_has "…exit 2" "$out" "rc=2"
bs rplan accept b1 1 --pre >/dev/null
expect_eq "accept: stage pre" "$(last "e['rplan']['stage']")" "pre"
out=$(bs rplan start b1 1)
expect_has "start: refused after a pre acceptance only" "$out" "only pre-accepted"
expect_has "…exit 2" "$out" "rc=2"
bs rplan accept b1 1 >/dev/null
PSHA=$(shasum -a 256 "$B/r1.plan.md" | cut -d' ' -f1)
expect_eq "accept: final, with the file's sha256" "$(last "e['rplan']['stage'] + ' ' + e['rplan']['sha256']")" "final $PSHA"
[ -f "$B/r1.plan.${PSHA:0:8}.md" ] && ok "accept: r1.plan.${PSHA:0:8}.md frozen" || bad "accept: frozen plan" "$(ls "$B")"
echo "- note: edited after acceptance" >> "$B/r1.plan.md"
out=$(bs rplan start b1 1)
expect_has "start: refused once the file changed after acceptance" "$out" "is not the accepted version ${PSHA:0:8}"
expect_has "…exit 2" "$out" "rc=2"
good_plan > "$B/r1.plan.md"
mkdir -p "$REPO/.claude/rotation-state"
printf '{"rotationId":"r-1-aaaa","at":"x","ts":1,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$BASE" > "$REPO/.claude/rotation-state/rotations.jsonl"
expect_has "start: the accepted file starts" "$(bs rplan start b1 1)" "rc=0"
expect_eq "start: rplan.start binds the round and carries the version" "$(last "e['rotationId'] + ' ' + e['rplan']['version']")" "r-1-aaaa ${PSHA:0:8}"

# ── steps, issues, rulings in the bound round ─────────────────────────
run bash "$BIN/event.sh" step.add step.id=s1 step.class=general "step.text=add x" >/dev/null 2>&1
run bash "$BIN/event.sh" step.start step.id=s1 step.branch=develop >/dev/null 2>&1
run bash "$BIN/event.sh" step.fail step.id=s1 step.try=int:1 "step.evidence=gate log /tmp/g.log" >/dev/null 2>&1
FAIL_ID=$(last "e['id']")
bs rplan revise b1 1 --basis "the gate log" "move s2 to r2" >/dev/null
REV_ID=$(last "e['id']")

out=$(run bash "$BIN/state.sh" rotation 2>&1)
expect_has "state rotation: header with version and revisions" "$out" "# rotation b1 r1 · lane main · version ${PSHA:0:8} (final) · revisions 1"
expect_has "state rotation: the accepted plan text" "$out" "- intent: add the x line; one commit \"feat: add x\""
expect_has "state rotation: the bound round" "$out" "round r-1-aaaa bound"
expect_has "state rotation: the step's state as step.sh shows it (a failed try that is not final: started) and branch head" "$out" "| s1 | general | started (last try failed) | develop | $(g rev-parse --short develop) |"
expect_has "state rotation: the issue with its event id" "$out" "\`$FAIL_ID\` step.fail: gate log /tmp/g.log"
expect_has "state rotation: the revision with its event id and basis" "$out" "\`$REV_ID\` rplan.revise: move s2 to r2 (basis: the gate log)"
json=$(run bash "$BIN/state.sh" rotation --json 2>&1)
expect_eq "state rotation --json: the same data" "$(printf '%s' "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["version"], d["revisions"], d["steps"][0]["state"], len(d["issues"]))')" "${PSHA:0:8} 1 started 1"
out=$(run bash "$BIN/state.sh" bundle b1 2>&1)
expect_has "state bundle: state and goal" "$out" "# bundle b1 · lane main · accepted · version ${SHA:0:8}"
expect_has "state bundle: rounds run of planned" "$out" " · rounds 1/3"
expect_has "state bundle: its rplans" "$out" "| r1 | ${PSHA:0:8} | final | 1 | r-1-aaaa | started=1 |"
expect_has "state bundle: the rplan's issue" "$out" "r1: gate log /tmp/g.log"

# ── write, regenerate, doctor ─────────────────────────────────────────
run bash "$BIN/state.sh" rotation --write >/dev/null 2>&1
P="$B/r1.state.md"
body1=$(tail -n +2 "$P")
rm -f "${P:?}"
run bash "$BIN/state.sh" rotation --write >/dev/null 2>&1
expect_eq "write: deleted and written again, the same page" "$(tail -n +2 "$P")" "$body1"
expect_has "write: the header names the last event" "$(head -1 "$P")" "computed to event"
doc=$(run bash "$BIN/doctor.sh" 2>&1)
expect_not "doctor: a current page is not reported" "$doc" "state.stale"
bs rplan revise b1 1 --basis "x" "another ruling" >/dev/null
doc=$(run bash "$BIN/doctor.sh" 2>&1)
expect_has "doctor: a page the events moved past is reported" "$doc" "WARN state.stale $P"

# ── stalled: the bound round ended with no close and no next round plan ──
printf '{"at":"x","ts":%s,"kind":"rotation.end","rotationId":"r-1-aaaa","head":"x","trigger":"self"}\n' "$(date +%s)" >> "$EV"
expect_has "state bundle: stalled once its round ended" "$(run bash "$BIN/state.sh" bundle b1 2>&1)" "# bundle b1 · lane main · stalled"
expect_has "state plan: the stalled bundle with its rounds" "$(run bash "$BIN/state.sh" plan 2>&1)" "| b1 | main | stalled | ${SHA:0:8} | 0 | 1 / 3 |"

# ── close unmet → plan.revise first ───────────────────────────────────
bs close b1 unmet "x count 0, wanted 1" >/dev/null
expect_has "close: an unmet close blocks the next bundle" "$(bs open b2 next)" "closed unmet"
echo "# plan" > "$REPO/.claude/bundles/plan.md"
bs plan revise --basis "b1 unmet" "split b1" >/dev/null
PL=$(shasum -a 256 "$REPO/.claude/bundles/plan.md" | cut -d' ' -f1)
expect_eq "plan revise: freezes plan.md" "$(last "e['plan']['sha256']")" "$PL"
expect_has "close: after the plan revise the next bundle opens" "$(bs open b2 next)" "rc=0"
out=$(run bash "$BIN/state.sh" plan 2>&1)
expect_has "state plan: the closed bundle" "$out" "| b1 | main | closed:unmet | ${SHA:0:8} | 0 |"
expect_has "state plan: the open bundle" "$out" "| b2 | main | open |"
expect_has "state plan: the frozen plan" "$out" "version ${PL:0:8}"
expect_has "account switch: recorded" "$(bs account switch to account 3)" "rc=0"
expect_eq "account switch: the text" "$(last "e['kind'] + ' ' + e['account']['text']")" "account.switch to account 3"

# ── S4: the step's state is step.sh's ─────────────────────────────────
run bash "$BIN/event.sh" step.done step.id=s1 "step.evidence=x count 1" >/dev/null 2>&1
run bash "$BIN/event.sh" step.try step.id=s1 step.try=int:2 step.attempt=int:2 >/dev/null 2>&1
json=$(run bash "$BIN/state.sh" rotation --bundle b1 --n 1 --json 2>&1)
expect_eq "state: a done step tried again is started, as step.sh lists it" "$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["steps"][0]["state"])')" "started"

# ── S1: acceptances only through bundle.sh ────────────────────────────
n0=$(grep -c . "$EV")
out=$(run bash "$BIN/event.sh" rplan.accept rplan.bundle=b1 rplan.n=int:1 rplan.stage=final "rplan.sha256=$PSHA" 2>&1); rc=$?
expect_eq "S1 direct write: rplan.accept through event.sh is refused" "$rc" "2"
expect_has "…naming bundle.sh" "$out" "written only by bundle.sh"
out=$(run bash "$BIN/event.sh" rplan.start rplan.bundle=b1 rplan.n=int:1 rplan.version=x rplan.sha256=x 2>&1); rc=$?
expect_eq "S1 direct write: rplan.start through event.sh is refused" "$rc" "2"
out=$(run bash "$BIN/event.sh" bundle.accept bundle.id=b1 bundle.sha256=x 2>&1); rc=$?
expect_eq "S1 direct write: bundle.accept through event.sh is refused" "$rc" "2"
expect_eq "…and nothing is written" "$(grep -c . "$EV")" "$n0"

# ── S1: the head moved since the final acceptance ─────────────────────
B2="$REPO/.claude/bundles/main/b2"; mkdir -p "$B2"
good_plan | sed 's/^# r1 of b1/# r1 of b2/' > "$B2/r1.plan.md"
bs rplan accept b2 1 >/dev/null
expect_eq "S1 head: the final acceptance records the head it was checked at" "$(last "e['rplan']['head']")" "$(g rev-parse HEAD)"
g rm -q src/a.rs; g commit -q -m "chore: drop a"
out=$(bs rplan start b2 1)
expect_has "S1 head: a start after a commit that breaks the plan's references is refused" "$out" "fails the check at"
expect_has "…exit 2" "$out" "rc=2"
g revert --no-edit HEAD >/dev/null || bad "fixture: revert" "$(g status --short)"
out=$(bs rplan start b2 1)
expect_has "S1 head: the head moved but the check passes there: it starts" "$out" "rc=0"
R2SHA=$(shasum -a 256 "$B2/r1.plan.md" | cut -d' ' -f1)
expect_eq "S1 head: rplan.start names the frozen file" "$(last "e['rplan']['file']")" ".claude/bundles/main/b2/r1.plan.${R2SHA:0:8}.md"

# ── S1: the working file changed after the start ──────────────────────
doc=$(run bash "$BIN/doctor.sh" 2>&1)
expect_not "S1 drift: the file as started is not reported" "$doc" "rplan.drift"
echo "- note: edited after the start" >> "$B2/r1.plan.md"
doc=$(run bash "$BIN/doctor.sh" 2>&1)
expect_has "S1 drift: a change after the start is a doctor WARN" "$doc" "WARN rplan.drift $B2/r1.plan.md changed since rplan.start"
good_plan | sed 's/^# r1 of b1/# r1 of b2/' > "$B2/r1.plan.md"

# ── S3: a frozen file changed after acceptance ────────────────────────
F="$B2/r1.plan.${R2SHA:0:8}.md"
chmod u+w "$F"; echo "TAMPERED" >> "$F"
out=$(run bash "$BIN/state.sh" rotation --bundle b2 --n 1 2>&1)
expect_not "S3: the page does not print a frozen file whose sha256 changed" "$out" "TAMPERED"
expect_has "…it says so" "$out" "changed since it was accepted: its sha256 is not ${R2SHA:0:8}"

# ── M4 / S2: a lane's bundle ──────────────────────────────────────────
g checkout -q -b lane/biz; echo l > "$REPO/src/l.rs"; g add -A; g commit -q -m "feat: l"; g checkout -q develop
mkdir -p "$REPO/.claude/rotation-lanes/biz" "$REPO/.claude/rotation-state/lanes/biz"
lrun() { ROTATION_LANE=biz ROTATION_BASE_BRANCH=lane/biz run "$@"; }
lbs() { lrun bash "$BIN/bundle.sh" "$@" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}"; }
lbs open b9 lane work >/dev/null
# a bundle the first lane opened is not the lane's to accept: its page under the lane is refused
mkdir -p "$REPO/.claude/bundles/biz/b1"; printf 'bundle page\nrounds: 1\n' > "$REPO/.claude/bundles/biz/b1/bundle.md"
out=$(lbs accept b1)
expect_has "never opened in this lane: bundle accept in biz of a bundle the first lane opened is refused" "$out" "bundle 'b1' was never opened in lane biz"
expect_has "…exit 2" "$out" "rc=2"
B9="$REPO/.claude/bundles/biz/b9"; mkdir -p "$B9"
good_plan | sed -e 's/^# r1 of b1/# r1 of b9/' -e 's#`src/a.rs`#`src/l.rs`#' -e 's#src/a.rs:3#src/l.rs:1#' > "$B9/r1.plan.md"
out=$(lbs rplan accept b9 1)
expect_has "M4: in a lane the final acceptance checks at the lane's head (a file only the lane has)" "$out" "rc=0"
expect_eq "…and records the lane's head" "$(tail -1 "$REPO/.claude/rotation-state/lanes/biz/events.jsonl" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["rplan"]["head"])' 2>/dev/null || last "e['rplan']['head']")" "$(g rev-parse lane/biz)"
lrun bash "$BIN/state.sh" bundle b9 --write >/dev/null 2>&1
[ -f "$B9/bundle.state.md" ] && ok "S2: the lane's page is written under its own lane" || bad "S2: the lane's page" "$(find "$REPO/.claude/bundles" -name '*.state.md')"
run bash "$BIN/state.sh" bundle b9 --write >/dev/null 2>&1
[ ! -e "$REPO/.claude/bundles/main/b9" ] && ok "S2: written from the main lane, it still goes under biz" || bad "S2: main wrote under main/b9" "$(ls "$REPO/.claude/bundles/main")"
doc=$(run bash "$BIN/doctor.sh" 2>&1)
expect_not "S2: the main lane's doctor does not report the biz lane's page as stale" "$doc" "WARN state.stale $B9"

# ── S-3: an event with no lane field belongs to the unnamed first lane only ──
expect_has "S-3: biz starts its round plan" "$(lbs rplan start b9 1)" "rc=0"
expect_has "…then the first lane starts one (its events carry no lane)" "$(bs rplan start b2 1)" "rc=0"
echo "- note: biz edited after its start" >> "$B9/r1.plan.md"
doc=$(lrun bash "$BIN/doctor.sh" 2>&1)
expect_has "S-3: biz's doctor reports biz's own changed round plan, not the first lane's" "$doc" "WARN rplan.drift $B9/r1.plan.md changed since rplan.start"

# ── state plan: a bundle's lane is the lane whose log holds its events ──
# b8: accepted in biz before accept needed a bundle.open (an older kernel), so no event of it names a lane in its body
printf '{"at":"x","ts":%s,"id":"%s-0000b8b8","kind":"bundle.accept","rotationId":"r-b","head":"x","lane":"biz","bundle":{"id":"b8","sha256":"%s","rounds":1}}\n' \
  "$(date +%s)" "$(date +%s)" "$SHA" >> "$REPO/.claude/rotation-state/lanes/biz/events.jsonl"
for who in main biz; do
  if [ "$who" = main ]; then out=$(run bash "$BIN/state.sh" plan 2>&1); else out=$(lrun bash "$BIN/state.sh" plan 2>&1); fi
  expect_has "state plan from $who: the first lane's bundle in lane main" "$out" "| b1 | main |"
  expect_has "state plan from $who: the bundle biz opened in lane biz" "$out" "| b9 | biz |"
  expect_has "state plan from $who: the bundle biz accepted with no bundle.open in lane biz" "$out" "| b8 | biz | accepted |"
done

# ── a park does not convert a legacy bundle: it shows as parked, not as a returned v2 bundle ──
now=$(date +%s)
printf '%s\n' \
  "{\"at\":\"x\",\"ts\":$now,\"id\":\"$now-0000b7b7\",\"kind\":\"bundle.accept\",\"lane\":\"biz\",\"bundle\":{\"id\":\"b7\",\"sha256\":\"$SHA\",\"rounds\":2}}" \
  "{\"at\":\"x\",\"ts\":$now,\"id\":\"$now-0000b7b8\",\"kind\":\"bundle.park\",\"lane\":\"biz\",\"bundleProtocol\":2,\"bundle\":{\"id\":\"b7\",\"basis\":\"later\"}}" \
  >> "$REPO/.claude/rotation-state/lanes/biz/events.jsonl"
view=$(lrun bash "$BIN/state.sh" bundle b7 --json 2>&1)
expect_eq "B: a parked legacy bundle shows parked" "$(printf '%s' "$view" | python3 -c 'import json,sys; v=json.load(sys.stdin); print(v["state"], v["returnedTag"], v["roundsPlanned"])')" "parked None 2"

echo "bundles_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
