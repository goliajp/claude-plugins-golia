#!/usr/bin/env bash
#
# rotation kernel — write the gate.end a gate never got: the job ended on its runner after the local session that
# held its ssh had died, or after the ssh dropped (remote.lost), so nothing read its counts.
# `adapter_run.sh gate --collect <sha>` runs this.
#
# The run is the latest remote.start with remote.kind=gate whose remote.sha matches <sha> (full or prefix, either
# way). A single-platform gate is that one job. A multi-platform gate records that row as its local summary and one
# remote.start per platform, remote.kind gate-<platform>: its jobs are the platform rows of the sha recorded after
# the summary row and nothing earlier (the gate records its summary row first), the latest of each
# platform. The summary row lists the platforms the run expects (remote.platforms): each must have its row; a
# platform row not listed (a conditional platform) is collected too, its end marker required like any other; a run
# with platform rows and no list is refused, so a platform that never registered is never read as a complete gate.
# A run never reaches back before its summary row: a host-less summary row with no platform row after it is refused
# (11) when it has a list, and when earlier runs of the sha have platform rows; with neither it is a local
# single-platform gate.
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
# line's sha matches the registered one, and no gate.end of that sha exists yet. A remote.end of a job (its launcher
# recorded it and died before the gate.end) does not stop it. It then appends
#   gate.end    gate{sha,pass,fail,skip,log,host,via:"collect"} and collect{copy,sha256,remoteStart}: the local
#               copy, its sha256 as the kernel computed it, the id (else the time) of the remote.start collected.
#               A multi-platform gate.end has the summary row's log, no host, gate.platforms (each platform's
#               counts, log and host) and collect.platforms (each platform's copy, sha256 and remoteStart)
#   remote.end  remote{kind,sha,log,host,status ok|fail by the fail count,via:"collect"} for each row of the run that
#               has none yet (each platform row with its own counts, and the summary row)
# and prints `N pass / F fail / S skip`. The copies stay under <state>/gate-collect/ as the evidence.
#
# usage: gate_collect.sh <sha>
#
# exit: 0 collected, F = 0 · 1 collected, F > 0 · 2 usage · 3 ROTATION_GATE_COLLECT_CMD not registered or not a
#       file · 4 no remote.start of a gate for <sha> · 5 a job of the run has no remote.marker · 6 a gate.end for
#       that sha already exists · 7 the collect command exited non-zero · 8 it printed no well-formed GATE-COLLECT
#       line · 9 a local copy is missing or lacks the end marker · 10 a log records another sha ·
#       11 the platforms are not complete: a platform the summary row lists (remote.platforms) has no row in the
#       run, or the run has platform rows and the summary row lists none, or a host-less summary row has no
#       platform row after it while earlier runs of the sha have some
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

# the run on record: a first line `run <sha> <summary log> <summary id> <summary has a remote.end 0|1> <single|multi>`,
# then one line per job `job <platform or -> <kind> <log> <marker> <host or -> <remote.start id> <has a remote.end 0|1>`,
# tab-separated; or the refusal (exit 4 / 5 / 6 / 11)
run=$(python3 - "$EVENTS_LOG" "$SHA" <<'PY'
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
rem = lambda e: e.get('remote') if isinstance(e.get('remote'), dict) else {}  # noqa: E731
idx = [i for i, e in enumerate(events) if e.get('kind') == 'remote.start' and rem(e).get('kind') == 'gate'
       and same(str(rem(e).get('sha') or ''), want)]
if not idx:
    print(f"no remote.start with remote.kind=gate and remote.sha matching {want} in {path}: nothing on record to collect")
    raise SystemExit(4)
a = idx[-1]
anchor = events[a]
sha = str(rem(anchor).get('sha'))
platform_row = lambda i: (events[i].get('kind') == 'remote.start' and str(rem(events[i]).get('kind') or '').startswith('gate-')  # noqa: E731
                          and same(str(rem(events[i]).get('sha') or ''), sha))
# a run is its summary row and the platform rows after it; an earlier run's rows are never read as this one's
rows = [i for i in range(a + 1, len(events)) if platform_row(i)]
latest = {}
for i in rows:
    latest[rem(events[i])['kind']] = i
jobs = sorted(latest.values()) if latest else [a]


def ended(i):
    r = rem(events[i])
    for e in events[i + 1:]:
        q = rem(e)
        if e.get('kind') == 'remote.end' and ((q.get('log') and q['log'] == r.get('log'))
                                              or (not q.get('log') and (q.get('kind'), q.get('sha')) == (r.get('kind'), r.get('sha')))):
            return '1'
    return '0'


for e in events:
    g = e.get('gate')
    if e.get('kind') == 'gate.end' and isinstance(g, dict) and same(str(g.get('sha') or ''), sha):
        print(f"{sha} already has gate.end ({e.get('at')}, {g.get('pass')} pass / {g.get('fail')} fail / {g.get('skip')} skip)")
        raise SystemExit(6)
# the platforms the summary row expects: each must be in the run; a platform row not listed (a conditional one the
# project added after the summary) is collected too. platform rows with no list: a platform that never registered
# would be missing from the total, so nothing is collected
expected = rem(anchor).get('platforms')  # event.sh writes it as a list
there = sorted(k[len('gate-'):] for k in latest)
if expected:
    missing = [p for p in expected if 'gate-' + p not in latest]
    if missing:
        print(f"the summary remote.start of {sha} ({anchor.get('at')}) expects platforms {','.join(expected)}; "
              f"{','.join(missing)} recorded no remote.start in the most recent run (present: {','.join(there) or 'none'}): "
              f"the job never registered, its result is not on record and the gate is incomplete; run the gate again")
        raise SystemExit(11)
elif not latest and not rem(anchor).get('host') and any(platform_row(i) for i in range(a)):
    print(f"the most recent run of {sha} (summary remote.start {anchor.get('at')}) has no gate-<platform> row after its "
          f"summary row while earlier runs of the sha have some: nothing is registered for this run, and an earlier "
          f"run's rows are not its result · a multi-platform gate records its summary row first, then its platform rows "
          f"(docs/configuration.md#the-gate-collect-command); run the gate again")
    raise SystemExit(11)
elif latest:
    print(f"the run of {sha} has platform rows ({','.join('gate-' + p for p in there)}) but its summary remote.start "
          f"({anchor.get('at')}) carries no remote.platforms: a platform that never registered cannot be told from one "
          f"that does not exist · the gate command records the expected platforms on the summary row "
          f"(remote.platforms=list:<platform>,<platform>; docs/configuration.md#the-gate-collect-command)")
    raise SystemExit(11)
sid = lambda e: str(e.get('id') or e.get('at'))  # noqa: E731
out = ['\t'.join(['run', sha, str(rem(anchor).get('log')), sid(anchor), ended(a), 'multi' if latest else 'single'])]
for i in jobs:
    r = rem(events[i])
    if not r.get('marker'):
        print(f"the remote.start of {r.get('kind')} {sha} ({events[i].get('at')}, log {r.get('log')}) has no remote.marker: the kernel cannot tell whether the gate ended")
        raise SystemExit(5)
    plat = r['kind'][len('gate-'):] if latest else '-'
    out.append('\t'.join(['job', plat, r['kind'], str(r.get('log')), str(r['marker']), str(r.get('host') or '-'), sid(events[i]), ended(i)]))
print('\n'.join(out))
PY
)
rc=$?
[ "$rc" -eq 0 ] || refuse "$rc" "$run"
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
  LINE=$(printf '%s\n' "$OUT" | grep -E '^GATE-COLLECT ' | tail -1)
  if ! printf '%s\n' "$LINE" | grep -qE '^GATE-COLLECT sha=[0-9a-f]+ pass=[0-9]+ fail=[0-9]+ skip=[0-9]+$'; then
    refuse 8 "${WHO}ROTATION_GATE_COLLECT_CMD printed no line 'GATE-COLLECT sha=<sha> pass=<n> fail=<n> skip=<n>' (got: '${LINE:-nothing}')"
  fi
  field() { printf '%s\n' "$LINE" | sed -E "s/.* $1=([0-9a-f]+).*/\\1/"; }
  LOG_SHA=$(field sha)
  [ -f "$COPY" ] || refuse 9 "${WHO}the collect command exited 0 but left no local copy at $COPY"
  grep -qE -- "$MARKER" "$COPY" || refuse 9 "${WHO}the end marker /$MARKER/ is not in the local copy $COPY of $LOG: the gate did not finish, or the log is not that job's"
  case "$LOG_SHA" in
    "$REG_SHA"*) ;;
    *) case "$REG_SHA" in "$LOG_SHA"*) ;; *) refuse 10 "${WHO}the log records sha $LOG_SHA, the remote.start registered $REG_SHA" ;; esac ;;
  esac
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
) || exit $?
GATE=$(printf '%s\n' "$EVENTS" | sed -n 1p)
COLLECT=$(printf '%s\n' "$EVENTS" | sed -n 2p)
bash "$SCRIPT_DIR/event.sh" gate.end "gate=raw:$GATE" "collect=raw:$COLLECT" >/dev/null || exit $?
while IFS= read -r -u 3 R; do
  [ -n "$R" ] || continue
  bash "$SCRIPT_DIR/event.sh" remote.end "remote=raw:$R" >/dev/null </dev/null || exit $?
done 3<<<"$(printf '%s\n' "$EVENTS" | sed -n '3,$p' | sed '$d')"
TOTAL=$(printf '%s\n' "$EVENTS" | tail -1)
echo "$TOTAL"
case "$TOTAL" in *" / 0 fail / "*) exit 0 ;; *) exit 1 ;; esac
