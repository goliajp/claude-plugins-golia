#!/usr/bin/env bash
#
# rotation kernel — write the gate.end a gate never got: the job ended on its runner after the local session that
# held its ssh had died, so nothing read its counts. `adapter_run.sh gate --collect <sha>` runs this.
#
# The job is the latest remote.start with remote.kind=gate whose remote.sha matches <sha> (full or prefix, either
# way). The project's ROTATION_GATE_COLLECT_CMD copies that job's log here and reads the counts with the same parse
# function its gate command uses; the kernel never reads counts out of a log. Called as
#   <cmd> <sha> <remote log> <host or -> <local copy path>
# it copies the log to <local copy path> and prints one line
#   GATE-COLLECT sha=<the sha the log records> pass=<n> fail=<n> skip=<n>
# with exit 0; any other exit means it could not.
#
# The kernel writes only when the registered end marker (remote.marker, grep -E) is in the local copy, the line's
# sha matches the registered one, and no gate.end of that sha exists yet. It then appends
#   gate.end    gate{sha,pass,fail,skip,log,host,via:"collect"} and collect{copy,sha256,remoteStart}: the local
#               copy, its sha256 as the kernel computed it, the id (else the time) of the remote.start collected
#   remote.end  remote{kind:gate,sha,log,host,status ok|fail by the fail count,via:"collect"}
# and prints `N pass / F fail / S skip`. The copy stays under <state>/gate-collect/ as the evidence.
#
# usage: gate_collect.sh <sha>
#
# exit: 0 collected, F = 0 · 1 collected, F > 0 · 2 usage · 3 ROTATION_GATE_COLLECT_CMD not registered or not a
#       file · 4 no remote.start of a gate for <sha> · 5 that remote.start has no remote.marker · 6 a gate.end for
#       that sha already exists · 7 the collect command exited non-zero · 8 it printed no well-formed GATE-COLLECT
#       line · 9 the local copy is missing or lacks the end marker · 10 the log records another sha
#       Nothing is appended on any exit but 0 and 1.

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: adapter_run.sh gate --collect <sha>" >&2; exit 2; }
SHA=$1
refuse() { echo "gate --collect: $2" >&2; exit "$1"; }

CMD=${ROTATION_GATE_COLLECT_CMD:-}
[ -n "$CMD" ] || refuse 3 "ROTATION_GATE_COLLECT_CMD is not registered in project.sh: the kernel has no parser for this project's gate log (docs/configuration.md, the gate collect command)"
[ -f "$CMD" ] || refuse 3 "ROTATION_GATE_COLLECT_CMD=$CMD is not a file"

# the job on record: tab-separated sha, log, marker, host, the remote.start's id; or the refusal (exit 4 / 5 / 6)
job=$(python3 - "$EVENTS_LOG" "$SHA" <<'PY'
import json, sys
path, want = sys.argv[1], sys.argv[2]
same = lambda a, b: bool(a and b) and (a.startswith(b) or b.startswith(a))  # noqa: E731
events = []
try:
    with open(path, encoding='utf-8', errors='replace') as f:
        for line in f:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if isinstance(e, dict):
                events.append(e)
except OSError:
    pass
starts = [e for e in events if e.get('kind') == 'remote.start' and isinstance(e.get('remote'), dict)
          and e['remote'].get('kind') == 'gate' and same(str(e['remote'].get('sha') or ''), want)]
if not starts:
    print(f"no remote.start with remote.kind=gate and remote.sha matching {want} in {path}: nothing on record to collect")
    raise SystemExit(4)
start = starts[-1]
r = start['remote']
sha = str(r.get('sha'))
if not r.get('marker'):
    print(f"the remote.start of {sha} ({start.get('at')}, log {r.get('log')}) has no remote.marker: the kernel cannot tell whether the gate ended")
    raise SystemExit(5)
for e in events:
    g = e.get('gate')
    if e.get('kind') == 'gate.end' and isinstance(g, dict) and same(str(g.get('sha') or ''), sha):
        print(f"{sha} already has gate.end ({e.get('at')}, {g.get('pass')} pass / {g.get('fail')} fail / {g.get('skip')} skip)")
        raise SystemExit(6)
print('\t'.join([sha, str(r.get('log')), str(r['marker']), str(r.get('host') or '-'), str(start.get('id') or start.get('at'))]))
PY
)
rc=$?
[ "$rc" -eq 0 ] || refuse "$rc" "$job"
IFS=$'\t' read -r REG_SHA LOG MARKER HOST START_ID <<<"$job"

mkdir -p "$STATE_DIR/gate-collect"
COPY="$STATE_DIR/gate-collect/gate-$REG_SHA-$(date +%s).log"
OUT=$(bash "$CMD" "$REG_SHA" "$LOG" "$HOST" "$COPY")
rc=$?
[ "$rc" -eq 0 ] || refuse 7 "ROTATION_GATE_COLLECT_CMD exited $rc for $REG_SHA ($LOG on $HOST): it could not collect"
LINE=$(printf '%s\n' "$OUT" | grep -E '^GATE-COLLECT ' | tail -1)
if ! printf '%s\n' "$LINE" | grep -qE '^GATE-COLLECT sha=[0-9a-f]+ pass=[0-9]+ fail=[0-9]+ skip=[0-9]+$'; then
  refuse 8 "ROTATION_GATE_COLLECT_CMD printed no line 'GATE-COLLECT sha=<sha> pass=<n> fail=<n> skip=<n>' (got: '${LINE:-nothing}')"
fi
field() { printf '%s\n' "$LINE" | sed -E "s/.* $1=([0-9a-f]+).*/\\1/"; }
LOG_SHA=$(field sha); PASS=$(field pass); FAIL=$(field fail); SKIP=$(field skip)

[ -f "$COPY" ] || refuse 9 "the collect command exited 0 but left no local copy at $COPY"
grep -qE -- "$MARKER" "$COPY" || refuse 9 "the end marker /$MARKER/ is not in the local copy $COPY of $LOG: the gate did not finish, or the log is not that job's"
case "$LOG_SHA" in
  "$REG_SHA"*) ;;
  *) case "$REG_SHA" in "$LOG_SHA"*) ;; *) refuse 10 "the log records sha $LOG_SHA, the remote.start registered $REG_SHA" ;; esac ;;
esac

SUM=$(shasum -a 256 "$COPY" | awk '{print $1}')
STATUS=ok
[ "$FAIL" -eq 0 ] || STATUS=fail
{ read -r GATE; read -r COLLECT; } <<<"$(python3 -c '
import json, sys
sha, p, f, s, log, host, copy, digest, start = sys.argv[1:]
host = None if host == "-" else host
print(json.dumps({"sha": sha, "pass": int(p), "fail": int(f), "skip": int(s), "log": log, "host": host, "via": "collect"}))
print(json.dumps({"copy": copy, "sha256": digest, "remoteStart": start}))' \
  "$REG_SHA" "$PASS" "$FAIL" "$SKIP" "$LOG" "$HOST" "$COPY" "$SUM" "$START_ID")"
host_kv=()
[ "$HOST" = - ] || host_kv=("remote.host=$HOST")
bash "$SCRIPT_DIR/event.sh" gate.end "gate=raw:$GATE" "collect=raw:$COLLECT" >/dev/null || exit $?
bash "$SCRIPT_DIR/event.sh" remote.end remote.kind=gate "remote.sha=$REG_SHA" "remote.log=$LOG" ${host_kv[@]+"${host_kv[@]}"} \
  "remote.status=$STATUS" remote.via=collect >/dev/null || exit $?
echo "$PASS pass / $FAIL fail / $SKIP skip"
[ "$FAIL" -eq 0 ]
