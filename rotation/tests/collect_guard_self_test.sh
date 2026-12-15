#!/usr/bin/env bash
#
# rotation kernel — the ways `gate --collect` must not record a pass it has no right to. Each case has its own
# events file; the runner is a directory, the collect command a stand-in that copies a log and reads its counts.
#
#   status      a job with a recorded remote.end that is not ok → 12, nothing appended
#   reused log  a job log an earlier remote.start registered (same log and host; single and platform) → 11; the
#               same path on another host is collected
#   lines       the collect command prints two GATE-COLLECT lines → 8
#   twice       two rows of one platform in one run → 11
#   log sha     a log sha of 1 or 6 hex digits → 10; 7 digits that prefix the sha → collected
#   argument    a prefix naming two shas on record, or two commits in git → 2; fewer than 4 hex digits → 2; a
#               prefix that names one: the full sha on stderr and handed to the collect command
#   exit        the adapter records gate.exit; a run whose gate command exited 0–2 → 12; 255 → collected
#   short row   a summary row with a short sha git does not confirm, platform rows of a full sha → 11; a short sha
#               git confirms → collected
#   crash       the run selection crashes → 2, nothing appended, no arbiter line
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

RUNNER="$TMP/runner"; mkdir -p "$RUNNER"/r1/logs "$RUNNER"/r2/logs
printf '%s\n' ROTATION_CONF_KERNEL=1 ROTATION_BATCH_MAX=20 ROTATION_TRIG1_MIN_COMMITS=1 ROTATION_TRIG1_MIN_CLOSED=1 \
  ROTATION_TRIG2_MIN_WALL_SEC=0 ROTATION_TRIG2_MAX_WALL_SEC=99999 ROTATION_TRIG5_SAME_AXIS_MAX=9 ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=9 > "$TMP/rotation.conf"
cat > "$TMP/gate_parse.sh" <<'EOF'
gate_counts() { sed -nE 's#^([0-9]+) pass / ([0-9]+) fail / ([0-9]+) skip$#\1 \2 \3#p' "$1" | tail -1; }
EOF
cat > "$TMP/gate.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in *[!0-9a-f]*|'') exit 2 ;; esac
ev() { bash "$KBIN/event.sh" "$@" >/dev/null; }
. "$GATE_PLAY"
EOF
cat > "$TMP/collect.sh" <<'EOF'
#!/usr/bin/env bash
[ "$#" -eq 4 ] || exit 2
. "$(dirname "$0")/gate_parse.sh"
src=$2; [ "$3" = - ] || src="$RUNNER/$3$2"
cp "$src" "$4" || exit 1
echo "$1" >> "$CALLS"
read -r p f s <<<"$(gate_counts "$4")"
logsha=$(sed -n 's/^gate sha=//p' "$4" | head -1)
[ -z "${EXTRA:-}" ] || echo "$EXTRA"
echo "GATE-COLLECT sha=$logsha pass=$p fail=$f skip=$s"
EOF
chmod +x "$TMP/gate.sh" "$TMP/collect.sh"; mkdir -p "$TMP/stamps"
printf 'export ROTATION_STAMP_DIR=%s/stamps\nexport ROTATION_GATE_CMD=%s/gate.sh\nexport ROTATION_GATE_COLLECT_CMD=%s/collect.sh\n' "$TMP" "$TMP" "$TMP" > "$TMP/project.sh"
CALLS="$TMP/calls"

# fresh <name>: a state directory of its own for one case
fresh() {
  STATE="$TMP/state-$1"; EV="$STATE/events.jsonl"; mkdir -p "$STATE"; : > "$CALLS"
  printf '{"rotationId":"r-1","at":"x","ts":1,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" > "$STATE/rotations.jsonl"
}
kenv() {
  (cd "$M" && env RUNNER="$RUNNER" CALLS="$CALLS" KBIN="$BIN" ROTATION_PROJECT_DIR="$M" ROTATION_CONF="$TMP/rotation.conf" \
    ROTATION_PROJECT_SH="$TMP/project.sh" ROTATION_STATE_DIR="$STATE" "$@")
}
ev() { kenv bash "$BIN/event.sh" "$@" >/dev/null 2>&1; }
play() { printf '%s\n' "$@" > "$TMP/play.sh"; }
gate() { kenv env GATE_PLAY="$TMP/play.sh" bash "$BIN/adapter_run.sh" gate "$@"; }
collect() { kenv bash "$BIN/adapter_run.sh" gate --collect "$@"; }
lines() { [ -f "$EV" ] && grep -c . "$EV" || echo 0; }
runner_log() { printf 'gate sha=%s\n%s\nDONE gate\n' "$3" "$4" > "$RUNNER/$1$2"; }
row() {  # row <kind> <sha> <log> <host or ''> [more fields]
  local k=$1 s=$2 l=$3 h=$4; shift 4
  ev remote.start "remote.kind=$k" "remote.sha=$s" "remote.log=$l" "remote.marker=^DONE gate" ${h:+"remote.host=$h"} "$@"
}
# refused <label> <exit> <pattern> -- <collect args>: the exit, the line, nothing appended
refused() {
  local label=$1 want=$2 pat=$3; shift 4
  local n0 out rc
  n0=$(lines)
  out=$(collect "$@" 2>&1); rc=$?
  expect_eq "$label: exit $want" "$rc" "$want"
  expect_has "$label: the line names it" "$out" "$pat"
  expect_eq "$label: nothing appended" "$(lines)" "$n0"
}

# ── a recorded remote.end that is not ok ────────────────────────────────
fresh status
row gate "$C1" /logs/st.log r1
ev remote.end remote.kind=gate "remote.sha=$C1" remote.log=/logs/st.log remote.host=r1 remote.status=fail
runner_log r1 /logs/st.log "$C1" "9 pass / 0 fail / 0 skip"
refused "status fail" 12 "has a remote.end with status fail" -- "$C1"
fresh status-multi
row gate "$C1" sum.log '' remote.platforms=list:a,b
row gate-a "$C1" /logs/sa.log r1
row gate-b "$C1" /logs/sb.log r2
ev remote.end remote.kind=gate-b "remote.sha=$C1" remote.log=/logs/sb.log remote.host=r2 remote.status=timeout
runner_log r1 /logs/sa.log "$C1" "9 pass / 0 fail / 0 skip"
runner_log r2 /logs/sb.log "$C1" "9 pass / 0 fail / 0 skip"
refused "platform status timeout" 12 "gate-b $C1 has a remote.end with status timeout" -- "$C1"

# ── a log path an earlier run registered ────────────────────────────────
fresh reused
row gate "$C1" /logs/b.log r1
ev remote.lost remote.kind=gate "remote.sha=$C1" remote.log=/logs/b.log remote.host=r1 remote.reason=ssh-255
runner_log r1 /logs/b.log "$C1" "9 pass / 0 fail / 0 skip"
row gate "$C1" /logs/b.log r1
printf 'gate sha=%s\nrunning test 1: FAIL\n' "$C1" >> "$RUNNER/r1/logs/b.log"
refused "reused log, single" 11 "the log /logs/b.log on r1 .* was registered before" -- "$C1"
fresh reused-multi
row gate "$C1" s.log '' remote.platforms=list:a
row gate-a "$C1" /logs/ma.log r1
runner_log r1 /logs/ma.log "$C1" "9 pass / 0 fail / 0 skip"
row gate "$C1" s.log '' remote.platforms=list:a
row gate-a "$C1" /logs/ma.log r1
printf 'gate sha=%s\ntest 1 FAIL\n' "$C1" >> "$RUNNER/r1/logs/ma.log"
refused "reused log, platform" 11 "the log /logs/ma.log on r1 of gate-a" -- "$C1"
fresh other-host
row gate "$C2" /logs/h.log r1
row gate "$C1" /logs/h.log r2
runner_log r2 /logs/h.log "$C1" "4 pass / 0 fail / 0 skip"
out=$(collect "$C1" 2>/dev/null); rc=$?
expect_eq "the same path on another host: collected" "$rc $out" "0 4 pass / 0 fail / 0 skip"

# ── one GATE-COLLECT line ───────────────────────────────────────────────
fresh lines
row gate "$C1" /logs/c.log r1
runner_log r1 /logs/c.log "$C1" "9 pass / 0 fail / 0 skip"
EXTRA="GATE-COLLECT sha=$C1 pass=7 fail=3 skip=0" refused "two GATE-COLLECT lines" 8 "printed 2 GATE-COLLECT lines" -- "$C1"

# ── two rows of one platform ────────────────────────────────────────────
fresh twice
row gate "$C1" sum.log '' remote.platforms=list:a,b
row gate-a "$C1" /logs/a1.log r1
row gate-b "$C1" /logs/b1.log r2
row gate-a "$C1" /logs/a2.log r2
runner_log r1 /logs/a1.log "$C1" "5 pass / 4 fail / 0 skip"
runner_log r2 /logs/b1.log "$C1" "5 pass / 0 fail / 0 skip"
runner_log r2 /logs/a2.log "$C1" "9 pass / 0 fail / 0 skip"
refused "two rows of one platform" 11 "has two rows of gate-a" -- "$C1"

# ── the sha the log records ─────────────────────────────────────────────
for n in 1 6; do
  fresh logsha-$n
  row gate "$C1" /logs/e$n.log r1
  runner_log r1 /logs/e$n.log "${C1:0:$n}" "9 pass / 0 fail / 0 skip"
  refused "a log sha of $n hex digits" 10 "the log records sha ${C1:0:$n}," -- "$C1"
done
fresh logsha-7
row gate "$C1" /logs/e7.log r1
runner_log r1 /logs/e7.log "${C1:0:7}" "9 pass / 0 fail / 0 skip"
out=$(collect "$C1" 2>/dev/null); rc=$?
expect_eq "a log sha of 7 hex digits: collected" "$rc $out" "0 9 pass / 0 fail / 0 skip"

# ── the argument names one sha ──────────────────────────────────────────
X=abcdef1111111111111111111111111111111111; Y=abcdef2222222222222222222222222222222222
fresh ambiguous
row gate "$X" /logs/x.log r1
row gate "$Y" /logs/y.log r1
runner_log r1 /logs/x.log "$X" "1 pass / 3 fail / 0 skip"
runner_log r1 /logs/y.log "$Y" "9 pass / 0 fail / 0 skip"
refused "a prefix of two shas on record" 2 "abcdef names more than one sha on record" -- abcdef
refused "fewer than 4 hex digits" 2 "'abc' is not a sha" -- abc
# two commits git knows by one 4-digit prefix, one of them on record (commit objects off any branch)
tree=$(g rev-parse "HEAD^{tree}"); : > "$TMP/made"
for i in $(seq 1 3000); do
  h=$(echo "x$i" | g commit-tree "$tree" -p HEAD); p=${h:0:4}
  grep -q "^$p" "$TMP/made" && break
  echo "$h" >> "$TMP/made"
done
fresh git-ambiguous
row gate "$h" /logs/ga.log r1
runner_log r1 /logs/ga.log "$h" "9 pass / 0 fail / 0 skip"
refused "a prefix of two commits in git" 2 "$p names more than one commit in git" -- "$p"
fresh prefix
row gate "$C3" /logs/p.log r1
runner_log r1 /logs/p.log "$C3" "2 pass / 0 fail / 0 skip"
n0=$(lines)
out=$(collect "${C3:0:8}" 2>"$TMP/err"); rc=$?
expect_eq "a prefix naming one sha: collected" "$rc $out" "0 2 pass / 0 fail / 0 skip"
expect_has "a prefix naming one sha: the full sha on stderr" "$(cat "$TMP/err")" "^gate --collect: collected $C3$"
expect_eq "a prefix naming one sha: the collect command gets the full sha" "$(cat "$CALLS")" "$C3"

# ── the gate command's exit on record ───────────────────────────────────
for x in 0 1 2; do
  fresh exit-$x
  play 'ev remote.start remote.kind=gate "remote.sha=$1" remote.log=/logs/g$GX.log "remote.marker=^DONE gate" remote.host=r1' \
    'echo "post-check failed" >&2' "exit $x"
  kenv env GX=$x GATE_PLAY="$TMP/play.sh" bash "$BIN/adapter_run.sh" gate "$C4" >/dev/null 2>&1
  expect_eq "exit $x: gate.exit recorded" "$(python3 -c '
import json, sys
print([(e["exit"]["sha"], e["exit"]["rc"]) for e in map(json.loads, open(sys.argv[1])) if e["kind"] == "gate.exit"])' "$EV")" "[('$C4', $x)]"
  runner_log r1 /logs/g$x.log "$C4" "9 pass / 0 fail / 0 skip"
  refused "a run whose gate command exited $x" 12 "exited $x .*it finished" -- "$C4"
done
fresh exit-255
play 'ev remote.start remote.kind=gate "remote.sha=$1" remote.log=/logs/g255.log "remote.marker=^DONE gate" remote.host=r1' 'exit 255'
gate "$C4" >/dev/null 2>&1
runner_log r1 /logs/g255.log "$C4" "9 pass / 0 fail / 0 skip"
out=$(collect "$C4" 2>/dev/null); rc=$?
expect_eq "a run whose gate command exited 255: collected" "$rc $out" "0 9 pass / 0 fail / 0 skip"

# ── a short sha on the summary row ──────────────────────────────────────
fresh short-unconfirmed
row gate abcdef1 sum.log '' remote.platforms=list:a
row gate-a "$X" /logs/ax.log r1
runner_log r1 /logs/ax.log "$X" "9 pass / 0 fail / 0 skip"
refused "a short summary sha git does not confirm" 11 "disagree on the commit: gate .* records sha abcdef1" -- abcdef1
fresh short-confirmed
row gate "${C5:0:9}" sum.log '' remote.platforms=list:a
row gate-a "$C5" /logs/a5.log r1
runner_log r1 /logs/a5.log "$C5" "3 pass / 0 fail / 0 skip"
out=$(collect "${C5:0:9}" 2>/dev/null); rc=$?
expect_eq "a short summary sha git confirms: collected" "$rc $out" "0 3 pass / 0 fail / 0 skip"

# ── a crash of the run selection ────────────────────────────────────────
fresh crash
row gate "$C6" /logs/k.log r1
runner_log r1 /logs/k.log "$C6" "9 pass / 0 fail / 0 skip"
mkdir -p "$TMP/crashbin"
cat > "$TMP/crashbin/python3" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in *gate_collect_run.py) echo "Traceback (most recent call last): boom"; exit 1 ;; esac
exec $(command -v python3) "\$@"
EOF
chmod +x "$TMP/crashbin/python3"
n0=$(lines)
out=$(PATH="$TMP/crashbin:$PATH" collect "$C6" 2>&1); rc=$?
expect_eq "crash: exit 2" "$rc" 2
expect_has "crash: named an internal error" "$out" "internal error in the run selection"
expect_not "crash: no arbiter line" "$out" "^arbiter: "
expect_eq "crash: nothing appended" "$(lines)" "$n0"

echo "collect_guard_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
