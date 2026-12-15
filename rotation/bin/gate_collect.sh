#!/usr/bin/env bash
#
# rotation kernel — write the gate.end a gate never got: the job ended on its runner after the local session that
# held its ssh had died, or after the ssh dropped (remote.lost), so nothing read its counts.
# `adapter_run.sh gate --collect <sha>` runs this.
#
# <sha> is resolved against the gate rows on record and git's commits (a prefix naming two shas is refused); the
# run is the latest remote.start with remote.kind=gate of that sha. A single-platform gate is that one job. A
# multi-platform gate records that row first, as its local summary, then one remote.start per platform, remote.kind
# gate-<platform>: its jobs are the platform rows of the sha recorded after the summary row, nothing earlier. The
# summary row lists the platforms the run expects (remote.platforms): each must have its row; a platform row not
# listed (a conditional platform) is collected too, its end marker required like any other. gate_collect_run.py
# selects the run and refuses one that is incomplete or not unambiguous (11) or whose result is on record (12).
# The project's ROTATION_GATE_COLLECT_CMD copies a job's log here and reads the counts with the same parse
# function its gate command uses; the kernel never reads counts out of a log. Called once per job as
#   <cmd> <sha> <remote log> <host or -> <local copy path>
# (with ROTATION_GATE_PLATFORM=<platform> in the environment for a platform job, empty for a single one) it copies
# the log to <local copy path> and prints one line
#   GATE-COLLECT sha=<the sha the log records> pass=<n> fail=<n> skip=<n>
# with exit 0; any other exit means it could not. A multi-platform gate's counts are the sums over its platforms,
# so the command parses only the one log it was handed, never every platform's.
#
# The kernel writes only when every job's registered end marker (remote.marker, grep -E) is in its local copy, every
# line's sha matches the registered one, and no gate.end of that sha exists yet. An ok remote.end of a job (its
# launcher recorded it and died before the gate.end) does not stop it. It then appends
#   gate.end    gate{sha,pass,fail,skip,log,host,via:"collect"} and collect{copy,sha256,remoteStart}: the local
#               copy, its sha256 as the kernel computed it, the id (else the time) of the remote.start collected.
#               A multi-platform gate.end has the summary row's log, no host, gate.platforms (each platform's
#               counts, log and host) and collect.platforms (each platform's copy, sha256 and remoteStart)
#   remote.end  remote{kind,sha,log,host,status ok|fail by the fail count,via:"collect"} for each row of the run that
#               has none yet (each platform row with its own counts, and the summary row)
# and prints `N pass / F fail / S skip`, the full sha on stderr. The copies stay under <state>/gate-collect/ as the
# evidence.
#
# usage: gate_collect.sh <sha>
#
# exit: 0 collected, F = 0 · 1 collected, F > 0 · 2 usage, a sha that names more than one commit, an internal
#       error · 3 ROTATION_GATE_COLLECT_CMD not registered or not a file · 4 no remote.start of a gate for <sha> ·
#       5 a job of the run has no remote.marker · 6 a gate.end for that sha already exists · 7 the collect command
#       exited non-zero · 8 it printed no well-formed GATE-COLLECT line, or more than one · 9 a local copy is missing
#       or lacks the end marker · 10 a log records another sha, or one shorter than 7 hex digits ·
#       11 the run is not complete or not unambiguous: a listed platform has no row, platform rows and no list, a
#       host-less summary row with no platform row after it while earlier runs of the sha have some, two rows of one
#       platform, a job log an earlier remote.start registered, rows that disagree on the sha ·
#       12 the run's result is on record: its gate.exit is 0, 1 or 2, or a remote.end of the run is not ok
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

# the run on record (gate_collect_run.py): its first line `run <full sha> …`, then one line per job; or the refusal
run=$(python3 "$SCRIPT_DIR/gate_collect_run.py" "$EVENTS_LOG" "$SHA" "${PROJECT_DIR:-}")
rc=$?
case "$rc" in
  0) ;;
  2|4|5|6|11|12) refuse "$rc" "$run" ;;
  *) refuse 2 "internal error in the run selection (exit $rc): $run" ;;
esac
IFS=$'\t' read -r _ REG_SHA SUM_LOG SUM_ID SUM_ENDED MODE <<<"$(printf '%s\n' "$run" | head -1)"

mkdir -p "$STATE_DIR/gate-collect"
STAMP=$(date +%s)
# one tab-separated row per collected job: platform kind log host start-id ended pass fail skip copy sha256
COLLECTED=()
while IFS=$'\t' read -r -u 3 _ PLAT KIND LOG MARKER HOST START_ID ENDED; do
  if [ "$MODE" = multi ]; then
    COPY="$STATE_DIR/gate-collect/gate-$REG_SHA-$PLAT-$STAMP.log"; WHO="$PLAT: "; GP=$PLAT
  else
    COPY="$STATE_DIR/gate-collect/gate-$REG_SHA-$STAMP.log"; WHO=""; GP=""
  fi
  OUT=$(ROTATION_GATE_PLATFORM=$GP bash "$CMD" "$REG_SHA" "$LOG" "$HOST" "$COPY" </dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || refuse 7 "${WHO}ROTATION_GATE_COLLECT_CMD exited $rc for $REG_SHA ($LOG on $HOST): it could not collect"
  LINES=$(printf '%s\n' "$OUT" | grep -cE '^GATE-COLLECT ')
  LINE=$(printf '%s\n' "$OUT" | grep -E '^GATE-COLLECT ')
  [ "$LINES" -le 1 ] || refuse 8 "${WHO}ROTATION_GATE_COLLECT_CMD printed $LINES GATE-COLLECT lines: exactly one is its result"
  if ! printf '%s\n' "$LINE" | grep -qE '^GATE-COLLECT sha=[0-9a-f]+ pass=[0-9]+ fail=[0-9]+ skip=[0-9]+$'; then
    refuse 8 "${WHO}ROTATION_GATE_COLLECT_CMD printed no line 'GATE-COLLECT sha=<sha> pass=<n> fail=<n> skip=<n>' (got: '${LINE:-nothing}')"
  fi
  field() { printf '%s\n' "$LINE" | sed -E "s/.* $1=([0-9a-f]+).*/\\1/"; }
  LOG_SHA=$(field sha)
  [ -f "$COPY" ] || refuse 9 "${WHO}the collect command exited 0 but left no local copy at $COPY"
  grep -qE -- "$MARKER" "$COPY" || refuse 9 "${WHO}the end marker /$MARKER/ is not in the local copy $COPY of $LOG: the gate did not finish, or the log is not that job's"
  # the log's sha: at least 7 hex digits and a prefix of the run's full sha (either way only while that is short)
  case "$REG_SHA" in
    "$LOG_SHA"*) sha_ok=1 ;;
    *) case "$LOG_SHA" in "$REG_SHA"*) [ "${#REG_SHA}" -lt 40 ] && sha_ok=1 || sha_ok=0 ;; *) sha_ok=0 ;; esac ;;
  esac
  [ "${#LOG_SHA}" -ge 7 ] || sha_ok=0
  [ "$sha_ok" = 1 ] || refuse 10 "${WHO}the log records sha $LOG_SHA, the remote.start registered $REG_SHA (the log's sha must be at least 7 hex digits and a prefix of it)"
  COLLECTED+=("$(printf '%s\t' "$PLAT" "$KIND" "$LOG" "$HOST" "$START_ID" "$ENDED" "$(field pass)" "$(field fail)" "$(field skip)" "$COPY")$(shasum -a 256 "$COPY" | awk '{print $1}')")
done 3<<<"$(printf '%s\n' "$run" | tail -n +2)"

# the events to append, one per line: the gate.end's gate and collect objects, then each remote.end's remote object
EVENTS=$(python3 - "$REG_SHA" "$SUM_LOG" "$SUM_ID" "$SUM_ENDED" "$MODE" "${COLLECTED[@]}" <<'PY'
import json, sys
sha, sum_log, sum_id, sum_ended, mode = sys.argv[1:6]
jobs = []
for row in sys.argv[6:]:
    plat, kind, log, host, start, ended, p, f, s, copy, digest = row.split('\t')
    jobs.append({'platform': plat, 'kind': kind, 'log': log, 'host': None if host == '-' else host, 'start': start,
                 'ended': ended == '1', 'pass': int(p), 'fail': int(f), 'skip': int(s), 'copy': copy, 'sha256': digest})
total = {k: sum(j[k] for j in jobs) for k in ('pass', 'fail', 'skip')}
ends = []
if mode == 'single':
    j = jobs[0]
    gate = dict(sha=sha, **total, log=j['log'], host=j['host'], via='collect')
    collect = {'copy': j['copy'], 'sha256': j['sha256'], 'remoteStart': j['start']}
else:
    gate = dict(sha=sha, **total, log=sum_log, host=None, via='collect',
                platforms=[{k: j[k] for k in ('platform', 'pass', 'fail', 'skip', 'log', 'host')} for j in jobs])
    collect = {'remoteStart': sum_id,
               'platforms': [{'platform': j['platform'], 'copy': j['copy'], 'sha256': j['sha256'], 'remoteStart': j['start']} for j in jobs]}
for j in jobs:
    if not j['ended']:
        ends.append({'kind': j['kind'], 'sha': sha, 'log': j['log'], 'host': j['host'],
                     'status': 'ok' if j['fail'] == 0 else 'fail', 'via': 'collect'})
if mode == 'multi' and sum_ended == '0':
    ends.append({'kind': 'gate', 'sha': sha, 'log': sum_log, 'status': 'ok' if total['fail'] == 0 else 'fail', 'via': 'collect'})
print(json.dumps(gate))
print(json.dumps(collect))
for r in ends:
    print(json.dumps({k: v for k, v in r.items() if v is not None}))
print(f"{total['pass']} pass / {total['fail']} fail / {total['skip']} skip")
PY
)
erc=$?
[ "$erc" -eq 0 ] || refuse 2 "internal error building the events (exit $erc): $EVENTS"
GATE=$(printf '%s\n' "$EVENTS" | sed -n 1p)
COLLECT=$(printf '%s\n' "$EVENTS" | sed -n 2p)
bash "$SCRIPT_DIR/event.sh" gate.end "gate=raw:$GATE" "collect=raw:$COLLECT" >/dev/null || refuse 2 "event.sh could not append the gate.end"
while IFS= read -r -u 3 R; do
  [ -n "$R" ] || continue
  bash "$SCRIPT_DIR/event.sh" remote.end "remote=raw:$R" >/dev/null </dev/null || refuse 2 "event.sh could not append a remote.end after the gate.end"
done 3<<<"$(printf '%s\n' "$EVENTS" | sed -n '3,$p' | sed '$d')"
TOTAL=$(printf '%s\n' "$EVENTS" | tail -1)
echo "gate --collect: collected $REG_SHA" >&2
echo "$TOTAL"
case "$TOTAL" in *" / 0 fail / "*) exit 0 ;; *) exit 1 ;; esac
