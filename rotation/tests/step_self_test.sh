#!/usr/bin/env bash
#
# Self-test for step.sh: a throwaway repository and events file; nothing reaches the project's own logs.
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REPO="$TMP/repo"; EV="$TMP/events.jsonl"; ROT="$TMP/rotations.jsonl"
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
  ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF=/dev/null ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop bash "$BIN/step.sh" "$@"
}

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

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
