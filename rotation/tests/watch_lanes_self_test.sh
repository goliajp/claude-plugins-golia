#!/usr/bin/env bash
#
# rotation kernel — `watchdog.sh --all` over a project whose first lane has a running executor and whose lane b has
# none, against a throwaway repository with hand-written events:
#
#   floor     no lane is STALE before --stale seconds after the watchdog started
#   once      the lane without an executor ends the watchdog once; the next one watches on, also past --stale
#   others    while it is quiet about that lane, a hit in the first lane still ends it
#   again     an event in the quiet lane, or ROTATION_IDLE_LANE_MAX, makes it reportable again; a stale lane with an
#             executor is reported every time
#   order     the report is recorded only once its line is printed
#   single    --once and the watchdog of one lane read as before, and record nothing
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_not() { case "$2" in *"$3"*) bad "$1" "[$3] present in [$2]" ;; *) ok "$1" ;; esac; }

REPO="$TMP/repo"
mkdir -p "$REPO"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
NOW=$(date +%s)
export GIT_COMMITTER_DATE="$((NOW - 86400)) +0000"
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
C0=$(g rev-parse --short HEAD)
(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$ROOT/bin/init.sh" >/dev/null 2>&1 \
  && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$ROOT/bin/init.sh" --lane b >/dev/null 2>&1) || bad "fixture: init"
S1="$REPO/.claude/rotation-state"; SB="$S1/lanes/b"
agent() { printf '"agent":{"name":"%s","role":"rotation","model":"m","id":"%s"%s}' "$1" "$2" "${3:-}"; }
# lanes <seconds since the first lane's last event>: its executor runs; lane b's ended three hours ago
lanes() {
  local s
  NOW=$(date +%s)
  for s in "$S1" "$SB"; do
    printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 20000))" "$C0" > "$s/rotations.jsonl"
    : > "$s/events.jsonl"
  done
  EV="$S1/events.jsonl"; ev 15000 agent.start "$(agent a-01 ag-a)"; ev "$1" executor.note '"note":{"text":"at work"}'
  EV="$SB/events.jsonl"; ev 15000 agent.start "$(agent b-01 ag-b)"; ev 10800 agent.end "$(agent b-01 ag-b ',"status":"ok"')"
}
# all <seconds> [options]: the watchdog over every lane for at most that long; rc=running when it was still watching
all() {
  local secs=$1; shift
  (cd "$REPO" && python3 - "$secs" bash .claude/rotation/watchdog.sh --all --interval 1 "$@" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[2:], start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
try:
    out, rc = p.communicate(timeout=float(sys.argv[1]))[0], p.returncode
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    out, rc = p.communicate()[0], "running"
print(f"{out}rc={rc}")
PY
  )
}
told() { grep -c '"kind":"stale.reported"' "$SB/events.jsonl"; }

lanes 0
out=$(all 6 --stale 1800)
expect_eq "floor: a lane silent for hours is not STALE as the watchdog starts" "$out" "rc=running"
out=$(all 60 --stale 3)
expect_has "once: past --stale the lane without an executor ends the watchdog" "$out" "rc=11"
expect_has "…naming it" "$out" "== lane b =="
expect_has "…with its STALE line, saying it is said once" "$out" "no executor: reported once"
expect_eq "…recorded in that lane's log" "$(told):$(grep -c stale.reported "$S1/events.jsonl")" "1:0"
NOW=$(date +%s); EV="$S1/events.jsonl"; ev -30 executor.note '"note":{"text":"at work"}'
out=$(all 12 --stale 3)
expect_eq "once: the next watchdog goes on past --stale" "$out" "rc=running"

ev 0 quota.hit "\"quota\":{\"resets\":$((NOW - 5))}"
out=$(all 60 --stale 1800)
expect_has "others: a hit in the first lane still ends it" "$out" "rc=12"
expect_not "…without the quiet lane" "$out" "== lane b =="

# a watchdog ended between the two must report again, not hide the lane: the line comes first, the record after it
lanes 0
NOW=$(date +%s); EV="$S1/events.jsonl"; ev -60 executor.note '"note":{"text":"at work"}'
seen=$(cd "$REPO" && bash .claude/rotation/watchdog.sh --all --interval 1 --stale 3 2>/dev/null | python3 -c 'import sys
for line in sys.stdin:
    if line.startswith("STALE"):
        print(open(sys.argv[1]).read().count("stale.reported"), "stale=raw" in line)' "$SB/events.jsonl")
expect_eq "order: the line is out before the report is recorded" "$seen" "0 False"
expect_eq "…and it is recorded then" "$(told)" 1

lanes 0
NOW=$(date +%s); EV="$SB/events.jsonl"; ev 100 stale.reported '"stale":{"forSec":1800}'
ev 50 manager.start '"managerSession":"s"'
EV="$S1/events.jsonl"; ev -60 executor.note '"note":{"text":"at work"}'
out=$(all 60 --stale 3)
expect_has "again: an event after the report, then silence: reported" "$out" "rc=11"
lanes 0
NOW=$(date +%s); EV="$SB/events.jsonl"; ev 10000 stale.reported '"stale":{"forSec":1800}'
printf 'ROTATION_IDLE_LANE_MAX=9000\n' >> "$REPO/.claude/rotation-lanes/b/rotation.conf"
EV="$S1/events.jsonl"; ev -60 executor.note '"note":{"text":"at work"}'
out=$(all 60 --stale 3)
expect_has "again: ROTATION_IDLE_LANE_MAX seconds after the report" "$out" "rc=11"
lanes 4000
EV="$SB/events.jsonl"; NOW=$(date +%s); ev 0 stale.reported '"stale":{"forSec":1800}'
for n in 1 2; do
  out=$(all 60 --stale 3)
  expect_has "again: the first lane's own silent executor is STALE, watchdog $n" "$out" "rc=11"
  expect_not "…not said to be reported once" "$out" "reported once"
done

lanes 0
out=$(cd "$REPO" && bash .claude/rotation/watchdog.sh --all --once 2>&1; echo "rc=$?")
expect_has "single: --all --once reports the lane" "$out" "rc=11"
EV="$SB/events.jsonl"; ev 0 stale.reported '"stale":{"forSec":1800}'
out=$(cd "$REPO" && bash .claude/rotation-lanes/b/watchdog.sh --once 2>&1; echo "rc=$?")
expect_has "single: the lane's own watchdog reports it, reported before or not" "$out" "rc=11"
expect_eq "…in one line" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 2
expect_not "…as before" "$out" "reported once"
expect_eq "…and records nothing" "$(told)" 1

echo
echo "watch_lanes_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
