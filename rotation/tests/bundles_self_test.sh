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
#            sha256; a plan failing the check is not accepted
#   start    rplan.start is refused before acceptance, after a pre acceptance only, and once the file changed after
#            the final one; it binds the round (rotationId) and carries the version
#   close    a bundle closed unmet blocks the next bundle.open until a plan.revise
#   state    the rotation / bundle / plan pages are computed from the events and the frozen files: the accepted text,
#            the steps of the bound rounds, issues and rulings with their event ids; --json carries the same; a page
#            written with --write and then deleted is written again byte for byte; doctor reports a written page
#            the events moved past (state.stale), and is silent for a current one
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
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
    ROTATION_BASE_BRANCH=develop "$@"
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
- claim: src/**
- how: append the line after src/a.rs:3
- accept: \`grep -c x src/a.rs\`
- expect: 1
- baseline: 0
- deps: none
- return: the file has no third line
P
}
chk() { printf '%s\n' "$1" > "$TMP/p.md"; run python3 "$BIN/plan_check.py" "$TMP/p.md" 2>&1; echo "rc=$?"; }

# ── check ─────────────────────────────────────────────────────────────
expect_eq "check: a well-formed plan passes" "$(chk "$(good_plan)")" "rc=0"
expect_has "check: an empty field" "$(chk "$(good_plan | sed 's/^- deps: none/- deps:/')")" "FAIL s1 field deps is empty"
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
expect_has "open: bundle.open" "$(bs open b1 make x appear)" "rc=0"
echo "bundle page" > "$B/bundle.md"
bs accept b1 >/dev/null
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
expect_has "state rotation: the step's state and branch head" "$out" "| s1 | general | failed | develop | $(g rev-parse --short develop) |"
expect_has "state rotation: the issue with its event id" "$out" "\`$FAIL_ID\` step.fail: gate log /tmp/g.log"
expect_has "state rotation: the revision with its event id and basis" "$out" "\`$REV_ID\` rplan.revise: move s2 to r2 (basis: the gate log)"
json=$(run bash "$BIN/state.sh" rotation --json 2>&1)
expect_eq "state rotation --json: the same data" "$(printf '%s' "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["version"], d["revisions"], d["steps"][0]["state"], len(d["issues"]))')" "${PSHA:0:8} 1 failed 1"
out=$(run bash "$BIN/state.sh" bundle b1 2>&1)
expect_has "state bundle: state and goal" "$out" "# bundle b1 · lane main · accepted · version ${SHA:0:8}"
expect_has "state bundle: its rplans" "$out" "| r1 | ${PSHA:0:8} | final | 1 | r-1-aaaa | failed=1 |"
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

echo "bundles_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
