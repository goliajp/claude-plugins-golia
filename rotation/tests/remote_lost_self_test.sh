#!/usr/bin/env bash
#
# rotation kernel — a gate whose end was not obtained (remote.lost) and its collect. The runner is a directory here,
# the gate command a stand-in that plays a scene (the events a real gate would record, then its exit code), the
# collect command a stand-in that copies a log from the runner and reads the counts as the gate would.
#
#   ssh drop      the gate exits 255 (or 3) with no gate.end: one remote.lost per runner job with no end, reason
#                 ssh-255 (no-marker for 3), none for a multi-platform gate's host-less summary row; the job then
#                 ends clean and `gate --collect` writes the gate.end: one job, and three platforms summed, with a
#                 remote.end for each row that had none; the collect command gets the 2.6.8 arguments, and
#                 ROTATION_GATE_PLATFORM for a platform job
#   recover       a lost job is listed as end unknown, collectable, with the gate --collect line
#   failure       a gate with F > 0: gate.end as before, no remote.lost, `gate --collect` refuses (6)
#   launcher      remote.end present, no gate.end: collectable, no second remote.end
#   contract      exit 255 with a failing gate.end: WARN gate.contract, no remote.lost
#   rerun         two runs of one sha: the collect reads the most recent run, single and multi-platform; platform
#                 rows recorded before the summary row are not the run's (no remote.lost, refused 11)
#   boundary      run 2 lost with complete logs, run 3 only its summary row: refused (11) with or without a list,
#                 run 2's logs not read; run 2 lost, run 3 complete: run 3's counts only
#   refused       a platform whose log lacks the end marker: exit 9 naming the platform, nothing appended
#   platforms     the summary row's remote.platforms: a listed platform that never registered → the adapter names
#                 it and records no remote.lost for it, the collect refuses (11) with no gate.end; none registered
#                 → no remote.lost for the summary row, refused (11); platform rows and no list → refused (11);
#                 list a,b and rows a,b,c → c is collected and summed too, and its missing marker refuses (9)
#   reap          a session-mode close does not end a lost job's pid (SPARE line, recover lists it, no end-it
#                 hint); remote.abandon (only of a lost job, with a reason) lets the next close end it, also for
#                 a job lost in an earlier round; the kills are observed through a recording ssh, never run
#   event         event.sh refuses a remote.lost whose reason is neither ssh-255 nor no-marker, and a
#                 remote.platforms that is empty or not names; a comma-separated one is written as a list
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
for i in 1 2 3 4 5 6 7 8 9; do echo "$i" > "$M/a.txt"; g commit -q -am "feat: $i"; eval "C$i=\$(g rev-parse HEAD)"; done

STATE="$TMP/state"; EV="$STATE/events.jsonl"; mkdir -p "$STATE"
printf '{"rotationId":"r-1","at":"x","ts":1,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" > "$STATE/rotations.jsonl"
RUNNER="$TMP/runner"; mkdir -p "$RUNNER"/r1/logs "$RUNNER"/r2/logs "$RUNNER"/r3/logs
printf '%s\n' ROTATION_CONF_KERNEL=1 ROTATION_BATCH_MAX=20 ROTATION_TRIG1_MIN_COMMITS=1 ROTATION_TRIG1_MIN_CLOSED=1 \
  ROTATION_TRIG2_MIN_WALL_SEC=0 ROTATION_TRIG2_MAX_WALL_SEC=99999 ROTATION_TRIG5_SAME_AXIS_MAX=9 ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=9 > "$TMP/rotation.conf"

cat > "$TMP/gate_parse.sh" <<'EOF'
gate_counts() { sed -nE 's#^([0-9]+) pass / ([0-9]+) fail / ([0-9]+) skip$#\1 \2 \3#p' "$1" | tail -1; }
EOF
# the gate: plays the scene $GATE_PLAY (shell lines, $1 the sha, `ev` records an event); its exit is the scene's
cat > "$TMP/gate.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in *[!0-9a-f]*|'') exit 2 ;; esac
ev() { bash "$KBIN/event.sh" "$@" >/dev/null; }
. "$GATE_PLAY"
EOF
# the collect command, the 2.6.8 call form: <sha> <remote log> <host or -> <local copy>; a runner is $RUNNER/<host>
cat > "$TMP/collect.sh" <<'EOF'
#!/usr/bin/env bash
[ "$#" -eq 4 ] || exit 2
. "$(dirname "$0")/gate_parse.sh"
src=$2; [ "$3" = - ] || src="$RUNNER/$3$2"
cp "$src" "$4" || exit 1
echo "$* platform=${ROTATION_GATE_PLATFORM:-}" >> "$CALLS"
read -r p f s <<<"$(gate_counts "$4")"
logsha=$(sed -n 's/^gate sha=//p' "$4" | head -1)
echo "GATE-COLLECT sha=$logsha pass=$p fail=$f skip=$s"
EOF
chmod +x "$TMP/gate.sh" "$TMP/collect.sh"
mkdir -p "$TMP/stamps"
printf 'export ROTATION_STAMP_DIR=%s/stamps\nexport ROTATION_GATE_CMD=%s/gate.sh\nexport ROTATION_GATE_COLLECT_CMD=%s/collect.sh\n' "$TMP" "$TMP" "$TMP" > "$TMP/project.sh"
CALLS="$TMP/calls"

kenv() {
  (cd "$M" && env RUNNER="$RUNNER" CALLS="$CALLS" KBIN="$BIN" ROTATION_PROJECT_DIR="$M" ROTATION_CONF="$TMP/rotation.conf" \
    ROTATION_PROJECT_SH="$TMP/project.sh" ROTATION_STATE_DIR="$STATE" "$@")
}
ev() { kenv bash "$BIN/event.sh" "$@" >/dev/null 2>&1; }
play() { printf '%s\n' "$@" > "$TMP/play.sh"; }
gate() { kenv env GATE_PLAY="$TMP/play.sh" bash "$BIN/adapter_run.sh" gate "$@"; }
collect() { kenv bash "$BIN/adapter_run.sh" gate --collect "$@"; }
lines() { [ -f "$EV" ] && grep -c . "$EV" || echo 0; }
# a finished log on runner <host>: `gate sha=<sha>`, the counts, the end marker
runner_log() { printf 'gate sha=%s\n%s\nDONE gate\n' "$3" "$4" > "$RUNNER/$1$2"; }
# the events appended since line <n>, one python expression over each event of <kind> (e), one line each
since() { python3 -c '
import json, sys
n, kind, expr = int(sys.argv[2]), sys.argv[3], sys.argv[4]
for i, l in enumerate(open(sys.argv[1]), 1):
    e = json.loads(l)
    if i > n and e.get("kind") == kind:
        print(eval(expr, {"e": e}))' "$EV" "$1" "$2" "$3"; }
count() { since "$1" "$2" 1 | grep -c . ; }

# ── ssh drop, single platform ───────────────────────────────────────────
start1='ev remote.start remote.kind=gate "remote.sha=$1" remote.log=/logs/s1.log "remote.marker=^DONE gate" remote.host=r1 remote.pid=int:4242'
play "$start1" 'echo "ssh: connection lost" >&2' 'exit 255'
n0=$(lines)
out=$(gate "$C1" 2>&1); rc=$?
expect_eq "drop: the adapter passes 255 through" "$rc" 255
expect_eq "drop: one remote.lost" "$(count "$n0" remote.lost)" 1
expect_eq "drop: remote.lost carries the job and reason ssh-255" "$(since "$n0" remote.lost 'tuple(e["remote"].get(k) for k in ("kind","sha","log","marker","host","pid","platform","reason","rc"))')" \
  "('gate', '$C1', '/logs/s1.log', '^DONE gate', 'r1', 4242, None, 'ssh-255', 255)"
expect_eq "drop: no gate.end" "$(count "$n0" gate.end)" 0
expect_eq "drop: no remote.end" "$(count "$n0" remote.end)" 0
expect_has "drop: the adapter names the collect" "$out" "recorded remote.lost; once the job has ended: adapter_run.sh gate --collect $C1"

# the recover page before the job ends: no probe configured, the end unknown, the collect offered
page() { kenv bash "$BIN/recover.sh" 2>&1; }
out=$(page)
expect_has "recover: the lost job is listed as end unknown, collectable" "$out" "kind=gate sha=$C1 log=/logs/s1.log host=r1 .*terminal=unknown.* end unknown, collectable \(remote.lost ssh-255 "
first=$(printf '%s\n' "$out" | grep -A3 "kind=gate sha=$C1" | grep -m1 'collect:')
expect_eq "recover: its collect: line is gate --collect" "$first" "    collect: bash $BIN/adapter_run.sh gate --collect $C1"
expect_has "recover: the action line marks it lost" "$out" "remote:gate@$C1\(unknown,lost\)"
printf 'gate sha=%s\n3 pass / 0 fail / 0 skip\n' "$C1" > "$RUNNER/r1/logs/s1.log"
out=$(collect "$C1" 2>&1); rc=$?
expect_eq "drop: collect before the job ended refuses (9)" "$rc" 9

runner_log r1 /logs/s1.log "$C1" "12 pass / 0 fail / 1 skip"
: > "$CALLS"
n0=$(lines)
out=$(collect "$C1" 2>/dev/null); rc=$?
expect_eq "drop: collected after the job ended clean, exit 0" "$rc" 0
expect_eq "drop: the line" "$out" "12 pass / 0 fail / 1 skip"
expect_eq "drop: gate.end with the counts, the log and via collect" "$(since "$n0" gate.end '(e["gate"]["sha"], e["gate"]["pass"], e["gate"]["fail"], e["gate"]["skip"], e["gate"]["log"], e["gate"]["host"], e["gate"]["via"])')" \
  "('$C1', 12, 0, 1, '/logs/s1.log', 'r1', 'collect')"
expect_eq "drop: one remote.end ok" "$(since "$n0" remote.end '(e["remote"]["kind"], e["remote"]["status"], e["remote"]["via"])')" "('gate', 'ok', 'collect')"
expect_has "drop: the collect command got the 2.6.8 arguments, no platform" "$(cat "$CALLS")" "^$C1 /logs/s1.log r1 $STATE/gate-collect/gate-$C1-[0-9]+\.log platform=$"
expect_not "recover: the collected job is no longer open" "$(page)" "^  kind=gate sha=$C1 "

# ── ssh drop, three platforms; one ended before the drop ───────────────
multi() {  # [exit]: the summary row and three platform rows; mac's own wait recorded its end
  play 'ev remote.start remote.kind=gate "remote.sha=$1" remote.log=gate-summary.log "remote.marker=^ALL DONE" remote.platforms=list:mac,linux,vision' \
    "ev remote.start remote.kind=gate-mac \"remote.sha=\$1\" remote.log=/logs/mac-\$1.log \"remote.marker=^DONE gate\" remote.host=r1 remote.pid=int:11" \
    "ev remote.start remote.kind=gate-linux \"remote.sha=\$1\" remote.log=/logs/linux-\$1.log \"remote.marker=^DONE gate\" remote.host=r2 remote.pid=int:22" \
    "ev remote.start remote.kind=gate-vision \"remote.sha=\$1\" remote.log=/logs/vision-\$1.log \"remote.marker=^DONE gate\" remote.host=r3 remote.pid=int:33" \
    "ev remote.end remote.kind=gate-mac \"remote.sha=\$1\" remote.log=/logs/mac-\$1.log remote.host=r1 remote.status=ok" \
    "exit ${1:-255}"
}
multi
n0=$(lines)
gate "$C2" >/dev/null 2>&1; rc=$?
expect_eq "multi drop: exit 255" "$rc" 255
expect_eq "multi drop: remote.lost for the two platforms with no end, none for the summary row" \
  "$(since "$n0" remote.lost '(e["remote"]["platform"], e["remote"]["kind"], e["remote"]["host"], e["remote"]["pid"], e["remote"]["reason"])' | tr '\n' ' ')" \
  "('linux', 'gate-linux', 'r2', 22, 'ssh-255') ('vision', 'gate-vision', 'r3', 33, 'ssh-255') "
expect_eq "multi drop: no gate.end" "$(count "$n0" gate.end)" 0
out=$(page)
expect_has "recover: a lost platform job offers gate --collect" "$(printf '%s\n' "$out" | grep -A3 "kind=gate-linux sha=$C2")" "collect: bash $BIN/adapter_run.sh gate --collect $C2"

runner_log r1 "/logs/mac-$C2.log" "$C2" "10 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$C2.log" "$C2" "20 pass / 0 fail / 2 skip"
runner_log r3 "/logs/vision-$C2.log" "$C2" "5 pass / 0 fail / 1 skip"
: > "$CALLS"
n0=$(lines)
out=$(collect "${C2:0:10}" 2>/dev/null); rc=$?
expect_eq "multi collect: exit 0" "$rc" 0
expect_eq "multi collect: the summed line" "$out" "35 pass / 0 fail / 3 skip"
expect_eq "multi collect: one call per platform, the 2.6.8 arguments, ROTATION_GATE_PLATFORM set" \
  "$(sed -E 's#gate-[0-9a-f]+-([a-z]+)-[0-9]+\.log#COPY-\1#' "$CALLS" | tr '\n' '|')" \
  "$C2 /logs/mac-$C2.log r1 $STATE/gate-collect/COPY-mac platform=mac|$C2 /logs/linux-$C2.log r2 $STATE/gate-collect/COPY-linux platform=linux|$C2 /logs/vision-$C2.log r3 $STATE/gate-collect/COPY-vision platform=vision|"
expect_eq "multi collect: gate.end with the sums, the summary log, no host" \
  "$(since "$n0" gate.end '(e["gate"]["sha"], e["gate"]["pass"], e["gate"]["fail"], e["gate"]["skip"], e["gate"]["log"], e["gate"].get("host"), e["gate"]["via"])')" \
  "('$C2', 35, 0, 3, 'gate-summary.log', None, 'collect')"
expect_eq "multi collect: gate.platforms" "$(since "$n0" gate.end '[(p["platform"], p["pass"], p["fail"], p["skip"], p["host"]) for p in e["gate"]["platforms"]]')" \
  "[('mac', 10, 0, 0, 'r1'), ('linux', 20, 0, 2, 'r2'), ('vision', 5, 0, 1, 'r3')]"
expect_eq "multi collect: each platform's copy and its sha256" \
  "$(since "$n0" gate.end '[(p["platform"], len(p["sha256"]), p["copy"].endswith(".log")) for p in e["collect"]["platforms"]]')" \
  "[('mac', 64, True), ('linux', 64, True), ('vision', 64, True)]"
expect_eq "multi collect: remote.end for linux, vision and the summary row, none again for mac" \
  "$(since "$n0" remote.end '(e["remote"]["kind"], e["remote"]["status"], e["remote"]["via"])' | tr '\n' ' ')" \
  "('gate-linux', 'ok', 'collect') ('gate-vision', 'ok', 'collect') ('gate', 'ok', 'collect') "
out=$(page)
expect_not "recover: no job of the collected multi-platform gate is open" "$out" "^  kind=gate[a-z-]* sha=$C2 "

# exit 3 (the project's own `sync failed or ssh died`): the same, reason no-marker
multi 3
n0=$(lines)
gate "$C3" >/dev/null 2>&1; rc=$?
expect_eq "exit 3: passed through" "$rc" 3
expect_eq "exit 3: remote.lost reason no-marker, rc 3" "$(since "$n0" remote.lost '(e["remote"]["platform"], e["remote"]["reason"], e["remote"]["rc"])' | tr '\n' ' ')" \
  "('linux', 'no-marker', 3) ('vision', 'no-marker', 3) "

# a platform whose log has no end marker: refused naming it, nothing appended
runner_log r1 "/logs/mac-$C3.log" "$C3" "1 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$C3.log" "$C3" "1 pass / 0 fail / 0 skip"
printf 'gate sha=%s\n3 pass / 0 fail / 0 skip\n' "$C3" > "$RUNNER/r3/logs/vision-$C3.log"
n0=$(lines)
out=$(collect "$C3" 2>&1); rc=$?
expect_eq "multi refused: exit 9" "$rc" 9
expect_has "multi refused: the platform is named" "$out" "^gate --collect: vision: the end marker"
expect_eq "multi refused: nothing appended" "$(lines)" "$n0"

# ── a real test failure ─────────────────────────────────────────────────
play "${start1/s1.log/f.log}" \
  'ev gate.end "gate=raw:{\"sha\":\"$1\",\"pass\":8,\"fail\":2,\"skip\":0,\"log\":\"/logs/f.log\",\"host\":\"r1\"}"' \
  'ev remote.end remote.kind=gate "remote.sha=$1" remote.log=/logs/f.log remote.host=r1 remote.status=fail' \
  'echo "8 pass / 2 fail / 0 skip"' 'exit 1'
n0=$(lines)
out=$(gate "$C4" 2>&1); rc=$?
expect_eq "failure: exit 1" "$rc" 1
expect_eq "failure: gate.end with the failure count" "$(since "$n0" gate.end '(e["gate"]["sha"], e["gate"]["fail"])')" "('$C4', 2)"
expect_eq "failure: no remote.lost" "$(count "$n0" remote.lost)" 0
expect_not "failure: no WARN" "$out" 'WARN gate.contract'
runner_log r1 /logs/f.log "$C4" "8 pass / 2 fail / 0 skip"
n0=$(lines)
out=$(collect "$C4" 2>&1); rc=$?
expect_eq "failure: collect refuses (6)" "$rc" 6
expect_has "failure: the refusal names the gate.end" "$out" "$C4 already has gate.end .*8 pass / 2 fail / 0 skip"
expect_eq "failure: nothing appended" "$(lines)" "$n0"

# ── the launcher died: remote.end on record, no gate.end ────────────────
ev remote.start remote.kind=gate "remote.sha=$C5" remote.log=/logs/l.log "remote.marker=^DONE gate" remote.host=r1
ev remote.end remote.kind=gate "remote.sha=$C5" remote.log=/logs/l.log remote.host=r1 remote.status=ok
runner_log r1 /logs/l.log "$C5" "4 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "$C5" 2>/dev/null); rc=$?
expect_eq "launcher died: collected, exit 0" "$rc" 0
expect_eq "launcher died: gate.end" "$(since "$n0" gate.end '(e["gate"]["sha"], e["gate"]["pass"], e["gate"]["via"])')" "('$C5', 4, 'collect')"
expect_eq "launcher died: no second remote.end" "$(count "$n0" remote.end)" 0

# ── the old project-side behaviour: exit 255 with a failing gate.end ────
play "${start1/s1.log/w.log}" \
  'ev gate.end "gate=raw:{\"sha\":\"$1\",\"pass\":0,\"fail\":1,\"skip\":0,\"log\":\"/logs/w.log\",\"host\":\"r1\"}"' \
  'echo "0 pass / 1 fail / 0 skip"' 'exit 255'
n0=$(lines)
out=$(gate "$C6" 2>&1); rc=$?
expect_eq "contract: exit 255 passed through" "$rc" 255
expect_has "contract: WARN gate.contract naming the exit, the sha, the failures and the doc" "$out" \
  "^WARN gate.contract the gate command exited 255 .*gate.end sha=$C6 with 1 fail.*configuration.md#a-lost-connection"
expect_eq "contract: no remote.lost" "$(count "$n0" remote.lost)" 0

# ── a rerun of the same sha: the most recent run is collected ──────────
play "${start1/s1.log/r-a.log}" 'exit 255'; gate "$C7" >/dev/null 2>&1
play "${start1/s1.log/r-b.log}" 'exit 255'; gate "$C7" >/dev/null 2>&1
expect_eq "rerun: two remote.lost, one per run" "$(since 0 remote.lost 'e["remote"]["log"]' | grep -c '/logs/r-')" 2
runner_log r1 /logs/r-a.log "$C7" "1 pass / 1 fail / 0 skip"
runner_log r1 /logs/r-b.log "$C7" "6 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "$C7" 2>/dev/null); rc=$?
expect_eq "rerun: the most recent run's counts" "$rc $out" "0 6 pass / 0 fail / 0 skip"
expect_eq "rerun: its log" "$(since "$n0" gate.end 'e["gate"]["log"]')" "/logs/r-b.log"

# multi-platform rerun: run one's platforms are not mixed into run two's
R=$C8
multi; gate "$R" >/dev/null 2>&1
play 'ev remote.start remote.kind=gate "remote.sha=$1" remote.log=gate-summary.log "remote.marker=^ALL DONE" remote.platforms=mac,linux' \
  'ev remote.start remote.kind=gate-mac "remote.sha=$1" remote.log=/logs/mac2.log "remote.marker=^DONE gate" remote.host=r1' \
  'ev remote.start remote.kind=gate-linux "remote.sha=$1" remote.log=/logs/linux2.log "remote.marker=^DONE gate" remote.host=r2' \
  'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 "/logs/mac-$R.log" "$R" "1 pass / 9 fail / 0 skip"
runner_log r2 "/logs/linux-$R.log" "$R" "1 pass / 9 fail / 0 skip"
runner_log r3 "/logs/vision-$R.log" "$R" "1 pass / 9 fail / 0 skip"
runner_log r1 /logs/mac2.log "$R" "3 pass / 0 fail / 0 skip"
runner_log r2 /logs/linux2.log "$R" "4 pass / 1 fail / 0 skip"
n0=$(lines)
out=$(collect "$R" 2>/dev/null); rc=$?
expect_eq "multi rerun: run two only, exit 1 for its failure" "$rc $out" "1 7 pass / 1 fail / 0 skip"
expect_eq "multi rerun: its two platforms" "$(since "$n0" gate.end '[(p["platform"], p["log"]) for p in e["gate"]["platforms"]]')" \
  "[('mac', '/logs/mac2.log'), ('linux', '/logs/linux2.log')]"
expect_eq "multi rerun: linux's remote.end is fail" "$(since "$n0" remote.end '(e["remote"]["kind"], e["remote"]["status"])' | tr '\n' ' ')" \
  "('gate-mac', 'ok') ('gate-linux', 'fail') ('gate', 'fail') "

# platform rows recorded before the summary row are not the run's: the summary row comes first
R=$C9
play "ev remote.start remote.kind=gate-mac \"remote.sha=\$1\" remote.log=/logs/pre-a.log \"remote.marker=^DONE gate\" remote.host=r1" \
  'ev remote.start remote.kind=gate "remote.sha=$1" remote.log=gate-summary.log "remote.marker=^ALL DONE" remote.platforms=list:mac' 'exit 255'
n0=$(lines)
out=$(gate "$R" 2>&1)
expect_eq "platform rows first: no remote.lost for a row before the summary row" "$(count "$n0" remote.lost)" 0
expect_has "platform rows first: mac is named as never registered" "$out" "platform\(s\) mac listed on the summary row"
runner_log r1 /logs/pre-a.log "$R" "2 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "$R" 2>&1); rc=$?
expect_eq "platform rows first: collect refuses (11)" "$rc" 11
expect_eq "platform rows first: nothing appended" "$(lines)" "$n0"

# ── the expected platforms on the summary row ───────────────────────────
for i in 1 2 3 4 5 6; do echo "p$i" > "$M/a.txt"; g commit -q -am "feat: p$i"; eval "P$i=\$(g rev-parse HEAD)"; done
summary() { echo "ev remote.start remote.kind=gate \"remote.sha=\$1\" remote.log=gate-summary.log \"remote.marker=^ALL DONE\"${1:+ remote.platforms=list:$1}"; }
prow() { echo "ev remote.start remote.kind=gate-$1 \"remote.sha=\$1\" remote.log=/logs/$1-\$1.log \"remote.marker=^DONE gate\" remote.host=$2"; }

# listed vision never registered (the session dropped before its row): named, no remote.lost for it, refused
R=$P1
play "$(summary mac,linux,vision)" "$(prow mac r1)" "$(prow linux r2)" 'exit 255'
n0=$(lines)
out=$(gate "$R" 2>&1); rc=$?
expect_eq "never registered: exit 255" "$rc" 255
expect_eq "never registered: remote.lost only for the two rows on record" \
  "$(since "$n0" remote.lost 'e["remote"]["platform"]' | tr '\n' ' ')" "mac linux "
expect_has "never registered: the adapter names the platform that never registered" "$out" \
  "^adapter_run: gate exited 255: platform\(s\) vision listed on the summary row \(remote.platforms\) recorded no remote.start: the job never registered"
runner_log r1 "/logs/mac-$R.log" "$R" "3 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$R.log" "$R" "4 pass / 0 fail / 0 skip"
: > "$CALLS"
n0=$(lines)
out=$(collect "$R" 2>&1); rc=$?
expect_eq "never registered: collect refuses (11)" "$rc" 11
expect_has "never registered: the refusal names the missing platform" "$out" \
  "^gate --collect: the summary remote.start of $R .* expects platforms mac,linux,vision; vision recorded no remote.start in the most recent run \(present: linux,mac\)"
expect_eq "never registered: no gate.end, nothing appended" "$(lines)" "$n0"
expect_eq "never registered: the collect command was not called" "$(grep -c . "$CALLS")" 0

# a list and no platform row at all: the summary row is no runner job, and the run is refused
R=$P2
play "$(summary mac,linux)" 'exit 255'
n0=$(lines)
out=$(gate "$R" 2>&1); rc=$?
expect_eq "none registered: no remote.lost for the summary row" "$(count "$n0" remote.lost)" 0
expect_has "none registered: both named" "$out" "platform\(s\) mac,linux listed on the summary row"
n0=$(lines)
out=$(collect "$R" 2>&1); rc=$?
expect_eq "none registered: collect refuses (11)" "$rc" 11
expect_eq "none registered: nothing appended" "$(lines)" "$n0"

# platform rows and no list: refused, the message says to record the list
R=$P3
play "$(summary)" "$(prow mac r1)" "$(prow linux r2)" 'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 "/logs/mac-$R.log" "$R" "3 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$R.log" "$R" "4 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "$R" 2>&1); rc=$?
expect_eq "no list: collect refuses (11)" "$rc" 11
expect_has "no list: the refusal asks for remote.platforms on the summary row" "$out" \
  "^gate --collect: the run of $R has platform rows \(gate-linux,gate-mac\) but its summary remote.start .* carries no remote.platforms.*remote.platforms=list:<platform>,<platform>"
expect_eq "no list: nothing appended" "$(lines)" "$n0"

# list a,b and rows a,b,c: the conditional platform is collected and summed too
R=$P4
play "$(summary mac,linux)" "$(prow mac r1)" "$(prow linux r2)" "$(prow vision r3)" 'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 "/logs/mac-$R.log" "$R" "3 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$R.log" "$R" "4 pass / 0 fail / 1 skip"
runner_log r3 "/logs/vision-$R.log" "$R" "5 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "$R" 2>/dev/null); rc=$?
expect_eq "conditional platform: collected with its counts" "$rc $out" "0 12 pass / 0 fail / 1 skip"
expect_eq "conditional platform: in gate.platforms" "$(since "$n0" gate.end '[p["platform"] for p in e["gate"]["platforms"]]')" "['mac', 'linux', 'vision']"
# …and like any platform its end marker is required
R=$P5
play "$(summary mac,linux)" "$(prow mac r1)" "$(prow linux r2)" "$(prow vision r3)" 'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 "/logs/mac-$R.log" "$R" "3 pass / 0 fail / 0 skip"
runner_log r2 "/logs/linux-$R.log" "$R" "4 pass / 0 fail / 0 skip"
printf 'gate sha=%s\n5 pass / 0 fail / 0 skip\n' "$R" > "$RUNNER/r3/logs/vision-$R.log"
n0=$(lines)
out=$(collect "$R" 2>&1); rc=$?
expect_eq "conditional platform without its marker: refused (9)" "$rc" 9
expect_has "conditional platform without its marker: named" "$out" "^gate --collect: vision: the end marker"
expect_eq "conditional platform without its marker: nothing appended" "$(lines)" "$n0"

# a single-platform run with no list is collected as before
R=$P6
play "ev remote.start remote.kind=gate \"remote.sha=\$1\" remote.log=/logs/one.log \"remote.marker=^DONE gate\" remote.host=r1" 'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 /logs/one.log "$R" "2 pass / 0 fail / 0 skip"
out=$(collect "$R" 2>/dev/null); rc=$?
expect_eq "single platform, no list: collected as before" "$rc $out" "0 2 pass / 0 fail / 0 skip"

# ── the run boundary: a run is its summary row and the platform rows after it ──
for i in 1 2 3; do echo "q$i" > "$M/a.txt"; g commit -q -am "feat: q$i"; eval "Q$i=\$(g rev-parse HEAD)"; done
plog() { echo "ev remote.start remote.kind=gate-$1 \"remote.sha=\$1\" remote.log=/logs/$1-$3.log \"remote.marker=^DONE gate\" remote.host=$2"; }
# run 2 complete on its runners but lost; run 3 recorded only its summary row before the session dropped
for list in mac,linux ''; do
  R=$Q1; [ -n "$list" ] || R=$Q2
  play "$(summary mac,linux)" "$(plog mac r1 run2)" "$(plog linux r2 run2)" 'exit 255'
  gate "$R" >/dev/null 2>&1
  runner_log r1 /logs/mac-run2.log "$R" "3 pass / 0 fail / 0 skip"
  runner_log r2 /logs/linux-run2.log "$R" "4 pass / 0 fail / 0 skip"
  play "$(summary "$list")" 'exit 255'
  gate "$R" >/dev/null 2>&1
  : > "$CALLS"
  n0=$(lines)
  out=$(collect "$R" 2>&1); rc=$?
  expect_eq "run 3 summary only (list '${list}'): collect refuses (11)" "$rc" 11
  expect_eq "run 3 summary only (list '${list}'): nothing appended" "$(lines)" "$n0"
  expect_eq "run 3 summary only (list '${list}'): run 2's logs are not read" "$(grep -c . "$CALLS")" 0
done
expect_has "run 3 summary only, no list: the refusal says nothing is registered for this run" "$out" \
  "^gate --collect: the most recent run of $Q2 .* has no gate-<platform> row after its summary row .*nothing is registered for this run"
# run 2 lost, run 3 complete: run 3's counts only
R=$Q3
play "$(summary mac,linux)" "$(plog mac r1 q3a)" "$(plog linux r2 q3a)" 'exit 255'
gate "$R" >/dev/null 2>&1
play "$(summary mac,linux)" "$(plog mac r1 q3b)" "$(plog linux r2 q3b)" 'exit 255'
gate "$R" >/dev/null 2>&1
runner_log r1 /logs/mac-q3a.log "$R" "1 pass / 7 fail / 0 skip"
runner_log r2 /logs/linux-q3a.log "$R" "1 pass / 7 fail / 0 skip"
runner_log r1 /logs/mac-q3b.log "$R" "5 pass / 0 fail / 0 skip"
runner_log r2 /logs/linux-q3b.log "$R" "6 pass / 0 fail / 1 skip"
n0=$(lines)
out=$(collect "$R" 2>/dev/null); rc=$?
expect_eq "run 3 complete: its counts only" "$rc $out" "0 11 pass / 0 fail / 1 skip"
expect_eq "run 3 complete: its logs" "$(since "$n0" gate.end '[p["log"] for p in e["gate"]["platforms"]]')" "['/logs/mac-q3b.log', '/logs/linux-q3b.log']"

# ── the close spares a lost job until it is collected or given up ───────
# the runner is a recording ssh: the reaper's command for a pid is observed, never run
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/ssh" <<'EOF'
#!/bin/sh
echo "$*" >> "$SSH_CALLS"
echo "ended pid (recorded)"
EOF
chmod +x "$TMP/fakebin/ssh"
ln -s /bin/bash "$TMP/claude-sim"
SSH_CALLS="$TMP/ssh.calls"
START='Mon Jan  1 00:00:00 2001'
reap() {  # reap <rotationId>: a session-mode close of that round, under a fake session process
  : > "$SSH_CALLS"
  "$TMP/claude-sim" -c 'PATH="$1:$PATH" SSH_CALLS="$2" ROTATION_STATE_DIR="$3" ROTATION_EVENTS_LOG="$4" ROTATION_REAP_ROTATION_ID="$5" bash "$6/kill_stray_shells.sh"' \
    reap "$TMP/fakebin" "$SSH_CALLS" "$STATE" "$EV" "$1" "$BIN" 2>&1
}
killed() { grep -c -- "-p $1)" "$SSH_CALLS" 2>/dev/null || true; }  # the command reads the pid's start time first
ev remote.start remote.kind=gate-linux "remote.sha=$C9" remote.log=/logs/reap-a.log "remote.marker=^DONE gate" remote.host=r2 remote.pid=int:777001 "remote.pidStart=$START"
ev remote.start remote.kind=gate-mac "remote.sha=$C9" remote.log=/logs/reap-b.log "remote.marker=^DONE gate" remote.host=r1 remote.pid=int:777002 "remote.pidStart=$START"
ev remote.lost remote.kind=gate-linux "remote.sha=$C9" remote.log=/logs/reap-a.log remote.reason=ssh-255
out=$(reap r-1)
expect_eq "reap: the lost job's pid is not ended" "$(killed 777001)" 0
expect_has "reap: a SPARE line names it and how it leaves that state" "$out" \
  "^SPARE pid 777001 on r2: gate-linux $C9 log /logs/reap-a.log is lost \(remote.lost ssh-255 .*remote.abandon remote.log=/logs/reap-a.log"
expect_eq "reap: an open job that is not lost is ended as before" "$(killed 777002)" 1
out=$(kenv bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "recover: the spared job is still listed, collectable" "$out" "log=/logs/reap-a.log host=r2 .* end unknown, collectable"
expect_not "recover: no end-it command for the lost job" "$(printf '%s\n' "$out" | grep -A4 'log=/logs/reap-a.log')" "end it"

# remote.abandon: only a lost job, with a reason
n0=$(lines)
out=$(kenv bash "$BIN/event.sh" remote.abandon remote.log=/logs/reap-b.log remote.reason=x 2>&1); rc=$?
expect_eq "abandon: a job that is not lost is refused (2)" "$rc" 2
expect_has "abandon: the refusal says why" "$out" "/logs/reap-b.log is not a lost job .*no remote.lost: the close ends it as it is"
out=$(kenv bash "$BIN/event.sh" remote.abandon remote.log=/logs/reap-a.log 2>&1); rc=$?
expect_eq "abandon: without a reason is refused (2)" "$rc" 2
out=$(kenv bash "$BIN/event.sh" remote.abandon remote.log=/logs/s1.log remote.reason=x 2>&1); rc=$?
expect_eq "abandon: a lost job already collected is refused (2)" "$rc:$(printf '%s' "$out" | grep -c 'its end is recorded')" "2:1"
expect_eq "abandon: nothing appended by the refusals" "$(lines)" "$n0"

ev remote.abandon remote.log=/logs/reap-a.log "remote.reason=the runner was reimaged"
expect_eq "abandon: recorded" "$(count "$n0" remote.abandon)" 1
out=$(kenv bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "recover: the given-up job is listed until the close ends it" "$out" "log=/logs/reap-a.log .* lost, given up \(remote.abandon .*: the runner was reimaged\): the next close ends its registered pid"
out=$(reap r-1)
expect_eq "reap after the abandon: the pid is ended" "$(killed 777001)" 1
expect_not "reap after the abandon: no SPARE line for it" "$out" "^SPARE pid 777001 "

# a job lost in one round and given up in the next: that next round's close ends it
ev remote.start remote.kind=gate-vision "remote.sha=$C9" remote.log=/logs/reap-c.log "remote.marker=^DONE gate" remote.host=r3 remote.pid=int:777003 "remote.pidStart=$START"
ev remote.lost remote.kind=gate-vision "remote.sha=$C9" remote.log=/logs/reap-c.log remote.reason=no-marker
reap r-1 >/dev/null
expect_eq "reap: lost in r-1, spared at its close" "$(killed 777003)" 0
printf '{"rotationId":"r-2","at":"x","ts":2,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" >> "$STATE/rotations.jsonl"
reap r-2 >/dev/null
expect_eq "reap: r-2's close leaves r-1's lost job alone" "$(killed 777003)" 0
ev remote.abandon remote.log=/logs/reap-c.log remote.reason=gone
expect_eq "abandon: recorded in r-2" "$(since "$(( $(lines) - 1 ))" remote.abandon 'e["rotationId"]')" "r-2"
reap r-2 >/dev/null
expect_eq "reap: the close of the round that gave it up ends it" "$(killed 777003)" 1
# a collected job (gate.end) is ended by its end, and gets no command at all
reap r-1 >/dev/null
expect_eq "reap: the collected single-platform job is not touched" "$(grep -c 4242 "$SSH_CALLS")" 0

# ── the event itself ────────────────────────────────────────────────────
n0=$(lines)
out=$(kenv bash "$BIN/event.sh" remote.lost remote.kind=gate remote.log=/logs/z.log remote.reason=timeout 2>&1); rc=$?
expect_eq "event: remote.lost with another reason is refused (2)" "$rc" 2
expect_has "event: the refusal names the two reasons" "$out" 'remote.reason=ssh-255 or remote.reason=no-marker'
expect_eq "event: nothing appended" "$(lines)" "$n0"

for bad in 'remote.platforms=' 'remote.platforms=list:' 'remote.platforms=list:mac,a b' 'remote.platforms=int:3'; do
  out=$(kenv bash "$BIN/event.sh" remote.start remote.kind=gate remote.log=/logs/z.log "$bad" 2>&1); rc=$?
  expect_eq "event: remote.start with $bad is refused (2)" "$rc" 2
done
expect_has "event: the refusal says what remote.platforms is" "$out" 'remote.platforms= is a non-empty list of platform names'
expect_eq "event: nothing appended for the bad lists" "$(lines)" "$n0"
ev remote.start remote.kind=gate remote.log=/logs/z.log remote.platforms=mac,linux
expect_eq "event: a comma-separated remote.platforms is written as a list" "$(since "$n0" remote.start 'e["remote"]["platforms"]')" "['mac', 'linux']"

echo "remote_lost_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
