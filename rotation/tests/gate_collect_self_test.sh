#!/usr/bin/env bash
#
# rotation kernel — `adapter_run.sh gate --collect <sha>` (gate_collect.sh): the gate.end of a gate that ended on its
# runner after the session holding its ssh died, written from the project's ROTATION_GATE_COLLECT_CMD. The runner is a
# directory here, the collect command a stand-in that copies the log from it and reads the counts with the same
# function as a stand-in gate would.
#
#   collected   gate.end with the registered sha, the counts, the log, the host, via=collect and the local copy's
#               sha256; remote.end ok; the `N pass / F fail / S skip` line; exit 0. A second run refuses (6)
#   failures    F > 0: exit 1 and remote.end fail
#   readers     the recover page offers the command first on the open gate job's collect: lines and drops the job
#               once collected; the close planner's gate coverage and TRIG-11 (trig_gate.sh --commits) count the
#               collected gate.end like any other
#   refused     command not registered (3) · no remote.start for the sha (4) · no remote.marker (5) · a gate.end of
#               that sha exists (6) · the command fails (7) · no GATE-COLLECT line (8) · the end marker not in the
#               log (9) · the log records another sha (10); none of them appends to the events file
#   doctor      WARN gate.collect when ROTATION_GATE_CMD is registered and ROTATION_GATE_COLLECT_CMD is not
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1" "no /$3/ in: $2"; fi; }
expect_not() { if printf '%s\n' "$2" | grep -qE -- "$3"; then bad "$1" "/$3/ found in: $2"; else ok "$1"; fi; }

M="$TMP/proj"; mkdir -p "$M"
g() { git -C "$M" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.claude/\n' > "$M/.gitignore"
echo 0 > "$M/a.txt"; g add -A; g commit -q -m "feat: zero"; C0=$(g rev-parse HEAD)
for i in 1 2 3; do echo "$i" > "$M/a.txt"; g commit -q -am "feat: $i"; done
C1=$(g rev-parse HEAD~2); C2=$(g rev-parse HEAD~1); C3=$(g rev-parse HEAD)

STATE="$TMP/state"; EV="$STATE/events.jsonl"; mkdir -p "$STATE"
printf '{"rotationId":"r-1","at":"x","ts":1,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" > "$STATE/rotations.jsonl"
RUNNER="$TMP/runner"; mkdir -p "$RUNNER/r1/logs"
printf '%s\n' ROTATION_CONF_KERNEL=1 ROTATION_BATCH_MAX=2 ROTATION_TRIG1_MIN_COMMITS=1 ROTATION_TRIG1_MIN_CLOSED=1 \
  ROTATION_TRIG2_MIN_WALL_SEC=0 ROTATION_TRIG2_MAX_WALL_SEC=99999 ROTATION_TRIG5_SAME_AXIS_MAX=9 ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=9 > "$TMP/rotation.conf"

# the project's parse function, shared by its gate and its collect command
cat > "$TMP/gate_parse.sh" <<'EOF'
gate_counts() { sed -nE 's#^([0-9]+) pass / ([0-9]+) fail / ([0-9]+) skip$#\1 \2 \3#p' "$1" | tail -1; }
EOF
cat > "$TMP/gate.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in *[!0-9a-f]*|'') exit 2 ;; esac
EOF
# the collect command: <sha> <remote log> <host or -> <local copy>; a runner is $RUNNER/<host>
cat > "$TMP/collect.sh" <<'EOF'
#!/usr/bin/env bash
[ "$#" -eq 4 ] || exit 2
[ -z "${COLLECT_FAIL:-}" ] || exit 1
. "$(dirname "$0")/gate_parse.sh"
src=$2; [ "$3" = - ] || src="$RUNNER/$3$2"
cp "$src" "$4" || exit 1
[ -z "${COLLECT_GARBLE:-}" ] || { echo "GATE-COLLECT sha=$1 pass=many"; exit 0; }
read -r p f s <<<"$(gate_counts "$4")"
logsha=$(sed -n 's/^gate sha=//p' "$4" | head -1)
echo "copied $2 from $3"
echo "GATE-COLLECT sha=$logsha pass=$p fail=$f skip=$s"
EOF
chmod +x "$TMP/gate.sh" "$TMP/collect.sh"
mkdir -p "$TMP/stamps"
printf 'export ROTATION_STAMP_DIR=%s/stamps\nexport ROTATION_GATE_CMD=%s/gate.sh\n' "$TMP" "$TMP" > "$TMP/project-nocollect.sh"
{ cat "$TMP/project-nocollect.sh"; printf 'export ROTATION_GATE_COLLECT_CMD=%s/collect.sh\n' "$TMP"; } > "$TMP/project.sh"

kenv() {
  (cd "$M" && env RUNNER="$RUNNER" ROTATION_PROJECT_DIR="$M" ROTATION_CONF="$TMP/rotation.conf" \
    ROTATION_PROJECT_SH="${PSH:-$TMP/project.sh}" ROTATION_STATE_DIR="$STATE" "$@")
}
ev() { kenv bash "$BIN/event.sh" "$@" >/dev/null 2>&1; }
collect() { kenv bash "$BIN/adapter_run.sh" gate --collect "$@"; }
lines() { [ -f "$EV" ] && grep -c . "$EV" || echo 0; }
# a finished gate's log on runner r1: `gate sha=<sha>`, the counts, the end marker
runner_log() { printf 'gate sha=%s\n%s\n%s\n' "$2" "$3" "${4:-DONE gate}" > "$RUNNER/r1/logs/$1"; }
start() { ev remote.start remote.kind=gate "remote.sha=$1" "remote.log=/logs/$2" remote.host=r1 ${3+"remote.marker=$3"}; }
last_of() { python3 -c '
import json, sys
e = [json.loads(l) for l in open(sys.argv[1]) if "\"kind\":\"%s\"" % sys.argv[2] in l]
print(eval(sys.argv[3], {"e": e[-1]}) if e else "(none)")' "$EV" "$1" "$2"; }

# refuse <label> <want exit> <stderr pattern> -- <collect args>: the exit, the line, nothing appended
refuse() {
  local label=$1 want=$2 pat=$3; shift 4
  local n0 out rc
  n0=$(lines)
  out=$(collect "$@" 2>&1); rc=$?
  expect_eq "refused, $label: exit $want" "$rc" "$want"
  expect_has "refused, $label: the line names it" "$out" "$pat"
  expect_eq "refused, $label: nothing appended" "$(lines)" "$n0"
}

# ── refusals before anything is run ─────────────────────────────────────
start "$C2" c2.log '^DONE gate'
runner_log c2.log "$C2" "7 pass / 0 fail / 2 skip"
PSH="$TMP/project-nocollect.sh" refuse "command not registered" 3 'ROTATION_GATE_COLLECT_CMD is not registered' -- "$C2"
refuse "no remote.start for the sha" 4 "no remote.start with remote.kind=gate and remote.sha matching $C1" -- "$C1"
start "$C1" c1.log
refuse "the remote.start has no marker" 5 "has no remote.marker" -- "${C1:0:9}"
refuse "usage" 2 'usage: adapter_run.sh gate --collect <sha>' --

# ── refusals from what the log holds ────────────────────────────────────
COLLECT_FAIL=1 refuse "the command fails" 7 'ROTATION_GATE_COLLECT_CMD exited 1' -- "$C2"
COLLECT_GARBLE=1 refuse "no well-formed line" 8 "printed no line 'GATE-COLLECT" -- "$C2"
runner_log c2.log "$C2" "3 pass / 0 fail / 0 skip" "still running"
refuse "the end marker is not in the log" 9 'the end marker /\^DONE gate/ is not in the local copy' -- "$C2"
runner_log c2.log "$C3" "7 pass / 0 fail / 2 skip"
refuse "the log records another sha" 10 "the log records sha $C3, the remote.start registered $C2" -- "$C2"

# ── the readers before the collect ──────────────────────────────────────
runner_log c2.log "$C2" "7 pass / 0 fail / 2 skip"
cat > "$TMP/grep.sh" <<'EOF'
#!/usr/bin/env bash
grep -qE -- "$2" "$RUNNER/$3$1"
EOF
chmod +x "$TMP/grep.sh"
page() { kenv env ROTATION_REMOTE_GREP_CMD="$TMP/grep.sh" bash "$BIN/recover.sh" 2>&1; }
out=$(page)
expect_has "recover: the open gate job's marker is seen" "$out" "kind=gate sha=$C2 log=/logs/c2.log host=r1 .*terminal=seen"
first=$(printf '%s\n' "$out" | grep -A3 "kind=gate sha=$C2" | grep -m1 'collect:')
expect_eq "recover: the first collect: line is gate --collect" "$first" "    collect: bash $BIN/adapter_run.sh gate --collect $C2"
batch=$(kenv bash "$BIN/trig_gate.sh" --commits 2>&1)
expect_has "TRIG-11 before: three commits and no gate.end" "$batch" 'TRIG-11 FAIL'

# ── collected ───────────────────────────────────────────────────────────
n0=$(lines)
out=$(collect "${C2:0:9}" 2>"$TMP/err"); rc=$?
expect_eq "collected: exit 0 (F = 0)" "$rc" 0
expect_eq "collected: the gate's line" "$out" "7 pass / 0 fail / 2 skip"
expect_eq "collected: two events appended" "$(( $(lines) - n0 ))" 2
expect_eq "collected: gate.end with the registered sha and the counts" "$(last_of gate.end 'e["gate"]["sha"], e["gate"]["pass"], e["gate"]["fail"], e["gate"]["skip"]')" "('$C2', 7, 0, 2)"
expect_eq "collected: gate.end names the log, the host and the path it came by" "$(last_of gate.end 'e["gate"]["log"], e["gate"]["host"], e["gate"]["via"]')" "('/logs/c2.log', 'r1', 'collect')"
copy=$(last_of gate.end 'e["collect"]["copy"]')
expect_eq "collected: the local copy is the runner's log" "$(cat "$copy" 2>/dev/null)" "$(cat "$RUNNER/r1/logs/c2.log")"
expect_eq "collected: its sha256 as the kernel computed it" "$(last_of gate.end 'e["collect"]["sha256"]')" "$(shasum -a 256 "$copy" | awk '{print $1}')"
expect_has "collected: the remote.start it collected" "$(last_of gate.end 'e["collect"]["remoteStart"]')" '^[0-9]+-[0-9a-f]{8}$'
expect_eq "collected: remote.end ok for that log" "$(last_of remote.end 'e["remote"]["kind"], e["remote"]["sha"], e["remote"]["log"], e["remote"]["host"], e["remote"]["status"], e["remote"]["via"]')" "('gate', '$C2', '/logs/c2.log', 'r1', 'ok', 'collect')"
expect_eq "collected: the events are this round's" "$(last_of gate.end 'e["rotationId"]')" r-1

# ── the readers after the collect ───────────────────────────────────────
expect_not "recover: the collected job is no longer open" "$(page)" "^  kind=gate sha=$C2 "
cov=$(kenv env ROTATION_EVENTS_LOG="$EV" ROTATION_REPO="$M" python3 -c '
import sys; sys.path.insert(0, sys.argv[1]); import close_lib
c = close_lib.gate_coverage("r-1", [sys.argv[2]], [], [])
print(c["gateEnds"], c["atHead"])' "$BIN" "$C2")
expect_eq "close planner: the collected gate.end counts and is at the sha" "$cov" "1 True"
batch=$(kenv bash "$BIN/trig_gate.sh" --commits 2>&1)
expect_has "TRIG-11 after: the collected gate cuts the batch" "$batch" 'TRIG-11 PASS'
refuse "a second run (already has gate.end)" 6 "$C2 already has gate.end .*7 pass / 0 fail / 2 skip" -- "$C2"

# ── a gate.end written by the gate command itself ───────────────────────
start "$C3" c3.log '^DONE gate'
runner_log c3.log "$C3" "9 pass / 0 fail / 0 skip"
ev gate.end "gate=raw:{\"sha\":\"$C3\",\"pass\":9,\"fail\":0,\"skip\":0,\"log\":\"/logs/c3.log\",\"host\":\"r1\"}"
refuse "a gate.end of that sha exists" 6 "already has gate.end" -- "$C3"

# ── failures ────────────────────────────────────────────────────────────
start "$C1" c1b.log '^DONE gate'
runner_log c1b.log "$C1" "5 pass / 2 fail / 0 skip"
out=$(collect "$C1" 2>/dev/null); rc=$?
expect_eq "failures: exit 1 (F > 0)" "$rc" 1
expect_eq "failures: the line" "$out" "5 pass / 2 fail / 0 skip"
expect_eq "failures: remote.end fail" "$(last_of remote.end 'e["remote"]["sha"], e["remote"]["status"]')" "('$C1', 'fail')"

# ── doctor ──────────────────────────────────────────────────────────────
out=$(PSH="$TMP/project-nocollect.sh" kenv bash "$BIN/doctor.sh" 2>&1)
expect_has "doctor: WARN gate.collect without the command, naming the variable, the contract and the doc" "$out" \
  '^WARN gate.collect ROTATION_GATE_COLLECT_CMD is not a registered file: .*export ROTATION_GATE_COLLECT_CMD=.*GATE-COLLECT sha=<sha> pass=<n> fail=<n> skip=<n>.*configuration.md#the-gate-collect-command'
expect_not "doctor: the WARN is not a FAIL" "$out" '^FAIL gate.collect'
out=$(kenv bash "$BIN/doctor.sh" 2>&1)
expect_not "doctor: silent with the command registered" "$out" 'gate.collect'

echo "gate_collect_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
