# shellcheck shell=bash
# The gate collect self-tests' world, sourced by them: a throwaway repository, a state directory, a runner that is a
# directory of this machine reached through a fake ssh (`<shell> -c <text>`, the shell $SSH_SHELL, sh by default),
# a project gate command that plays a scene, and a parse command that counts a slice.
#
#   gate <sha>         adapter_run.sh gate <sha>, the gate command sourcing $TMP/play.sh (set with `play`)
#   collect <sha>      adapter_run.sh gate --collect <sha>
#   job <name> <text>  in a scene: remote_run.sh r1 <text> remote.kind=gate remote.sha=$ROTATION_GATE_SHA
#                      remote.log=$RUNNER/<name>.log remote.marker=^DONE
#   runlog <name>      the file the wrapper wrote for the job <name> of the last run
#   token              the token of the last gate.start
#   ev                 event.sh in the test's environment (with ROTATION_GATE_RUN when the caller sets RUN=<token>)
#   lines / bytes      the events log's line count and its sha256 (a refusal appends nothing)

set -u
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1" "no /$3/ in: $2"; fi; }
expect_not() { if printf '%s\n' "$2" | grep -qE -- "$3"; then bad "$1" "/$3/ found in: $2"; else ok "$1"; fi; }

TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'cleanup_pids; rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$(dirname "${BASH_SOURCE[0]}")/worker_backend.sh"; worker_backend subagent
PIDS=()
cleanup_pids() { local p; for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null; done; return 0; }

M="$TMP/proj"; mkdir -p "$M"
g() { git -C "$M" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
echo 0 > "$M/a.txt"; g add -A; g commit -q -m "feat: zero"; C0=$(g rev-parse HEAD)
for i in 1 2 3 4 5 6 7 8 9; do echo "$i" > "$M/a.txt"; g commit -q -am "feat: $i"; eval "C$i=\$(g rev-parse HEAD)"; done
# one commit per case from here on: newc prints a fresh full sha
newc() { local n; n=$(( $(cat "$TMP/nc" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$TMP/nc"; echo "n$n" > "$M/a.txt"; g commit -q -am "feat: n$n"; g rev-parse HEAD; }

STATE="$TMP/state"; EV="$STATE/events.jsonl"; mkdir -p "$STATE"
printf '{"rotationId":"r-1","at":"x","ts":1,"project":"proj","trigger":"self","prevHead":"%s"}\n' "$C0" > "$STATE/rotations.jsonl"
RUNNER="$TMP/runner"; mkdir -p "$RUNNER"
printf '%s\n' ROTATION_CONF_KERNEL=1 ROTATION_BATCH_MAX=20 ROTATION_TRIG1_MIN_COMMITS=1 ROTATION_TRIG1_MIN_CLOSED=1 \
  ROTATION_TRIG2_MIN_WALL_SEC=0 ROTATION_TRIG2_MAX_WALL_SEC=99999 ROTATION_TRIG5_SAME_AXIS_MAX=9 \
  ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=9 ROTATION_GATE_WRAP=1 > "$TMP/rotation.conf"

mkdir -p "$TMP/fakebin"
# the fake ssh: options dropped, then <host> <text>; the text runs here under $SSH_SHELL. It notes whether it got
# descriptor 198 (the liveness lock) and the text it was sent
cat > "$TMP/fakebin/ssh" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
  case "$1" in -n) shift ;; -o) shift 2 ;; *) break ;; esac
done
if [ -e /dev/fd/198 ]; then echo "fd198 $1" >> "$SSH_NOTE"; fi
printf '%s\n' "$2" > "$SSH_NOTE.text"
exec ${SSH_SHELL:-sh} -c "$2"
EOF
chmod +x "$TMP/fakebin/ssh"
SSH_NOTE="$TMP/ssh.note"; : > "$SSH_NOTE"

# the gate command: plays the scene; `job` starts a runner job through the kernel's remote_run.sh
cat > "$TMP/gate.sh" <<'EOF'
#!/usr/bin/env bash
ev() { bash "$KBIN/event.sh" "$@" >/dev/null; }
job() { local n=$1 t=$2; shift 2; bash "$KBIN/remote_run.sh" "${HOST:-r1}" "$t" remote.kind=gate "remote.sha=$ROTATION_GATE_SHA" "remote.log=$RUNNER/$n.log" "remote.marker=^DONE" "$@"; }
. "$GATE_PLAY"
EOF
# the parse command: the counts line and the `gate sha=` line of the slice it is handed; its call noted
cat > "$TMP/parse.sh" <<'EOF'
#!/usr/bin/env bash
[ "$#" -eq 2 ] || exit 2
dir=$(dirname "$2")
[ "$(find "$dir" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq 1 ] || exit 2
{ echo "args $1 $(basename "$2") run=${ROTATION_GATE_RUN:-} platform=${ROTATION_GATE_PLATFORM-unset}"; sed 's/^/  | /' "$2"; } >> "$PARSE_CALLS"
read -r p f s <<<"$(sed -nE 's#^([0-9]+) pass / ([0-9]+) fail / ([0-9]+) skip$#\1 \2 \3#p' "$2" | tail -1)"
logsha=$(sed -n 's/^gate sha=//p' "$2" | head -1)
[ -z "${PARSE_EXTRA:-}" ] || echo "$PARSE_EXTRA"
echo "GATE-COLLECT sha=${logsha:-$1} pass=${p:-0} fail=${f:-0} skip=${s:-0}"
exit "${PARSE_RC:-0}"
EOF
chmod +x "$TMP/gate.sh" "$TMP/parse.sh"
PARSE_CALLS="$TMP/parse.calls"; : > "$PARSE_CALLS"
mkdir -p "$TMP/stamps"
project_sh() {  # project_sh [extra export lines]: the project.sh with the gate and the parse command
  { printf 'export ROTATION_STAMP_DIR=%s/stamps\nexport ROTATION_GATE_CMD=%s/gate.sh\nexport ROTATION_GATE_COLLECT_PARSE_CMD=%s/parse.sh\n' "$TMP" "$TMP" "$TMP"
    printf '%s\n' "$@"; } > "$TMP/project.sh"
}
project_sh

kenv() {
  (cd "$M" && env PATH="${PATH_PREFIX:+$PATH_PREFIX:}$TMP/fakebin:$PATH" RUNNER="$RUNNER" KBIN="$BIN" SSH_NOTE="$SSH_NOTE" \
    PARSE_CALLS="$PARSE_CALLS" ROTATION_PROJECT_DIR="$M" ROTATION_CONF="$TMP/rotation.conf" \
    ROTATION_PROJECT_SH="$TMP/project.sh" ROTATION_STATE_DIR="$STATE" "$@")
}
ev() { kenv env ${RUN:+ROTATION_GATE_RUN=$RUN} bash "$BIN/event.sh" "$@" >/dev/null 2>&1; }
play() { printf '%s\n' "$@" > "$TMP/play.sh"; }
gate() { kenv env GATE_PLAY="$TMP/play.sh" bash "$BIN/adapter_run.sh" gate "$@"; }
collect() { kenv bash "$BIN/adapter_run.sh" gate --collect "$@"; }
lines() { if [ -f "$EV" ]; then wc -l < "$EV" | tr -d ' '; else echo 0; fi; }
digest() { [ -f "$EV" ] && shasum -a 256 "$EV" | awk '{print $1}' || echo none; }
token() { python3 -c '
import json, sys
t = ""
for l in open(sys.argv[1]):
    e = json.loads(l)
    if e.get("kind") == "gate.start":
        t = e.get("run") or ""
print(t)' "$EV"; }
runlog() { echo "$RUNNER/$1.log.rotation-$(token)-${2:-gate}"; }
# the events appended since line <n>, one python expression over each event of <kind> (e), one line each
since() { python3 -c '
import json, sys
n, kind, expr = int(sys.argv[2]), sys.argv[3], sys.argv[4]
for i, l in enumerate(open(sys.argv[1]), 1):
    e = json.loads(l)
    if i > n and e.get("kind") == kind:
        print(eval(expr, {"e": e}))' "$EV" "$1" "$2" "$3"; }
count() { since "$1" "$2" 1 | grep -c . ; }
# refused <name> <code> <sha> [pattern]: the collect exits <code>, says so on stderr, and the events log is unchanged
refused() {
  local name=$1 code=$2 sha=$3 pat=${4:-} d0 out rc
  d0=$(digest)
  out=$(collect "$sha" 2>&1); rc=$?
  expect_eq "$name: refused ($code)" "$rc" "$code"
  [ -z "$pat" ] || expect_has "$name: the refusal says why" "$out" "$pat"
  expect_eq "$name: nothing appended" "$(digest)" "$d0"
}
# a job whose suite prints the sha line, a counts line and exits <rc>
suite() { echo "echo gate sha=$1; echo '$2'; echo DONE; exit ${3:-0}"; }
