#!/usr/bin/env bash
#
# rotation kernel — `adapter_run.sh gate --collect <sha>` by run token. Real gate runs through adapter_run.sh and
# remote_run.sh with ROTATION_GATE_WRAP=1, a runner that is a directory behind a fake ssh, a parse command that
# counts the slice it is handed (tests/fixtures/gate_harness.sh).
#
#   collected   ssh dropped after the job finished: gate.end and remote.end with the run's token, the slice's
#               sha256, the parse command handed the slice alone and no token; a second collect refuses (6);
#               the recover page offers the collect; failures (rc 1 or rc 0 with fail > 0) exit 1; a launcher
#               killed before gate.exit is collected
#   the log     9: first line not its RUN (or another token's), no END, a line after the END, no final newline,
#               two ENDs, another token's marker inside, a malformed marker, CRLF, NUL, empty slice, another kind ·
#               10: RUN sha or line sha of another commit, 0/0/0, rc 3 with no failure
#   the record  12: token-less failing ends that touch the run (kind+sha, /x/./y, rc=1 with no status, timeout),
#               remote.abandon, gate.exit 0/1/2 · 11: two gate.exit or gate.start of the run, a later gate of the
#               sha (token-less row, gate.start, gate.exit with sha HEAD), an event appended during the collect ·
#               0: a later gate of another commit, a token-less failing end of another job · 6: a gate.end of the sha
#   launcher    12: alive (a child holds the liveness lock), another host, the lock file gone
#   contract    13: not wrapped, no gate.start, the multi-platform shape · 4 nothing on record · 3 only the 2.6.8
#               command (never run) · 7 fetch / parse failed · 8 parse output · 14 another collect · a dead holder's
#               lock file does not stop a collect
#   adapter     gate HEAD: gate.start and gate.exit with the 40-hex sha and one token, an inherited token replaced,
#               descriptor 198 locked in the gate command; a flock that does not hold (shim) stops the gate (2);
#               a caller's run= is refused; a nested gate of the same sha: remote.lost per run, collect 11
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/gate_harness.sh"

# edit <file> <python expression over the bytes b>: rewrite a runner file
edit() { python3 -c 'import sys; f = sys.argv[1]; b = open(f, "rb").read(); open(f, "wb").write(eval(sys.argv[2]))' "$1" "$2"; }
# lost <sha> [<counts> [<rc>]]: a gate whose job finished on the runner and whose launcher then lost the ssh (255)
lost() { play "job g $(printf %q "$(suite "$1" "${2:-9 pass / 0 fail / 1 skip}" "${3:-0}")")" 'exit 255'; gate "$1" >/dev/null 2>&1; }

# ── collected ───────────────────────────────────────────────────────────
S=$(newc)
play "job g $(printf %q "$(suite "$S" '9 pass / 0 fail / 1 skip')")" 'exit 255'
n0=$(lines)
out=$(gate "$S" 2>&1); rc=$?
T=$(token)
expect_eq "drop: the adapter passes 255 through" "$rc" 255
expect_eq "drop: gate.start, the job row, gate.exit and remote.lost carry one token" \
  "$(python3 -c '
import json, sys
print(sorted({(e["kind"], e.get("run") == sys.argv[2]) for e in map(json.loads, list(open(sys.argv[1]))[int(sys.argv[3]):]) if e["kind"].split(".")[0] in ("gate", "remote")}))' "$EV" "$T" "$n0")" \
  "[('gate.exit', True), ('gate.start', True), ('remote.lost', True), ('remote.start', True)]"
expect_eq "drop: the row is wrapped, its own file named by the token" "$(since "$n0" remote.start '(e["remote"]["wrapped"], e["remote"]["runLog"])')" \
  "(True, '$RUNNER/g.log.rotation-$T-gate')"
expect_eq "drop: gate.exit records the full sha and 255" "$(since "$n0" gate.exit '(e["exit"]["sha"], e["exit"]["rc"])')" "('$S', 255)"
out=$(PATH_PREFIX= kenv bash "$BIN/recover.sh" --no-probe 2>&1)
expect_has "recover: the lost wrapped job offers gate --collect" "$(printf '%s\n' "$out" | grep -A3 "kind=gate sha=$S")" "collect: bash $BIN/adapter_run.sh gate --collect $S"
n0=$(lines); : > "$PARSE_CALLS"
out=$(collect "${S:0:12}" 2>&1); rc=$?
expect_eq "collected: exit 0" "$rc" 0
expect_has "collected: the counts" "$out" "^9 pass / 0 fail / 1 skip$"
expect_has "collected: the stderr line names the run" "$out" "^gate --collect: collected $S run=$T$"
expect_eq "collected: gate.end with the token" "$(since "$n0" gate.end '(e["run"], e["gate"]["sha"], e["gate"]["pass"], e["gate"]["fail"], e["gate"]["skip"], e["gate"]["via"], e["collect"]["run"])')" \
  "('$T', '$S', 9, 0, 1, 'collect', '$T')"
expect_eq "collected: both artifact digests match the saved bytes" \
  "$(python3 - "$EV" "$T" <<'PYTHON'
from hashlib import sha256
import json
from pathlib import Path
import sys
events = [json.loads(line) for line in Path(sys.argv[1]).read_bytes().splitlines()]
event, = [e for e in events if e.get('kind') == 'gate.end' and e.get('run') == sys.argv[2]]
job, = event['collect']['jobs']
print([sha256(Path(job[path]).read_bytes()).hexdigest() == job[key]
       for path, key in [('copy', 'sha256'), ('slice', 'sliceSha256')]])
PYTHON
)" '[True, True]'
expect_eq "collected: remote.end ok rc 0 with the token" "$(since "$n0" remote.end '(e["run"], e["remote"]["status"], e["remote"]["rc"], e["remote"]["via"])')" "('$T', 'ok', 0, 'collect')"
expect_eq "collected: gate.end is the last line" "$(tail -1 "$EV" | python3 -c 'import json,sys; print(json.load(sys.stdin)["kind"])')" gate.end
expect_has "collected: the parse command got the sha, a slice file and no token" "$(head -1 "$PARSE_CALLS")" "^args $S slice.log run= platform=$"
expect_not "collected: the slice holds no marker line" "$(cat "$PARSE_CALLS")" "ROTATION-(RUN|END)"
expect_has "collected: the slice holds the job's output" "$(cat "$PARSE_CALLS")" "\| 9 pass / 0 fail / 1 skip"
expect_not "recover: the collected job is no longer open" "$(kenv bash "$BIN/recover.sh" --no-probe 2>&1)" "^  kind=gate sha=$S "
refused "collected twice" 6 "$S" "already has gate.end"

S=$(newc); lost "$S" '5 pass / 2 fail / 0 skip' 1
n0=$(lines); out=$(collect "$S" 2>/dev/null); rc=$?
expect_eq "rc 1 with 2 fail: exit 1" "$rc $out" "1 5 pass / 2 fail / 0 skip"
expect_eq "rc 1 with 2 fail: remote.end fail rc 1" "$(since "$n0" remote.end '(e["remote"]["status"], e["remote"]["rc"])')" "('fail', 1)"
S=$(newc); lost "$S" '5 pass / 2 fail / 0 skip' 0
n0=$(lines); out=$(collect "$S" 2>/dev/null); rc=$?
expect_eq "rc 0 with 2 fail: exit 1, remote.end fail" "$rc $(since "$n0" remote.end 'e["remote"]["status"]')" "1 fail"

# the launcher killed before gate.exit: no gate.exit, no remote.lost, the lock free once its tree is gone
S=$(newc)
play "job g $(printf %q "$(suite "$S" '4 pass / 0 fail / 0 skip')")" \
  "kill -9 \$(python3 -c 'import json,sys; print([json.loads(l) for l in open(sys.argv[1]) if json.loads(l)[\"kind\"] == \"gate.start\"][-1][\"start\"][\"pid\"])' $EV)" 'exit 0'
n0=$(lines); gate "$S" >/dev/null 2>&1
expect_eq "launcher killed: no gate.exit" "$(count "$n0" gate.exit)" 0
out=$(collect "$S" 2>/dev/null); rc=$?
expect_eq "launcher killed: collected" "$rc $out" "0 4 pass / 0 fail / 0 skip"

# ── the log proves the run (9, 10) ──────────────────────────────────────
logcase() {  # logcase <name> <code> <python expression over b> [counts] [rc]
  local S; S=$(newc); lost "$S" "${4:-3 pass / 0 fail / 0 skip}" "${5:-0}"
  [ -z "$3" ] || edit "$(runlog g)" "$3"
  refused "$1" "$2" "$S"
}
logcase "first line not a RUN" 9 'b"x\n" + b'
logcase "first line a RUN of another token" 9 'b"ROTATION-RUN " + b"f" * 32 + b.split(b"\n", 1)[0][45:] + b"\n" + b.split(b"\n", 1)[1]'
logcase "no END line" 9 'b[:b.rstrip(b"\n").rfind(b"\n") + 1]'
logcase "a line after the END" 9 'b + b"late output\n"'
logcase "no final newline" 9 'b[:-1]'
logcase "two END lines" 9 'b + b.rstrip(b"\n").rsplit(b"\n", 1)[1] + b"\n"'
logcase "a RUN line of another token inside" 9 'b.replace(b"DONE\n", b"DONE\nROTATION-RUN " + b"e" * 32 + b" kind=gate sha=" + b"0" * 40 + b"\n")'
logcase "a malformed marker inside" 9 'b.replace(b"DONE\n", b"DONE\nROTATION-ENDx\n")'
logcase "a CRLF log" 9 'b.replace(b"\n", b"\r\n")'
logcase "a NUL byte" 9 'b.replace(b"DONE", b"DO\0NE")'
logcase "a RUN line of another kind" 9 'b.replace(b" kind=gate ", b" kind=gate-x ", 1)'
logcase "the RUN sha of another commit" 10 "b.split(b\"\\n\", 1)[0][:-40] + b\"$C1\\n\" + b.split(b\"\\n\", 1)[1]"
logcase "0 pass / 0 fail / 0 skip" 10 '' '0 pass / 0 fail / 0 skip'
logcase "rc 3 with no failure" 10 '' '3 pass / 0 fail / 0 skip' 3
S=$(newc); play "job g 'true'" 'exit 255'; gate "$S" >/dev/null 2>&1
refused "empty slice" 9 "$S" "nothing between"
S=$(newc); play "job g $(printf %q "$(suite "$C1" '3 pass / 0 fail / 0 skip')")" 'exit 255'; gate "$S" >/dev/null 2>&1
refused "the line's sha of another commit" 10 "$S" "reports sha $C1"

# ── the record (6, 11, 12, 0) ───────────────────────────────────────────
S=$(newc); lost "$S"; ev remote.end remote.kind=gate "remote.sha=$S" remote.status=fail
refused "token-less failing end by kind+sha" 12 "$S" "status 'fail'"
S=$(newc); lost "$S"; ev remote.end "remote.log=$RUNNER/./g.log" remote.status=fail
refused "token-less failing end by /x/./y" 12 "$S"
S=$(newc); lost "$S"; ev remote.end "remote.log=$RUNNER/g.log" remote.rc=int:1
refused "token-less end rc=1 with no status" 12 "$S"
S=$(newc); lost "$S"; ev remote.end "remote.log=$RUNNER/g.log" remote.status=ok remote.rc=int:124
refused "token-less end that is a timeout" 12 "$S"
S=$(newc); lost "$S"; ev remote.abandon "remote.log=$RUNNER/g.log" remote.reason=gone
refused "remote.abandon of the job" 12 "$S" "remote.abandon"
S=$(newc); lost "$S"; ev remote.start remote.kind=bench "remote.sha=$S" remote.log=/b/bench.log; ev remote.end remote.log=/b/bench.log remote.status=fail
out=$(collect "$S" 2>/dev/null); expect_eq "a token-less failing end of another job does not touch the run" "$?" 0
for x in 0 1 2; do
  S=$(newc); play "job g $(printf %q "$(suite "$S" '3 pass / 0 fail / 0 skip')")" "exit $x"; gate "$S" >/dev/null 2>&1
  refused "gate.exit $x" 12 "$S" "exited $x"
done
S=$(newc); lost "$S"; T=$(token); RUN=$T ev gate.exit "exit.sha=$S" exit.rc=int:3
refused "two gate.exit of the run" 11 "$S" "more than one gate.exit"
S=$(newc); lost "$S"; T=$(token); RUN=$T ev gate.start "start.sha=$S" start.pid=int:1 start.pidStart=x start.host=x
refused "two gate.start of the run" 11 "$S" "more than one gate.start"
S=$(newc); lost "$S"; ev remote.start remote.kind=gate "remote.sha=$S" remote.log=/x/later.log
refused "a later token-less gate row of the sha" 11 "$S" "another gate of $S"
S=$(newc); lost "$S"; ev gate.start "start.sha=$S" start.pid=int:1 start.pidStart=x start.host=x
refused "a later token-less gate.start of the sha (it is the one selected, and has no token)" 13 "$S" "no valid run token"
S=$(newc); lost "$S"; ev gate.exit exit.sha=HEAD exit.rc=int:3
refused "a later gate.exit with sha HEAD" 11 "$S"
S=$(newc); lost "$S"; O=$(newc); lost "$O"
out=$(collect "$S" 2>/dev/null); expect_eq "a later gate of another commit: collected" "$?" 0
S=$(newc)
play "job g $(printf %q "$(suite "$S" '1 pass / 2 fail / 0 skip')")" \
  "ev gate.end gate.sha=\$ROTATION_GATE_SHA gate.pass=int:1 gate.fail=int:2 gate.skip=int:0" 'exit 1'
gate "$S" >/dev/null 2>&1; lost "$S"
refused "a gate.end of an earlier run of the sha" 6 "$S"
# an event appended between the snapshot and the append (the fetch command writes one)
cat > "$TMP/fetch_hook.sh" <<'EOF'
bash "$KBIN/event.sh" harness.note note.text=x >/dev/null 2>&1
sh -c "cat $2" > "$3"
EOF
S=$(newc); lost "$S"; project_sh "export ROTATION_GATE_COLLECT_FETCH_CMD=$TMP/fetch_hook.sh"
d0=$(lines); out=$(collect "$S" 2>&1); rc=$?
expect_eq "the record changed during the collect: refused (11)" "$rc" 11
expect_eq "the record changed during the collect: only the hook's line was added" "$(lines)" "$((d0 + 1))"
project_sh

# ── the launcher (12) ───────────────────────────────────────────────────
S=$(newc)
play "job g $(printf %q "$(suite "$S" '3 pass / 0 fail / 0 skip')")" "sleep 60 >/dev/null 2>&1 & echo \$! > $TMP/child.pid" 'exit 255'
gate "$S" >/dev/null 2>&1; CHILD=$(cat "$TMP/child.pid"); PIDS+=("$CHILD")
refused "a child of the launcher still holds the liveness lock" 12 "$S" "still running"
kill "$CHILD"
for _ in 1 2 3 4 5; do
  python3 "$BIN/gate_live.py" probe "$STATE/gate-run/$(token).live" || break
  sleep 1
done
PIDS=()
mkdir -p "$TMP/otherhost"; printf '#!/bin/sh\necho elsewhere\n' > "$TMP/otherhost/hostname"; chmod +x "$TMP/otherhost/hostname"
d0=$(digest); out=$(PATH_PREFIX="$TMP/otherhost" collect "$S" 2>&1); rc=$?
expect_eq "another host: refused (12)" "$rc" 12
expect_has "another host: named" "$out" "ran on .*collect on that machine"
expect_eq "another host: nothing appended" "$(digest)" "$d0"
out=$(collect "$S" 2>/dev/null); expect_eq "the child gone: collected" "$?" 0
S=$(newc); lost "$S"; L=$(token); rm -f "${STATE:?}/gate-run/${L:?}.live"
refused "the liveness lock file is gone" 12 "$S" "is missing"

# ── the contract (3, 4, 7, 8, 13, 14) ───────────────────────────────────
sed -i.bak 's/^ROTATION_GATE_WRAP=1$/ROTATION_GATE_WRAP=0/' "$TMP/rotation.conf"
S=$(newc); lost "$S"
refused "a job not wrapped" 13 "$S" "not started through the kernel wrapper"
mv "$TMP/rotation.conf.bak" "$TMP/rotation.conf"
S=$(newc); ev remote.start remote.kind=gate "remote.sha=$S" remote.log=/x/old.log remote.host=r1 "remote.marker=^DONE"
refused "a run with no gate.start (the old form)" 13 "$S" "no gate.start"
refused "nothing on record" 4 "$(newc)"
S=$(newc)
play 'ev remote.start remote.kind=gate "remote.sha=$ROTATION_GATE_SHA" remote.log=sum.log remote.platforms=list:mac' \
  "job mac $(printf %q "$(suite "$S" '3 pass / 0 fail / 0 skip')") " 'exit 255'
sed -i.bak 's/remote.kind=gate "remote.sha/remote.kind=gate-mac "remote.sha/' "$TMP/gate.sh"
gate "$S" >/dev/null 2>&1; mv "$TMP/gate.sh.bak" "$TMP/gate.sh"
refused "the multi-platform shape" 13 "$S" "multi-platform collect is not in this version"
S=$(newc); lost "$S"
printf '#!/bin/sh\necho ran > %s/old.ran\necho "GATE-COLLECT sha=%s pass=1 fail=0 skip=0"\n' "$TMP" "$S" > "$TMP/old_collect.sh"
printf 'export ROTATION_STAMP_DIR=%s/stamps\nexport ROTATION_GATE_CMD=%s/gate.sh\nexport ROTATION_GATE_COLLECT_CMD=%s/old_collect.sh\n' "$TMP" "$TMP" "$TMP" > "$TMP/project.sh"
refused "only the 2.6.8 command registered" 3 "$S" "ROTATION_GATE_COLLECT_CMD is the 2.6.8 contract .*register ROTATION_GATE_COLLECT_PARSE_CMD"
expect_eq "the 2.6.8 command was not run" "$([ -e "$TMP/old.ran" ] && echo ran || echo no)" no
printf '#!/bin/sh\nexit 1\n' > "$TMP/fetch_fail.sh"; printf '#!/bin/sh\nexit 0\n' > "$TMP/fetch_none.sh"
project_sh "export ROTATION_GATE_COLLECT_FETCH_CMD=$TMP/fetch_fail.sh"; refused "the fetch command exits 1" 7 "$S"
project_sh "export ROTATION_GATE_COLLECT_FETCH_CMD=$TMP/fetch_none.sh"; refused "the fetch command leaves no file" 7 "$S"
project_sh
d0=$(digest); out=$(PARSE_RC=1 collect "$S" 2>&1); expect_eq "the parse command exits 1: refused (7)" "$?:$(digest)" "7:$d0"
out=$(PARSE_EXTRA="GATE-COLLECT sha=$S pass=1 fail=0 skip=0" collect "$S" 2>&1); expect_eq "two GATE-COLLECT lines: refused (8)" "$?:$(digest)" "8:$d0"
out=$(PARSE_EXTRA="reading the slice" collect "$S" 2>&1); expect_eq "an extra line: refused (8)" "$?:$(digest)" "8:$d0"
python3 -c 'import fcntl,os,sys,time; fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT); fcntl.flock(fd,fcntl.LOCK_EX); os.write(fd,b"4242 holder"); open(sys.argv[2],"w").close(); time.sleep(60)' \
  "$STATE/gate-collect.lock" "$TMP/lock.ready" &
HOLDER=$!; PIDS+=("$HOLDER")
for _ in 1 2 3 4 5; do
  [ ! -e "$TMP/lock.ready" ] || break
  sleep 1
done
refused "another collect of the lane is running" 14 "$S" "4242 holder"
kill "$HOLDER"; wait "$HOLDER" 2>/dev/null
PIDS=()
out=$(collect "$S" 2>/dev/null); expect_eq "a lock file left by a dead holder: collected" "$?" 0

# ── the adapter ─────────────────────────────────────────────────────────
S=$(newc); g checkout -q "$S"
play "python3 \$KBIN/gate_live.py probe $STATE/gate-run/\$ROTATION_GATE_RUN.live 198>&-; echo probe=\$? run=\$ROTATION_GATE_RUN" 'exit 3'
n0=$(lines); out=$(kenv env ROTATION_GATE_RUN=00000000000000000000000000000000 GATE_PLAY="$TMP/play.sh" bash "$BIN/adapter_run.sh" gate HEAD 2>&1)
T=$(token); g checkout -q develop
expect_eq "gate HEAD: gate.start and gate.exit with the full sha and one token" \
  "$(since "$n0" gate.start '(e["start"]["sha"], e["run"])') $(since "$n0" gate.exit '(e["exit"]["sha"], e["run"])')" "('$S', '$T') ('$S', '$T')"
expect_has "gate HEAD: the inherited token was replaced" "$out" "run=$T"
expect_not "gate HEAD: … not the inherited one" "$T" "^0+$"
expect_has "gate HEAD: the gate command holds descriptor 198 locked" "$out" "probe=0 "
REALPY=$(command -v python3)
mkdir -p "$TMP/shim"
printf '#!/bin/sh\ncase "$1" in */gate_live.py) [ "$2" = take ] && exit 0 ;; esac\nexec %s "$@"\n' "$REALPY" > "$TMP/shim/python3"; chmod +x "$TMP/shim/python3"
play "echo the gate ran > $TMP/shim.ran" 'exit 0'
out=$(PATH_PREFIX="$TMP/shim" gate "$(newc)" 2>&1); rc=$?
expect_eq "a liveness lock that does not hold: the gate stops (2)" "$rc" 2
expect_has "… saying so" "$out" "does not read as held from another process"
expect_eq "… and the gate command did not run" "$([ -e "$TMP/shim.ran" ] && echo ran || echo no)" no
out=$(kenv bash -c '. "$1/lib.sh"; autorun_record_event gate.exit run=x' x "$BIN" 2>&1); rc=$?
expect_eq "autorun_record_event refuses a caller's run= (2)" "$rc" 2
out=$(kenv bash "$BIN/event.sh" remote.start remote.kind=gate remote.log=/x run=x 2>&1); rc=$?
expect_eq "event.sh refuses run= (2)" "$rc" 2
# a gate nested in a gate of the same sha: two runs interleaved, each with its own remote.lost; neither collectable
S=$(newc)
printf '%s\n' "job inner $(printf %q "$(suite "$S" '2 pass / 0 fail / 0 skip')")" 'exit 255' > "$TMP/inner.sh"
play "job outer $(printf %q "$(suite "$S" '2 pass / 0 fail / 0 skip')")" \
  "GATE_PLAY=$TMP/inner.sh bash \$KBIN/adapter_run.sh gate \$ROTATION_GATE_SHA >/dev/null 2>&1" 'exit 255'
n0=$(lines); gate "$S" >/dev/null 2>&1
expect_eq "nested: each run's remote.lost is its own row" "$(since "$n0" remote.lost '(e["run"], e["remote"]["log"].rsplit("/", 1)[1])' | sort | tr '\n' ' ')" \
  "$(since "$n0" remote.start '(e["run"], e["remote"]["log"].rsplit("/", 1)[1])' | sort | tr '\n' ' ')"
refused "nested: collect" 11 "$S"

echo "gate_collect_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
