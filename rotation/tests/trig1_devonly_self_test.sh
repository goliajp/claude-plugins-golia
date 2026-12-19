#!/usr/bin/env bash
#
# rotation kernel — TRIG-1's dev-only rows: rows closed in the round with no git deliverable (measuring tools,
# research, design, root cause), declared in the handoff's trigger section as
#
#   dev-only: <row> <measuring|research|design|root-cause> <evidence path> <what>
#
# count toward the commit floor and the closed count, one each, when the evidence path exists inside the project.
# Only the TRIG-1 line is read here; the other gates fail on this bare fixture and are covered by trig_gate_self_test.
#
#   1  9 commits, 3 closed shas, 3 dev-only rows with evidence  → TRIG-1 PASS commits=9+3, the rows listed
#   2  one row's evidence missing                                 → TRIG-1 FAIL commits=9+2, the row named as not counted
#   3  an unknown kind, a path outside the project, a row twice   → not counted, each named with its reason
#   4  12 commits, 1 closed sha, 2 dev-only rows                  → TRIG-1 PASS closed=1+2
#   5  no dev-only block                                          → the TRIG-1 line has no dev-only text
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
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
expect_not() { if printf '%s\n' "$2" | grep -qE -- "$3"; then bad "$1 (unwanted /$3/)" "$2"; else ok "$1"; fi; }

REPO="$TMP/repo"
mkdir -p "$REPO/.claude" "$REPO/.dev/research" "$REPO/.dev/rc" "$TMP/state"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.dev/\n.claude/\n' > "$REPO/.gitignore"; g add .gitignore; g commit -q -m "chore: seed"
for i in $(seq 1 12); do echo "$i" > "$REPO/f$i.txt"; g add "f$i.txt"; g commit -q -m "feat: change $i"; done
echo notes > "$REPO/.dev/research/alloc.md"
echo notes > "$REPO/.dev/rc/crash.md"
mkdir -p "$REPO/.dev/bench-tool"
S1=$(g rev-parse --short HEAD); S2=$(g rev-parse --short HEAD~1); S3=$(g rev-parse --short HEAD~2)
{
  echo "ROTATION_CONF_KERNEL=1"
  echo "ROTATION_TRIG1_MIN_COMMITS=12"
  echo "ROTATION_TRIG1_MIN_CLOSED=3"
  echo "ROTATION_TRIG2_MIN_WALL_SEC=1800"
  echo "ROTATION_TRIG2_MAX_WALL_SEC=18000"
  echo "ROTATION_TRIG5_SAME_AXIS_MAX=8"
  echo "ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=14"
  echo "ROTATION_AXES=A"
  echo "ROTATION_STAMPS=sweep"
} > "$TMP/rotation.conf"
# a self row <n> commits back, two hours ago
mk_log() {
  printf '{"rotationId":"r-x","at":"x","ts":%d,"project":"repo","trigger":"self","prevHead":"%s","axis":"A"}\n' \
    "$(( $(date +%s) - 7200 ))" "$(g rev-parse --short "HEAD~$1")" > "$TMP/rot.jsonl"
}
mk_handoff() { printf '%s\n' "## rotate-trigger" "" "axis: A" "$@" "gate: 10/0/0" > "$TMP/handoff.md"; }
trig1() {
  env ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF="$TMP/rotation.conf" ROTATION_PROJECT_SH=/dev/null \
    ROTATION_STATE_DIR="$TMP/state" HARDEV_ROTATIONS_LOG="$TMP/rot.jsonl" HARDEV_EVENTS_LOG="$TMP/events.jsonl" \
    HARDEV_HANDOFF_FILE="$TMP/handoff.md" ROTATION_STAMP_DIR="$TMP/stamps" bash "$BIN/trig_gate.sh" 2>&1 | grep '^TRIG-1 '
}
CLOSED3="closed: $S1 one; $S2 two; $S3 three"

# 1
mk_log 9
mk_handoff "$CLOSED3" \
  "dev-only: Q1 research .dev/research/alloc.md compared three allocators" \
  "  Q2 root-cause .dev/rc/crash.md the crash is a double free" \
  "  Q3 measuring .dev/bench-tool the cell timer"
out=$(trig1)
expect_has "1 three dev-only rows lift 9 commits over the floor" "$out" '^TRIG-1 PASS commits=9\+3 dev-only ≥ N=12'
expect_has "1 the counted rows are listed with their evidence" "$out" 'dev-only counted: Q1 \(\.dev/research/alloc\.md\), Q2 \(\.dev/rc/crash\.md\), Q3 \(\.dev/bench-tool\)'

# 2
mk_handoff "$CLOSED3" \
  "dev-only: Q1 research .dev/research/alloc.md compared three allocators" \
  "  Q2 root-cause .dev/rc/crash.md the crash is a double free" \
  "  Q3 design .dev/design/missing.md a design never written"
out=$(trig1)
expect_has "2 a row without its evidence is not counted: 9+2 is under the floor" "$out" '^TRIG-1 FAIL commits=9\+2 dev-only < N=12'
expect_has "2 the rejected row is named with the missing path" "$out" 'dev-only not counted: Q3 \(evidence \.dev/design/missing\.md does not exist\)'

# 3
mk_handoff "$CLOSED3" \
  "dev-only: Q1 research .dev/research/alloc.md compared; Q4 chores .dev/rc/crash.md tidied" \
  "  Q5 research /etc/hosts outside; Q6 research ../repo/.dev/rc/crash.md escapes" \
  "  Q1 research .dev/rc/crash.md the same row again"
out=$(trig1)
expect_has "3 only Q1 counts" "$out" 'commits=9\+1 dev-only'
expect_has "3 an unknown kind is named" "$out" 'Q4 \(kind chores is not measuring, research, design or root-cause\)'
expect_has "3 an absolute path is named" "$out" 'Q5 \(evidence /etc/hosts is not a path inside the project\)'
expect_has "3 a path leaving the project is named" "$out" 'Q6 \(evidence \.\./repo/\.dev/rc/crash\.md is not a path inside the project\)'
expect_has "3 a row named twice counts once" "$out" 'Q1 \(named twice\)'

# 4
mk_log 12
mk_handoff "closed: $S1 one" \
  "dev-only: Q1 research .dev/research/alloc.md compared; Q2 root-cause .dev/rc/crash.md found it"
out=$(trig1)
expect_has "4 dev-only rows count toward the closed measure" "$out" '^TRIG-1 PASS commits=12\+2 dev-only ≥ N=12, closed=1\+2 dev-only ≥ M=3'

# 5
mk_handoff "$CLOSED3"
out=$(trig1)
expect_has "5 without a dev-only block the line is as before" "$out" '^TRIG-1 PASS commits=12 ≥ N=12, closed=3 ≥ M=3$'
expect_not "5 no dev-only text" "$out" 'dev-only'

echo
echo "trig1_devonly_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
